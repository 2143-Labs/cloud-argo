# Tenants

One file per friend, consumed by `apps/tenants.yaml` (an ApplicationSet with a
git files generator over `tenants/*.yaml`). Each file is rendered through
`charts/tenant`, which creates the namespaces `t-<tenant>-<namespace>` and
`t-<tenant>-argo`, the quota and network policy in each workload namespace, the
RBAC binding for the friend's Pocket ID group, the Argo CD AppProject, the
External Secrets ServiceAccount and SecretStore, and the edge Gateway.

This file is documentation; the ApplicationSet only reads `*.yaml` here, so do
not rename it to .yaml.

## Values contract

|Key|Required|Meaning|
|---|---|---|
|`tenant`|yes|DNS label, at most 40 characters. Becomes the prefix of every namespace.|
|`oidcGroup`|yes|Pocket ID group, **without** the `oidc:` prefix (e.g. `tenant-alice`). Kubernetes subjects get the prefix added by the chart; Argo CD's RBAC uses it verbatim.|
|`repos`|yes|Exact git URLs the tenant's Applications may deploy from. No globs.|
|`namespaces`|yes|Workload namespaces without the `t-<tenant>-` prefix. `t-<tenant>-argo` is always added.|
|`quota`|no|`cpu`, `memory`, `limitsCpu`, `limitsMemory`, `storage`, `pvcs`, `pods`, `services`, `deployments`, `statefulsets`, `jobs`, `cronjobs`, `configmaps`, `secrets`. All strings.|
|`limitRange`|no|`default`, `defaultRequest` and `max` CPU/memory. Keep `max` below `quota.limitsCpu`/`limitsMemory`.|
|`runtimeClass`|no|Must be `gvisor` (the default). Any other value fails the render.|
|`homeAllowed`|no|Must be `false`. A `true` fails the render: the home node never runs tenant code.|
|`bandwidth`|no|Per-pod cap in and out, e.g. `250M`. Empty (the default) means none. Enforced by `platform/policy/tenant-bandwidth.yaml`; it is per pod, not a tenant total.|
|`hostnames`|no|Reviewed public names, each with its own HTTP-01 certificate. Names under `cloud.2143.me` resolve through the platform wildcard record (docs/tenancy.md, step 2). With an empty list and `wildcardTLS: false` no Gateway is created - a tenant with no ingress is valid.|
|`wildcardTLS`|no|Serve `*.<tenant>.cloud.2143.me`. Needs DNS-01; off by default (docs/enable-later.md).|
|`domain`|no|Default `cloud.2143.me`.|
|`openbao`|no|Defaults point at `openbao-active.openbao.svc:8200`, KV mount `kv`, auth mount `kubernetes`, role `eso`, CA ConfigMap `openbao-ca`.|
|`edge`|no|Gateway namespace, class, port, issuers, and the edge node source addresses for the ingress policy. Do not change without reading the comments in `charts/tenant/values.yaml`.|

`tenant`, `oidcGroup` and `repos` are required; everything else has a default in
`charts/tenant/values.yaml`, which is the authoritative list.

## Example: `tenants/canary.yaml`

The canary tenant used by `scripts/verify-tenant.sh` and the A10 isolation
proof. It is written out here as the template for a new friend; creating the
real file is a reviewed change.

```yaml
tenant: canary
oidcGroup: tenant-canary
repos:
  - https://github.com/2143-Labs/cloud-argo.git
namespaces: [web]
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

## Adding a tenant

The full procedure, including the Pocket ID group, the OpenBao namespace, the
tailnet join and the kubeconfig, is in `docs/tenancy.md`. In short:

1. Create the Pocket ID group `tenant-<name>` and add the friend.
2. Check that each hostname resolves to both cloud edge IPs
   (`dig +short @ns1.desec.io <hostname>`); the platform wildcard
   `*.cloud.2143.me` covers every name below it.
3. Add `tenants/<name>.yaml` from the example above, open a PR, let it merge.
4. Run `scripts/bao-tenant.sh <name>` (operator, with an OpenBao token).
5. Run `scripts/verify-tenant.sh <name>`; every check must pass.
