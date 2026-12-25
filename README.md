# cloud-argo

GitOps for the 2143 platform cluster at `cloud.2143.me`: three k3s voters
(`plat-bos`, `plat-nyc`, `plat-home`) running Argo CD, Gateway API, cert-manager,
Traefik at the edge, OpenBao + External Secrets, CloudNativePG, headscale, and a
per-tenant slice for friends.

Argo CD reconciles this repository. The only imperative step is installing Argo
CD itself - see [docs/bootstrap.md](docs/bootstrap.md).

## Documentation

|Doc|Covers|
|---|---|
|[docs/cluster.md](docs/cluster.md)|Nodes, networks, edge, DNS, identity, storage, backups, capacity, and the rules|
|[docs/tenancy.md](docs/tenancy.md)|What a tenant slice is; onboarding, changing and offboarding a tenant|
|[tenants/README.md](tenants/README.md)|The tenant file contract|
|[docs/dns.md](docs/dns.md)|The `cloud.2143.me` nameservers: delegation, zone generation, DNSSEC, ACME, recovery|
|[docs/openbao.md](docs/openbao.md)|OpenBao: init, seeding, unseal, rotation, restore, tenant namespaces|
|[docs/voice.md](docs/voice.md)|Fluxer voice: the three LiveKit regions, their secrets, and draining a server before maintenance|
|[docs/bootstrap.md](docs/bootstrap.md)|Installing Argo CD; recovery|
|[docs/enable-later.md](docs/enable-later.md)|How each secret-dependent component was enabled, with its checks and rollback|
|[docs/versions.md](docs/versions.md)|Pinned versions|

## Layout

```
bootstrap/argocd/     vendored Argo CD v3.5.2, AppProjects, the root Application
apps/                 one Application per component; file name = Application name
platform/<component>/ values.yaml (Helm) or plain manifests
charts/tenant/        the tenant chart (namespaces, quota, policy, AppProject)
tenants/<name>.yaml   one values file per friend
scripts/              OpenBao bootstrap/seed/tenant scripts, verify-tenant.sh
examples/canary/      the canary tenant's workload
examples/tenant-postgres/  a tenant's own Postgres, to copy into its repository
docs/                 bootstrap, deferred components, versions, decisions
```

## How a change ships

1. Branch, commit, open a pull request, merge it. `main` requires a pull request
   (ruleset `main: PR to merge; no force push, no delete`), force pushes and
   deletions are refused, and **no approvals** are required — so `gh pr merge`
   works as an ordinary user, without `--admin`. Members with the admin role
   keep the bypass for emergencies; on the home repository so do a deploy key
   and the Argo CD App.
2. `root` (wave -30) syncs `apps/`, which is every Application.
3. Each Application syncs its component in wave order (table in
   [docs/cluster.md](docs/cluster.md#what-runs-where)).

Bots follow the same path: `platform/image-bumper` opens a pull request per
image bump and merges it itself, rather than pushing to `main`.

No secrets are in this repo. Anything secret is read from OpenBao by
ExternalSecrets ([docs/openbao.md](docs/openbao.md)).

## Edge

The two cloud nodes run the host nginx on the public interface; it forwards
`:80` -> `127.0.0.1:9080` and `:443` -> `127.0.0.1:9443` with PROXY protocol v2.
Traefik runs as a hostNetwork DaemonSet on `2143.me/edge=true` nodes, binds only
loopback, has no Service and no load balancer. Routing is Gateway API only:

- Gateway `platform` (`traefik` namespace): `http` on 9080 for ACME HTTP-01 and
  the catch-all HTTPS redirect, plus one HTTPS listener per public hostname.
- cert-manager issues through `letsencrypt-http01`; `whoami.cloud.2143.me` is
  the smoke test that proves the whole path.

`argo`, `bao` and `net.cloud.2143.me` have their own Gateways
(`argocd-sso`, `openbao-route`, `headscale`), and tenant wildcards use the
DNS-01 issuer through the deSEC webhook.

## Tenants

`tenants/<name>.yaml` is the whole contract: Argo namespace, workload
namespaces, quota, runtime class, allowed repos and hostnames. The tenant chart
renders namespaces (`t-<name>-*`, PSA restricted, gVisor required),
ResourceQuota, LimitRange, default-deny NetworkPolicies, an AppProject, one
SecretStore per namespace and a Gateway with the tenant's hostnames. Onboarding
and offboarding: [docs/tenancy.md](docs/tenancy.md).

## Conventions

- One Application per component, named after its file. All use project
  `platform`, annotation `argocd.argoproj.io/sync-wave`, automated prune+selfHeal
  and ServerSideApply unless a comment explains why not.
- Helm charts are referenced by chart repo + version, with values in
  `platform/<component>/values.yaml` through a `$values` source.
- Two Applications must never manage the same object; that is why the SSO
  Gateway is separate from the platform Gateway. `argocd` (control plane,
  prune/selfHeal off) also owns argocd-cm/argocd-rbac-cm, because the
  controllers exit without argocd-cm and it must come from the bootstrap apply.
- `kubectl apply` is for bootstrap and the few imperative steps named in
  [docs/cluster.md](docs/cluster.md#rules). Everything else is a push.
