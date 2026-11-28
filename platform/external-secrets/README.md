# External Secrets Operator on the platform cluster

ESO 2.15.0 runs in `external-secrets` (operator, webhook, cert-controller). This
file is the contract for every namespace that consumes OpenBao secrets. There is
**no `ClusterSecretStore` anywhere in this repo**: a cluster-scoped store plus a
cluster-scoped role would let any namespace read any platform secret. The
operator is additionally started with `processClusterStore: false`, so even a
`ClusterSecretStore` created with cluster rights would not be reconciled. Each
consumer namespace owns a namespaced `SecretStore` bound to a ServiceAccount in
that same namespace, and OpenBao has a Kubernetes-auth role named after the
namespace.

## Verified provider fields (ESO 2.15.0 CRD)

Checked against the `v2.15.0` release manifest (`external-secrets.yaml`), schema
of `SecretStore.spec.provider`:

| Field | Notes |
|---|---|
| `provider.openBao` | exact casing: capital **B** (`openBao`, not `openbao`) |
| `openBao.server` | required; `https://openbao-active.openbao.svc:8200` |
| `openBao.path` | KV mount, `platform` for platform secrets |
| `openBao.version` | `v1` or `v2`; defaults to `v2` |
| `openBao.namespace` | **OpenBao** namespace (`t-<tenant>`), not a Kubernetes namespace. Absent for the platform mount. |
| `openBao.caBundle` | base64 PEM; mutually exclusive with `caProvider` |
| `openBao.caProvider.type` | `Secret` or `ConfigMap` |
| `openBao.caProvider.name` / `.key` | object and key in the store's own Kubernetes namespace (`namespace` is only valid on a ClusterSecretStore) |
| `openBao.auth.namespace` | OpenBao namespace of the *auth mount* when it differs from `openBao.namespace` |
| `openBao.auth.kubernetes.path` | mount path, `kubernetes` |
| `openBao.auth.kubernetes.role` | OpenBao role; equals the Kubernetes namespace here |
| `openBao.auth.kubernetes.serviceAccountRef.name/.namespace` | `eso` in the consumer namespace |

Exactly one of `auth.appRole`, `auth.tokenSecretRef`, `auth.userPass`,
`auth.kubernetes` may be set; exactly one of `serviceAccountRef`/`secretRef`
inside it. A store is only `Ready` if ESO can read `sys/mounts/<path>`, so the
generated policies include that (see `scripts/bao-bootstrap.sh`).

## Store template (one per namespace)

`platform/external-secrets/` deliberately ships no store objects: the owning
Application renders the store next to the workload that needs it (as
`platform/headscale/secretstore.yaml`, `platform/argocd-sso/secretstore.yaml`,
`platform/desec-webhook-secrets/secretstore.yaml` and
`platform/openbao-snapshots/secretstore.yaml` do).

```yaml
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: openbao
  namespace: <namespace>
spec:
  provider:
    openBao:
      server: https://openbao-active.openbao.svc:8200
      path: platform
      version: v2
      caProvider:
        type: ConfigMap          # see "How the CA reaches a namespace"
        name: openbao-ca
        key: ca.crt
      auth:
        kubernetes:
          path: kubernetes
          role: <namespace>      # OpenBao role == Kubernetes namespace
          serviceAccountRef:
            name: eso
            namespace: <namespace>
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: eso
  namespace: <namespace>
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: <name>
  namespace: <namespace>
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: openbao
    kind: SecretStore
  target:
    name: <secret-name>
  data:
    - secretKey: <key-in-the-Secret>
      remoteRef:
        # provider.path is the KV *mount* (`platform`), and ESO appends
        # /data/<key>. So the key itself carries the namespace prefix and the
        # full OpenBao path is platform/data/<namespace>/<name>, which the
        # role's policy (platform/data/<namespace>/*) allows.
        key: <namespace>/<name>
        property: <field-in-the-KV-entry>
```

KV layout is `platform/<namespace>/<name>`. Namespace and role for the platform
consumers: `cert-manager`, `argocd`, `headscale`, `openbao`, `cnpg-system`.

For a tenant, the same shape with the tenant's OpenBao namespace and the tenant
KV mount (the tenant chart renders this; the role is `eso` inside the tenant
namespace, bound to ServiceAccount `eso` in `t-<tenant>-*`):

```yaml
spec:
  provider:
    openBao:
      server: https://openbao-active.openbao.svc:8200
      namespace: t-<tenant>     # OpenBao namespace
      path: kv
      version: v2
      caProvider: { type: ConfigMap, name: openbao-ca, key: ca.crt }
      auth:
        kubernetes:
          path: kubernetes
          role: eso
          serviceAccountRef: { name: eso, namespace: <t-tenant-ns> }
```

## How the CA reaches a namespace

The internal TLS chain is: `selfsigned` ClusterIssuer → CA `openbao-ca` (ns
`openbao`) → Issuer `openbao-ca` → server cert. ESO must validate the server
cert; there is no way to disable that.

Options considered and rejected:

- **trust-manager / reflector** — a second controller whose job is copying
  Secrets and TrustBundles, and trust-manager is explicitly out of scope.
- **ESO PushSecret** — pushes Kubernetes → OpenBao, not the other way, and it
  would still need a bootstrap store to pull the CA from.
- **A copy Job** — imperative, one more moving part, and it breaks on rotation.
- **cert-manager `Certificate.spec.trust`** — removed from cert-manager before
  v1.21; only trust-manager remains.

**Decision: the CA certificate is public data and is committed as a ConfigMap
per consumer namespace.** A CA certificate contains no private key; committing
it is safe in this public repo, and it keeps the trust root auditable in git.

- The `openbao` namespace itself does **not** need the ConfigMap: its
  `openbao-ca` Secret exists there already, so its stores use
  `caProvider: {type: Secret, name: openbao-ca, key: ca.crt}`.
- Every other consumer namespace renders:

  ```yaml
  apiVersion: v1
  kind: ConfigMap
  metadata:
    name: openbao-ca
    namespace: <namespace>
  data:
    ca.crt: |
      -----BEGIN CERTIFICATE-----
      ...
      -----END CERTIFICATE-----
  ```

  The PEM is copied once, after the first OpenBao sync, from the CA Secret (a
  public certificate, safe to print):

  ```sh
  kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d
  ```

  Every consumer namespace ships its own copy with the real PEM:
  `platform/headscale/openbao-ca.yaml`, `platform/argocd-sso/openbao-ca.yaml`,
  `platform/desec-webhook-secrets/openbao-ca.yaml`, and
  `openbao.caBundle` in `charts/tenant/values.yaml` for tenants. Copy the PEM
  from the command above whenever the CA is replaced; `docs/enable-later.md`
  gates each Application on the copy being present.

Rotation: the CA Certificate is `duration: 87600h` (10 years) with
`privateKey.rotationPolicy: Never`. A renewal therefore keeps the same public
key, so existing consumers keep validating. If the CA is ever replaced, add the
new `ca.crt` to every ConfigMap **alongside** the old one (a PEM bundle is a
concatenation), let cert-manager reissue `openbao-server`, then drop the old
block. Never replace it in one step: a store whose CA matches nothing fails
closed and every ExternalSecret in that namespace stops refreshing.
