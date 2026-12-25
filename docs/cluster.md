# Cluster layout and rules

This page describes the platform cluster at `cloud.2143.me` and the rules that keep it
safe to share. The NixOS side of every node lives in the dotfiles repository, under
`nixos/platform/`; everything that runs inside Kubernetes lives here.
Tenant procedures are in [tenancy.md](tenancy.md).

## Nodes

There are three k3s servers, each an embedded-etcd voter and a control-plane node. The
cluster keeps quorum with any one of them down.

|Node|Where|Public address|Mesh (`wg-plat`)|Tailnet|Allocatable|Role|
|---|---|---|---|---|---|---|
|`plat-bos`|Hostinger, Boston|`2.25.220.79`|`10.98.1.11`, `fd00:98::11`|`100.64.0.2`|4 CPU, 16 GiB|edge, tenants, `clusterInit` node|
|`plat-nyc`|Contabo, US East|`31.132.60.154`|`10.98.1.12`, `fd00:98::12`|`100.64.0.1`|6 CPU, 12 GiB|edge, tenants|
|`plat-home`|VM 150 on the home Proxmox host|none (home LAN `192.168.5.50`)|`10.98.1.13`, `fd00:98::13`|never joins|16 CPU, 16 GiB|platform-only voter|

Node labels and taints are set by the dotfiles module `nixos/platform/k3s.nix`:

- Every node has `2143.me/provider=<hostinger|contabo|bigp>` and `2143.me/site=<cloud|home>`.
- The two cloud nodes also have `2143.me/edge=true`.
- `plat-home` has the taint `2143.me/home=true:NoSchedule`.

Kubernetes is k3s `v1.36.6+k3s1`. The NixOS module pins the minor version (`pkgs.k3s_1_36`), so a nixpkgs bump
cannot move all three voters to a new minor at once.

## Networks

|Network|Range|What uses it|
|---|---|---|
|`wg-plat` mesh|`10.98.1.0/24`, `fd00:98::/64`, UDP 51820|etcd, the API, the kubelet and flannel VXLAN (both address families). No cluster port listens on a public interface.|
|`wg-home`|`10.97.0.0/24`, UDP 51821|pite, the home MikroTik and the two cloud voters. pite is `10.97.0.1`; `plat-bos` is `.11` and `plat-nyc` is `.12`. The MikroTik (`wg-platform`, listen port 51822) masquerades home LAN traffic to `10.98.0.1`, so home pods reach the voters and the voters reach home Typesense, Temporal and SeaweedFS. TCP 30017–30019 are open on this interface only, for `mongo-wg-proxy` (see [juush](#juush-john2143com)). `plat-home` has no `wg-home` interface; the cloud Alloy scrapes it over `wg-plat`.|
|Pods|`10.42.0.0/16`, `fd42:42:42::/56` (one `/24` and one `/64` per node)|flannel VXLAN over `wg-plat`|
|Services|`10.43.0.0/16`, `fd42:42:43::/112`|`kube-dns` is `10.43.0.10` and `fd42:42:43::a`|
|Cloud tailnet|`100.64.0.0/10`, `fd7a:115c:a1e0::/48`|headscale at `net.cloud.2143.me`. The only way friends reach the API, either directly on 6443 or through capsule-proxy on 30901.|

The cluster has been dual-stack since it was created. k3s cannot change dual-stack or the CIDRs
afterwards; doing so means rebuilding the cluster.

`plat-home` is behind the home NAT. It dials both cloud nodes over `wg-plat`, with a keepalive
of 25 s, and the cloud nodes learn its endpoint from that.

Do not push bulk data from home over `wg-plat` or `wg-home`. On 2026-12-20 an ~85 Mbps copy
(`kubectl exec | tar` through the API on `plat-home`) made `plat-bos`'s provider drop every new
UDP flow from the home WAN for ~35 min. `plat-home` went NotReady, and the home → Mongo
split-horizon rides the same path. Copy bulk data over TCP straight to a cloud node instead
(ssh, rate-limited). Tracked on card #902.

### What is open to the internet

|Port|Nodes|Why|
|---|---|---|
|TCP 22|all|SSH, key-only, for deploys|
|TCP 80, 443|`plat-bos`, `plat-nyc`|host nginx, the public edge|
|UDP 51820|`plat-bos`, `plat-nyc`|`wg-plat`; WireGuard ignores anyone it has no key for|
|UDP 51821|`plat-bos`, `plat-nyc`|`wg-home`; pite dials them, and WireGuard ignores anyone it has no key for|
|UDP 41641|`plat-bos`, `plat-nyc`|tailscale direct paths|
|UDP 2143|`plat-bos`, `plat-nyc`|Sunspot collar messages, forwarded to the tenant's Service at `10.43.0.143` (dotfiles `nixos/platform/sunspot-udp.nix`)|
|TCP 7881, UDP 7882|all|LiveKit WebRTC media for Fluxer voice ([voice.md](voice.md)); `plat-home`'s pair is dst-nat'ed by the MikroTik|

The API (6443) answers only on `wg-plat`, on `tailscale0`, and on `plat-home`'s LAN address
for the owner's kubeconfig. `plat-bos` (Hostinger) and `plat-nyc` (Contabo) each also sit behind
their provider's firewall, so a port opened only on the host is unreachable. Their rules are
generated from dotfiles in `edge-tofu` (`bin/fleet-ports.sh`, then `bin/fleet.sh apply`).

The only NodePort is capsule-proxy's 30901, on the cloud nodes. k3s runs kube-proxy with
`nodeport-addresses` limited to the tailnet ranges, so no NodePort answers on a public address or
on the home LAN; the headscale ACL then decides which tailnet users reach it.

### The edge, in order

1. Host nginx on the two cloud nodes takes public TCP 80 and 443. It never terminates TLS; it adds a
   PROXY protocol v2 header and forwards to `127.0.0.1:9080` and `127.0.0.1:9443`. The module is
   dotfiles `nixos/platform/edge.nix`.
2. Traefik runs as a hostNetwork DaemonSet on the `2143.me/edge=true` nodes. It binds only to
   loopback, trusts PROXY headers only from `127.0.0.1`, and has no Service or load balancer.
3. Routing is Gateway API only:
   - The Gateway `platform` carries the `:80` listener (ACME HTTP-01 and the HTTPS redirect) and
     the platform hostnames.
   - Each tenant has a Gateway `t-<tenant>`; a tenant with `dns01Hostnames`
     has a third Gateway `t-<tenant>-dns01` for those names' listeners (wildcard or concrete).
   - `argocd`, `openbao` and `headscale` have their own Gateways.

   All of them live in the `traefik` namespace.
4. cert-manager issues every certificate from Let's Encrypt:
   - `letsencrypt-http01` for single hostnames;
   - `letsencrypt-dns01` (deSEC webhook) for wildcards under `*.<tenant>.cloud.2143.me`;
   - `letsencrypt-dns01-native` (no-op `native-txt` solver, Application `native-webhook`)
     for names (wildcard or concrete) in zones cloud-dns serves itself (today `sunspot.pet`).

   The gateway-shim creates the Certificate for every listener.
5. Those platform hostnames get one HTTPS listener each on the `platform` Gateway: `whoami`
   (the edge smoke test) and `cloud.2143.me` (a static page), each admitting only its own
   namespace. `cloud.2143.me` is the only gated route: its HTTPRoute carries an `ExtensionRef` to
   the `crowdsec-bouncer` Middleware in its namespace, which Traefik can resolve because that
   namespace is listed in `providers.kubernetesCRD.namespaces`. CrowdSec itself is
   `platform/crowdsec`, the plugin tarball and ban page are `platform/traefik-plugin`, and the page
   is `platform/landing`.

   That page is served from a ConfigMap mount, which is a symlink farm, so it needs
   `SERVER_DISABLE_SYMLINKS=false`: static-web-server refuses any path containing a symlink and
   answers 403 for every request, while the pods stay Ready and the access log shows
   `OriginStatus 403` (#121).

### DNS (`cloud.2143.me` delegated; parent `2143.me` at deSEC, TTL 900)

- `cloud.2143.me` is delegated to `ns1.2143.me` and `ns2.2143.me` — the two edges — and served
  there by `charts/cloud-dns` from a zone generated out of the tenants' Gateways. The parent keeps
  only the NS and the DS. [dns.md](dns.md) is the runbook.
- Every A answer is a health-checked LUA record, so a dead edge leaves the answer within seconds;
  the records carry TTL 30.
- A tenant with `wildcardTLS` gets `*.<tenant>.cloud` and `_acme-challenge.<tenant>.cloud` from that
  generator ([tenancy.md](tenancy.md) explains why).
- Static zones (`sunspot.pet` today, `nativeDns01: true`) are served by the same cloud-dns
  DaemonSet and answer DNS-01 themselves, with no deSEC; [dns.md](dns.md) is the runbook.
- `kube.cloud.2143.me` has no record of its own, so in public DNS the wildcard answers it with the
  edges; that is what lets capsule-proxy's Let's Encrypt certificate pass HTTP-01. headscale's
  `extra_records` serve it to tailnet clients as `100.64.0.1`. MagicDNS answers only the first record, so it does not fail over by
  itself; `platform/headscale/configmap.yaml` describes the manual failover.
- The deSEC token that cert-manager uses has a default no-write policy, plus one TXT write policy
  per `_acme-challenge.<name>.acme` — the CNAME target, which stays in the parent zone. The
  `cloud-tenants` reconciler creates them from the tenant files; removing a tenant means removing its
  policy too.

## Identity

All logins go through Pocket ID at `au.2143.me`. Client IDs are public; client secrets live in
OpenBao, or in OpenBao's own auth config.

|Client|Used by|Type|
|---|---|---|
|`cloud-kube` (`098b557c-c4f5-4c7d-89af-cf97ef653114`)|kube-apiserver structured authentication, and every kubeconfig handed out|public, PKCE, redirect `http://localhost:8000`|
|`cloud-argocd` (`b3a1409e-f402-4de7-8f9a-2afd73b5c491`)|Argo CD SSO at `argo.cloud.2143.me`|confidential|
|`cloud-openbao` (`7ed0ae9d-184b-4f8d-9297-95bfd63bd744`)|OpenBao OIDC, root and tenant namespaces|confidential|
|`cloud-headscale` (`9e53309a-0389-494d-a8e1-f0cbc1e6801e`)|headscale login|confidential|

The API server maps `preferred_username` and `groups`, both with the prefix `oidc:`. Groups are:

|Pocket ID group|Grants|
|---|---|
|`platform-admins`|`cluster-admin` (`platform/rbac/platform-admins.yaml`), Argo `role:admin`, OpenBao `platform-admin`, full tailnet|
|`tenant-<tenant>-admin`|`tenant-workloads` (`platform/rbac/tenant-workloads.yaml`) in every namespace it creates, Capsule's `capsule-namespace-deleter` (so it can delete its own namespaces), Applications in `t-<tenant>-argo`, the tenant's Argo project and OpenBao namespace, and `tag:kube-api` on 6443 and 30901 (capsule-proxy) on the tailnet|

Break-glass access is the k3s client-certificate kubeconfig (`platform-admin`), which works without
Pocket ID.

## What runs where

Argo CD syncs `apps/` from the `root` Application. Waves run in order:

|Wave|Applications|
|---|---|
|-30|`root`|
|-20|`argocd` (self-managed; prune and selfHeal off)|
|-10, -9|`gateway-api-crds`, `traefik-crds`|
|-8|`cert-manager`|
|-7|`traefik`, `platform-gateway`|
|-6|`policy`, `platform-rbac`, `traefik-plugin` (CrowdSec bouncer tarball + ban page)|
|-5|`capsule`, `cluster-issuers` (selfsigned, HTTP-01)|
|-4|`openbao`|
|-3|`external-secrets`|
|-2, -1|`cnpg`, `cnpg-barman-plugin`, `psmdb-operator`|
|0|`argocd-sso`, `openbao-route`|
|1|`desec-webhook`, `native-webhook`, `headscale`, `openbao-snapshots`, `observability`, `crowdsec` (LAPI, AppSec, agent)|
|2|`cluster-issuers-dns01`, `kube-state-metrics`|
|3|`alloy`|
|4|`mongo` (needs the PSMDB operator from wave -2)|
|5|`whoami`, `landing` (cloud.2143.me, CrowdSec-gated), `john2143` (juush, below), `tenants` (ApplicationSet: one `tenant-<name>` per `tenants/*.yaml`)|
|6|`livekit` (Fluxer voice; [voice.md](voice.md))|

Capsule has two replicas with required pod anti-affinity, one preferring `plat-home` and one on a
cloud node; capsule-proxy runs on the cloud nodes. Capsule owns tenant namespaces: a tenant creates
`t-<tenant>-<name>` itself, Capsule refuses more than `maxNamespaces` and enforces one quota across
all of them, and it replicates the protected baseline (LimitRange, network policies, SecretStore)
into each namespace. capsule-proxy fronts the API for tenants, so their `kubectl get ns` lists only
their own namespaces. [tenancy.md](tenancy.md) has the model.

Only namespaces labelled `2143.me/home-allowed=true` may tolerate the home taint. OpenBao and MongoDB
run a member on every node. The platform's controllers (KEDA, cert-manager, External Secrets,
CloudNativePG, the MongoDB operator and one Capsule copy) prefer `plat-home` and restart on a cloud
node about two minutes after it is lost. They do not move back by themselves:
`kubectl -n <namespace> rollout restart deploy`. Public traffic, tenant pods and Argo CD stay on the
cloud nodes.

### juush (john2143.com)

Moved here from DOKS on 2026-12-20; the DOKS copy is gone (2143-k8s#30).

- `platform/john2143` serves 16 hostnames through the Gateway: `2143.me`, `2143.moe`, `2143.gay`
  and `devolved.us`, the `i.` host of each of those four, and `prod.john2143.com`,
  `up.brick.gay`, `i.brick.gay`, `i.dsstar.us`, `i.9s.pics`, `labs.2143.me`, `poe.sale` and
  `poe2.sale`. The apex
  A records point at both voters. Their certificates come from `letsencrypt-http01`.
- The app's database is the `mongo` replica set (`juush`, user `john2143`).
- The home cluster still runs a `john2143-com` web pod and the Temporal worker. Both reach the same
  set through split horizons:
  - Home DNS (lan-dns and k3s `coredns-custom`) maps `mongo-rs0-{0,1,2}.wg.2143.me` to the voters'
    `wg-home` addresses.
  - `mongo-wg-proxy` (hostNetwork nginx on the edge nodes) forwards 30017/30018/30019 to one
    member each.
  - mongod answers with the `wg` horizon because of the TLS SNI.
- The app reaches home Typesense, Temporal and SeaweedFS over `wg-home`.
- Secrets live at `platform/john2143/*`. `platform/john2143/mongo` is a copy of
  `platform/mongo/appuser`, because the namespace's role reads only its own subtree; rotate both
  together (`scripts/bao-seed-platform.sh john2143-mongo`).

## Observability

The platform cluster sends only node-level metrics to the home Mimir; there is
no platform Grafana or Mimir here.

- `observability` (wave 1) creates the namespace, a `node-exporter` DaemonSet on
  every node and the namespace NetworkPolicies. `kube-state-metrics` (2) runs
  one replica with only the `nodes` collector. `alloy` (3) is a single-replica
  Deployment on a cloud node that scrapes all three node-exporters and KSM.
- `node-exporter` listens on the node's `wg-plat` address at 9101. Its pod is
  `hostNetwork`, so the NixOS firewall is the real boundary: dotfiles opens 9101
  only on `cni0`, `wg-plat` and `wg-home`; the public and home-LAN interfaces
  never see it. The namespace NetworkPolicies narrow Alloy/KSM egress and KSM
  ingress but do not apply to the hostNetwork exporter.
- `wg-home` exists only on pite and the two cloud voters: pite is `10.97.0.1`,
  `plat-bos` `.11`, `plat-nyc` `.12`, UDP 51821. pite dials the two voters and
  keeps the mapping open. `plat-home` has no `wg-home` interface: the home LAN
  does not pass new UDP in either direction, so the single cloud Alloy scrapes
  its node-exporter over `wg-plat` instead. Only 9101 (node-exporter) and 8080
  (the pite Mimir proxy) cross `wg-home`.
- The Alloy remote-writes to `http://10.97.0.1:8080/api/v1/push` with
  `cluster="platform"` as an external label. pite's `socat` forwards that to
  `192.168.6.23:8080`; the home Mimir policy admits pite (`192.168.5.9/32`).
- pite blackbox-probes `10.97.0.11:9101` and `.12`; `PlatformTunnelDown` fires
  after 15 minutes of failure, and `BlackboxProbeFailed` skips the platform
  probes so the two alerts do not duplicate. `plat-home` has no direct probe;
  its health comes from the Alloy scrape and the KSM Ready condition.
- The series are node-exporter and `kube_node_status_condition` only; no tenant
  workload or platform application metrics leave the cluster.

## Storage

- The only StorageClass is `local-path`, the k3s default. That was a deliberate choice: there is no
  Longhorn and no replicated block storage.
- A PersistentVolume lives on one node's disk. It is pinned to that node, unavailable while the
  node is down, and lost with the node.
- Durability comes from the application:
  - Databases use CloudNativePG with replicas on both cloud nodes, plus object-store backups.
  - The exception is the MongoDB replica set in `mongo` (Percona operator, wave 4). MongoDB has no
    CNPG equivalent, so it is a 3-member replica set with one member per node - the third on
    `plat-home`, which the namespace's `2143.me/home-allowed` label admits. Its members' volumes are
    local-path like everything else, and object-store backups are not wired yet (card #472).
  - `john2143/john2143-com-files` (50 Gi, on `plat-bos`) is the juush upload cache. Every file in it
    also exists in SeaweedFS or the DO Spaces CDN, except files that were already empty everywhere
    before the move (audit 2026-12-20). The app's pruner keeps the disk at ≤50% and evicts only
    uploads flagged `rustfsBackedUp`.
  - Other state should be rebuildable or backed up by the tenant.
- Tenants get `requests.storage` and a PVC count through their quota. Tell every tenant about
  local-path when they are onboarded; their repo README states it.

## Secrets

- No secret is ever committed here. The OpenBao CA certificate is public and is committed on
  purpose.
- OpenBao is the cluster's store; External Secrets reads it. Platform paths follow
  `platform/<namespace>/<name>`. Each tenant has an OpenBao namespace `t-<tenant>` with KV `kv/`
  ([openbao.md](openbao.md)).
- Host secrets are agenix files in the dotfiles repository, decrypted with each node's SSH host
  key. They cover the k3s token, the etcd S3 key, the OpenBao static seal key and the tailnet
  pre-auth key.
  - Only the owner creates or commits `.age` files.
  - Reinstalling a node changes its host key, so its recipients must be re-encrypted.
- The OpenBao seal key exists only as a file on each node (`/run/openbao-seal/`). It is never a
  Kubernetes Secret and never appears in an etcd snapshot.

## Backups

|What|Where|Schedule and retention|
|---|---|---|
|etcd (all Kubernetes state)|B2 `2143-labs-public-argo/etcd/`, plus local copies on each node|00:00 and 12:00, 28 kept (two weeks)|
|OpenBao raft|B2 `2143-labs-public-argo/openbao/`|hourly at :15, 30 days|
|CNPG databases|Barman Cloud to the object store each cluster names; tenant clusters use the in-tree `barmanObjectStore`, because the Barman plugin's socket does not work under gVisor ([tenancy.md](tenancy.md#what-a-tenant-gets))|per cluster; no platform database exists yet|
|Tenant PVCs|none|the tenant's responsibility|
|MongoDB `mongo` (juush)|PBM to B2 `s3://2143-labs-public-argo/mongo`: nightly logical dump plus PITR oplog slices ([mongo.md](mongo.md#backups))|7 nightly dumps|
|Pre-cutover DOKS juush volumes|DO snapshots `doks-files-pvc-juush-cutover-20261220`, `doks-mongo-pvc-juush-cutover-20261220` (nyc1, tag `juush-cutover`)|one-off, taken 2026-12-20 (the volumes themselves were deleted); keep until a PBM restore drill has passed|

## Capacity

- Tenant pods run only on `plat-bos` and `plat-nyc`: 10 CPU and 28 GiB allocatable in total.
- Platform pods request about 1.2 CPU of that.
- Each tenant's quota `requests.cpu` is a reservation ceiling across all its namespaces, not usage.
  A second namespace shares that budget; it does not add a second one.
- Before adding a tenant or raising a quota, compare the sum of tenant `requests.cpu` and
  `requests.memory` with what is unrequested on the two cloud nodes. The tenant budgets are the
  `quota` blocks in `tenants/*.yaml`, which Capsule mirrors as `GlobalResourceQuota` objects:

```bash
kubectl --context platform-admin get globalresourcequota -o yaml
kubectl --context platform-admin describe node plat-bos plat-nyc | grep -A5 'Allocated resources'
```

Snapshot on 2026-11-29:

|Tenant|CPU requests|Memory requests|
|---|---|---|
|canary (test)|2|4 GiB|
|timestone|6|8 GiB|
|ewan|1|2 GiB|

That is 9 CPU of quota against about 8.8 CPU unrequested, so the cluster is already overcommitted
at the quota level. With one cloud node down, the survivor cannot hold every tenant. Size new
quotas from this; a 4-CPU node cannot hold a pod larger than 4 CPU.

## Rules

These are invariants. Breaking one needs a written reason in the change that does it.

1. **Git is the deploy.** A merge to `main` here, or to `master` in dotfiles, changes the cluster.
   The only imperative actions are:
   - the Argo bootstrap ([bootstrap.md](bootstrap.md));
   - refresh annotations and pod deletes;
   - the OpenBao scripts, run inside the pod by the owner;
   - headscale CLI reads and device cleanup;
   - the steps [tenancy.md](tenancy.md) names.
2. **Tenants never run on `plat-home`.** It sits on the home LAN.
   - The taint, the `home-opt-in` policy and `tenant-no-home-label` keep tenants off it.
   - `tenant-cloud-only` also pins every tenant pod to the cloud nodes, and `tenant-no-host`
     refuses `spec.nodeName`.
   - A tenant file with `homeAllowed: true` fails to render.
3. **`plat-home` never joins the tailnet**, and its WAN address is never published, except as the
   `dc` voice server's WebRTC media address ([voice.md](voice.md)). Tailnet peers exchange
   endpoints, so a friend's client would learn the home address. The voice exception is
   deliberate: call participants on `dc` learn the home WAN address, which is already public
   through `au.2143.me` and `john2143.com`; the owner chose a home voice region for its 300 Mbps
   uplink.
4. **Every tenant pod runs under gVisor and PSA `restricted`.** Tenants get no cluster-scoped
   rights beyond creating and deleting their own namespaces (through Capsule), cannot change their own quota or LimitRange, and cannot change the platform labels on
   their namespaces (`tenant-namespace-guard`).
5. **The API is reachable only over the tailnet**, plus the home LAN for the owner, and only with
   Pocket ID or the break-glass certificate. capsule-proxy's NodePort 30901 is the same boundary:
   tailnet addresses only, behind the headscale ACL.
6. **Secrets stay out of git.** They are read from OpenBao by External Secrets. Never pipe a secret
   through `bao kv put key=-`, because it keeps the trailing newline; use
   `scripts/bao-seed-platform.sh`.
7. **One owner per object.** No two Applications manage the same object. The gateway-shim owns
   listener Certificates, so charts declare none.
8. **Hosts:**
   - Deploy NixOS changes with the dead-man `deploy_host` procedure, in the order
     `plat-nyc` → `plat-home` → `plat-bos`. `plat-bos` goes last because it is the hardest to
     recover if SSH is lost.
   - Never change a node's NIC unit as a side effect.
   - Never move k3s to a new minor version without a planned upgrade.
9. **Storage is local-path.** Design for losing a node's volumes.
10. **DNS changes are deliberate.** deSEC rate-limits writes, and TTL is 900. Do not add exact
    records under `<tenant>.cloud` without a reason: they stop the platform wildcard from covering
    that subtree.

## Where things live

|Piece|Location|
|---|---|
|Node definitions, WireGuard, k3s flags, edge nginx, gVisor, API OIDC, tailnet client, seal key|dotfiles `nixos/platform/` (`nodes.nix` holds every per-node fact)|
|Home VM 150|`bigp-tofu/platform`|
|Cloud VMs `plat-bos` (Hostinger) and `plat-nyc` (Contabo), and both providers' firewalls|`edge-tofu/tofu/fleet`; firewall ports generated from dotfiles by `bin/fleet-ports.sh`|
|Everything in Kubernetes|this repository: `apps/`, `platform/`, `charts/tenant/`, `tenants/`|
|Platform observability|`platform/observability/`, `platform/kube-state-metrics/`, `platform/alloy/`; `wg-home` in dotfiles `nixos/platform/`|
|OpenBao procedures|[openbao.md](openbao.md)|
|Tenant procedures|[tenancy.md](tenancy.md)|
|Component bring-up record and rollbacks|[enable-later.md](enable-later.md)|
|Pinned versions|[versions.md](versions.md)|
