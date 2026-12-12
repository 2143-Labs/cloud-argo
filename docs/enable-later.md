# Enabling deferred components

These Applications needed secret material or identity configuration that did
not exist at bootstrap. They used to wait in `apps-pending/` (not synced by
`root`) and were enabled by moving the file into `apps/`.

**As of 2026-11-29 every component below is enabled, and `apps-pending/` no
longer exists.** This page is kept as the record of how each one came up. It
is also the checklist for a rebuild from scratch, and each section's checks
and rollback still apply. On a rebuild the files are already in `apps/`, so
skip the `git mv` steps: each Application stays Degraded until its
prerequisite exists, then recovers. To disable a component now, remove its
file from `apps/`; prune deletes its objects, so read its Rollback first.

The current layout is in `docs/cluster.md`; tenant procedures are in
`docs/tenancy.md`.

## OpenBao itself (`apps/openbao.yaml`)

Held back until the unseal key exists on every node: the pods mount
`/run/openbao-seal` (hostPath, type Directory) and would sit in
`ContainerCreating` without it.

1. Owner commits `secrets/platform-openbao-unseal.age` in dotfiles; the agent deploys the
   `openbao-seal` module to all three nodes.
2. On each node `stat -c '%a %U %G %s' /run/openbao-seal/unseal-v1` prints `440 root openbao-seal 32`.
3. `git mv apps-pending/openbao.yaml apps/` and push; root syncs it at wave -4.
4. Initialise through `kubectl exec` only (`docs/openbao.md`), never through a public route.

## Argo CD SSO and the public UI route

**Files:** `apps/argocd-sso.yaml` (Application), `platform/argocd-sso/`
(Gateway `argocd` for `argo.cloud.2143.me`, HTTPRoute, ServiceAccount `eso`,
SecretStore, the `openbao-ca` ConfigMap, ExternalSecret, and the `argocd-cm`
fragment).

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
- Pocket ID client `cloud-argocd`
  (`b3a1409e-f402-4de7-8f9a-2afd73b5c491`): confidential, redirect URI
  `https://argo.cloud.2143.me/auth/callback`.
- `argo.cloud.2143.me` resolves (the zone's `*` record covers it).

**Already done (2026-11-28), no placeholder left:**

- `platform/argocd-sso/openbao-ca.yaml` holds the real OpenBao CA
  (`CN=openbao-ca`, valid to 2036-11-25), copied from the Secret `openbao-ca`
  in namespace `openbao`. The convention and rotation order are in
  `platform/external-secrets/README.md` ("How the CA reaches a namespace");
  the store fails closed if the PEM ever stops matching.
- The `oidc.config` with the `clientID` above lives in
  `bootstrap/argocd/argocd-cm.yaml` (merged 2026-11-29, `admin.enabled:
  "false"`). The client *secret* never appears in git: it comes from OpenBao
  through Secret `argocd-oidc`, which must carry the label
  `app.kubernetes.io/part-of: argocd` (set by the ExternalSecret template) or
  Argo CD cannot resolve `$argocd-oidc:clientSecret`.

**Steps**

1. Move the Application into the synced tree:

   ```bash
   git mv apps-pending/argocd-sso.yaml apps/argocd-sso.yaml
   ```

   Commit and push. The `root` Application now owns `argocd-sso`; because its
   sync policy is manual, nothing is applied yet.

2. Sync it by hand:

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

3. `argocd-cm` carries `oidc.config` and `admin.enabled: "false"` (done
   2026-11-29 in the same change as step 1, so the UI was never public with
   only the local admin login). It stays in `bootstrap/argocd/`: `argocd-cm`
   has exactly one owner, the `argocd` Application.

   Commit and push. `argocd` syncs the ConfigMap; argocd-server reloads
   settings without a restart.

4. Verify end to end:

   ```bash
   curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://argo.cloud.2143.me
   ```

   Log in with Pocket ID. A member of `platform-admins` must land as
   `role:admin`; a user in no mapped group must see nothing.

5. Local admin is now off. Break-glass remains the `platform-admin` kubeconfig
   (port-forward + `argocd` CLI against a locally forwarded server) - the
   `argocd` Kubernetes RBAC grants in `argocd-rbac-cm` are unaffected.

**Rollback:** revert step 3 (restore `admin.enabled: "true"`, drop the
`oidc.config` block), revert step 1 (`git mv` back), let `argocd` sync, then
delete the `argocd` Gateway and Secret `argocd-oidc` if desired. The filled CA
ConfigMap is harmless to leave.

## deSEC DNS-01 webhook and the DNS-01 ClusterIssuers

**Files:** `apps/desec-webhook.yaml` (Application, two sources),
`platform/desec-webhook-secrets/` (ServiceAccount `eso`, ConfigMap
`openbao-ca`, SecretStore `openbao`, ExternalSecret `desec-io-dns`),
`apps/cluster-issuers-dns01.yaml` (Application),
`platform/cluster-issuers-dns01/issuer.yaml` (both ClusterIssuers).

**Why deferred:** the webhook cannot solve anything without the deSEC API
token, which lives in OpenBao at `platform/cert-manager/desec` (property
`token`). Until that entry exists the ExternalSecret does not produce Secret
`desec-io-dns`, and every DNS-01 challenge fails.

**Prerequisites**

- OpenBao unsealed and `scripts/bao-bootstrap.sh` run. It creates the
  Kubernetes-auth role `cert-manager` bound to ServiceAccount `eso` in
  namespace `cert-manager`, which may read `platform/data/cert-manager/*` only.
- `platform/cert-manager/desec` seeded with `token`: a deSEC API token whose
  default policy is no-write, plus one TXT write policy per
  `_acme-challenge.<name>.acme` — the CNAME target in the parent zone, created
  by the `cloud-tenants` reconciler from the tenant files ([dns.md](dns.md)).
  Seed it with
  `scripts/bao-seed-platform.sh desec` (header shows how to run it in the
  pod): it reads with echo off and stores without the trailing newline that
  `bao kv put token=-` would keep.

- cert-manager Synced/Healthy. The webhook chart creates its own APIService,
  a selfsigned Issuer and two Certificates in namespace `cert-manager`.
- The OpenBao CA is already committed for this namespace
  (`platform/desec-webhook-secrets/openbao-ca.yaml`), so the SecretStore has
  its trust root from the first sync.

**Order matters.** The webhook is wave 1 and the ClusterIssuers are wave 2. An
issuer whose webhook group has no APIService yet reports a solver/webhook
error and re-queues forever, so enable them in the order below.

**Steps**

1. Check the token is readable through the mount before enabling:

   ```bash
   bao kv get platform/cert-manager/desec -field=token | wc -c   # non-zero
   ```

2. Enable the webhook:

   ```bash
   git mv apps-pending/desec-webhook.yaml apps/desec-webhook.yaml
   ```

   Commit, push; root creates the Application and it syncs automatically.
   Expected: Deployment `desec-webhook` Ready on a cloud node
   (`nodeSelector 2143.me/site: cloud`), APIService `v1alpha1.acme.2143.me`
   `Available=True`, Secret `desec-io-dns` with key `token`, SecretStore
   `openbao` `Ready=True`.

   ```bash
   kubectl -n cert-manager get deploy desec-webhook -o wide
   kubectl get apiservice v1alpha1.acme.2143.me \
     -o jsonpath='{.status.conditions[?(@.type=="Available")].status}{"\n"}'
   kubectl -n cert-manager get secretstore openbao
   kubectl -n cert-manager get externalsecret desec-io-dns
   kubectl -n cert-manager get secret desec-io-dns -o jsonpath='{.data.token}' | wc -c
   ```

   The image is pinned to the chart commit
   (`ghcr.io/2143-labs/cert-manager-webhook-desec:ff6b88c...`), never `latest`,
   so a `ImagePullBackOff` means that digest was not published, not that a tag
   moved.

3. Enable the issuers:

   ```bash
   git mv apps-pending/cluster-issuers-dns01.yaml apps/cluster-issuers-dns01.yaml
   ```

   Commit, push; the Application syncs automatically. Both
   `letsencrypt-dns01` and `letsencrypt-staging-dns01` must report
   `Ready=True`:

   ```bash
   kubectl get clusterissuer letsencrypt-dns01 letsencrypt-staging-dns01
   ```

4. Verify with a staging wildcard Certificate. `*.cloud.2143.me` is the exact
   name a tenant requests with `wildcardTLS: true`; staging keeps a failed
   attempt out of the production rate limit. It is created in `traefik` under a
   name no tenant uses, and removed again in this step:

   ```bash
   kubectl -n traefik apply -f - <<'EOF'
   apiVersion: cert-manager.io/v1
   kind: Certificate
   metadata:
     name: dns01-smoke
     namespace: traefik
   spec:
     secretName: dns01-smoke-tls
     dnsNames: ["*.cloud.2143.me"]
     issuerRef:
       name: letsencrypt-staging-dns01
       kind: ClusterIssuer
   EOF
   kubectl -n traefik wait --for=condition=Ready certificate/dns01-smoke --timeout=300s
   ```

   Ready proves the webhook created the `_acme-challenge` TXT record and the
   CA saw it. If it does not become Ready, read the Challenge and the webhook
   log - a 401 from deSEC means a bad or under-scoped token, a 404 means the
   zone in the selector differs from the zone deSEC serves:

   ```bash
   kubectl -n traefik get challenges
   kubectl -n cert-manager logs deploy/desec-webhook --tail=80
   ```

   Then remove the probe:

   ```bash
   kubectl -n traefik delete certificate dns01-smoke
   kubectl -n traefik delete secret dns01-smoke-tls
   ```

5. A tenant may now switch to DNS-01 (next section). Nothing else uses these
   issuers: `letsencrypt-http01` stays the default for concrete hostnames.

**Rollback:** `git mv` both files back, push, and `argocd app delete
cluster-issuers-dns01` then `argocd app delete desec-webhook` (or let prune
remove them after the move). The webhook's APIService, its selfsigned CA
Certificates and Secret `desec-io-dns` go with it; the token in OpenBao is
untouched.

## Tenant wildcard certificate (`wildcardTLS`) and its DNS

**Files:** `charts/tenant/templates/gateway.yaml`, `tenants/<tenant>.yaml`.

**Why deferred:** `*.<tenant>.cloud.2143.me` cannot be issued with HTTP-01, so
it needs the `letsencrypt-dns01` ClusterIssuer, which is itself deferred until
the deSEC token and webhook are enabled (previous section). The tenant chart
therefore defaults `wildcardTLS: false` and serves only the reviewed
`hostnames` list.

**Prerequisites**

- `letsencrypt-dns01` exists and is Ready (wave 2, previous section).
- The OpenBao CA in `charts/tenant/values.yaml` (`openbao.caBundle`) is already
  the real certificate, so a tenant file needs nothing for the SecretStores to
  trust OpenBao.
- A zone record of the tenant's own. Both it and the challenge CNAME are
  generated from the Gateway, so nothing is typed into deSEC ([dns.md](dns.md)).
  The explicit `*.<tenant>` record matters because during every issuance the
  challenge TXT makes `<tenant>.cloud.2143.me` an existing name, and the
  platform `*` then stops answering below it.
- A TXT write policy on the cert-manager token for
  `_acme-challenge.<tenant>.acme`, created by the `cloud-tenants` reconciler.

**Steps**

1. Set `wildcardTLS: true` in `tenants/<tenant>.yaml` and merge.

   The zone generator adds `*.<tenant>.cloud` and `_acme-challenge.<tenant>.cloud`
   within a cycle, and the `cloud-tenants` reconciler adds the `.acme` TXT policy
   in its next window (docs/tenancy.md, onboarding step 3; [dns.md](dns.md)).

   The Gateway's `cert-manager.io/cluster-issuer` annotation switches from
   `letsencrypt-http01` to `letsencrypt-dns01` for **all** of that tenant's
   listeners, because a Gateway carries one issuer annotation. Every hostname
   in `hostnames` is then also issued by DNS-01; SOLVING that is fine, the
   names resolve publicly either way.

2. Check:

   ```bash
   kubectl -n traefik get certificate t-<tenant>-wildcard-tls
   kubectl -n traefik get gateway t-<tenant> \
     -o jsonpath='{range .status.listeners[*]}{.name}={.conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
   ```

The gateway-shim creates that Certificate from the wildcard listener; the
chart declares none (two Certificates for one Secret re-issue against each
other).

**Rollback:** set `wildcardTLS: false` and merge. The listener goes, the shim's
Certificate goes with it, and the annotation returns to HTTP-01. The zone
generator drops the tenant's names on its next cycle; the only thing left to
remove by hand is the `.acme` token policy.

## First real tenant (the canary)

**Files:** `tenants/canary.yaml` (deliberately absent from the initial sync),
`examples/canary/`.

**Why deferred:** a tenant is a reviewed change: it publishes hostnames, grants
an identity group access and allocates quota. The chart, the ApplicationSet and
`scripts/verify-tenant.sh` are in place; only the values file is missing.

**Steps**

1. Copy the example from `tenants/README.md` to `tenants/canary.yaml`. Do not
   set `openbao.caBundle`: the chart's `values.yaml` already holds the real
   OpenBao CA and Helm merges it into every tenant file (see `docs/tenancy.md`,
   "OpenBao namespace"). Change that one shared value only when the CA itself is
   replaced.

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

**Rollback:** the offboarding procedure in `docs/tenancy.md`.

## OpenBao public route (`bao.cloud.2143.me`)

**Files:** `apps/openbao-route.yaml` (Application), `platform/openbao-route/`
(Gateway `openbao` in `traefik`, HTTPRoute, TraefikService and ServersTransport
in `openbao`).

**Why deferred:** reaching the OpenBao UI/API publicly while only the root token
exists is unacceptable. OIDC login must be proven first, and the root token
revoked (`docs/openbao.md`).

**Prerequisites**

- `scripts/bao-bootstrap.sh` has run; `bao login -method=oidc -path=oidc`
  succeeds for a `platform-admins` member and lands on `platform-admin`.
- `bao.cloud.2143.me` resolves (the zone's `*` record covers it).
- Traefik accepts a second Gateway on entrypoint 9443. The argocd-sso route
  makes the same assumption; if it was rejected there, apply the same fallback
  (move the listener to `platform/gateway/gateway.yaml`).

**Steps**

1. Move the Application into the synced tree:

   ```bash
   git mv apps-pending/openbao-route.yaml apps/openbao-route.yaml
   ```

   Set `syncPolicy.automated` (prune, selfHeal) like the other platform
   Applications, then commit and push; root syncs it.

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

**Files:** `apps/openbao-snapshots.yaml`, `platform/openbao-snapshots/`
(CronJob, ServiceAccount `openbao-snapshot`, ServiceAccount `eso`, SecretStore,
ExternalSecret).

**Why deferred:** the CronJob cannot authenticate or upload until the B2 key
exists in OpenBao and the `openbao-snapshot` role has been written by
`scripts/bao-bootstrap.sh`.

**Prerequisites**

- `platform/openbao/b2-snapshots` seeded with `AWS_ACCESS_KEY_ID` and
  `AWS_SECRET_ACCESS_KEY` (bucket `2143-labs-public-argo`, prefix `openbao/`).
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

   Commit, push; the Application syncs automatically.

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

**Files:** `apps/headscale.yaml`, `platform/headscale/` (ConfigMap with
`config.yaml` + HuJSON policy, Deployment, Service, PVC, SecretStore,
ExternalSecret, CA ConfigMap, Gateway `headscale`, HTTPRoute).

**Why deferred:** headscale cannot start without the Pocket ID client secret,
and the `kube.cloud.2143.me` records are only known after the nodes join (A9).
The two values it does need from git are filled already: the public client ID
in `platform/headscale/configmap.yaml` and the OpenBao CA in
`platform/headscale/openbao-ca.yaml`.

**Prerequisites**

- Pocket ID client `cloud-headscale`
  (`9e53309a-0389-494d-a8e1-f0cbc1e6801e`, already in the ConfigMap):
  confidential, redirect URI `https://net.cloud.2143.me/oidc/callback`.
- `platform/headscale/oidc` seeded with `clientSecret`.
- OpenBao CA already committed for this namespace (valid to 2036-11-25;
  rotation steps in `platform/external-secrets/README.md`).

**Steps**

1. Move and sync:

   ```bash
   git mv apps-pending/headscale.yaml apps/headscale.yaml
   ```

   Commit, push; the Application syncs automatically.

2. Verify:

   ```bash
   curl -sS https://net.cloud.2143.me/health
   kubectl -n headscale get externalsecret headscale-oidc \
     -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
   ```

   `{"status":"pass"}` from `/health`, and `True` for the ExternalSecret.
   Gateway/HTTPRoute must be Accepted. The Service port has no `appProtocol`
   on purpose: tailscale clients upgrade `POST /ts2021` over HTTP/1.1, which an
   h2c backend cannot carry.

3. Join the first admin device (optional at this stage): `tailscale up
   --login-server https://net.cloud.2143.me`, complete Pocket ID, confirm the
   node appears in `headscale nodes list`. The cloud nodes join in A9, which
   also fills `extra_records` (both `kube.cloud.2143.me` A values) and adds
   `tag:kube-api` to them.

4. Tenant admission needs no change here: `oidc.allowed_groups` names the
   shared Pocket ID group `tenant-members`, which the home cloud-tenants
   reconciler keeps equal to the union of the tenant groups.
   The ACL lets every personal device reach `tag:kube-api` on 6443 and 30901,
   so members need no per-person change.

**Rollback:** `git mv` the file back, push, delete the `headscale` Gateway and
the namespace if desired. The PVC keeps sqlite; node registrations are lost only
if the PVC is deleted.

## Kubernetes API server OIDC (`cloud-kube`)

**Files:** none in this repo. The API server's structured authentication
config lives in dotfiles `nixos/platform/apiserver-oidc.nix` (enabled
2026-11-29; claims `preferred_username` and `groups`, both prefixed `oidc:`).
The kubeconfig friends use is `docs/kubeconfig.yaml` (docs/tenancy.md, "Adding or removing a member").

**Why deferred:** the API server cannot be restarted into OIDC mode until the
cluster is up, its serving certificates are issued, and the headscale route
that publishes `kube.cloud.2143.me` exists. A wrong `--oidc-*` flag set makes
every kubectl client fall back to client certificates, which is only noticed by
the humans who stopped using them.

**Pocket ID client**

|Client|ID|Notes|
|---|---|---|
|`cloud-kube`|`098b557c-c4f5-4c7d-89af-cf97ef653114`|Public client (PKCE, redirect `http://localhost:8000`) used by kubelogin on every kubeconfig; it is the API server's audience. No client secret is involved.|
