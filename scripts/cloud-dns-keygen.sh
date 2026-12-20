#!/usr/bin/env bash
# Generate a zone's DNSSEC CSK (one ECDSA P-256 key, flags 257) and the
# public artifacts the cluster and the parent zone need.
#
# Why a script and not "just pdnsutil": the key must never touch persistent
# storage. Everything happens on tmpfs ($XDG_RUNTIME_DIR) and is shredded at
# exit; only the public outputs (ds.txt, dnskey.txt, anchor.conf) are copied
# out. $XDG_RUNTIME_DIR is tmpfs; /tmp is on the ext4 root here.
#
# Usage:
#   [ZONE=sunspot.pet] scripts/cloud-dns-keygen.sh [output-dir]
#
# ZONE defaults to cloud.2143.me.
#
# Output dir defaults to $XDG_RUNTIME_DIR/cloud-dns-csk. It is created mode 700
# and must not already contain csk.private.
#
# Prints: the DS line and the DNSKEY line. Never prints csk.private.
#
# The DS line goes into charts/cloud-dns/files/expected-ds.txt (one line per
# zone); anchor.conf is
# the trust anchor used by `delv -a` while the parent zone has no DS yet.
set -euo pipefail
umask 077

die() { printf 'cloud-dns-keygen: %s\n' "$*" >&2; exit 1; }

ZONE="${ZONE:-cloud.2143.me}"
case "$ZONE" in
  *[!a-z0-9.-]*|.*|*.) die "bad ZONE '$ZONE'" ;;
esac

: "${XDG_RUNTIME_DIR:?set XDG_RUNTIME_DIR (e.g. /run/user/$(id -u))}"
[ "$(stat -f -c %T "$XDG_RUNTIME_DIR")" = tmpfs ] \
  || die "$XDG_RUNTIME_DIR is not tmpfs (found $(stat -f -c %T "$XDG_RUNTIME_DIR")); refusing to write key material to disk"

out="${1:-$XDG_RUNTIME_DIR/cloud-dns-csk}"
[ -e "$out/csk.private" ] && die "$out/csk.private exists; remove it explicitly first"
mkdir -p "$out"
chmod 700 "$out"

work="$(mktemp -d "${XDG_RUNTIME_DIR}/cloud-dns-keygen.XXXXXX")"
cleanup() {
  shred -u "$work"/dnssec.db* 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

rm -rf "${work:?}"/*

# Minimal bind-backend config so pdnsutil knows the zone and where its key DB is.
cat > "$work/pdns.conf" <<EOF
launch=bind
bind-config=$work/named.conf
bind-dnssec-db=$work/dnssec.db
EOF

cat > "$work/named.conf" <<EOF
options { directory "$work"; };
zone "$ZONE" { type master; file "$work/z"; };
EOF

cat > "$work/z" <<EOF
\$ORIGIN $ZONE.
@ 900 IN SOA ns1.2143.me. hostmaster.2143.me. 1 3600 600 1209600 300
@ 900 IN NS ns1.2143.me.
@ 900 IN NS ns2.2143.me.
EOF

# pdnsutil from nixpkgs, pinned implicitly by the flake this script is run from.
pdnsutil_() { nix shell nixpkgs#pdns -c pdnsutil --config-dir="$work" "$@"; }

pdnsutil_ create-bind-db "$work/dnssec.db"
pdnsutil_ zone secure "$ZONE"

show="$(pdnsutil_ zone show "$ZONE")"
ids="$(printf '%s\n' "$show" | awk '/^ID = / {print $3}')"
[ "$(printf '%s\n' "$ids" | grep -c .)" = 1 ] \
  || die "expected exactly one key in the zone, got: ${ids:-none}"

pdnsutil_ zone export-key "$ZONE" "$ids" > "$out/csk.private"
chmod 600 "$out/csk.private"
[ -s "$out/csk.private" ] || die "zone export-key produced nothing"

# DS: keep only the SHA-256 line, normalised to single spaces, comment stripped.
pdnsutil_ zone export-ds "$ZONE" \
  | awk '$3=="DS" && $5==13 && $6==2 {print $1, $2, $3, $4, $5, $6, $7}' \
  > "$out/ds.txt"
[ "$(wc -l < "$out/ds.txt")" = 1 ] \
  || die "expected one SHA-256 DS line, got $(wc -l < "$out/ds.txt"); see pdnsutil output"
awk -v z="$ZONE." '{ if ($1 != z || $2 != "IN" || $3 != "DS" || $5 != 13 || $6 != 2 || $7 !~ /^[0-9a-fA-F]{64}$/) exit 1 }' "$out/ds.txt" \
  || die "unexpected DS line: $(cat "$out/ds.txt")"

# DNSKEY (public half) and the delv trust anchor built from it.
dnskey_b64="$(printf '%s\n' "$show" \
  | sed -n 's/.*IN[[:space:]]\+DNSKEY[[:space:]]\+257[[:space:]]\+3[[:space:]]\+13[[:space:]]\+\([A-Za-z0-9+/=]\{1,\}\).*/\1/p' \
  | head -1)"
[ -n "$dnskey_b64" ] || die "could not extract the DNSKEY from 'zone show'"
printf '%s. IN DNSKEY 257 3 13 %s\n' "$ZONE" "$dnskey_b64" > "$out/dnskey.txt"
printf 'trust-anchors { %s. static-key 257 3 13 "%s"; };\n' "$ZONE" "$dnskey_b64" > "$out/anchor.conf"

printf 'DS:      %s\n' "$(cat "$out/ds.txt")"
printf 'DNSKEY:  %s\n' "$(cat "$out/dnskey.txt")"
printf 'anchor:  %s\n' "$out/anchor.conf"
printf 'private: %s (600; shred after the OpenBao write)\n' "$out/csk.private"
