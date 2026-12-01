#!/usr/bin/env bash
# Create (or reconcile) one friend tenant inside OpenBao.
#
# Usage:
#   kubectl -n openbao cp scripts/bao-tenant.sh openbao-0:/tmp/bao-tenant.sh
#   kubectl -n openbao exec -it openbao-0 -- \
#     env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt sh /tmp/bao-tenant.sh <tenant>
#
# (or run it from a workstation with the bao CLI against a port-forward).
# BAO_TOKEN, BAO_OIDC_CLIENT_ID and BAO_OIDC_CLIENT_SECRET may be supplied as
# environment variables to skip the prompts.
#
# An optional second argument names the Pocket ID group whose members get the
# tenant's OIDC role; it must match `oidcGroup` in tenants/<tenant>.yaml and
# defaults to tenant-<tenant>:
#   sh /tmp/bao-tenant.sh timestone tenant-timestone-admin
#
# The tenant gets an OpenBao *namespace* `t-<tenant>` (OpenBao native, since
# 2.3) containing:
#   * KV v2 mount `kv/`
#   * kubernetes auth with role `eso`, bound to ServiceAccount `eso` in any
#     Kubernetes namespace matching `t-<tenant>-*` (glob verified in
#     internal/builtin/credential/kubernetes/path_login.go: StrListContainsGlob)
#   * OIDC auth with role `tenant`, bound to Pocket ID group tenant-<tenant>,
#     whose policy `tenant-admin` reads and writes `kv/` and nothing else:
#     the auth mounts, roles and policies stay owner-only
#
# It is idempotent: re-running rewrites the same objects.
set -euo pipefail

if [ $# -lt 1 ] || [ -z "${1:-}" ]; then
  echo "usage: bao-tenant.sh <tenant> [pocket-id-group]" >&2
  exit 2
fi
TENANT="$1"
if ! printf '%s' "$TENANT" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'; then
  echo "error: tenant must match ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" >&2
  exit 2
fi

GROUP="${2:-tenant-${TENANT}}"
if ! printf '%s' "$GROUP" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$'; then
  echo "error: group must match ^[A-Za-z0-9][A-Za-z0-9_.-]*$" >&2
  exit 2
fi

BAO_NS="t-${TENANT}"

if ! command -v bao >/dev/null 2>&1; then
  echo "error: bao CLI not found" >&2
  exit 1
fi
: "${BAO_ADDR:?set BAO_ADDR, e.g. https://openbao-active.openbao.svc:8200}"

# Read from the controlling terminal: this script may be fed to `sh` on stdin,
# so reading stdin would consume the script itself.
prompt_hidden() {
  local prompt="$1" value=""
  if [ ! -r /dev/tty ]; then
    echo "error: no TTY for ${prompt}; set the matching environment variable instead" >&2
    exit 1
  fi
  printf '%s' "$prompt" >/dev/tty
  stty -echo </dev/tty 2>/dev/null || true
  IFS= read -r value </dev/tty
  stty echo </dev/tty 2>/dev/null || true
  printf '\n' >/dev/tty
  printf '%s' "$value"
}

prompt_plain() {
  local prompt="$1" value=""
  if [ ! -r /dev/tty ]; then
    echo "error: no TTY for ${prompt}; set the matching environment variable instead" >&2
    exit 1
  fi
  printf '%s' "$prompt" >/dev/tty
  IFS= read -r value </dev/tty
  printf '%s' "$value"
}

if [ -z "${BAO_TOKEN:-}" ]; then
  BAO_TOKEN="$(prompt_hidden 'OpenBao root/delegated-admin token: ')"
  export BAO_TOKEN
fi

# Namespace creation and lookup must happen at the root namespace; a leftover
# BAO_NAMESPACE from the caller's shell would silently target the wrong place.
unset BAO_NAMESPACE

say() { printf '%s\n' "$*"; }

if ! bao status >/dev/null 2>&1; then
  echo "error: OpenBao at ${BAO_ADDR} is sealed or unreachable" >&2
  exit 1
fi

# --- Namespace -------------------------------------------------------------
# Namespace operations happen at the root namespace, before BAO_NAMESPACE is
# exported. `bao namespace list` prints names with a trailing slash.
if bao namespace list | awk '{print $1}' | grep -qx "${BAO_NS}/"; then
  say "namespace ${BAO_NS}: present"
else
  bao namespace create "$BAO_NS" >/dev/null
  say "namespace ${BAO_NS}: created"
fi

# Everything below this line acts inside the tenant namespace.
export BAO_NAMESPACE="$BAO_NS"
say "operating in namespace ${BAO_NS}"

# --- KV v2 -----------------------------------------------------------------
if bao secrets list | awk '{print $1}' | grep -qx 'kv/'; then
  say "secrets kv/: present (kv-v2)"
else
  bao secrets enable -path=kv -version=2 kv >/dev/null
  say "secrets kv/: enabled (kv-v2)"
fi

# --- Kubernetes auth -------------------------------------------------------
# In-cluster config, as in bao-bootstrap.sh: the pod's service account and CA
# are picked up automatically.
if bao auth list | awk '{print $1}' | grep -qx 'kubernetes/'; then
  say "auth kubernetes/: present"
else
  bao auth enable kubernetes >/dev/null
  say "auth kubernetes/: enabled"
fi
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443" >/dev/null

# eso-read: read-only over the tenant's KV. sys/mounts is needed for ESO's
# store validation, same as the platform policies.
bao policy write eso-read - >/dev/null <<'POLICY'
path "kv/data/*" {
  capabilities = ["read"]
}
path "kv/metadata/*" {
  capabilities = ["read", "list"]
}
path "sys/mounts" {
  capabilities = ["read", "list"]
}
path "sys/mounts/*" {
  capabilities = ["read", "list"]
}
POLICY
say "policy eso-read: written"

# Role `eso`: ServiceAccount eso in any t-<tenant>-* namespace. OpenBao's
# kubernetes auth matches globs in bound_service_account_namespaces, so one
# role covers t-<tenant>-web, t-<tenant>-argo and any later namespace.
bao write auth/kubernetes/role/eso \
  bound_service_account_names=eso \
  bound_service_account_namespaces="${BAO_NS}-*" \
  policies=eso-read \
  ttl=1h >/dev/null
say "kubernetes role eso: written (SA eso in ${BAO_NS}-*)"

# --- OIDC (Pocket ID) ------------------------------------------------------
if [ -z "${BAO_OIDC_CLIENT_ID:-}" ]; then
  BAO_OIDC_CLIENT_ID="$(prompt_plain 'Pocket ID client id (cloud-openbao): ')"
fi
if [ -z "${BAO_OIDC_CLIENT_SECRET:-}" ]; then
  BAO_OIDC_CLIENT_SECRET="$(prompt_hidden 'Pocket ID client secret: ')"
fi

if bao auth list | awk '{print $1}' | grep -qx 'oidc/'; then
  say "auth oidc/: present"
else
  bao auth enable oidc >/dev/null
  say "auth oidc/: enabled"
fi

# Secret via stdin, not argv: `ps` inside the pod must never show it.
# `bao write <path> -` reads a JSON object; refuse values that would need
# escaping (the image has no jq).
case "${BAO_OIDC_CLIENT_ID}${BAO_OIDC_CLIENT_SECRET}" in
  *'"'* | *[\\]*)
    echo "error: client id/secret contains a quote or backslash; set it by hand" >&2
    exit 1
    ;;
esac
bao write auth/oidc/config - >/dev/null <<CONFIG
{
  "oidc_discovery_url": "https://au.2143.me",
  "oidc_client_id": "${BAO_OIDC_CLIENT_ID}",
  "oidc_client_secret": "${BAO_OIDC_CLIENT_SECRET}",
  "default_role": "tenant"
}
CONFIG
unset BAO_OIDC_CLIENT_SECRET
say "auth oidc/config: written"

# tenant-admin: the tenant's secrets and nothing else. An allow-list, never
# path "*": inside its namespace a tenant with "*" could rewrite
# auth/kubernetes/config to point at its own server, log in as role eso, and
# receive OpenBao's own ServiceAccount token as the TokenReview bearer; that
# token may patch the OpenBao pods. So no auth/*, sys/auth*, sys/policies*,
# sys/policy*, sys/namespaces*, identity/* or auth/token/create*: the mounts,
# roles and policies this script writes stay owner-only. Token self-service
# (lookup-self, renew-self, revoke-self) comes from the namespace's default
# policy. Re-running this script rewrites the policy in place, which is how a
# namespace created with the old "*" policy is fixed.
bao policy write tenant-admin - >/dev/null <<'POLICY'
path "kv/*" {
  capabilities = ["create", "read", "update", "delete", "list", "patch"]
}
path "sys/mounts" {
  capabilities = ["read"]
}
POLICY
say "policy tenant-admin: written (kv/ only)"

# The exact callback URI for a namespaced OIDC mount is not documented; the
# namespace-prefixed API path and the root UI path are both allowed so login
# works whichever OpenBao presents. Marked UNVERIFIED in docs/openbao.md until
# a tenant login is exercised (A10).
bao write auth/oidc/role/tenant - >/dev/null <<ROLE
{
  "role_type": "oidc",
  "user_claim": "email",
  "groups_claim": "groups",
  "oidc_scopes": ["openid", "profile", "email", "groups"],
  "bound_audiences": ["${BAO_OIDC_CLIENT_ID}"],
  "bound_claims": {"groups": ["${GROUP}"]},
  "allowed_redirect_uris": [
    "https://bao.cloud.2143.me/v1/${BAO_NS}/auth/oidc/oidc/callback",
    "https://bao.cloud.2143.me/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback"
  ],
  "token_policies": ["tenant-admin"],
  "token_ttl": "1h"
}
ROLE
say "auth oidc/role/tenant: written (group ${GROUP} -> tenant-admin)"

cat <<EOF

Tenant ${TENANT} is configured. Remaining owner steps:
  1. Pocket ID: add the member to group ${GROUP}, and register these
     redirect URIs on the cloud-openbao client:
       https://bao.cloud.2143.me/v1/${BAO_NS}/auth/oidc/oidc/callback
       https://bao.cloud.2143.me/ui/vault/auth/oidc/oidc/callback
  2. Seed tenant secrets at kv/<name> inside namespace ${BAO_NS}:
       BAO_NAMESPACE=${BAO_NS} bao kv put kv/<name> <key>=-   (value on stdin)
  3. The tenant chart renders the SecretStore in each t-${TENANT}-* namespace
     with provider.namespace=${BAO_NS}, path=kv, role=eso.
EOF
