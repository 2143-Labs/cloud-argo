{{/*
Helpers for the tenant chart. Every template includes tenant.validate first so a
bad values file fails the render instead of creating a half-built tenant.
*/}}

{{- define "tenant.validate" -}}
{{- if not .Values.tenant -}}
{{- fail "tenant: .Values.tenant is required" -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" .Values.tenant) -}}
{{- fail (printf "tenant: %q must be a DNS label: lowercase letters, digits and hyphens, starting and ending with an alphanumeric" .Values.tenant) -}}
{{- end -}}
{{- if gt (len .Values.tenant) 40 -}}
{{- fail "tenant: keep .Values.tenant to 40 characters or fewer; namespace names are t-<tenant>-<namespace>" -}}
{{- end -}}
{{- if not .Values.oidcGroup -}}
{{- fail "tenant: .Values.oidcGroup is required (the Pocket ID group, without the oidc: prefix)" -}}
{{- end -}}
{{- if .Values.homeAllowed -}}
{{- /*
The home node is tainted 2143.me/home and lives on the home LAN; tenant code
must never land there. This is a per-tenant value and there is no legitimate
true, so refuse it rather than silently ignoring it.
*/ -}}
{{- fail "tenant: homeAllowed must never be true for a tenant; plat-home is reserved for platform workloads" -}}
{{- end -}}
{{- if ne .Values.runtimeClass "gvisor" -}}
{{- fail "tenant: runtimeClass must be gvisor; the cluster-wide MutatingAdmissionPolicy only injects gvisor" -}}
{{- end -}}
{{- if not .Values.namespaces -}}
{{- fail "tenant: at least one workload namespace is required" -}}
{{- end -}}
{{- if and .Values.bandwidth (not (regexMatch "^[1-9][0-9]*[KMG]$" .Values.bandwidth)) -}}
{{- fail (printf "tenant: bandwidth %q must look like 250M (a positive integer with K, M or G)" .Values.bandwidth) -}}
{{- end -}}
{{- range .Values.namespaces -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" .) -}}
{{- fail (printf "tenant: namespace %q must be a DNS label" .) -}}
{{- end -}}
{{- if gt (len (printf "t-%s-%s" $.Values.tenant .)) 63 -}}
{{- fail (printf "tenant: namespace t-%s-%s exceeds 63 characters" $.Values.tenant .) -}}
{{- end -}}
{{- end -}}
{{- if not .Values.repos -}}
{{- fail "tenant: repos must list at least one git repository the tenant may deploy from" -}}
{{- end -}}
{{- end -}}

{{- define "tenant.argoNamespace" -}}
{{- printf "t-%s-argo" .Values.tenant -}}
{{- end -}}

{{- /* tenant.ns takes a dict: (dict "root" $ "name" $ns) */ -}}
{{- define "tenant.ns" -}}
{{- printf "t-%s-%s" .root.Values.tenant .name -}}
{{- end -}}

{{- define "tenant.labels" -}}
app.kubernetes.io/name: tenant
app.kubernetes.io/managed-by: cloud-argo
app.kubernetes.io/part-of: 2143-platform
2143.me/tenant: {{ .Values.tenant | quote }}
{{- end -}}

{{- define "tenant.gatewayName" -}}
{{- printf "t-%s" .Values.tenant -}}
{{- end -}}

{{- /* Listener and Secret names are derived from the hostname and must stay unique. */ -}}
{{- define "tenant.hostSlug" -}}
{{- $h := lower . -}}
{{- $h = regexReplaceAll "[^a-z0-9]+" $h "-" -}}
{{- trimSuffix "-" (trimPrefix "-" $h) -}}
{{- end -}}
