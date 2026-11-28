# Bootstrap

Everything in this repo is reconciled by Argo CD, except one imperative step:
installing Argo CD itself. This page is that step, plus how to watch it and how
to reach the UI before SSO exists.

## Before you start

- The cluster is up: three Ready k3s voters (`plat-bos`, `plat-nyc`,
  `plat-home`), `kubectl --context platform-admin get nodes` works.
- The edge nodes already run the host nginx that forwards public `:80` to
  `127.0.0.1:9080` and `:443` to `127.0.0.1:9443` (PROXY protocol v2). That is
  a NixOS change, not a repo change.
- Gateway API is not installed yet; the `gateway-api-crds` Application installs
  it in wave -10.

## The one-time apply

```bash
kubectl --context platform-admin apply --server-side -k bootstrap/argocd
```

This creates, from `bootstrap/argocd`:

| Object | Why |
|---|---|
| Argo CD v3.5.2 | vendored upstream `install.yaml`, with upstream `argocd-cm`/`argocd-rbac-cm` replaced by this repo's `argocd-cm.yaml`/`argocd-rbac-cm.yaml` (the controllers exit without argocd-cm) |
| `argocd-cmd-params-cm` patch | `application.namespaces: "t-*-argo"`, `server.insecure: "true"` |
| AppProjects `platform`, `default` | `platform` is the only usable project; `default` is locked down |
| Application `root` | syncs `apps/`, which is every other Application |

Argo CD's CRDs and the Argo custom resources (Application/AppProject) are in the
same apply. On a cluster where the CRDs do not exist yet, server-side apply can
reject the custom resources with `no matches for kind "Application"`; the CRD is
established a moment later. **Run the exact same command a second time.** Two
passes are expected on the first bootstrap; `kustomize build` output is
unchanged.

After that, never `kubectl apply` platform objects again. A `git push` to `main`
is the deploy.

## Watch it come up

```bash
kubectl --context platform-admin -n argocd get pods -w
kubectl --context platform-admin -n argocd get applications -w
```

Applications sync in wave order:

| Wave | Application |
|---|---|
| -30 | `root` (creates the rest) |
| -20 | `argocd` (self-management; prune and selfHeal off) |
| -10 | `gateway-api-crds` |
| -8 | `cert-manager` |
| -7 | `traefik`, `platform-gateway` |
| -6 | `policy` |
| -5 | `cluster-issuers` |
| -4 | `openbao` |
| -3 | `external-secrets` |
| -2 | `cnpg` |
| 1 | `headscale` |
| 5 | `whoami`, `tenants` |

`whoami` is the edge smoke test: once `https://whoami.cloud.2143.me` answers
with the whoami page and a valid certificate, routing, TLS and PROXY-protocol
handling all work.

## Initial admin password

The local `admin` account exists while `admin.enabled` is `"true"` (it is
`"false"` only after the pending SSO app is enabled). Read the generated
password, never copy it into git, chat or a ticket:

```bash
kubectl --context platform-admin -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

User: `admin`.

## The UI has no public route yet

There is deliberately no listener or HTTPRoute for `argo.cloud.2143.me` in the
synced tree. Both live in `apps-pending/argocd-sso.yaml` and must not be enabled
before Pocket ID login works - otherwise the UI is public with only the admin
password in front of it.

Until then, reach it over a port-forward (argocd-server speaks plain HTTP behind
Traefik, hence `server.insecure: "true"`):

```bash
kubectl --context platform-admin -n argocd port-forward svc/argocd-server 8080:80
# http://localhost:8080
```

Enable steps: `docs/enable-later.md`.

## Tenant Applications in other namespaces

`application.namespaces: "t-*-argo"` lets Argo CD reconcile Applications that
live in a tenant's Argo namespace. The tenant AppProject must also list that
namespace in `spec.sourceNamespaces` (the tenant chart does). Reading and
creating those Applications from the Argo UI/CLI additionally needs upstream's
`examples/k8s-rbac/argocd-server-applications` ClusterRole, which is not
applied yet; the controller itself already has the permissions.

## Updating the vendored install

1. Fetch `https://raw.githubusercontent.com/argoproj/argo-cd/<tag>/manifests/install.yaml`.
2. Remove the `argocd-cm` and `argocd-rbac-cm` documents (see the file header).
3. Keep/adjust the header comment with the new tag and sha256.
4. Change `targetRevision` nowhere: it is just the file. `apps/argocd.yaml`
   deploys it with prune and selfHeal off.

## Recovery

- Argo CD wedged: re-run the bootstrap command. It is idempotent; `argocd` (the
  Application) has prune/selfHeal off, so nothing is deleted by the apply.
- `argocd-cm`/`argocd-rbac-cm` lost: the controllers crash-loop; re-run the
  bootstrap command (they are in `bootstrap/argocd/`).
- Everything else: `kubectl -n argocd get application <name> -o yaml` and read
  the conditions; the repo is the desired state.
