# Tenancy

The platform is operated by one team; friends get a slice that is isolated by
four independent mechanisms, so a mistake in one does not remove the floor under
the others:

|Layer|Mechanism|Where|
|---|---|---|
|Kernel|gVisor (`runtimeClassName: gvisor`) on every tenant pod|`platform/policy/tenant-runtimeclass.yaml` (mutation) and `tenant-runtimeclass-required.yaml` (refusal)|
|Pod spec|Pod Security Admission `restricted` at `latest`, plus a policy that refuses node access and non-ClusterIP Services even if the namespace label is lost|`charts/tenant/templates/namespaces.yaml`, `platform/policy/tenant-no-host*.yaml`|
|Network|default-deny in both directions per workload namespace; DNS, intra-tenant and internet egress only|`charts/tenant/templates/networkpolicy.yaml`|
|Quota / API|ResourceQuota + LimitRange per namespace; RBAC by OIDC group; Argo CD AppProject per tenant|`charts/tenant/templates/{resourcequota,limitrange,rbac,appproject}.yaml`|

The home node is out of reach by construction: it is tainted
`2143.me/home=true:NoSchedule`, `home-opt-in` refuses any pod that tolerates it
outside a namespace labelled `2143.me/home-allowed=true`, and
`tenant-no-home-label` refuses that label on any namespace carrying
`2143.me/tenant`. `homeAllowed: true` in a tenant file fails the render.

## What a tenant gets

Namespace layout, for `tenants/alice.yaml` with `namespaces: [web, cron]`:

```
t-alice-web     workload      quota, LimitRange, network policy, RBAC, SecretStore
t-alice-cron    workload      same
t-alice-argo    Argo only     Application objects; Role for applications.argoproj.io
```

* `edit` in each workload namespace, bound to the OIDC group `oidc:tenant-alice`.
  That includes reading and writing Secrets **in their own namespaces** - they
  are the tenant's secrets - and nothing cluster-scoped.
* Their own Argo CD AppProject `alice`, which may deploy from the repos listed
  in their file into their workload namespaces only.
* One `Gateway` named `t-alice` in the `traefik` namespace with one HTTPS
  listener per reviewed hostname (and `*.alice.cloud.2143.me` once
  `wildcardTLS` is on). Routes in their namespaces attach through the
  `2143.me/tenant=alice` selector.
* A namespaced `SecretStore` named `openbao` and a ServiceAccount `eso` in each
  workload namespace, reading the OpenBao namespace `t-alice` (KV v2 `kv/`).

## What a tenant cannot do

* Reach the API server, OpenBao, a node address, or another tenant from a pod.
* Pick its runtime class, run a node-level pod (hostNetwork/hostPID/hostIPC/
  hostPath), or publish a NodePort/LoadBalancer/ExternalName Service.
* Raise its quota, widen its LimitRange or edit its network policy: `edit`
  grants only get/list/watch on the first two, and the AppProject blacklists all
  three.
* Create namespaces, label them for the home node, or read anything in
  `argocd`, `openbao`, `traefik`, the platform namespaces or another tenant.
* Use the cluster's `local-path` storage beyond `requests.storage` and
  `persistentvolumeclaims` (both in the quota).

## The edge, and the one unverified detail

Traefik runs as a hostNetwork DaemonSet on the two cloud nodes, listening on
`127.0.0.1:9080/9443` behind host nginx (PROXY protocol v2). Because it has no
pod IP, the tenant ingress policy cannot select it by namespace or pod label:
its packets arrive from a node address. The chart's `edge.sources` /
`edge.sourcesIPv6` lists every address that could be the source - the mesh
addresses `10.98.1.11/12` and `fd00:98::11/12`, and the per-node flannel/cni
gateway addresses `10.42.<n>.0/32` and `10.42.<n>.1/32` for the podCIDRs
`10.42.0.0/24` (plat-bos) and `10.42.1.0/24` (plat-nyc).

**UNVERIFIED**: which of those the kernel actually chooses for a cross-node
`Gateway -> pod` connection. kube-router already accepts same-node traffic, so
the same-node case needs nothing. If the edge path fails while intra-tenant
traffic works, read the source off the destination node:

```
kubectl -n <tenant-ns> exec <pod> -- cat /proc/net/nf_conntrack | grep <edge-ip>
```

and add the address it shows to `edge.sources` in `charts/tenant/values.yaml`
(then redeploy the tenant). `scripts/verify-tenant.sh --edge` exercises the
public path; the intra-tenant path is exercised by every other check.

Also unverified until A10 runs: the AppProject role policy form for
apps-in-any-namespace (`p, proj:<project>:<role>, applications, *,
<project>/<argo-namespace>/*, allow`, from Argo CD's documentation) and every
CEL expression in `platform/policy/`. A10 dry-runs them against the live
cluster; a rejected policy shows up as a `ValidatingAdmissionPolicy` with a
`type: Accepted` condition of `False` and the compile error in its message.

Traefik accepting several Gateways on the one `9443` entrypoint (the platform
Gateway plus one per tenant) is assumed, not proven. If a tenant Gateway's
`Accepted` condition is `False` with a listener-conflict reason, the fallback is
the same one `docs/enable-later.md` describes for Argo CD: declare the tenant's
listeners on `platform/gateway/gateway.yaml` and delete the tenant Gateway,
keeping exactly one owner of the entrypoint. It costs the per-tenant
`allowedRoutes` selector, so it is a decision, not a default.

## Onboarding a friend

Do these in order. Steps 1, 3 and 5 are the operator's; step 2 is a reviewed
change in this repository.

### 1. Identity (Pocket ID, `au.2143.me`)

* Create the group `tenant-<name>` and add the friend to it.
* The OIDC client `cloud-kube` is shared by every friend (public client, PKCE,
  redirect `http://localhost:8000`). Do not create one per tenant.

### 2. Tenant file

Copy the example in `tenants/README.md` to `tenants/<name>.yaml` and set
`tenant`, `oidcGroup: tenant-<name>`, `repos`, `namespaces`, `hostnames` and the
quota. Hostnames under `cloud.2143.me` need no DNS change: the platform record
`*.cloud.2143.me` (both edge addresses `2.25.220.79` and `31.132.60.154`)
answers for any name below it that has no records of its own, at any depth, so
`echo.canary.cloud.2143.me` resolves through it (RFC 4592 wildcard
synthesis). Check with `dig +short @ns1.desec.io <hostname>`. Do not add exact
records under `<name>.cloud` without a reason: once any name below
`<name>.cloud.2143.me` exists, that name stops being covered by the wildcard,
and so do its other children. Certificates are the opposite: a TLS wildcard
covers one label only, which is why each hostname gets its own HTTP-01
certificate unless `wildcardTLS` is on.

Merge it. The ApplicationSet (`apps/tenants.yaml`) generates
`tenant-<name>` in project `platform`, wave 5; Argo creates the namespaces,
quota, policies, RBAC, AppProject, SecretStores and Gateway.

### 3. OpenBao namespace

Run, as the operator, with an admin token:

```
scripts/bao-tenant.sh <name> [<oidcGroup>]
```

The admin token can be your own Pocket ID login: sign in at
`https://bao.cloud.2143.me/ui/` and use **User menu -> Copy token**.

It creates the OpenBao namespace `t-<name>`, the KV v2 mount `kv/`, the
`kubernetes` auth mount, the `eso` role bound to ServiceAccount `eso` in
`t-<name>-*` (read-only on `kv/*`), and an OIDC role for the tenant's group
(the second argument, which must equal `oidcGroup` in the tenant file; default
`tenant-<name>`) with admin inside that namespace only. It is idempotent.

The SecretStores validate OpenBao's internal certificate against the cluster's
CA. ESO in a namespaced store can only read a CA from its own namespace and the
cluster has no trust-manager, so the tenant chart renders an `openbao-ca`
ConfigMap in every workload namespace (a public certificate, committed on
purpose - see `platform/external-secrets/README.md`). The PEM comes from
`openbao.caBundle` in `charts/tenant/values.yaml`, which already holds the real
OpenBao CA, so a tenant file inherits it and needs no CA setting of its own. If
the CA is ever replaced, update that one value:

```
kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d
```

A store whose CA matches nothing fails closed: `kubectl -n t-<name>-web get
secretstore openbao` shows `Ready=False` and every ExternalSecret in that
namespace stops refreshing.

### 4. Tailnet

The API is only reachable over the tailnet (`kube.cloud.2143.me`, which resolves
to the two cloud nodes' tailnet addresses via headscale's `extra_records`). The
headscale ACL allows `group:tenant-<name>` to reach `tag:kube-api:6443` and
nothing else.

* Create a user in headscale (`headscale users create <name>`) and send them a
  preauth key (`headscale preauthkeys create --user <name> --expiration 24h`).
* They join with `tailscale up --login-server https://net.cloud.2143.me --authkey <key>`.
* Add the user to the ACL group `group:tenant-<name>` in the headscale policy.

### 5. Their kubeconfig

```
apiVersion: v1
kind: Config
clusters:
  - name: cloud
    cluster:
      server: https://kube.cloud.2143.me:6443
      certificate-authority-data: <cluster CA, from the platform-admin kubeconfig>
contexts:
  - name: cloud-<name>
    context:
      cluster: cloud
      user: oidc-<name>
current-context: cloud-<name>
users:
  - name: oidc-<name>
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        interactiveMode: IfAvailable
        command: kubelogin
        args:
          - get-token
          - --oidc-issuer-url=https://au.2143.me
          - --oidc-client-id=<the cloud-kube client id>
          - --oidc-extra-scope=groups
          - --oidc-extra-scope=email
          - --oidc-redirect-url=http://localhost:8000
```

`kubelogin` (or `tanzu credential` / `kubectl oidc-login`) opens a browser; the
redirect port must be the one registered on the `cloud-kube` client. The token's
groups claim becomes `oidc:tenant-<name>` in Kubernetes RBAC via the
kube-apiserver's `AuthenticationConfiguration`.

### 6. Prove it

```
scripts/verify-tenant.sh <name> --edge --short-host <first hostname>
```

Every check must pass. The script creates throwaway pods as the tenant
(impersonation), so it proves the same admission path a friend's `kubectl apply`
would take.

## Day-2 operations

* **Quota change**: edit `tenants/<name>.yaml`, merge. The Application syncs the
  new ResourceQuota.
* **New hostname**: add it to `hostnames` (DNS is covered by the platform
  wildcard, see step 2). Expect a new
  Certificate and a new listener; the Gateway annotation
  (`cert-manager.io/cluster-issuer`) is HTTP-01.
* **Wildcard**: `wildcardTLS: true` switches every listener on that Gateway to
  DNS-01, because a Gateway carries one issuer annotation. Two deSEC changes
  come first:
  * Let the cert-manager token (`cloud-cert-manager`) write the challenge:
    `desec add-token-policy --domain 2143.me -t TXT -s _acme-challenge.<name>.cloud --write <token id>`.
    The token's default policy is no-write, so without this the issuance
    fails with a 403 from deSEC.
  * Add an explicit `*.<name>.cloud` A record (both edge addresses, TTL 900).
    The platform wildcard alone is not enough here: while the challenge TXT
    record exists, `<name>.cloud.2143.me` becomes an existing (empty) name, and
    every `x.<name>.cloud.2143.me` stops matching `*.cloud.2143.me` and
    returns NXDOMAIN until cert-manager cleans up - at every renewal.
* **Node reinstalled with a new podCIDR**: update `edge.sources` in
  `charts/tenant/values.yaml` (see the comment there) or the edge→pod path
  breaks on the new node while direct intra-tenant traffic keeps working.

## Offboarding

Order matters: remove the workloads while the tenant's access still exists,
then the platform objects, then the identity.

1. Delete the tenant's Applications (`kubectl -n t-<name>-argo delete
   applications --all`), or delete the generated `tenant-<name>` Application if
   you want the platform objects gone too. The ApplicationSet is
   `create-update`, so deleting `tenants/<name>.yaml` alone leaves everything
   running - that is deliberate.
2. Delete the generated Application `tenant-<name>` (prunes namespaces, quota,
   AppProject, Gateway) once you are sure no data is needed. Back up any PVC
   first; namespace deletion takes the volumes with it.
3. OpenBao: delete the namespace `t-<name>` (its KV mount goes with it) and the
   OIDC role:
   `bao namespace delete t-<name>`.
4. headscale: remove the user's nodes from the ACL group and
   `headscale users destroy <name>`.
5. Pocket ID: remove the user from `tenant-<name>` and delete the group.
6. DNS: remove the hostname records.
7. Remove `tenants/<name>.yaml`.

## Where each piece lives

|Piece|File|
|---|---|
|Chart and defaults|`charts/tenant/`|
|Tenant files|`tenants/<name>.yaml` (contract: `tenants/README.md`)|
|ApplicationSet|`apps/tenants.yaml`|
|Cluster policies and RuntimeClass|`platform/policy/`, applied by `apps/policy.yaml` (wave -6)|
|Isolation checks|`scripts/verify-tenant.sh`|
|Canary workload|`examples/canary/`|

## Known gap: creating Applications through the Argo UI or CLI

`application.namespaces: "t-*-argo"` (bootstrap/argocd/cmd-params.yaml) lets
Argo watch those namespaces, and the vendored `argocd-application-controller`
ClusterRole can patch Applications anywhere, so `kubectl apply -f` of an
Application in `t-<name>-argo` works today. The `argocd-server` ClusterRole in
the vendored install grants `applications` only `get/list/watch` cluster-wide
(plus `*/*` `delete/get/patch`), so **creating or editing an Application from
the UI or `argocd app create` fails until Argo's
`examples/k8s-rbac/argocd-server-applications` ClusterRole/Binding is added to
`bootstrap/argocd/`**. It is a platform-side change (the tenant's own Kubernetes
Role for `applications` in `t-<name>-argo` is already correct); until then,
document `kubectl apply` as the supported path.
