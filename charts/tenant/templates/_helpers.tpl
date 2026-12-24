{{/*
Helpers for the tenant chart. Every template includes tenant.validate first so a
bad values file fails the render instead of creating a half-built tenant.
*/}}

{{- define "tenant.validate" -}}
{{- if not .Values.tenant -}}
{{- fail "tenant: .Values.tenant is required" -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]+$" .Values.tenant) -}}
{{- fail (printf "tenant: %q must be lowercase letters and digits only; hyphens would make one tenant's t-<name>- prefix a prefix of another's" .Values.tenant) -}}
{{- end -}}
{{- if gt (len .Values.tenant) 30 -}}
{{- fail "tenant: keep .Values.tenant to 30 characters or fewer; namespace names are t-<tenant>-<name>" -}}
{{- end -}}
{{- if has .Values.tenant (list "argo" "bao" "net" "whoami" "kube" "ts" "acme" "ns1" "ns2" "www" "members" "livekit") -}}
{{- fail (printf "tenant: %q is reserved (platform hostname under cloud.2143.me or shared member group)" .Values.tenant) -}}
{{- end -}}
{{- if not (hasKey .Values.sizes .Values.size) -}}
{{- fail (printf "tenant: size %q must be one of %s" .Values.size (keys .Values.sizes | sortAlpha | join ", ")) -}}
{{- end -}}
{{- if not (regexMatch (printf "^tenant-%s(-admin)?$" .Values.tenant) (include "tenant.group" .)) -}}
{{- fail (printf "tenant: oidcGroup %q must be tenant-%s-admin (or tenant-%s); a group shared with anyone else would hand them this tenant's RBAC" (include "tenant.group" .) .Values.tenant .Values.tenant) -}}
{{- end -}}
{{- $gh := ternary .Values.github (list .Values.github) (kindIs "slice" .Values.github) -}}
{{- range $gh -}}
{{- if and . (not (regexMatch "^[A-Za-z0-9-]{1,39}$" .)) -}}
{{- fail (printf "tenant: github %q must be a GitHub username (letters, digits, hyphens, at most 39)" .) -}}
{{- end -}}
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
{{- if not (and (kindIs "float64" .Values.maxNamespaces) (eq (float64 (int .Values.maxNamespaces)) .Values.maxNamespaces) (ge (int .Values.maxNamespaces) 1) (le (int .Values.maxNamespaces) 10)) -}}
{{- fail (printf "tenant: maxNamespaces %v must be an integer from 1 to 10" .Values.maxNamespaces) -}}
{{- end -}}
{{- if and .Values.bandwidth (not (regexMatch "^[1-9][0-9]*[KMG]$" .Values.bandwidth)) -}}
{{- fail (printf "tenant: bandwidth %q must look like 250M (a positive integer with K, M or G)" .Values.bandwidth) -}}
{{- end -}}
{{- if .Values.registry.enabled -}}
{{- if not .Values.wildcardTLS -}}
{{- fail "tenant: registry.enabled needs wildcardTLS: true; the registry is served with the tenant's wildcard certificate" -}}
{{- end -}}
{{- if not .Values.registry.node -}}
{{- fail "tenant: registry.node: set the node that holds /var/lib/tenant-registry/<tenant>" -}}
{{- end -}}
{{- end -}}
{{- range .Values.hostnames -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$" .) -}}
{{- fail (printf "tenant: hostname %q must be a lowercase DNS name without wildcards" .) -}}
{{- end -}}
{{- if and (or (eq . "2143.me") (hasSuffix ".2143.me" .)) (not (hasSuffix (printf ".%s.%s" $.Values.tenant $.Values.domain) .)) -}}
{{- fail (printf "tenant: hostname %q is under 2143.me but not under %s.%s; platform names (argo, bao, net, whoami, ...) and other tenants' names are reserved" . $.Values.tenant $.Values.domain) -}}
{{- end -}}
{{- end -}}
{{- $dns01Listeners := dict -}}
{{- range .Values.dns01Hostnames -}}
{{- if not (regexMatch "^([*][.])?[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$" .) -}}
{{- fail (printf "tenant: dns01Hostnames entry %q must be a lowercase DNS name or a wildcard like *.example.com" .) -}}
{{- end -}}
{{- if or (eq (trimPrefix "*." .) "2143.me") (hasSuffix ".2143.me" (trimPrefix "*." .)) -}}
{{- fail (printf "tenant: dns01Hostnames entry %q is under 2143.me; wildcardTLS owns *.<tenant>.<domain>" .) -}}
{{- end -}}
{{- $listener := include "tenant.dns01ListenerName" . -}}
{{- if and (hasKey $dns01Listeners $listener) (ne (get $dns01Listeners $listener) .) -}}
{{- fail (printf "tenant: dns01Hostnames entries %q and %q map to the same listener" (get $dns01Listeners $listener) .) -}}
{{- end -}}
{{- $_ := set $dns01Listeners $listener . -}}
{{- end -}}
{{- if ne (len (uniq .Values.dns01Hostnames)) (len .Values.dns01Hostnames) -}}
{{- fail "tenant: dns01Hostnames entries must be unique" -}}
{{- end -}}
{{- if not (has .Values.dns01KeyAlgorithm (list "" "ECDSA")) -}}
{{- fail (printf "tenant: dns01KeyAlgorithm %q must be \"\" or \"ECDSA\"" .Values.dns01KeyAlgorithm) -}}
{{- end -}}
{{- if and .Values.scaleToZero.hostnames (not (and .Values.scaleToZero.enabled .Values.wildcardTLS)) -}}
{{- fail "tenant: scaleToZero.hostnames needs scaleToZero.enabled and wildcardTLS" -}}
{{- end -}}
{{- range .Values.egress.extra -}}
{{- if not (and .cidr (regexMatch "^([0-9]{1,3}[.]){3}[0-9]{1,3}/[0-9]{1,2}$" (toString .cidr))) -}}
{{- fail (printf "tenant: egress.extra needs an IPv4 cidr and at least one port (got cidr %v)" .cidr) -}}
{{- end -}}
{{- if not (and .ports (gt (len .ports) 0)) -}}
{{- fail (printf "tenant: egress.extra needs an IPv4 cidr and at least one port (got ports %v for %s)" .ports .cidr) -}}
{{- end -}}
{{- range .ports -}}
{{- if not (and (kindIs "float64" .) (eq (float64 (int .)) .) (ge (int .) 1) (le (int .) 65535)) -}}
{{- fail (printf "tenant: egress.extra port %v for %s must be an integer from 1 to 65535" . $.Values.tenant) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range .Values.scaleToZero.hostnames -}}
{{- if not (has . $.Values.hostnames) -}}
{{- fail (printf "tenant: scaleToZero.hostnames entry %q must also be in hostnames" .) -}}
{{- end -}}
{{- if or (eq . "2143.me") (hasSuffix ".2143.me" .) -}}
{{- fail (printf "tenant: scaleToZero.hostnames entry %q is under 2143.me; names under <tenant>.<domain> are already covered by the wildcard, and other 2143.me names are platform-owned" .) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* Pocket ID group that owns the tenant (no oidc: prefix). */ -}}
{{- define "tenant.group" -}}
{{- default (printf "tenant-%s-admin" .Values.tenant) .Values.oidcGroup -}}
{{- end -}}

{{- /* Repositories the tenant may deploy from, as a YAML list (fromYamlArray). */ -}}
{{- define "tenant.repos" -}}
{{- if .Values.repos -}}
{{- toYaml .Values.repos -}}
{{- else -}}
{{- toYaml (list (printf "https://github.com/2143-Labs/tenant-%s.git" .Values.tenant)) -}}
{{- end -}}
{{- end -}}

{{- /* The size's quota with per-key overrides, as YAML (fromYaml). */ -}}
{{- define "tenant.quota" -}}
{{- toYaml (mergeOverwrite (deepCopy (index .Values.sizes .Values.size).quota) (.Values.quota | default dict)) -}}
{{- end -}}

{{- /* The size's LimitRange with per-key overrides, as YAML (fromYaml). */ -}}
{{- define "tenant.limitRange" -}}
{{- toYaml (mergeOverwrite (deepCopy (index .Values.sizes .Values.size).limitRange) (.Values.limitRange | default dict)) -}}
{{- end -}}

{{- define "tenant.argoNamespace" -}}
{{- printf "t-%s-argo" .Values.tenant -}}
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

{{- /* Gateway for concrete hostnames on a wildcardTLS tenant (HTTP-01 issuer). */ -}}
{{- define "tenant.hostsGatewayName" -}}
{{- printf "t-%s-hosts" .Values.tenant -}}
{{- end -}}

{{- /* Listener and Secret names are derived from the hostname and must stay unique. */ -}}
{{- define "tenant.hostSlug" -}}
{{- $h := lower . -}}
{{- $h = regexReplaceAll "[^a-z0-9]+" $h "-" -}}
{{- trimSuffix "-" (trimPrefix "-" $h) -}}
{{- end -}}

{{- /* HTTPS listeners for .Values.hostnames, one per name, own HTTP-01 Secret each. */ -}}
{{- define "tenant.hostListeners" -}}
{{- range $h := .Values.hostnames }}
{{- $slug := include "tenant.hostSlug" $h }}
{{- if gt (len $slug) 45 }}
{{- fail (printf "tenant: hostname %q is too long for a listener name; shorten it" $h) }}
{{- end }}
- name: {{ printf "host-%s" $slug | quote }}
  hostname: {{ $h | quote }}
  port: {{ $.Values.edge.httpsPort }}
  protocol: HTTPS
  tls:
    mode: Terminate
    certificateRefs:
      - group: ""
        kind: Secret
        name: {{ printf "%s-tls" $slug | quote }}
  allowedRoutes:
    namespaces:
      from: Selector
      selector:
        matchLabels:
          2143.me/tenant: {{ $.Values.tenant | quote }}
{{- end }}
{{- end -}}

{{- /* Gateway for dns01Hostnames (native DNS-01 issuer). */ -}}
{{- define "tenant.dns01GatewayName" -}}
{{- printf "t-%s-dns01" .Values.tenant -}}
{{- end -}}

{{- /* Listener name for one dns01Hostnames entry: a wildcard *.B keeps
   dns01-<slug(B)> (the name it had when only wildcards were allowed), a
   concrete name H gets dns01-host-<slug(H)>. The Secret is t-<tenant>-<listener>-tls. */ -}}
{{- define "tenant.dns01ListenerName" -}}
{{- if hasPrefix "*." . -}}
{{- printf "dns01-%s" (include "tenant.hostSlug" (trimPrefix "*." .)) -}}
{{- else -}}
{{- printf "dns01-host-%s" (include "tenant.hostSlug" .) -}}
{{- end -}}
{{- end -}}

{{- /* HTTPS listeners for .Values.dns01Hostnames, one per name (wildcard or
   concrete), own DNS-01 Secret each. The t-<tenant>-dns01- prefix keeps the
   Secret apart from the hostListeners' <slug>-tls Secrets for the same name. */ -}}
{{- define "tenant.dns01Listeners" -}}
{{- range $h := .Values.dns01Hostnames }}
{{- $slug := include "tenant.hostSlug" (trimPrefix "*." $h) -}}
{{- if gt (len $slug) 45 }}
{{- fail (printf "tenant: dns01Hostnames entry %q is too long for a listener name; shorten it" $h) }}
{{- end }}
{{- $listener := include "tenant.dns01ListenerName" $h }}
- name: {{ $listener | quote }}
  hostname: {{ $h | quote }}
  port: {{ $.Values.edge.httpsPort }}
  protocol: HTTPS
  tls:
    mode: Terminate
    certificateRefs:
      - group: ""
        kind: Secret
        name: {{ printf "t-%s-%s-tls" $.Values.tenant $listener | quote }}
  allowedRoutes:
    namespaces:
      from: Selector
      selector:
        matchLabels:
          2143.me/tenant: {{ $.Values.tenant | quote }}
{{- end }}
{{- end -}}

{{- /* Labels of the platform-run registry (templates/registry.yaml). Never
   tenant.labels: no tenant policy may apply to the registry. */ -}}
{{- define "tenant.registryLabels" -}}
app.kubernetes.io/name: registry
app.kubernetes.io/managed-by: cloud-argo
app.kubernetes.io/part-of: {{ printf "tenant-%s" .Values.tenant | quote }}
2143.me/registry-tenant: {{ .Values.tenant | quote }}
{{- end -}}
