{{/*
Expand the name of the chart.
*/}}
{{- define "elasticsearch.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Name of the Elasticsearch resource. ECK derives the object names from it
(<name>-es-http, <name>-es-default-0, ...) and allows at most 36 characters.
*/}}
{{- define "elasticsearch.fullname" -}}
{{- $name := .Chart.Name }}
{{- $full := ternary .Release.Name (printf "%s-%s" .Release.Name $name) (contains $name .Release.Name) }}
{{- if gt (len $full) 36 }}
{{- fail (printf "Elasticsearch name %q is longer than 36 characters (ECK limit): use a shorter release name" $full) }}
{{- end }}
{{- $full }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "elasticsearch.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels. app.kubernetes.io/version is the Elasticsearch version actually deployed.
*/}}
{{- define "elasticsearch.labels" -}}
helm.sh/chart: {{ include "elasticsearch.chart" . }}
{{ include "elasticsearch.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.version | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "elasticsearch.selectorLabels" -}}
app.kubernetes.io/name: {{ include "elasticsearch.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Service ECK creates for the HTTP API (port 9200).
*/}}
{{- define "elasticsearch.httpServiceName" -}}
{{- include "elasticsearch.fullname" . }}-es-http
{{- end }}

{{/*
Platta managed Service TLS: the OpenShift service CA creates this Secret for the
<name>-es-http Service (serving-cert annotation) and ECK serves HTTP with it.
Single source for both places, so they can never differ.
*/}}
{{- define "elasticsearch.httpTlsSecretName" -}}
platta-{{ include "elasticsearch.fullname" . }}-es-http-tls
{{- end }}

{{/*
Image: <registry>/<repository>:<version>, resolved like nginx-standard.imageRef:
  - image.registry  -> optional; falls back to global.imageRegistry
  - image.repository -> required
The tag is always .Values.version (no image.tag / image.digest). values.schema.json only
allows the official Elastic image (Platta's Quay proxy cache or docker.elastic.co), never a custom
image.
*/}}
{{- define "elasticsearch.image" -}}
{{- $img := .Values.image -}}
{{- $global := .Values.global | default dict -}}
{{- $registry := $img.registry | default $global.imageRegistry | default "" | trimSuffix "/" -}}
{{- $repo := required "image.repository is required" $img.repository -}}
{{- $ref := ternary (printf "%s/%s" $registry $repo) $repo (ne $registry "") -}}
{{- printf "%s:%s" $ref .Values.version -}}
{{- end }}

{{/*
imagePullSecrets from global.imagePullSecrets (deduplicated), same as the other coh charts.
Accepts entries as {name: x} maps or plain strings.
*/}}
{{- define "elasticsearch.imagePullSecrets" -}}
{{- $out := list -}}
{{- range ((.Values.global).imagePullSecrets | default list) -}}
{{- $out = append $out (ternary (dict "name" .) . (kindIs "string" .)) -}}
{{- end -}}
{{- $out = uniq $out -}}
{{- if $out -}}
imagePullSecrets:
{{ toYaml $out | indent 2 }}
{{- end -}}
{{- end -}}

{{/*
Pod scheduling - the same contract in every coh chart:
  nodeSelector  map of node labels        (default {} = any node)
  tolerations   list of tolerations       (default [])
  affinity      Kubernetes affinity map   (default {})
Empty chart values fall back to global.nodeSelector / global.tolerations / global.affinity.
No affinity rendered = ECK's default soft pod anti-affinity applies.
*/}}
{{- define "elasticsearch.scheduling" -}}
{{- $v := .Values -}}
{{- $g := $v.global | default dict -}}
{{- with ($v.nodeSelector | default $g.nodeSelector) }}
nodeSelector:
{{ toYaml . | indent 2 }}
{{- end }}
{{- with ($v.tolerations | default $g.tolerations) }}
tolerations:
{{ toYaml . | indent 2 }}
{{- end }}
{{- with ($v.affinity | default $g.affinity) }}
affinity:
{{ toYaml . | indent 2 }}
{{- end }}
{{- end -}}

{{/*
Application users (ECK file realm).
*/}}

{{/*
Secret (and Password / ExternalSecret) name of a user. Argument: the user's name.
*/}}
{{- define "elasticsearch.userSecretName" -}}
elasticsearch-user-{{ . }}
{{- end }}

{{/*
Elasticsearch role of a user: named after the user only (elasticsearch-user-<name>), never
after search/write. The role name is written into the user Secret (key roles) by the
ExternalSecret, and any change there generates a new password; this way switching between
search and write only changes roles.yml. Argument: the user entry.
*/}}
{{- define "elasticsearch.userRoleName" -}}
{{- include "elasticsearch.userSecretName" .name }}
{{- end }}

{{/*
Labels of the Password and ExternalSecret objects and of the generated Secrets.
Stable on purpose (no chart version, no Elasticsearch version): External Secrets re-syncs an
ExternalSecret whenever its labels, annotations or spec change, and with a generator every
re-sync is a new password. Version labels here would rotate every password on each upgrade.
*/}}
{{- define "elasticsearch.userLabels" -}}
{{ include "elasticsearch.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/component: user
{{- end }}

{{/*
Validated users list: fails on duplicate names (the schema cannot check uniqueness of a field).
*/}}
{{- define "elasticsearch.users" -}}
{{- $seen := dict -}}
{{- range .Values.users -}}
{{- if hasKey $seen .name -}}
{{- fail (printf "users: name %q is listed more than once" .name) -}}
{{- end -}}
{{- $_ := set $seen .name true -}}
{{- end -}}
{{- toJson (.Values.users | default list) -}}
{{- end }}

{{/*
Technical user platta-defaults: stores the default index templates (index-defaults Job).
Cluster privilege manage_index_templates only, no index privileges. Its objects carry the
release name (<fullname>-platta-defaults), so several releases can share a namespace; team
user names starting with platta- are rejected by the schema.
*/}}
{{- define "elasticsearch.defaultsUserName" -}}
platta-defaults
{{- end }}

{{- define "elasticsearch.defaultsUserSecretName" -}}
{{- include "elasticsearch.fullname" . }}-platta-defaults
{{- end }}

{{- /*
Index patterns of the default index template platta-default-replicas: the union of all users'
indices, deduplicated and sorted (stable JSON). Apps can only create indices inside these, and
the schema forbids "*" and dot-patterns, so they never overlap Elasticsearch's built-in dot
templates. The technical user platta-defaults has no indices. Empty with no users.
*/}}
{{- define "elasticsearch.defaultIndexPatterns" -}}
{{- $patterns := list -}}
{{- range (include "elasticsearch.users" . | fromJsonArray) -}}
{{- $patterns = concat $patterns .indices -}}
{{- end -}}
{{- toJson ($patterns | uniq | sortAlpha) -}}
{{- end }}
{{/*
Technical user platta-backup (only with backup.enabled): registers the snapshot repository and
the SLM policy (backup Job). SLM takes the nightly snapshots with the privileges stored in the
policy, i.e. this user's, as the last one who updated it. Least privilege:
  manage_slm                     put the SLM policy (nothing narrower exists)
  create_snapshot                what SLM runs as: create snapshots, read repositories/snapshots
  cluster:admin/repository/put   register the repository; the only named privilege that
                                 covers it is manage, far too broad
No index privileges: a snapshot is a cluster action. SLM retention and history run as
Elasticsearch's internal SLM user, so no delete privilege is needed.
*/}}
{{- define "elasticsearch.backupUserName" -}}
platta-backup
{{- end }}

{{- define "elasticsearch.backupUserSecretName" -}}
{{- include "elasticsearch.fullname" . }}-platta-backup
{{- end }}

{{/*
Technical user platta-backup-monitor (only with backup.enabled): read-only, used by the
backup monitor CronJob. Cluster privileges read_slm (GET _slm/policy) and monitor_snapshot
(snapshot status), no index privileges.
Its Secret also holds enabled_at (Unix seconds), written once by External Secrets when the
ExternalSecret is created, i.e. when backups are enabled: the start of the first-snapshot grace
period. The template text is escaped here, so External Secrets evaluates `now`, never Helm: a
value rendered by Helm would change the ExternalSecret, and with it the password, on every upgrade.
*/}}
{{- define "elasticsearch.backupMonitorUserName" -}}
platta-backup-monitor
{{- end }}

{{- define "elasticsearch.backupMonitorUserSecretName" -}}
{{- include "elasticsearch.fullname" . }}-platta-backup-monitor
{{- end }}

{{/*
Every file realm user, team users first, then the technical users (platta-defaults always,
platta-backup and platta-backup-monitor with backup.enabled), as a JSON list of
  name        username in Elasticsearch
  secretName  Password, ExternalSecret and Secret name
  roleName    Elasticsearch role (elasticsearch-user-<name>)
  role        roles.yml entry (cluster + indices)
  extraData   optional: more keys for the user Secret's template (External Secrets syntax)
*/}}
{{- define "elasticsearch.realmUsers" -}}
{{- $out := list -}}
{{- range (include "elasticsearch.users" . | fromJsonArray) -}}
{{- $out = append $out (dict
      "name" .name
      "secretName" (include "elasticsearch.userSecretName" .name)
      "roleName" (include "elasticsearch.userRoleName" .)
      "role" (dict
        "cluster" (list "monitor")
        "indices" (list (dict
          "names" .indices
          "privileges" (include "elasticsearch.indexPrivileges" .role | fromJsonArray))))) -}}
{{- end -}}
{{- $tech := list (dict
      "name" (include "elasticsearch.defaultsUserName" .)
      "secretName" (include "elasticsearch.defaultsUserSecretName" .)
      "cluster" (list "manage_index_templates")) -}}
{{- if .Values.backup.enabled -}}
{{- $tech = append $tech (dict
      "name" (include "elasticsearch.backupUserName" .)
      "secretName" (include "elasticsearch.backupUserSecretName" .)
      "cluster" (list "manage_slm" "create_snapshot" "cluster:admin/repository/put")) -}}
{{- $tech = append $tech (dict
      "name" (include "elasticsearch.backupMonitorUserName" .)
      "secretName" (include "elasticsearch.backupMonitorUserSecretName" .)
      "cluster" (list "read_slm" "monitor_snapshot")
      "extraData" (dict "enabled_at" "{{ now | unixEpoch }}")) -}}
{{- end -}}
{{- range $tech -}}
{{- $user := dict
      "name" .name
      "secretName" .secretName
      "roleName" (include "elasticsearch.userRoleName" .)
      "role" (dict "cluster" .cluster) -}}
{{- with .extraData -}}
{{- $_ := set $user "extraData" . -}}
{{- end -}}
{{- $out = append $out $user -}}
{{- end -}}
{{- toJson $out -}}
{{- end }}

{{/*
Secret with roles.yml (the key ECK requires) holding one role per user.
*/}}
{{- define "elasticsearch.rolesSecretName" -}}
{{- include "elasticsearch.fullname" . }}-roles
{{- end }}

{{/*
Index privileges per role value. Both roles also get the cluster privilege monitor.
*/}}
{{- define "elasticsearch.indexPrivileges" -}}
{{- $p := dict
  "search" (list "read" "view_index_metadata")
  "write" (list "read" "view_index_metadata" "write" "create_index" "manage") -}}
{{- toJson (get $p .) -}}
{{- end }}

{{/*
Default index replicas (index-defaults Job). Names in Elasticsearch, fixed: teams reference the
component template in their own index templates (composed_of: ["platta-defaults"]).
*/}}
{{- define "elasticsearch.defaultsComponentTemplate" -}}
platta-defaults
{{- end }}

{{- define "elasticsearch.defaultsIndexTemplate" -}}
platta-default-replicas
{{- end }}

{{- define "elasticsearch.indexDefaultsName" -}}
{{- include "elasticsearch.fullname" . }}-index-defaults
{{- end }}

{{/*
Backups (backup.enabled). Names in Elasticsearch are fixed, so the README runbook and later
monitoring (PLATTA-7446) can rely on them.
  repository platta-backup   Azure container backup.container, base_path <namespace>/<fullname>
  SLM policy platta-nightly
*/}}
{{- define "elasticsearch.backupRepository" -}}
platta-backup
{{- end }}

{{- define "elasticsearch.backupPolicy" -}}
platta-nightly
{{- end }}

{{- define "elasticsearch.backupName" -}}
{{- include "elasticsearch.fullname" . }}-backup
{{- end }}

{{/*
Backup monitor CronJob (backup.enabled): at most 36 + 15 = 51 characters, within the CronJob
name limit of 52.
*/}}
{{- define "elasticsearch.backupMonitorName" -}}
{{- include "elasticsearch.fullname" . }}-backup-monitor
{{- end }}
