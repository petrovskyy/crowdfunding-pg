{{- define "pgskip-collector.labels" -}}
app.kubernetes.io/name: pgskip-collector
app.kubernetes.io/component: observability
app.kubernetes.io/part-of: pgskip
{{- end }}

{{- define "pgskip-collector.image" -}}
{{- $tag := .Values.collector.image.tag | default .Values.global.imageTag -}}
{{- if .Values.global.ecrBase -}}
{{ .Values.global.ecrBase }}/{{ .Values.collector.image.repository }}:{{ $tag }}
{{- else -}}
{{ .Values.collector.image.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}
