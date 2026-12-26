# Tenancy

Friends get a slice of the platform cluster. This page is the operator's guide: what a slice is,
how to onboard a friend, how to change a slice, and how to remove one. The cluster itself and its
invariants are in [cluster.md](cluster.md).

Several independent mechanisms isolate a slice, so a mistake in one does not remove the floor
under the others:

|Layer|Mechanism|Where|
|---|---|---|
|Kernel|gVisor (`runtimeClassName: gvisor`) on every tenant pod|`platform/policy/tenant-runtimeclass.yaml` sets it; `tenant-runtimeclass-required.yaml` refuses anything else|
|Namespaces|one Capsule `Tenant` per friend: they create and delete their own `t-<t>-<name>` namespaces, up to `maxNamespaces`|`charts/tenant/templates/tenant.yaml`, `apps/capsule.yaml`|
|Pod spec|Pod Security Admission `restricted` at `latest` on every tenant namespace as it is created; policies that refuse node access, a `nodeName`, `externalIPs` and non-ClusterIP Services even if a namespace label is lost, pin every pod to the cloud nodes, and freeze the platform labels on the namespace|`charts/tenant/templates/namespace-policy.yaml`, `platform/policy/{tenant-no-host,tenant-cloud-only,tenant-namespace-guard}.yaml`|
|Network|default-deny in both directions for each tenant namespace; DNS, intra-tenant, internet egress, the API server on 6443 and the CloudNativePG operator on the instances' status port 8000 (both need it), plus the platform-reviewed `egress.extra` entries; tenants have no NetworkPolicy writes|`charts/tenant/templates/baseline.yaml`, `platform/rbac/tenant-workloads.yaml`|
|Quota and API|one tenant-wide quota, a LimitRange in each namespace, RBAC by OIDC group through the Capsule Tenant, one Argo CD AppProject per tenant|`charts/tenant/templates/{tenant,baseline,appproject}.yaml`, `platform/rbac/tenant-workloads.yaml`|
|Bandwidth (optional)|per-pod ingress and egress cap|`platform/policy/tenant-bandwidth.yaml`|
|Tailnet|only members of a tenant's Pocket ID group may join; every personal device reaches `tag:kube-api` on 6443 and 30901 (capsule-proxy) and nothing else|`platform/headscale/configmap.yaml`|

Tenants never run on the home node:

- `plat-home` is tainted `2143.me/home=true:NoSchedule`.
- `home-opt-in` refuses any pod that tolerates the taint unless its namespace is labelled
  `2143.me/home-allowed=true`.
- `tenant-no-home-label` refuses that label on any namespace carrying `2143.me/tenant`.
- `tenant-cloud-only` stamps `2143.me/site: cloud` onto every tenant pod, so only the cloud nodes,
  which carry the gVisor handler, can run it.
- A tenant file with `homeAllowed: true` fails to render.

Hardening of the tenant boundary is still in progress and tracked on the operator board. Until
those items are closed, treat a tenant as a trusted friend, not as an untrusted stranger.

## Naming

|Thing|Name|
|---|---|
|Tenant|`<t>`, lowercase letters and digits only, at most 30 characters|
|Tenant file|`tenants/<t>.yaml`|
|Capsule Tenant|`t-<t>`|
|Pocket ID group|`tenant-<t>-admin` (the test tenant `canary` uses the older `tenant-canary`)|
|Kubernetes RBAC subject|`oidc:tenant-<t>-admin`|
|Workload namespaces|`t-<t>-<ns>`, created by the tenant itself, up to `maxNamespaces` (default 5)|
|Argo namespace and project|`t-<t>-argo` (platform-owned), AppProject `<t>`|
|Argo deployer|ServiceAccount `deployer` in `t-<t>-argo`, i.e. `t-<t>-argo:deployer`|
|Baseline objects|`t-<t>-baseline` (replicated into every tenant namespace)|
|Generated platform Application|`tenant-<t>`, in `argocd`|
|Gateway|`t-<t>`, in `traefik`|
|Wildcard host|`*.<t>.cloud.2143.me`; its Certificate and Secret are both named `t-<t>-wildcard-tls`|
|OpenBao namespace|`t-<t>` (KV `kv/`, role `eso` for ESO, role `tenant` for people)|
|Git repository|`https://github.com/2143-Labs/tenant-<t>.git`|

## What a tenant gets

For `tenants/alice.yaml` with `maxNamespaces: 5`, after alice has declared `t-alice-web` and
`t-alice-cron` in her repository:

```
t-alice-web     workload   declared in alice's repo (deploy/); Capsule fills it with the baseline
t-alice-cron    workload   same
t-alice-argo    Argo only  platform-owned; Application root, alice's Applications, the deployer
```

- **Deploying from git:** Argo CD Application `root` in `t-alice-argo` applies `deploy/` of
  `2143-Labs/tenant-alice` (recursive) within minutes of a push to `main`. That is the whole
  workflow: git for manifests, OpenBao for secrets, the Argo CD UI for status and logs. kubectl
  and the tailnet are optional, for debugging. See [Deploying from git](#deploying-from-git-gitdeploy).
- **Workload namespaces:** declared as `Namespace` files under `deploy/` (or created with
  `kubectl create ns t-alice-<name>` on the optional path). Capsule accepts the first
  `maxNamespaces` and refuses the next one; `t-alice-argo` is platform-owned, does not count, and
  the tenant cannot delete it. Removing a `Namespace` file never deletes the namespace; deleting
  one takes the owner or the tenant's `kubectl delete ns`. Each new namespace is created with:
  - the label `2143.me/tenant=alice`, Pod Security Admission `restricted` at `latest` and the
    Capsule ownership label `capsule.clastix.io/tenant=t-alice`. The platform labels are added
    synchronously by the admission policy `tenant-alice-namespace`, and `tenant-namespace-guard`
    refuses any later change to them;
  - a protected baseline, replicated by Capsule and neither editable nor deletable by the tenant:
    the LimitRange `tenant-limits`, the NetworkPolicies `tenant-default-deny` and `tenant-allow`,
    the ServiceAccount `eso`, the ConfigMap `openbao-ca` and the SecretStore `openbao`.
- **RBAC:** the ClusterRole `tenant-workloads` (`platform/rbac/tenant-workloads.yaml`), bound by
  Capsule in every namespace the tenant creates:
  - pods, Services, ConfigMaps, Secrets, PVCs and ServiceAccounts, plus exec, port-forward,
    attach and logs;
  - Deployments, StatefulSets, ReplicaSets, Jobs, CronJobs, HPAs and PDBs;
  - HTTPRoutes and GRPCRoutes, with read-only access to Gateways;
  - ScaledObjects and InterceptorRoutes, the two kinds scale to zero needs;
  - Roles and RoleBindings, so they can hand out what they already hold;
  - ExternalSecrets, with read-only access to the SecretStore.

  That includes reading and writing Secrets **in their own namespaces**, which are the tenant's
  own secrets, and nothing cluster-scoped. It does not cover cert-manager kinds, DaemonSets,
  NetworkPolicy writes, EndpointSlice writes or SecretStore writes.
  CloudNativePG is granted: `clusters`, `scheduledbackups`, `backups` and `databases` in `postgresql.cnpg.io`,
  plus `objectstores` in `barmancloud.cnpg.io` — the backup plugin's own group, not the operator's —
  all namespaced onto the tenant's own namespaces, so a tenant runs its own Postgres with the
  operator doing the pod and PVC work. The operator is cluster-wide; the tenant never reaches another
  tenant's `Cluster` or `ObjectStore`. The kinds are also in the AppProject's
  `namespaceResourceWhitelist`, which is an allow-list: adding a kind to
  `platform/rbac/tenant-workloads.yaml` without adding it there gets the tenant a sync failure
  reading "resource <group>:<Kind> is not permitted in project", which is how the first attempt
  at this shipped.
- **Quota:** one budget for the whole tenant, summed across all its namespaces and enforced at
  admission: `requests` and `limits` for CPU and memory, storage, PVCs, pods, Services, and counts
  of the objects the tenant creates. A ResourceQuota in each namespace draws on that budget, so a
  second namespace shares it instead of getting its own.
- **Argo:** their own AppProject `<t>`, which may deploy only from the repositories listed in
  their file and only into `t-<t>-*`. The only cluster-scoped kind it may sync is `Namespace`.
  ResourceQuota, LimitRange, NetworkPolicy, Role and RoleBinding are blacklisted: they are the
  guardrails, and tenants create Roles with `kubectl` instead (Argo v3.5.2, argo-cd #29436).
  Every tenant Application (`root` and the ones they declare in `t-<t>-argo`) syncs as the
  ServiceAccount `t-<t>-argo:deployer`, which holds `tenant-workloads` and nothing more, never as
  Argo's own controller. They write `ApplicationSet`s there too, for PR previews (see
  [PR previews](#pr-previews-tenant-applicationsets-and-the-github-app)).
- **Ingress:** one Gateway `t-<t>` with one HTTPS listener per reviewed hostname, plus
  `*.<t>.cloud.2143.me` when `wildcardTLS` is on. Routes in their namespaces attach through the
  `2143.me/tenant=<t>` selector.
- **Scale to zero:** the shared KEDA HTTP add-on in `keda`. A Deployment without `replicas`, a
  Service, an `InterceptorRoute` and a `ScaledObject` are enough; the platform's catch-all route
  on `*.<t>.cloud.2143.me` puts them on the internet and the interceptor starts the pod on the
  first request. See [Scale to zero](#scale-to-zero-keda-http-add-on).
- **Private registry:** `registry.<t>.cloud.2143.me` on every tenant with `wildcardTLS` (all but
  `canary`), with push and pull credentials in `kv/registry`.
- **Secrets:** a namespaced SecretStore `openbao` and a ServiceAccount `eso` in every namespace
  they create, reading the OpenBao namespace `t-<t>` (KV v2 `kv/`). Two example keys show where
  things go: `kv/demo` (app secrets, read by pods) and `kv/ci/demo` (values CI may read). The
  OpenBao Job creates them once and never overwrites them.
- **CI login:** GitHub Actions log in to `t-<t>` with GitHub's OIDC token through the JWT mount
  `github-actions/`, and read `kv/registry` and `kv/ci/*` with the policy `github-ci`. The tenant
  writes one role per repository; no GitHub secrets are needed (see
  [CI: pushing from GitHub Actions](#ci-pushing-from-github-actions)). Forgejo Actions on
  git.2143.me do the same through `forgejo-actions/`.
- **The API server:** reachable from tenant pods on 6443, and only that. CloudNativePG's instance
  manager reads its own `Cluster` object through the API, so a tenant-owned Postgres needs it; the
  rule is one ipBlock over the node mesh on one port, so kubelet, etcd and every other node service
  stay out of reach. A tenant pod's ServiceAccount is still unprivileged — the CNPG instance role
  the operator creates is scoped to its own `Cluster` and events — so this is reachability, not
  rights.
- **The operator reaches the instances:** `cnpg-system`'s operator pod may connect to tenant pods on
  port 8000 only, which is how it reads each instance's status. Without it a `Cluster` reports
  `Instance Status Extraction Error: HTTP communication issue`, `Ready=False`, and any Application
  syncing it waits indefinitely. The rule is a namespace plus pod selector on the platform's side,
  so a tenant cannot impersonate it.
- **Storage:** `local-path` only, within their quota. A volume lives on one node and is lost with
  it ([cluster.md](cluster.md#storage)).
- **Postgres databases:** a tenant declares its own CloudNativePG `Cluster`, plus a
  `ScheduledBackup` or a one-off `Backup`, in its repository. Copy
  [`examples/tenant-postgres/`](../examples/tenant-postgres/); the working reference is
  `deploy/logs/db.yaml` in `2143-Labs/tenant-timestone`.
  - **Placement:** the pods run like every tenant pod (gVisor, PSA `restricted`, cloud nodes only)
    on `local-path`. Use `instances: 2` with `affinity.enablePodAntiAffinity: true`,
    `podAntiAffinityType: required` and `topologyKey: kubernetes.io/hostname`, which puts one
    instance on `plat-bos` and one on `plat-nyc`. Losing a node loses that instance's volume; the
    other instance keeps serving. The durable copy is the backup, not the volume.
  - **Image:** pin `imageName: ghcr.io/cloudnative-pg/postgresql:16.6`.
  - **Backups:** use the in-tree `spec.backup.barmanObjectStore` and a `ScheduledBackup` with
    `method: barmanObjectStore`. Do not use the Barman plugin (`ObjectStore` in
    `barmancloud.cnpg.io`): its unix socket never appears on gVisor's 9p volume, and archiving
    fails with "wal archive plugin is not available". Upstream removes in-tree Barman in
    CloudNativePG 1.32, so the operator must not go to 1.32 before tenant databases have another
    backup method.
  - **Backup credentials:** an ExternalSecret renders them from the tenant's `kv/` into a Secret
    that `barmanObjectStore.s3Credentials` names (`accessKeyId`, `secretAccessKey`, `region`). The
    tenant brings its own S3-compatible bucket, or asks the operator for a Backblaze B2 key
    restricted to `cnpg/<tenant>/` in `2143-labs-public-argo` (endpoint
    `https://s3.us-east-005.backblazeb2.com`, region `us-east-005`), which `tofu/b2` creates and
    writes into the tenant's `kv/` ([openbao.md](openbao.md#b2-keys-tofub2)).
  - **Connecting:** the application reads its URL from key `fqdn-uri` of the Secret
    `<cluster>-app`, which CloudNativePG creates. The Services `<cluster>-rw`, `-ro` and `-r` (port
    5432) are ClusterIP: there is no public Postgres endpoint. `kubectl port-forward` does not
    reach a port in a gVisor pod; run `psql` or `pg_dump` with `kubectl exec` in the instance's
    `postgres` container.
  - **Cost:** the cluster draws on the tenant's one quota. Two instances with 2 GiB each take 2
    pods, 2 PVCs, 3 Services and about 5 Secrets. The example requests 100m CPU per instance with
    a limit of 750m, and 640Mi of memory as both request and limit. In a `small` quota that leaves
    room for the third instance a restore needs. The tenant sizes it within the quota; the
    operator sets the quota and watches node capacity.

## What a tenant cannot do

- Exceed `maxNamespaces`, or create a namespace outside `t-<t>-*`, whether with kubectl or from
  git. `t-<t>-argo` is platform-owned: the tenant cannot delete it.
- Create Roles or RoleBindings from git (blacklisted until Argo includes argo-cd #29436); those
  take the optional kubectl path.
- Add, change or remove the platform labels on their namespaces (`2143.me/`,
  `pod-security.kubernetes.io/` or `capsule.clastix.io/`), or edit or delete a replicated
  baseline object.
- Pick its runtime class. Run a node-level pod (hostNetwork, hostPID, hostIPC, hostPath), set
  `spec.nodeName`, or set `externalIPs` on a Service. Publish a NodePort, LoadBalancer or
  ExternalName Service.
- Publish a route on another tenant's hostname or on a platform hostname. A route in a tenant
  namespace may attach only to the tenant's own Gateways, `t-<t>` and `t-<t>-hosts`:
  `tenant-route-guard` (`platform/policy/`) refuses any other parent at admission, every listener in
  `traefik` admits routes from named namespaces only, and a route whose hostname is outside the
  Gateway's listeners is left unattached (`NoMatchingListenerHostname`). A route cannot serve a
  Service in another namespace either: that needs a ReferenceGrant in the target namespace, where the
  tenant holds no rights (`RefNotPermitted`). `scripts/verify-tenant.sh` proves all of these.
- Raise its quota or widen its LimitRange. `tenant-workloads` grants only get, list and watch on
  those, the baseline objects belong to Capsule, and the AppProject blacklists them.
- Write NetworkPolicies (read-only), or create cert-manager objects, EndpointSlices, Endpoints,
  SecretStores, DaemonSets or `resource.k8s.io` device claims.
- Use KEDA beyond the HTTP add-on: no `ScaledJob`, `TriggerAuthentication` or
  `HTTPScaledObject`, no `authenticationRef`, and only the `cpu`, `memory` and `cron` triggers
  plus `external-push` to `keda-add-ons-http-external-scaler.keda:9090`
  (`tenant-scaledobject-triggers`). Any other trigger would make the KEDA operator open a
  tenant-chosen connection from outside the tenant's NetworkPolicy.
- Point an `InterceptorRoute` at another tenant's host: every rule must list hosts, each one
  label under `<t>.cloud.2143.me` or a custom domain on the tenant's own `scaleToZero.hostnames`
  (`tenant-interceptorroute-hosts` and `tenant-<t>-interceptorroute-hosts`). The add-on's routing table
  is cluster-wide and detects no duplicates, so an unchecked route could take a hostname that is
  not the tenant's.
- Generate an Application for a project other than `<t>`, or run an ApplicationSet outside
  `t-<t>-argo`. A generated Application lands in the set's namespace, and the AppProject admits
  only its own `sourceNamespaces`, so a templated `project: platform` is refused.
- Label a namespace for the home node, or read anything in `argocd`, `openbao`, `traefik`, the
  platform namespaces or another tenant.
- Reach anything on the tailnet except the API: port 6443, or capsule-proxy on port 30901, which
  answers `kubectl get ns` with the tenant's own namespaces only.
- Change OpenBao auth methods, their config, policies or mounts, even in `t-<t>`. The one
  exception is roles under `auth/github-actions/role/` and `auth/forgejo-actions/role/`, and
  `tenant-admin` accepts only roles that
  are `role_type=jwt`, have this server as audience, name one repository in `bound_subject`, and
  grant exactly `github-ci` (`charts/tenant/files/bao-tenant.sh`; proven by
  `scripts/test-bao-ci-acl.sh`, with `MOUNT=forgejo-actions` for the Forgejo mount).

## Onboarding a friend

Decide three things: the **name** (`<t>`, lowercase letters and digits, at most 30 characters),
the **size**, and **who** is in it.

|Size|Requests (CPU / memory)|Limits|Pods|Storage|Per container max|
|---|---|---|---|---|---|
|`small` (default)|1 / 2Gi|3 / 3Gi|15|10Gi in 4 PVCs|2 CPU / 2Gi|
|`medium`|2 / 4Gi|4 / 8Gi|30|20Gi in 4 PVCs|2 CPU / 2Gi|
|`large`|6 / 8Gi|8 / 12Gi|40|20Gi in 6 PVCs|4 CPU / 8Gi|

Sizes are quota, not reservations: check capacity first ([cluster.md](cluster.md#capacity)). The
full table is `sizes` in `charts/tenant/values.yaml`; `quota` and `limitRange` in a tenant file
override single keys on top of the size.

### 1. Create the tenant (anyone with merge rights)

```bash
scripts/new-tenant.sh <t> --size small --github <their-github-user>
```

It writes `tenants/<t>.yaml` on a fresh checkout of `origin/main`, opens a pull request and merges
it. Options: `--group` for a Pocket ID group other than `tenant-<t>-admin`, `--no-wildcard` for no
`*.<t>.cloud.2143.me`, `--registry-node plat-bos|plat-nyc` for a private registry whose volume
lives on that node (it must first be listed in the node's `custom.platform.registryTenants` in
dotfiles), `--no-merge` to leave the pull request open. Every other key in the
contract (`tenants/README.md`) can be added to the file afterwards.

When the repository `2143-Labs/tenant-<t>` exists on GitHub (within about five minutes), give
Forgejo a copy of it, from a checkout of `2143-Labs/argo`:

```bash
scripts/forgejo-import.sh pull 2143-Labs/tenant-<t>
```

Forgejo then pulls it from GitHub every hour. Never add the topic `github-mirror` to it: that is
for repositories copied the other way.

Then everything converges without anyone typing more:

- **Cloud cluster (Argo CD, wave 5):** the Capsule Tenant, the baseline, the tenant-wide quota, the
  AppProject, the Gateway, and the Sync hook Job `openbao/bao-tenant-<t>` (wave -1, so it runs
  before every other resource of each sync), which runs `charts/tenant/files/bao-tenant.sh` and
  creates the OpenBao namespace `t-<t>` (below). A failed Job fails the sync before anything else
  is applied, and the ApplicationSet retries it with backoff. It runs first, not after a healthy
  sync, because it also creates the registry credentials that a new registry needs to become
  healthy; so it no longer waits for a wildcard tenant's certificate either.
- **Home cluster (`cloud-tenants` reconciler in `2143-Labs/argo`, every five minutes; it only
  calls deSEC inside a 15-minute window):** the
  Pocket ID group `tenant-<t>-admin` (a "ready for members" ntfy follows), the shared group
  `tenant-members`, the deSEC TXT write policy for `_acme-challenge.<t>.acme` on every
  `cloud-cert-manager` token — the CNAME target of `_acme-challenge.<t>.cloud`, which the delegated
  zone serves ([dns.md](dns.md)); it writes no A records — and the public
  repository `2143-Labs/tenant-<t>` from `2143-Labs/tenant-template` with its README filled in and
  the `--github` user invited with push. It never deletes anything.

`tenant-members` is the union of every tenant group's members. Capsule (`manager.options.users`)
and headscale (`oidc.allowed_groups`) name only that group, so neither changes per tenant.

The OpenBao namespace `t-<t>` holds:

- the KV v2 mount `kv/`;
- `kubernetes` auth with the role `eso` (read-only on `kv/*`, bound to ServiceAccount `eso` in
  `t-<t>-*`);
- OIDC with the role `tenant` for the tenant's group, whose policy `tenant-admin` reads and writes
  `kv/` and nothing else. Auth methods, roles, policies and mounts stay owner-only.

The Job logs in as ServiceAccount `openbao/tenant-provisioner`, whose OpenBao policy can create
namespaces and write exactly these objects inside them, and nothing else
(`scripts/bao-bootstrap.sh`). The SecretStores trust OpenBao through the `openbao-ca` ConfigMap
that Capsule replicates into every tenant namespace, from `openbao.caBundle` in
`charts/tenant/values.yaml`. That certificate is public and is committed on purpose. If the CA is
ever replaced, update that one value from
`kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d`.

### 2. Add people (owner)

In Pocket ID at `au.2143.me`, create their user if they have none and add them to
`tenant-<t>-admin`. See [Adding or removing a member](#adding-or-removing-a-member).

### 3. Prove the slice (operator)

About ten minutes after the merge:

```bash
kubectl --context platform-admin -n argocd get application tenant-<t>    # Synced Healthy
kubectl --context platform-admin -n t-<t>-argo get application root      # Synced Healthy
kubectl --context platform-admin get ns t-<t>-web                        # Active (from deploy/namespace.yaml)
kubectl --context platform-admin get tenant t-<t>                        # Ready
kubectl --context platform-admin -n openbao logs job/bao-tenant-<t>      # ends "Members of Pocket ID group ..."
scripts/verify-tenant.sh <t>                                             # add --edge once a route exists
```

Every check must pass. The script creates and deletes its own throwaway namespaces as the tenant,
then proves the slice from inside them, so it exercises the same admission path a friend's
namespaces and workloads take (from git through the deployer, or with kubectl). For a wildcard tenant, also check that
`kubectl -n traefik get certificate t-<t>-wildcard-tls` is Ready. If it is not 20 minutes after the
reconciler logged the deSEC policy, delete the failed request so it reissues:
`kubectl -n traefik delete certificaterequest -l cert-manager.io/certificate-name=t-<t>-wildcard-tls`.

### 4. Hand-off message (owner)

Send it once the member is in `tenant-<t>-admin` and has push access to the repository. Fill in
`<t>`:

```text
Your slice on the 2143 cloud is ready. You only need git and a browser:

1. Repo: https://github.com/2143-Labs/tenant-<t>. Push to main and Argo CD deploys
   everything under deploy/ within a few minutes. deploy/namespace.yaml already
   declares your first namespace, t-<t>-web; the README has examples (a web app,
   a Helm chart, more namespaces) and the security settings pods must meet.
2. Status and pod logs: https://argo.cloud.2143.me (sign in with Pocket ID),
   Application root.
3. Secrets: https://bao.cloud.2143.me/ui/, namespace t-<t>, method OIDC, role
   tenant, under kv/. Reference them with an ExternalSecret (README, "Secrets").
   CI logs in to OpenBao with GitHub's OIDC token, no repository secrets
   (README, "CI").
4. Hostnames: *.<t>.cloud.2143.me.

kubectl is optional, for debugging only (README, last section).
```

Record the tenant on the operator board.

## Changing a slice

|Change|How|
|---|---|
|Quota or LimitRange|Change `size`, or override single keys in `quota`/`limitRange`, in `tenants/<t>.yaml` and merge. The quota is the tenant's total across all its namespaces. Check capacity first.|
|More namespaces|The tenant declares them as `Namespace` files in `deploy/` (or `kubectl create ns t-<t>-<name>`), up to `maxNamespaces`. No platform change is needed unless the cap blocks them; raise `maxNamespaces` (1 to 10). A new namespace shares the tenant-wide quota.|
|Bandwidth|Set or clear `bandwidth`. It is stamped on namespaces created afterwards; existing namespaces keep the old value, and recreating one deletes its volumes.|
|New concrete hostname|Add it to `hostnames`. DNS is covered by the platform wildcard. A new listener and an HTTP-01 Certificate appear; on a wildcard tenant the listener is on Gateway `t-<t>-hosts`, which uses HTTP-01, so make the name resolve to both edge addresses first — see [Custom domains](#custom-domains); never hand-written `A` records. To scale it to zero, also add it to `scaleToZero.hostnames`.|
|Turn on `wildcardTLS`|Set `wildcardTLS: true`; the delegated zone grows `*.<t>.cloud` and `_acme-challenge.<t>.cloud` from the Gateway within a zonegen cycle, and the home reconciler adds the `.acme` TXT policy in its next window ([dns.md](dns.md)). The Gateway's issuer annotation switches to DNS-01, because a Gateway carries one issuer annotation; concrete hostnames move to `t-<t>-hosts` (HTTP-01).|
|Another member|Add them to the Pocket ID group `tenant-<t>-admin`. Nothing else; see [Adding or removing a member](#adding-or-removing-a-member).|
|Another repository|Add its exact URL to `repos`.|
|Private registry|1. dotfiles-platform: add the tenant to `registryTenants` on the node that should hold it and deploy (a fixed-size ext4 image at `/var/lib/tenant-registry/<t>`). 2. Set `registry: {enabled: true, node: <node>, size: <image size>}` in `tenants/<t>.yaml`. The tenant's OpenBao Job generates the credentials on the first sync and never overwrites them: `platform/registry-<t>/zot` (push, pull and cleaner passwords; ESO renders zot's htpasswd from them, read through the shared role `registry`) and the tenant's `kv/registry` (host, push and pull users and passwords), where the tenant reads them. Each tenant namespace that pulls needs the tenant's own ExternalSecret `registry-pull`, see [Pulling from a tenant registry](#pulling-from-a-tenant-registry). Above `cleanerThreshold` the oldest images are deleted, never the newest of a repository. To rotate, an admin runs `bao kv metadata delete -mount=platform registry-<t>/zot` and `bao kv metadata delete -namespace=t-<t> -mount=kv registry`, syncs `tenant-<t>`, then deletes the zot pod so the cleaner rereads its password.|
|Node reinstalled with a new podCIDR|Update `edge.sources` in `charts/tenant/values.yaml`, following its comment. Otherwise the edge-to-pod path breaks on that node while intra-tenant traffic keeps working.|

## Custom domains

A tenant may serve a domain it owns outside `2143.me`. Two rules decide how:

- that tenant's InterceptorRoutes may claim the name only if it is listed in
  `scaleToZero.hostnames`, which requires the same name in `hostnames`,
  `wildcardTLS: true`, `scaleToZero.enabled`, and no `2143.me` underneath it;
- its certificate is HTTP-01 on `t-<t>-hosts`, so the name must reach the edge on
  port 80 before the listener turns `Programmed`. `www` is a separate name, never
  implied by the apex.

### Connecting the domain (in the owner's DNS panel)

The zone belongs to the domain's owner. Ours only needs the apex — and any `www`
— to resolve to both edge addresses. Squarespace, the registrar most of our
friends use, allows two workable shapes and neither is a hand-written `A` record:

1. **`ALIAS @` to `cloud.2143.me`**, least work. Delete the "Squarespace
   Defaults" preset first: its `A` records would otherwise round-robin against
   the ALIAS, and its `HTTPS` record would keep sending browsers to Squarespace.
   Squarespace requires DNSSEC to be off before an ALIAS can be added, so the
   domain loses DNSSEC — in exchange the record follows `cloud.2143.me` through
   every future edge change, which is the whole point.
2. **Move the zone to deSEC and keep DNSSEC.** The owner creates a free deSEC
   account, adds the domain and creates an API token, optionally restricted by a
   token policy `{domain: <domain>, subname: null, type: null, perm_write: true}`
   over a default `perm_write: false` (a fresh account holding one domain makes
   even an unrestricted default token equivalent). They send us the token; we
   write `A @` with both edge addresses plus any missing `TXT`; then they set
   `ns1.desec.io`/`ns2.desec.org` in the panel and paste the `DS` record.
   `user_override` is documented as not writable yet, so a token is the only way
   to act inside someone else's zone.

Never hand-write `A` records for a domain we serve. They pin today's addresses:
the day the edge moves, the domain points at nothing, and a hand-written `A` set
is indistinguishable from an ALIAS right up until then.

`www.<domain>`, if wanted, needs its own entry in both `hostnames` and
`scaleToZero.hostnames`, plus `CNAME www -> <domain>` (or, more robustly,
`CNAME www -> cloud.2143.me`, which does not depend on the apex).

### Checking it

```bash
dig +short A <domain> @1.1.1.1      # exactly the edge addresses, nothing else
dig +short HTTPS <domain> @1.1.1.1  # empty
dig +short AAAA <domain> @1.1.1.1   # empty
```

Resolvers cache a previous or negative answer for the zone's negative TTL (300 s
on a Squarespace zone), so a new record takes a few minutes to appear everywhere.
The cluster's own resolver can hold an old answer far longer; when cert-manager's
self-check disagrees with public resolvers, a temporary `kube-system/coredns-custom`
`hosts` entry covering the issuance window is the established workaround, and it
must be removed afterwards. Before any of that, prove the name is admissible: an
`InterceptorRoute` claiming a name that is not on the list is refused by
admission, which a server-side dry run shows without creating anything.

## Pulling from a tenant registry

The tenant creates the pull Secret in each namespace whose pods pull from its registry, by
committing this ExternalSecret to its repository (or applying it with `kubectl`). It reads the pull
user from `kv/registry` through the namespace's SecretStore `openbao`. Pods then set
`imagePullSecrets: [{name: registry-pull}]`. Replace `<t>`; the inner `{{ }}` is ESO's template and
stays as written.

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: registry-pull
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: openbao
    kind: SecretStore
  target:
    name: registry-pull
    creationPolicy: Owner
    template:
      type: kubernetes.io/dockerconfigjson
      engineVersion: v2
      data:
        .dockerconfigjson: '{"auths":{"registry.<t>.cloud.2143.me":{"auth":"{{ printf "%s:%s" .user .password | b64enc }}"}}}'
  data:
    - secretKey: user
      remoteRef:
        key: registry
        property: pullUser
    - secretKey: password
      remoteRef:
        key: registry
        property: pullPassword
```

The platform does not replicate this one into tenant namespaces: Capsule refuses ESO's writes to a
replicated object, and Capsule's own templating would blank the inner `{{ }}`.

## CI: pushing from GitHub Actions

Workflows log in to the tenant's OpenBao namespace with the OIDC token GitHub mints for each job,
then read the push credentials from `kv/registry`. No GitHub secret holds a password. Every tenant
has the JWT mount `github-actions/` (issuer `https://token.actions.githubusercontent.com`, tokens
5 minutes by default and 15 at most) and the policy `github-ci`, which reads `kv/registry` and
`kv/ci/*` only. Keep application secrets, such as a bot token, outside `kv/ci/`: CI never needs
them.

**1. Find the repository's subject.** GitHub puts it in the token's `sub` claim: the repository's
prefix, then `:ref:refs/heads/main` for a push to `main`. The prefix names the repository by id
on newer repositories, so a renamed or recreated repository does not inherit the role:

```sh
gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
```

A job that sets `environment:` gets `<prefix>:environment:<name>` instead of the ref.

**2. Write the role** (a tenant member, once per repository):

```sh
export BAO_ADDR=https://bao.cloud.2143.me
bao login -method=oidc -path=oidc -namespace=t-<t> role=tenant
bao write -namespace=t-<t> auth/github-actions/role/<name> \
  role_type=jwt user_claim=repository bound_audiences=https://bao.cloud.2143.me \
  bound_subject='<subject from step 1>' token_policies=github-ci token_ttl=5m
bao list -namespace=t-<t> auth/github-actions/role
```

Write every value as `key=value`, not as a JSON list: the policy compares strings. `tenant-admin`
refuses any other policy, `policies=`, `token_period` and any role without `bound_subject`, and it
cannot read a role back; list, rewrite or delete it instead. `bound_claims` may narrow a role
further, through a JSON body (`bao write … -`).

**3. Log in from the workflow.** The job needs `permissions: {contents: read, id-token: write}`;
the runner already has `curl`, `jq` and `docker`:

```yaml
      - name: Log in to the registry through OpenBao
        env:
          BAO: https://bao.cloud.2143.me/v1/t-<t>
          ROLE: <name>
          AUD: https://bao.cloud.2143.me
        run: |
          set -euo pipefail
          jwt=$(curl -sSf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
            "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$AUD" | jq -r .value)
          echo "::add-mask::$jwt"
          tok=$(jq -n --arg role "$ROLE" --arg jwt "$jwt" '{role: $role, jwt: $jwt}' |
            curl -sSf -X POST --data @- "$BAO/auth/github-actions/login" | jq -r .auth.client_token)
          echo "::add-mask::$tok"
          reg=$(curl -sSf -H "X-Vault-Token: $tok" "$BAO/kv/data/registry")
          pass=$(jq -r .data.data.pushPassword <<<"$reg")
          echo "::add-mask::$pass"
          docker login "$(jq -r .data.data.registry <<<"$reg")" \
            -u "$(jq -r .data.data.pushUser <<<"$reg")" --password-stdin <<<"$pass"
          curl -sSf -X POST -H "X-Vault-Token: $tok" "$BAO/auth/token/revoke-self" >/dev/null
```

A run from any other ref than the one in `bound_subject` (a branch, a pull request) is refused at
the login step.

**From Forgejo Actions (git.2143.me).** The mount is `forgejo-actions/`, issuer
`https://git.2143.me/api/actions`. Forgejo v17 sets the subject to
`repo:<owner>-<ownerID>/<repo>-<repoID>:ref:refs/heads/main` for repositories that got Actions
after v16 ([subject format](https://forgejo.org/docs/latest/user/actions/security-openid-connect/#subject-format));
the ids are `.owner.id` and `.id` from `GET https://git.2143.me/api/v1/repos/<owner>/<repo>`. Write
the role under `auth/forgejo-actions/role/<name>` with that subject. The job sets
`enable-openid-connect: true` instead of `permissions: id-token: write`, and posts its token to
`$BAO/auth/forgejo-actions/login`; everything else is as above.

**4. Build a distroless image.** Build in a full image, run in a `gcr.io/distroless` one of the same
Debian release, which has no shell or package manager and runs as UID 65532. Pin both by digest.
Pods then set `runAsUser: 65532`. For Node:

```dockerfile
FROM docker.io/library/node:24-trixie-slim@sha256:<digest> AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev
COPY src ./src

FROM gcr.io/distroless/nodejs24-debian13:nonroot@sha256:<digest>
WORKDIR /app
COPY --from=build /app /app
CMD ["src/index.js"]
```

The image's entrypoint is `node`, so `CMD` names only the script. Go uses
`gcr.io/distroless/static-debian13:nonroot`, Python `gcr.io/distroless/python3-debian13:nonroot`
(entrypoint `python3.13`).

## Scale to zero (KEDA HTTP add-on)

KEDA 2.21.1 (`apps/keda.yaml`, wave -4) and the HTTP add-on 0.16.0
(`apps/keda-http-addon.yaml`, wave -3) run once for the cluster, in namespace `keda`, with values
in `platform/keda/`. The add-on's two Services are the contract the chart and the policies name:

- `keda-add-ons-http-interceptor-proxy:8080`, in the request path of every site, with two to four
  replicas that never drop to zero;
- `keda-add-ons-http-external-scaler.keda:9090`, which KEDA asks for the request count.

A shared autoscaler is acceptable because every pod it creates is still admitted against the
tenant's quota.

`scaleToZero.enabled` is on in `charts/tenant/values.yaml`, so every tenant with `wildcardTLS`
(`canary` has none) also gets `charts/tenant/templates/scale-to-zero.yaml`:

- a `ReferenceGrant` `t-<t>-interceptor` in `keda`, letting an HTTPRoute in `t-<t>-argo` call the
  interceptor Service;
- an HTTPRoute `scale-to-zero` in `t-<t>-argo`, on the Gateway's `wildcard` listener, for
  `*.<t>.cloud.2143.me`, with the interceptor as its backend.

The route lives in `t-<t>-argo` because the chart cannot know which namespaces the tenant will
create, and a ReferenceGrant must name the namespace its route comes from. Tenants hold no route
rights there, so they cannot repoint it.

A tenant site is then a Deployment without `replicas`, a Service, an `InterceptorRoute` (host to
that Service) and a `ScaledObject` (`minReplicaCount: 0`, one `external-push` trigger naming the
interceptor route). The interceptor finds the host, scales the Deployment up and holds the
connection until the pod answers; a host that no `InterceptorRoute` claims gets the interceptor's
404, which is also how the catch-all route is checked.

**Precedence.** A tenant HTTPRoute for an exact host still wins: Traefik's router priority
includes the hostname length, and `demo.ewan.cloud.2143.me` is longer than
`*.ewan.cloud.2143.me`. A route on a one-character label (`x.ewan.cloud.2143.me`) ties with the
wildcard and may lose.

**Guardrails.** `platform/policy/tenant-keda-guard.yaml` holds two Deny policies, both matching
namespaces labelled `2143.me/tenant`:

- `tenant-interceptorroute-hosts` requires every rule, `staticRoutes` included, to list hosts,
  each one label under the tenant's own `<t>.cloud.2143.me` or an exact name outside `2143.me`.
  The add-on keeps one routing table for the whole cluster and detects no duplicates
  (`pkg/routing/tablememory.go`), so an unconstrained route in one namespace could take another
  tenant's hostname.
- `tenant-<t>-interceptorroute-hosts`, rendered per tenant by
  `charts/tenant/templates/interceptor-hosts-policy.yaml`, narrows the names outside `2143.me`
  to that tenant's `scaleToZero.hostnames`.
- `tenant-scaledobject-triggers` allows only `cpu`, `memory`, `cron` and `external-push` to
  `keda-add-ons-http-external-scaler.keda:9090`, with no `authenticationRef`. The KEDA operator
  opens the connection a trigger names from namespace `keda`, outside the tenant's NetworkPolicy,
  so any other trigger would be a way to reach cluster-internal addresses.

`tenant-workloads` grants `scaledobjects` and `interceptorroutes` and nothing else from those
groups; there are no `scaledjobs`, `triggerauthentications` or `httpscaledobjects`. The
`tenant-allow` NetworkPolicy admits the interceptor pods, which forward requests for the tenant's
own hostnames only.

Measured on `demo`: 2.7 to 4.3 seconds from a cold request to a response on a gVisor pod (the
first one includes the image pull), and the Deployment returns to zero after its
`cooldownPeriod`. The tenant-side recipe is in the tenant repository README
(`2143-Labs/tenant-template`); `2143-Labs/tenant-ewan` is the live reference (`apps/demo/`,
`deploy/demo.yaml`, `.github/workflows/demo.yml`).

## PR previews: tenant ApplicationSets and the GitHub App

Tenant repositories live on GitHub on purpose, because the tenants are GitHub users. git.2143.me
only keeps a read-only copy, so everything below reads and writes GitHub.

A preview is an ApplicationSet in the tenant's own `t-<t>-argo` with Argo's `pullRequest`
generator and a template that deploys the PR's image at `<site>-<number>.<t>.cloud.2143.me`. The
controller runs once for the cluster and serves the tenant namespaces through three settings in
`bootstrap/argocd/cmd-params.yaml`:

- `applicationsetcontroller.namespaces: "t-*-argo"`;
- `applicationsetcontroller.allowed.scm.providers: "https://api.github.com/"` (an empty `api`,
  github.com, is always allowed; any other must be listed);
- `applicationsetcontroller.enable.tokenref.strict.mode: "true"`.

The controller reads them only at startup: after a change, delete its pod
(`kubectl -n argocd delete pod -l app.kubernetes.io/name=argocd-applicationset-controller`).

Two bindings keep a tenant inside its slice. A generated Application lands in the ApplicationSet's
namespace, and the tenant's AppProject `<t>` admits only the namespaces in its `sourceNamespaces`
(`t-<t>-argo`), so a template that says `project: platform` is refused. The Role
`tenant-argo-applications` covers `applicationsets` only in that one namespace.

**The GitHub App.** A private repository needs a credential the generator can use without a
per-repository git secret. The App `2143-cloud-argo` (id 6021526, owned by `2143-Labs`) has no
webhook and is installable on any account. **What it needs** is Contents: read and write (the write
half is the [image-bumper](#keeping-a-deployed-image-tag-current-the-image-bumper), which pushes a
tag; Argo CD reads pull-request metadata only), Pull requests: read, Metadata: read. **What it has**
as of 2026-12-12 is more: also write on Actions, Attestations, Checks, Deployments, Environments,
Issues, Merge queues, Pull requests, Statuses and Workflows, and read on Members, Packages and
organization private registries. None of that is used by anything here, and `Workflows: write` in particular would let a
leaked key edit CI in every covered repository.

It is installed on `2143-Labs` (installation 188500127), on `chisato-labs` (`chisato.moe`) and on
`SofiaOliva` (`sendaisan-bot`); the latter two cover one repository each. The `2143-Labs` one covers
every repository, which is wider than the `tenant-*` set the previews and the bumper actually need.
When a tenant repository is created it is already covered; if the installation is ever narrowed,
add the new repository at
https://github.com/organizations/2143-Labs/settings/installations/188500127, or its preview
generator cannot read it and the bumper cannot push to it — the reconciler cannot do that for you,
because only the owning App's token may change its own installation. The same page decides whether
the App may be listed in a repository's ruleset bypass list: GitHub refuses an `Integration` entry
for a repository the App has not been granted, which is the error
`Actor … integration must be part of the ruleset source or owner organization`. Its
credentials live in the KV entry `platform/argocd/github-app`:

- `appID`;
- `privateKey`, the App's PEM;
- one `installation-<account>` property per installation, the account lowercased
  (`installation-2143-labs`, `installation-chisato-labs`, `installation-sofiaoliva`).

`platform/argocd-sso/github-app.yaml` renders that entry into Argo `repo-creds` Secrets, one per
installation (`github-app-2143-labs`, `github-app-chisato-labs`, `github-app-sofiaoliva`). A
tenant ApplicationSet names one in `pullRequest.github.appSecretName`; Argo looks it up by name
among the `repo-creds` Secrets in namespace `argocd`, so the Secret name matters and the URL only
has to be unique. That URL (`https://pull-requests.github-app.invalid/<Account>`) matches no
repository on purpose: Argo uses the App for the generator's metadata calls only, never to clone,
and git access to `cloud-argo` and the tenant repositories does not depend on it.

**Write or refresh the KV entry** with `scripts/github-app-openbao.sh`, which logs in with OIDC,
lists the App's installations and stores the App id, the key and one installation property per
account:

```bash
nix shell --no-update-lock-file nixpkgs#openbao nixpkgs#jq nixpkgs#openssl nixpkgs#curl \
  -c bash scripts/github-app-openbao.sh <app-id> <path-to-key.pem>
```

It refuses to run until the App is installed on `2143-Labs`, and warns while `chisato-labs` is
missing. **Adding an installation:** install the App on the account, add one ExternalSecret to
`platform/argocd-sso/github-app.yaml`, rerun the script (it writes a new KV version with the extra
`installation-<account>` property), and refresh the Argo Secrets. **Rotating the key:** generate a
new private key in the App's settings, rerun the script with it, then delete the old key there.
ESO picks the new version up within its one-hour refresh.

The App is shared by every tenant. Any tenant's ApplicationSet can name either Secret and so list
pull-request metadata (number, branch, head SHA, labels) of every repository that installation
covers. It cannot read code through Argo, because the credential URL matches no repository.

**Which PRs become previews.** The generator polls every 120 seconds (`requeueAfterSeconds`); no
webhook is added. The generator filters on the label `preview`, which the tenant's workflow adds to
same-repo pull requests only. Fork pull requests are skipped: a fork's workflow has no write token
and cannot label the PR in the base repository. It also should not be able to mint a GitHub OIDC
token, which is what keeps the tenant's `*-pr` OpenBao role out of reach; that is GitHub's rule as
understood, not tested here. If a fork PR can mint one, delete the `*-pr` role.

**A preview that will not go away.** A generated Application that names a project the tenant may
not use reports `UnknownError ... not permitted to use project`; with
`resources-finalizer.argocd.argoproj.io` on it, Argo refuses to act and the deletion hangs. The
tenant removes the finalizer itself, since they hold update on Applications in `t-<t>-argo`:

```bash
kubectl -n t-<t>-argo patch application <name> --type=merge -p '{"metadata":{"finalizers":null}}'
```

## Keeping a deployed image tag current: the image-bumper

`platform/image-bumper` is one central CronJob in namespace `argocd` that keeps a tenant manifest's
image tag equal to the newest build of the repository that publishes it. A push to the application
repository then needs neither a credential in that repository nor a human editing the tenant's
manifest: the platform writes the bump, with the App key it already holds. It works on GitHub only:
tenant repositories live there, and image repositories that moved to git.2143.me (sunspot) are
mirrored there, `build-<sha7>` tags included.

**The contract, declared in the tenant manifest** — there is no central list to drift:

```yaml
# image repo: <owner>/<name>
...
          image: registry.hamfie.cloud.2143.me/foo:1a2b3c4 # image tag
```

Both lines are required. `# image tag` is also how a tenant's own workflow finds the line it
rewrites (`tenant-ewan/deploy/demo.yaml` and `tenant-hamfie/deploy/chisato.yaml` already carry it),
so a file with the marker but no `# image repo:` belongs to somebody else and the job logs that and
leaves it alone. One governed image per file, because the first matching `image:` line is rewritten.

**What counts as "newest built".** The tag is the first seven characters of the image repository's
`main` commit — what the tenant's workflow tags its image with — and it is deployed only once that
build succeeded: the workflow pushes `refs/tags/build-<sha7>` after its image push, and the bumper
waits for that ref. A failing build leaves the running image alone.

**Timing.** The CronJob runs every two minutes; Argo CD then polls the tenant repository on its own
schedule, so a push reaches the cluster in a few minutes. Argo acts on git revisions only, so a
commit was always required before anything could restart.

**Permissions.** Two things, both with the App `2143-cloud-argo` (id 6021526): reading `main` and
the `build-<sha7>` tag of an image repository, and pushing the bump into a tenant repository. The
App must therefore be installed on that repository (previous section) and listed in its ruleset
bypass list — without the bypass the push is refused with `GH013 Repository rule violations found`:

```bash
rs=$(gh api repos/2143-Labs/tenant-<t>/rulesets --jq '.[0].id')
gh api "repos/2143-Labs/tenant-<t>/rulesets/$rs" > /tmp/r.json
jq '.bypass_actors += [{"actor_id":6021526,"actor_type":"Integration","bypass_mode":"always"}]' \
  /tmp/r.json | gh api -X PUT "repos/2143-Labs/tenant-<t>/rulesets/$rs" --input -
```

The App has to be installed on the repository first; GitHub refuses a bypass entry for an
integration the repository has not granted.

**What it cannot see, and what a tenant still can.** The key never leaves the cluster: it is a
Secret in namespace `argocd`, rendered by ESO from the platform KV entry, and neither a tenant
namespace nor a tenant's CI can read it. A tenant can still edit the tag by hand (their commit wins
until the next build) and can opt out by removing the marker — that is what makes the marker the
unit of consent.

**When it breaks.** `kubectl -n argocd logs job/image-bumper-<timestamp>`; the job logs one line per
governed file every cycle, so a job that stopped acting is visible without guessing. `401` on the
token call means the App key in `platform/argocd/github-app` is stale, `403`/`404` on the image
repository means the App is not installed on it, and `GH013` on the push means the ruleset bypass
entry is missing. `scripts/test-image-bumper.sh` exercises the whole file-handling path locally
against bare repositories, with no cluster and no credentials.

## Adding or removing a member

A member is a person in a tenant's Pocket ID group. Membership is the only per-person state: the
API server, Capsule, Argo CD, OpenBao and headscale all read the `groups` claim, and the tailnet
ACL admits every personal device to the API ports. Nothing in git changes per person.

**Add (owner):** in Pocket ID at `au.2143.me`, create their user if they have none and add them to
`tenant-<t>-admin`. Argo CD and OpenBao accept them at once; the home reconciler adds them to
`tenant-members` within five minutes, and until then the optional tailnet and kubectl path
refuses them. They push to the tenant repository to deploy, so add them as a collaborator there
too (GitHub is not driven by Pocket ID; only the
tenant file's `github:` user is invited automatically):

```bash
gh api -X PUT repos/2143-Labs/tenant-<t>/collaborators/<github-user> -f permission=push
```

**Then the member** follows their tenant repository's README (`2143-Labs/tenant-<t>`, from
`2143-Labs/tenant-template`): pushing to `deploy/`, the Argo CD and OpenBao UIs, and, only if they
want kubectl for debugging, tools per OS, the tailnet (which takes over the device's DNS and
switches off any other tailnet while connected) and the shared kubeconfig `docs/kubeconfig.yaml`. The kubeconfig's redirect must stay
`http://localhost:8000`, the one registered on `cloud-kube`. To change those steps, edit the
template and then each existing tenant repository: the reconciler fills in the name once and never
updates a README afterwards.

**Fallback without capsule-proxy:** the same file works with
`server: https://kube.cloud.2143.me:6443` plus the k3s cluster CA as `certificate-authority-data`
(`kubectl --context platform-admin -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' | base64 -w0`).
Then `kubectl get ns` only answers by name (`kubectl get ns t-<t>-<ns>`): listing namespaces is
cluster-scoped, so the API refuses it.

**Remove (owner):** take them out of `tenant-<t>-admin` in Pocket ID; new logins to the API, Argo
and OpenBao stop at once, and the reconciler drops them from `tenant-members` (the tailnet) within
five minutes, and a kubectl token already issued stays valid until it
expires. Then delete their devices and headscale user (offboarding step 1 shows the commands),
and remove any GitHub collaborator access.

## Offboarding

Order: cut access first, keep data until it is saved, then remove the platform objects, and clean
up identity and DNS last. Keep `tenants/<t>.yaml` until step 4.
The ApplicationSet uses `create-update`, so deleting the file never deletes the tenant. That is
deliberate: a stray git operation must not destroy a friend's data.

Deleting the Capsule Tenant, which step 4 does, garbage-collects every namespace it owns and
everything in them. That is the point of no return for data, so step 2 comes first.

1. **Cut access (owner).**
   - Pocket ID: remove each member from `tenant-<t>-admin`. New logins to the API, Argo, OpenBao and
     the tailnet stop at once. A kubectl token already issued stays valid until it expires.
   - headscale: run `headscale nodes list` and delete each of their nodes with
     `headscale nodes delete -i <id> --force`. Then run
     `headscale users destroy --name <username> --force`, using the Username column of
     `headscale users list`. All of these run through `kubectl -n headscale exec deploy/headscale --`.
   - GitHub: remove the collaborator:

     ```bash
     gh api -X DELETE repos/2143-Labs/tenant-<t>/collaborators/<user>
     ```
2. **Save data if anyone wants it.**
   - PVC contents: copy them out with a pod in the namespace.
   - CNPG: take a final backup.
   - OpenBao: run `bao kv get` as an admin in `t-<t>`.

   Deleting a namespace deletes its local-path volumes for good, and step 4 deletes all of the
   tenant's namespaces at once. Copy out whatever must survive now.
3. **Remove the tenant's workloads:**

   ```bash
   kubectl --context platform-admin -n t-<t>-argo delete applications --all
   ```

   Their finalizers prune what each Application deployed. `root` (gitDeploy) has no finalizer
   and comes back from the tenant chart until step 4; its objects, and every namespace, go with
   the Tenant there.
4. **Remove the tenant from git (pull request):** delete `tenants/<t>.yaml`. Nothing else in git
   is per tenant.

   Merge it, then delete the generated Application and its last OpenBao Job (a hook, so not
   pruned with the Application). That prunes the
   `t-<t>-baseline` resource, the namespace admission policy, `t-<t>-argo`, the AppProject and the
   Gateway, and the Tenant's deletion garbage-collects every namespace it created with its
   PersistentVolumeClaims and local-path volumes. The Gateway's Certificates go with it.

   `tenant-<t>` carries no Argo finalizer by default, and the Capsule `Tenant` carries
   `argocd.argoproj.io/sync-options: Prune=false,Delete=false`, so a plain delete of the Application
   leaves the Tenant — and every one of its namespaces and volumes — behind. Re-arm the cascade
   finalizer first, then delete the Application, then delete the Tenant: that last command is the
   point of no return.

   ```bash
   kubectl --context platform-admin -n argocd patch application tenant-<t> --type=merge \
     -p '{"metadata":{"finalizers":["resources-finalizer.argocd.argoproj.io"]}}'
   kubectl --context platform-admin -n argocd delete application tenant-<t>
   kubectl --context platform-admin delete tenant t-<t>      # the Tenant has Delete=false; this is the point of no return
   kubectl --context platform-admin -n openbao delete job bao-tenant-<t> --ignore-not-found
   kubectl --context platform-admin get tenant t-<t>                            # NotFound
   kubectl --context platform-admin get ns -l 2143.me/tenant=<t>                # nothing
   kubectl --context platform-admin -n traefik get gateway,certificate | grep "t-<t>"   # nothing
   ```

   Delete the Application only after the file is gone, or the ApplicationSet recreates it, and only
   after step 2, because it deletes the tenant's data.
5. **OpenBao (owner).** Run inside the active OpenBao pod (label `openbao-active=true`) with an
   admin token from the UI (person icon, **Copy token**):
   - `bao namespace delete t-<t>`. The delete cascades to the namespace's mounts, policies and
     tokens, and runs in the background.
   - Repeat `bao namespace list` until `t-<t>/` is gone.
   - If the tenant had a registry: `bao kv metadata delete -mount=platform registry-<t>/zot`.
6. **Pocket ID (owner).**
   - Delete the group `tenant-<t>-admin` (the reconciler never deletes, and no longer recreates
     it once the file is gone).
   - Delete the friend's Pocket ID user only if they use nothing else.
7. **DNS, wildcard tenants (owner or operator).**

   Nothing at deSEC points at the tenant any more: `*.<t>.cloud` and
   `_acme-challenge.<t>.cloud` come from the zone generator, which drops them when the tenant's
   Gateway goes ([dns.md](dns.md)). What remains is the token policy, which the reconciler never
   deletes:

   ```bash
   desec list-token-policies <cert-manager token id>     # find the _acme-challenge.<t>.acme policy
   desec delete-token-policy <cert-manager token id> <policy id>
   ```

8. **Repository (owner):** the reconciler leaves it in place. Run `gh repo archive 2143-Labs/tenant-<t>`, or delete it once the friend
   has a copy.
9. **Record it** on the operator board.

## Where each piece lives

|Piece|File|
|---|---|
|Chart and defaults|`charts/tenant/`|
|Tenant files|`tenants/<t>.yaml` (contract: `tenants/README.md`)|
|Capsule and capsule-proxy|`apps/capsule.yaml`, `platform/capsule/values.yaml`|
|Capsule Tenant, baseline, namespace policy|`charts/tenant/templates/{tenant,baseline,namespace-policy}.yaml`|
|What a tenant may do inside its namespaces|`platform/rbac/tenant-workloads.yaml`|
|ApplicationSet|`apps/tenants.yaml`|
|Shared KEDA and HTTP add-on|`apps/keda.yaml`, `apps/keda-http-addon.yaml`, `platform/keda/`|
|KEDA guard policies|`platform/policy/tenant-keda-guard.yaml`|
|Catch-all scale-to-zero route|`charts/tenant/templates/scale-to-zero.yaml`|
|GitHub App repo-creds for PR generators|`platform/argocd-sso/github-app.yaml`, `scripts/github-app-openbao.sh`|
|ApplicationSet controller settings|`bootstrap/argocd/cmd-params.yaml`|
|Cluster policies and RuntimeClass|`platform/policy/`, applied by `apps/policy.yaml` (wave -6)|
|Tailnet admission and ACL|`platform/headscale/configmap.yaml`|
|OpenBao tenant script and its Job|`charts/tenant/files/bao-tenant.sh`, `charts/tenant/templates/openbao-job.yaml`|
|Onboarding script|`scripts/new-tenant.sh`|
|Home reconciler (Pocket ID, deSEC, GitHub)|`workloads/cloud-tenants/` in `2143-Labs/argo`|
|Deploy from git (`root`, deployer TenantOwner)|`charts/tenant/templates/gitdeploy.yaml`, `platform/rbac/tenant-deployer-namespaces.yaml`|
|Isolation checks|`scripts/verify-tenant.sh`|
|Canary workload|`examples/canary/`|

## Edge source addresses

Traefik is hostNetwork, so the tenant ingress policy cannot select it by namespace or pod label:
its packets arrive from a node address. The chart's `edge.sources` and `edge.sourcesIPv6` list
every address that could be that source:

- the mesh addresses `10.98.1.11/12` and `fd00:98::11/12`;
- the per-node flannel and cni gateway addresses `10.42.<n>.0/32` and `10.42.<n>.1/32`, for the
  podCIDRs `10.42.0.0/24` (`plat-bos`) and `10.42.1.0/24` (`plat-nyc`).

`verify-tenant.sh canary --edge` passes through both edges with this list. If the edge path ever
fails while intra-tenant traffic works, read the real source address on the destination node:

```
kubectl -n <tenant-ns> exec <pod> -- cat /proc/net/nf_conntrack | grep <edge-ip>
```

Then add it to `edge.sources`.

## Deploying from git (gitDeploy)

`gitDeploy.enabled` (default on; `canary` opts out) makes the tenant chart render:

- Application `root` in `t-<t>-argo`, project `<t>`: `deploy/` of the tenant's first repository,
  recursive, destination `t-<t>-web`, automated prune and self-heal, `retry.refresh` so a retry
  uses the latest commit. No resources finalizer (deleting `root` never deletes what it
  deployed) and no ServerSideApply (client-side apply keeps the labels the namespace policy
  stamps on create).
- `TenantOwner` `t-<t>-deployer` (label `projectcapsule.dev/tenant: t-<t>`): Capsule makes the
  deployer an owner of Tenant `t-<t>` and a Capsule user, so it gets `capsule-namespace-provisioner`
  and may create `t-<t>-*` namespaces within `maxNamespaces`. The Tenant selects it through
  `spec.permissions.matchOwners`: Capsule v0.15.2 only re-reconciles a Tenant on TenantOwner
  changes when `matchOwners` is set.
- A ClusterRoleBinding to `tenant-deployer-namespaces` (`get` on namespaces): Argo's apply reads a
  namespace before creating it. No list or watch.
- `Namespace` in the AppProject's `clusterResourceWhitelist`, and the deployer as a second subject
  of the RoleBinding `tenant-argo-applications`, so Applications can be declared in git.

Two cluster-wide admission changes keep the deployer under the same rules as tenant users: the
Capsule namespace webhook (`platform/capsule/values.yaml`) and `tenant-namespace-guard` match
`system:serviceaccount:t-*-argo:deployer` as well as `oidc:tenant-*`, and the guard also protects
the `2143.me/` and `capsule.clastix.io/` annotations. Proven on `demo`: a namespace outside the
prefix (`t-ewan-intrude`) is refused by Capsule, a `pod-security.kubernetes.io/enforce: privileged`
label by the guard.

Behaviour tenants meet (also in the tenant README):

- **Namespaces are never pruned.** Capsule puts an ownerReference to the Tenant on every tenant
  namespace, and Argo never prunes a live object with an ownerReference
  (`gitops-engine/pkg/cache/cluster.go`). Removing a `Namespace` file leaves the namespace and its
  data; deleting one takes `kubectl delete ns` (tenant) or the owner.
- **Workloads for a brand-new namespace go in a child Application.** Argo pre-creates only the
  Application's destination namespace before its dry run; any other object in a namespace that
  does not exist yet is refused at the dry run (the impersonated deployer has no RoleBinding
  there), and the whole sync fails. A child Application whose destination is the new namespace
  avoids it.
- **Child Applications should carry `resources-finalizer.argocd.argoproj.io`**, so removing the
  file deletes what they deployed.

## Known gap: creating Applications through the Argo UI or CLI

Applications declared in the tenant's repository (`deploy/`, applied by `root`) are the supported
path; nothing below is needed for that.

`application.namespaces: "t-*-argo"` (`bootstrap/argocd/cmd-params.yaml`) lets Argo watch those
namespaces. The vendored `argocd-application-controller` ClusterRole can patch Applications
anywhere, so `kubectl apply -f` of an Application in `t-<t>-argo` works.

The `argocd-server` ClusterRole in the vendored install grants `applications` only get, list and
watch cluster-wide, plus delete, get and patch on `*/*`. Creating or editing an Application from
the UI or with `argocd app create` therefore fails until Argo's
`examples/k8s-rbac/argocd-server-applications` ClusterRole and binding are added to
`bootstrap/argocd/`. Until then, declare the Application in git, or `kubectl apply` it into
`t-<t>-argo` on the optional kubectl path.
