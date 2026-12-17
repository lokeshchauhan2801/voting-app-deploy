{{/*
Labels for every object. Call with (dict "root" $ "app" "vote").
*/}}
{{- define "voting-app.labels" -}}
{{ include "voting-app.podLabels" . }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" }}
{{- end }}

{{/*
Labels for Pod templates. No chart version here: it would restart every Pod on each chart release.
*/}}
{{- define "voting-app.podLabels" -}}
app: {{ .app }}
app.kubernetes.io/part-of: voting-app
{{- end }}

{{/*
Contents of the vote ConfigMap. Also hashed into the vote Pod templates, so that changing
an option changes the template and starts a rollout.
*/}}
{{- define "voting-app.voteConfig" -}}
OPTION_A: {{ .Values.poll.optionA | quote }}
OPTION_B: {{ .Values.poll.optionB | quote }}
{{- end }}

{{/*
vote Deployment and Service, used for the stable version and for the canary.
Call with (dict "root" $ "app" "vote" "replicas" 1 "tag" "before").
*/}}
{{- define "voting-app.vote" -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .app }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "voting-app.labels" . | nindent 4 }}
spec:
  replicas: {{ .replicas }}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  selector:
    matchLabels:
      app: {{ .app }}
  template:
    metadata:
      annotations:
        checksum/config: {{ include "voting-app.voteConfig" .root | sha256sum }}
      labels:
        {{- include "voting-app.podLabels" . | nindent 8 }}
    spec:
      containers:
        - name: vote
          image: "{{ .root.Values.vote.image }}:{{ .tag }}"
          envFrom:
            - configMapRef:
                name: vote-config
          ports:
            - name: http
              containerPort: 80
          readinessProbe:
            httpGet:
              path: /
              port: http
            periodSeconds: 3
          lifecycle:
            preStop:
              # Keep serving while the Service stops sending traffic to this Pod.
              sleep:
                seconds: 5
          resources:
            {{- toYaml .root.Values.vote.resources | nindent 12 }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ .app }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "voting-app.labels" . | nindent 4 }}
spec:
  type: ClusterIP
  selector:
    app: {{ .app }}
  ports:
    - name: http
      port: 80
      targetPort: http
{{- end }}
