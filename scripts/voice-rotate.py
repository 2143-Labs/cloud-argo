#!/usr/bin/env python3
"""Move Fluxer calls off one LiveKit server, and back.

A Fluxer voice channel's call lives on exactly one LiveKit server, so a node
reboot or a LiveKit restart would drop it. Rotating is three steps:

  drain <region>    mark the server draining (no new calls), then point every
                    guild channel that has a room on it at another region.
                    Fluxer pushes the new server to those clients, which
                    hot-swap: they connect to the new server, re-publish the
                    mic, camera and screen-share tracks, then leave the old
                    one. Waits up to 30 s for the server to empty. Whatever
                    cannot move (DM and group calls, stage audience rooms,
                    guilds without the bot) is left there, and its clients
                    auto-rejoin elsewhere once LiveKit stops.
  restore <region>  un-drain the server and point the moved channels back at
                    the region they had (automatic included).

Run `drain <region>` before rebooting a node or restarting its LiveKit, and
`restore <region>` once
`kubectl -n livekit get pod -l app.kubernetes.io/instance=livekit-<r>` is Ready.
Node to region: plat-bos -> bos, plat-nyc -> nyc, plat-home -> dc.

Secrets are read from the livekit namespace (Secret voice-rotate for the Admin
API key and bot token, livekit-<r> for the LiveKit api_secret) and are never
printed. Exit 2 means a precondition failed and nothing (further) was changed.

Usage: voice-rotate.py {status|drain|restore} [bos|nyc|dc] [--context platform-admin]
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

API = "https://chat.john.cloud.2143.me/api/v1"
REGIONS = ("bos", "nyc", "dc")
SERVERS = {"bos": "bos-1", "nyc": "nyc-1", "dc": "dc-1"}
LIVEKIT = "https://{}.livekit.cloud.2143.me"
NAMESPACE = "livekit"

# guild_<guild>_channel_<channel> is a guild voice or stage-main room; the
# channel id is what a region change PATCHes. `_s<N>` (stage audience) and
# dm_channel_<id> rooms are not movable and stay put.
GUILD_ROOM = re.compile(r"^guild_(\d+)_channel_(\d+)$")
STATE_DIR = os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
    "voice-rotate",
)


def fail(message):
    """Precondition failed: say why and change nothing further."""
    print(f"voice-rotate: {message}", file=sys.stderr)
    raise SystemExit(2)


class HTTPFailure(Exception):
    def __init__(self, method, url, status, detail):
        self.status = status
        where = f"{method} {url} -> {status}" if status else f"{method} {url}"
        super().__init__(f"{where}: {detail}" if detail else where)


def http(method, url, headers=None, body=None, retry_429=True):
    """One HTTP call, 15 s timeout, one retry on 429. Returns (status, body)."""
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method)
    if data is not None:
        request.add_header("Content-Type", "application/json")
    for key, value in (headers or {}).items():
        request.add_header(key, value)
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        if error.code == 429 and retry_429:
            time.sleep(float(error.headers.get("Retry-After") or 2))
            return http(method, url, headers, body, retry_429=False)
        raise HTTPFailure(
            method, url, error.code, error.read().decode("utf-8", "replace").strip()
        )
    except urllib.error.URLError as error:
        raise HTTPFailure(method, url, 0, str(error.reason))


def secret(context, name, key):
    """Read one key of a Secret in the livekit namespace.

    jsonpath output goes to our stdout buffer, never to a command line or a log.
    """
    try:
        raw = subprocess.run(
            [
                "kubectl", "--context", context, "-n", NAMESPACE,
                "get", "secret", name, "-o", f"jsonpath={{.data.{key}}}",
            ],
            check=True, capture_output=True, text=True,
        ).stdout
    except subprocess.CalledProcessError as error:
        # kubectl can be noisy (k3s logs a permission warning per call); keep
        # the last line, which is the error itself.
        lines = (error.stderr or "").strip().splitlines()
        fail(f"cannot read Secret {NAMESPACE}/{name}: {lines[-1] if lines else 'kubectl failed'}")
    try:
        return base64.b64decode(raw, validate=True).decode()
    except ValueError:
        fail(f"Secret {NAMESPACE}/{name} key {key} is not base64 text")


class Fluxer:
    """The parts of Fluxer's Admin API and bot REST API rotation needs."""

    def __init__(self, context, action, region):
        self.context = context
        self.region = region
        self.admin_key = secret(context, "voice-rotate", "adminApiKey")
        self.bot_token = secret(context, "voice-rotate", "botToken")
        self.reason = f"voice-rotate {action} {region or 'all'}"

    def admin(self, method, path, body=None):
        _, raw = http(
            method,
            API + path,
            {"Authorization": f"Admin {self.admin_key}", "X-Audit-Log-Reason": self.reason},
            body,
        )
        return json.loads(raw or b"null")

    def bot(self, method, path, body=None):
        _, raw = http(
            method, API + path, {"Authorization": f"Bot {self.bot_token}"}, body
        )
        return json.loads(raw or b"null")

    def channel_region(self, channel_id):
        """The channel's rtc_region, or None when the bot cannot see it."""
        try:
            channel = self.bot("GET", f"/channels/{channel_id}")
        except HTTPFailure as error:
            if error.status in (403, 404):
                return False, None
            raise
        return True, (channel or {}).get("rtc_region")

    def set_channel_region(self, channel_id, region):
        self.bot("PATCH", f"/channels/{channel_id}", {"rtc_region": region})


def load_servers(client):
    """{server id: {region, is_active, draining}} from the regions listing."""
    data = client.admin("GET", "/admin/voice/regions?include_servers=true")
    regions = data.get("regions") if isinstance(data, dict) else data
    servers = {}
    for region in regions or []:
        region_id = region.get("id") or region.get("region")
        for server in region.get("servers") or region.get("voice_servers") or []:
            server_id = server.get("id") or server.get("server_id")
            if not server_id:
                continue
            servers[str(server_id)] = {
                "region": region_id,
                "is_active": server.get("is_active", True) is not False,
                "draining": bool(server.get("draining")),
            }
    return servers


def load_counts(client):
    """{server id: voice-state count}.

    The endpoint's shape is not part of the contract, so the count is looked for
    as a plain mapping, under a wrapper key, or as a list of objects.
    """
    data = client.admin("GET", "/admin/gateway/voice-state-counts")
    containers = [data]
    if isinstance(data, dict):
        containers += [data.get("counts"), data.get("voice_state_counts"), data.get("servers")]
    counts = {}

    def record(server_id, value):
        if server_id and isinstance(value, int) and not isinstance(value, bool):
            counts[str(server_id)] = value

    for container in containers:
        if isinstance(container, dict):
            for server_id, value in container.items():
                if isinstance(value, dict):
                    record(server_id, value.get("count"))
                else:
                    record(server_id, value)
        elif isinstance(container, list):
            for item in container:
                if isinstance(item, dict):
                    record(item.get("server_id") or item.get("id"), item.get("count"))
    return counts


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def livekit_jwt(api_key, api_secret):
    """HS256 token for the server's own ListRooms, with only roomList granted."""
    now = int(time.time())
    header = b64url(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
    claims = b64url(
        json.dumps(
            {
                "iss": api_key,
                "sub": "voice-rotate",
                "nbf": now - 10,
                "exp": now + 300,
                "video": {"roomList": True},
            },
            separators=(",", ":"),
        ).encode()
    )
    signing_input = f"{header}.{claims}".encode()
    signature = hmac.new(api_secret.encode(), signing_input, hashlib.sha256).digest()
    return f"{header}.{claims}.{b64url(signature)}"


def list_rooms(context, region):
    """Room names on that region's server, via its Twirp API."""
    token = livekit_jwt(
        f"fluxer-{region}-1", secret(context, f"livekit-{region}", "apiSecret")
    )
    _, raw = http(
        "POST",
        LIVEKIT.format(region) + "/twirp/livekit.RoomService/ListRooms",
        {"Authorization": f"Bearer {token}"},
        {},
    )
    rooms = json.loads(raw or b"{}").get("rooms") or []
    return [room.get("name") for room in rooms if room.get("name")]


def state_path(region):
    return os.path.join(STATE_DIR, f"{region}.json")


def write_state(region, target, moved):
    path = state_path(region)
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(path + ".tmp", "w") as handle:
        json.dump({"target": target, "moved": moved}, handle, indent=2)
        handle.write("\n")
    os.replace(path + ".tmp", path)


def set_server(client, region, **fields):
    client.admin("PATCH", f"/admin/voice/regions/{region}/servers/{SERVERS[region]}", fields)


def status(client):
    servers = load_servers(client)
    counts = load_counts(client)
    for region in REGIONS:
        server_id = SERVERS[region]
        server = servers.get(server_id)
        if not server:
            print(f"{region:3} {server_id:6} not registered")
            continue
        print(
            f"{region:3} {server_id:6} is_active {server['is_active']!s:5}"
            f" draining {server['draining']!s:5}"
            f" voice states {counts.get(server_id, 0)}"
        )


def drain(client):
    region = client.region
    server_id = SERVERS[region]
    servers = load_servers(client)
    if server_id not in servers:
        fail(f"{server_id} is not registered with Fluxer (docs/voice.md)")
    for other, server in servers.items():
        if other != server_id and (server["draining"] or not server["is_active"]):
            fail(f"{other} is draining or inactive; finish that rotation first")

    # No new calls land on this server; the ones already there stay until their
    # channels are pointed elsewhere.
    set_server(client, region, draining=True)

    # A re-run after a crash keeps the first run's target and originals.
    previous = {}
    if os.path.exists(state_path(region)):
        with open(state_path(region)) as handle:
            previous = json.load(handle)
    counts = load_counts(client)
    candidates = [r for r in REGIONS if r != region]
    target = previous.get("target") or min(
        candidates,
        key=lambda r: (counts.get(SERVERS[r], 0), REGIONS.index(r)),
    )

    moved, leftovers = list(previous.get("moved") or []), []
    for name in list_rooms(client.context, region):
        match = GUILD_ROOM.match(name)
        if not match:
            leftovers.append(name)
            continue
        channel_id = match.group(2)
        visible, original = client.channel_region(channel_id)
        if not visible:
            leftovers.append(name)
            continue
        client.set_channel_region(channel_id, target)
        if all(entry["channel_id"] != channel_id for entry in moved):
            moved.append({"channel_id": channel_id, "original": original})
            write_state(region, target, moved)
        print(f"channel {channel_id}: {original or 'automatic'} -> {target}")

    deadline = time.monotonic() + 30
    remaining = 0
    while True:
        remaining = load_counts(client).get(server_id, 0)
        if remaining == 0 or time.monotonic() >= deadline:
            break
        time.sleep(3)

    if remaining:
        # Leftovers get a last chance: an inactive server is skipped at once by
        # Fluxer's placement, and their clients auto-rejoin elsewhere once
        # LiveKit stops. Rooms are never deleted: that would disable the
        # client's auto-rejoin.
        set_server(client, region, is_active=False)
        print(
            f"{server_id} still carries {remaining} voice states: "
            + ", ".join(list_rooms(client.context, region))
        )

    print(
        f"ready for maintenance: moved {len(moved)} channels to {target},"
        f" {len(leftovers)} leftovers"
    )


def restore(client):
    region = client.region
    url = LIVEKIT.format(region) + "/"
    try:
        code, _ = http("GET", url)
    except HTTPFailure as error:
        fail(f"{url} is not serving: {error}")
    if code != 200:
        fail(f"{url} answered {code}, not 200")

    set_server(client, region, is_active=True, draining=False)

    path = state_path(region)
    if not os.path.exists(path):
        print(f"restored {region}: 0 channels returned")
        return
    with open(path) as handle:
        state = json.load(handle)
    target = state.get("target")
    returned = 0
    for entry in state.get("moved") or []:
        channel_id = entry["channel_id"]
        visible, current = client.channel_region(channel_id)
        if not visible:
            print(f"channel {channel_id}: not visible to the bot, left as is")
            continue
        if current != target:
            # Somebody set it since: their choice wins.
            print(f"channel {channel_id}: region is {current!r}, not {target!r}, left as is")
            continue
        client.set_channel_region(channel_id, entry.get("original"))
        returned += 1
        print(f"channel {channel_id}: {target} -> {entry.get('original') or 'automatic'}")
    os.remove(path)
    print(f"restored {region}: {returned} channels returned")


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Drain a Fluxer voice region before maintenance, and restore it after.",
        epilog=(
            "Node to region: plat-bos -> bos, plat-nyc -> nyc, plat-home -> dc. "
            "Run drain before rebooting that node; run restore once its pod is Ready."
        ),
    )
    parser.add_argument(
        "command", choices=("status", "drain", "restore"), help="what to do"
    )
    parser.add_argument(
        "region", nargs="?", choices=REGIONS, help="region to rotate (drain, restore)"
    )
    parser.add_argument("--context", default="platform-admin", help="kubectl context")
    args = parser.parse_args(argv)
    if args.command != "status" and not args.region:
        parser.error("drain and restore need a region")

    client = Fluxer(args.context, args.command, args.region)
    try:
        {"status": status, "drain": drain, "restore": restore}[args.command](client)
    except HTTPFailure as error:
        print(f"voice-rotate: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
