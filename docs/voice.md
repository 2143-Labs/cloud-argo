# Fluxer voice: three LiveKit regions

Fluxer at `https://chat.john.cloud.2143.me` (tenant `john`) runs with voice turned
on and three standalone LiveKit servers of its own, one per platform node. Each
server is a Fluxer *voice server* inside a Fluxer *region*; Fluxer places a
channel's call on one of them and is the only thing that knows where it is.

Nothing here is highly available. A room lives on exactly one server, so a call
on a server that dies drops. The three servers give rotation (take one down
without dropping a call, below) and a place for *new* calls to go when one is
down. Geography only matters for channels pinned to a region: with no GeoIP
database every automatic call goes to the default region.

## Layout

| Region | Server id | Node | Signalling endpoint | Media address |
|---|---|---|---|---|
| `bos` | `bos-1` | `plat-bos` | `wss://bos.livekit.cloud.2143.me` | `2.25.220.79` TCP 7881 / UDP 7882 |
| `nyc` | `nyc-1` | `plat-nyc` | `wss://nyc.livekit.cloud.2143.me` | `31.132.60.154` TCP 7881 / UDP 7882 |
| `dc` | `dc-1` | `plat-home` | `wss://dc.livekit.cloud.2143.me` | home WAN (dynamic), TCP 7881 / UDP 7882, dst-nat'ed to `192.168.5.50`; LAN clients use `192.168.5.50` directly |

**`dc` is the default region** (Fluxer admin → Voice → Regions, a runtime setting
rather than Git; changed from `nyc` on 2026-12-13). Fluxer has no GeoIP database
(`FLUXER_GEOIP_DB_PATH` is unset), so every channel left on "automatic" lands on
the default region, and `voice-rotate.py restore` sends channels back there.
`plat-home` was chosen because it has dedicated CPU and the most headroom:
`plat-nyc` runs out of vCPU under a large call and Contabo hides steal time,
while `plat-bos` shows 2–7 % steal. If `dc-1` is draining, inactive or marked
down, new calls are placed in another region (`selectServerOrFallback`), about
30–45 s after a home outage begins. Calls already on `dc-1` drop when it goes
down. The home upload has to carry each call's media, roughly 30 Mbit/s for
seven people with a screen share.

The Application is `apps/livekit.yaml`; the objects are in `platform/livekit/`:

- `externalsecret-<r>.yaml` — Secret `livekit-<r>`: the api_secret from OpenBao
  plus the whole `livekit.yaml`, rendered by ESO. The config is not a ConfigMap
  because only the Secret may hold the key.
- `deployment-<r>.yaml` — one replica, `hostNetwork`, pinned to its node. Media
  binds the node's own ports, so the pod shares the node's network namespace:
  7881/tcp and 7882/udp are opened by the dotfiles module `nixos/platform/voice.nix`
  and are public, 7880 is plain HTTP reached only over `wg-plat`.
  `livekit-dc` also tolerates the `2143.me/home` taint (the namespace carries
  `2143.me/home-allowed=true`) and runs a `wan-watch` sidecar.
- `service-<r>.yaml`, `httproute-<r>.yaml`, `gateway.yaml` — the Gateway `livekit`
  in namespace `traefik` has one HTTPS listener per region and cert-manager
  issues each certificate (the gateway-shim creates them). The names need no DNS
  change: `*.cloud.2143.me` already answers with both edges. The label before
  `.cloud` is a tenant name, so `livekit` is in the reserved list.
- `secretstore.yaml`, `serviceaccount-eso.yaml`, `openbao-ca.yaml` — ESO for this
  namespace. The OpenBao role is `livekit`, named after the namespace.

The namespace enforces PSA `privileged` because of `hostNetwork`; the home-opt-in
admission policy is what requires the `2143.me/home-allowed` label.

Fluxer's side of the contract, and the reason rotation is possible:

- A channel's call is placed on one server. Fluxer health-checks every server
  every 15 s and marks one down after two failures.
- `draining: true` means no new calls; calls already there stay.
- `is_active: false` means placement skips the server immediately.
- Changing a channel's `rtc_region` makes Fluxer delete the room's server binding
  and tell the clients about a new server. A client hot-swaps: it connects to the
  new server, re-publishes mic, camera and screen-share tracks, then leaves the
  old one. A swap that fails or takes longer than 10 s is aborted and the client
  stays where it was.
- DM calls, group calls, stage audience rooms and guilds without the bot cannot
  be re-pointed. They are "leftovers": they stay on the server, drop when it
  stops, and reconnect by themselves. Tested 2026-12-12 with a DM call from the
  iOS app: the client kept its server address and rejoined the *same* server once
  the new pod was up, even with `is_active: false`. Fluxer was never asked to
  place it again. A leftover therefore sits out the whole restart, about 100 s
  that time, and does not move to another region.

## Secrets

All of them are read by External Secrets from OpenBao (`docs/openbao.md`), seeded
with `scripts/bao-seed-platform.sh livekit`:

| OpenBao path | Property | Becomes |
|---|---|---|
| `platform/livekit/bos-1` | `apiSecret` | Secret `livekit-bos`, key `apiSecret` and the `keys:` entry in `livekit.yaml` |
| `platform/livekit/nyc-1` | `apiSecret` | same, server `nyc-1` |
| `platform/livekit/dc-1` | `apiSecret` | same, server `dc-1` |
| `platform/livekit/voice-rotate` | `adminApiKey` | Secret `voice-rotate`, used by `scripts/voice-rotate.py` |
| `platform/livekit/voice-rotate` | `botToken` | same |

The LiveKit api key *ids* are public and live in git: `fluxer-bos-1`,
`fluxer-nyc-1`, `fluxer-dc-1`. They are what `fluxerd voice-config --id <r>-1`
registered and what the `keys:` block must use. Only the secret is in OpenBao.

**Rotating one server's api_secret** (also the fix if a key leaks). Do this
inside a rotation, never on a live region: `--id <r>-1`, an id that is already
registered, asks `fluxerd` for *a new config with a new secret* (its `--id` help
says so), and it stores that secret in Fluxer at once. The running LiveKit keeps
the old one until it restarts, so between steps 2 and 5 Fluxer mints tokens the
server refuses and anybody joining in that window fails. Start with `drain <r>`
(`Rotation` below), which stops new calls being placed there.

1. `scripts/voice-rotate.py drain <r>`.
2. In `fluxer-0`, re-register the server, writing the output to a file so the
   secret does not land in your terminal scrollback (a transcript can capture
   scrollback; that is how the first three secrets leaked on 2026-12-12):
   ```fish
   kubectl --context platform-admin -n t-john-fluxer exec fluxer-0 -- \
     fluxerd voice-config --endpoint wss://bos.livekit.cloud.2143.me \
       --region bos --id bos-1 --ip 2.25.220.79 > /tmp/livekit-bos.yaml
   ```
   (`--soft-limit 50` instead of `--ip` for `dc`.) The file is a whole
   `livekit.yaml`; the secret is the value under `keys:` for `fluxer-bos-1`.
3. Write that one value to OpenBao with a hidden prompt, so it is never in a
   command line or in shell history:
   ```fish
   read -s -P 'new apiSecret: ' S; and printf '%s' $S | bao kv patch platform/livekit/bos-1 apiSecret=-; set -e S
   ```
   Run it where you are logged in to bao (the workstation, or the OpenBao pod).
   `scripts/bao-seed-platform.sh livekit` is **not** the tool for this: its entry
   asks for all five values and `store()` aborts on an empty answer, so it is for
   first-time seeding, not for changing one.
4. Make ESO pick it up now instead of within its hour, and check the Secret holds
   the new value (64 characters, not the old one):
   ```fish
   kubectl --context platform-admin -n livekit annotate externalsecret livekit-bos force-sync=(date +%s) --overwrite
   kubectl --context platform-admin -n livekit get secret livekit-bos -o jsonpath='{.data.apiSecret}' | base64 -d | wc -c
   ```
5. `kubectl --context platform-admin -n livekit rollout restart deploy/livekit-bos`
   Use `rollout restart`, never `delete pod`. The pods use host ports, and only a
   rollout waits for the old pod to exit (`strategy: Recreate`). After a delete,
   the replacement starts at once and crash-loops on
   `bind: address already in use` until the old pod's 60 s grace period ends.
   Wait for the pod to be Ready: `kubectl --context platform-admin -n livekit get
   pod -l app.kubernetes.io/instance=livekit-bos`.
6. Prove both sides agree **before** putting the region back. This signs a token
   with the value from the Secret and asks the server for its rooms, so it only
   succeeds if LiveKit loaded the same secret. Run it from a cloud-argo checkout:
   `[]` is a pass, an authentication error is a fail (fix it while the region is
   still drained, and nobody notices).
   ```fish
   python3 -c 'import importlib.util as u; s=u.spec_from_file_location("v","scripts/voice-rotate.py"); m=u.module_from_spec(s); s.loader.exec_module(m); print(m.list_rooms("platform-admin","bos"))'
   ```
7. `scripts/voice-rotate.py restore <r>`, then join a call in that region.
8. Delete the file: `shred -u /tmp/livekit-bos.yaml`.

Before step 2, check the server is really empty: `drain` reports voice states
(Fluxer's view), not LiveKit's. `list_rooms` can still name a room after
everyone moved, either for its 300 s empty timeout or because a **stale
session** is in it: a client LiveKit still holds open but Fluxer has no voice
state for, publishing no tracks. On 2026-12-14 one had sat on `dc` for 26 h.
Restarting drops only that session, which nobody can hear or see.

A session still on the server at the restart (a DM leftover, or that stale
session) comes back by itself: its client retries with its old token, gets
`401 token signature is invalid` (proof the old secret is dead), fetches a new
token from Fluxer and rejoins, about 12 s on 2026-12-14. Fluxer may place it in
another region if this one is still draining.

All three were rotated this way on 2026-12-14 with a 3-person call live: `bos`
and `nyc` empty, then `drain dc` hot-swapped the call to the rotated `bos` (the
real-client test of its new secret) and `restore dc` brought it back.

**The Admin API key expires** 365 days after it is created (admin panel →
Configuration → Admin API Keys, name `voice-rotate`). When the script starts
failing with 401, re-create the key with the same ACLs
(`voice:region:list`, `voice:server:list`, `voice:server:update`,
`gateway:memory_stats`), re-seed `voice-rotate:adminApiKey`, and delete the
Secret so ESO refreshes at once:
`kubectl --context platform-admin -n livekit delete secret voice-rotate`.

## Rotation

Rotation is on demand — before a node reboot and before a LiveKit upgrade, never
on a schedule. Node to region: **`plat-bos` → `bos`, `plat-nyc` → `nyc`,
`plat-home` → `dc`.** The script moves calls only and never touches a secret;
rotating one is the manual procedure in `Secrets` above, done between `drain` and
`restore`.

The script is `scripts/voice-rotate.py`, Python 3 standard library only, and
reads its secrets from the cluster. Use a checkout of `main` (the script is not
installed anywhere):

```bash
git -C ~/repos/cloud-argo fetch origin
git -C ~/repos/cloud-argo worktree add --detach ~/repos/worktrees/cloud-argo-livekit-ops origin/main
python3 ~/repos/worktrees/cloud-argo-livekit-ops/scripts/voice-rotate.py status
# ... drain / restore ...
git -C ~/repos/cloud-argo worktree remove ~/repos/worktrees/cloud-argo-livekit-ops
```

`status` prints one line per server: region, server id, `is_active`, `draining`
and the number of voice states it carries.

`drain <region>`:

1. Refuses to run (exit 2, nothing changed) if any *other* server is draining or
   inactive: one rotation at a time.
2. Sets `draining: true` on that server, so no new call lands there.
3. Picks the other region with the fewest voice states (`bos`, `nyc`, `dc` order
   breaks ties) as the target. There is no flag to choose it; to force one,
   write `{"target": "dc", "moved": []}` to the state file below before running
   `drain` (it honours a saved target, as after a crash). Used 2026-12-13 to move
   a 7-person call from `nyc` to `dc` instead of the tie-winner `bos`.
4. Lists the server's rooms through its own `ListRooms` API and, for every
   `guild_<guild>_channel_<channel>` room, reads the channel and PATCHes its
   `rtc_region` to the target. A bot that is not in that guild (403/404) leaves
   the room as a leftover. The state file is rewritten after each success:
   `$XDG_STATE_HOME/voice-rotate/<region>.json` (default
   `~/.local/state/voice-rotate/`). After a crash, run `drain` again: it keeps the
   saved target and originals and only adds channels it has not moved yet.
5. Polls the voice-state count for up to 30 s, then — if anything is still there
   — sets `is_active: false` so no new call is placed there, and prints the
   leftovers' room names. Those calls stay on the server through the restart
   (see "How a call moves").
6. Ends with `ready for maintenance: moved N channels to <target>, M leftovers`.

Then do the maintenance (`kubectl --context platform-admin -n livekit rollout
restart deploy/livekit-<r>` for a plain restart, never `delete pod`), and once `kubectl --context platform-admin -n livekit get
pod -l app.kubernetes.io/instance=livekit-<r>` is Ready:

`restore <region>`:

1. `https://<region>.livekit.cloud.2143.me/` must answer 200, or it aborts
   (exit 2) — the pod is not really back.
2. Sets `is_active: true, draining: false`.
3. For each channel in the state file whose `rtc_region` is still the target,
   PATCHes it back to what it was (automatic included). A channel somebody has
   changed since is left alone and named. Then it deletes the state file.
4. Ends with `restored <region>: N channels returned`.

Room names are never deleted: a `ROOM_DELETED` event disables the client's
auto-rejoin, which is how a leftover comes back.

**Unplanned outage.** Nothing needs running. Fluxer marks the server down after
two failed health checks. Calls on it reconnect on their own, and camera and
screen share have to be restarted. A client that keeps retrying the dead server,
as the iOS app did with a leftover, only comes back when that server does; this
was not tested with an outage. `restore` is only for a rotation
that was started by hand.

**Hot-swap caveats.** Calls with an `e2ee_key` skip the hot-swap (the instance
default `voice_e2ee_scope` is `guild_feature_only`, so they are off). If a
client's swap fails, it stays on the old server and reconnects when that server
goes away — the rotation still works, it just is not seamless for that client.

## Upgrades

One Deployment per PR, with a new image digest in `docs/versions.md` and the
Deployment:

1. `scripts/voice-rotate.py drain <region>`.
2. Merge the image bump.
3. Wait for the pod to be Ready, then `scripts/voice-rotate.py restore <region>`.

Never bump all three at once: a rotation targets another *region*, so one server
has to be healthy and undrained.

## WAN changes

`dc` sits behind the home router, so its media address is the WAN address, which
changes when the ISP renumbers. LiveKit learns its external address once, at
start (`rtc.use_external_ip: true`), so an unchanged config would keep
advertising the old address.

The `wan-watch` sidecar in `livekit-dc` polls `https://api.ipify.org` every five
minutes and, when the address changes, kills the server inside the shared process
namespace (`shareProcessNamespace: true`, `pkill -KILL -x livekit-server`). The
container restarts in place and STUN discovers the new address. Calls on `dc`
reconnect on their own, by the same path as an unplanned outage, and camera
and screen share need restarting.

Its log is the record: `kubectl --context platform-admin -n livekit logs
deploy/livekit-dc -c wan-watch` prints `WAN IP <address>` at start and
`WAN IP changed <old> -> <new>; restarting livekit` on a renumber. If the
sidecar reads nothing (busybox `wget` without TLS in the image), switch its URL to
`http://api.ipify.org`.

A renumber also needs the MikroTik rule to follow, which it does: the rule
dst-nats to `192.168.5.50`, not to a WAN address.

## Adding a guild

A guild's calls only move seamlessly if the `voice-rotate` bot is in that guild,
because `rtc_region` is changed with the bot's own credentials and requires
`MANAGE_CHANNELS` + `UPDATE_RTC_REGION` there.

Install it with the authorise URL below, one guild per authorisation
(`9007199254741008` is exactly those two bits):

```
https://chat.john.cloud.2143.me/api/v1/oauth2/authorize?client_id=<application id>&scope=bot&permissions=9007199254741008
```

Without it, that guild's calls are leftovers on every rotation: they drop for
the length of the restart and come back on the same server, with camera and
screen share to restart. The application
id is under User Settings → Applications → `voice-rotate`.

## Troubleshooting a user who cannot join

The client's console shows `signal connected` / `connected to Livekit Server`,
then about 15 s later `client leave request received (action=1)`, a failed
resume and `LiveKit connection failed`, and it tries the next region with the
same result. The server logs `participant closing` without media. Signalling
(443, through the edges) works; the media path (UDP 7882, TCP 7881 straight to
the node) does not. If it fails on every region, it is the user's side.

To prove it, capture on the node while they join, filtered to their address:
`tcpdump -ni any 'host <ip> and not port 443 and not port 53'`. Nothing arriving
on 7881/7882, and our connectivity checks answered with ICMP port unreachable,
means their packets never leave their network.

Causes seen:

- **Port-only dst-nat on the user's router** (2026-12-12): a user hosting their
  own LiveKit had a hairpin rule `iifname "br0" udp dport 7882 dnat to <their
  LiveKit>` with no destination match, so every LAN packet to *any* host on
  7881/7882 went to their own server. `nc -zv <our node> 7881` "succeeded" while
  our node saw nothing. Fix on their side: match the public address
  (`ip daddr <their WAN>`) in the hairpin rule.
- **No UDP at all** (VPN, a browser policy blocking non-proxied UDP): the
  client offers no UDP candidates and lands on TCP 7881. It works, with more lag.

A whole region on TCP is ours: before cloud-argo#128, `bos` and `nyc` mapped
every local IPv4 address to `node_ip` and never answered IPv4 UDP checks, so
every IPv4 client fell back to TCP. The `participant active` log line names
the selected candidate pair; `udp4`/`udp6` is healthy.
