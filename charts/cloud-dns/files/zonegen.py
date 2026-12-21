#!/usr/bin/env python3
"""Render cloud.2143.me from the tenants' Gateways, plus the static zones.

The tenant zone is derived, never hand-edited: every *.<tenant>.cloud.2143.me
name that a Gateway in namespace traefik serves becomes a wildcard tenant here,
with a LUA health record that follows the edges and a CNAME for the ACME
challenge out of the delegated zone into the parent 2143.me, which is where the
deSEC token can still write.

Static zones (`STATIC_ZONES`) are the same health-checked apex and wildcard
without the tenant logic, for names delegated straight to this server.

Zones in `CHALLENGE_ZONES` also carry native DNS-01 answers: every active
cert-manager Challenge in namespace traefik solved by the no-op `native-txt`
webhook (group acme-native.2143.me, Application native-webhook) becomes a
short-TTL `_acme-challenge` TXT record here, and drops out once the Challenge
reaches a final state or is deleted.

Deterministic on purpose: each zone's serial is a CRC32 of its rendered body, so
both edges produce byte-identical files and a resolver never sees two serials
for the same content.

Stdlib only (the image is python:alpine with no site-packages).
"""

import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request
import zlib

SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
ZONE_DIR = os.environ.get("ZONE_DIR", "/zones")
TENANT_ZONE = os.environ.get("TENANT_ZONE", "cloud.2143.me").strip().rstrip(".")
STATIC_ZONES = [
    z.strip().rstrip(".")
    for z in os.environ.get("STATIC_ZONES", "").split(",")
    if z.strip()
]
CHALLENGE_ZONES = [
    z.strip().rstrip(".")
    for z in os.environ.get("CHALLENGE_ZONES", "").split(",")
    if z.strip()
]
CHALLENGES = "/apis/acme.cert-manager.io/v1/namespaces/traefik/challenges"
CHALLENGE_GROUP = "acme-native.2143.me"
CHALLENGE_SOLVER = "native-txt"
CHALLENGE_TTL = 60
FINAL_CHALLENGE_STATES = {"valid", "invalid", "expired", "errored"}
DNS_NAME_RE = re.compile(
    r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$"
)
CHALLENGE_KEY_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")

API = "https://kubernetes.default.svc"
GATEWAYS = (
    "/apis/gateway.networking.k8s.io/v1/namespaces/traefik/gateways"
    "?labelSelector=2143.me%2Ftenant"
)

HEALTH_URL = os.environ.get("HEALTH_URL", "https://whoami.cloud.2143.me/health")
ADDRESSES = [a for a in os.environ.get("ADDRESSES", "").split(",") if a]
RESERVED = set(
    os.environ.get(
        "RESERVED", "argo bao net whoami kube ts acme ns1 ns2 www members livekit"
    ).split()
)

API_ERROR = None


def log(msg):
    print(f"zone: {msg}", flush=True)


def zone_file(zone):
    return os.path.join(ZONE_DIR, zone + ".zone")


def _get(path):
    token = open(os.path.join(SA_DIR, "token"), encoding="ascii").read().strip()
    ca = os.path.join(SA_DIR, "ca.crt")
    req = urllib.request.Request(
        API + path,
        headers={"Authorization": "Bearer " + token, "Accept": "application/json"},
    )
    # `cafile=` on urlopen was removed in Python 3.13, and the image is 3.13+, so
    # the CA has to go through an SSLContext instead.
    ctx = ssl.create_default_context(cafile=ca)
    with urllib.request.urlopen(req, context=ctx, timeout=15) as resp:
        return json.load(resp)


def wildcard_tenants():
    """Tenants whose Gateway serves *.<tenant>.<TENANT_ZONE>."""
    global API_ERROR
    try:
        body = _get(GATEWAYS)
    except (urllib.error.URLError, OSError, ValueError) as exc:
        API_ERROR = str(exc)
        log(f"gateway read failed ({exc})")
        return None
    found = set()
    for gw in body.get("items", []):
        tenant = (gw.get("metadata", {}).get("labels") or {}).get("2143.me/tenant")
        if not tenant or tenant in RESERVED:
            continue
        if len(tenant) > 30 or not tenant.isalnum() or not tenant.islower():
            continue
        hosts = [
            (l or {}).get("hostname") or ""
            for l in gw.get("spec", {}).get("listeners", [])
        ]
        if f"*.{tenant}.{TENANT_ZONE}" in hosts:
            found.add(tenant)
    return sorted(found)


def dns01_challenges():
    """Active native-txt DNS-01 Challenges as {zone: [(owner, key), ...]}, or None on API failure.

    Owners are relative to their zone (the zone files set $ORIGIN), so the apex
    challenge is plain `_acme-challenge`.
    """
    if not CHALLENGE_ZONES:
        return {}
    try:
        body = _get(CHALLENGES)
    except (urllib.error.URLError, OSError, ValueError) as exc:
        log(f"challenge read failed ({exc})")
        return None
    records = {}
    for ch in body.get("items", []):
        meta = ch.get("metadata") or {}
        if meta.get("deletionTimestamp"):
            continue
        spec = ch.get("spec") or {}
        if spec.get("type") != "DNS-01":
            continue
        solver = ((spec.get("solver") or {}).get("dns01") or {}).get("webhook") or {}
        if solver.get("groupName") != CHALLENGE_GROUP or solver.get("solverName") != CHALLENGE_SOLVER:
            continue
        state = (ch.get("status") or {}).get("state") or ""
        if state in FINAL_CHALLENGE_STATES:
            continue
        dns_name = spec.get("dnsName")
        key = spec.get("key")
        if not isinstance(dns_name, str) or not DNS_NAME_RE.fullmatch(dns_name):
            continue
        if not isinstance(key, str) or not CHALLENGE_KEY_RE.fullmatch(key):
            continue
        if len("_acme-challenge." + dns_name) > 253:
            continue
        matches = [z for z in CHALLENGE_ZONES if dns_name == z or dns_name.endswith("." + z)]
        if not matches:
            continue
        zone = max(matches, key=len)
        owner = "_acme-challenge"
        if dns_name != zone:
            owner += "." + dns_name[: -len(zone) - 1]
        records.setdefault(zone, set()).add((owner, key))
    return {zone: sorted(pairs) for zone, pairs in records.items()}


def challenge_lines(zone, existing_lines, challenge_records):
    taken = {
        line.split()[0]
        for line in existing_lines
        if line and line[0] not in "$@*"
    }
    out = []
    for owner, key in challenge_records:
        if owner in taken:
            log(f"{zone}: skipping challenge TXT for {owner}: owner already present")
            continue
        out.append(f'{owner} {CHALLENGE_TTL} TXT "{key}"')
    return out


def health_expr():
    addrs = ", ".join(f"'{a}'" for a in ADDRESSES)
    return (
        f"ifurlup('{HEALTH_URL}', {{{addrs}}}, "
        "{selector='all', backupSelector='all', minimumFailures=2})"
    )


def base_lines(zone, serial):
    expr = health_expr()
    return [
        f"$ORIGIN {zone}.",
        f"@ 3600 SOA ns1.2143.me. hostmaster.2143.me. {serial} 3600 600 1209600 300",
        "@ 900 NS ns1.2143.me.",
        "@ 900 NS ns2.2143.me.",
        f'@ 30 LUA A "{expr}"',
        f'* 30 LUA A "{expr}"',
    ]


def tenant_body(serial, tenants, challenge_records=()):
    expr = health_expr()
    out = base_lines(TENANT_ZONE, serial)
    for t in tenants:
        out.append(
            f"_acme-challenge.{t} 300 CNAME _acme-challenge.{t}.acme.2143.me."
        )
        out.append(f'*.{t} 30 LUA A "{expr}"')
        out.append(f'{t} 30 LUA A "{expr}"')
    out.extend(challenge_lines(TENANT_ZONE, out, challenge_records))
    return "\n".join(out) + "\n"


def static_body(zone, serial, challenge_records=()):
    out = base_lines(zone, serial)
    out.extend(challenge_lines(zone, out, challenge_records))
    return "\n".join(out) + "\n"


def render_tenant(tenants, challenge_records=()):
    serial = zlib.crc32(tenant_body(0, tenants, challenge_records).encode()) & 0xFFFFFFFF or 1
    return tenant_body(serial, tenants, challenge_records)


def render_static(zone, challenge_records=()):
    serial = zlib.crc32(static_body(zone, 0, challenge_records).encode()) & 0xFFFFFFFF or 1
    return static_body(zone, serial, challenge_records)


def existing_tenants():
    try:
        with open(zone_file(TENANT_ZONE), encoding="ascii") as fh:
            text = fh.read()
    except OSError:
        return None
    # Count tenant CNAMEs only: native DNS-01 TXT lines come and go per Challenge.
    return sum(
        1
        for line in text.splitlines()
        if line.startswith("_acme-challenge.") and " CNAME " in line
    )


def sane_tenant(text, tenants):
    checks = [f"$ORIGIN {TENANT_ZONE}.", "SOA ns1.2143.me.", "@ 900 NS ns1.2143.me.",
              "@ 900 NS ns2.2143.me.", '@ 30 LUA A', '* 30 LUA A']
    for c in checks:
        if c not in text:
            log(f"refusing render: missing {c!r}")
            return False
    for t in tenants:
        if f"_acme-challenge.{t} 300 CNAME _acme-challenge.{t}.acme.2143.me." not in text:
            log(f"refusing render: missing challenge CNAME for {t}")
            return False
    return True


def sane_static(text, zone):
    checks = [f"$ORIGIN {zone}.", "SOA ns1.2143.me.", "@ 900 NS ns1.2143.me.",
              "@ 900 NS ns2.2143.me.", '@ 30 LUA A', '* 30 LUA A']
    for c in checks:
        if c not in text:
            log(f"refusing render of {zone}: missing {c!r}")
            return False
    return True


def write_zone(zone, text):
    path = zone_file(zone)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="ascii") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def serial_of(text):
    return text.splitlines()[1].split()[5]


def cycle(once=False):
    zones = [(TENANT_ZONE, "tenants")] + [(z, "static") for z in STATIC_ZONES]
    challenge_data = dns01_challenges()
    for zone, kind in zones:
        tenants = []
        challenge_records = []
        if zone in CHALLENGE_ZONES:
            if challenge_data is None:
                # Same rule as the Gateway read: an API blip keeps what we serve.
                if os.path.exists(zone_file(zone)):
                    log(f"{zone}: keeping existing zone file")
                    continue
            else:
                challenge_records = challenge_data.get(zone, [])
        if kind == "tenants":
            tenants = wildcard_tenants()
            if tenants is None:
                # An API blip must not blank the zone. Keep what we serve.
                if os.path.exists(zone_file(zone)):
                    log(f"{zone}: keeping existing zone file")
                    continue
                tenants = []
            start = existing_tenants()
            if start is not None:
                new = len(tenants)
                if start > 0 and new == 0:
                    log(f"refusing shrink {start}->0")
                    return 1 if once else None
                if new < start - 1:
                    log(f"refusing shrink {start}->{new}")
                    return 1 if once else None
            text = render_tenant(tenants, challenge_records)
            if not sane_tenant(text, tenants):
                return 1 if once else None
        else:
            text = render_static(zone, challenge_records)
            if not sane_static(text, zone):
                return 1 if once else None

        old = None
        try:
            with open(zone_file(zone), encoding="ascii") as fh:
                old = fh.read()
        except OSError:
            pass
        if old == text:
            if kind == "tenants":
                log(f"{zone}: {len(tenants)} tenants, unchanged")
            else:
                log(f"{zone}: static, unchanged")
            continue

        write_zone(zone, text)
        if kind == "tenants":
            log(f"{zone}: {len(tenants)} tenants, serial {serial_of(text)}")
        else:
            log(f"{zone}: static, serial {serial_of(text)}")
    return 0


def main():
    os.makedirs(ZONE_DIR, exist_ok=True)
    if os.environ.get("ONCE") == "1" or "--once" in sys.argv:
        return cycle(once=True)
    while True:
        try:
            cycle()
        except Exception as exc:  # keep serving whatever file is on disk
            log(f"cycle failed: {exc}")
        time.sleep(30)


if __name__ == "__main__":
    sys.exit(main())
