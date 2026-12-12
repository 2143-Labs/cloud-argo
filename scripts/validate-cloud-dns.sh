#!/usr/bin/env bash
# Is the delegated zone being served correctly by both edges?
#
# Run from CI every 15 minutes and by hand. It only reads: plain DNS queries,
# delv with the committed anchor, and HTTPS. Every check names the edge it
# failed on, so a half-broken pair is obvious.
set -uo pipefail

EDGES=${EDGES:-"2.25.220.79 31.132.60.154"}
ZONE=cloud.2143.me
ANCHOR=${ANCHOR:-scripts/cloud-dns-anchor.conf}
MIN_RRSIG=${MIN_RRSIG:-259200}   # 3 days, in seconds

fail=0
pass() { printf 'ok   %s\n' "$*"; }
bad()  { printf 'FAIL %s\n' "$*"; fail=1; }

# The zone is derived from the tenants' Gateways, so a hardcoded tenant name
# goes stale the moment that tenant is removed. Prefer $TENANT, otherwise take
# the first candidate that actually has an ACME CNAME.
if [ -z "${TENANT:-}" ]; then
  for t in hamfie john ewan timestone demo; do
    for E in $EDGES; do
      if [ -n "$(dig +norec +short +time=3 +tries=1 @"$E" "_acme-challenge.$t.$ZONE" CNAME 2>/dev/null)" ]; then
        TENANT=$t
        break 2
      fi
    done
  done
fi
[ -n "${TENANT:-}" ] || { echo "FAIL no tenant with an _acme-challenge CNAME"; exit 1; }

for E in $EDGES; do
  soa=$(dig +norec +time=3 +tries=2 @"$E" "$ZONE" SOA 2>&1)
  printf '%s\n' "$soa" | grep -q 'status: NOERROR' && printf '%s\n' "$soa" | grep -q 'flags:.* aa' \
    && pass "$E SOA over UDP" || bad "$E SOA over UDP"
  soa_tcp=$(dig +norec +tcp +time=3 +tries=2 @"$E" "$ZONE" SOA 2>&1)
  printf '%s\n' "$soa_tcp" | grep -q 'status: NOERROR' && printf '%s\n' "$soa_tcp" | grep -q 'flags:.* aa' \
    && pass "$E SOA over TCP" || bad "$E SOA over TCP"

  ips=$(dig +norec +short +time=3 +tries=2 @"$E" "x.$TENANT.$ZONE" A | sort | tr '\n' ' ')
  case "$ips" in
    ""|*[!0-9.,\ ]*) bad "$E x.$TENANT A returned '$ips'" ;;
    *)
      ok_ips=1
      for ip in $ips; do
        case " 2.25.220.79 31.132.60.154 " in *" $ip "*) ;; *) ok_ips=0 ;; esac
      done
      [ "$ok_ips" = 1 ] && pass "$E x.$TENANT A within the edge set ($ips)" || bad "$E x.$TENANT A outside the edge set ($ips)"
      ;;
  esac

  cname=$(dig +norec +short +time=3 +tries=2 @"$E" "_acme-challenge.$TENANT.$ZONE" CNAME)
  [ "$cname" = "_acme-challenge.$TENANT.acme.2143.me." ] && pass "$E challenge CNAME" || bad "$E challenge CNAME was '$cname'"

  keys=$(dig +norec +short +time=3 +tries=2 @"$E" "$ZONE" DNSKEY | sort)
  [ "$(printf '%s\n' "$keys" | grep -c .)" = 1 ] && pass "$E one DNSKEY" || bad "$E DNSKEY count"

  # delv with the committed anchor: the whole chain, checked locally.
  if command -v delv >/dev/null 2>&1 && [ -r "$ANCHOR" ]; then
    delv @"$E" -a "$ANCHOR" +root="$ZONE" "x.$TENANT.$ZONE" A 2>&1 | grep -q 'fully validated' \
      && pass "$E delv validates" || bad "$E delv does not validate"
  fi

  # Signature must not be about to expire, or a DNS-01 renewal window closes.
  exp=$(dig +norec +dnssec +time=3 +tries=2 @"$E" "x.$TENANT.$ZONE" A 2>/dev/null \
    | awk '$4=="RRSIG"{print $9; exit}')
  if [ -n "$exp" ]; then
    exp_epoch=$(date -u -d "${exp:0:4}-${exp:4:2}-${exp:6:2} ${exp:8:2}:${exp:10:2}:${exp:12:2}" +%s 2>/dev/null || echo 0)
    now=$(date -u +%s)
    [ $((exp_epoch - now)) -ge "$MIN_RRSIG" ] && pass "$E RRSIG valid for >$MIN_RRSIG s" \
      || bad "$E RRSIG expires in $((exp_epoch - now)) s"
  else
    bad "$E no RRSIG on x.$TENANT A"
  fi

  dig +norec +time=3 +tries=2 @"$E" example.com A 2>&1 | grep -q 'status: REFUSED' \
    && pass "$E refuses out-of-zone" || bad "$E answers out-of-zone"
done

# The apex DS, only once the parent has one: before the DS step this must not
# fail the run.
if [ -n "$(dig +norec +short @ns1.desec.io "$ZONE" DS 2>/dev/null)" ]; then
  for r in 1.1.1.1 8.8.8.8; do
    dig +dnssec +time=3 +tries=2 @"$r" "x.$TENANT.$ZONE" A 2>&1 | grep -q 'flags:.* ad' \
      && pass "$r validates the delegation" || bad "$r does not set ad"
  done
fi

exit "$fail"
