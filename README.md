# cloud-argo

GitOps for the 2143 platform cluster (`cloud.2143.me`): three k3s voters (`plat-bos`, `plat-nyc`, `plat-home`).
Argo CD in the cluster syncs this repo. Platform services live in their own namespaces; friends get tenants
(`tenants/<name>.yaml`).

Bootstrap and operator docs land with the baseline.
