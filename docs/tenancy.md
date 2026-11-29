# Tenancy

Friends get a slice of the platform cluster. This page is the operator's guide: what a slice is,
how to onboard a friend, how to change a slice, and how to remove one. The cluster itself and its
invariants are in [cluster.md](cluster.md).

Several independent mechanisms isolate a slice, so a mistake in one does not remove the floor
under the others:

|Layer|Mechanism|Where|
|---|---|---|
|Kernel|gVisor (`runtimeClassName: gvisor`) on every tenant pod|`platform/policy/tenant-runtimeclass.yaml` sets it; `tenant-runtimeclass-required.yaml` refuses anything else|
|Pod spec|Pod Security Admission `restricted` at `latest`, plus a policy that refuses node access and non-ClusterIP Services even if the namespace label is lost|`charts/tenant/templates/namespaces.yaml`, `platform/policy/tenant-no-host.yaml`|
|Network|default-deny in both directions for each workload namespace; only DNS, intra-tenant and internet egress are allowed|`charts/tenant/templates/networkpolicy.yaml`|
|Quota and API|ResourceQuota and LimitRange per namespace, RBAC by OIDC group, one Argo CD AppProject per tenant|`charts/tenant/templates/{resourcequota,limitrange,rbac,appproject}.yaml`|
|Bandwidth (optional)|per-pod ingress and egress cap|`platform/policy/tenant-bandwidth.yaml`|
|Tailnet|headscale ACL: a tenant group reaches `tag:kube-api:6443` and nothing else|`platform/headscale/configmap.yaml`|

Tenants never run on the home node:

- `plat-home` is tainted `2143.me/home=true:NoSchedule`.
- `home-opt-in` refuses any pod that tolerates the taint unless its namespace is labelled
  `2143.me/home-allowed=true`.
- `tenant-no-home-label` refuses that label on any namespace carrying `2143.me/tenant`.
- A tenant file with `homeAllowed: true` fails to render.

Hardening of the tenant boundary is still in progress and tracked on the operator board. Until
those items are closed, treat a tenant as a trusted friend, not as an untrusted stranger.

## Naming

|Thing|Name|
|---|---|
|Tenant|`<t>`, a DNS label of at most 40 characters|
|Tenant file|`tenants/<t>.yaml`|
|Pocket ID group|`tenant-<t>-admin` (the test tenant `canary` uses the older `tenant-canary`)|
|Kubernetes RBAC subject|`oidc:tenant-<t>-admin`|
|Workload namespaces|`t-<t>-<ns>`, one per entry in `namespaces`|
|Argo namespace and project|`t-<t>-argo`, AppProject `<t>`|
|Generated platform Application|`tenant-<t>`, in `argocd`|
|Gateway|`t-<t>`, in `traefik`|
|Wildcard host|`*.<t>.cloud.2143.me`; its Certificate and Secret are both named `t-<t>-wildcard-tls`|
|OpenBao namespace|`t-<t>` (KV `kv/`, role `eso` for ESO, role `tenant` for people)|
|headscale ACL group|`group:tenant-<t>`|
|Git repository|`https://github.com/2143-Labs/tenant-<t>.git`|

## What a tenant gets

For `tenants/alice.yaml` with `namespaces: [web, cron]`:

```
t-alice-web     workload   quota, LimitRange, network policy, RBAC, SecretStore
t-alice-cron    workload   same
t-alice-argo    Argo only  Application objects; Role for applications.argoproj.io
```

- **Workload namespaces:**
  - The ClusterRole `edit` in each one, bound to `oidc:<oidcGroup>`. That includes reading and
    writing Secrets **in their own namespaces**, which are the tenant's own secrets, and nothing
    cluster-scoped.
  - `edit` does not cover Gateway API or CloudNativePG objects. HTTPRoutes and CNPG `Cluster`s
    therefore reach the cluster through the tenant's Argo Applications, not plain `kubectl`.
- **Argo:**
  - Their own AppProject `<t>`, which may deploy only from the repositories listed in their file
    and only into their workload namespaces.
  - Applications live in `t-<t>-argo`.
- **Ingress:** one Gateway `t-<t>` with one HTTPS listener per reviewed hostname, plus
  `*.<t>.cloud.2143.me` when `wildcardTLS` is on. Routes in their namespaces attach through the
  `2143.me/tenant=<t>` selector.
- **Secrets:** a namespaced SecretStore `openbao` and a ServiceAccount `eso` in each workload
  namespace, reading the OpenBao namespace `t-<t>` (KV v2 `kv/`).
- **Storage:** `local-path` only, within their quota. A volume lives on one node and is lost with
  it ([cluster.md](cluster.md#storage)).

## What a tenant cannot do

- Pick its runtime class. Run a node-level pod (hostNetwork, hostPID, hostIPC, hostPath). Publish
  a NodePort, LoadBalancer or ExternalName Service.
- Raise its quota or widen its LimitRange. `edit` grants only get, list and watch on those, and the
  AppProject blacklists ResourceQuota, LimitRange and NetworkPolicy.
- Create namespaces, label them for the home node, or read anything in `argocd`, `openbao`,
  `traefik`, the platform namespaces or another tenant.
- Reach anything on the tailnet except the API on port 6443.

## Onboarding a friend

Before you start, decide:

- **Name:** `<t>`.
- **Namespaces:** default `[web]`.
- **Quota:** check capacity first ([cluster.md](cluster.md#capacity)). Keep `limitRange.max.cpu`
  at 4 or below, the size of `plat-bos`.
- **Hostnames:** concrete names, `wildcardTLS`, or none.
- **Bandwidth:** a per-pod cap, or none.
- **Friend details:** their GitHub username and the email for their Pocket ID account.

The steps alternate between the owner (identity, credentials, the OpenBao script) and anyone with
merge rights (the repo change). Each step says who.

### 1. Identity: Pocket ID at `au.2143.me` (owner)

1. Create the friend's Pocket ID user if they have none, and the group `tenant-<t>-admin`. Add them
   to the group.
2. On the client `cloud-openbao`, add the redirect URI
   `https://bao.cloud.2143.me/v1/t-<t>/auth/oidc/oidc/callback`.
3. The other clients (`cloud-kube`, `cloud-headscale`, `cloud-argocd`) are shared by every tenant.
   Change nothing on them.

### 2. Git repository (owner)

1. Create `2143-Labs/tenant-<t>`. Make it public: Argo reads it without credentials, and secrets
   never go in it.
2. Copy the README from an existing tenant repository, such as `tenant-ewan`, and replace the
   name. It explains namespaces, hostnames, ExternalSecrets, an Application, an HTTPRoute and the
   local-path warning.
3. Add the friend as a collaborator with `push` on that repository only:

   ```bash
   gh api -X PUT repos/2143-Labs/tenant-<t>/collaborators/<github-user> -f permission=push
   ```

### 3. DNS, wildcard tenants only (owner or operator)

Skip this step when the tenant uses only concrete `hostnames`. The platform record
`*.cloud.2143.me` already covers any name below it, at any depth. Check with
`dig +short @ns1.desec.io <hostname>`.

For `wildcardTLS: true`, make two deSEC changes first:

```bash
# Let cert-manager's token write this tenant's challenge record.
desec add-token-policy --domain 2143.me -t TXT -s _acme-challenge.<t>.cloud --write <cert-manager token id>
# Give the tenant subtree its own wildcard.
desec add-record 2143.me -t A -s '*.<t>.cloud' --ttl 900 -r 2.25.220.79 -r 31.132.60.154
```

The token's default policy is no-write, so without the first change issuance fails with a 403 from
deSEC.

The second change is needed because, while the challenge TXT record exists, `<t>.cloud.2143.me`
becomes an existing, empty name. Every `x.<t>.cloud.2143.me` then stops matching
`*.cloud.2143.me` and returns NXDOMAIN until cert-manager cleans up, and that happens again at
every renewal.

### 4. The tenant change (pull request)

One pull request with three files:

1. **`tenants/<t>.yaml`:** copy `tenants/timestone.yaml` or `tenants/ewan.yaml`. Set:
   - `tenant`, `oidcGroup: tenant-<t>-admin`;
   - `repos: [https://github.com/2143-Labs/tenant-<t>.git]`;
   - `namespaces`, `quota`, `limitRange`, `hostnames`/`wildcardTLS` and `bandwidth`.

   The contract is in `tenants/README.md`.
2. **`platform/headscale/configmap.yaml`:**
   - add `tenant-<t>-admin` to `oidc.allowed_groups`;
   - add an empty `"group:tenant-<t>": []` under `groups`;
   - add the ACL rule:

   ```json
   {
     "action": "accept",
     "src": ["group:tenant-<t>"],
     "dst": ["tag:kube-api:6443"]
   }
   ```

3. **`platform/headscale/deployment.yaml`:** increment the annotation `2143.me/config-revision`.
   headscale does not watch its ConfigMap; the annotation change restarts the pod.

After the merge, the ApplicationSet creates `tenant-<t>` in wave 5. It shows `Synced/Degraded`
until step 5, because the SecretStores cannot authenticate to an OpenBao namespace that does not
exist yet. That is expected.

### 5. OpenBao namespace (owner)

1. Get an admin token: sign in at `https://bao.cloud.2143.me/ui/` and use the person icon →
   **Copy token**.
2. From a machine with the `platform-admin` context:

   ```bash
   kubectl --context platform-admin -n openbao cp scripts/bao-tenant.sh openbao-0:/tmp/bao-tenant.sh
   kubectl --context platform-admin -n openbao exec -it openbao-0 -- \
     env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt \
     sh /tmp/bao-tenant.sh <t> tenant-<t>-admin
   kubectl --context platform-admin -n openbao exec openbao-0 -- rm -f /tmp/bao-tenant.sh
   ```

   It prompts for:
   - the token;
   - the `cloud-openbao` client ID, `7ed0ae9d-184b-4f8d-9297-95bfd63bd744`;
   - the `cloud-openbao` client secret.

The script creates the OpenBao namespace `t-<t>` with:

- the KV v2 mount `kv/`;
- `kubernetes` auth with the role `eso` (read-only on `kv/*`, bound to ServiceAccount `eso` in
  `t-<t>-*`);
- OIDC with the role `tenant` for the group.

It is idempotent, and it ends with
`auth oidc/role/tenant: written (group tenant-<t>-admin -> tenant-admin)`. The second argument must
equal `oidcGroup` in the tenant file.

The SecretStores trust OpenBao through the `openbao-ca` ConfigMap that the chart renders into every
workload namespace, from `openbao.caBundle` in `charts/tenant/values.yaml`. That certificate is
public and is committed on purpose. If the CA is ever replaced, update that one value from
`kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d`.

Check:

```bash
kubectl --context platform-admin -n t-<t>-web get secretstore openbao   # Valid, Ready True
kubectl --context platform-admin -n argocd get application tenant-<t>   # Synced Healthy
```

### 6. Prove the slice (operator)

```bash
scripts/verify-tenant.sh <t> --group tenant-<t>-admin            # add --edge once a route exists
```

Every check must pass; the current tenants pass 32 of 32 without `--edge`. The script creates
throwaway pods while impersonating the tenant group, so it exercises the same admission path a
friend's `kubectl apply` takes. For a wildcard tenant, also check that
`kubectl -n traefik get certificate t-<t>-wildcard-tls` is Ready.

### 7. Tailnet and kubeconfig (friend, then owner)

1. The friend installs tailscale and `kubelogin`:
   - Homebrew: `brew install int128/kubelogin/kubelogin`;
   - krew: `kubectl krew install oidc-login`;
   - Nix: `kubelogin-oidc`.
2. The friend joins and signs in with Pocket ID:

   ```bash
   tailscale up --login-server https://net.cloud.2143.me
   ```

   Keep tailscale's DNS on (the default, `--accept-dns`): `kube.cloud.2143.me` exists only in the
   tailnet's MagicDNS. Their device joins but can reach nothing until the next step.
3. The owner finds their headscale user:

   ```bash
   kubectl --context platform-admin -n headscale exec deploy/headscale -- headscale users list
   ```

4. In a pull request:
   - add the user's email, exactly as listed, to `"group:tenant-<t>"` in
     `platform/headscale/configmap.yaml`;
   - bump `2143.me/config-revision`;
   - merge.
5. Send them this kubeconfig. Get the cluster CA, which is public, with
   `kubectl --context platform-admin -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' | base64 -w0`.

   ```yaml
   apiVersion: v1
   kind: Config
   clusters:
     - name: cloud
       cluster:
         server: https://kube.cloud.2143.me:6443
         certificate-authority-data: <cluster CA, base64>
   contexts:
     - name: cloud-<t>
       context:
         cluster: cloud
         user: oidc
         namespace: t-<t>-web
   current-context: cloud-<t>
   users:
     - name: oidc
       user:
         exec:
           apiVersion: client.authentication.k8s.io/v1beta1
           interactiveMode: IfAvailable
           command: kubectl
           args:
             - oidc-login
             - get-token
             - --oidc-issuer-url=https://au.2143.me
             - --oidc-client-id=098b557c-c4f5-4c7d-89af-cf97ef653114
             - --oidc-extra-scope=groups
             - --oidc-extra-scope=email
             - --oidc-redirect-url=http://localhost:8000
   ```

   The redirect must stay `http://localhost:8000`, the one registered on `cloud-kube`. The first
   command opens a browser and may time out while they log in; running it again works.
6. The friend proves it:
   - `kubectl auth whoami` shows `oidc:<their username>` with group `oidc:tenant-<t>-admin`;
   - `kubectl get pods` works in `t-<t>-web`.

### 8. Hand-off message (owner)

Tell the friend:

- their namespaces and repository;
- their hostnames;
- their quota, the bandwidth cap if any, and that storage is local-path;
- that they deploy by committing to their repository and creating an Application in `t-<t>-argo`
  with `project: <t>`. The README in their repository has a working example.
- how to use OpenBao: sign in at `https://bao.cloud.2143.me/ui/` with namespace `t-<t>`, method
  OIDC, role `tenant`. Secrets go in `kv/`, and workloads read them with an ExternalSecret against
  the SecretStore `openbao`.

Record the tenant on the operator board.

## Changing a slice

|Change|How|
|---|---|
|Quota or LimitRange|Edit `tenants/<t>.yaml` and merge. Check capacity first.|
|Bandwidth|Set or clear `bandwidth`. Only pods created afterwards pick it up, so restart the tenant's workloads.|
|New concrete hostname|Add it to `hostnames`. DNS is covered by the platform wildcard. A new listener and an HTTP-01 Certificate appear; on a wildcard tenant the Gateway uses DNS-01 for every listener.|
|Turn on `wildcardTLS`|Make the two deSEC changes in step 3, then set `wildcardTLS: true`. The Gateway's issuer annotation switches every listener to DNS-01, because a Gateway carries one issuer annotation.|
|Another namespace|Add it to `namespaces`. It gets a quota of its own; the quota is per namespace, not per tenant.|
|Another member|Add them to the Pocket ID group. After their first tailnet login, add their headscale user to `group:tenant-<t>` and bump the revision.|
|Another repository|Add its exact URL to `repos`.|
|Node reinstalled with a new podCIDR|Update `edge.sources` in `charts/tenant/values.yaml`, following its comment. Otherwise the edge-to-pod path breaks on that node while intra-tenant traffic keeps working.|

## Offboarding

Order: cut access first, keep data until it is saved, then remove the platform objects, and clean
up identity and DNS last. Keep `tenants/<t>.yaml` until step 4.
The ApplicationSet uses `create-update`, so deleting the file never deletes the tenant. That is
deliberate: a stray git operation must not destroy a friend's data.

1. **Cut access (owner).**
   - Pocket ID: remove each member from `tenant-<t>-admin`. New logins to the API, Argo, OpenBao and
     the tailnet stop at once. A kubectl token already issued stays valid until it expires.
   - headscale: run `headscale nodes list` and delete each of their nodes with
     `headscale nodes delete -i <id> --force`. Then run
     `headscale users destroy --name <username> --force`, using the Username column of
     `headscale users list`. All of these run through `kubectl -n headscale exec deploy/headscale --`.
   - GitHub: remove the collaborator:

     ```bash
     gh api -X DELETE repos/2143-Labs/tenant-<t>/collaborators/<user>
     ```
2. **Save data if anyone wants it.**
   - PVC contents: copy them out with a pod in the namespace.
   - CNPG: take a final backup.
   - OpenBao: run `bao kv get` as an admin in `t-<t>`.

   Deleting a namespace deletes its local-path volumes for good.
3. **Remove the tenant's workloads:**

   ```bash
   kubectl --context platform-admin -n t-<t>-argo delete applications --all
   ```

   Their finalizers prune what each Application deployed.
4. **Remove the tenant from git (pull request).** In one pull request:
   - delete `tenants/<t>.yaml`;
   - remove `tenant-<t>-admin` from `allowed_groups`, and the `group:tenant-<t>` entry and its ACL
     rule from the headscale policy;
   - bump `2143.me/config-revision`.

   Merge it, then delete the generated Application. This prunes the namespaces, quota, RBAC,
   AppProject, SecretStores and Gateway; the Gateway's Certificates are garbage-collected with it.

   ```bash
   kubectl --context platform-admin -n argocd delete application tenant-<t>
   kubectl --context platform-admin get ns -l 2143.me/tenant=<t>                # nothing
   kubectl --context platform-admin -n traefik get gateway,certificate | grep "t-<t>"   # nothing
   ```

   Delete the Application only after the file is gone, or the ApplicationSet recreates it.
5. **OpenBao (owner).** Run inside `openbao-0` with an admin token, as in onboarding step 5:
   - `bao namespace delete t-<t>`. The delete cascades to the namespace's mounts, policies and
     tokens, and runs in the background.
   - Repeat `bao namespace list` until `t-<t>/` is gone.
6. **Pocket ID (owner).**
   - Remove the redirect URI `https://bao.cloud.2143.me/v1/t-<t>/auth/oidc/oidc/callback` from
     `cloud-openbao`.
   - Delete the group `tenant-<t>-admin`.
   - Delete the friend's Pocket ID user only if they use nothing else.
7. **DNS, wildcard tenants (owner or operator).**

   ```bash
   desec delete-record 2143.me -t A -s '*.<t>.cloud'
   desec list-token-policies <cert-manager token id>     # find the _acme-challenge.<t>.cloud policy
   desec delete-token-policy <cert-manager token id> <policy id>
   ```

8. **Repository (owner):** run `gh repo archive 2143-Labs/tenant-<t>`, or delete it once the friend
   has a copy.
9. **Record it** on the operator board.

## Where each piece lives

|Piece|File|
|---|---|
|Chart and defaults|`charts/tenant/`|
|Tenant files|`tenants/<t>.yaml` (contract: `tenants/README.md`)|
|ApplicationSet|`apps/tenants.yaml`|
|Cluster policies and RuntimeClass|`platform/policy/`, applied by `apps/policy.yaml` (wave -6)|
|Tailnet admission and ACL|`platform/headscale/configmap.yaml`|
|OpenBao tenant script|`scripts/bao-tenant.sh`|
|Isolation checks|`scripts/verify-tenant.sh`|
|Canary workload|`examples/canary/`|

## Edge source addresses

Traefik is hostNetwork, so the tenant ingress policy cannot select it by namespace or pod label:
its packets arrive from a node address. The chart's `edge.sources` and `edge.sourcesIPv6` list
every address that could be that source:

- the mesh addresses `10.98.1.11/12` and `fd00:98::11/12`;
- the per-node flannel and cni gateway addresses `10.42.<n>.0/32` and `10.42.<n>.1/32`, for the
  podCIDRs `10.42.0.0/24` (`plat-bos`) and `10.42.1.0/24` (`plat-nyc`).

`verify-tenant.sh canary --edge` passes through both edges with this list. If the edge path ever
fails while intra-tenant traffic works, read the real source address on the destination node:

```
kubectl -n <tenant-ns> exec <pod> -- cat /proc/net/nf_conntrack | grep <edge-ip>
```

Then add it to `edge.sources`.

## Known gap: creating Applications through the Argo UI or CLI

`application.namespaces: "t-*-argo"` (`bootstrap/argocd/cmd-params.yaml`) lets Argo watch those
namespaces. The vendored `argocd-application-controller` ClusterRole can patch Applications
anywhere, so `kubectl apply -f` of an Application in `t-<t>-argo` works.

The `argocd-server` ClusterRole in the vendored install grants `applications` only get, list and
watch cluster-wide, plus delete, get and patch on `*/*`. Creating or editing an Application from
the UI or with `argocd app create` therefore fails until Argo's
`examples/k8s-rbac/argocd-server-applications` ClusterRole and binding are added to
`bootstrap/argocd/`. Until then, `kubectl apply` of the Application into `t-<t>-argo` is the
supported path.
