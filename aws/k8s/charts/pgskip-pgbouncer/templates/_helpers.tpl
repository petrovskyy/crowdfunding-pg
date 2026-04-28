{{- define "pgskip-pgbouncer.labels" -}}
app.kubernetes.io/name: pgskip-pgbouncer
app.kubernetes.io/component: pooler
app.kubernetes.io/part-of: pgskip
{{- end }}

{{- define "pgskip-pgbouncer.selectorLabels" -}}
app.kubernetes.io/name: pgskip-pgbouncer
app.kubernetes.io/component: pooler
{{- end }}

{{- define "pgskip-pgbouncer.image" -}}
{{- $tag := .Values.pgbouncer.image.tag | default .Values.global.imageTag -}}
{{- if .Values.global.ecrBase -}}
{{ .Values.global.ecrBase }}/{{ .Values.pgbouncer.image.repository }}:{{ $tag }}
{{- else -}}
{{ .Values.pgbouncer.image.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}
