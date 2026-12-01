# Tenants

One file per friend, consumed by `apps/tenants.yaml` (an ApplicationSet with a
git files generator over `tenants/*.yaml`). Each file is rendered through
`charts/tenant`, which creates the Capsule Tenant `t-<tenant>` (owners, the
namespace cap and the tenant-wide quota), the protected baseline Capsule copies
into every tenant namespace (LimitRange, network policy, External Secrets
ServiceAccount and SecretStore), the policy that labels each new namespace,
`t-<tenant>-argo` with the Argo deployer ServiceAccount, the Argo CD AppProject
and the edge Gateway. The tenant creates its own workload namespaces
(`kubectl create ns t-<tenant>-<name>`), up to `maxNamespaces`.

This file is documentation; the ApplicationSet only reads `*.yaml` here, so do
not rename it to .yaml.

## Values contract

|Key|Required|Meaning|
|---|---|---|
|`tenant`|yes|Lowercase letters and digits only, at most 30 characters. Becomes the prefix of every namespace (`t-<tenant>-`); no hyphens, so no tenant's prefix is a prefix of another's.|
|`oidcGroup`|yes|Pocket ID group, **without** the `oidc:` prefix. Convention: `tenant-<tenant>-admin` (e.g. `tenant-alice-admin`). Kubernetes subjects get the prefix added by the chart; Argo CD's RBAC uses it verbatim.|
|`repos`|yes|Exact git URLs the tenant's Applications may deploy from. No globs.|
|`maxNamespaces`|no|How many workload namespaces the tenant may create, 1 to 10. Default 5. `t-<tenant>-argo` does not count.|
|`quota`|no|`cpu`, `memory`, `limitsCpu`, `limitsMemory`, `storage`, `pvcs`, `pods`, `services`, `deployments`, `statefulsets`, `jobs`, `cronjobs`, `configmaps`, `secrets`. All strings. Totals across all of the tenant's namespaces, not per namespace.|
|`limitRange`|no|`default`, `defaultRequest` and `max` CPU/memory. Keep `max` below `quota.limitsCpu`/`limitsMemory`.|
|`runtimeClass`|no|Must be `gvisor` (the default). Any other value fails the render.|
|`homeAllowed`|no|Must be `false`. A `true` fails the render: the home node never runs tenant code.|
|`bandwidth`|no|Per-pod cap in and out, e.g. `250M`. Empty (the default) means none. Enforced by `platform/policy/tenant-bandwidth.yaml`; it is per pod, not a tenant total.|
|`hostnames`|no|Reviewed public names, each with its own HTTP-01 certificate. Names under `cloud.2143.me` resolve through the platform wildcard record (docs/tenancy.md, step 2). With an empty list and `wildcardTLS: false` no Gateway is created - a tenant with no ingress is valid.|
|`wildcardTLS`|no|Serve `*.<tenant>.cloud.2143.me`. Needs DNS-01 and two deSEC changes first (docs/tenancy.md, onboarding step 3); off by default.|
|`domain`|no|Default `cloud.2143.me`.|
|`openbao`|no|Defaults point at `openbao-active.openbao.svc:8200`, KV mount `kv`, auth mount `kubernetes`, role `eso`, CA ConfigMap `openbao-ca`.|
|`edge`|no|Gateway namespace, class, port, issuers, and the edge node source addresses for the ingress policy. Do not change without reading the comments in `charts/tenant/values.yaml`.|

`tenant`, `oidcGroup` and `repos` are required; everything else has a default in
`charts/tenant/values.yaml`, which is the authoritative list.

## Example: `tenants/canary.yaml`

The test tenant used by `scripts/verify-tenant.sh` and the isolation proof. It
predates the `tenant-<tenant>-admin` group convention; for a real friend, copy
`timestone.yaml` (wildcard, no bandwidth cap) or `ewan.yaml` (wildcard, 250M per
pod) instead.

```yaml
tenant: canary
oidcGroup: tenant-canary
repos:
  - https://github.com/2143-Labs/cloud-argo.git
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

1. The owner creates the Pocket ID group `tenant-<name>-admin`, adds the friend,
   and registers the OpenBao redirect URI. The owner also creates
   `2143-Labs/tenant-<name>`.
2. For `wildcardTLS`: add the deSEC token policy and the `*.<name>.cloud` record.
3. One PR: `tenants/<name>.yaml`, the group's `users` line in
   `platform/capsule/values.yaml`, plus the group in headscale's
   `allowed_groups`, `group:tenant-<name>` and its ACL rule (ports 6443 and
   30901), and a `config-revision` bump.
4. The owner runs `scripts/bao-tenant.sh <name> tenant-<name>-admin` inside
   `openbao-0`.
5. `scripts/verify-tenant.sh <name> --group tenant-<name>-admin`: every check
   must pass. It creates and deletes its own throwaway namespaces.
6. After the friend's first `tailscale up`, add their headscale user to the
   group, then send the kubeconfig.

Removing this file does **not** remove the tenant (the ApplicationSet is
`create-update`). Offboarding is the ordered procedure in `docs/tenancy.md`.
