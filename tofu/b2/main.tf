# B2 keys of the platform's backup consumers. Each key is restricted to the
# 2143-labs-public-argo bucket and the consumer's own prefix, and is written
# straight into platform OpenBao with the two names every consumer's
# ExternalSecret reads. Run through scripts/tofu-b2.sh; never by hand.
# Rotate one: scripts/tofu-b2.sh apply -replace='b2_application_key.consumer["<name>"]'
provider "b2" {}

provider "vault" {
  address          = "https://bao.cloud.2143.me"
  skip_child_token = true # the tofu-b2 role's 15-minute token cannot create children
}

data "b2_bucket" "argo" {
  bucket_name = "2143-labs-public-argo"
}

locals {
  consumers = {
    # PBM lists with its bare `prefix: mongo`; a key restricted to "mongo/"
    # would refuse that listing.
    mongo   = { key_name = "platform-mongo-pbm", name_prefix = "mongo", path = "mongo/b2" }
    openbao = { key_name = "platform-openbao-snapshots", name_prefix = "openbao/", path = "openbao/b2-snapshots" }
    cnpg    = { key_name = "platform-cnpg-barman", name_prefix = "cnpg/platform/", path = "cnpg-system/b2" }
    # k3s etcd snapshots (--etcd-s3-folder=etcd). k3s reads it from agenix platform-etcd-s3.env.age, not ESO: the snapshot key must work while the cluster is down.
    # No slash, as for mongo: k3s lists with its bare folder name, and "etcd/" refused that ("not entitled"), so nothing was pruned.
    etcd = { key_name = "platform-k3s-etcd", name_prefix = "etcd", path = "kube-system/b2-etcd" }
    # Tenant sunspot's Postgres; the tenant reads the copy in tenant_db_backup below.
    cnpg_sunspot = { key_name = "platform-cnpg-sunspot", name_prefix = "cnpg/sunspot/", path = "cnpg-system/b2-sunspot" }
  }
}

resource "b2_application_key" "consumer" {
  for_each = local.consumers
  key_name = each.value.key_name
  # listAllBucketNames: B2 requires it on bucket-restricted keys for S3 SDKs
  # (ListBuckets/HeadBucket). Changing this list replaces every key.
  capabilities = ["listBuckets", "listAllBucketNames", "listFiles", "readFiles", "writeFiles", "deleteFiles"]
  bucket_ids   = [data.b2_bucket.argo.bucket_id]
  name_prefix  = each.value.name_prefix

  lifecycle {
    precondition {
      condition     = data.b2_bucket.argo.bucket_type == "allPrivate"
      error_message = "2143-labs-public-argo is not allPrivate: backups written with these keys would be world-readable."
    }
  }
}

resource "vault_kv_secret_v2" "consumer" {
  for_each = local.consumers
  mount    = "platform"
  name     = each.value.path
  data_json = jsonencode({
    AWS_ACCESS_KEY_ID     = b2_application_key.consumer[each.key].application_key_id
    AWS_SECRET_ACCESS_KEY = b2_application_key.consumer[each.key].application_key
  })
}

# A tenant's ExternalSecrets read only its own OpenBao namespace, so its backup
# key is written there too. Policy tofu-b2 names this exact path.
resource "vault_kv_secret_v2" "tenant_db_backup" {
  namespace = "t-sunspot"
  mount     = "kv"
  name      = "db-backup"
  data_json = jsonencode({
    AWS_ACCESS_KEY_ID     = b2_application_key.consumer["cnpg_sunspot"].application_key_id
    AWS_SECRET_ACCESS_KEY = b2_application_key.consumer["cnpg_sunspot"].application_key
    REGION                = "us-east-005"
  })
}
