#!/usr/bin/env python3
"""Render cloud.2143.me from the tenants' Gateways.

The zone is derived, never hand-edited: every *.<tenant>.cloud.2143.me name that
a Gateway in namespace traefik serves becomes a wildcard tenant here, with a
LUA health record that follows the edges and a CNAME for the ACME challenge out
of the delegated zone into the parent 2143.me, which is where the deSEC token
can still write.

Deterministic on purpose: the serial is a CRC32 of the rendered body, so both
edges produce byte-identical files and a resolver never sees two serials for the
same content.

Stdlib only (the image is python:alpine with no site-packages).
"""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
import zlib

SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
ZONE_DIR = os.environ.get("ZONE_DIR", "/zones")
ZONE = "cloud.2143.me."
ZONE_FILE = os.path.join(ZONE_DIR, "cloud.2143.me.zone")
TMP_FILE = ZONE_FILE + ".tmp"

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
    """Tenants whose Gateway serves *.<tenant>.cloud.2143.me."""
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
        if f"*.{tenant}.cloud.2143.me" in hosts:
            found.add(tenant)
    return sorted(found)


def health_expr():
    addrs = ", ".join(f"'{a}'" for a in ADDRESSES)
    return (
        f"ifurlup('{HEALTH_URL}', {{{addrs}}}, "
        "{selector='all', backupSelector='all', minimumFailures=2})"
    )


def body(serial, tenants):
    expr = health_expr()
    out = [
        "$ORIGIN cloud.2143.me.",
        f"@ 3600 SOA ns1.2143.me. hostmaster.2143.me. {serial} 3600 600 1209600 300",
        "@ 900 NS ns1.2143.me.",
        "@ 900 NS ns2.2143.me.",
        f'@ 30 LUA A "{expr}"',
        f'* 30 LUA A "{expr}"',
    ]
    for t in tenants:
        out.append(
            f"_acme-challenge.{t} 300 CNAME _acme-challenge.{t}.acme.2143.me."
        )
        out.append(f'*.{t} 30 LUA A "{expr}"')
        out.append(f'{t} 30 LUA A "{expr}"')
    return "\n".join(out) + "\n"


def render(tenants):
    serial = zlib.crc32(body(0, tenants).encode()) & 0xFFFFFFFF or 1
    return body(serial, tenants)


def existing_tenants():
    try:
        with open(ZONE_FILE, encoding="ascii") as fh:
            text = fh.read()
    except OSError:
        return None
    return sum(1 for line in text.splitlines() if line.startswith("_acme-challenge."))


def sane(text, tenants):
    checks = ["$ORIGIN cloud.2143.me.", "SOA ns1.2143.me.", "@ 900 NS ns1.2143.me.",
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


def cycle(once=False):
    tenants = wildcard_tenants()
    if tenants is None:
        # An API blip must not blank the zone. Keep what we serve.
        if os.path.exists(ZONE_FILE):
            log("keeping existing zone file")
            return 0 if once else None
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

    text = render(tenants)
    if not sane(text, tenants):
        return 1 if once else None

    old = None
    try:
        with open(ZONE_FILE, encoding="ascii") as fh:
            old = fh.read()
    except OSError:
        pass
    if old == text:
        log(f"{len(tenants)} tenants, unchanged")
        return 0

    with open(TMP_FILE, "w", encoding="ascii") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(TMP_FILE, ZONE_FILE)
    log(f"{len(tenants)} tenants, serial {text.splitlines()[1].split()[5]}")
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
