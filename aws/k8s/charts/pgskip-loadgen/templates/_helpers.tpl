{{- define "pgskip-loadgen.labels" -}}
app.kubernetes.io/name: pgskip-loadgen
app.kubernetes.io/component: loadgen
app.kubernetes.io/part-of: pgskip
{{- end }}

{{- define "pgskip-loadgen.image" -}}
{{- $tag := .Values.loadgen.image.tag | default .Values.global.imageTag -}}
{{- if .Values.global.ecrBase -}}
{{ .Values.global.ecrBase }}/{{ .Values.loadgen.image.repository }}:{{ $tag }}
{{- else -}}
{{ .Values.loadgen.image.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}
