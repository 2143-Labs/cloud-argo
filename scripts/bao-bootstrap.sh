#!/usr/bin/env bash
# One-time (idempotent) OpenBao configuration for the platform cluster.
#
# Recommended run (interactive prompts need a TTY; the token is never on the
# command line):
#
#   kubectl -n openbao cp scripts/bao-bootstrap.sh openbao-0:/tmp/bao-bootstrap.sh
#   kubectl -n openbao exec -it openbao-0 -- \
#     env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt sh /tmp/bao-bootstrap.sh
#
# or from a workstation with the bao CLI and a port-forward to the active pod.
# All inputs can also be supplied as environment variables (BAO_TOKEN,
# BAO_OIDC_CLIENT_ID, BAO_OIDC_CLIENT_SECRET); when they are, no prompt appears.
#
# What it creates (root namespace):
#   (audit devices are NOT created here: OpenBao 2.x refuses API-created audit
#   devices; they belong in the server config `audit` stanza)
#   * kubernetes auth (in-cluster config) + one role per consumer namespace
#   * KV v2 mount `platform/`
#   * OIDC auth (Pocket ID) + role `default` for the platform-admins group
#   * policies: platform-admin, eso-<namespace>, eso-registry, openbao-snapshot,
#     tenant-provisioner, tofu-b2
#   * kubernetes role registry (ServiceAccount eso in any registry-* namespace,
#     used by every tenant registry; see eso-registry below)
#   * kubernetes role tenant-provisioner (ServiceAccount openbao/tenant-provisioner,
#     used by each tenant's bao-tenant-<tenant> Job)
#   * KV entry platform/openbao/tenant-oidc (key clientSecret): the cloud-openbao
#     client secret, which the tenant Jobs write into each tenant's OIDC mount
#
# It prints the secret paths the owner still has to seed; it never writes or
# prints a secret value.
set -euo pipefail

if ! command -v bao >/dev/null 2>&1; then
  echo "error: bao CLI not found" >&2
  exit 1
fi

: "${BAO_ADDR:?set BAO_ADDR, e.g. https://openbao-active.openbao.svc:8200}"

# Read one line from the controlling terminal without echo. Falls back to a
# hard error when there is no TTY: a secret must never be piped or echoed.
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
  BAO_TOKEN="$(prompt_hidden 'OpenBao root token: ')"
  export BAO_TOKEN
fi

# Consumer namespaces. Each name is both the Kubernetes namespace and (by
# convention) the OpenBao kubernetes-auth role name. Tenant registry namespaces
# (registry-<t>) are not listed: they share role `registry` below.
#
# cloud-dns: role `eso` in namespace cloud-dns, policy eso-cloud-dns, reading
# the DNSSEC CSK at platform/cloud-dns/dnssec. The key itself is NOT seeded by
# this script (see bao-seed-platform.sh): it is generated on workstation tmpfs
# and written over HTTPS with an OIDC session.
#
# traefik: role `eso` in namespace traefik, policy eso-traefik, reading only the
# CrowdSec bouncer key at platform/traefik/crowdsec-bouncer. traefik is here for
# that one secret, not for Traefik itself, which has no other secret store.
#
# NEVER run this script against a live server whose root token has been
# revoked: it prompts for the Pocket ID client id/secret and overwrites
# auth/oidc/config and platform/openbao/tenant-oidc, and a wrong value locks
# every human admin out (the only remaining path is a generate-root with
# recovery shares). It is a fresh-bootstrap tool only.
NAMESPACES="cert-manager argocd headscale openbao cnpg-system cloud-dns mongo livekit crowdsec traefik john2143"

say() { printf '%s\n' "$*"; }

# --- Preflight -------------------------------------------------------------
if ! bao status >/dev/null 2>&1; then
  echo "error: OpenBao at ${BAO_ADDR} is sealed or unreachable" >&2
  exit 1
fi
say "OpenBao is unsealed and reachable at ${BAO_ADDR}"

# --- Audit device ----------------------------------------------------------
# OpenBao 2.x rejects `bao audit enable` unless the server sets
# unsafe_allow_api_audit_creation (default false, CVE-2025-54997). Audit
# devices are declared in the server config instead, so only report here.
if bao audit list 2>/dev/null | grep -q '/'; then
  say "audit devices: present"
else
  say "audit devices: none (declare one in the server config audit stanza)"
fi

# --- Kubernetes auth -------------------------------------------------------
# Running inside a server pod, the auth method picks up the pod's service
# account, CA and API address automatically; only the host is set.
if bao auth list | awk '{print $1}' | grep -qx 'kubernetes/'; then
  say "auth kubernetes/: present"
else
  bao auth enable kubernetes >/dev/null
  say "auth kubernetes/: enabled"
fi
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443" >/dev/null

# --- KV v2 -----------------------------------------------------------------
# Path convention for every platform secret: platform/<namespace>/<name>.
# One mount, one subtree per namespace, so a namespace's ESO role can be
# scoped to its own prefix.
if bao secrets list | awk '{print $1}' | grep -qx 'platform/'; then
  say "secrets platform/: present (kv-v2)"
else
  bao secrets enable -path=platform -version=2 kv >/dev/null
  say "secrets platform/: enabled (kv-v2)"
fi

# --- Policies --------------------------------------------------------------
# platform-admin: the humans (Pocket ID group platform-admins). Full control.
bao policy write platform-admin - >/dev/null <<'POLICY'
path "*" {
  capabilities = ["create", "read", "update", "delete", "list", "patch", "sudo"]
}
POLICY
say "policy platform-admin: written"

# eso-<namespace>: read-only over that namespace's subtree, plus the mount
# lookup ESO performs when it validates a SecretStore (sys/mounts/<path>).
for ns in $NAMESPACES; do
  bao policy write "eso-${ns}" - >/dev/null <<POLICY
path "platform/data/${ns}/*" {
  capabilities = ["read"]
}
path "platform/metadata/${ns}/*" {
  capabilities = ["read", "list"]
}
path "sys/mounts" {
  capabilities = ["read", "list"]
}
path "sys/mounts/*" {
  capabilities = ["read", "list"]
}
POLICY
done
say "policies eso-<namespace>: written (${NAMESPACES})"

# eso-registry: the same rights for every registry-<tenant> namespace, through
# one policy templated on the caller's ServiceAccount namespace (alias metadata
# service_account_namespace, set by kubernetes auth logins), so each registry
# reads platform/registry-<tenant>/* and nothing else. No per-tenant edits.
acc="$(bao auth list | awk '$1 == "kubernetes/" {print $3}')"
if [ -z "$acc" ]; then
  echo "error: no accessor for auth kubernetes/" >&2
  exit 1
fi
sa_ns="{{identity.entity.aliases.${acc}.metadata.service_account_namespace}}"
bao policy write eso-registry - >/dev/null <<POLICY
path "platform/data/${sa_ns}/*" {
  capabilities = ["read"]
}
path "platform/metadata/${sa_ns}/*" {
  capabilities = ["read", "list"]
}
path "sys/mounts" {
  capabilities = ["read", "list"]
}
path "sys/mounts/*" {
  capabilities = ["read", "list"]
}
POLICY
say "policy eso-registry: written (templated on ${acc})"

# openbao-snapshot: exactly what `bao operator raft snapshot save` calls.
bao policy write openbao-snapshot - >/dev/null <<'POLICY'
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
POLICY
say "policy openbao-snapshot: written"

# tofu-b2: scripts/tofu-b2.sh (tofu/b2) writes each B2 key straight to the
# consumer's platform/<ns>/b2 or platform/<ns>/b2-* entry, and a tenant
# database's key to that tenant's kv/db-backup, and nothing else.
bao policy write tofu-b2 - >/dev/null <<'POLICY'
path "platform/data/+/b2" {
  capabilities = ["create", "read", "update", "delete"]
}
path "platform/data/+/b2-*" {
  capabilities = ["create", "read", "update", "delete"]
}
path "platform/metadata/+/b2" {
  capabilities = ["read", "delete"]
}
path "platform/metadata/+/b2-*" {
  capabilities = ["read", "delete"]
}
path "t-sunspot/kv/data/db-backup" {
  capabilities = ["create", "read", "update", "delete"]
}
path "t-sunspot/kv/metadata/db-backup" {
  capabilities = ["read", "delete"]
}
POLICY
say "policy tofu-b2: written"

# tenant-provisioner: what charts/tenant/files/bao-tenant.sh needs when the
# tenant chart's Job runs it, and nothing more. Root-namespace policies apply
# to child namespaces as <ns>/<path>; "+" matches exactly one whole segment,
# and only t-<tenant> namespaces exist at the first level.
bao policy write tenant-provisioner - >/dev/null <<'POLICY'
# Create and look up tenant namespaces. No delete.
path "sys/namespaces" { capabilities = ["list"] }
path "sys/namespaces/*" { capabilities = ["read", "update", "list"] }
# Inside a first-level namespace (only t-<tenant> exist): exactly what
# charts/tenant/files/bao-tenant.sh writes. "+" is one whole path segment.
path "+/sys/mounts" { capabilities = ["read"] }
path "+/sys/mounts/kv" { capabilities = ["create", "update"] }
path "+/sys/auth" { capabilities = ["read"] }
path "+/sys/auth/kubernetes" { capabilities = ["create", "update", "sudo"] }
path "+/sys/auth/oidc" { capabilities = ["create", "update", "sudo"] }
path "+/auth/kubernetes/config" { capabilities = ["create", "update"] }
path "+/auth/kubernetes/role/eso" { capabilities = ["create", "update"] }
path "+/auth/oidc/config" { capabilities = ["create", "update"] }
path "+/auth/oidc/role/tenant" { capabilities = ["create", "update"] }
path "+/sys/policies/acl/eso-read" { capabilities = ["create", "update"] }
path "+/sys/policies/acl/tenant-admin" { capabilities = ["create", "update"] }
# GitHub Actions login: the JWT mount, its tuning and config, and the one
# policy its roles may grant. The roles themselves are the tenant's.
path "+/sys/auth/github-actions" { capabilities = ["create", "update", "sudo"] }
path "+/sys/auth/github-actions/tune" { capabilities = ["update", "sudo"] }
path "+/auth/github-actions/config" { capabilities = ["create", "update"] }
path "+/sys/policies/acl/github-ci" { capabilities = ["create", "update"] }
# Forgejo Actions login: the same three paths for the forgejo-actions mount.
path "+/sys/auth/forgejo-actions" { capabilities = ["create", "update", "sudo"] }
path "+/sys/auth/forgejo-actions/tune" { capabilities = ["update", "sudo"] }
path "+/auth/forgejo-actions/config" { capabilities = ["create", "update"] }
# The cloud-openbao client secret the tenant OIDC mounts need.
path "platform/data/openbao/tenant-oidc" { capabilities = ["read"] }
# Registry credentials (registry.enabled): create once, never overwrite.
# `create` without `update` refuses any write to an existing key.
path "platform/data/registry-*" { capabilities = ["create", "read"] }
path "platform/metadata/registry-*" { capabilities = ["read"] }
path "+/kv/data/registry" { capabilities = ["create"] }
path "+/kv/metadata/registry" { capabilities = ["read"] }
# Example keys kv/demo and kv/ci/demo: created once, the same way.
path "+/kv/data/demo" { capabilities = ["create"] }
path "+/kv/metadata/demo" { capabilities = ["read"] }
path "+/kv/data/ci/demo" { capabilities = ["create"] }
path "+/kv/metadata/ci/demo" { capabilities = ["read"] }
POLICY
say "policy tenant-provisioner: written"

# --- Kubernetes auth roles -------------------------------------------------
# One role per consumer namespace, bound to ServiceAccount `eso` in that
# namespace only. Role name == namespace is the convention the SecretStores use.
for ns in $NAMESPACES; do
  bao write "auth/kubernetes/role/${ns}" \
    bound_service_account_names=eso \
    bound_service_account_namespaces="$ns" \
    policies="eso-${ns}" \
    ttl=1h >/dev/null
done
say "kubernetes roles: written (${NAMESPACES})"

# The snapshot agent authenticates as its own ServiceAccount, not as ESO.
bao write auth/kubernetes/role/openbao-snapshot \
  bound_service_account_names=openbao-snapshot \
  bound_service_account_namespaces=openbao \
  policies=openbao-snapshot \
  ttl=1h >/dev/null
say "kubernetes role openbao-snapshot: written"

# scripts/tofu-b2.sh logs in with a token of ServiceAccount openbao/tofu-b2.
bao write auth/kubernetes/role/tofu-b2 bound_service_account_names=tofu-b2 bound_service_account_namespaces=openbao policies=tofu-b2 ttl=15m >/dev/null
say "kubernetes role tofu-b2: written"

# Every tenant registry's ESO: ServiceAccount eso in any registry-* namespace
# (glob), with the templated policy eso-registry.
bao write auth/kubernetes/role/registry \
  bound_service_account_names=eso \
  bound_service_account_namespaces='registry-*' \
  policies=eso-registry \
  ttl=1h >/dev/null
say "kubernetes role registry: written (SA eso in registry-*)"

# Each tenant's bao-tenant-<tenant> Job (charts/tenant/templates/openbao-job.yaml)
# runs as ServiceAccount openbao/tenant-provisioner.
bao write auth/kubernetes/role/tenant-provisioner \
  bound_service_account_names=tenant-provisioner \
  bound_service_account_namespaces=openbao \
  policies=tenant-provisioner ttl=15m >/dev/null
say "kubernetes role tenant-provisioner: written"

# --- OIDC (Pocket ID) ------------------------------------------------------
# Client ID is public; the secret is read without echo, used, then unset.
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
# `bao write <path> -` reads a JSON object. The image has no jq, so refuse
# values that would need JSON escaping instead of escaping them by hand.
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
  "default_role": "default"
}
CONFIG
say "auth oidc/config: written"

# The tenant Jobs configure each tenant's OIDC mount with the same client, so
# they read the secret from here (stdin, never argv; no trailing newline).
printf '%s' "$BAO_OIDC_CLIENT_SECRET" | bao kv put -mount=platform openbao/tenant-oidc clientSecret=- >/dev/null
unset BAO_OIDC_CLIENT_SECRET
say "platform/openbao/tenant-oidc: stored"

# Role `default`: members of the Pocket ID group platform-admins become
# platform-admin. `bound_claims` matches membership in a list-valued claim.
# JSON body: bound_claims is a map, and Pocket ID only sends `groups` when the
# `groups` scope is requested.
bao write auth/oidc/role/default - >/dev/null <<ROLE
{
  "role_type": "oidc",
  "user_claim": "email",
  "groups_claim": "groups",
  "oidc_scopes": ["openid", "profile", "email", "groups"],
  "bound_audiences": ["${BAO_OIDC_CLIENT_ID}"],
  "bound_claims": {"groups": ["platform-admins"]},
  "allowed_redirect_uris": [
    "https://bao.cloud.2143.me/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback"
  ],
  "token_policies": ["platform-admin"],
  "token_ttl": "1h"
}
ROLE
say "auth oidc/role/default: written (group platform-admins -> platform-admin)"

# --- What the owner still has to seed -------------------------------------
cat <<'SEEDS'

Bootstrap complete. Still to seed (names and keys only; values never belong
in git):

  platform/cert-manager/desec      token
  platform/argocd/oidc             clientSecret
  platform/headscale/oidc          clientSecret

The B2 keys (platform/{openbao/b2-snapshots,cnpg-system/b2,mongo/b2}) are
written by scripts/tofu-b2.sh apply (tofu/b2), never seeded by hand.

Seed them with scripts/bao-seed-platform.sh (prompts with echo off, stores
without a trailing newline). Do not use `bao kv put key=-` by hand: it keeps
the newline Enter adds, which breaks tokens.

The root token is NOT stored here; the cloud-openbao client secret is, at
platform/openbao/tenant-oidc, for the tenant Jobs. Revoke the root token
when done: bao token revoke -self
SEEDS
