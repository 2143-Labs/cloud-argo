#!/usr/bin/env bash
# new-tenant.sh <name> - add a tenant to the cloud platform in one step.
#
# Writes tenants/<name>.yaml on a fresh checkout of origin/main (your checkout
# and branch are never touched), opens a pull request and merges it. Everything
# else converges on its own:
#   * cloud cluster (Argo CD): the Capsule Tenant, the Argo project, the
#     Gateway and, through the bao-tenant-<name> Job, the OpenBao namespace;
#   * home cluster (cloud-tenants reconciler, every five minutes): the Pocket ID
#     group, its members in tenant-members, the deSEC policy for
#     _acme-challenge.<name>.acme (the tenant's ACME challenge name is a CNAME
#     out of the delegated cloud.2143.me zone) and the repository
#     2143-Labs/tenant-<name>.
#   * the cloud.2143.me records themselves come from the cloud-dns zone
#     generator, which reads the tenant Gateways; nothing at deSEC.
# The only step left is adding people to the group in Pocket ID.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: scripts/new-tenant.sh <name> [--size small|medium|large] [--github <user>[,<user>...]]
                             [--group <pocket-id-group>] [--no-wildcard]
                             [--registry-node plat-bos|plat-nyc] [--no-merge]

  <name>         lowercase letters and digits, at most 30 characters
  --size         quota size (default small): small 1 CPU / 2Gi, medium 2 / 4Gi,
                 large 6 / 8Gi of requests across all the tenant's namespaces
  --github       GitHub username(s), comma separated; each gets push (maintain) on
                 2143-Labs/tenant-<name>
  --group        Pocket ID group (default tenant-<name>-admin)
  --no-wildcard  no *.<name>.cloud.2143.me hostnames
  --registry-node a private registry at registry.<name>.cloud.2143.me on
                  plat-bos or plat-nyc; needs "<name>" in registryTenants for
                  that node in dotfiles, deployed first
  --no-merge     open the pull request but leave it unmerged
EOF
}

NAME=""
SIZE="small"
GITHUB=""
GROUP=""
WILDCARD=1
REGISTRY_NODE=""
MERGE=1

while [ $# -gt 0 ]; do
  case "$1" in
    --size) SIZE="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --registry-node) REGISTRY_NODE="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --github) GITHUB="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --group) GROUP="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --no-wildcard) WILDCARD=0; shift ;;
    --no-merge) MERGE=0; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) printf 'unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    *)
      if [ -n "$NAME" ]; then usage >&2; exit 2; fi
      NAME="$1"; shift ;;
  esac
done

fail_usage() { printf 'error: %s\n\n' "$1" >&2; usage >&2; exit 2; }
[ -n "$NAME" ] || fail_usage "a tenant name is required"
[[ "$NAME" =~ ^[a-z0-9]{1,30}$ ]] || fail_usage "name must be lowercase letters and digits, at most 30"
case "$SIZE" in small|medium|large) ;; *) fail_usage "size must be small, medium or large" ;; esac
if [ -n "$REGISTRY_NODE" ]; then
  case "$REGISTRY_NODE" in
    plat-bos|plat-nyc) ;;
    *) fail_usage "registry-node must be plat-bos or plat-nyc" ;;
  esac
  # registry.<name>.cloud.2143.me needs the tenant's wildcard certificate.
  [ "$WILDCARD" -eq 1 ] || fail_usage "registry-node cannot be combined with --no-wildcard"
fi
if [ -n "$GITHUB" ]; then
  IFS=, read -r -a _gh_users <<<"$GITHUB"
  for _u in "${_gh_users[@]}"; do
    [[ "$_u" =~ ^[A-Za-z0-9-]{1,39}$ ]] || fail_usage "github must be one or more GitHub usernames, comma separated"
  done
  unset _u _gh_users
fi
if [ -n "$GROUP" ] && ! [[ "$GROUP" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
  fail_usage "group must match ^[A-Za-z0-9][A-Za-z0-9_.-]*$"
fi
for cmd in git fj; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: $cmd not found" >&2; exit 2; }
done

top="$(git rev-parse --show-toplevel)"
git -C "$top" fetch -q origin main
if git -C "$top" cat-file -e "origin/main:tenants/${NAME}.yaml" 2>/dev/null; then
  echo "error: tenant ${NAME} already exists (tenants/${NAME}.yaml on origin/main)" >&2
  exit 1
fi

wt="$(mktemp -d)"
cleanup() { git -C "$top" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"; }
trap cleanup EXIT
git -C "$top" worktree add -q --detach "$wt" origin/main

file="tenants/${NAME}.yaml"
{
  printf '# Tenant %s. Created by scripts/new-tenant.sh on %s. Contract: tenants/README.md.\n' \
    "$NAME" "$(date -u +%Y-%m-%d)"
  printf 'tenant: %s\n' "$NAME"
  printf 'size: %s\n' "$SIZE"
  [ -z "$REGISTRY_NODE" ] ||
    printf 'registry: {enabled: true, node: %s, size: 5Gi}\n' "$REGISTRY_NODE"
  case "$GITHUB" in
    "") ;;
    *,*) printf 'github: [%s]\n' "$GITHUB" ;;
    *)   printf 'github: %s\n' "$GITHUB" ;;
  esac
  [ -z "$GROUP" ] || printf 'oidcGroup: %s\n' "$GROUP"
  [ "$WILDCARD" -eq 1 ] || printf 'wildcardTLS: false\n'
} >"$wt/$file"

if command -v helm >/dev/null 2>&1; then
  # Same order as apps/tenants.yaml: the tenant file, then the platform-owned
  # values that win.
  helm template "$wt/charts/tenant" -f "$wt/$file" \
    -f "$wt/charts/tenant/platform-values.yaml" >/dev/null
fi

branch="tenant-${NAME}"
git -C "$wt" add "$file"
git -C "$wt" commit -q -m "feat(tenants): add ${NAME} (${SIZE})"
git -C "$wt" push -q origin "HEAD:refs/heads/${branch}"
# cloud-argo lives on git.2143.me; the tenant's own repository is on GitHub.
created="$(fj pr create -H git.2143.me -r 2143-Labs/cloud-argo --head "$branch" --base main \
  --body "Adds tenant \`${NAME}\` (size ${SIZE}) with scripts/new-tenant.sh.
The cloud cluster and the home cloud-tenants reconciler converge the rest." \
  "feat(tenants): add ${NAME} (${SIZE})")"
printf '%s\n' "$created"
if [ "$MERGE" -eq 1 ]; then
  [[ "$created" =~ \#([0-9]+) ]] || { echo "error: no pull request number in fj's output; merge it by hand" >&2; exit 1; }
  fj -H git.2143.me pr merge -C "$wt" "${BASH_REMATCH[1]}" --method squash -d
fi

group="${GROUP:-tenant-${NAME}-admin}"
cat <<EOF

Tenant ${NAME} $([ "$MERGE" -eq 1 ] && echo "is merged" || echo "has an open pull request").
  People:     add them to the Pocket ID group ${group} at https://au.2143.me
              (it appears there within five minutes).
  Repository: https://github.com/2143-Labs/tenant-${NAME}$([ -n "$GITHUB" ] && echo " (${GITHUB} gets push/maintain)")
  Previews:   add 2143-Labs/tenant-${NAME} to App installation 188500127 at
              https://github.com/organizations/2143-Labs/settings/installations/188500127,
              or its pullRequest generator cannot read the repository.
              (Nothing else needs it: the reconciler App is installed on it automatically.)
EOF
if [ "$WILDCARD" -eq 1 ]; then
  echo "  Hostnames:  *.${NAME}.cloud.2143.me"
fi
if [ -n "$REGISTRY_NODE" ]; then
  echo "  Registry:   registry.${NAME}.cloud.2143.me (needs \"${NAME}\" in registryTenants for ${REGISTRY_NODE} in dotfiles, deployed first)"
fi
echo "  Check:      scripts/verify-tenant.sh ${NAME}   (after about ten minutes)"
