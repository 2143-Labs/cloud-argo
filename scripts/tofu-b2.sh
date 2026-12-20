#!/usr/bin/env bash
# Run tofu against tofu/b2 (the platform's B2 backup keys). Every credential is
# read for this one command and never written to disk:
#   tailnet OpenBao, over `ssh $TAILNET_BAO_HOST bao` (default arch; needs a live
#   `ssh -t arch bao login -method=oidc` session):
#     consumers/cloud-argo/tofu-b2/b2-admin         key_id, application_key  (the B2 key manager)
#     consumers/cloud-argo/tofu-b2/state-passphrase passphrase
#     consumers/edge/s3                             bucket, endpoint, access_key, secret_key
#       (the state backend, shared with edge-tofu; state key cloud-argo/b2.tfstate)
#   platform OpenBao: a 15-minute token from Kubernetes-auth role tofu-b2, logged
#     in with a token of ServiceAccount openbao/tofu-b2 (kubectl --context $KUBE_CONTEXT).
# Usage: scripts/tofu-b2.sh init | plan | apply | state list | ...
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
: "${TAILNET_BAO_HOST:=arch}"
: "${KUBE_CONTEXT:=platform-admin}"
platform_bao=https://bao.cloud.2143.me

kv() { ssh "$TAILNET_BAO_HOST" bao kv get -field="$2" "consumers/$1"; }

TF_VAR_passphrase="$(kv cloud-argo/tofu-b2/state-passphrase passphrase)"
B2_APPLICATION_KEY_ID="$(kv cloud-argo/tofu-b2/b2-admin key_id)"
B2_APPLICATION_KEY="$(kv cloud-argo/tofu-b2/b2-admin application_key)"
AWS_ACCESS_KEY_ID="$(kv edge/s3 access_key)"
AWS_SECRET_ACCESS_KEY="$(kv edge/s3 secret_key)"
jwt="$(kubectl --context "$KUBE_CONTEXT" -n openbao create token tofu-b2 --duration=10m)"
VAULT_TOKEN="$(printf '%s' "$jwt" | BAO_ADDR="$platform_bao" BAO_TOKEN= bao write -field=token auth/kubernetes/login role=tofu-b2 jwt=-)"
jwt=""
VAULT_ADDR="$platform_bao"
export TF_VAR_passphrase B2_APPLICATION_KEY_ID B2_APPLICATION_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VAULT_ADDR VAULT_TOKEN

args=("$@")
if [ "${1:-}" = init ]; then
  args+=("-backend-config=bucket=$(kv edge/s3 bucket)" "-backend-config=endpoints={s3=\"$(kv edge/s3 endpoint)\"}")
fi
exec nix shell nixpkgs#opentofu -c tofu -chdir="$repo/tofu/b2" "${args[@]}"
