#!/usr/bin/env bash
# Prove what tenant-admin may do under auth/github-actions (bao-tenant.sh),
# or auth/forgejo-actions with MOUNT=forgejo-actions:
# write login roles that name one repository and grant only github-ci, and
# nothing else on that mount.
#
# Run with a short-lived tenant-admin token for one tenant namespace, never an
# admin token (an admin passes every "refused" case wrongly as FAIL):
#
#   export BAO_ADDR=https://bao.cloud.2143.me
#   export BAO_TOKEN=$(bao token create -orphan -namespace=t-canary -policy=tenant-admin -ttl=10m -field=token)
#   BAO_NAMESPACE=t-canary scripts/test-bao-ci-acl.sh
#   BAO_NAMESPACE=t-canary MOUNT=forgejo-actions scripts/test-bao-ci-acl.sh
#
# -orphan matters when the parent token came from an OIDC login: a child token
# created in t-canary inherits the parent's root-namespace identity entity, and
# OpenBao 2.6.2 then refuses it everything in t-canary (reproduced on a dev
# server). An orphan token has no entity.
#
# Prints PASS or FAIL per case and exits 1 on any FAIL. Every role it creates
# is named acl-test* and deleted before it exits.
set -uo pipefail

: "${BAO_ADDR:?set BAO_ADDR}"
: "${BAO_TOKEN:?set BAO_TOKEN to a tenant-admin token}"
: "${BAO_NAMESPACE:?set BAO_NAMESPACE, e.g. t-canary}"
export BAO_ADDR BAO_TOKEN BAO_NAMESPACE

AUD=https://bao.cloud.2143.me
SUB='repo:x@1/y@2:ref:refs/heads/main'
MOUNT="${MOUNT:-github-actions}"
ROLES="auth/$MOUNT/role"
fails=0

policies="$(bao token lookup -field=policies 2>&1)"
case "$policies" in
  *tenant-admin*) ;;
  *) echo "error: token policies are '$policies'; want a tenant-admin token" >&2; exit 2 ;;
esac
case "$policies" in
  *root* | *platform-admin*) echo "error: token has '$policies'; use a tenant-admin-only token" >&2; exit 2 ;;
esac

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; fails=$((fails + 1)); }

# allowed <name> <cmd...>: must succeed.
allowed() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then pass "$name"; else fail "$name" "$out"; fi
}

# refused <name> <cmd...>: must fail with "permission denied". Any other
# failure (a typo, a server error) is a FAIL too, so a refusal is real.
refused() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    fail "$name (was accepted)"
  elif printf '%s' "$out" | grep -q 'permission denied'; then
    pass "$name"
  else
    fail "$name (failed, but not with permission denied)" "$out"
  fi
}

cleanup() {
  local r
  for r in $(bao list -format=json "$ROLES" 2>/dev/null | tr -d '[]", ' | tr '\n' ' '); do
    case "$r" in acl-test*) bao delete "$ROLES/$r" >/dev/null 2>&1 ;; esac
  done
}
trap cleanup EXIT

ok=(role_type=jwt user_claim=repository "bound_audiences=$AUD" "bound_subject=$SUB" token_policies=github-ci token_ttl=5m)

# --- Allowed -----------------------------------------------------------------
allowed "write a repository-bound role" bao write "$ROLES/acl-test" "${ok[@]}"
if bao list "$ROLES" 2>/dev/null | grep -qx acl-test; then pass "list shows it"; else fail "list shows it"; fi
# bound_claims is a map, so this form needs a JSON body; the constrained
# fields stay plain strings in it.
allowed "rewrite it with bound_claims (JSON body)" bao write "$ROLES/acl-test" - <<JSON
{"role_type":"jwt","user_claim":"repository","bound_audiences":"$AUD","bound_subject":"$SUB","token_policies":"github-ci","bound_claims":{"ref":"refs/heads/main"}}
JSON
allowed "delete it" bao delete "$ROLES/acl-test"

# --- Refused: roles ----------------------------------------------------------
refused "role without bound_subject" bao write "$ROLES/acl-test-1" role_type=jwt user_claim=repository "bound_audiences=$AUD" token_policies=github-ci
refused "bound_subject=*" bao write "$ROLES/acl-test-2" role_type=jwt user_claim=repository "bound_audiences=$AUD" 'bound_subject=*' token_policies=github-ci
refused "bound_audiences=other" bao write "$ROLES/acl-test-3" role_type=jwt user_claim=repository bound_audiences=other "bound_subject=$SUB" token_policies=github-ci
refused "token_policies=tenant-admin" bao write "$ROLES/acl-test-4" role_type=jwt user_claim=repository "bound_audiences=$AUD" "bound_subject=$SUB" token_policies=tenant-admin
refused "token_policies=github-ci,default" bao write "$ROLES/acl-test-5" role_type=jwt user_claim=repository "bound_audiences=$AUD" "bound_subject=$SUB" token_policies=github-ci,default
refused "extra policies=tenant-admin" bao write "$ROLES/acl-test-6" "${ok[@]}" policies=tenant-admin
refused "extra token_period=1h" bao write "$ROLES/acl-test-7" "${ok[@]}" token_period=1h
refused "role_type=oidc" bao write "$ROLES/acl-test-8" role_type=oidc user_claim=repository "bound_audiences=$AUD" "bound_subject=$SUB" token_policies=github-ci
refused "role as a JSON body with a list" bao write "$ROLES/acl-test-9" - <<JSON
{"role_type":"jwt","user_claim":"repository","bound_audiences":["$AUD"],"bound_subject":"$SUB","token_policies":["github-ci"]}
JSON

# --- Refused: the mount ------------------------------------------------------
refused "write auth/$MOUNT/config" bao write "auth/$MOUNT/config" bound_issuer=x
refused "write sys/auth/$MOUNT/tune" bao write "sys/auth/$MOUNT/tune" max_lease_ttl=24h
refused "bao auth tune $MOUNT/" bao auth tune -max-lease-ttl=24h "$MOUNT/"
refused "disable $MOUNT/" bao auth disable "$MOUNT"
refused "rewrite policy github-ci" bao policy write github-ci - <<'HCL'
path "kv/*" { capabilities = ["read"] }
HCL

# --- Unchanged -----------------------------------------------------------------
out="$(bao kv list kv/ 2>&1)"
case "$out" in
  *'permission denied'*) fail "kv list kv/ still allowed" "$out" ;;
  *) pass "kv list kv/ still allowed" ;;
esac

if [ "$fails" -eq 0 ]; then
  echo "all cases passed"
else
  echo "$fails case(s) failed"
  exit 1
fi
