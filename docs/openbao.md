# OpenBao on the platform cluster

OpenBao is the platform's secret store: three raft voters (one per node,
`plat-home` included), internal TLS from cert-manager, static auto-unseal from a
file on each node, and a public endpoint (`bao.cloud.2143.me`) behind OIDC.
External Secrets reads from it; people log in through Pocket ID.

| Piece | Where |
|---|---|
| Application | `apps/openbao.yaml` (chart 0.30.8, image `quay.io/openbao/openbao:2.6.2`) |
| Values | `platform/openbao/values.yaml` |
| Namespace | `platform/openbao/namespace/namespace.yaml` (label `2143.me/home-allowed=true`) |
| Public route | `apps/openbao-route.yaml`, `platform/openbao-route/` |
| Bootstrap script | `scripts/bao-bootstrap.sh` |
| Tenant script | `charts/tenant/files/bao-tenant.sh` |
| Snapshot CronJob | `apps/openbao-snapshots.yaml`, `platform/openbao-snapshots/` |
| Seed script | `scripts/bao-seed-platform.sh` |
| ESO contract | `platform/external-secrets/README.md` |

## Certificates

`selfsigned` ClusterIssuer (platform/cluster-issuers) → CA `openbao-ca`
(`duration: 87600h`, `privateKey.rotationPolicy: Never`) → namespaced Issuer
`openbao-ca` → `openbao-server` (1 year, ECDSA P-256). The server certificate's
SANs cover the active/standby/headless services, each pod's
`*.openbao-internal.openbao.svc` name for raft, `localhost` and 127.0.0.1.

- Raft peers verify each other with `leader_ca_cert_file = /openbao/tls/ca.crt`.
- The public route trusts the same CA via a Traefik `ServersTransport`
  (`rootCAs: [{secret: openbao-ca}]`); see `platform/openbao-route/route.yaml`
  for why BackendTLSPolicy is not used (Traefik v3.8 supports ConfigMap and
  ClusterTrustBundle only).
- ESO stores in other namespaces need the CA as a ConfigMap because a
  namespaced store cannot reference a Secret in `openbao`. That is public data;
  see `platform/external-secrets/README.md` for the mechanics and rotation.
- No `openbao-ca` ConfigMap is created in namespace `openbao` itself, because
  nothing there needs one: its own stores read `ca.crt` from the Secret. A
  Gateway API `BackendTLSPolicy` on the public route *would* require that
  ConfigMap (its `caCertificateRefs` must resolve in the Service's namespace and
  Traefik accepts only ConfigMap/ClusterTrustBundle), which is why the route
  uses a Traefik `ServersTransport` instead.

`tls_auto_reload = true` makes the listener pick up renewed cert files without a
restart.

## Initialisation (owner, once)

Never over a public route: run inside a server pod. With the static seal there
are **no unseal keys**; `operator init` asks for recovery shares instead.

```sh
kubectl -n openbao exec -it openbao-0 -- \
  env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt \
  bao operator init -recovery-shares=5 -recovery-threshold=3
```

The output contains the recovery shares and the initial root token. Store them
offline (password manager, not the cluster). The server unseals itself on every
start because the seal key is already mounted.

Then, with the root token in `BAO_TOKEN`:

```sh
kubectl -n openbao cp scripts/bao-bootstrap.sh openbao-0:/tmp/bao-bootstrap.sh
kubectl -n openbao exec -it openbao-0 -- \
  env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt sh /tmp/bao-bootstrap.sh
```

The script enables audit-to-stdout, kubernetes auth (in-cluster config), KV v2
`platform/`, OIDC (Pocket ID), the platform policies and the per-namespace
Kubernetes-auth roles, and prints the paths that still need seeding. It is
idempotent. Afterwards log in once through OIDC to confirm the group mapping,
then revoke the root token:

```sh
bao login -method=oidc -path=oidc
bao token revoke -self   # with the root token, not the OIDC token
```

### What must be seeded

Names and keys only; values never enter git. Seed or rotate them with
`scripts/bao-seed-platform.sh` (all, or name entries: `desec argocd headscale
livekit`); it prompts with echo off and stores values without the
trailing newline a hand-typed `bao kv put key=-` would keep.

| Path (KV v2, under `platform/`) | Keys | Used by |
|---|---|---|
| `platform/cert-manager/desec` | `token` | deSEC DNS-01 ClusterIssuer (wave 2) |
| `platform/argocd/oidc` | `clientSecret` | Argo CD SSO (`apps/argocd-sso.yaml`) |
| `platform/headscale/oidc` | `clientSecret` | headscale OIDC (`apps/headscale.yaml`) |
| `platform/openbao/b2-snapshots` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | hourly raft snapshots; written by `scripts/tofu-b2.sh` (tofu/b2) |
| `platform/cnpg-system/b2` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | CNPG/Barman object store; written by `scripts/tofu-b2.sh` (tofu/b2) |
| `platform/mongo/b2` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | PBM backups; written by `scripts/tofu-b2.sh` (tofu/b2) |
| `platform/livekit/{bos-1,nyc-1,dc-1}` | `apiSecret` | the three Fluxer voice servers (`apps/livekit.yaml`, `docs/voice.md`) |
| `platform/livekit/voice-rotate` | `adminApiKey`, `botToken` | `scripts/voice-rotate.py`, through Secret `livekit/voice-rotate` (`apps/livekit.yaml`) |

Naming convention: `platform/<namespace>/<name>`. The OIDC client secret for
`cloud-openbao` is *not* stored here; it is written straight into
`auth/oidc/config` by the bootstrap script.

## B2 keys (tofu/b2)

Every B2 application key the platform uses is created by OpenTofu
(`tofu/b2/main.tf`, `local.consumers`). Each key is restricted to bucket
`2143-labs-public-argo` and its consumer's prefix, and tofu writes it straight
to `platform/<ns>/b2` (or `b2-*`) with the keys `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY`. Nobody copies a key by hand.

| Consumer | B2 prefix | Platform OpenBao path |
|---|---|---|
| `mongo` (PBM) | `mongo` | `platform/mongo/b2` |
| `openbao` (raft snapshots) | `openbao/` | `platform/openbao/b2-snapshots` |
| `cnpg` (Barman) | `cnpg/platform/` | `platform/cnpg-system/b2` |
| `etcd` (k3s etcd snapshots) | `etcd` | `platform/kube-system/b2-etcd` (copied into dotfiles `secrets/platform-etcd-s3.env.age`, not an ExternalSecret) |
| `cnpg_sunspot` (tenant sunspot's Postgres) | `cnpg/sunspot/` | `platform/cnpg-system/b2-sunspot`, and the copy the tenant reads, `t-sunspot/kv/db-backup` (adds `REGION`) |

`scripts/tofu-b2.sh` reads every credential for the one command and writes none
to disk. The B2 key-manager key, the state passphrase and the state backend
(home SeaweedFS, shared with edge-tofu) come from tailnet OpenBao
(`consumers/cloud-argo/tofu-b2/*`, `consumers/edge/s3`). Platform OpenBao is
reached with a 15-minute token from Kubernetes role `tofu-b2` (ServiceAccount
`openbao/tofu-b2`, policy `tofu-b2`: only `platform/*/b2`, `platform/*/b2-*` and
each tenant copy by its full path, today `t-sunspot/kv/db-backup`).

**Prerequisites:** a tailnet OpenBao session on arch
(`ssh -t arch bao login -method=oidc`) and `kubectl --context platform-admin`.

**Run:**

```sh
scripts/tofu-b2.sh init
scripts/tofu-b2.sh plan
scripts/tofu-b2.sh apply
```

**Add a consumer:**

1. Add one `local.consumers` entry in `tofu/b2/main.tf` (key name, prefix,
   OpenBao path under `platform/`, ending in `b2` or `b2-<name>`).
2. Add an ExternalSecret reading `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`
   from that path.
3. Apply.

For a tenant database, also add a `vault_kv_secret_v2` like `tenant_db_backup`,
which writes the key into the tenant's own namespace. Before applying, add the
tenant's `t-<t>/kv/data/<name>` and `t-<t>/kv/metadata/<name>` paths to policy
`tofu-b2`, both in `scripts/bao-bootstrap.sh` and on the live platform OpenBao
(`bao policy write tofu-b2 -` as a platform admin; it replaces the whole policy).

**Rotate:**

1. `scripts/tofu-b2.sh apply -replace='b2_application_key.consumer["<name>"]'`
   (the old key is deleted, the new one written to OpenBao).
2. Force-sync the consumer's ExternalSecret:
   `kubectl -n <ns> annotate externalsecret <name> force-sync=$(date +%s) --overwrite`.
3. For etcd: re-encrypt dotfiles secrets/platform-etcd-s3.env.age from that path (dotfiles PR) and merge; fleet-deploy restarts k3s one voter at a time.

**Break-glass** (the key-manager key is lost or leaked):

1. Log in to the B2 web console as the account owner.
2. Generate a new master application key (Account → Application Keys). This
   invalidates only the previous master key; standard keys keep working.
3. Mint a new key manager (the web UI cannot grant `writeKeys`):
   `B2_APPLICATION_KEY_ID=<master id> B2_APPLICATION_KEY=<master key> backblaze-b2 key create tofu-b2-key-manager listKeys,writeKeys,deleteKeys,listBuckets`
   (`nix shell nixpkgs#backblaze-b2`; it prints `<keyId> <applicationKey>`).
4. Store the two values at tailnet `consumers/cloud-argo/tofu-b2/b2-admin`
   (`key_id`, `application_key`).
5. Delete the old manager: `backblaze-b2 key delete <old id>`.

**Never** put a B2 key in OpenBao by hand, and never run
`scripts/bao-bootstrap.sh` against the live server.

## Auto-unseal proof

```sh
kubectl -n openbao delete pod openbao-1
kubectl -n openbao wait --for=condition=Ready pod/openbao-1 --timeout=300s
kubectl -n openbao exec openbao-1 -- \
  env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt bao status   # Sealed false
```

The seal key never appears in a Kubernetes Secret: check with
`kubectl get secrets -A -o json | jq -r '.items[].data|keys[]' | grep -i seal`
(no output).

The file comes from agenix (`platform-openbao-unseal.age` in the dotfiles repo,
path `/run/openbao-seal/unseal-v1`, `root:openbao-seal` 0440, GID 64100). The
namespace opts into the home node with `2143.me/home-allowed=true`, and the
StatefulSet tolerates the `2143.me/home` taint.

## Seal-key rotation (`previous_key`)

Rotation is n-1 → n, one rollout:

1. Create a new 32-byte key and add it to agenix on all three nodes as
   `/run/openbao-seal/unseal-v2` (dotfiles change, `deploy_host` each node).
2. In `platform/openbao/values.yaml`, keep the old pair and add the new one:

   ```hcl
   seal "static" {
     current_key_id  = "seal-v2"
     current_key     = "file:///openbao/seal/unseal-v2"
     previous_key_id = "seal-v1"
     previous_key    = "file:///openbao/seal/unseal-v1"
   }
   ```

3. Roll the StatefulSet one pod at a time (Argo sync does this with
   `updateStrategyType: RollingUpdate`). Raft keeps quorum throughout.
4. Once all three pods run with the new key, remove `previous_key*` and the old
   file. Never remove the old key before every voter has rewritten its keyring
   under the new one.

A lost/mismatched seal key is unrecoverable from the cluster: the recovery
shares do not unseal a static seal; they only authorise recovery operations on a
running cluster. Keep offline copies of the current key.

## Snapshot restore drill (outline)

Snapshots go to Backblaze B2 hourly at :15 (30-day retention) from
`apps/openbao-snapshots.yaml`.

1. Fetch one object from `s3://2143-labs-public-argo/openbao/` and verify the
   name matches the expected `bao_<date>-<time>.snapshot`.
2. In a scratch environment, not on the live cluster, start an OpenBao server
   with the same seal key (or `-dev` with a temporary seal) and run
   `bao operator raft snapshot restore -force <file>`.
3. Confirm the restored data: `bao secrets list`, `bao kv list platform/` and a
   read of one known path.
4. Destroy the scratch server. Record the drill date and the snapshot name in
   the operations log. Never restore over the live cluster as a rehearsal.

A real restore on the cluster: stop k3s/OpenBao on all but one voter, restore on
that voter, then let the other two rejoin (they refuse to run if they hold newer
state; wipe their raft data after the restore point is confirmed).

## Tenants (OpenBao namespaces)

`charts/tenant/files/bao-tenant.sh <tenant> <group>` creates `t-<tenant>` with KV `kv/`,
kubernetes auth (role `eso` bound to SA `eso` in `t-<tenant>-*`) and OIDC (role
`tenant` bound to the Pocket ID group, `tenant-<tenant>-admin` by default,
policy `tenant-admin`). It is idempotent. The tenant chart runs it at the start
of every sync as the Sync hook Job `openbao/bao-tenant-<tenant>` (wave -1)
(`charts/tenant/templates/openbao-job.yaml`), logged in as ServiceAccount
`openbao/tenant-provisioner` through the root kubernetes role of the same name.
That role's policy, written by `scripts/bao-bootstrap.sh`, can create and read
namespaces (no delete), write exactly the objects the script writes inside a
first-level namespace (`+/...` paths), and read the cloud-openbao client secret
at `platform/openbao/tenant-oidc`, which the bootstrap stores. It also creates the
example keys `kv/demo` and `kv/ci/demo` once (create without update). With `registry.enabled` it
also creates the registry credentials once (`platform/registry-<tenant>/zot`
and the tenant's `kv/registry`; create without update, so never overwritten).
Every registry namespace reads its own `platform/registry-<tenant>/*` through
the shared role `registry` and the policy `eso-registry`, templated on the
ServiceAccount's namespace. The two
`cloud-openbao` callback URLs registered in Pocket ID cover every tenant:
`https://bao.cloud.2143.me/v1/t-*/auth/oidc/oidc/callback` and
`https://bao.cloud.2143.me/ui/vault/auth/oidc/oidc/callback?namespace=t-*`.

`tenant-admin` is an allow-list: read, write, list and delete on `kv/*`, and
read on `sys/mounts`. Tenants cannot touch auth methods, roles, policies, mounts,
child namespaces or token creation, even inside their own namespace. With
`path "*"` a tenant could repoint `auth/kubernetes/config` at its own server
and collect OpenBao's ServiceAccount token on the next `eso` login. Re-running
the script rewrites the policy, which is how a namespace created before this
change is fixed.

The one exception is GitHub Actions. The script also enables the JWT mount
`github-actions/` in every tenant namespace (issuer
`https://token.actions.githubusercontent.com`, lease 5m default and 15m max,
re-tuned on every run) and writes the policy `github-ci`: read on
`kv/data/registry` and `kv/data/ci/*`. Tenants write the roles under
`auth/github-actions/role/*` themselves, and `tenant-admin` constrains them
with `required_parameters` and `allowed_parameters`: `role_type=jwt`,
`bound_audiences=https://bao.cloud.2143.me`, a required `bound_subject`
starting with `repo:`, and `token_policies=github-ci`; any other parameter
outside a short list (`user_claim`, `bound_claims`, `claim_mappings`, token TTLs
and uses) is refused, so `policies`, `token_period` and `token_bound_cidrs` are
too. The mount's config and tuning stay with the provisioner. The worst a
tenant can do is let some repository read its own `kv/registry` and `kv/ci/*`.
OpenBao applies parameter constraints to reads as well, so tenants list,
rewrite and delete roles but cannot read one back. `scripts/test-bao-ci-acl.sh`
checks all of this with a tenant-admin token. How tenants use it is in
`docs/tenancy.md` (CI: pushing from GitHub Actions). The tenant chart's
SecretStores use `provider.namespace: t-<tenant>`, `path: kv`, `role: eso`. Onboarding
is in `docs/tenancy.md`; removal is `bao namespace delete t-<tenant>`
(offboarding step 5), because the provisioner cannot delete.

## Assumptions, and what has since been proven

Proven on this cluster (2026-11-29):

- ESO `provider.openBao` with `namespace:` works for tenant stores (the canary
  tenant's SecretStore is Valid).
- Traefik `ServersTransport.spec.rootCAs` trusts the cert-manager CA Secret at
  runtime (`https://bao.cloud.2143.me/v1/sys/health` returns 200 through it).
- Traefik serves several Gateways on entrypoint 9443 (platform, argocd,
  openbao, headscale and one per tenant are all Programmed).
- `openbao-snapshot-agent:0.4.4` uploads to B2 (`bao_<date>-<time>.snapshot`
  objects under `openbao/` every hour).
- headscale's Service has no `appProtocol`: tailscale clients upgrade
  `POST /ts2021` over HTTP/1.1, which an h2c backend cannot carry.
- Static seal init with recovery shares, and auto-unseal after a pod restart.

Proven on this cluster (2026-12-02):

- GitHub Actions log in to a tenant namespace with their OIDC token: a workflow
  on `main` read `kv/registry` through `POST /v1/t-hamfie/auth/github-actions/login`
  and pushed to the tenant registry; the same workflow dispatched from another
  branch was refused at the login (HTTP 400, `bound_subject` mismatch).
- `tenant-admin`'s parameter constraints on `auth/github-actions/role/*` hold:
  `scripts/test-bao-ci-acl.sh` passed all 19 cases against `t-canary`.
- A token created into `t-<tenant>` from an OIDC login token inherits that
  login's root-namespace identity entity and is refused everything in the
  tenant namespace, including `auth/token/lookup-self`. Create such tokens with
  `-orphan` (no entity). Reproduced on a local 2.6.2 dev server.

Known gap:

- Every tenant sync needs Pocket ID up. `bao-tenant.sh` rewrites
  `auth/oidc/config` on each run, and OpenBao runs OIDC discovery against
  `au.2143.me` on that write; on 2026-12-02 a home-cluster node event made
  Pocket ID return 503 and all five `bao-tenant-<t>` Jobs failed for about ten
  minutes (Argo's retry recovered them; workloads were unaffected).

Still unverified:

- Which namespaced OIDC callback URI a tenant login actually uses. The script
  allows both the namespace-prefixed API path and the root UI path. The first
  friend login decides it; then prune the unused one from the script and from
  `cloud-openbao`.
- A restore drill from a B2 snapshot (outline above).
