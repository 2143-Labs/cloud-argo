#!/usr/bin/env bash
# Stores a GitHub App's credentials in OpenBao, where Argo CD's pull-request
# generators read them (platform/argocd/github-app -> repo-creds Secrets).
# See docs/tenancy.md, "PR previews: tenant ApplicationSets and the GitHub App".
#
# Run from the repository root:
#   nix shell --no-update-lock-file nixpkgs#openbao nixpkgs#jq nixpkgs#openssl nixpkgs#curl \
#     -c bash scripts/github-app-openbao.sh <app-id> <path-to-private-key.pem>
#
# Nothing secret is printed: the App JWT and the private key stay inside this
# script, and the verify step lists key names only.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <app-id> <path-to-private-key.pem>" >&2
  exit 2
fi

APP_ID=$1
PEM=$2

if [[ ! $APP_ID =~ ^[0-9]+$ ]]; then
  echo "the app id must be numeric, got: $APP_ID" >&2
  exit 2
fi
if [[ ! -r $PEM ]]; then
  echo "cannot read the private key at: $PEM" >&2
  exit 2
fi

for cmd in bao curl jq openssl; do
  command -v "$cmd" >/dev/null || { echo "missing required command: $cmd" >&2; exit 1; }
done

# The owner's shell may point at a different OpenBao installation; start clean.
export BAO_ADDR=https://bao.cloud.2143.me
unset BAO_NAMESPACE VAULT_NAMESPACE VAULT_TOKEN VAULT_ADDR BAO_TOKEN

BAO_TOKEN="$(bao login -no-store -field=token -method=oidc -path=oidc role=default)"
export BAO_TOKEN
# Do not leave a token behind, whatever happens below.
trap 'bao token revoke -self >/dev/null 2>&1 || true' EXIT

umask 077

# JWT segments are base64url without padding.
b64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

NOW=$(date +%s)
HEADER=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | b64url)
PAYLOAD=$(jq -cn --arg iss "$APP_ID" \
  --argjson iat "$((NOW - 60))" \
  --argjson exp "$((NOW + 540))" \
  '{iat: $iat, exp: $exp, iss: $iss}' | b64url)
SIGNING_INPUT="$HEADER.$PAYLOAD"
SIGNATURE=$(printf '%s' "$SIGNING_INPUT" \
  | openssl dgst -sha256 -sign "$PEM" -binary \
  | b64url)
JWT="$SIGNING_INPUT.$SIGNATURE"

# Every installation the App has, on any account. The JWT is valid for ten
# minutes, which is plenty for one call.
if ! INSTALLS=$(curl -fsS \
  -H "Authorization: Bearer $JWT" \
  -H 'Accept: application/vnd.github+json' \
  -H 'X-GitHub-Api-Version: 2022-11-28' \
  'https://api.github.com/app/installations?per_page=100'); then
  echo "GitHub refused the App JWT: check the app id and that the key belongs to that App" >&2
  exit 1
fi

if ! jq -e 'type == "array"' >/dev/null <<<"$INSTALLS"; then
  echo "unexpected answer from GitHub (not a list of installations):" >&2
  jq -r '.message // "no message"' <<<"$INSTALLS" >&2 || true
  exit 1
fi

# Argo needs one installation per tenant account: 2143-Labs for the tenant
# repositories, chisato-labs for chisato.moe. 2143-Labs is required; chisato-labs
# may follow later (rerun this script then: it writes a new version with both).
has_install() {
  jq -e --arg a "$1" 'any(.[]; (.account.login | ascii_downcase) == $a)' >/dev/null <<<"$INSTALLS"
}
if ! has_install 2143-labs; then
  echo "the App is not installed on 2143-Labs: install it there (all repositories) and rerun" >&2
  exit 1
fi
if ! has_install chisato-labs; then
  echo "note: not installed on chisato-labs yet; writing the installations found. Rerun once the App is installed there for chisato.moe." >&2
fi

echo "installations found:"
jq -r '.[] | "  \(.account.login) -> \(.id)"' <<<"$INSTALLS"

# One property per installation, so a third account later costs one more key
# rather than a second secret. --rawfile keeps the key out of the process
# arguments and out of this script's output.
jq -n --arg appID "$APP_ID" --rawfile privateKey "$PEM" --argjson installs "$INSTALLS" '
  {appID: $appID, privateKey: $privateKey}
  + ($installs
     | map({key: ("installation-" + (.account.login | ascii_downcase)),
            value: (.id | tostring)})
     | from_entries)
' | bao kv put -mount=platform argocd/github-app -

echo "stored platform/argocd/github-app"

echo
echo "== verify"
# Version line of the secret's metadata, then the stored key names only.
bao kv metadata get -mount=platform argocd/github-app | grep -E '^(Key|current_version)' || true
echo "keys:"
bao kv get -mount=platform -format=json argocd/github-app | jq -r '.data.data | keys[]'
