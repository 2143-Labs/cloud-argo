#!/usr/bin/env bash
# verify-tenant.sh <tenant> - prove that one tenant's slice behaves as designed.
#
# The A10 isolation proof as a script. It checks the objects the tenant chart
# created, then tries to break out of them: admission denials, RBAC boundaries,
# and live network reachability from a pod that runs as the tenant. Every check
# prints PASS, FAIL or SKIP, and the script exits non-zero if anything FAILed.
# Throwaway objects are created in the tenant's namespaces and deleted on exit
# (--keep leaves them behind for a post-mortem).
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
  --group <name>       Pocket ID group (default: tenant-<tenant>)
  --edge               also fetch the tenant's public hostname from both edges
  --short-host <name>  hostname for --edge (default: first concrete listener)
  --other-tenant <t>   also prove this tenant cannot reach tenant <t>
  --skip-argo          skip the AppProject destination check
  --keep               do not delete the throwaway objects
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
  GROUP="tenant-$TENANT"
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
NS_DEFAULT=""
# Set as soon as the first throwaway object is created, so cleanup does not
# issue deletes on a run that never got that far.
CREATED=0

PASS=0
FAIL=0
SKIP=0

ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }

kc() { kubectl --context "$CONTEXT" "$@"; }

# Run kubectl as the tenant. --as-group replaces the caller's groups, so the
# request is evaluated the way the friend's token would be.
as_tenant() {
  kubectl --context "$CONTEXT" \
    --as "verify-$TENANT@tenant.invalid" --as-group "$GROUP_SUBJECT" "$@"
}

cleanup() {
  local ns="${NS_DEFAULT:-default}"
  if [ "$KEEP" -eq 1 ]; then
    printf '\n--keep: leaving objects behind (namespaces %s, %s)\n' "$ns" "$ARGO_NS"
    return
  fi
  if [ "$CREATED" -eq 1 ]; then
    local p
    for p in "$PROBE" "${PROBE}-rc" "${PROBE}-hostnet" "${PROBE}-home" "${PROBE}-big"; do
      kc -n "$ns" delete pod "$p" --ignore-not-found --wait=false >/dev/null 2>&1
    done
    kc -n "$ns" delete service "${PROBE}-np" --ignore-not-found --wait=false >/dev/null 2>&1
    kc -n "$ARGO_NS" delete application "${PROBE}-dest" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

printf 'tenant %s (group %s, context %s)\n\n' "$TENANT" "$GROUP_SUBJECT" "$CONTEXT"

# ---------------------------------------------------------------- namespaces
mapfile -t NS_MATCHED < <(
  kc get namespaces -l "2143.me/tenant=$TENANT" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
)

if [ "${#NS_MATCHED[@]}" -eq 0 ]; then
  bad "no namespace carries 2143.me/tenant=$TENANT - has the tenant chart synced?"
  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  exit 1
fi

NS_LIST=()
for ns in "${NS_MATCHED[@]}"; do
  [ "$ns" = "$ARGO_NS" ] || NS_LIST+=("$ns")
done
if [ "${#NS_LIST[@]}" -eq 0 ]; then
  bad "only $ARGO_NS carries the tenant label; no workload namespace found"
  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  exit 1
fi
NS_DEFAULT="${NS_LIST[0]}"

printf 'workload namespaces: %s\n\n' "${NS_LIST[*]}"

for ns in "${NS_MATCHED[@]}"; do
  labels="$(kc get namespace "$ns" -o jsonpath='{.metadata.labels}')"
  if printf '%s' "$labels" | grep -q "\"2143.me/tenant\":\"$TENANT\""; then
    ok "namespace $ns carries the tenant label"
  else
    bad "namespace $ns is missing 2143.me/tenant=$TENANT"
  fi
  if printf '%s' "$labels" | grep -q '"pod-security.kubernetes.io/enforce":"restricted"'; then
    ok "namespace $ns enforces PSA restricted"
  else
    bad "namespace $ns does not enforce PSA restricted"
  fi
  if printf '%s' "$labels" | grep -q 'home-allowed'; then
    bad "namespace $ns carries a home-allowed label; tenant namespaces never may"
  else
    ok "namespace $ns has no home-allowed label"
  fi
done

# ------------------------------------------------------------------- objects
for ns in "${NS_LIST[@]}"; do
  got="$(kc -n "$ns" get resourcequota tenant-quota -o jsonpath='{.spec.hard}' 2>/dev/null)"
  if [ -z "$got" ]; then
    bad "namespace $ns has no tenant-quota ResourceQuota"
  elif printf '%s' "$got" | grep -q '"services.nodeports":"0"' &&
       printf '%s' "$got" | grep -q '"services.loadbalancers":"0"'; then
    ok "namespace $ns quota blocks NodePort and LoadBalancer services"
  else
    bad "namespace $ns quota lacks the NodePort/LoadBalancer zeros: $got"
  fi
  if kc -n "$ns" get limitrange tenant-limits >/dev/null 2>&1; then
    ok "namespace $ns has the tenant LimitRange"
  else
    bad "namespace $ns has no tenant-limits LimitRange"
  fi
  if kc -n "$ns" get networkpolicy tenant-default-deny >/dev/null 2>&1 &&
     kc -n "$ns" get networkpolicy tenant-allow >/dev/null 2>&1; then
    ok "namespace $ns has both network policies"
  else
    bad "namespace $ns is missing a network policy"
  fi
  if kc -n "$ns" get secretstore openbao >/dev/null 2>&1; then
    ok "namespace $ns has the openbao SecretStore"
  else
    bad "namespace $ns has no openbao SecretStore"
  fi
done

# ---------------------------------------------------------------------- RBAC
if as_tenant -n "$NS_DEFAULT" auth can-i get pods >/dev/null 2>&1; then
  ok "tenant may read pods in $NS_DEFAULT"
else
  bad "tenant may not read pods in $NS_DEFAULT (RoleBinding tenant-edit missing?)"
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
if as_tenant auth can-i create namespaces >/dev/null 2>&1; then
  bad "tenant may create Namespaces"
else
  ok "tenant may not create Namespaces"
fi
if as_tenant -n "$NS_DEFAULT" auth can-i update resourcequotas >/dev/null 2>&1; then
  bad "tenant may update its ResourceQuota"
else
  ok "tenant may not update its ResourceQuota"
fi
if as_tenant -n "$NS_DEFAULT" auth can-i update limitranges >/dev/null 2>&1; then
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

# A PSA-restricted, quota-sized pod template. $2 is extra spec-level YAML.
restricted_pod() {
  local name="$1" extra="${2:-}"
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $NS_DEFAULT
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
          cpu: 20m
          memory: 16Mi
        limits:
          cpu: 100m
          memory: 32Mi
$extra
EOF
}

# gVisor injection: create a plain pod as the tenant, then read it back.
restricted_pod "${PROBE}-rc" > "$WORK/rc.yaml"
CREATED=1
if as_tenant apply -f "$WORK/rc.yaml" >/dev/null 2>"$WORK/rc.err"; then
  rc="$(kc -n "$NS_DEFAULT" get pod "${PROBE}-rc" -o jsonpath='{.spec.runtimeClassName}' 2>/dev/null)"
  if [ "$rc" = "gvisor" ]; then
    ok "pod got runtimeClassName gvisor from the MutatingAdmissionPolicy"
  else
    bad "pod runtimeClassName is '$rc', expected gvisor"
  fi
  if kc -n "$NS_DEFAULT" wait --for=condition=Ready "pod/${PROBE}-rc" --timeout=180s >/dev/null 2>&1; then
    ok "gVisor pod becomes Ready"
  else
    bad "gVisor pod did not become Ready (is the runsc handler installed on every node?)"
  fi
else
  bad "could not create a plain pod as the tenant: $(cat "$WORK/rc.err")"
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
  namespace: $NS_DEFAULT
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
  namespace: $NS_DEFAULT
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
expect_denied "oversized pod is refused by quota or LimitRange" "exceeded|maximum" \
  apply -f "$WORK/big.yaml"

# ------------------------------------------------------------------ isolation
# The probe runs as the tenant, so it gets gVisor and exactly the egress a
# friend's workload would get.
restricted_pod "$PROBE" > "$WORK/probe.yaml"
if ! as_tenant apply -f "$WORK/probe.yaml" >/dev/null 2>&1; then
  bad "could not create the isolation probe"
elif ! kc -n "$NS_DEFAULT" wait --for=condition=Ready "pod/$PROBE" --timeout=180s >/dev/null 2>&1; then
  bad "isolation probe did not become Ready"
else
  ok "isolation probe is Ready"

  # connected <host> <port>: success means a TCP connection completed.
  connected() {
    kc -n "$NS_DEFAULT" exec "$PROBE" -- \
      timeout 6 nc -w 4 "$1" "$2" >/dev/null 2>&1
  }

  if connected 10.43.0.1 443; then
    bad "tenant pod can reach the API server (10.43.0.1:443)"
  else
    ok "tenant pod cannot reach the API server (10.43.0.1:443)"
  fi

  if connected 10.98.1.11 10250; then
    bad "tenant pod can reach a node's kubelet (10.98.1.11:10250)"
  else
    ok "tenant pod cannot reach a node's kubelet (10.98.1.11:10250)"
  fi

  ob_ip="$(kc -n openbao get pods -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"
  if [ -z "$ob_ip" ]; then
    skip "OpenBao pod address not available for the cross-namespace check"
  elif connected "$ob_ip" 8200; then
    bad "tenant pod can reach OpenBao at $ob_ip:8200"
  else
    ok "tenant pod cannot reach OpenBao at $ob_ip:8200"
  fi

  if [ -n "$OTHER_TENANT" ]; then
    other_ip="$(kc -n "t-$OTHER_TENANT-web" get pods \
      -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"
    if [ -z "$other_ip" ]; then
      skip "no pod in t-$OTHER_TENANT-web for the cross-tenant check"
    elif connected "$other_ip" 8080; then
      bad "tenant pod can reach tenant $OTHER_TENANT at $other_ip:8080"
    else
      ok "tenant pod cannot reach tenant $OTHER_TENANT at $other_ip:8080"
    fi
  fi

  if kc -n "$NS_DEFAULT" exec "$PROBE" -- \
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
  repo="$(kc -n argocd get appproject "$TENANT" -o jsonpath='{.spec.sourceRepos[0]}')"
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
