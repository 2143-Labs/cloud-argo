#!/usr/bin/env bash
# Create (or reconcile) one friend tenant inside OpenBao.
#
# Usage:
#   kubectl -n openbao cp charts/tenant/files/bao-tenant.sh openbao-0:/tmp/bao-tenant.sh
#   kubectl -n openbao exec -it openbao-0 -- \
#     env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt sh /tmp/bao-tenant.sh <tenant>
#
# (or run it from a workstation with the bao CLI against a port-forward).
# BAO_TOKEN, BAO_OIDC_CLIENT_ID and BAO_OIDC_CLIENT_SECRET may be supplied as
# environment variables to skip the prompts.
#
# The tenant chart runs this script as the Sync hook Job bao-tenant-<tenant>
# (charts/tenant/templates/openbao-job.yaml), which sets:
#   BAO_K8S_ROLE=tenant-provisioner  log in with the pod's ServiceAccount token
#                                    through the root kubernetes auth role
#   BAO_OIDC_SECRET_FROM_KV=1        read the cloud-openbao client secret from
#                                    platform/openbao/tenant-oidc (key
#                                    clientSecret), stored by bao-bootstrap.sh
#   REGISTRY_HOST=registry.<t>.<d>   only with registry.enabled: create the
#                                    registry credentials (see the end)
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
#     the auth mounts, roles and policies stay owner-only, with one narrow
#     exception: CI login roles (next item)
#   * JWT auth `github-actions/` trusting GitHub Actions' OIDC tokens, JWT
#     auth `forgejo-actions/` trusting Forgejo Actions' on git.2143.me, and
#     policy `github-ci` (read kv/registry and kv/ci/*). The tenant writes the
#     roles, one per repository and branch; tenant-admin only accepts roles
#     that grant github-ci (see the policy below and docs/tenancy.md)
#
# It is idempotent: re-running rewrites the same objects. The one exception is
# the registry credentials, which are created once and never overwritten.
set -euo pipefail

if [ $# -lt 1 ] || [ -z "${1:-}" ]; then
  echo "usage: bao-tenant.sh <tenant> [pocket-id-group]" >&2
  exit 2
fi
TENANT="$1"
if ! printf '%s' "$TENANT" | grep -Eq '^[a-z0-9]+$'; then
  echo "error: tenant must match ^[a-z0-9]+$" >&2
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

# Namespace creation and lookup must happen at the root namespace; a leftover
# BAO_NAMESPACE from the caller's shell would silently target the wrong place.
# The kubernetes login and the client-secret read below are root-namespace too.
unset BAO_NAMESPACE

# In-cluster run (the tenant chart's Job): log in as the pod's ServiceAccount.
if [ -z "${BAO_TOKEN:-}" ] && [ -n "${BAO_K8S_ROLE:-}" ]; then
  BAO_TOKEN="$(bao write -field=token auth/kubernetes/login role="$BAO_K8S_ROLE" \
    jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)"
  export BAO_TOKEN
fi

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

# The cloud-openbao client secret, stored once by bao-bootstrap.sh.
if [ -z "${BAO_OIDC_CLIENT_SECRET:-}" ] && [ "${BAO_OIDC_SECRET_FROM_KV:-0}" = 1 ]; then
  BAO_OIDC_CLIENT_SECRET="$(bao kv get -mount=platform -field=clientSecret openbao/tenant-oidc)"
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
#
# The one exception: roles under auth/github-actions/role/ and
# auth/forgejo-actions/role/, so a tenant can let its own repositories'
# workflows read kv/registry and kv/ci/*. The
# parameter lists make every such role harmless:
#   * role_type must be jwt (no OIDC redirect flow) and bound_audiences this
#     server, so a token minted for another service never logs in here;
#   * bound_subject is required and must start with "repo:", so each role
#     names one repository and ref; bound_claims can only narrow it further;
#   * token_policies must be exactly github-ci; `policies`, token_period,
#     token_type and token_bound_cidrs are refused, and the mount caps every
#     token at 15 minutes;
#   * the mount's config (issuer, JWKS) and tuning stay owner-only.
# Values are matched as strings, so tenants write roles with `key=value`
# arguments; a JSON list is refused. OpenBao also checks required_parameters
# on reads, so a tenant cannot read a role back: list, rewrite or delete it.
bao policy write tenant-admin - >/dev/null <<'POLICY'
path "kv/*" {
  capabilities = ["create", "read", "update", "delete", "list", "patch"]
}
path "sys/mounts" {
  capabilities = ["read"]
}
path "auth/github-actions/role/*" {
  capabilities = ["create", "update", "delete", "list"]
  required_parameters = ["role_type", "bound_audiences", "bound_subject", "user_claim", "token_policies"]
  allowed_parameters = {
    "role_type"               = ["jwt"]
    "bound_audiences"         = ["https://bao.cloud.2143.me"]
    "bound_subject"           = ["repo:*"]
    "user_claim"              = []
    "bound_claims"            = []
    "bound_claims_type"       = []
    "claim_mappings"          = []
    "token_policies"          = ["github-ci"]
    "token_ttl"               = []
    "token_max_ttl"           = []
    "token_explicit_max_ttl"  = []
    "token_num_uses"          = []
    "token_no_default_policy" = []
  }
}
path "auth/forgejo-actions/role/*" {
  capabilities = ["create", "update", "delete", "list"]
  required_parameters = ["role_type", "bound_audiences", "bound_subject", "user_claim", "token_policies"]
  allowed_parameters = {
    "role_type"               = ["jwt"]
    "bound_audiences"         = ["https://bao.cloud.2143.me"]
    "bound_subject"           = ["repo:*"]
    "user_claim"              = []
    "bound_claims"            = []
    "bound_claims_type"       = []
    "claim_mappings"          = []
    "token_policies"          = ["github-ci"]
    "token_ttl"               = []
    "token_max_ttl"           = []
    "token_explicit_max_ttl"  = []
    "token_num_uses"          = []
    "token_no_default_policy" = []
  }
}
POLICY
say "policy tenant-admin: written (kv/, github-actions and forgejo-actions roles)"

# Redirect URIs: the namespace-prefixed API path (CLI and direct API logins),
# the root UI path, the UI path with ?namespace= (what the UI sends for a
# namespaced login, ui/app/adapters/role-jwt.js in OpenBao 2.6.2; without it a
# tenant's UI login fails with "Missing auth_url"), and the CLI's local
# listener.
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
    "https://bao.cloud.2143.me/ui/vault/auth/oidc/oidc/callback?namespace=${BAO_NS}",
    "http://localhost:8250/oidc/callback"
  ],
  "token_policies": ["tenant-admin"],
  "token_ttl": "1h",
  "token_max_ttl": "1h"
}
ROLE
say "auth oidc/role/tenant: written (group ${GROUP} -> tenant-admin)"

# --- GitHub Actions (JWT) --------------------------------------------------
# Workflows log in with the OIDC token GitHub mints for each job
# (`permissions: id-token: write`, audience https://bao.cloud.2143.me). The
# tenant writes the roles; this script owns the mount, its issuer and the
# policy a role may grant. Tokens live 5 minutes by default, 15 at most.
if bao auth list | awk '{print $1}' | grep -qx 'github-actions/'; then
  say "auth github-actions/: present"
else
  bao auth enable -path=github-actions -default-lease-ttl=5m -max-lease-ttl=15m jwt >/dev/null
  say "auth github-actions/: enabled"
fi
# Re-applied on every run, so a mount tuned by hand returns to these limits.
bao write sys/auth/github-actions/tune default_lease_ttl=5m max_lease_ttl=15m >/dev/null
bao write auth/github-actions/config \
  oidc_discovery_url=https://token.actions.githubusercontent.com \
  bound_issuer=https://token.actions.githubusercontent.com >/dev/null
say "auth github-actions/config: written (issuer token.actions.githubusercontent.com, ttl 5m/15m)"

bao policy write github-ci - >/dev/null <<'POLICY'
path "kv/data/registry" {
  capabilities = ["read"]
}
path "kv/data/ci/*" {
  capabilities = ["read"]
}
POLICY
say "policy github-ci: written (read kv/registry, kv/ci/*)"

# --- Forgejo Actions (JWT) -------------------------------------------------
# The same contract as github-actions/ for workflows on git.2143.me: a job
# with `enable-openid-connect: true` mints a token (issuer
# https://git.2143.me/api/actions, audience https://bao.cloud.2143.me) and
# logs in here. Forgejo (repos with Actions enabled after v16) sets sub to
# repo:<owner>-<ownerID>/<repo>-<repoID>:ref:<ref>; the ids are on
# /api/v1/repos/<owner>/<repo> (.owner.id, .id). The tenant writes the
# roles; tenant-admin holds them to github-ci. The config write below needs
# git.2143.me (home); if it is down, the previous config is kept and the
# sync goes on.
if bao auth list | awk '{print $1}' | grep -qx 'forgejo-actions/'; then
  say "auth forgejo-actions/: present"
else
  bao auth enable -path=forgejo-actions -default-lease-ttl=5m -max-lease-ttl=15m jwt >/dev/null
  say "auth forgejo-actions/: enabled"
fi
bao write sys/auth/forgejo-actions/tune default_lease_ttl=5m max_lease_ttl=15m >/dev/null
if bao write auth/forgejo-actions/config \
  oidc_discovery_url=https://git.2143.me/api/actions \
  bound_issuer=https://git.2143.me/api/actions >/dev/null; then
  say "auth forgejo-actions/config: written (issuer git.2143.me/api/actions, ttl 5m/15m)"
else
  say "auth forgejo-actions/config: NOT written (git.2143.me unreachable); previous config kept"
fi

# --- Example secrets -------------------------------------------------------
# Two placeholder keys that show tenants where things go: kv/demo for app
# secrets (read by pods through an ExternalSecret) and kv/ci/demo for values
# GitHub or Forgejo Actions may read (policy github-ci). Created once, never overwritten,
# like kv/registry; the values are not secret. A tenant that removes one with
# `bao kv metadata delete` gets it back on the next sync.
kv_example() {
  if bao kv metadata get -mount=kv "$1" >/dev/null 2>&1; then
    say "kv/$1: present"
  else
    bao kv put -mount=kv -cas=0 "$1" "EXAMPLE=$2" >/dev/null
    say "kv/$1: created (example)"
  fi
}
kv_example demo "App secrets go under kv/<app>; pods read them with an ExternalSecret (README, Secrets). Not readable by CI."
kv_example ci/demo "Values GitHub or Forgejo Actions may read go under kv/ci/<name> (README, CI). Never put app secrets here."

# --- Registry credentials (REGISTRY_HOST set: registry.enabled) -------------
# Created once, never overwritten: `-cas=0` only writes a key that has no
# version yet, and the provisioner policy grants `create` without `update` on
# these paths. platform/registry-<tenant>/zot holds the push, pull and cleaner
# passwords (the registry's ExternalSecrets render zot's htpasswd from them);
# the tenant's kv/registry gets the host and the push and pull users. To
# rotate, the owner deletes both keys' metadata and syncs (docs/tenancy.md).
# Values travel in JSON on stdin, never in argv.
if [ -n "${REGISTRY_HOST:-}" ]; then
  unset BAO_NAMESPACE
  reg="registry-${TENANT}/zot"
  rand() { head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

  if bao kv metadata get -mount=platform "$reg" >/dev/null 2>&1; then
    say "platform/${reg}: present"
  else
    printf '{"pushPassword":"%s","pullPassword":"%s","cleanerPassword":"%s"}' \
      "$(rand)" "$(rand)" "$(rand)" |
      bao kv put -mount=platform -cas=0 "$reg" - >/dev/null
    say "platform/${reg}: generated"
  fi

  if bao kv metadata get -namespace="$BAO_NS" -mount=kv registry >/dev/null 2>&1; then
    say "kv/registry in ${BAO_NS}: present"
  else
    push="$(bao kv get -mount=platform -field=pushPassword "$reg")"
    pull="$(bao kv get -mount=platform -field=pullPassword "$reg")"
    printf '{"registry":"%s","pushUser":"%s-push","pushPassword":"%s","pullUser":"%s-pull","pullPassword":"%s"}' \
      "$REGISTRY_HOST" "$TENANT" "$push" "$TENANT" "$pull" |
      bao kv put -namespace="$BAO_NS" -mount=kv -cas=0 registry - >/dev/null
    unset push pull
    say "kv/registry in ${BAO_NS}: written from platform/${reg}"
  fi
fi

say "Tenant ${TENANT} is configured in OpenBao namespace ${BAO_NS}."
say "GitHub Actions log in at auth/github-actions, Forgejo Actions at auth/forgejo-actions, in ${BAO_NS}, through roles the tenant writes (docs/tenancy.md, CI)."
say "Members of Pocket ID group ${GROUP} sign in at https://bao.cloud.2143.me/ui/ (namespace ${BAO_NS}, method OIDC, role tenant)."
