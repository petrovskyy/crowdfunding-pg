{{/*
Common labels and selectors for the pgskip-app chart.
*/}}
{{- define "pgskip-app.labels" -}}
app.kubernetes.io/name: pgskip-app
app.kubernetes.io/component: application
app.kubernetes.io/part-of: pgskip
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "pgskip-app.selectorLabels" -}}
app.kubernetes.io/name: pgskip-app
app.kubernetes.io/component: application
{{- end }}

{{- define "pgskip-app.image" -}}
{{- $tag := .Values.app.image.tag | default .Values.global.imageTag -}}
{{- if .Values.global.ecrBase -}}
{{ .Values.global.ecrBase }}/{{ .Values.app.image.repository }}:{{ $tag }}
{{- else -}}
{{ .Values.app.image.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}
