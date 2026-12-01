# Tenancy

Friends get a slice of the platform cluster. This page is the operator's guide: what a slice is,
how to onboard a friend, how to change a slice, and how to remove one. The cluster itself and its
invariants are in [cluster.md](cluster.md).

Several independent mechanisms isolate a slice, so a mistake in one does not remove the floor
under the others:

|Layer|Mechanism|Where|
|---|---|---|
|Kernel|gVisor (`runtimeClassName: gvisor`) on every tenant pod|`platform/policy/tenant-runtimeclass.yaml` sets it; `tenant-runtimeclass-required.yaml` refuses anything else|
|Namespaces|one Capsule `Tenant` per friend: they create and delete their own `t-<t>-<name>` namespaces, up to `maxNamespaces`|`charts/tenant/templates/tenant.yaml`, `apps/capsule.yaml`|
|Pod spec|Pod Security Admission `restricted` at `latest` on every tenant namespace as it is created; policies that refuse node access, a `nodeName`, `externalIPs` and non-ClusterIP Services even if a namespace label is lost, pin every pod to the cloud nodes, and freeze the platform labels on the namespace|`charts/tenant/templates/namespace-policy.yaml`, `platform/policy/{tenant-no-host,tenant-cloud-only,tenant-namespace-guard}.yaml`|
|Network|default-deny in both directions for each tenant namespace; only DNS, intra-tenant and internet egress are allowed; tenants have no NetworkPolicy writes|`charts/tenant/templates/baseline.yaml`, `platform/rbac/tenant-workloads.yaml`|
|Quota and API|one tenant-wide quota, a LimitRange in each namespace, RBAC by OIDC group through the Capsule Tenant, one Argo CD AppProject per tenant|`charts/tenant/templates/{tenant,baseline,appproject}.yaml`, `platform/rbac/tenant-workloads.yaml`|
|Bandwidth (optional)|per-pod ingress and egress cap|`platform/policy/tenant-bandwidth.yaml`|
|Tailnet|headscale ACL: a tenant group reaches `tag:kube-api` on 6443 and 30901 (capsule-proxy) and nothing else|`platform/headscale/configmap.yaml`|

Tenants never run on the home node:

- `plat-home` is tainted `2143.me/home=true:NoSchedule`.
- `home-opt-in` refuses any pod that tolerates the taint unless its namespace is labelled
  `2143.me/home-allowed=true`.
- `tenant-no-home-label` refuses that label on any namespace carrying `2143.me/tenant`.
- `tenant-cloud-only` stamps `2143.me/site: cloud` onto every tenant pod, so only the cloud nodes,
  which carry the gVisor handler, can run it.
- A tenant file with `homeAllowed: true` fails to render.

Hardening of the tenant boundary is still in progress and tracked on the operator board. Until
those items are closed, treat a tenant as a trusted friend, not as an untrusted stranger.

## Naming

|Thing|Name|
|---|---|
|Tenant|`<t>`, lowercase letters and digits only, at most 30 characters|
|Tenant file|`tenants/<t>.yaml`|
|Capsule Tenant|`t-<t>`|
|Pocket ID group|`tenant-<t>-admin` (the test tenant `canary` uses the older `tenant-canary`)|
|Kubernetes RBAC subject|`oidc:tenant-<t>-admin`|
|Workload namespaces|`t-<t>-<ns>`, created by the tenant itself, up to `maxNamespaces` (default 5)|
|Argo namespace and project|`t-<t>-argo` (platform-owned), AppProject `<t>`|
|Argo deployer|ServiceAccount `deployer` in `t-<t>-argo`, i.e. `t-<t>-argo:deployer`|
|Baseline objects|`t-<t>-baseline` (replicated into every tenant namespace)|
|Generated platform Application|`tenant-<t>`, in `argocd`|
|Gateway|`t-<t>`, in `traefik`|
|Wildcard host|`*.<t>.cloud.2143.me`; its Certificate and Secret are both named `t-<t>-wildcard-tls`|
|OpenBao namespace|`t-<t>` (KV `kv/`, role `eso` for ESO, role `tenant` for people)|
|headscale ACL group|`group:tenant-<t>`|
|Git repository|`https://github.com/2143-Labs/tenant-<t>.git`|

## What a tenant gets

For `tenants/alice.yaml` with `maxNamespaces: 5`, after alice has created `t-alice-web` and
`t-alice-cron`:

```
t-alice-web     workload   created by alice; Capsule fills it with the baseline
t-alice-cron    workload   same
t-alice-argo    Argo only  platform-owned; Applications and the deployer ServiceAccount
```

- **Workload namespaces:** the tenant creates and deletes them with
  `kubectl create ns t-alice-<name>`. Capsule accepts the first `maxNamespaces` and refuses the
  next one; `t-alice-argo` is platform-owned, does not count, and the tenant cannot delete it.
  Each new namespace is created with:
  - the label `2143.me/tenant=alice`, Pod Security Admission `restricted` at `latest` and the
    Capsule ownership label `capsule.clastix.io/tenant=t-alice`. The platform labels are added
    synchronously by the admission policy `tenant-alice-namespace`, and `tenant-namespace-guard`
    refuses any later change to them;
  - a protected baseline, replicated by Capsule and neither editable nor deletable by the tenant:
    the LimitRange `tenant-limits`, the NetworkPolicies `tenant-default-deny` and `tenant-allow`,
    the ServiceAccount `eso`, the ConfigMap `openbao-ca` and the SecretStore `openbao`.
- **RBAC:** the ClusterRole `tenant-workloads` (`platform/rbac/tenant-workloads.yaml`), bound by
  Capsule in every namespace the tenant creates:
  - pods, Services, ConfigMaps, Secrets, PVCs and ServiceAccounts, plus exec, port-forward,
    attach and logs;
  - Deployments, StatefulSets, ReplicaSets, Jobs, CronJobs, HPAs and PDBs;
  - HTTPRoutes and GRPCRoutes, with read-only access to Gateways;
  - Roles and RoleBindings, so they can hand out what they already hold;
  - ExternalSecrets, with read-only access to the SecretStore.

  That includes reading and writing Secrets **in their own namespaces**, which are the tenant's
  own secrets, and nothing cluster-scoped. It does not cover cert-manager kinds, CloudNativePG,
  DaemonSets, NetworkPolicy writes, EndpointSlice writes or SecretStore writes.
- **Quota:** one budget for the whole tenant, summed across all its namespaces and enforced at
  admission: `requests` and `limits` for CPU and memory, storage, PVCs, pods, Services, and counts
  of the objects the tenant creates. A ResourceQuota in each namespace draws on that budget, so a
  second namespace shares it instead of getting its own.
- **Argo:** their own AppProject `<t>`, which may deploy only from the repositories listed in
  their file and only into `t-<t>-*`. ResourceQuota, LimitRange,
  NetworkPolicy, Role and RoleBinding are blacklisted: they are the guardrails, and tenants
  create Roles with `kubectl` instead. Applications, which they create with `kubectl` in
  `t-<t>-argo`, sync as the ServiceAccount `t-<t>-argo:deployer`, which holds `tenant-workloads`
  and nothing more, never as Argo's own controller.
- **Ingress:** one Gateway `t-<t>` with one HTTPS listener per reviewed hostname, plus
  `*.<t>.cloud.2143.me` when `wildcardTLS` is on. Routes in their namespaces attach through the
  `2143.me/tenant=<t>` selector.
- **Secrets:** a namespaced SecretStore `openbao` and a ServiceAccount `eso` in every namespace
  they create, reading the OpenBao namespace `t-<t>` (KV v2 `kv/`).
- **Storage:** `local-path` only, within their quota. A volume lives on one node and is lost with
  it ([cluster.md](cluster.md#storage)).

## What a tenant cannot do

- Exceed `maxNamespaces`, or create a namespace outside `t-<t>-*`. `t-<t>-argo` is
  platform-owned: the tenant cannot delete it.
- Add, change or remove the platform labels on their namespaces (`2143.me/`,
  `pod-security.kubernetes.io/` or `capsule.clastix.io/`), or edit or delete a replicated
  baseline object.
- Pick its runtime class. Run a node-level pod (hostNetwork, hostPID, hostIPC, hostPath), set
  `spec.nodeName`, or set `externalIPs` on a Service. Publish a NodePort, LoadBalancer or
  ExternalName Service.
- Raise its quota or widen its LimitRange. `tenant-workloads` grants only get, list and watch on
  those, the baseline objects belong to Capsule, and the AppProject blacklists them.
- Write NetworkPolicies (read-only), or create cert-manager objects, EndpointSlices, Endpoints,
  SecretStores, DaemonSets or `resource.k8s.io` device claims. CNPG is not available in tenant
  namespaces yet.
- Label a namespace for the home node, or read anything in `argocd`, `openbao`, `traefik`, the
  platform namespaces or another tenant.
- Reach anything on the tailnet except the API: port 6443, or capsule-proxy on port 30901, which
  answers `kubectl get ns` with the tenant's own namespaces only.

## Onboarding a friend

Before you start, decide:

- **Name:** `<t>`, lowercase letters and digits only, at most 30 characters.
- **Namespaces:** `maxNamespaces`, the hard cap on tenant-created workload namespaces. Default 5,
  at most 10.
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

One pull request with four files:

1. **`tenants/<t>.yaml`:** copy `tenants/timestone.yaml` or `tenants/ewan.yaml`. Set:
   - `tenant`, `oidcGroup: tenant-<t>-admin`;
   - `repos: [https://github.com/2143-Labs/tenant-<t>.git]`;
   - `maxNamespaces`, `quota`, `limitRange`, `hostnames`/`wildcardTLS` and `bandwidth`.

   The contract is in `tenants/README.md`.
2. **`platform/capsule/values.yaml`:** add one line to `manager.options.users`, in the same shape
   as the existing entries:

   ```yaml
   - {kind: Group, name: "oidc:tenant-<t>-admin"}
   ```

   Capsule only treats the owner groups listed there as tenants; without this line the Tenant is
   created but its group cannot create namespaces.
3. **`platform/headscale/configmap.yaml`:**
   - add `tenant-<t>-admin` to `oidc.allowed_groups`;
   - add an empty `"group:tenant-<t>": []` under `groups`;
   - add the ACL rule, with both ports: 6443 for the API and 30901 for capsule-proxy.

   ```json
   {
     "action": "accept",
     "src": ["group:tenant-<t>"],
     "dst": ["tag:kube-api:6443", "tag:kube-api:30901"]
   }
   ```

4. **`platform/headscale/deployment.yaml`:** increment the annotation `2143.me/config-revision`.
   headscale does not watch its ConfigMap; the annotation change restarts the pod.

After the merge, the ApplicationSet creates `tenant-<t>` in wave 5: the Capsule Tenant, the
baseline, the tenant-wide quota and the AppProject. It is Ready once
`kubectl --context platform-admin get tenant t-<t>` returns, and every namespace the tenant
creates afterwards fills with the baseline within about a minute. Until step 5 the replicated
SecretStores cannot authenticate to an OpenBao namespace that does not exist yet, so they report
not ready. That is expected.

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
- OIDC with the role `tenant` for the group, whose policy `tenant-admin` reads and writes `kv/`
  and nothing else. Auth methods, roles, policies and mounts stay owner-only.

It is idempotent, and it ends with
`auth oidc/role/tenant: written (group tenant-<t>-admin -> tenant-admin)`. The second argument must
equal `oidcGroup` in the tenant file.

The SecretStores trust OpenBao through the `openbao-ca` ConfigMap that Capsule replicates into
every tenant namespace, from `openbao.caBundle` in `charts/tenant/values.yaml`. That certificate is
public and is committed on purpose. If the CA is ever replaced, update that one value from
`kubectl -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d`.

Check the Application and the Tenant, then the SecretStore in a namespace the tenant has created
(`t-<t>-<ns>`):

```bash
kubectl --context platform-admin -n argocd get application tenant-<t>    # Synced Healthy
kubectl --context platform-admin get tenant t-<t>                        # Ready
kubectl --context platform-admin -n t-<t>-<ns> get secretstore openbao   # Valid, Ready True
```

### 6. Prove the slice (operator)

```bash
scripts/verify-tenant.sh <t> --group tenant-<t>-admin            # add --edge once a route exists
```

Every check must pass. The script creates and deletes its own throwaway namespaces as the tenant,
then proves the slice from inside them, so it exercises the same admission path a friend's
`kubectl create ns` and `kubectl apply` take. For a wildcard tenant, also check that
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
5. Send them this kubeconfig. Its server is capsule-proxy, so `kubectl get ns` lists exactly the
   namespaces the tenant owns. Get capsule-proxy's CA, which is public, from its TLS Secret:

   ```bash
   kubectl --context platform-admin -n capsule-system get secret capsule-proxy \
     -o jsonpath='{.data.ca\.crt}' | base64 -w0
   ```

   cert-manager issues that Secret (Certificate `capsule-proxy-serving-cert`, signed by the
   self-signed `capsule-proxy-selfsigned-ca`); its `ca.crt` is public, `tls.key` is not.

   ```yaml
   apiVersion: v1
   kind: Config
   clusters:
     - name: cloud
       cluster:
         server: https://kube.cloud.2143.me:30901
         certificate-authority-data: <capsule-proxy ca.crt, base64>
   contexts:
     - name: cloud-<t>
       context:
         cluster: cloud
         user: oidc
         namespace: t-<t>-<ns>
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

   `namespace:` is the first namespace they create. The redirect must stay `http://localhost:8000`,
   the one registered on `cloud-kube`. The first command opens a browser and may time out while
   they log in; running it again works.
6. The same file also works with `server: https://kube.cloud.2143.me:6443` and the cluster CA from
   `kubectl --context platform-admin -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' | base64 -w0`,
   if the proxy path is unavailable. Then `kubectl get ns` only answers by name
   (`kubectl get ns t-<t>-<ns>`): listing namespaces is cluster-scoped, so the API refuses it.
7. The friend proves it:
   - `kubectl auth whoami` shows `oidc:<their username>` with group `oidc:tenant-<t>-admin`;
   - `kubectl get ns` lists their namespaces and no one else's; on the 6443 path it answers only
     for a name they give it;
   - `kubectl create ns t-<t>-smoke` works and `kubectl delete ns t-<t>-smoke` removes it;
   - `kubectl get pods` works in a namespace they created.

### 8. Hand-off message (owner)

Tell the friend:

- their repository, and how to create namespaces: `kubectl create ns t-<t>-<name>`, up to
  `maxNamespaces` of them;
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
|Quota or LimitRange|Edit `tenants/<t>.yaml` and merge. The quota is the tenant's total across all its namespaces. Check capacity first.|
|More namespaces|The tenant creates them: `kubectl create ns t-<t>-<name>`, up to `maxNamespaces`. No platform change is needed unless the cap blocks them; raise `maxNamespaces` (1 to 10). A new namespace shares the tenant-wide quota.|
|Bandwidth|Set or clear `bandwidth`. It is stamped on namespaces created afterwards; existing namespaces keep the old value, and recreating one deletes its volumes.|
|New concrete hostname|Add it to `hostnames`. DNS is covered by the platform wildcard. A new listener and an HTTP-01 Certificate appear; on a wildcard tenant the Gateway uses DNS-01 for every listener.|
|Turn on `wildcardTLS`|Make the two deSEC changes in step 3, then set `wildcardTLS: true`. The Gateway's issuer annotation switches every listener to DNS-01, because a Gateway carries one issuer annotation.|
|Another member|Add them to the Pocket ID group. After their first tailnet login, add their headscale user to `group:tenant-<t>` and bump the revision.|
|Another repository|Add its exact URL to `repos`.|
|Node reinstalled with a new podCIDR|Update `edge.sources` in `charts/tenant/values.yaml`, following its comment. Otherwise the edge-to-pod path breaks on that node while intra-tenant traffic keeps working.|

## Offboarding

Order: cut access first, keep data until it is saved, then remove the platform objects, and clean
up identity and DNS last. Keep `tenants/<t>.yaml` until step 4.
The ApplicationSet uses `create-update`, so deleting the file never deletes the tenant. That is
deliberate: a stray git operation must not destroy a friend's data.

Deleting the Capsule Tenant, which step 4 does, garbage-collects every namespace it owns and
everything in them. That is the point of no return for data, so step 2 comes first.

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

   Deleting a namespace deletes its local-path volumes for good, and step 4 deletes all of the
   tenant's namespaces at once. Copy out whatever must survive now.
3. **Remove the tenant's workloads:**

   ```bash
   kubectl --context platform-admin -n t-<t>-argo delete applications --all
   ```

   Their finalizers prune what each Application deployed.
4. **Remove the tenant from git (pull request).** In one pull request:
   - delete `tenants/<t>.yaml`;
   - remove `oidc:tenant-<t>-admin` from `manager.options.users` in
     `platform/capsule/values.yaml`;
   - remove `tenant-<t>-admin` from `allowed_groups`, and the `group:tenant-<t>` entry and its ACL
     rule from the headscale policy;
   - bump `2143.me/config-revision`.

   Merge it, then delete the generated Application. That prunes the Capsule Tenant, the
   `t-<t>-baseline` resource, the namespace admission policy, `t-<t>-argo`, the AppProject and the
   Gateway, and the Tenant's deletion garbage-collects every namespace it created with its
   PersistentVolumeClaims and local-path volumes. The Gateway's Certificates go with it.

   ```bash
   kubectl --context platform-admin -n argocd delete application tenant-<t>
   kubectl --context platform-admin get tenant t-<t>                            # NotFound
   kubectl --context platform-admin get ns -l 2143.me/tenant=<t>                # nothing
   kubectl --context platform-admin -n traefik get gateway,certificate | grep "t-<t>"   # nothing
   ```

   Delete the Application only after the file is gone, or the ApplicationSet recreates it, and only
   after step 2, because it deletes the tenant's data.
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
|Capsule and capsule-proxy|`apps/capsule.yaml`, `platform/capsule/values.yaml`|
|Capsule Tenant, baseline, namespace policy|`charts/tenant/templates/{tenant,baseline,namespace-policy}.yaml`|
|What a tenant may do inside its namespaces|`platform/rbac/tenant-workloads.yaml`|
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
