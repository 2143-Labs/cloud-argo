# Enabling deferred components

Some Applications need secret material or identity configuration that does not
exist yet. They live in `apps-pending/` (not synced by `root`) with manual sync
policy, and are enabled by moving the file into `apps/` and following the steps
below. Each section is written so the whole sequence can be executed and
reverted without touching the cluster by hand except where noted.

## OpenBao itself (`apps-pending/openbao.yaml`)

Held back until the unseal key exists on every node: the pods mount
`/run/openbao-seal` (hostPath, type Directory) and would sit in
`ContainerCreating` without it.

1. Owner commits `secrets/platform-openbao-unseal.age` in dotfiles; the agent deploys the
   `openbao-seal` module to all three nodes.
2. On each node `stat -c '%a %U %G %s' /run/openbao-seal/unseal-v1` prints `440 root openbao-seal 32`.
3. `git mv apps-pending/openbao.yaml apps/` and push; root syncs it at wave -4.
4. Initialise through `kubectl exec` only (`docs/openbao.md`), never through a public route.

## Argo CD SSO and the public UI route

**Files:** `apps-pending/argocd-sso.yaml` (Application), `platform/argocd-sso/`
(Gateway `argocd` for `argo.cloud.2143.me`, HTTPRoute, ServiceAccount `eso`,
SecretStore, the `openbao-ca` ConfigMap placeholder, ExternalSecret, and the
`argocd-cm` fragment).

**Why deferred:** enabling the route makes the Argo UI public. That is only
acceptable with Pocket ID login working, which needs the OpenBao-backed OIDC
client secret and the RBAC policy (`policy.default: ""`,
`g, platform-admins, role:admin`, scopes `[groups]`).

**Prerequisites**

- OpenBao unsealed and ESO healthy (the `external-secrets` Application).
- `platform/argocd/oidc` seeded in OpenBao with `clientSecret` (owner step,
  H2 of the platform plan). The KV layout is `platform/<namespace>/<name>`; the
  ExternalSecret reads `platform/data/argocd/oidc` through the OpenBao role
  `argocd`.
- Pocket ID client `cloud-argocd`: confidential, redirect URI
  `https://argo.cloud.2143.me/auth/callback`. Keep its client ID.
- `argo.cloud.2143.me` resolves (the `*.cloud.2143.me` A records cover it).

**Steps**

1. Fill the committed CA ConfigMap for the `argocd` namespace. ESO's
   `caProvider` is namespace-local, and cert-manager keeps the CA in the
   **Secret** `openbao-ca` in namespace `openbao` (keys `tls.crt`, `tls.key`,
   `ca.crt`). The public certificate is committed in
   `platform/argocd-sso/openbao-ca.yaml` as a placeholder; extract it and paste
   it in:

   ```bash
   kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d
   ```

   Replace `REPLACE_WITH_OPENBAO_CA_CRT` in
   `platform/argocd-sso/openbao-ca.yaml` with that PEM, commit and push. The
   general convention and rotation procedure are in
   `platform/external-secrets/README.md` ("How the CA reaches a namespace").
   The store fails closed until the real certificate is there.

2. Move the Application into the synced tree:

   ```bash
   git mv apps-pending/argocd-sso.yaml apps/argocd-sso.yaml
   ```

   Commit and push. The `root` Application now owns `argocd-sso`; because its
   sync policy is manual, nothing is applied yet.

3. Sync it by hand:

   ```bash
   argocd app sync argocd-sso
   ```

   Expected: the `argocd` Gateway in namespace `traefik` becomes Accepted with
   listener `argo-https`, the certificate `argo-cloud-2143-me-tls` is issued,
   and the ExternalSecret produces Secret `argocd-oidc` from
   `platform/data/argocd/oidc`.

   Gateway check:

   ```bash
   kubectl -n traefik get gateway argocd -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}'
   kubectl -n traefik get certificate
   ```

   If the listener is not Accepted because Traefik refuses a second Gateway on
   the `9443` entrypoint, fall back to adding the `argo` listener to
   `platform/gateway/gateway.yaml` (owned by `platform-gateway`) and delete
   `platform/argocd-sso/gateway.yaml` + the HTTPRoute's `namespace: traefik`
   parentRef rather than keeping two owners.

4. Merge the `argocd-cm` fragment. Copy the two entries from
   `platform/argocd-sso/argocd-cm-oidc.yaml.fragment` into the `data:` block of
   `bootstrap/argocd/argocd-cm.yaml`, with two edits:

   - `clientID`: replace `REPLACE_WITH_CLOUD_ARGOCD_CLIENT_ID` with the Pocket
     ID client ID.
   - Keep `admin.enabled: "false"` from the fragment (it replaces the existing
     `"true"`).

   The fragment is not a separate Application on purpose: `argocd-cm` has
   exactly one owner, the `argocd` Application.

   Commit and push. `argocd` syncs the ConfigMap; argocd-server reloads
   settings without a restart.

5. Verify end to end:

   ```bash
   curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://argo.cloud.2143.me
   ```

   Log in with Pocket ID. A member of `platform-admins` must land as
   `role:admin`; a user in no mapped group must see nothing.

6. Local admin is now off. Break-glass remains the `platform-admin` kubeconfig
   (port-forward + `argocd` CLI against a locally forwarded server) - the
   `argocd` Kubernetes RBAC grants in `argocd-rbac-cm` are unaffected.

**Rollback:** revert step 4 (restore `admin.enabled: "true"`, drop the
`oidc.config` block), revert step 2 (`git mv` back), let `argocd` sync, then
delete the `argocd` Gateway and Secret `argocd-oidc` if desired. The filled CA
ConfigMap is harmless to leave.

## Tenant wildcard certificate (`wildcardTLS`) and its DNS

**Files:** `charts/tenant/templates/gateway.yaml`, `tenants/<tenant>.yaml`.

**Why deferred:** `*.<tenant>.cloud.2143.me` cannot be issued with HTTP-01, so
it needs the `letsencrypt-dns01` ClusterIssuer, which is itself deferred until
the deSEC token is seeded in OpenBao. The tenant chart therefore defaults
`wildcardTLS: false` and serves only the reviewed `hostnames` list.

**Prerequisites**

- `letsencrypt-dns01` exists and is Ready (wave 2, after H2).
- A DNS record for `*.<tenant>.cloud.2143.me` pointing at `2.25.220.79` and
  `31.132.60.154`. The platform's `*.cloud.2143.me` record matches exactly one
  label, so it does not cover this name.

**Steps**

1. Add the wildcard record (deSEC, TTL 900).

2. Set `wildcardTLS: true` in `tenants/<tenant>.yaml` and merge.

   The Gateway's `cert-manager.io/cluster-issuer` annotation switches from
   `letsencrypt-http01` to `letsencrypt-dns01` for **all** of that tenant's
   listeners, because a Gateway carries one issuer annotation. Every hostname
   in `hostnames` is then also issued by DNS-01; SOLVING that is fine, the
   names resolve publicly either way.

3. Check:

   ```bash
   kubectl -n traefik get certificate t-<tenant>-wildcard
   kubectl -n traefik get gateway t-<tenant> \
     -o jsonpath='{range .status.listeners[*]}{.name}={.conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
   ```

**Rollback:** set `wildcardTLS: false`, merge; Argo prunes the Certificate and
the `t-<tenant>-wildcard-tls` Secret, and the annotation returns to HTTP-01.

## First real tenant (the canary)

**Files:** `tenants/canary.yaml` (deliberately absent from the initial sync),
`examples/canary/`.

**Why deferred:** a tenant is a reviewed change: it publishes hostnames, grants
an identity group access and allocates quota. The chart, the ApplicationSet and
`scripts/verify-tenant.sh` are in place; only the values file is missing.

**Steps**

1. Copy the example from `tenants/README.md` to `tenants/canary.yaml`. Fill
   `openbao.caBundle` with the real CA (see `docs/tenancy.md`, "OpenBao
   namespace"), or leave the placeholder to prove the store fails closed first.

2. Merge. `tenant-canary` appears in Argo, wave 5; the namespaces
   `t-canary-web` and `t-canary-argo`, the quota, policies, RBAC, AppProject,
   SecretStores and Gateway `t-canary` are created.

3. Point the canary workload at it:

   ```bash
   kubectl apply -n t-canary-argo -f examples/canary/application.yaml
   ```

4. Run the isolation proof:

   ```bash
   scripts/verify-tenant.sh canary --edge --short-host echo.canary.cloud.2143.me
   ```

   Requires the DNS record for `echo.canary.cloud.2143.me` (or
   `*.canary.cloud.2143.me`) and the `letsencrypt-http01` issuer.

**Rollback:** delete the `canary-echo` and `tenant-canary` Applications (the
latter prunes the namespaces and the Gateway), delete `tenants/canary.yaml`,
then remove the OpenBao namespace with `bao namespace delete t-canary`.

## OpenBao public route (`bao.cloud.2143.me`)

**Files:** `apps-pending/openbao-route.yaml` (Application), `platform/openbao-route/`
(Gateway `openbao` in `traefik`, HTTPRoute, TraefikService and ServersTransport
in `openbao`).

**Why deferred:** reaching the OpenBao UI/API publicly while only the root token
exists is unacceptable. OIDC login must be proven first, and the root token
revoked (`docs/openbao.md`).

**Prerequisites**

- `scripts/bao-bootstrap.sh` has run; `bao login -method=oidc -path=oidc`
  succeeds for a `platform-admins` member and lands on `platform-admin`.
- `bao.cloud.2143.me` resolves (the `*.cloud.2143.me` A records cover it).
- Traefik accepts a second Gateway on entrypoint 9443. The argocd-sso route
  makes the same assumption; if it was rejected there, apply the same fallback
  (move the listener to `platform/gateway/gateway.yaml`).

**Steps**

1. Move the Application into the synced tree:

   ```bash
   git mv apps-pending/openbao-route.yaml apps/openbao-route.yaml
   ```

   Commit and push, then `argocd app sync openbao-route` (manual policy).

2. Verify:

   ```bash
   kubectl -n traefik get gateway openbao \
     -o jsonpath='{range .status.listeners[*]}{.name}={.conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
   kubectl -n traefik get certificate bao-cloud-2143-me-tls
   curl -sS -o /dev/null -w '%{http_code}\n' https://bao.cloud.2143.me/v1/sys/health
   ```

   `/v1/sys/health` returns 200 with `"sealed":false`; `/ui/` must redirect to
   Pocket ID. Backend TLS is validated by the `ServersTransport` against the
   `openbao-ca` Secret, so a wrong CA shows up as a 502 from Traefik and a
   `ResolvedRefs`/transport error in its logs.

**Rollback:** `git mv` the file back, push, `argocd app delete openbao-route`
(or let prune remove it after the move). The Gateway and certificate are
pruned with it.

## OpenBao raft snapshots to B2

**Files:** `apps-pending/openbao-snapshots.yaml`, `platform/openbao-snapshots/`
(CronJob, ServiceAccount `openbao-snapshot`, ServiceAccount `eso`, SecretStore,
ExternalSecret).

**Why deferred:** the CronJob cannot authenticate or upload until the B2 key
exists in OpenBao and the `openbao-snapshot` role has been written by
`scripts/bao-bootstrap.sh`.

**Prerequisites**

- `platform/openbao/b2-snapshots` seeded with `AWS_ACCESS_KEY_ID` and
  `AWS_SECRET_ACCESS_KEY` (bucket `2143-labs-cloud-backups`, prefix `openbao/`).
- `scripts/bao-bootstrap.sh` has run (role `openbao-snapshot`, policy
  `openbao-snapshot`, ESO role `openbao`).
- ESO is healthy and the SecretStore `openbao` in namespace `openbao` is
  `Ready` (it reads `ca.crt` from the `openbao-ca` Secret already in that
  namespace, so no CA copy is needed here).

**Steps**

1. Check the store before enabling:

   ```bash
   kubectl -n openbao get secretstore openbao \
     -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
   ```

   `True` required; if `False`, read the reason
   (`InvalidProviderConfig` usually means the role or CA is wrong).

2. Move and sync:

   ```bash
   git mv apps-pending/openbao-snapshots.yaml apps/openbao-snapshots.yaml
   ```

   Commit, push, `argocd app sync openbao-snapshots`.

3. Run one job and verify the object:

   ```bash
   kubectl -n openbao create job --from=cronjob/openbao-snapshot openbao-snapshot-manual
   kubectl -n openbao logs job/openbao-snapshot-manual
   ```

   The log must show `s3cmd put` of a `bao_*.snapshot` object and no
   `ERROR`/`AccessDenied`. Confirm in B2 that `openbao/` contains the object.

**Rollback:** `git mv` the file back, push, delete the CronJob if it was
already applied. Snapshots already uploaded are harmless; prune manually.

## Cloud tailnet (headscale at `net.cloud.2143.me`)

**Files:** `apps-pending/headscale.yaml`, `platform/headscale/` (ConfigMap with
`config.yaml` + HuJSON policy, Deployment, Service, PVC, SecretStore,
ExternalSecret, CA ConfigMap, Gateway `headscale`, HTTPRoute).

**Why deferred:** headscale cannot start without the Pocket ID client secret,
its OIDC client does not exist yet, the CA ConfigMap is a placeholder, and the
`kube.cloud.2143.me` records are only known after the nodes join (A9).

**Prerequisites**

- Pocket ID client `cloud-headscale` (confidential), redirect URI
  `https://net.cloud.2143.me/oidc/callback`.
- `platform/headscale/oidc` seeded with `clientSecret`.
- OpenBao CA available (see below).

**Steps**

1. Fill the two placeholders:

   - `platform/headscale/configmap.yaml`: replace
     `REPLACE_WITH_CLOUD_HEADSCALE_CLIENT_ID` with the Pocket ID client ID and
     bump `2143.me/config-revision` in `platform/headscale/deployment.yaml` so
     the pod rolls.
   - `platform/headscale/openbao-ca.yaml`: replace the placeholder body with
     the public CA certificate:

     ```bash
     kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d
     ```

     Commit the PEM (public data). Rotation steps are in
     `platform/external-secrets/README.md`.

2. Move and sync:

   ```bash
   git mv apps-pending/headscale.yaml apps/headscale.yaml
   ```

   Commit, push, `argocd app sync headscale`.

3. Verify:

   ```bash
   curl -sS https://net.cloud.2143.me/health
   kubectl -n headscale get externalsecret headscale-oidc \
     -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
   ```

   `{"status":"pass"}` from `/health`, and `True` for the ExternalSecret.
   Gateway/HTTPRoute must be Accepted; the Service port carries
   `appProtocol: kubernetes.io/h2c`, which is what makes Traefik speak HTTP/2
   to the backend for tailscale clients.

4. Join the first admin device (optional at this stage): `tailscale up
   --login-server https://net.cloud.2143.me`, complete Pocket ID, confirm the
   node appears in `headscale nodes list`. The cloud nodes join in A9, which
   also fills `extra_records` (both `kube.cloud.2143.me` A values) and adds
   `tag:kube-api` to them.

5. Tenant admission: add the tenant's Pocket ID group to
   `oidc.allowed_groups` and its email to `group:tenant-<tenant>` in
   `policy.hujson`, then bump the config revision. The ACL already limits that
   group to `tag:kube-api:6443`.

**Rollback:** `git mv` the file back, push, delete the `headscale` Gateway and
the namespace if desired. The PVC keeps sqlite; node registrations are lost only
if the PVC is deleted.
