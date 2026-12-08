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
| -10, -9 | `gateway-api-crds`, `traefik-crds` |
| -8 | `cert-manager` |
| -7 | `traefik`, `platform-gateway` |
| -6 | `policy`, `platform-rbac` |
| -5 | `cluster-issuers` |
| -4 | `openbao` |
| -3 | `external-secrets` |
| -2, -1 | `cnpg`, `cnpg-barman-plugin` |
| 0 | `argocd-sso`, `openbao-route` |
| 1 | `desec-webhook`, `headscale`, `openbao-snapshots` |
| 2 | `cluster-issuers-dns01` |
| 5 | `whoami`, `tenants` |

On a cluster rebuilt from scratch, the secret-dependent Applications (waves 0
to 2, and the tenants' SecretStores) stay Degraded until OpenBao is initialised
and seeded ([openbao.md](openbao.md)). That is expected; they recover on their
own once their ExternalSecrets resolve.

`whoami` is the edge smoke test: once `https://whoami.cloud.2143.me` answers
with the whoami page and a valid certificate, routing, TLS and PROXY-protocol
handling all work.

## Initial admin password

`argocd-cm` sets `admin.enabled: "false"`: login is Pocket ID only
(`argo.cloud.2143.me`, group `platform-admins` → `role:admin`). On a fresh
bootstrap, before SSO works, the generated password below is useless until
`admin.enabled` is set back to `"true"` temporarily. Read it, never copy it
into git, chat or a ticket:

```bash
kubectl --context platform-admin -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

User: `admin`.

After the first Pocket ID login works, delete the secret — the password is only
for the window before SSO exists:

```bash
kubectl --context platform-admin -n argocd delete secret argocd-initial-admin-secret
```

The old initial password stays valid in `argocd-secret` (`admin.password`,
`admin.passwordMtime`) until it is replaced; rotate it with a new bcrypt hash
whenever `admin.enabled` is turned back on. Break-glass when SSO is broken is
the `platform-admin` kubeconfig and the port-forward below, not this password.

## Reaching the UI

The UI is public at `https://argo.cloud.2143.me` behind Pocket ID
(`apps/argocd-sso.yaml`). When SSO is broken, use a port-forward with the
`platform-admin` kubeconfig instead (argocd-server speaks plain HTTP behind
Traefik, hence `server.insecure: "true"`):

```bash
kubectl --context platform-admin -n argocd port-forward svc/argocd-server 8080:80
# http://localhost:8080
```

How SSO was enabled, and its rollback: `docs/enable-later.md`.

## Tenant Applications in other namespaces

`application.namespaces: "t-*-argo"` lets Argo CD reconcile Applications that
live in a tenant's Argo namespace. The tenant AppProject must also list that
namespace in `spec.sourceNamespaces` (the tenant chart does). Reading and
creating those Applications from the Argo UI/CLI additionally needs upstream's
`examples/k8s-rbac/argocd-server-applications` ClusterRole, which is not
applied yet; the controller itself already has the permissions.

## GitHub push webhooks

Two org-level hooks on `2143-Labs` (push only, JSON) tell Argo CD about a push
right away, for cloud-argo and every `tenant-*` repo, including future ones:

- `719547399`: `https://argo.cloud.2143.me/api/webhook` goes to argocd-server
  and refreshes the Applications that track the pushed repo.
- `719547402`: `https://argo.cloud.2143.me/api/webhook/applicationset` goes to
  the ApplicationSet controller. `platform/argocd-sso/httproute.yaml` rewrites
  it to `/api/webhook` on port 7000, the only path the controller serves.

Without them nothing breaks: Argo CD still polls, about every 3 minutes.

**Secret.** The HMAC secret is in OpenBao `platform/argocd/webhook-github`, key
`secret`. `platform/argocd-sso/webhook-externalsecret.yaml` merges it into
`argocd-secret` key `webhook.github.secret`. argocd-server reloads it within
seconds; the ApplicationSet controller reads it only at startup.

**Check** (both need the `admin:org_hook` gh scope:
`gh auth refresh -h github.com -s admin:org_hook`):

```bash
gh api orgs/2143-Labs/hooks --jq '.[] | [.id, .config.url] | @tsv'
gh api orgs/2143-Labs/hooks/<id>/deliveries --jq '.[0] | [.event, .status_code] | @tsv'
# expect: push	200
```

**Rotate** (OpenBao needs a platform-admin login against
`BAO_ADDR=https://bao.cloud.2143.me`):

1. Write a new value, as in the original setup: `openssl rand -hex 32` into a
   file as `{"secret": "<value>"}`, then
   `bao kv put -mount=platform argocd/webhook-github @file`.
2. `kubectl --context platform-admin -n argocd annotate externalsecret argocd-webhook-github force-sync=$(date +%s) --overwrite`
3. `kubectl --context platform-admin -n argocd delete pod -l app.kubernetes.io/name=argocd-applicationset-controller`
4. For each hook: `gh api -X PATCH orgs/2143-Labs/hooks/<id>/config -f "config[secret]=<new>"`.
5. Delete the file from step 1 (`rm -rf` its `mktemp -d` directory). `/tmp` on
   office is on disk, not tmpfs, so it survives until removed.

Between steps 1 and 4 deliveries fail the signature check (`400`, "HMAC
verification failed"); polling covers that gap.

**Disable:** `gh api -X DELETE orgs/2143-Labs/hooks/<id>` for each hook. Argo CD
goes back to polling.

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
