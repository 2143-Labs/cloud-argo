# Tenants

One file per friend, consumed by `apps/tenants.yaml` (an ApplicationSet with a
git files generator over `tenants/*.yaml`). Each file is rendered through
`charts/tenant`, which creates the Capsule Tenant `t-<tenant>` (owners, the
namespace cap and the tenant-wide quota), the protected baseline Capsule copies
into every tenant namespace (LimitRange, network policy, External Secrets
ServiceAccount and SecretStore), the policy that labels each new namespace,
`t-<tenant>-argo` with the Argo deployer ServiceAccount, the Argo CD AppProject
and the edge Gateway, plus (gitDeploy, on by default) the Application `root` that
deploys `deploy/` from the tenant's repository. The tenant declares its own
workload namespaces there as `Namespace` files, up to `maxNamespaces`.

This file is documentation; the ApplicationSet only reads `*.yaml` here, so do
not rename it to .yaml.

## Values contract

|Key|Required|Meaning|
|---|---|---|
|`tenant`|yes|Lowercase letters and digits only, at most 30 characters. Becomes the prefix of every namespace (`t-<tenant>-`); no hyphens, so no tenant's prefix is a prefix of another's.|
|`size`|no|`small` (default), `medium` or `large`: picks the quota and LimitRange from `sizes` in `charts/tenant/values.yaml`.|
|`oidcGroup`|no|Pocket ID group, **without** the `oidc:` prefix. Default `tenant-<tenant>-admin`, which the home reconciler creates. Never `tenant-members`. Kubernetes subjects get the prefix added by the chart; Argo CD's RBAC uses it verbatim.|
|`repos`|no|Exact git URLs the tenant's Applications may deploy from. Default `https://github.com/2143-Labs/tenant-<tenant>.git`, which the home reconciler creates from `tenant-template`; set it only to use other repositories.|
|`github`|no|The friend's GitHub username; the home reconciler invites it with push to the default repository.|
|`maxNamespaces`|no|How many workload namespaces the tenant may create, 1 to 10. Default 5. `t-<tenant>-argo` does not count.|
|`quota`|no|Per-key overrides on top of the size: `cpu`, `memory`, `limitsCpu`, `limitsMemory`, `storage`, `pvcs`, `pods`, `services`, `deployments`, `statefulsets`, `jobs`, `cronjobs`, `configmaps`, `secrets`. All strings. Totals across all of the tenant's namespaces, not per namespace.|
|`limitRange`|no|Per-key overrides on top of the size: `default`, `defaultRequest` and `max` CPU/memory. Keep `max` below `quota.limitsCpu`/`limitsMemory`.|
|`runtimeClass`|no|Must be `gvisor` (the default). Any other value fails the render.|
|`homeAllowed`|no|Must be `false`. A `true` fails the render: the home node never runs tenant code.|
|`bandwidth`|no|Per-pod cap in and out, e.g. `250M`. Empty (the default) means none. Enforced by `platform/policy/tenant-bandwidth.yaml`; it is per pod, not a tenant total.|
|`hostnames`|no|Reviewed public names, each with its own HTTP-01 certificate. Names under `cloud.2143.me` resolve through the platform wildcard record (docs/tenancy.md). With an empty list and `wildcardTLS: false` no Gateway is created - a tenant with no ingress is valid. On a `wildcardTLS` tenant these listeners are on a second Gateway, `t-<tenant>-hosts`, which carries the HTTP-01 issuer.|
|`dns01Hostnames`|no|Names (wildcard or concrete) like `*.sunspot.pet` or `sunspot.pet` in a zone the platform's cloud-dns serves itself with `nativeDns01: true` (today only `sunspot.pet`). Each gets a listener on a third Gateway, `t-<tenant>-dns01`, whose certificate comes from `letsencrypt-dns01-native`. Must be lowercase, unique, and not under `2143.me`.|
|`scaleToZero.hostnames`|no|Custom domains, each also in `hostnames`, routed to the shared KEDA interceptor and allowed as InterceptorRoute hosts for this tenant. Needs `wildcardTLS`, and must not be under `2143.me`. Make the name resolve to both edge addresses first — an `ALIAS` to `cloud.2143.me` or a deSEC zone, never hand-written `A` records (docs/tenancy.md, Custom domains).|
|`wildcardTLS`|no|Serve `*.<tenant>.cloud.2143.me` with a DNS-01 wildcard certificate. On by default; the delegated zone serves the wildcard from the Gateway and the home reconciler adds the `.acme` TXT policy the challenge CNAME needs ([docs/dns.md](../docs/dns.md)).|
|`domain`|no|Default `cloud.2143.me`.|
|`registry`|no|A private container registry run by the platform at `registry.<tenant>.<domain>`: `enabled`, `node`, `size` (default 5Gi) and `cleanerThreshold` (default 0.80). Needs `wildcardTLS` and a fixed-size volume on `node` from dotfiles-platform (`custom.platform.registryTenants`). Credentials are generated automatically into OpenBao (`kv/registry` for the tenant). The tenant makes its own pull Secret with an ExternalSecret; see docs/tenancy.md.|
|`egress.extra`|no|Reviewed egress exceptions, each `{cidr, ports: [tcp...]}`. The platform reads this list before merging; it adds one ipBlock+TCP-port rule per entry to the `tenant-allow` NetworkPolicy. Use it only for a home service behind `wg-home`, whose `/32` is inside the `192.168.0.0/16` the internet rule excludes — the matching router peer and `wg: platform -> …` allow rule live in dotfiles. The render fails on a non-IPv4 cidr, an empty port list or a port outside 1–65535. See docs/tenancy.md.|
|`gitDeploy`|no|Argo CD Application `root` in `t-<tenant>-argo` that deploys `deploy/` of the tenant's first repository (recursive) and may create the tenant's namespaces declared there: `enabled` (default true), `path` (default `deploy`), `revision` (default `main`). See docs/tenancy.md.|
|`openbao`|no|Defaults point at `openbao-active.openbao.svc:8200`, KV mount `kv`, auth mount `kubernetes`, role `eso`, CA ConfigMap `openbao-ca`.|
|`edge`|no|Gateway namespace, class, port, issuers, and the edge node source addresses for the ingress policy. Do not change without reading the comments in `charts/tenant/values.yaml`.|

Only `tenant` is required; everything else has a default in
`charts/tenant/values.yaml`, which is the authoritative list. A new tenant's
file is usually three lines: `tenant`, `size`, `github`.

## Example: `tenants/canary.yaml`

The test tenant used by `scripts/verify-tenant.sh` and the isolation proof. It
predates sizes and the `tenant-<tenant>-admin` group convention and spells
everything out; for a real friend, run `scripts/new-tenant.sh` instead.

```yaml
tenant: canary
oidcGroup: tenant-canary
repos:
  - https://git.2143.me/2143-Labs/cloud-argo.git
maxNamespaces: 5
quota:
  cpu: "2"
  memory: 4Gi
  limitsCpu: "4"
  limitsMemory: 8Gi
  storage: 20Gi
  pvcs: "4"
  pods: "30"
  services: "10"
  deployments: "20"
  statefulsets: "5"
  jobs: "20"
  cronjobs: "5"
  configmaps: "50"
  secrets: "50"
limitRange:
  default:
    cpu: 500m
    memory: 512Mi
  defaultRequest:
    cpu: 100m
    memory: 128Mi
  max:
    cpu: "2"
    memory: 2Gi
runtimeClass: gvisor
homeAllowed: false
hostnames:
  - echo.canary.cloud.2143.me
wildcardTLS: false
```

## Adding or removing a tenant

The procedures are in `docs/tenancy.md`. In short:

1. `scripts/new-tenant.sh <name> --size small --github <user>` writes this
   file and merges it.
2. The cloud cluster creates the Tenant, the AppProject, the Gateway and (Job
   `openbao/bao-tenant-<name>`) the OpenBao namespace. The home `cloud-tenants`
   reconciler creates the Pocket ID group, the deSEC TXT policy and the
   repository within five minutes.
3. The owner adds people to `tenant-<name>-admin` in Pocket ID. Members need
   nothing in git: they join the tailnet and use the shared
   `docs/kubeconfig.yaml`.
4. `scripts/verify-tenant.sh <name>`: every check must pass. It creates and
   deletes its own throwaway namespaces.

Removing this file does **not** remove the tenant (the ApplicationSet is
`create-update`). Offboarding is the ordered procedure in `docs/tenancy.md`.
