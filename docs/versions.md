# Versions

Pinned versions of everything this repo deploys. Each area appends its own rows;
the source column is the chart repo or release URL that was checked when the pin
was made. Bump deliberately: Gateway API CRDs and cert-manager are synced by the
same Applications that serve traffic.

| Component | Chart / app version | Source |
|---|---|---|
| Argo CD | app v3.5.2 (vendored `install.yaml`) | https://github.com/argoproj/argo-cd/releases/tag/v3.5.2 |
| image-bumper (`platform/image-bumper`, CronJob in `argocd`) | reuses the Argo CD image, `quay.io/argoproj/argocd:v3.5.2` — no image of its own | https://github.com/argoproj/argo-cd/releases/tag/v3.5.2; bump it with the row above |
| Gateway API CRDs | v1.7.0, standard channel | https://github.com/kubernetes-sigs/gateway-api/tree/v1.7.0/config/crd/standard |
| cert-manager | chart v1.21.3 / app v1.21.3 | https://charts.jetstack.io |
| Traefik | chart 43.2.0 / app v3.8.2 (`image.tag` override; chart default v3.8.1) | https://traefik.github.io/charts |
| whoami | v1.12.0 | https://github.com/traefik/whoami/releases/tag/v1.12.0 |
| `charts/tenant` (local Helm chart) | chart 0.1.0, `kubeVersion >=1.31.0-0` | this repository, `charts/tenant/Chart.yaml` |
| Admission policy API (`ValidatingAdmissionPolicy`, `MutatingAdmissionPolicy` `v1`), `RuntimeClass` `node.k8s.io/v1` | k3s v1.36.6+k3s1 (server) | https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/ |
| OpenBao | chart 0.30.8 / image `quay.io/openbao/openbao:2.6.2` | https://github.com/openbao/openbao-helm |
| External Secrets Operator | chart 2.15.0 / app v2.15.0 | https://github.com/external-secrets/external-secrets/releases/tag/v2.15.0 |
| CloudNativePG operator | chart 0.29.2 / app 1.30.2 | https://github.com/cloudnative-pg/cloudnative-pg |
| Percona Server for MongoDB operator | chart 1.23.2 / app 1.23.1 (manages MongoDB `8.0.32-14`) | https://github.com/percona/percona-helm-charts |
| Percona Backup for MongoDB (PBM, `spec.backup.image`) | 2.15.0 | https://github.com/percona/percona-backup-mongodb/releases/tag/v2.15.0 |
| Barman Cloud plugin (CNPG-I) | chart 0.9.0 / app v0.16.0 | https://github.com/cloudnative-pg/plugin-barman-cloud |
| OpenBao snapshot agent | 0.4.4 | https://github.com/openbao/openbao-snapshot-agent/releases/tag/v0.4.4 |
| headscale | 0.29.7 | https://github.com/juanfont/headscale/releases/tag/v0.29.7 |
| LiveKit (Fluxer voice, `platform/livekit`) | image `livekit/livekit-server:v1.14.0@sha256:b0d5e14b41154c43a4b0128f58f82be2aa2ed1eaddbc4bb9aec2913b4fc23df2` (the v1.14.0 index digest) | https://github.com/livekit/livekit/releases/tag/v1.14.0 |
| traefik-crds | chart 1.18.0 (traefik.io CRDs only) | https://traefik.github.io/charts |
| deSEC DNS-01 webhook | chart 0.0.1 / image `ghcr.io/2143-labs/cert-manager-webhook-desec:64ff8a288f7a04386ddfa917224e263589e8b74c` (chart and image pinned to the same commit) | https://github.com/2143-Labs/cert-manager-webhook-desec/commit/64ff8a288f7a04386ddfa917224e263589e8b74c |
| native DNS-01 webhook (`apps/native-webhook.yaml`, `solver: native-txt`) | chart 0.0.1 / image `ghcr.io/2143-labs/cert-manager-webhook-desec:64ff8a288f7a04386ddfa917224e263589e8b74c` (same fork as the deSEC webhook; chart and image pinned to the same commit) | https://github.com/2143-Labs/cert-manager-webhook-desec/commit/64ff8a288f7a04386ddfa917224e263589e8b74c |
| zot (tenant registries, `charts/tenant` `registry`) | `ghcr.io/project-zot/zot-minimal:v2.1.23@sha256:59cb5740832970818903c5ce104425762664c7880835ee566506aad397cd3458` (linux/amd64) | https://github.com/project-zot/zot/releases/tag/v2.1.23 |
| Python (registry cleaner sidecar) | `gcr.io/distroless/python3-debian13:nonroot@sha256:72de1dda9d4c52c370e2ef2d93c28e3e1a8193c92058b7dfa42bace38a83d114` (index; Python 3.13, user 65532) | https://gcr.io/v2/distroless/python3-debian13/manifests/nonroot (registry API, checked 2026-12-02) |
| KEDA | chart 2.21.1 / app 2.21.1 | https://kedacore.github.io/charts |
| KEDA HTTP add-on | chart 0.16.0 / app 0.16.0 | https://kedacore.github.io/charts |
| node-exporter | image `quay.io/prometheus/node-exporter:v1.13.1` | https://github.com/prometheus/node-exporter/releases/tag/v1.13.1 |
| kube-state-metrics | chart 9.1.1 / app 2.20.0 | https://prometheus-community.github.io/helm-charts |
| Alloy | chart 1.16.0 / app v1.22.0 | https://grafana.github.io/helm-charts |
| CrowdSec (LAPI, AppSec, agent) | chart 0.24.3 / image `crowdsecurity/crowdsec:v1.8.3` (`image.tag` override; chart appVersion v1.8.2) | https://github.com/crowdsecurity/crowdsec/releases/tag/v1.8.3 |
| busybox (Traefik `plugin-copy` init container) | 1.38.0 | https://hub.docker.com/_/busybox |
| static-web-server (`platform/landing`) | `joseluisq/static-web-server:2.44.3` | https://github.com/static-web-server/static-web-server/releases/tag/v2.44.3 |
| CrowdSec Traefik bouncer plugin (`platform/traefik-plugin`) | v1.8.4 = `260caf88f0a70d74b3503678560c77f60f8c3b82`, tarball sha256 `de89108838a79be3fc58ee9827ad04c4cf244a70454e6f5c96946faa0fab23fc` (46 entries; rebuild: extract the commit's archive, then `tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=u+rwX,go+rX,go-w --exclude=./examples --exclude=./tests --exclude=./.github --exclude='*_test.go' -C <src> -cf - . \| gzip -n -9`) | https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin/releases/tag/v1.8.4 |
