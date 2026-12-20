#!/bin/sh
# Store the platform secrets that the ExternalSecrets read (docs/openbao.md).
# Run after bao-bootstrap.sh, logged in with a token that may write platform/:
#
#   kubectl -n openbao cp scripts/bao-seed-platform.sh openbao-0:/tmp/bao-seed-platform.sh
#   kubectl -n openbao exec -it openbao-0 -- \
#     env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt sh /tmp/bao-seed-platform.sh
#
# Each value is read from the terminal with echo off and written without a
# trailing newline; nothing reaches argv, history or the screen. Re-running
# overwrites. To (re)seed only some entries, name them:
#   sh /tmp/bao-seed-platform.sh desec argocd headscale openbao-b2 cnpg-b2 livekit
#   sh /tmp/bao-seed-platform.sh crowdsec
#   sh /tmp/bao-seed-platform.sh john2143-seaweedfs john2143-oauth john2143-typesense john2143-mongo
#   sh /tmp/bao-seed-platform.sh mongo-b2
#
# Exception: platform/cloud-dns/dnssec (property `private`, the cloud.2143.me
# DNSSEC CSK) is NOT seeded here. The key is generated on workstation tmpfs by
# scripts/cloud-dns-keygen.sh and written straight from that tmpfs with an OIDC
# session (`bao kv put platform/cloud-dns/dnssec private=@<file>`), so it never
# crosses a pod, a terminal paste, argv or shell history.
set -eu

: "${BAO_ADDR:=https://127.0.0.1:8200}"
: "${BAO_CACERT:=/openbao/tls/ca.crt}"
export BAO_ADDR BAO_CACERT

[ -r /dev/tty ] || { echo "error: needs a terminal (kubectl exec -it)" >&2; exit 1; }
bao token lookup >/dev/null 2>&1 || { echo "error: not logged in; run 'bao login' first" >&2; exit 1; }
bao secrets list | awk '{print $1}' | grep -qx 'platform/' \
  || { echo "error: platform/ is not mounted; run bao-bootstrap.sh first" >&2; exit 1; }

trap 'stty echo </dev/tty 2>/dev/null || true' EXIT INT TERM

# store <put|patch> <path under platform/> <key> <what to paste>
store() {
  printf '%s: ' "$4" >/dev/tty
  stty -echo </dev/tty
  IFS= read -r v </dev/tty || v=""
  stty echo </dev/tty
  printf '\n' >/dev/tty
  [ -n "$v" ] || { echo "error: empty value for platform/$2 $3" >&2; exit 1; }
  printf '%s' "$v" | bao kv "$1" "platform/$2" "$3=-" >/dev/null
  v=""
  echo "  platform/$2 $3: stored"
}

# 96 hex chars from the kernel RNG: longer than the chart's minimums
# (csLapiSecret > 64, registrationToken > 48). Never printed.
gen() { head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

seed() {
  case "$1" in
    desec) store put cert-manager/desec token "deSEC token (cloud-cert-manager)" ;;
    argocd) store put argocd/oidc clientSecret "Pocket ID client secret of cloud-argocd" ;;
    headscale) store put headscale/oidc clientSecret "Pocket ID client secret of cloud-headscale" ;;
    openbao-b2)
      store put openbao/b2-snapshots AWS_ACCESS_KEY_ID "B2 keyID of the openbao/ key"
      store patch openbao/b2-snapshots AWS_SECRET_ACCESS_KEY "B2 applicationKey of the openbao/ key"
      ;;
    cnpg-b2)
      store put cnpg-system/b2 AWS_ACCESS_KEY_ID "B2 keyID of the cnpg/platform/ key"
      store patch cnpg-system/b2 AWS_SECRET_ACCESS_KEY "B2 applicationKey of the cnpg/platform/ key"
      ;;
    mongo-b2)
      # PBM backups (platform/mongo perconaservermongodb spec.backup); the key
      # is restricted to the 2143-labs-public-argo bucket and the mongo/ prefix.
      store put mongo/b2 AWS_ACCESS_KEY_ID "B2 keyID of the mongo/ key"
      store patch mongo/b2 AWS_SECRET_ACCESS_KEY "B2 applicationKey of the mongo/ key"
      ;;
    livekit)
      store put livekit/bos-1 apiSecret "LiveKit api_secret of bos-1 (64 hex, from fluxerd voice-config)"
      store put livekit/nyc-1 apiSecret "LiveKit api_secret of nyc-1 (64 hex, from fluxerd voice-config)"
      store put livekit/dc-1 apiSecret "LiveKit api_secret of dc-1 (64 hex, from fluxerd voice-config)"
      store put livekit/voice-rotate adminApiKey "Fluxer Admin API key voice-rotate"
      store patch livekit/voice-rotate botToken "Fluxer bot token of voice-rotate"
      ;;
    crowdsec)
      # Generated, not pasted. Never overwritten: LAPI registers the bouncer
      # key only once (BOUNCER_KEY_traefik), so a silent re-key would lock the
      # Traefik plugin out. Rotate by deleting platform/crowdsec/lapi and
      # platform/traefik/crowdsec-bouncer, re-running this entry, and running
      # `cscli bouncers delete traefik` in the LAPI pod before restarting it.
      if bao kv get platform/crowdsec/lapi >/dev/null 2>&1; then
        echo "  platform/crowdsec/lapi exists: not overwritten"; return 0
      fi
      gen | bao kv put platform/crowdsec/lapi csLapiSecret=- >/dev/null
      gen | bao kv patch platform/crowdsec/lapi registrationToken=- >/dev/null
      k=$(gen)
      printf '%s' "$k" | bao kv patch platform/crowdsec/lapi bouncerKey=- >/dev/null
      printf '%s' "$k" | bao kv put platform/traefik/crowdsec-bouncer key=- >/dev/null
      k=""
      echo "  platform/crowdsec/lapi, platform/traefik/crowdsec-bouncer: generated"
      ;;
    john2143-seaweedfs)
      store put john2143/seaweedfs SEAWEEDFS_ACCESS_KEY "SeaweedFS access key of the john2143-platform identity"
      store patch john2143/seaweedfs SEAWEEDFS_SECRET_KEY "SeaweedFS secret key of the john2143-platform identity"
      ;;
    john2143-oauth)
      store put john2143/oauth POCKETID_CLIENT_ID "Pocket ID client id of john2143.com"
      store patch john2143/oauth POCKETID_CLIENT_SECRET "Pocket ID client secret of john2143.com"
      store patch john2143/oauth DISCORD_CLIENT_ID "Discord client id of john2143.com"
      store patch john2143/oauth DISCORD_CLIENT_SECRET "Discord client secret of john2143.com"
      ;;
    john2143-typesense) store put john2143/typesense api-key "Typesense API key" ;;
    john2143-mongo)
      # Role john2143 cannot read platform/mongo/*: keep a copy of the app
      # user's password (platform/mongo/appuser) in its own subtree.
      bao kv get -field=password platform/mongo/appuser | bao kv put platform/john2143/mongo password=- >/dev/null
      echo "  platform/john2143/mongo password: copied from platform/mongo/appuser"
      ;;
    *) echo "error: unknown entry '$1' (desec argocd headscale openbao-b2 cnpg-b2 mongo-b2 livekit crowdsec john2143-seaweedfs john2143-oauth john2143-typesense john2143-mongo)" >&2; exit 1 ;;
  esac
}

if [ "$#" -eq 0 ]; then set -- desec argocd headscale openbao-b2 cnpg-b2 mongo-b2 livekit crowdsec john2143-seaweedfs john2143-oauth john2143-typesense; fi
for e in "$@"; do seed "$e"; done

# Presence check: prints key names and value lengths, never values.
echo
echo "Check (key: length):"
for pk in cert-manager/desec:token argocd/oidc:clientSecret headscale/oidc:clientSecret \
  openbao/b2-snapshots:AWS_ACCESS_KEY_ID openbao/b2-snapshots:AWS_SECRET_ACCESS_KEY \
  cnpg-system/b2:AWS_ACCESS_KEY_ID cnpg-system/b2:AWS_SECRET_ACCESS_KEY \
  mongo/appuser:password mongo/b2:AWS_ACCESS_KEY_ID mongo/b2:AWS_SECRET_ACCESS_KEY \
  livekit/bos-1:apiSecret livekit/nyc-1:apiSecret livekit/dc-1:apiSecret \
  livekit/voice-rotate:adminApiKey livekit/voice-rotate:botToken \
  crowdsec/lapi:csLapiSecret crowdsec/lapi:registrationToken crowdsec/lapi:bouncerKey \
  traefik/crowdsec-bouncer:key \
  john2143/seaweedfs:SEAWEEDFS_ACCESS_KEY john2143/seaweedfs:SEAWEEDFS_SECRET_KEY \
  john2143/oauth:POCKETID_CLIENT_ID john2143/oauth:POCKETID_CLIENT_SECRET \
  john2143/oauth:DISCORD_CLIENT_ID john2143/oauth:DISCORD_CLIENT_SECRET \
  john2143/typesense:api-key john2143/mongo:password; do
  n=$(bao kv get -field="${pk#*:}" "platform/${pk%%:*}" 2>/dev/null | wc -c) || n=0
  printf '  platform/%s %s: %s\n' "${pk%%:*}" "${pk#*:}" "$( [ "$n" -gt 0 ] && echo "$n chars" || echo MISSING )"
done
