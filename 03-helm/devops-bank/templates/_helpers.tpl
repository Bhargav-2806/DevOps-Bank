{{- define "bank.labels" -}}
app.kubernetes.io/part-of: devops-bank
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
{{/* restricted pod security: non-root, no escalation, drop ALL caps, read-only rootfs */}}
{{- define "bank.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
capabilities: { drop: ["ALL"] }
{{- end }}
{{- define "bank.spread" -}}
{{- if .root.Values.spread.enabled }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: DoNotSchedule
    nodeTaintsPolicy: Honor            # the tainted control-plane must NOT count as an empty domain, or rollouts hang
    matchLabelKeys: [pod-template-hash] # spread each ReplicaSet on its own during a rolling update
    labelSelector:
      matchLabels: { app: {{ .app }} }
{{- end }}
{{- end }}
