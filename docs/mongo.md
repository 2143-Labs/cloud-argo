# MongoDB

The platform's workload database: one replica set, managed by the Percona Server
for MongoDB operator. Manifests are in `platform/mongo/`, applied by the `mongo`
Application (`apps/mongo.yaml`, sync wave 3 — the operator arrives at wave -2).

|Member|Node (as deployed 2026-12-11)|What it holds|
|---|---|---|
|`mongo-rs0-0`|`plat-home`|one 10 GiB `local-path` volume|
|`mongo-rs0-1`|`plat-bos`|one 10 GiB `local-path` volume|
|`mongo-rs0-2`|`plat-nyc`|one 10 GiB `local-path` volume|

One member per node is forced by `antiAffinityTopologyKey: kubernetes.io/hostname`,
and the third lands on `plat-home` because there are only two cloud nodes. That is
why the namespace carries `2143.me/home-allowed=true` and the replset tolerates
the `2143.me/home` taint.

## Version

`percona/percona-server-mongodb:8.0.32-14`, `crVersion: 1.23.1`. The 8.0 line is
deliberate: the DOKS server it replaced ran 9.0.8, which this operator does not
run, so the migration was a controlled downgrade. It was proven on 2026-12-11 and
done for real at the cutover on 2026-12-20: a `juush` `mongodump` restored into
this image with 137,384 documents, 8 collections and 23 indexes.

`upgradeOptions.apply: disabled` — the operator may roll a member to apply a spec
change but will never start a server-version upgrade on its own. Changing `image`
is the only way the version moves.

## Access

The application user is in `spec.users`: `john2143` (auth source `admin`) with
`readWrite` on `juush`, which is the only application database. Its password is
never in git — it comes from OpenBao (`platform/mongo/appuser`) through the
`mongo-appuser` ExternalSecret:

```
mongodb://john2143:<password>@mongo-rs0.mongo.svc.cluster.local:27017/?authSource=admin&replicaSet=rs0
```

The platform app gets that URI from `platform/john2143/mongo`, a copy of the same
password. The `john2143` namespace's OpenBao role can only read its own subtree;
`scripts/bao-seed-platform.sh john2143-mongo` refreshes the copy.

The home cluster's `john2143-com` and Temporal worker reach the set from outside:
home DNS → `wg-home` → `mongo-wg-proxy` on the voters (ports 30017–30019) → one
member each. Their URI names the `mongo-rs0-N.wg.2143.me` hosts with `tls=true`,
because mongod picks the `wg` split horizon from the TLS SNI. The full path is in
[cluster.md](cluster.md#juush-john2143com).

## Backups

Percona Backup for MongoDB (PBM, `2.15.0`) writes to the B2 bucket the OpenBao
snapshots already use, under its own prefix:

```
s3://2143-labs-public-argo/mongo
```

- **Nightly logical dump**, `0 3 * * *` (UTC), seven kept; the operator deletes
  older ones from the bucket (`retention.deleteFromStorage: true`).
- **Point-in-time**: oplog slices every 10 minutes (`backupOptions.oplogSpanMin`),
  so a restore point is minutes old rather than a day. The usable window is the
  oplog's own length, which is not sized here.
- Credentials: `mongo-b2` (keys `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`),
  from `platform/mongo/b2` via a SecretStore in the `mongo` namespace. The B2
  key and that entry are owned by `tofu/b2` ([openbao.md](openbao.md#b2-keys-tofub2));
  rotate it there, never by hand.

Enabling backup adds a `backup-agent` sidecar to every mongod pod, so the members
roll once, one at a time within the PDB.

**The `mongo-b2` Secret must exist whenever the backup block is applied.** A
`credentialsSecret` that does not exist stops the mongod pods from being created
at all. That is why the key (#148) and the CR reference were separate changes. It
is also why the Secret, or `platform/mongo/b2`, must never be deleted while
`spec.backup` names it.

Check it:

```sh
kubectl -n mongo exec mongo-rs0-0 -c backup-agent -- pbm status
kubectl -n mongo exec mongo-rs0-0 -c backup-agent -- pbm list
```

## TLS

The members run `--tlsMode=preferTLS --clusterAuthMode=x509`, so they accept both
TLS and plaintext.

- **Before 2026-12-20**, mongod also demanded a client certificate on every TLS
  connection. That is why every TLS client that presented only the CA was closed
  mid-handshake (measured 2026-12-11 with `mongosh` and `mongodump`), while the same
  URI without `tls=true` worked.
- **Now** `replsets[].configuration` sets
  `net.tls.allowConnectionsWithoutCertificates: true`. TLS without a client
  certificate is no weaker than the plaintext connections `preferTLS` already
  accepts, and SCRAM still authenticates every user.

Who uses what:
- **In-cluster clients** (the platform app, `scripts/cutover-juush.sh`) connect in
  plain, so their URIs carry no `tls=true`. The operator's own
  `mongo-databaseadmin-conn-str` has `tls=true`; the cutover script strips it.
- **Home clients** must use TLS, because the SNI selects the `wg` horizon. The
  server certificate does not name the `wg.2143.me` hosts, so their URI also sets
  `tlsAllowInvalidCertificates=true`.

## Restore drill

Required for the cutover card, and again whenever the storage, the image or the
restore path changes. It restores into a throwaway cluster so the live set is
never a target.

1. Note what to restore: `pbm list` on a running member (nightly name, or the
   `latestRestorableTime` from `pbm status --out json` for a point in time).
2. Create the scratch cluster by hand — not through Argo — as a **one-member**
   `PerconaServerMongoDB` named `mongo-drill` in a `mongo-drill` namespace, with
   the same `image` and `crVersion`, and this storage block:

   ```yaml
   spec:
     unsafeFlags:
       replsetSize: true   # one member is not HA; the operator refuses otherwise
     backup:
       enabled: true
       image: percona/percona-backup-mongodb:2.15.0
       storages:
         b2:
           type: s3
           s3:
             bucket: 2143-labs-public-argo
             prefix: mongo
             region: us-east-005
             endpointUrl: https://s3.us-east-005.backblazeb2.com
             credentialsSecret: mongo-b2   # copy the Secret into this namespace first
   ```

3. Restore into it. A restore with no `backupName` reads the backup out of the
   storage described in `backupSource`, and takes the backup's name from the last
   path segment of `destination` — so `destination` must end in the name
   `pbm list` printed:

   ```yaml
   apiVersion: psmdb.percona.com/v1
   kind: PerconaServerMongoDBRestore
   metadata:
     name: drill
     namespace: mongo-drill
   spec:
     clusterName: mongo-drill
     backupSource:
       type: logical
       destination: s3://2143-labs-public-argo/mongo/<name pbm list printed>
       s3:
         bucket: 2143-labs-public-argo
         prefix: mongo
         region: us-east-005
         endpointUrl: https://s3.us-east-005.backblazeb2.com
         credentialsSecret: mongo-b2
     # point in time, optional (the operator's own example uses this format):
     # pitr:
     #   type: date
     #   date: "2026-12-12 06:30:00"
   ```

   Watch it: `kubectl -n mongo-drill get psmdbrestore drill -o jsonpath='{.status.state}'`.

4. Verify the restored data matches what was expected at that backup:

   ```sh
   kubectl -n mongo-drill exec mongo-drill-rs0-0 -- mongosh -u <admin> -p <pass> --quiet juush --eval '
     const c = db.getCollectionNames().sort();
     print("collections", c.length);
     print("indexes", c.map(n => db.getCollection(n).getIndexes().length).reduce((a,b)=>a+b,0));
     print("docs", c.map(n => db.getCollection(n).countDocuments()).reduce((a,b)=>a+b,0));'
   ```

   Compare against the live set at the backup's time. The cutover reference
   (2026-12-20 04:15Z) is **137,384 documents, 8 collections, 23 indexes**. The
   collection and index counts change only when the app adds or drops one. The
   document count grows with every upload, so compare it with
   `countDocuments()` on the live primary for documents older than the backup's
   start time.

5. Delete the `mongo-drill` namespace and its volumes.
