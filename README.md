# cloud-argo

GitOps for the 2143 platform cluster at `cloud.2143.me`: three k3s voters
(`plat-bos`, `plat-nyc`, `plat-home`) running Argo CD, Gateway API, cert-manager,
Traefik at the edge, OpenBao + External Secrets, CloudNativePG, headscale, and a
per-tenant slice for friends.

Argo CD reconciles this repository. The only imperative step is installing Argo
CD itself - see [docs/bootstrap.md](docs/bootstrap.md).

## Layout

```
bootstrap/argocd/     vendored Argo CD v3.5.2, AppProjects, the root Application
apps/                 one Application per component; file name = Application name
apps-pending/         Applications that need secrets/identity not yet in place
platform/<component>/ values.yaml (Helm) or plain manifests
charts/tenant/        the tenant chart (namespaces, quota, policy, AppProject)
tenants/<name>.yaml   one values file per friend
scripts/              OpenBao bootstrap/tenant scripts
docs/                 bootstrap, deferred components, versions, decisions
```

## How a change ships

1. Edit a file and push to `main`.
2. `root` (wave -30) syncs `apps/`, which is every Application.
3. Each Application syncs its component in wave order (-10 CRDs, -8 cert-manager,
   -7 Traefik + Gateway, -5 issuers, -4 OpenBao, -3 ESO, -2 CNPG, 0 Argo config,
   1 headscale, 5 tenants).

No secrets are in this repo. Anything secret is read from OpenBao by
ExternalSecrets, and an Application that needs one ships in `apps-pending/`
until its prerequisite exists ([docs/enable-later.md](docs/enable-later.md)).

## Edge

The two cloud nodes run the host nginx on the public interface; it forwards
`:80` -> `127.0.0.1:9080` and `:443` -> `127.0.0.1:9443` with PROXY protocol v2.
Traefik runs as a hostNetwork DaemonSet on `2143.me/edge=true` nodes, binds only
loopback, has no Service and no load balancer. Routing is Gateway API only:

- Gateway `platform` (`traefik` namespace): `http` on 9080 for ACME HTTP-01 and
  the catch-all HTTPS redirect, plus one HTTPS listener per public hostname.
- cert-manager issues through `letsencrypt-http01`; `whoami.cloud.2143.me` is
  the smoke test that proves the whole path.

The Argo UI route is intentionally not in `apps/` until SSO works.

## Tenants

`tenants/<name>.yaml` is the whole contract: Argo namespace, workload
namespaces, quota, runtime class, allowed repos and hostnames. The tenant chart
renders namespaces (`t-<name>-*`, PSA restricted, gVisor required),
ResourceQuota, LimitRange, default-deny NetworkPolicies, an AppProject, one
SecretStore per namespace and a Gateway for `*.<name>.cloud.2143.me`.

## Conventions

- One Application per component, named after its file. All use project
  `platform`, annotation `argocd.argoproj.io/sync-wave`, automated prune+selfHeal
  and ServerSideApply unless a comment explains why not.
- Helm charts are referenced by chart repo + version, with values in
  `platform/<component>/values.yaml` through a `$values` source.
- Two Applications must never manage the same object; that is why the pending
  SSO Gateway is separate from the platform Gateway. `argocd` (control plane,
  prune/selfHeal off) also owns argocd-cm/argocd-rbac-cm, because the
  controllers exit without argocd-cm and it must come from the bootstrap apply.
- `kubectl apply` is for bootstrap and for the one-time CA copy in
  `docs/enable-later.md`. Everything else is a push.
