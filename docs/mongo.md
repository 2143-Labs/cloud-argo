# MongoDB

The platform's workload database: one replica set, managed by the Percona Server
for MongoDB operator. Manifests are in `platform/mongo/`, applied by the `mongo`
Application (`apps/mongo.yaml`, sync wave 3 — the operator arrives at wave -2).

|Member|Node (as deployed 2026-12-11)|What it holds|
|---|---|---|
|`mongo-rs0-0`|`plat-home` (primary)|one 10 GiB `local-path` volume|
|`mongo-rs0-1`|`plat-bos`|one 10 GiB `local-path` volume|
|`mongo-rs0-2`|`plat-nyc`|one 10 GiB `local-path` volume|

One member per node is forced by `antiAffinityTopologyKey: kubernetes.io/hostname`,
and the third lands on `plat-home` because there are only two cloud nodes. That is
why the namespace carries `2143.me/home-allowed=true` and the replset tolerates
the `2143.me/home` taint.

## Version

`percona/percona-server-mongodb:8.0.32-14`, `crVersion: 1.23.1`. The 8.0 line is
deliberate: the DOKS server being replaced runs 9.0.8, which this operator does not
run, so the migration is a controlled downgrade proven on 2026-12-11 (a `juush`
`mongodump` restored into this image with 137,092 documents, 8 collections and 23
indexes, 0 failures).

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

Until that path is seeded the operator reports the user as pending and leaves the
replica set running.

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
  from `platform/mongo/b2` via a SecretStore in the `mongo` namespace.

Enabling backup adds a `backup-agent` sidecar to every mongod pod, so the members
roll once, one at a time within the PDB.

**Before the backup block is applied, the `mongo-b2` Secret must exist.** A
`credentialsSecret` that does not exist stops the mongod pods from being created
at all, which is why the storage and the CR reference are separate changes.

Check it:

```sh
kubectl -n mongo exec mongo-rs0-0 -c backup-agent -- pbm status
kubectl -n mongo exec mongo-rs0-0 -c backup-agent -- pbm list
```

## TLS from inside the cluster

The set runs PSMDB's default `tls.mode: preferSSL`, so it accepts both TLS and
plaintext, and the operator's own connection string (`mongo-databaseadmin-conn-str`)
carries `tls=true`. That TLS path does not work from a pod: clients that present
the CA are closed by the server mid-handshake, measured 2026-12-11 with
`mongosh` (with and without `--norc`), `mongosh --tlsCAFile=/etc/mongodb-ssl/ca.crt`
and `mongodump --ssl --sslCAFile=/etc/mongodb-ssl/ca.crt`, all against
`mongo-rs0-0`. The same connection string with `tls=true` removed connects on the
first try, which is why `scripts/cutover-juush.sh` strips it for its one-shot
restore inside the cluster network.

Consequence for anything that connects from a pod — the app included: its URI
must be smoke-tested before the cutover. If a driver hits the same wall, the URI
for in-cluster consumers drops `tls=true` rather than adding a CA file that the
server rejects.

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
     allowUnsafeConfigurations: true   # one member is not HA; the operator refuses otherwise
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

   The cutover-time reference for `juush` is **137,092 documents, 8 collections,
   23 indexes** (2026-12-11). A restore of that backup must reproduce those three
   numbers; drift since then is expected and is why the freeze happens first.

5. Delete the `mongo-drill` namespace and its volumes.
