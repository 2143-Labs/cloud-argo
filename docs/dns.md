# DNS: `cloud.2143.me` on our own nameservers

`cloud.2143.me` is not a pair of A records at deSEC any more. It is a zone this
cluster serves, delegated from the `2143.me` parent, signed, and generated from
the tenants' Gateways so that its answers only name the edges that are actually
reachable.

## What answers what

|Name|Answered by|Reachable through|
|---|---|---|
|Rest of `2143.me` (outside `cloud`)|deSEC (`ns1.desec.io`, `ns2.desec.org`)|the parent zone, unchanged|
|`cloud.2143.me` and everything below|our PowerDNS, both edges|parent NS delegation + DS|
|`sunspot.pet` and everything below|our PowerDNS, both edges|registrar NS delegation (`ns1.2143.me`, `ns2.2143.me`) + DS|

`ns1.2143.me` is `2.25.220.79` (plat-bos), `ns2.2143.me` is `31.132.60.154`
(plat-nyc). The parent holds only the delegation:

```
cloud.2143.me.  900 IN NS ns1.2143.me.
cloud.2143.me.  900 IN NS ns2.2143.me.
cloud.2143.me.  900 IN DS 31588 13 2 6c0a666c…a1f0f9
```

`sunspot.pet` is registered at Porkbun and was delegated from deSEC to the same
two nameservers; its zone is static (apex and wildcard only, no tenant logic):

```
sunspot.pet.  IN NS ns1.2143.me.
sunspot.pet.  IN NS ns2.2143.me.
sunspot.pet.  IN DS 34249 13 2 b74351c4…8d4823
```

The names `ns1.2143.me` and `ns2.2143.me` are registered as host objects (glue
records) on `2143.me` at Porkbun. `.me` and `.pet` are both Identity Digital,
which refuses an NS reference to an in-zone host that does not exist at the
registry — the host objects are what made the `sunspot.pet` delegation possible.

The seven `*…cloud` A RRsets that used to carry this zone at deSEC (`cloud`,
`*.cloud`, `*.demo.cloud`, `*.ewan.cloud`, `*.hamfie.cloud`, `*.john.cloud`,
`*.timestone.cloud`) were deleted in the 2026-12-12 cleanup, after the DS was
validating and the soak had passed. Backup copies of the pre-cleanup zone and the
policy list are only in that session's baseline; recreate the A RRsets from the
two edge IPs at TTL 900 if you need them (see [Going back](#going-back)).

The `2143.me` **registration** moved from Namecheap to Porkbun on
2026-12-17T09:09Z (transfer lock on, expiry 2028-05-02). That does not touch DNS:
the nameservers at the registry are still `ns1.desec.io` and `ns2.desec.org`, and
the parent zone and the `cloud` DS still live at deSEC. Do not take Porkbun's
"move DNS to us" option while DNS is meant to stay at deSEC — a new host would
sign the zone with a different key and the DS would mismatch until re-published.

## What it depends on

Four things have to hold, or the zone stops answering:

- **The edge firewall allows `53/tcp` and `53/udp` from any source.** The whole
  zone depends on it now, and the rules live in the provider's control plane,
  not in this repository — a firewall change on an edge is a DNS change. The
  group that carries the edge rules applies with a delay of tens of seconds, so
  a probe taken immediately after a change proves nothing.
- **Each node's public address matches `edgeNodes` in `values.yaml`.** dnsdist
  binds `<that address>:53` from a table keyed on `spec.nodeName` and asserts on
  an unknown node rather than binding `0.0.0.0:53`. A new edge needs an entry in
  that table and in `dnsdist.conf`'s address map.
- **The parent and the registrar still delegate** — `cloud.2143.me NS
  ns1/ns2.2143.me` at deSEC and `sunspot.pet NS ns1/ns2.2143.me` at Porkbun,
  each with its matching DS.
- **OpenBao is reachable when the pods start.** The CSK arrives through an
  ExternalSecret; without it the `keys` init fails closed and PowerDNS does not
  start. That is deliberate: serving unsigned would break validating resolvers
  instead of failing loudly.

## What runs

`charts/cloud-dns/`, one Application, a DaemonSet on `2143.me/edge=true` — so
plat-bos and plat-nyc, never plat-home.

|Container|Role|
|---|---|
|`dnsdist`|hostNetwork, binds that node's public address on `:53`, forwards to PowerDNS on loopback. Everything public-facing is a dnsdist decision.|
|`pdns`|PowerDNS authoritative 5.1.7 on `127.0.0.1:5300`, bind backend, zone file under `/zones`|
|`reload`|`pdns_control reload` when a zone file changes, checked every 5 s|
|`zonegen`|re-renders the zones on its own interval|

Init containers run in order: `fix-perms` (host dirs to uid 953), `zonegen-once`
(the zone files must exist before pdns starts), `keys` (imports each zone's CSK).

`dnsdist` refuses `ANY`, `AXFR`, `IXFR` and every name outside the zones listed
in `values.yaml` before a backend is queried, and rate-limits per source address:
over 20 qps over UDP it answers `TC` so the client retries over TCP, over 100 qps
it drops. Being refused is the designed answer — `dig any` and `dig axfr`
returning `REFUSED` is not a fault.

## The zone is generated, never edited

`charts/cloud-dns/files/zonegen.py` asks the API server for Gateways labelled
`2143.me/tenant` in `traefik`, and renders a tenant for each one whose hostnames
include `*.<tenant>.cloud.2143.me`. Names in `values.yaml` `reserved`
(`argo`, `bao`, `net`, `whoami`, …) are platform names and never become tenants.

`values.yaml` `zones` is the list of zones: `kind: tenants` is the Gateway-derived
zone; `kind: static` zones (currently `sunspot.pet`) get just the apex and `*`
rows from the same `ifurlup` expression, with no tenant records.

|Record|TTL|Meaning|
|---|---|---|
|`@ SOA` / `@ NS`|3600 / 900|serial is CRC32 of the rendered body, so an unchanged zone never bumps it|
|`@ LUA A`, `* LUA A`|30|health-checked answer for the apex and for any name below `cloud`|
|`<tenant>`, `*.<tenant>` LUA A|30|health-checked answer for that tenant|
|`_acme-challenge.<tenant> CNAME`|300|→ `_acme-challenge.<tenant>.acme.2143.me.`, in the parent zone|

The generated file is guarded: an API failure keeps the existing file rather
than blanking the zone, a render that would drop a tenant is refused, and a
render missing a challenge CNAME is refused. Those refusals appear in the
`zonegen` container log; a zone that stops changing is the symptom to look for,
not a zone that empties.

## Only healthy edges are named

Every A answer is a LUA record:

```
ifurlup('https://whoami.cloud.2143.me/health',
        {'2.25.220.79', '31.132.60.154'},
        {selector='all', backupSelector='all', minimumFailures=2})
```

`minimumFailures=2` means an edge leaves the answer after two failed checks and
returns on the first success. Authoritative answers change within ~15 s; public
resolvers a little later, bounded by the 30 s TTL plus their own caching.
`whoami` is GET/HEAD only, so a POST cannot fake a healthy edge.

## DNSSEC

Each zone has its own CSK, algorithm 13:

| Zone | Tag | OpenBao path |
|---|---|---|
| `cloud.2143.me` | `31588` | `platform/cloud-dns/dnssec` |
| `sunspot.pet` | `34249` | `platform/cloud-dns/dnssec-sunspot` |

Each private half is in OpenBao (field `private`), pulled into the namespace by
the ExternalSecret (as `/keys/csk.private` and `/keys/sunspot.private`), and
imported by the `keys` init into `/var/lib/pdns/dnssec.db` on each edge.
`files/expected-ds.txt` records one DS line per zone; `keys` fails closed if a
zone's imported key does not match its DS line. `scripts/cloud-dns-anchor.conf`
holds only the `cloud.2143.me` key as a trust anchor for `delv`.

The chart cannot rotate a key: `keys` asserts **exactly one** key per zone, so
there is no publish-both-then-swap window. A rotation is a DS-first dance — see
[Recovery](#recovery).

Verify the delegations are signed end to end:

```bash
dig +dnssec @1.1.1.1 x.<tenant>.cloud.2143.me A     # expect flags: … ad
delv -a scripts/cloud-dns-anchor.conf +root=cloud.2143.me x.<tenant>.cloud.2143.me A
                                                     # expect "; fully validated"
dig +dnssec @1.1.1.1 sunspot.pet SOA                # expect flags: … ad
```

## ACME

Tenant wildcard certificates (`*.<tenant>.cloud.2143.me`) are issued through
deSEC; the cluster only publishes the challenge TXT by CNAME delegation (zones
cloud-dns serves itself use native DNS-01, below):

1. cert-manager asks for `*.<tenant>.cloud.2143.me` through
   `letsencrypt-dns01`, whose `cnameStrategy: Follow` makes it treat a CNAME at
   the challenge name as the place to write.
2. Our zone answers `_acme-challenge.<tenant>.cloud.2143.me` with a CNAME into
   `_acme-challenge.<tenant>.acme.2143.me`, which is in the **parent** zone.
3. The TXT lands there, through the `cloud-cert-manager` deSEC token.

That token's default policy is read-only, so every wildcard tenant needs an
explicit TXT write policy at `_acme-challenge.<tenant>.acme`. The `cloud-tenants`
reconciler in `2143-Labs/argo` creates them, from the tenant files, inside a
15-minute window (`desec_window`). A new tenant therefore needs its reconciler
run before its first certificate can issue — which is why onboarding waits for
the reconciler, not for the certificate.

The reconciler no longer writes tenant A records. It must not: the delegation
owns those names.

### Native DNS-01 (zones cloud-dns serves itself)

Zones that cloud-dns serves as static zones and that set `nativeDns01: true` in
`charts/cloud-dns/values.yaml` (today `sunspot.pet`) answer DNS-01 themselves,
with no deSEC involved:

1. A Certificate in namespace `traefik` uses `letsencrypt-dns01-native` (or the
   staging twin), whose selector lists those zones
   (`platform/cluster-issuers-dns01/native-issuer.yaml`).
2. cert-manager hands the challenge to the `native-txt` solver: Application
   `native-webhook`, APIService `v1alpha1.acme-native.2143.me`. It is a no-op
   and runs apart from `desec-webhook` because the webhook library cannot serve
   two solvers in one process.
3. zonegen on both edges reads the Challenge objects in `traefik` and renders
   `_acme-challenge.<name> 60 TXT "<key>"` into the zone; the record drops out
   once the Challenge is final or deleted.
4. The issuer skips cert-manager's self-check (`waitInsteadOfSelfCheck: 60s`):
   cert-manager resolves only through 1.1.1.1/8.8.8.8
   (`--dns01-recursive-nameservers-only`), and an early miss there would cache
   NODATA for the zone's 300 s negative TTL.

Adding a zone: set `nativeDns01: true` on it and add it to both native issuers'
`dnsZones`. A tenant then lists its names (wildcard or concrete) in `dns01Hostnames`.

## Operating it

```bash
# authoritative answer, straight to one edge
dig +norec @2.25.220.79 cloud.2143.me SOA
dig +norec @31.132.60.154 sunspot.pet SOA
dig +norec @31.132.60.154 x.<tenant>.cloud.2143.me A

# through the delegation
dig +trace x.<tenant>.cloud.2143.me A

# the monitor, on demand
gh workflow run dns-monitor.yml -R 2143-Labs/cloud-argo
```

`scripts/validate-cloud-dns.sh` is what the workflow runs: SOA over UDP and TCP
with `aa`, the A answer within the edge set, the challenge CNAME, exactly one
DNSKEY, `delv` validation, an RRSIG with more than three days left, and a
refusal for out-of-zone names — on both edges, 16 checks.

**The schedule fires, but not on its 15-minute cadence.** It did not run at all
on 2026-12-12, then fired once at 20:43Z that day; between then and 2026-12-17
it produced 13 successful runs, roughly every four to seven hours rather than
every 15 minutes (GitHub's scheduler throttles low-activity repos, and the state
stays `active` throughout). Treat it as a several-times-a-day check, not a
15-minute one: `gh run list --event schedule` is the only way to see what it is
actually doing.

A changed tenant reaches DNS in about one `zonegen` cycle plus a reload. To
force it: `kubectl -n cloud-dns rollout restart ds/cloud-dns`.

## Recovery

**One edge dies.** Nothing to do. It leaves the answers after two failed checks.

**The zone stops matching the tenants.** Look at the `zonegen` container log
first — the generator refuses to shrink and says so. Fix the input (a Gateway
label or hostname) rather than the zone file, which is overwritten.

**A bad zone reached the public.** `kubectl -n cloud-dns rollout restart ds/cloud-dns`
re-renders from the current Gateways; if the input itself is wrong, fix it and
let the generator converge. Serving the previous file is what an API failure
does, so a wrong-but-well-formed zone is only undone by correcting its input.

**Rollback of the DS** (a DS/DNSKEY mismatch, which shows up as `SERVFAIL` from
validating resolvers):

```bash
env -u DESEC_TOKEN desec --non-blocking delete-record -t DS -s cloud 2143.me
```

Then leave the keys and the NS alone for at least 1200 s — until both deSEC
servers have stopped serving the DS — so resolvers can forget the signed state
instead of failing with it. The zone then answers unsigned, which resolvers treat
as insecure rather than broken.

**Key loss or compromise.** Delete the DS **first** so the zone goes insecure
rather than `SERVFAIL`, then generate a new key for that zone
(`ZONE=<zone> scripts/cloud-dns-keygen.sh`), write it to the zone's OpenBao
path, remove `/var/lib/pdns/dnssec.db` on both edges so `keys` re-imports, update
`files/expected-ds.txt` and (for `cloud`) `scripts/cloud-dns-anchor.conf`, and
publish the new DS last. Never leave a DS published for a key that is not
answering.

**Going back** — to deSEC answering `cloud.2143.me` again:

1. The seven A RRsets were deleted on 2026-12-12. Recreate them first, both edge
   IPs at TTL 900: `cloud`, `*.cloud`, `*.demo.cloud`, `*.ewan.cloud`,
   `*.hamfie.cloud`, `*.john.cloud`, `*.timestone.cloud` (`desec add-record -t A
   -s <subname> -r 2.25.220.79 -r 31.132.60.154 --ttl 900 2143.me`; the bare
   `cloud` A may be refused while the NS exists, which is expected).
2. Delete the NS RRset at deSEC.
3. Keep this DaemonSet serving for at least 3600 s after the delete, so
   resolvers holding our delegation are not pointed at nothing.

Without step 1 the name falls through to `*.2143.me CNAME 2143.me.`, which is
the wrong host and fails TLS.

## Things that cost time here

- **A closed TCP port on plat-bos answers with silence, not `RST`.** A timeout
  is indistinguishable from a filter, so never conclude "blocked" from `nc -z` or
  `dig +tcp` against a port with nothing behind it. Bind a listener, or query
  something that is actually running.
- **The edge firewall applies with a delay of tens of seconds.** A probe taken
  immediately after a rule change proves nothing either way.
- **The `*` LUA record answers at any depth.** `a.b.c.cloud.2143.me` and
  `x.demo.deep.cloud.2143.me` both return both edges, which is what lets one
  record stand in for deSEC's per-tenant wildcards. Do not "fix" it into
  per-tenant records.
- **`REFUSED` is the design** for `ANY`, `AXFR`, `IXFR` and out-of-zone names.
- **dnsdist 2.1.4 has no response-rate-limiting and no DNS cookies.** Amplification
  defence is the per-source limits above plus the providers' DDoS filtering; do
  not invent config for knobs that do not exist in that build.
