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

{{/*
  Dónde vive en S3 el estado del daemon (daemon.state.mode=s3) y con qué credencial. La credencial
  es un Secret con LITESTREAM_ACCESS_KEY_ID y LITESTREAM_SECRET_ACCESS_KEY (los nombres que lee
  Litestream); estado.py usa la misma.
*/}}
{{- define "orca-pods.estadoEnv" -}}
- name: ESTADO_BUCKET
  value: {{ required "daemon.state.s3.bucket es obligatorio con mode=s3" .Values.daemon.state.s3.bucket | quote }}
- name: ESTADO_ENDPOINT
  value: {{ required "daemon.state.s3.endpoint es obligatorio con mode=s3" .Values.daemon.state.s3.endpoint | quote }}
- name: ESTADO_REGION
  value: {{ required "daemon.state.s3.region es obligatorio con mode=s3" .Values.daemon.state.s3.region | quote }}
- name: ESTADO_PREFIJO
  value: {{ .Values.daemon.state.s3.prefix | default .Release.Name | quote }}
{{- with .Values.daemon.state.retention }}
- name: ESTADO_RETENCION
  value: {{ . | quote }}
{{- end }}
{{- with .Values.daemon.state.intermediate }}
- name: ESTADO_UMBRAL_COPIA
  value: {{ .thresholdBytes | int64 | quote }}
- name: ESTADO_FACTOR_COPIA
  value: {{ .factor | quote }}
- name: ESTADO_PAUSA_MIN
  value: {{ .minSeconds | quote }}
- name: ESTADO_PAUSA_MAX
  value: {{ .maxSeconds | quote }}
{{- end }}
- name: ESTADO_MAX_BYTES
  value: {{ required "daemon.state.s3.maxBytes es obligatorio con mode=s3" .Values.daemon.state.s3.maxBytes | int64 | quote }}
- name: ESTADO_PUT_TIMEOUT
  value: {{ required "daemon.state.s3.putTimeout es obligatorio con mode=s3" .Values.daemon.state.s3.putTimeout | int64 | quote }}
{{- if ne .Values.daemon.homePath "/home/orca" }}
- name: ESTADO_HOME
  value: {{ .Values.daemon.homePath | quote }}
{{- end }}
- name: ESTADO_EXCLUIR
  value: {{ join "," .Values.daemon.state.exclude | quote }}
- name: ESTADO_BASES
  value: {{ join "," .Values.daemon.state.databases | quote }}
{{- if .Values.daemon.state.seedClaim }}
- name: ESTADO_SEMILLA
  value: /semilla
{{- end }}
- name: LITESTREAM_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ required "daemon.state.s3.secretName es obligatorio con mode=s3" .Values.daemon.state.s3.secretName }}
      key: LITESTREAM_ACCESS_KEY_ID
- name: LITESTREAM_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ .Values.daemon.state.s3.secretName }}
      key: LITESTREAM_SECRET_ACCESS_KEY
{{- end -}}
