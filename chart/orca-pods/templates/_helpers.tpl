{{- define "orca-pods.name" -}}
{{- .Release.Name -}}
{{- end -}}

{{- define "orca-pods.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: orca-pods
{{- end -}}

{{/* Secret de la clave de LiteLLM como env var opcional (el daemon arranca sin ella). */}}
{{- define "orca-pods.litellmEnv" -}}
{{- if .Values.litellm.baseUrl }}
- name: ANTHROPIC_BASE_URL
  value: {{ .Values.litellm.baseUrl | quote }}
{{- end }}
{{- if .Values.litellm.secretName }}
- name: ANTHROPIC_AUTH_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ .Values.litellm.secretName }}
      key: {{ .Values.litellm.secretKey }}
      optional: true
- name: LITELLM_API_KEY
  valueFrom:
    secretKeyRef:
      name: {{ .Values.litellm.secretName }}
      key: {{ .Values.litellm.secretKey }}
      optional: true
{{- end }}
{{- end -}}
