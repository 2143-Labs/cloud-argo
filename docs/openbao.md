# OpenBao on the platform cluster

OpenBao is the platform's secret store: three raft voters (one per node,
`plat-home` included), internal TLS from cert-manager, static auto-unseal from a
file on each node, and no public endpoint until OIDC is proven. External Secrets
reads from it; nothing else does.

| Piece | Where |
|---|---|
| Application | `apps/openbao.yaml` (chart 0.30.8, image `quay.io/openbao/openbao:2.6.2`) |
| Values | `platform/openbao/values.yaml` |
| Namespace | `platform/openbao/namespace/namespace.yaml` (label `2143.me/home-allowed=true`) |
| Public route (pending) | `apps-pending/openbao-route.yaml`, `platform/openbao-route/` |
| Bootstrap script | `scripts/bao-bootstrap.sh` |
| Tenant script | `scripts/bao-tenant.sh` |
| Snapshot agent (pending) | `apps-pending/openbao-snapshots.yaml`, `platform/openbao-snapshots/` |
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
openbao-b2 cnpg-b2`); it prompts with echo off and stores values without the
trailing newline a hand-typed `bao kv put key=-` would keep.

| Path (KV v2, under `platform/`) | Keys | Used by |
|---|---|---|
| `platform/cert-manager/desec` | `token` | deSEC DNS-01 ClusterIssuer (wave 2) |
| `platform/argocd/oidc` | `clientSecret` | Argo CD SSO (`apps-pending/argocd-sso.yaml`) |
| `platform/headscale/oidc` | `clientSecret` | headscale OIDC (`apps-pending/headscale.yaml`) |
| `platform/openbao/b2-snapshots` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | hourly raft snapshots |
| `platform/cnpg-system/b2` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | CNPG/Barman object store |

Naming convention: `platform/<namespace>/<name>`. The OIDC client secret for
`cloud-openbao` is *not* stored here; it is written straight into
`auth/oidc/config` by the bootstrap script.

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

Snapshots go to Backblaze B2 hourly (30-day retention) from
`apps-pending/openbao-snapshots.yaml`.

1. Fetch one object from `s3://2143-labs-cloud-backups/openbao/` and verify the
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

`scripts/bao-tenant.sh <tenant>` creates `t-<tenant>` with KV `kv/`, kubernetes
auth (role `eso` bound to SA `eso` in `t-<tenant>-*`) and OIDC (role `tenant`
bound to Pocket ID group `tenant-<tenant>`, policy `tenant-admin` scoped to the
namespace). It is idempotent and prints the two Pocket ID redirect URIs to
register. The tenant chart's SecretStores use `provider.namespace: t-<tenant>`,
`path: kv`, `role: eso`.

## UNVERIFIED assumptions

These are implemented from docs/source but not yet exercised on this cluster:

- ESO 2.15.0 `provider.openBao` with `namespace:` (OpenBao namespaces) for
  tenant stores. The field is in the CRD and namespaces are supported by
  OpenBao, but the combination is untested here. Fallback: `provider.vault`
  with the same `namespace` field (same schema).
- Traefik `ServersTransport.spec.rootCAs` reading `ca.crt` from the
  cert-manager CA Secret at runtime. The CRD documents `tls.ca` or `ca.crt`;
  runtime trust is untested.
- Traefik serving multiple Gateways on entrypoint 9443 (shared assumption with
  the argocd-sso route).
- Namespaced OIDC callback URI: the tenant script allows both the
  namespace-prefixed API path and the root UI path. Verify on the first tenant
  login (A10) and prune whichever is wrong.
- `openbao-snapshot-agent:0.4.4` against Backblaze B2 with
  `S3_BUCKET=%(bucket)s.<endpoint>` (s3cmd `--host-bucket`). Verify one upload.
- headscale HTTP/2 control traffic through Traefik with
  `appProtocol: kubernetes.io/h2c`.
- Static seal `operator init -recovery-*` behaviour matches Vault's auto-unseal
  flow (OpenBao docs document the static seal; the recovery-share path is the
  same code path as other auto-seals).
