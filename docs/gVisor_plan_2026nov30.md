# gVisor on the home cluster

**Status:** plan, nothing implemented · **Date:** 2026-11-30 · **Target:** the `argo` cluster
(home, `*.john2143.com` / `*.2143.me`), not `cloud.2143.me`

This lives in `cloud-argo/docs` because the platform docs and the working reference
implementation are here: the cloud cluster already runs gVisor for tenants
([tenancy.md](tenancy.md), `platform/policy/`). The home cluster has no sandbox layer at all.
This plan ports the pattern, not the policy — the two clusters have different trust shapes, and
copying the tenant policies verbatim would break Home Assistant and Frigate.

**Related:** [cluster.md](cluster.md) for the cloud cluster layout, [tenancy.md](tenancy.md) for
the tenant isolation model this borrows from. Home-side files live in the `argo` and `dotfiles`
repositories.

---

## 1. The problem

The home cluster is **authorship-trusted but input-untrusted**. Nothing on it is hostile, but
roughly a dozen public hostnames route into third-party application images that parse
attacker-controlled bytes, and four PR-preview AppSets deploy unreviewed branch code into the
production cluster. A memory-safety or logic bug in one of those is a shell inside a container.
The question gVisor answers is what that shell reaches next.

What it reaches today, on a shared-kernel cluster:

| Asset | Reached by |
|---|---|
| `/var/lib/rancher/k3s` on every node | cluster-admin credentials |
| Longhorn volumes | every PVC in the cluster, unencrypted |
| `external-secrets` service account | OpenBao, registry, mail, DNS credentials |
| Home Assistant (privileged, `/dev/ttyUSB0`) | locks, cameras, alarm |
| The home LAN itself | the nodes sit next to the router and the storage |

gVisor does not stop the initial compromise. It removes the workload's direct reach to the host
kernel, so an app exploit has to also defeat the Sentry and the Sentry's seccomp wall before any
of the above is in play.

### What gVisor does not cover

Stated explicitly so this plan is not oversold:

- **Privileged pods and device passthrough** — Home Assistant, Frigate, the CI runners, Longhorn,
  Alloy, CrowdSec. These cannot run under `runsc` at all.
- **CPU side channels** — Spectre-class attacks are out of scope by design (gVisor's own docs).
- **Resource exhaustion** — still cgroups.
- **Exploits inside the workload** — the attacker gets exactly the permissions the sandbox
  grants, and no less.
- **The control plane** — a compromised containerd or Argo CD is above the sandbox.

---

## 2. Current state

### Cloud cluster (`cloud-argo`, k3s v1.36.6+k3s1) — already done

| Piece | Where |
|---|---|
| `RuntimeClass` `gvisor` → handler `runsc` | `platform/policy/runtimeclass.yaml` |
| Mutating policy injects `gvisor` into every tenant pod | `platform/policy/tenant-runtimeclass.yaml` |
| Validating policy refuses any other runtime class | `platform/policy/tenant-runtimeclass-required.yaml` |
| Namespace label the policies key on | `2143.me/tenant`, set by `charts/tenant/templates/namespaces.yaml` |
| containerd handler on every node | `dotfiles/nixos/platform/gvisor.nix` (imported at `flake.nix:179`) |
| Argo CD wiring, sync wave −6 | `apps/policy.yaml` |

### Home cluster (`argo`) — nothing

Verified 2026-11-30 against the `argo` working tree:

| Check | Result |
|---|---|
| `RuntimeClass` / `runtimeClassName` in any workload | none (only CRD schema text in `workloads/temporal-worker-controller/crds.yaml`) |
| gVisor handler on the nodes | none; `dotfiles/nixos/platform/gvisor.nix` is imported only for the cloud platform flake |
| `seccompProfile` in workload manifests | `openbao` and `temporal` only; everything else runs unconfined |
| Pod Security Admission labels | 3 namespaces, all `baseline`: `apps/aross-files-base.yaml:25`, `apps/odoo-aross.yaml:60`, `apps/odoo-labs.yaml:61` |
| NetworkPolicy | 7 hand-audited namespace files in `workloads/network-policies/`; `00-pattern.yaml` documents the rest as default-allow |
| Namespace spread | 262 `namespace: default` references — most apps share one namespace |
| k3s version | v1.35.x (from `dotfiles/nixos/big-configuration.nix:19` and `argo/docs/` plans) |

The last two rows drive the design: **the cluster is not namespace-partitioned**, so a
namespace-wide activation would sandbox privileged pods too.

---

## 3. Design decisions

### D1 — One `RuntimeClass`, installed on every node

Same shape as cloud: `name: gvisor`, `handler: runsc`. Cluster-scoped, harmless to create before
the runtime exists — a pod that asks for a handler the node lacks stays `Pending` with a
`RuntimeHandler ... not supported` event rather than silently running under `runc`.

Default platform is `systrap`, which needs no `/dev/kvm` and works inside a VM. Do not set
`--platform=kvm` for now: the home nodes share hardware with Frigate's GPU work and nested
virtualisation is a documented source of trouble.

### D2 — Opt-in by label, not blanket

The cloud cluster sandboxes every tenant pod because tenants run nothing but ordinary processes.
The home cluster runs six workloads that are privileged or device-bound (§4). A blanket policy
would wedge them.

Two opt-in surfaces, both owned by the platform:

- **Namespace label** `2143.me/sandbox: "true"` — for the isolated namespaces (previews,
  mattermost, matrix, stalwart, aross-files, pocket-id).
- **Pod label** `2143.me/sandbox: "true"` — for anything that must stay in `default`.

A pod that carries either gets `runtimeClassName: gvisor` injected.

### D3 — Mutate plus validate, as a pair

One mutating policy alone is not enough: a manifest that sets `runtimeClassName: runc` explicitly
would sidestep it. One validating policy alone cannot cover charts you cannot edit. So the pair:

1. `sandbox-runtimeclass` (MutatingAdmissionPolicy) fills in `gvisor` when the field is unset.
2. `sandbox-runtimeclass-required` (ValidatingAdmissionPolicy) refuses any other value, so the
   mutation cannot be sidestepped and a regression fails loudly at admission instead of quietly
   running unconfined.

**API version:** `MutatingAdmissionPolicy` is `v1` in 1.36 and `v1beta1` in 1.34–1.35. Cloud
uses `v1`. The home cluster is on 1.35, so this plan **assumes `v1beta1`** — confirm in Phase 0
and use whichever the API server serves.

### D4 — Explicit `runtimeClassName` in charts we own

For `workloads/steam-lobby-preview`, `rots-web`, `dino-dash`, `moss-and-wool` and the other local
charts, set `runtimeClassName: gvisor` in the pod template directly. The policy is the guardrail
for third-party charts and for accidental omission, not the primary mechanism. Explicit wins
because it survives a policy misconfiguration.

### Rejected alternatives

| Option | Why not |
|---|---|
| Blanket namespace sandbox on `default` | Breaks HA, Frigate, Alloy, CrowdSec, Longhorn on admission |
| Kyverno / OPA Gatekeeper | A new controller and CRDs for one job that native admission policy already does |
| Kata / Cloud Hypervisor microVMs | Stronger isolation, but a per-pod VM, a node runtime rework, and ~250 mCPU/130 MiB fixed per pod. Worth its own plan if the app tier ever holds genuinely untrusted tenants |
| Sandbox the CI runners | Impossible: DinD needs `privileged`. Separate node or separate cluster — a different project |

---

## 4. Workload classification

### Sandbox candidates — ordinary processes, no devices

| Workload | Namespace | Why it qualifies |
|---|---|---|
| `steam-lobby-preview`, `rots-web-preview`, `dino-dash-preview`, `status-design-preview` | `*-pr-<N>` | unreviewed branch code, public routes, ephemeral |
| `mattermost` | `mattermost` | public, third-party image |
| `tuwunel`, `element-web` | `matrix` | public, third-party images |
| `stalwart`, `bulwark` | `stalwart` | public mail surface |
| `vikunja` | `default` | public |
| `seafile` | `default` | public, upload-heavy |
| `odoo` (labs, aross) | `default` | public, third-party image |
| `big-oil`, `balabusta`, `moss-and-wool`, `dino-dash`, `steam-lobby`, `rots-web` | per-app | public, our code |
| `casual-docs` / `aross-files` | `aross-files` | public |
| `litellm`, `grafana` | `default` / `observability` | internal, still network-reachable |
| `easyappointments` (booking), `asciinema` | `default` | public |

### Excluded — cannot run under gVisor

| Workload | Blocking feature | Evidence |
|---|---|---|
| `home-assistant` | `privileged: true` + hostPath `/dev/ttyUSB0` | `argo/workloads/home-assistant/home-assistant-deployment.yaml:38,46,59` |
| `frigate` | `nvidia.com/gpu: 1` + hwaccel device access | `argo/workloads/frigate/deployment.yaml:46` |
| `matter-server` | `hostNetwork: true` (allowed but defeats the point) | `argo/workloads/home-assistant/matter-server-deployment.yaml:19` |
| `arc-runners` | DinD sidecar with `privileged: true` | `argo/apps/ci/arc-runners.yaml:53` |
| `longhorn`, `nvidia-device-plugin` | privileged by design | — |
| `alloy`, `crowdsec-agent` | hostPath log/state access | `workloads/alloy/values-prod.yaml:808`, `workloads/crowdsec-agent/agent-daemonset.yaml:188` |
| `seaweedfs`, `vpn-endpoints` | hostPath by design | `workloads/seaweedfs/volume.yaml:44`, `workloads/vpn-endpoints/templates/deployment.yaml:313` |
| `zot`, `docker-registry` | storage path assumptions; low value | — |

### Deferred

Anything in `default` that shares a namespace with a privileged pod. Sandboxing it needs either a
pod-level label (D2) or a namespace split first. Prefer the pod label for the first pass;
namespace splitting is a separate, larger cleanup.

---

## 5. Phases

### Phase 0 — Preflight (read-only)

Confirm before writing anything:

```fish
# on a home node
sudo k3s kubectl version
sudo k3s kubectl api-resources | grep -i admissionpolicy     # v1 or v1beta1?
sudo k3s kubectl explain mutatingadmissionpolicy | head -3
uname -r                                                      # gVisor needs Linux 5.6+
nix eval --raw .#nixosConfigurations.closet.config.system.nixos.version   # from dotfiles
```

Also confirm the nixpkgs option name for the containerd template. Cloud uses
`services.k3s.containerdConfigTemplateV3` (k3s 1.36). On the home pin it may be
`containerdConfigTemplate`. Check with `nixos-option services.k3s | grep -i containerd`.

**Exit criteria:** API version known, kernel ≥ 5.6, option name known, node list known.

---

### Phase 1 — Baseline hardening (do this first; cheapest win)

This is not gVisor and it is not optional. It closes the realistic threat — mass-scanned
exploitation of a known-vulnerable public app — for every workload, including the privileged
ones gVisor cannot touch.

**Change:**

1. `seccompProfile: { type: RuntimeDefault }` on every workload pod template that does not have
   one. Start with the public tier: seafile, vikunja, mattermost, odoo, bulwark, stalwart,
   big-oil, balabusta, moss-and-wool, dino-dash, steam-lobby, rots-web, casual-docs.
2. Raise Pod Security Admission from `baseline` to `restricted` on the three labelled namespaces,
   and add `restricted` labels to the isolated ones (`mattermost`, `matrix`, `stalwart`,
   `aross-files`, `pocket-id`).
3. `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]` alongside, where the app
   tolerates it.

**Verify:** `kubectl get pod -o jsonpath` for `seccompProfile.type` across the namespace; confirm
no pod is `PrivilegeEscalation`-allowed outside the exclusion list.

**Rollback:** revert the manifest commit; Argo CD self-heals back.

---

### Phase 2 — Node runtime (dotfiles)

**Change:** add `nixos/modules/gvisor.nix`, modeled on `nixos/platform/gvisor.nix`:

```nix
# runsc as an extra containerd runtime on the home k3s nodes.
# The RuntimeClass in argo lands the name; this module makes the handler exist.
{pkgs, ...}: {
  systemd.services.k3s.path = [pkgs.gvisor];
  environment.systemPackages = [pkgs.gvisor];

  services.k3s.containerdConfigTemplateV3 = ''
    {{ template "base" . }}

    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc]
      runtime_type = "io.containerd.runsc.v1"
  '';
}
```

Import it in `dotfiles/flake.nix` beside the existing `./nixos/modules/k3s-server.nix` and
`./nixos/modules/k3s-agent.nix` imports, for every node that can schedule a sandboxed pod.

**Operational warning:** changing the containerd template restarts containerd, which restarts
every pod on the node. Roll one node at a time, drain first, and wait for Longhorn replicas to
rebuild before moving to the next. On a single-node-at-a-time cadence this is several restarts of
the whole cluster's worth of pods — schedule it, do not do it during a maintenance window you
care about.

**Verify, on each node:**

```fish
sudo k3s crictl info | grep -A2 runsc
```

**Rollback:** revert the dotfiles commit and `nixos-rebuild switch` the node back. No cluster
object depends on the handler existing.

---

### Phase 3 — Cluster objects (argo)

**Change:** `workloads/policy/runtimeclass.yaml` (plain YAML, no Helm — same as cloud) plus
`apps/policy.yaml` at sync wave `-6`.

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: gvisor
handler: runsc
```

Mutation, `v1beta1` assumed (see D3):

```yaml
apiVersion: admissionregistration.k8s.io/v1beta1
kind: MutatingAdmissionPolicy
metadata:
  name: sandbox-runtimeclass
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: sandbox-opted-in
      expression: >-
        (has(namespaceObject.metadata.labels) &&
         '2143.me/sandbox' in namespaceObject.metadata.labels &&
         namespaceObject.metadata.labels['2143.me/sandbox'] == 'true') ||
        (has(object.metadata.labels) &&
         '2143.me/sandbox' in object.metadata.labels &&
         object.metadata.labels['2143.me/sandbox'] == 'true')
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: >-
          Object{ spec: Object.spec{ runtimeClassName: "gvisor" } }
---
apiVersion: admissionregistration.k8s.io/v1beta1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: sandbox-runtimeclass
spec:
  policyName: sandbox-runtimeclass
```

Validation, the other half:

```yaml
apiVersion: admissionregistration.k8s.io/v1beta1
kind: ValidatingAdmissionPolicy
metadata:
  name: sandbox-runtimeclass-required
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: sandbox-opted-in
      expression: >-
        (has(namespaceObject.metadata.labels) &&
         '2143.me/sandbox' in namespaceObject.metadata.labels &&
         namespaceObject.metadata.labels['2143.me/sandbox'] == 'true') ||
        (has(object.metadata.labels) &&
         '2143.me/sandbox' in object.metadata.labels &&
         object.metadata.labels['2143.me/sandbox'] == 'true')
  validations:
    - expression: >-
        has(object.spec.runtimeClassName) &&
        object.spec.runtimeClassName == 'gvisor'
      message: >-
        pods labelled 2143.me/sandbox=true must run under runtimeClassName gvisor;
        do not set a different class
---
apiVersion: admissionregistration.k8s.io/v1beta1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: sandbox-runtimeclass-required
spec:
  policyName: sandbox-runtimeclass-required
  validationActions: [Deny]
```

CREATE only, as in cloud: `runtimeClassName` is immutable after creation and an UPDATE policy
would refuse status-carrying updates for no gain.

**Verify:** with the handler present, a pod in an unlabelled namespace is untouched; the same pod
with the label gets `runtimeClassName: gvisor`.

**Rollback:** delete the three policy objects. Existing pods keep their runtime class; new pods
go back to `runc`.

---

### Phase 4 — Canary, then previews

Start where the code is least trusted and the blast radius is smallest.

1. Label `steam-lobby-pr-<N>` (or the `status-design-preview` namespace, which is quieter) with
   `2143.me/sandbox: "true"`.
2. Deploy and verify: `uname -r` inside the pod reports the gVisor kernel, the app serves, and the
   CNPG database connection still works (PVC bind-mounts are supported; in-sandbox `mount` of a
   block device is not).
3. Roll the remaining three preview AppSets by adding the label to the namespace template in
   `workloads/<app>-preview/templates/namespace.yaml`.

**Verify per namespace:** readiness, the health endpoint, and the DB round-trip. Break the canary
deliberately (a pod that calls `io_uring_setup` or reads `/proc/self/pagemap`) to confirm the
sandbox is real and not just a label.

**Rollback:** remove the label, delete the pods. No data migration involved — previews are
disposable by construction.

---

### Phase 5 — Public application tier

One workload at a time, in this order (least coupled first):

`vikunja` → `bulwark` → `mattermost` → `tuwunel`/`element-web` → `stalwart` → `odoo` →
`seafile` → `big-oil`/`balabusta`/`moss-and-wool`/`dino-dash`/`steam-lobby`/`rots-web`.

For each: set `runtimeClassName: gvisor` in the pod template (D4), watch latency for a week,
then move on. `odoo` and `seafile` are the ones to watch — both are I/O-heavy, and gVisor's
documented cost lands hardest on syscall-bound work. Seafile's upload path is the most likely to
regress; benchmark a folder listing and a large upload before and after.

**Verify per workload:** p95 latency from Grafana against the week before; error rate; one
functional smoke test through the public URL.

**Rollback:** remove the field, Argo CD syncs, deployment rolls. Trivial and reversible per
workload — that is the reason for one-at-a-time.

---

### Phase 6 — CI guard

Follow the existing pattern (`scripts/validate-gateway-certs.sh`, `argo/policies/edge.yaml`):
add a check that any manifest in the sandboxed set carries `runtimeClassName: gvisor`, and that no
manifest sets a different class in a labelled namespace. Wire it into `.github/workflows/` beside
the existing validators so a regression fails the PR instead of reaching the cluster.

---

## 6. Verification matrix

| Phase | Check | Pass condition |
|---|---|---|
| 0 | `kubectl api-resources \| grep admissionpolicy` | API version recorded |
| 1 | `kubectl get pod -o jsonpath='{.spec.securityContext.seccompProfile.type}'` | `RuntimeDefault` on every non-excluded pod |
| 2 | `sudo k3s crictl info \| grep runsc` | handler present on every schedulable node |
| 2 | `sudo k3s crictl run … busybox` under `runsc` | runs and exits 0 |
| 3 | create a labelled pod in an unlabelled namespace, and vice versa | only the labelled one is mutated |
| 3 | create a labelled pod with `runtimeClassName: runc` | rejected by admission |
| 4 | `kubectl exec … -- uname -r` in a preview pod | gVisor kernel string, not the host's |
| 5 | Grafana p95 before/after per workload | no regression beyond the agreed threshold |
| 6 | open a PR that drops the field | CI fails |

---

## 7. Risks

| Risk | Mitigation |
|---|---|
| containerd restart drops every pod on the node during Phase 2 | one node at a time, drained, Longhorn replicas healthy before continuing |
| A third-party chart cannot set `runtimeClassName` | pod label + mutation policy (D2) |
| Pod stuck `Pending` on a node without the handler | handler installed on every node; `RuntimeHandler not supported` is visible in events, not silent |
| Pod on `default` gets sandboxed by accident | policy is opt-in only; `default` is never namespace-labelled |
| Odoo/Seafile performance regression | one-at-a-time rollout, measured per workload, trivially reverted |
| Weekly gVisor releases, no LTS | pin in `dotfiles`, track with renovate, treat >2 weeks stale as a vulnerability window |
| Someone reads this as "home is now safe" | §1's "what it does not cover" is the load-bearing section |

---

## 8. Open questions

1. **Home k3s is 1.35** — is `MutatingAdmissionPolicy` served as `v1beta1` there, and is the
   feature gate on by default? (Phase 0 answers this. If it is unavailable, the fallback is
   explicit `runtimeClassName` in every manifest plus the validating policy only, which still
   catches regressions.)
2. **Which nodes can schedule sandboxed pods?** gVisor must be installed wherever one can land.
   If `pite`/`arch` are constrained, a `nodeSelector` is the alternative to installing everywhere.
3. **Is `default` worth splitting?** Moving the public apps into their own namespaces would let
   the namespace label do the work and make §4's "Deferred" list go away. Bigger change, better
   end state.
4. **Does anything in the public tier open `/dev/kvm`, `/dev/fuse`, or a CUSE node?** Anything that
   does is out of scope for gVisor — those are exactly the seams behind `CVE-2026-96812`.

---

## 9. Out of scope

- The CI runners. `privileged` DinD cannot be sandboxed; that needs node or cluster separation and
  deserves its own plan.
- Home Assistant and Frigate. Both are privileged/device-bound; they need device-level hardening
  and network segmentation instead, not a runtime class.
- MicroVM isolation (Kata, Cloud Hypervisor) as an alternative or addition.
- Any change on `cloud.2143.me`, which already has this.
