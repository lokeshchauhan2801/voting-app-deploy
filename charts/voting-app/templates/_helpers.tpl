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
Pod settings shared by every Deployment: no API token, not root, spread over the nodes.
Call with (dict "app" "vote" "uid" 1000).
*/}}
{{- define "voting-app.podDefaults" -}}
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: {{ .uid }}
  runAsGroup: {{ .uid }}
  fsGroup: {{ .uid }}
  seccompProfile:
    type: RuntimeDefault
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        app: {{ .app }}
{{- end }}

{{/*
Container security settings shared by every container.
*/}}
{{- define "voting-app.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}

{{/*
Disruption budget: at most one Pod of the app is evicted at a time.
Call with (dict "root" $ "app" "vote").
*/}}
{{- define "voting-app.pdb" -}}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ .app }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "voting-app.labels" . | nindent 4 }}
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app: {{ .app }}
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
Call with (dict "root" $ "app" "vote" "replicas" 1 "tag" "before"); without "replicas" the
number of Pods is left to the autoscaler.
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
  {{- with .replicas }}
  replicas: {{ . }}
  {{- end }}
  # A release that never becomes ready is reported as failed after this time.
  progressDeadlineSeconds: 120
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
      {{- include "voting-app.podDefaults" (dict "app" .app "uid" 1000) | nindent 6 }}
      containers:
        - name: vote
          image: "{{ .root.Values.vote.image }}:{{ .tag }}"
          securityContext:
            {{- include "voting-app.containerSecurity" . | nindent 12 }}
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
            timeoutSeconds: 3
          livenessProbe:
            tcpSocket:
              port: http
            initialDelaySeconds: 10
            periodSeconds: 10
            timeoutSeconds: 3
          lifecycle:
            preStop:
              # Keep serving while the Gateway stops sending traffic to this Pod.
              sleep:
                seconds: 10
          resources:
            {{- toYaml .root.Values.vote.resources | nindent 12 }}
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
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

{{/*
A CloudNativePG Cluster. Call with (dict "root" $ "name" "db" "restore" false); with "restore"
it starts from the backups of the cluster "db" instead of empty.
*/}}
{{- define "voting-app.dbCluster" -}}
{{- $db := .root.Values.db }}
{{- $plugin := "barman-cloud.cloudnative-pg.io" }}
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: {{ .name }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "voting-app.labels" (dict "root" .root "app" "db") | nindent 4 }}
  {{- if $db.keep }}
  annotations:
    helm.sh/resource-policy: keep
  {{- end }}
spec:
  instances: {{ $db.instances }}
  imageName: "{{ $db.image }}:{{ $db.tag }}"
  # With one instance a disruption budget would only block node drains.
  enablePDB: {{ gt (int $db.instances) 1 }}
  # The app images always log in as postgres, so the superuser needs a known password.
  enableSuperuserAccess: true
  superuserSecret:
    name: {{ $db.superuserSecret }}
  {{- if $db.synchronous }}
  postgresql:
    synchronous:
      method: any
      number: 1
      dataDurability: required
  {{- end }}
  {{- if .root.Values.backup.enabled }}
  plugins:
    - name: {{ $plugin }}
      isWALArchiver: true
      parameters:
        barmanObjectName: db-backups
  {{- end }}
  {{- if .restore }}
  bootstrap:
    recovery:
      source: origin
      {{- with $db.restore.targetTime }}
      recoveryTarget:
        targetTime: {{ . | quote }}
      {{- end }}
  externalClusters:
    - name: origin
      plugin:
        name: {{ $plugin }}
        parameters:
          barmanObjectName: db-backups
          serverName: db
  {{- end }}
  storage:
    size: {{ $db.storage.size }}
    {{- with $db.storage.storageClass }}
    storageClass: {{ . }}
    {{- end }}
  resources:
    {{- toYaml $db.resources | nindent 4 }}
{{- end }}
