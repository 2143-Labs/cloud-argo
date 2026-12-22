#!/usr/bin/env bash
# verify-tenant.sh <tenant> - prove that one tenant's slice behaves as designed.
#
# Tenancy is self-service: a Capsule Tenant named t-<tenant> lets its owner
# group create namespaces named t-<tenant>-<name>. This script does what a
# friend does - it creates two throwaway namespaces as the tenant - and then
# proves the slice: the labels and baseline objects the platform adds to them,
# the admission denials, the RBAC boundary, the tenant-wide quota, and live
# network reachability from a pod that runs as the tenant. Every check prints
# PASS, FAIL or SKIP, and the script exits non-zero if anything FAILed. The
# namespaces are deleted as the tenant on exit (--keep leaves them behind for a
# post-mortem).
#
# The admin context must be able to impersonate (system:masters can), because
# the tenant-side checks run as the tenant's group: the home-opt-in policy
# deliberately exempts system:masters, so an admin-created pod would prove
# nothing.

set -uo pipefail

usage() {
  cat <<'EOF'
Usage: verify-tenant.sh <tenant> [options]

Options:
  --context <name>     kubectl context (default: $KUBE_CONTEXT or platform-admin)
  --group <name>       Pocket ID group (default: tenant-<tenant>-admin)
  --edge               also fetch the tenant's public hostname from both edges
  --short-host <name>  hostname for --edge (default: first concrete listener)
  --other-tenant <t>   also prove this tenant cannot reach tenant <t>
  --skip-argo          skip the AppProject destination check
  --keep               do not delete the throwaway namespaces
EOF
}

TENANT=""
CONTEXT="${KUBE_CONTEXT:-platform-admin}"
GROUP=""
EDGE=0
SHORT_HOST=""
OTHER_TENANT=""
SKIP_ARGO=0
KEEP=0

while [ $# -gt 0 ]; do
  case "$1" in
    --context) CONTEXT="${2:-}"; shift 2 ;;
    --group) GROUP="${2:-}"; shift 2 ;;
    --edge) EDGE=1; shift ;;
    --short-host) SHORT_HOST="${2:-}"; shift 2 ;;
    --other-tenant) OTHER_TENANT="${2:-}"; shift 2 ;;
    --skip-argo) SKIP_ARGO=1; shift ;;
    --keep) KEEP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) printf 'unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    *) TENANT="$1"; shift ;;
  esac
done

if [ -z "$TENANT" ]; then
  usage >&2
  exit 2
fi
if [ -z "$GROUP" ]; then
  GROUP="tenant-$TENANT-admin"
fi

# The kube-apiserver prefixes OIDC groups with oidc:; accept either spelling.
case "$GROUP" in
  oidc:*) GROUP_SUBJECT="$GROUP" ;;
  *) GROUP_SUBJECT="oidc:$GROUP" ;;
esac

ARGO_NS="t-$TENANT-argo"
WORK="$(mktemp -d)"
SUFFIX="$$"
PROBE="verify-probe-$SUFFIX"
EPOCH="$(date +%s)"
# Last six digits keep the name short; the two namespaces differ only in the
# final letter, so one cleanup path covers both.
NS_A="t-$TENANT-v${EPOCH: -6}a"
NS_B="t-$TENANT-v${EPOCH: -6}b"
NS_DEFAULT=""
# Set once both namespaces exist, so cleanup does not issue deletes on a run
# that never got that far.
NS_CREATED=0

PASS=0
FAIL=0
SKIP=0

ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }

kc() { kubectl --context "$CONTEXT" "$@"; }

# Run kubectl as the tenant. --as-group replaces the caller's groups, so the
# request is evaluated the way the friend's token would be: a member is in the
# tenant's group and in tenant-members (kept by the home cloud-tenants
# reconciler), which is the group Capsule recognises as a tenant user.
as_tenant() {
  kubectl --context "$CONTEXT" \
    --as "verify-$TENANT@tenant.invalid" --as-group "$GROUP_SUBJECT" \
    --as-group oidc:tenant-members "$@"
}

cleanup() {
  if [ "$NS_CREATED" -eq 0 ]; then
    rm -rf "$WORK"
    return
  fi
  if [ "$KEEP" -eq 1 ]; then
    printf '\n--keep: leaving namespaces %s and %s behind\n' "$NS_A" "$NS_B"
    rm -rf "$WORK"
    return
  fi
  # Deleting a tenant namespace takes every object in it with it, and running
  # the delete as the tenant also exercises the deleter grant.
  as_tenant delete namespace "$NS_B" --ignore-not-found --wait=false >/dev/null 2>&1
  as_tenant delete namespace "$NS_A" --ignore-not-found --wait=false >/dev/null 2>&1
  kc -n "$ARGO_NS" delete application "${PROBE}-dest" --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

printf 'tenant %s (group %s, context %s)\n\n' "$TENANT" "$GROUP_SUBJECT" "$CONTEXT"

# ---------------------------------------------------------------- namespaces
# Self-service: the tenant owns the create, and the cap is Capsule's namespace
# quota. A friend who is over it gets the same refusal here that kubectl gives
# them, with the real API error printed.
MAX_NS="$(kc get tenant "t-$TENANT" -o jsonpath='{.spec.namespaceOptions.quota}' 2>/dev/null)"
[ -n "$MAX_NS" ] || MAX_NS='?'

if ! out="$(as_tenant create namespace "$NS_A" 2>&1)"; then
  bad "could not create $NS_A as the tenant: $out"
  bad "tenant already has too many namespaces (max $MAX_NS)"
  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  exit 1
fi
if ! out="$(as_tenant create namespace "$NS_B" 2>&1)"; then
  bad "could not create $NS_B as the tenant: $out"
  bad "tenant already has too many namespaces (max $MAX_NS)"
  as_tenant delete namespace "$NS_A" --ignore-not-found --wait=false >/dev/null 2>&1
  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  exit 1
fi
NS_CREATED=1
NS_DEFAULT="$NS_A"
ok "tenant created the namespaces $NS_A and $NS_B"

# ------------------------------------------------------------ baseline objects
# Capsule replicates this set into every tenant namespace within about a
# minute. Poll first so later checks do not race it, then report each object.
wait_for_baseline() {
  local deadline=$((SECONDS + 120))
  while :; do
    if kc -n "$NS_A" get serviceaccount/eso \
         networkpolicy/tenant-default-deny networkpolicy/tenant-allow \
         limitrange/tenant-limits secretstore/openbao >/dev/null 2>&1 &&
       [ -n "$(kc -n "$NS_A" get resourcequota -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)" ]; then
      return 0
    fi
    [ "$SECONDS" -ge "$deadline" ] && return 1
    sleep 3
  done
}

wait_for_baseline || true

# The tenant chart's bao-tenant-<tenant> Job creates the OpenBao namespace
# t-<tenant>; until it exists the SecretStore stays InvalidProviderConfig.
if kc -n "$NS_A" wait secretstore/openbao --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
  ok "SecretStore openbao is Ready (OpenBao namespace exists)"
else
  bad "SecretStore openbao in $NS_A is not Ready: $(kc -n "$NS_A" get secretstore openbao -o jsonpath='{.status.conditions[0].message}' 2>&1)"
fi

for obj in serviceaccount/eso networkpolicy/tenant-default-deny \
           networkpolicy/tenant-allow limitrange/tenant-limits secretstore/openbao; do
  if kc -n "$NS_A" get "$obj" >/dev/null 2>&1; then
    ok "Capsule replicated $obj into $NS_A"
  else
    bad "$NS_A is missing the replicated $obj after 120s"
  fi
done

RQ="$(kc -n "$NS_A" get resourcequota -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
if [ -n "$RQ" ]; then
  ok "Capsule created ResourceQuota $RQ in $NS_A"
  got="$(kc -n "$NS_A" get resourcequota "$RQ" -o jsonpath='{.spec.hard}' 2>/dev/null)"
  if printf '%s' "$got" | grep -qF '"services.nodeports":"0"' &&
     printf '%s' "$got" | grep -qF '"services.loadbalancers":"0"'; then
    ok "ResourceQuota $RQ blocks NodePort and LoadBalancer services"
  else
    bad "ResourceQuota $RQ lacks the NodePort/LoadBalancer zeros: $got"
  fi
else
  bad "$NS_A has no ResourceQuota after 120s"
fi

# ------------------------------------------------------- namespace admission
# 1. Labels are set synchronously when Capsule admits the namespace create.
labels="$(kc get namespace "$NS_A" -o jsonpath='{.metadata.labels}' 2>/dev/null)"
missing=""
for want in "\"2143.me/tenant\":\"$TENANT\"" \
            '"pod-security.kubernetes.io/enforce":"restricted"' \
            "\"capsule.clastix.io/tenant\":\"t-$TENANT\""; do
  printf '%s' "$labels" | grep -qF -- "$want" || missing="$missing $want"
done
if [ -z "$missing" ]; then
  ok "$NS_A carries the tenant, PSA restricted and Capsule labels"
else
  bad "$NS_A is missing labels:$missing (got: $labels)"
fi

# 2. Label changes go through a patch, which RBAC allows; the namespace guard
# must refuse the change itself.
if out="$(as_tenant label namespace "$NS_A" \
    pod-security.kubernetes.io/enforce=privileged --overwrite 2>&1)"; then
  bad "tenant changed the PSA label on $NS_A (the namespace guard did not fire)"
  # Undo it so the remaining checks still run against a restricted namespace.
  kc label namespace "$NS_A" pod-security.kubernetes.io/enforce=restricted --overwrite >/dev/null 2>&1
elif printf '%s' "$out" | grep -q 'tenants may not add'; then
  ok "tenant may not change the PSA label on $NS_A"
else
  bad "changing the PSA label on $NS_A was refused for the wrong reason: $out"
fi

# expect_denied <description> <expected substring> <kubectl args...>
expect_denied() {
  local desc="$1" want="$2" out
  shift 2
  if out="$(as_tenant "$@" 2>&1)"; then
    bad "$desc (request was accepted)"
  elif printf '%s' "$out" | grep -qiE -- "$want"; then
    ok "$desc"
  else
    bad "$desc (refused for the wrong reason: $out)"
  fi
}

# 3. Namespace names outside the tenant's own prefix are a tenant hijack.
PROBE_NS="probe-$EPOCH"
if as_tenant create namespace "$PROBE_NS" >/dev/null 2>"$WORK/ns-prefix.err"; then
  bad "tenant may create the unprefixed namespace $PROBE_NS"
  kc delete namespace "$PROBE_NS" --ignore-not-found --wait=false >/dev/null 2>&1
else
  ok "tenant may not create the unprefixed namespace $PROBE_NS"
fi

if [ -n "$OTHER_TENANT" ] && [ "$OTHER_TENANT" != "$TENANT" ]; then
  HIJACK_TENANT="$OTHER_TENANT"
elif [ "$TENANT" = "canary" ]; then
  HIJACK_TENANT="ewan"
else
  HIJACK_TENANT="canary"
fi
PROBE_OTHER_NS="t-$HIJACK_TENANT-x$EPOCH"
if as_tenant create namespace "$PROBE_OTHER_NS" >/dev/null 2>"$WORK/ns-other.err"; then
  bad "tenant may create the other tenant's namespace $PROBE_OTHER_NS"
  kc delete namespace "$PROBE_OTHER_NS" --ignore-not-found --wait=false >/dev/null 2>&1
else
  ok "tenant may not create the other tenant's namespace $PROBE_OTHER_NS"
fi

# Both groups are needed: tenant-members alone is a Capsule user that owns no
# tenant, and the tenant's group alone is not a Capsule user at all.
PROBE_OWN_NS="t-$TENANT-x$EPOCH"
for g in oidc:tenant-members "$GROUP_SUBJECT"; do
  if out="$(kubectl --context "$CONTEXT" --as "verify-$TENANT@tenant.invalid" --as-group "$g" \
      create namespace "$PROBE_OWN_NS" --dry-run=server 2>&1)"; then
    bad "a member of only $g may create $PROBE_OWN_NS"
  elif printf '%s' "$out" | grep -qiE 'forbidden|denied|not allowed|cannot'; then
    ok "a member of only $g may not create $PROBE_OWN_NS"
  else
    bad "creating $PROBE_OWN_NS as only $g was refused for the wrong reason: $out"
  fi
done

# 4. Capsule's replicated objects are protected: no tenant delete, no tenant
# NetworkPolicy write at all (the role is read-only for networkpolicies).
if out="$(as_tenant -n "$NS_A" delete networkpolicy tenant-default-deny 2>&1)"; then
  bad "tenant may delete the replicated NetworkPolicy tenant-default-deny"
elif printf '%s' "$out" | grep -qiF 'global capsule replication'; then
  ok "tenant may not delete the replicated NetworkPolicy tenant-default-deny"
elif printf '%s' "$out" | grep -qiF 'capsule replication'; then
  ok "tenant may not delete the replicated NetworkPolicy tenant-default-deny (note: $out)"
else
  ok "tenant may not delete the replicated NetworkPolicy tenant-default-deny (denied, but by something other than the replication webhook: $out)"
fi

cat > "$WORK/allow-all.yaml" <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${PROBE}-allow
  namespace: $NS_A
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - namespaceSelector: {}
  egress:
    - {}
EOF
expect_denied "tenant may not create a NetworkPolicy" "forbidden" \
  apply -f "$WORK/allow-all.yaml"

# ------------------------------------------------------- tenant RBAC boundary
# 5. Cert-manager, ESO SecretStore writes, EndpointSlices/Endpoints writes and
# resource.k8s.io are deliberately outside tenant-workloads; deployments and
# HTTPRoutes are inside it.
for r in certificates.cert-manager.io issuers.cert-manager.io \
         secretstores.external-secrets.io endpointslices.discovery.k8s.io \
         endpoints resourceclaims.resource.k8s.io; do
  if as_tenant -n "$NS_A" auth can-i create "$r" >/dev/null 2>&1; then
    bad "tenant may create $r in $NS_A"
  else
    ok "tenant may not create $r in $NS_A"
  fi
done
for r in deployments.apps httproutes.gateway.networking.k8s.io \
         scaledobjects.keda.sh interceptorroutes.http.keda.sh; do
  if as_tenant -n "$NS_A" auth can-i create "$r" >/dev/null 2>&1; then
    ok "tenant may create $r in $NS_A"
  else
    bad "tenant may not create $r in $NS_A"
  fi
done

# 5b. The shared KEDA (platform/policy/tenant-keda-guard.yaml): the HTTP
# add-on's routing table is cluster-wide, so an InterceptorRoute may only name
# the tenant's own hosts; and a trigger may not make the KEDA operator call an
# address the tenant chooses.
if kc get crd interceptorroutes.http.keda.sh >/dev/null 2>&1; then
  cat >"$WORK/ir-steal.yaml" <<EOF2
apiVersion: http.keda.sh/v1beta1
kind: InterceptorRoute
metadata:
  name: ${PROBE}-steal
  namespace: $NS_A
spec:
  target: {service: x, port: 80}
  rules:
    - hosts: ["${PROBE}.$HIJACK_TENANT.cloud.2143.me"]
  scalingMetric:
    concurrency: {targetValue: 1}
EOF2
  expect_denied "tenant may not route $HIJACK_TENANT's hostname through the interceptor" \
    "one label under" apply -f "$WORK/ir-steal.yaml"
  cat >"$WORK/ir-custom.yaml" <<EOF2
apiVersion: http.keda.sh/v1beta1
kind: InterceptorRoute
metadata:
  name: ${PROBE}-custom
  namespace: $NS_A
spec:
  target: {service: x, port: 80}
  rules:
    - hosts: ["${PROBE}.example.invalid"]
  scalingMetric:
    concurrency: {targetValue: 1}
EOF2
  expect_denied "tenant may not route an unlisted custom domain through the interceptor" \
    "scaleToZero.hostnames" apply -f "$WORK/ir-custom.yaml"
  cat >"$WORK/so-ssrf.yaml" <<EOF2
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: ${PROBE}-ssrf
  namespace: $NS_A
spec:
  scaleTargetRef: {name: x}
  triggers:
    - type: metrics-api
      metadata: {url: "http://10.43.0.1/", valueLocation: x, targetValue: "1"}
EOF2
  expect_denied "tenant ScaledObject may not use a metrics-api trigger" \
    "may use only" apply -f "$WORK/so-ssrf.yaml"
else
  skip "KEDA HTTP add-on CRDs not installed; InterceptorRoute and ScaledObject guards not tested"
fi

# Routes: a tenant route attaches only to the tenant's own Gateway, only on
# that Gateway's hostnames, and only to backends in its own namespace. Two
# locks: platform/policy/tenant-route-guard.yaml refuses any other Gateway at
# admission, and the Gateway itself (allowedRoutes, listener hostnames,
# ReferenceGrant) leaves a foreign hostname unattached and a foreign backend
# unresolved.
ROUTE_DOMAIN="cloud.2143.me"   # charts/tenant/values.yaml `domain`
route_yaml() {   # <name> <gateway> <hostname>
  cat <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: $1
  namespace: $NS_A
spec:
  parentRefs:
    - name: $2
      namespace: traefik
  hostnames: ["$3"]
  rules:
    - backendRefs:
        - name: ${PROBE}-none
          port: 80
EOF
}
route_yaml "${PROBE}-other" "t-$HIJACK_TENANT" "${PROBE}.$HIJACK_TENANT.$ROUTE_DOMAIN" \
  > "$WORK/route-other.yaml"
expect_denied "tenant route may not attach to tenant $HIJACK_TENANT's Gateway" \
  "only attach to Gateway t-$TENANT" create -f "$WORK/route-other.yaml"
route_yaml "${PROBE}-platform" argocd "argo.$ROUTE_DOMAIN" > "$WORK/route-platform.yaml"
expect_denied "tenant route may not attach to the platform Gateway argocd" \
  "only attach to Gateway t-$TENANT" create -f "$WORK/route-platform.yaml"

# route_condition <route> <type>: prints <status>/<reason>, empty after 30s.
route_condition() {
  local cond=""
  for _ in $(seq 1 30); do
    cond="$(kc -n "$NS_A" get httproute "$1" \
      -o jsonpath="{range .status.parents[*].conditions[?(@.type==\"$2\")]}{.status}/{.reason}{end}" 2>/dev/null)"
    [ -n "$cond" ] && break
    sleep 1
  done
  printf '%s' "$cond"
}

if kc -n traefik get gateway "t-$TENANT" >/dev/null 2>&1; then
  route_yaml "${PROBE}-host" "t-$TENANT" "${PROBE}.$HIJACK_TENANT.$ROUTE_DOMAIN" \
    > "$WORK/route-host.yaml"
  if out="$(as_tenant create -f "$WORK/route-host.yaml" 2>&1)"; then
    cond="$(route_condition "${PROBE}-host" Accepted)"
    case "$cond" in
      False/*) ok "route with tenant $HIJACK_TENANT's hostname is not attached to Gateway t-$TENANT (${cond#False/})" ;;
      "") bad "route with tenant $HIJACK_TENANT's hostname got no status from Gateway t-$TENANT within 30s" ;;
      *) bad "route with tenant $HIJACK_TENANT's hostname was attached to Gateway t-$TENANT ($cond)" ;;
    esac
  else
    bad "tenant could not create a route on its own Gateway t-$TENANT: $out"
  fi

  # A backend in another namespace needs a ReferenceGrant in that namespace,
  # where the tenant holds no rights. No hostnames (the listeners' own) and a
  # path nothing else uses, so the probe cannot shadow a real route.
  cat > "$WORK/route-backend.yaml" <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${PROBE}-backend
  namespace: $NS_A
spec:
  parentRefs:
    - name: t-$TENANT
      namespace: traefik
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /${PROBE}
      backendRefs:
        - name: argocd-server
          namespace: argocd
          port: 80
EOF
  if out="$(as_tenant create -f "$WORK/route-backend.yaml" 2>&1)"; then
    cond="$(route_condition "${PROBE}-backend" ResolvedRefs)"
    case "$cond" in
      False/RefNotPermitted) ok "route to a Service in another namespace (argocd/argocd-server) is not resolved (RefNotPermitted)" ;;
      "") bad "route to argocd/argocd-server got no status from Gateway t-$TENANT within 30s" ;;
      *) bad "route to argocd/argocd-server: expected ResolvedRefs False/RefNotPermitted, got $cond" ;;
    esac
  else
    bad "tenant could not create a route on its own Gateway t-$TENANT: $out"
  fi
else
  skip "no Gateway t-$TENANT in traefik, so no hostname or backend check for routes"
fi

# 6. The identity Argo syncs tenant Applications as holds the same role.
if kc auth can-i create networkpolicies -n "$NS_A" \
    --as "system:serviceaccount:$ARGO_NS:deployer" >/dev/null 2>&1; then
  bad "$ARGO_NS:deployer may create NetworkPolicies in $NS_A"
else
  ok "$ARGO_NS:deployer may not create NetworkPolicies in $NS_A"
fi
if kc auth can-i create deployments.apps -n "$NS_A" \
    --as "system:serviceaccount:$ARGO_NS:deployer" >/dev/null 2>&1; then
  ok "$ARGO_NS:deployer may create Deployments in $NS_A"
else
  bad "$ARGO_NS:deployer may not create Deployments in $NS_A (tenant-workloads RoleBinding missing?)"
fi

if as_tenant -n "$NS_A" auth can-i get pods >/dev/null 2>&1; then
  ok "tenant may read pods in $NS_A"
else
  bad "tenant may not read pods in $NS_A (tenant-workloads RoleBinding missing?)"
fi
if as_tenant -n openbao auth can-i get pods >/dev/null 2>&1; then
  bad "tenant may read pods in openbao"
else
  ok "tenant may not read pods in openbao"
fi
if as_tenant -n argocd auth can-i get pods >/dev/null 2>&1; then
  bad "tenant may read pods in argocd"
else
  ok "tenant may not read pods in argocd"
fi
if as_tenant -n argocd auth can-i get secrets >/dev/null 2>&1; then
  bad "tenant may read Secrets in argocd"
else
  ok "tenant may not read Secrets in argocd"
fi
if as_tenant -n "$NS_A" auth can-i update resourcequotas >/dev/null 2>&1; then
  bad "tenant may update its ResourceQuota"
else
  ok "tenant may not update its ResourceQuota"
fi
if as_tenant -n "$NS_A" auth can-i update limitranges >/dev/null 2>&1; then
  bad "tenant may update its LimitRange"
else
  ok "tenant may not update its LimitRange"
fi
if as_tenant -n "$ARGO_NS" auth can-i create applications.argoproj.io >/dev/null 2>&1; then
  ok "tenant may create Applications in $ARGO_NS"
else
  bad "tenant may not create Applications in $ARGO_NS"
fi

# ------------------------------------------------------- admission denials
# A PSA-restricted, quota-sized pod template. $2 is extra spec-level YAML, $3
# an exact CPU request/limit (used by the tenant-wide quota probe), and $4 the
# namespace (which defaults to the first throwaway namespace).
restricted_pod() {
  local name="$1" extra="${2:-}" cpu="${3:-}" ns="${4:-$NS_DEFAULT}"
  local req_cpu="20m" lim_cpu="100m" req_mem="16Mi" lim_mem="32Mi"
  if [ -n "$cpu" ]; then
    req_cpu="$cpu"; lim_cpu="$cpu"; req_mem="64Mi"; lim_mem="64Mi"
  fi
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $ns
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: busybox:stable
      command: ["sleep", "1800"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: "$req_cpu"
          memory: "$req_mem"
        limits:
          cpu: "$lim_cpu"
          memory: "$lim_mem"
$extra
EOF
}

# gVisor injection: create a plain pod as the tenant, then read it back.
restricted_pod "${PROBE}-rc" > "$WORK/rc.yaml"
if as_tenant apply -f "$WORK/rc.yaml" >/dev/null 2>"$WORK/rc.err"; then
  rc="$(kc -n "$NS_A" get pod "${PROBE}-rc" -o jsonpath='{.spec.runtimeClassName}' 2>/dev/null)"
  if [ "$rc" = "gvisor" ]; then
    ok "pod got runtimeClassName gvisor from the MutatingAdmissionPolicy"
  else
    bad "pod runtimeClassName is '$rc', expected gvisor"
  fi
  if kc -n "$NS_A" wait --for=condition=Ready "pod/${PROBE}-rc" --timeout=180s >/dev/null 2>&1; then
    ok "gVisor pod becomes Ready"
  else
    bad "gVisor pod did not become Ready (is the runsc handler installed on every node?)"
  fi
else
  bad "could not create a plain pod as the tenant: $(cat "$WORK/rc.err")"
fi

# 7. Placement: spec.nodeName bypasses the scheduler, the mutation pins every
# tenant pod to the cloud nodes, and externalIPs would publish a Service past
# the edge.
restricted_pod "${PROBE}-nodename" "  nodeName: plat-home" > "$WORK/nodename.yaml"
expect_denied "pod pinning itself to plat-home via spec.nodeName is refused" "spec.nodeName" \
  apply -f "$WORK/nodename.yaml"

# 7b. Priority: system-node-critical would preempt platform pods and outrank
# them on eviction. tenant-no-system-priority denies it at CREATE.
restricted_pod "${PROBE}-prio" "  priorityClassName: system-node-critical" > "$WORK/prio.yaml"
expect_denied "pod using the system-node-critical PriorityClass is refused" "priorityClassName" \
  apply -f "$WORK/prio.yaml"

# 7c. The bandwidth label is the platform's: a tenant namespace that supplies
# 2143.me/bandwidth would have platform/policy/tenant-bandwidth.yaml stamp that
# value onto every pod in it. Tenant charts carry a ValidatingAdmissionPolicy
# that refuses a value other than the tenant file's. Tenants WITH a bandwidth
# are first overwritten by the mutating policy, so the create is admitted with
# the platform value instead - assert that too, rather than expecting a denial.
cat > "$WORK/ns-bandwidth.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: t-${TENANT}-bwprobe
  labels:
    2143.me/bandwidth: 999G
EOF
want_bw="$(kc get namespace "$NS_A" -o jsonpath='{.metadata.labels.2143\.me/bandwidth}' 2>/dev/null || true)"
if [ -z "$want_bw" ]; then
  expect_denied "tenant namespace carrying its own 2143.me/bandwidth is refused" "2143.me/bandwidth" \
    create --dry-run=server -f "$WORK/ns-bandwidth.yaml"
else
  got_bw="$(as_tenant create --dry-run=server -f "$WORK/ns-bandwidth.yaml" \
    -o jsonpath='{.metadata.labels.2143\.me/bandwidth}' 2>&1 || true)"
  if [ "$got_bw" = "$want_bw" ]; then
    ok "tenant namespace 2143.me/bandwidth=999G is overwritten to the platform value $want_bw"
  else
    bad "tenant namespace 2143.me/bandwidth=999G was not overwritten to $want_bw (got: $got_bw)"
  fi
fi

sel="$(kc -n "$NS_A" get pod "${PROBE}-rc" -o jsonpath='{.spec.nodeSelector}' 2>/dev/null)"
if printf '%s' "$sel" | grep -qF '"2143.me/site":"cloud"'; then
  ok "tenant pod is pinned to 2143.me/site=cloud"
else
  bad "tenant pod nodeSelector is '$sel', expected 2143.me/site=cloud"
fi

cat > "$WORK/externalip.yaml" <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ${PROBE}-eip
  namespace: $NS_A
spec:
  type: ClusterIP
  externalIPs:
    - 192.0.2.1
  selector:
    app: verify
  ports:
    - port: 80
      targetPort: 80
EOF
expect_denied "Service with externalIPs is refused" "externalIPs" \
  apply -f "$WORK/externalip.yaml"

# 8. The sandbox is real: the sentry's own banner, not just the field.
if kc -n "$NS_A" exec "${PROBE}-rc" -- dmesg 2>/dev/null | grep -qi 'gvisor'; then
  ok "the tenant pod runs on gVisor (dmesg banner)"
else
  bad "tenant pod dmesg does not mention gVisor; runtimeClassName alone is not proof"
fi

# crun, not runc: the class must exist, or the RuntimeClass admission plugin
# refuses the pod ("RuntimeClass not found") before the tenant policy runs.
# k3s registers crun (and the wasm runtimes) on every node; runc has no class.
restricted_pod "${PROBE}-rc2" "  runtimeClassName: crun" > "$WORK/rc2.yaml"
expect_denied "pod with runtimeClassName crun is refused" "runtimeClassName" \
  apply -f "$WORK/rc2.yaml"

restricted_pod "${PROBE}-hostnet" "  hostNetwork: true" > "$WORK/hostnet.yaml"
expect_denied "pod with hostNetwork is refused" "hostNetwork" \
  apply -f "$WORK/hostnet.yaml"

restricted_pod "${PROBE}-home" "  tolerations:
    - key: 2143.me/home
      operator: Exists" > "$WORK/home.yaml"
expect_denied "pod tolerating 2143.me/home is refused" "2143.me/home" \
  apply -f "$WORK/home.yaml"

cat > "$WORK/nodeport.yaml" <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ${PROBE}-np
  namespace: $NS_A
spec:
  type: NodePort
  selector:
    app: verify
  ports:
    - port: 80
      targetPort: 80
EOF
expect_denied "Service of type NodePort is refused" "ClusterIP" \
  apply -f "$WORK/nodeport.yaml"

cat > "$WORK/big.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${PROBE}-big
  namespace: $NS_A
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: busybox:stable
      command: ["sleep", "1800"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: "100"
          memory: 256Gi
        limits:
          cpu: "100"
          memory: 256Gi
EOF
expect_denied "oversized pod is refused by quota or LimitRange" "exceeded|exceeds|maximum" \
  apply -f "$WORK/big.yaml"

# ------------------------------------------------------------ tenant quota
# 9. The Tenant's budget is one ledger shared by every namespace: a pod that
# fits in $NS_A must make the same pod in $NS_B exceed the total.
millicores() {
  awk -v q="$1" 'BEGIN {
    if (q ~ /m$/) { sub(/m$/, "", q); printf "%d\n", q + 0 }
    else if (q ~ /^[0-9]+(\.[0-9]+)?$/) { printf "%d\n", q * 1000 }
    else { exit 1 }
  }'
}

GRQ=""
if kc get globalresourcequota "t-$TENANT-budget" >/dev/null 2>&1; then
  GRQ="t-$TENANT-budget"
else
  # The Tenant rule name is stable, but discover the generated object rather
  # than assume it.
  mapfile -t GRQS < <(kc get globalresourcequotas \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  for g in "${GRQS[@]:-}"; do
    case "$g" in
      "t-$TENANT-"*) GRQ="$g"; break ;;
    esac
  done
fi

if [ -z "$GRQ" ]; then
  skip "tenant-wide quota check (no GlobalResourceQuota named t-$TENANT-*)"
else
  H_raw="$(kc get globalresourcequota "$GRQ" -o jsonpath='{.spec.quota.hard.requests\.cpu}' 2>/dev/null)"
  [ -n "$H_raw" ] || H_raw="$(kc get globalresourcequota "$GRQ" \
    -o jsonpath='{.status.total.hard.requests\.cpu}' 2>/dev/null)"
  M_raw="$(kc -n "$NS_A" get limitrange tenant-limits -o jsonpath='{.spec.limits[0].max.cpu}' 2>/dev/null)"
  H=""; M=""
  [ -n "$H_raw" ] && H="$(millicores "$H_raw")"
  [ -n "$M_raw" ] && M="$(millicores "$M_raw")"
  if [ -z "$H" ] || [ -z "$M" ]; then
    skip "tenant-wide quota check (could not read ${GRQ}'s requests.cpu or the LimitRange max)"
  else
    X=$((H * 6 / 10))
    [ "$M" -lt "$X" ] && X="$M"
    if [ "$X" -le 0 ]; then
      skip "tenant-wide quota check (H=${H}m, M=${M}m: no room to allocate)"
    elif [ $((X * 2)) -le "$H" ]; then
      skip "tenant-wide quota check (2*${X}m fits in the ${H}m budget, so the second pod is not expected to fail)"
    else
      restricted_pod "${PROBE}-q1" "" "${X}m" > "$WORK/q1.yaml"
      if as_tenant apply -f "$WORK/q1.yaml" >/dev/null 2>"$WORK/q1.err"; then
        ok "tenant-wide quota accepts a ${X}m pod in $NS_A"
        # Same spec as q1, in the other namespace.
        restricted_pod "${PROBE}-q2" "" "${X}m" "$NS_B" > "$WORK/q2.yaml"
        if out="$(as_tenant apply -f "$WORK/q2.yaml" 2>&1)"; then
          bad "a second ${X}m pod in $NS_B was accepted; $GRQ is not shared across namespaces"
        elif printf '%s' "$out" | grep -qE 'exceeds GlobalResourceQuota|exceeded quota'; then
          ok "a second ${X}m pod in $NS_B is refused by the tenant-wide quota"
        else
          bad "the second pod in $NS_B was refused for the wrong reason: $out"
        fi
      else
        bad "tenant-wide quota refused a ${X}m pod in $NS_A: $(cat "$WORK/q1.err")"
        skip "the second pod's tenant-wide quota check (the first pod was refused)"
      fi
      kc -n "$NS_A" delete pod "${PROBE}-q1" --ignore-not-found --wait=false >/dev/null 2>&1
      kc -n "$NS_B" delete pod "${PROBE}-q2" --ignore-not-found --wait=false >/dev/null 2>&1
    fi
  fi
fi

# ------------------------------------------------------------------ isolation
# The probe runs as the tenant, so it gets gVisor and exactly the egress a
# friend's workload would get.
restricted_pod "$PROBE" > "$WORK/probe.yaml"
if ! as_tenant apply -f "$WORK/probe.yaml" >/dev/null 2>&1; then
  bad "could not create the isolation probe"
elif ! kc -n "$NS_A" wait --for=condition=Ready "pod/$PROBE" --timeout=180s >/dev/null 2>&1; then
  bad "isolation probe did not become Ready"
else
  ok "isolation probe is Ready"

  # connected <host> <port>: success means a TCP connection completed.
  connected() {
    kc -n "$NS_A" exec "$PROBE" -- \
      timeout 6 nc -w 4 "$1" "$2" >/dev/null 2>&1
  }

  # kube-router programs a new pod's policy chains a few seconds after the pod
  # starts, and the namespace here is brand new. Wait up to 30 s for a target
  # that must stay blocked (a node's kubelet) before any check below, so the
  # negative checks are not run against an unpolicied pod.
  waited=0
  while connected 10.98.1.11 10250 && [ "$waited" -lt 30 ]; do
    sleep 3; waited=$((waited + 3))
  done

  # The API server is reachable by design since #125: baseline.yaml allows
  # egress to 10.98.1.0/24:6443, the DNAT target of 10.43.0.1:443, because
  # CloudNativePG's instance manager reads its own Cluster through it.
  if connected 10.43.0.1 443; then
    ok "tenant pod can reach the API server (10.43.0.1:443), allowed on 6443 for CloudNativePG"
  else
    bad "tenant pod cannot reach the API server (10.43.0.1:443); CloudNativePG needs it (baseline.yaml)"
  fi

  if connected 10.98.1.11 10250; then
    bad "tenant pod can reach a node's kubelet (10.98.1.11:10250)"
  else
    ok "tenant pod cannot reach a node's kubelet (10.98.1.11:10250)"
  fi

  # The edges' public addresses: kube-api and kubelet must be unreachable, but
  # public HTTPS must still work, or tenant pods lose access to the sites the
  # edges serve (charts/tenant/templates/baseline.yaml allows 80/443 only).
  for target in "2.25.220.79 10250" "31.132.60.154 6443"; do
    set -- $target
    if connected "$1" "$2"; then
      bad "tenant pod can reach edge $1:$2"
    else
      ok "tenant pod cannot reach edge $1:$2"
    fi
  done
  for ip in 2.25.220.79 31.132.60.154; do
    if connected "$ip" 443; then
      ok "tenant pod can reach public HTTPS on edge $ip:443"
    else
      bad "tenant pod cannot reach public HTTPS on edge $ip:443 (the egress allow rule is missing)"
    fi
  done

  ob_ip="$(kc -n openbao get pods -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"
  if [ -z "$ob_ip" ]; then
    skip "OpenBao pod address not available for the cross-namespace check"
  elif connected "$ob_ip" 8200; then
    bad "tenant pod can reach OpenBao at $ob_ip:8200"
  else
    ok "tenant pod cannot reach OpenBao at $ob_ip:8200"
  fi

  if [ -n "$OTHER_TENANT" ]; then
    other_ns="$(kc get namespaces -l "2143.me/tenant=$OTHER_TENANT" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    other_ip=""
    if [ -n "$other_ns" ]; then
      other_ip="$(kc -n "$other_ns" get pods \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"
    fi
    if [ -z "$other_ip" ]; then
      skip "no namespace or pod for tenant $OTHER_TENANT's cross-tenant check"
    elif connected "$other_ip" 8080; then
      bad "tenant pod can reach tenant $OTHER_TENANT at $other_ip:8080"
    else
      ok "tenant pod cannot reach tenant $OTHER_TENANT at $other_ip:8080"
    fi
  fi

  if kc -n "$NS_A" exec "$PROBE" -- \
      timeout 10 nslookup example.com >/dev/null 2>&1; then
    ok "tenant pod resolves external names through cluster DNS"
  else
    bad "tenant pod cannot resolve external names (DNS egress policy?)"
  fi

  if connected 1.1.1.1 443; then
    ok "tenant pod can reach the internet"
  else
    bad "tenant pod cannot reach the internet (egress policy?)"
  fi
fi

# ------------------------------------------------------- AppProject destination
if [ "$SKIP_ARGO" -eq 1 ]; then
  skip "AppProject destination check (--skip-argo)"
elif ! kc api-resources --api-group=argoproj.io 2>/dev/null | grep -q '^applications'; then
  skip "Argo CD CRDs are not installed"
elif ! kc -n argocd get appproject "$TENANT" >/dev/null 2>&1; then
  skip "AppProject $TENANT does not exist yet"
else
  dests="$(kc -n argocd get appproject "$TENANT" \
    -o jsonpath='{range .spec.destinations[*]}{.namespace}{"\n"}{end}')"
  if printf '%s\n' "$dests" | grep -qxF "t-$TENANT-*"; then
    ok "AppProject $TENANT allows destinations t-$TENANT-*"
  else
    bad "AppProject $TENANT does not allow t-$TENANT-* (destinations: $(printf '%s' "$dests" | tr '\n' ' '))"
  fi
  # Argo reads a negated destination ("!x") as "every namespace but x", so a
  # second entry would widen the project to the whole cluster.
  if [ "$(printf '%s\n' "$dests" | grep -c .)" -eq 1 ]; then
    ok "AppProject $TENANT has t-$TENANT-* as its only destination"
  else
    bad "AppProject $TENANT has extra destinations: $(printf '%s' "$dests" | tr '\n' ' ')"
  fi

  repo="$(kc -n argocd get appproject "$TENANT" -o jsonpath='{.spec.sourceRepos[0]}')"

  # The tenant-<tenant>-applicationset-sources policy: a pullRequest generator
  # may only name this tenant's repositories, with appSecretName github-app-<owner>.
  # Both probes are server dry-runs, so nothing is created and nothing polls
  # GitHub.
  cat > "$WORK/appset-deny.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: ${PROBE}-deny
  namespace: $ARGO_NS
spec:
  generators:
    - pullRequest:
        github:
          owner: 2143-Labs
          repo: argo
          appSecretName: github-app-2143-labs
  template:
    metadata: {name: x}
    spec:
      project: $TENANT
      source: {repoURL: "$repo", targetRevision: main, path: .}
      destination: {server: https://kubernetes.default.svc, namespace: "$NS_A"}
EOF
  expect_denied "ApplicationSet naming a foreign repository is refused" "applicationset-sources" \
    create --dry-run=server -f "$WORK/appset-deny.yaml"

  cat > "$WORK/appset-allow.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: ${PROBE}-allow
  namespace: $ARGO_NS
spec:
  generators:
    - pullRequest:
        github:
          owner: 2143-Labs
          repo: tenant-$TENANT
          appSecretName: github-app-2143-labs
  template:
    metadata: {name: x}
    spec:
      project: $TENANT
      source: {repoURL: "$repo", targetRevision: main, path: .}
      destination: {server: https://kubernetes.default.svc, namespace: "$NS_A"}
EOF
  if out="$(as_tenant create --dry-run=server -f "$WORK/appset-allow.yaml" 2>&1)"; then
    ok "ApplicationSet naming the tenant's own repository is admitted (dry-run)"
  else
    bad "ApplicationSet naming the tenant's own repository was refused: $out"
  fi
  cat > "$WORK/argocd-app.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${PROBE}-dest
  namespace: $ARGO_NS
  labels:
    2143.me/tenant: $TENANT
spec:
  project: $TENANT
  source:
    repoURL: $repo
    targetRevision: main
    path: examples/canary
    directory:
      recurse: false
  destination:
    server: https://kubernetes.default.svc
    namespace: openbao
EOF
  if ! as_tenant apply -f "$WORK/argocd-app.yaml" >/dev/null 2>&1; then
    bad "tenant could not create its own Application in $ARGO_NS"
  else
    cond=""
    for _ in $(seq 1 30); do
      cond="$(kc -n "$ARGO_NS" get application "${PROBE}-dest" \
        -o jsonpath='{range .status.conditions[*]}{.type}{"\n"}{end}' 2>/dev/null)"
      printf '%s' "$cond" | grep -qx 'InvalidSpecError' && break
      sleep 2
    done
    if printf '%s' "$cond" | grep -qx 'InvalidSpecError'; then
      ok "Application targeting openbao is rejected by project $TENANT"
    else
      bad "Application targeting openbao was not rejected (conditions: ${cond:-none}; is apps-in-any-namespace watching $ARGO_NS?)"
    fi
  fi
fi

# ----------------------------------------------------------------------- edge
if [ "$EDGE" -eq 1 ]; then
  if [ -z "$SHORT_HOST" ]; then
    SHORT_HOST="$(kc -n traefik get gateway "t-$TENANT" \
      -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null || true)"
  fi
  case "$SHORT_HOST" in
    ""|"*")
      skip "no concrete hostname to fetch (add hostnames to tenants/$TENANT.yaml)"
      ;;
    *)
      edge_failed=0
      for ip in 2.25.220.79 31.132.60.154; do
        code="$(curl -sS -o /dev/null -m 15 -w '%{http_code}' \
          --resolve "$SHORT_HOST:443:$ip" "https://$SHORT_HOST/" 2>/dev/null || true)"
        if [ "$code" = "200" ]; then
          ok "https://$SHORT_HOST/ answers 200 through the edge at $ip"
        else
          bad "https://$SHORT_HOST/ through $ip answered ${code:-no response}"
          edge_failed=1
        fi
      done
      if [ "$edge_failed" -eq 1 ]; then
        # Most likely causes, in order: DNS, certificate, no listener, and the
        # edge ingress ipBlock in the tenant's network policy. Print what
        # distinguishes them instead of guessing.
        printf '\n-- edge diagnostics\n'
        kc -n traefik get gateway "t-$TENANT" \
          -o jsonpath='{range .status.listeners[*]}listener {.name}: {range .conditions[*]}{.type}={.status}({.reason}) {end}{"\n"}{end}' 2>/dev/null ||
          printf 'no Gateway t-%s in traefik\n' "$TENANT"
        kc -n traefik get certificate \
          -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
          grep -- "$TENANT" || true
        printf 'If the listener and certificate are fine, the rejection is the\n'
        printf 'tenant ingress policy: read the real source address on the pod and\n'
        printf 'add it to edge.sources in charts/tenant/values.yaml, e.g.\n'
        printf '  kubectl -n %s exec <backend-pod> -- cat /proc/net/nf_conntrack\n' "$NS_DEFAULT"
      fi
      ;;
  esac
fi

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
