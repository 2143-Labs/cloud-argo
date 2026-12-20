#!/usr/bin/env bash
# Move the `juush` database from the single-member DOKS Mongo to the platform
# replica set, in the only order that keeps rollback possible: stop every
# writer, dump the frozen state, restore it, prove the copy, and only then
# repoint the app (card #472). The rollback is "point the app back at the old
# mongo-creds and start it", so this script never touches the old Mongo, its
# volume or DNS.
#
#   scripts/cutover-juush.sh freeze     # stop the writers, record what to restart
#   scripts/cutover-juush.sh dump       # counts + mongodump juush out of DOKS
#   scripts/cutover-juush.sh restore    # restore into the platform set, then verify
#   scripts/cutover-juush.sh verify     # re-print source vs platform counts
#   scripts/cutover-juush.sh unfreeze   # restart the writers where they were
#   scripts/cutover-juush.sh status     # read-only: replicas, dump, replica set
#   scripts/cutover-juush.sh selfcheck  # read-only: pods, tools, credentials, counts
#
# Put `--dry-run` before the command to print what would run.
#
# Credentials never reach argv or this terminal: each side's URI is read from a
# Secret into a 0600 file inside the pod, and the dump/restore tools read it with
# `--config`. Set FORCE=1 to restore into a `juush` that already has data.
set -euo pipefail
set -o pipefail

DOKS_CTX=${DOKS_CTX:-2143prod}
HOME_CTX=${HOME_CTX:-closet-as-admin}
PLATFORM_CTX=${PLATFORM_CTX:-platform-admin}
MONGO_NS=${MONGO_NS:-mongo}
DO_NS=${DO_NS:-default}
OUT=${OUT:-${TMPDIR:-/tmp}/cutover-juush}
FORCE=${FORCE:-0}

# Every deployment that writes to `juush`: the home cluster runs the API and the
# worker against the same database as the DOKS copy (through the tunnel), so a
# freeze that skips one of them is not a freeze.
FREEZE_TARGETS=(
  "$HOME_CTX default john2143-com"
  "$DOKS_CTX default john2143-com"
)
# Temporal creates one Deployment per worker build id (john2143-com-worker-<n>):
# discover them by label instead of pinning a build number.
while IFS= read -r w; do
  [ -n "$w" ] && FREEZE_TARGETS+=("$HOME_CTX default $w")
done < <(kubectl --context "$HOME_CTX" -n default get deploy \
  -l temporal.io/deployment-name=john2143-com-worker \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
# A failed lookup must not turn into a freeze that leaves the workers running.
[ "${#FREEZE_TARGETS[@]}" -gt 2 ] \
  || { echo "error: no john2143-com-worker deployment found in $HOME_CTX/default" >&2; exit 1; }

# Each writer's replica count is owned by a controller that puts it back within
# a minute of a plain `kubectl scale`: home john2143-com by Argo (selfHeal, app
# imageserver), the worker Deployments by temporal-worker-controller (from the
# WorkerDeployment, itself synced by Argo app john2143-worker), DOKS
# john2143-com by Flux (Kustomization prod, 1m interval). The freeze pauses
# each one before scaling, and unfreeze resumes them.
HOME_ARGO_APPS=(imageserver john2143-worker)
WORKER_CR=${WORKER_CR:-john2143-com-worker}
DOKS_FLUX_KS=${DOKS_FLUX_KS:-prod}
# KEEP_DOKS_FROZEN=1 unfreeze: restart only the home writers and leave DOKS
# john2143-com at 0 with Flux suspended (after the repoint, DOKS holds the
# frozen snapshot and must not serve or write).
KEEP_DOKS_FROZEN=${KEEP_DOKS_FROZEN:-0}

DRY=0
case "${1:-}" in
  --dry-run) DRY=1; shift ;;
esac
CMD=${1:-}

STATE="$OUT/state.env"
say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
run() {
  if [ "$DRY" -eq 1 ]; then printf '  would run: %s\n' "$*"; else "$@"; fi
}

need_state() { [ -r "$STATE" ] || die "no $STATE; run freeze first"; }
frozen() {
  [ "$DRY" -eq 1 ] && { say "  (dry run: not checking the freeze)"; return 0; }
  [ -r "$STATE" ] && grep -qx 'frozen=1' "$STATE" || return 1
}

doks_mongo_pod() {
  kubectl --context "$DOKS_CTX" -n "$DO_NS" get pods -l app=mongo \
    -o jsonpath='{.items[0].metadata.name}'
}
platform_pod() {
  kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" get pods \
    -l 'app.kubernetes.io/component=mongod,app.kubernetes.io/instance=mongo' \
    -o jsonpath='{.items[0].metadata.name}'
}

# Stream a Secret value into a 0600 file inside the pod, then derive the tools'
# `--config` file from it. Neither value is printed or put on a command line.
#
# PLATFORM_IN_TLS=strip drops `tls=true` from the URI. The platform set runs
# PSMDB's default `tls.mode: preferSSL`, which accepts both, and every in-pod
# client that presents the CA (`mongosh --tlsCAFile=/etc/mongodb-ssl/ca.crt`,
# `mongodump --ssl --sslCAFile=...`) is closed by the server mid-handshake, while
# the same URI without `tls=true` connects on the first try. The connection stays
# inside the cluster network; the application keeps using its own TLS URI.
put_uri() { # <ctx> <ns> <secret> <key> <pod> <container|->
  local ctx=$1 ns=$2 secret=$3 key=$4 pod=$5 container=$6
  local script='umask 077; cat > /tmp/.juush-uri; { printf "uri: "; cat /tmp/.juush-uri; printf "\n"; } > /tmp/.juush-cfg'
  if [ -n "${PLATFORM_IN_TLS:-}" ]; then
    script='umask 077; cat > /tmp/.juush-uri; sed -i -E "s/&tls=true//g; s/[?]tls=true&/?/; s/[?&]tls=true$//" /tmp/.juush-uri; { printf "uri: "; cat /tmp/.juush-uri; printf "\n"; } > /tmp/.juush-cfg'
  fi
  local args=(kubectl --context "$ctx" -n "$ns" exec -i "$pod")
  [ "$container" != "-" ] && args+=(-c "$container")
  args+=(-- sh -c "$script")
  if [ "$DRY" -eq 1 ]; then
    say "  would write /tmp/.juush-uri in $pod from $ns/$secret ($key)"
    return 0
  fi
  kubectl --context "$ctx" -n "$ns" get secret "$secret" -o jsonpath="{.data.$key}" \
    | base64 -d | "${args[@]}"
}

# name, documents, indexes per collection — the comparison the card asks for.
COUNTS_JS='const d = db.getSiblingDB("juush"); d.getCollectionNames().sort().forEach(function (n) { print(n + " " + d.getCollection(n).countDocuments() + " " + d.getCollection(n).getIndexes().length); });'

counts() { # <ctx> <ns> <pod> <container|-> <outfile>
  local ctx=$1 ns=$2 pod=$3 container=$4 file=$5
  local args=(kubectl --context "$ctx" -n "$ns" exec -i "$pod")
  [ "$container" != "-" ] && args+=(-c "$container")
  args+=(-- sh -c "mongosh \"\$(cat /tmp/.juush-uri)\" --quiet --eval '$COUNTS_JS'")
  if [ "$DRY" -eq 1 ]; then say "  would count juush in $pod"; return 0; fi
  "${args[@]}" | sort > "$file"
}

pause_controllers() {
  local app wr
  for app in "${HOME_ARGO_APPS[@]}"; do
    [ "$DRY" -eq 1 ] || printf 'argo %s %s\n' "$HOME_CTX" "$app" >> "$STATE"
    say "  pause Argo app $app (skip-reconcile)"
    run kubectl --context "$HOME_CTX" -n argocd annotate application "$app" \
      argocd.argoproj.io/skip-reconcile=true --overwrite
  done
  wr=$(kubectl --context "$HOME_CTX" -n default get workerdeployments.temporal.io "$WORKER_CR" \
    -o jsonpath='{.spec.replicas}') || die "no WorkerDeployment $WORKER_CR in $HOME_CTX/default"
  [ "$DRY" -eq 1 ] || printf 'workerdeployment %s default %s=%s\n' "$HOME_CTX" "$WORKER_CR" "${wr:-unset}" >> "$STATE"
  say "  WorkerDeployment $WORKER_CR: replicas ${wr:-unset} -> 0"
  run kubectl --context "$HOME_CTX" -n default patch workerdeployments.temporal.io "$WORKER_CR" \
    --type=merge -p '{"spec":{"replicas":0}}'
  [ "$DRY" -eq 1 ] || printf 'flux %s flux-system %s\n' "$DOKS_CTX" "$DOKS_FLUX_KS" >> "$STATE"
  say "  suspend Flux Kustomization $DOKS_FLUX_KS"
  run kubectl --context "$DOKS_CTX" -n flux-system patch kustomizations.kustomize.toolkit.fluxcd.io \
    "$DOKS_FLUX_KS" --type=merge -p '{"spec":{"suspend":true}}'
}

# Every writer at 0 replicas with no pod left, and still at 0 after a grace
# period (a controller that was not paused would have scaled it back by then).
wait_frozen() {
  [ "$DRY" -eq 1 ] && { say "  would wait until every writer has 0 replicas and no pods"; return 0; }
  local t ctx ns deploy spec live deadline=$((SECONDS + 180)) pass
  for pass in drain hold; do
    [ "$pass" = hold ] && { say "  holding 45s to prove nothing scales them back"; sleep 45; }
    while :; do
      local busy=""
      for t in "${FREEZE_TARGETS[@]}"; do
        read -r ctx ns deploy <<<"$t"
        spec=$(kubectl --context "$ctx" -n "$ns" get deploy "$deploy" -o jsonpath='{.spec.replicas}')
        live=$(kubectl --context "$ctx" -n "$ns" get deploy "$deploy" -o jsonpath='{.status.replicas}')
        [ "$spec" = 0 ] && [ "${live:-0}" = 0 ] || busy="$busy $ctx/$deploy(spec=$spec,pods=${live:-0})"
      done
      [ -z "$busy" ] && break
      [ "$pass" = hold ] && die "freeze did not hold:$busy - run unfreeze"
      [ "$SECONDS" -lt "$deadline" ] || die "writers did not stop:$busy - run unfreeze"
      sleep 5
    done
  done
  say "  frozen: every writer at 0, no pods"
}

cmd_freeze() {
  say "freeze: stopping every writer to juush"
  mkdir -p "$OUT"
  if [ "$DRY" -eq 1 ]; then
    say "  would write $STATE with frozen=1, the paused controllers and each deployment's current replicas"
  else
    [ -r "$STATE" ] && grep -qx 'frozen=1' "$STATE" && die "already frozen ($STATE); unfreeze first"
    printf 'frozen=1\n' > "$STATE"
  fi
  pause_controllers
  for t in "${FREEZE_TARGETS[@]}"; do
    read -r ctx ns deploy <<<"$t"
    local replicas
    replicas=$(kubectl --context "$ctx" -n "$ns" get deploy "$deploy" -o jsonpath='{.spec.replicas}' 2>/dev/null) \
      || die "no deployment $deploy in $ctx/$ns"
    [ -n "$replicas" ] || die "no deployment $deploy in $ctx/$ns"
    [ "$DRY" -eq 1 ] || printf 'replicas %s %s %s=%s\n' "$ctx" "$ns" "$deploy" "$replicas" >> "$STATE"
    say "  $ctx/$ns/$deploy: $replicas -> 0"
    run kubectl --context "$ctx" -n "$ns" scale deploy "$deploy" --replicas=0
  done
  wait_frozen
  say "state: $STATE  (rollback: $(basename "$0") unfreeze)"
}

cmd_dump() {
  frozen || die "not frozen; a dump taken while the app writes is not the frozen state"
  local pod; pod=$(doks_mongo_pod); [ -n "$pod" ] || die "no mongo pod in $DOKS_CTX/$DO_NS"
  mkdir -p "$OUT"
  say "dump: $DOKS_CTX/$DO_NS/$pod"
  put_uri "$DOKS_CTX" "$DO_NS" mongo-creds server-uri "$pod" -
  counts  "$DOKS_CTX" "$DO_NS" "$pod" - "$OUT/source-counts.txt"
  run kubectl --context "$DOKS_CTX" -n "$DO_NS" exec -i "$pod" -- \
    sh -c 'a=; grep -q authSource /tmp/.juush-uri || a=--authenticationDatabase=admin; mongodump --config=/tmp/.juush-cfg $a --db=juush --gzip --archive=/tmp/juush.gz && rm -f /tmp/.juush-uri /tmp/.juush-cfg'
  run kubectl --context "$DOKS_CTX" -n "$DO_NS" cp "$pod:/tmp/juush.gz" "$OUT/juush.gz"
  if [ "$DRY" -eq 0 ]; then
    say "  archive: $OUT/juush.gz ($(wc -c < "$OUT/juush.gz") bytes)"
    say "  source: $(awk '{d+=$2; i+=$3} END {print NR" collections, "d" documents, "i" indexes"}' "$OUT/source-counts.txt")"
  fi
}

cmd_restore() {
  frozen || die "not frozen; run freeze first"
  [ -r "$OUT/juush.gz" ] || die "no $OUT/juush.gz; run dump first"
  local pod; pod=$(platform_pod); [ -n "$pod" ] || die "no mongod pod in $PLATFORM_CTX/$MONGO_NS"
  say "restore: $OUT/juush.gz -> $PLATFORM_CTX/$MONGO_NS/$pod"

  PLATFORM_IN_TLS=strip put_uri "$PLATFORM_CTX" "$MONGO_NS" mongo-databaseadmin-conn-str \
    databaseAdmin_rs0_connectionString "$pod" mongod

  if [ "$DRY" -eq 0 ] && [ "$FORCE" != 1 ]; then
    local existing
    existing=$(kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" exec -i "$pod" -c mongod -- \
      sh -c 'mongosh "$(cat /tmp/.juush-uri)" --quiet --eval "db.getSiblingDB(\"juush\").getCollectionNames().length"')
    [ "${existing:-0}" = 0 ] || die "juush already exists on the platform set ($existing collections); refusing. FORCE=1 to overwrite in place"
  fi

  run kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" cp "$OUT/juush.gz" "$pod:/tmp/juush.gz"
  local rc=(kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" exec -i "$pod" -c mongod --)

  if [ "$DRY" -eq 1 ]; then
    say "  would run: mongorestore --config=... --gzip --archive=/tmp/juush.gz --nsInclude='juush.*'"
    return 0
  fi

  say "  pre-flight: does the archive parse"
  "${rc[@]}" sh -c 'mongorestore --config=/tmp/.juush-cfg --gzip --archive=/tmp/juush.gz --nsInclude="juush.*" --dryRun 2>&1 | tail -3'
  say "  restore"
  "${rc[@]}" sh -c 'mongorestore --config=/tmp/.juush-cfg --gzip --archive=/tmp/juush.gz --nsInclude="juush.*" 2>&1' \
    | tee "$OUT/restored.log" | tail -3
  counts "$PLATFORM_CTX" "$MONGO_NS" "$pod" mongod "$OUT/target-counts.txt"
  "${rc[@]}" sh -c 'rm -f /tmp/.juush-uri /tmp/.juush-cfg /tmp/juush.gz'
  cmd_verify
}

cmd_verify() {
  [ -r "$OUT/source-counts.txt" ] || die "no $OUT/source-counts.txt; run dump first"
  [ -r "$OUT/target-counts.txt" ] || die "no $OUT/target-counts.txt; run restore first"
  say "juush, source (DOKS) vs target (platform):"
  join -a1 -a2 -e0 -o '0,1.2,1.3,2.2,2.3' \
    <(sort "$OUT/source-counts.txt") <(sort "$OUT/target-counts.txt") \
  | while read -r name sdocs sidx tdocs tidx; do
      if [ "$sdocs" = "$tdocs" ] && [ "$sidx" = "$tidx" ]; then
        printf '  ok    %-16s %7s docs %3s idx\n' "$name" "$tdocs" "$tidx"
      else
        printf '  FAIL  %-16s source %s docs/%s idx, target %s docs/%s idx\n' \
          "$name" "$sdocs" "$sidx" "$tdocs" "$tidx"
      fi
    done
  if diff -q "$OUT/source-counts.txt" "$OUT/target-counts.txt" >/dev/null; then
    say "PASS: collections, documents and indexes match the frozen source"
    say "next: repoint the app's DB at the platform server-uri, start one replica,"
    say "      smoke-test read/write/login/upload, then scale the rest, then unfreeze"
    return 0
  fi
  say "FAIL: do not repoint the app — the platform copy does not match the frozen source"
  return 1
}

cmd_unfreeze() {
  need_state
  if grep -qx 'frozen=0' "$STATE"; then say "unfreeze: not frozen, nothing to do"; return 0; fi
  # After a KEEP_DOKS_FROZEN unfreeze the home writers already run on the new
  # database; a plain unfreeze (e.g. a late failsafe) must not bring DOKS back.
  # ROLLBACK_DOKS=1 is the deliberate way to restart DOKS from here.
  if grep -qx 'frozen=doks-only' "$STATE" && [ "${ROLLBACK_DOKS:-0}" != 1 ]; then
    say "unfreeze: home writers already restarted; DOKS stays down (ROLLBACK_DOKS=1 to restart it)"
    return 0
  fi
  say "unfreeze: restarting the writers where they were"
  [ "$KEEP_DOKS_FROZEN" = 1 ] && say "  KEEP_DOKS_FROZEN=1: $DOKS_CTX john2143-com stays at 0, Flux stays suspended"
  local tag ctx ns spec
  while read -r tag ctx ns spec; do
    [ "$tag" = replicas ] || continue
    if [ "$KEEP_DOKS_FROZEN" = 1 ] && [ "$ctx" = "$DOKS_CTX" ]; then continue; fi
    say "  $ctx/$ns/${spec%%=*}: 0 -> ${spec##*=}"
    run kubectl --context "$ctx" -n "$ns" scale deploy "${spec%%=*}" --replicas="${spec##*=}"
  done < "$STATE"
  while read -r tag ctx ns spec; do
    case "$tag" in
      workerdeployment)
        if [ "${spec##*=}" = unset ]; then
          say "  WorkerDeployment ${spec%%=*}: replicas 0 -> unset"
          run kubectl --context "$ctx" -n "$ns" patch workerdeployments.temporal.io "${spec%%=*}" \
            --type=json -p '[{"op":"remove","path":"/spec/replicas"}]'
        else
          say "  WorkerDeployment ${spec%%=*}: replicas 0 -> ${spec##*=}"
          run kubectl --context "$ctx" -n "$ns" patch workerdeployments.temporal.io "${spec%%=*}" \
            --type=merge -p "{\"spec\":{\"replicas\":${spec##*=}}}"
        fi ;;
      argo)
        say "  resume Argo app $ns"
        run kubectl --context "$ctx" -n argocd annotate application "$ns" argocd.argoproj.io/skip-reconcile- ;;
      flux)
        [ "$KEEP_DOKS_FROZEN" = 1 ] && continue
        say "  resume Flux Kustomization $spec"
        run kubectl --context "$ctx" -n "$ns" patch kustomizations.kustomize.toolkit.fluxcd.io "$spec" \
          --type=merge -p '{"spec":{"suspend":false}}' ;;
    esac
  done < "$STATE"
  if [ "$DRY" -eq 0 ]; then
    if [ "$KEEP_DOKS_FROZEN" = 1 ]; then
      sed -i 's/^frozen=1$/frozen=doks-only/' "$STATE"
    else
      sed -i 's/^frozen=1$/frozen=0/' "$STATE"
    fi
  fi
}

# Proves the plumbing before anything is frozen: the pods resolve, the tools
# exist, each side's Secret opens, and the count query answers. Reads only.
cmd_selfcheck() {
  local dpod ppod
  dpod=$(doks_mongo_pod); [ -n "$dpod" ] || die "no mongo pod in $DOKS_CTX/$DO_NS"
  ppod=$(platform_pod);  [ -n "$ppod" ] || die "no mongod pod in $PLATFORM_CTX/$MONGO_NS"
  mkdir -p "$OUT"
  say "pods: $DOKS_CTX/$DO_NS/$dpod, $PLATFORM_CTX/$MONGO_NS/$ppod"
  for pair in "$DOKS_CTX:$DO_NS:$dpod:-" "$PLATFORM_CTX:$MONGO_NS:$ppod:mongod"; do
    IFS=: read -r ctx ns pod container <<<"$pair"
    local args=(kubectl --context "$ctx" -n "$ns" exec -i "$pod")
    [ "$container" != "-" ] && args+=(-c "$container")
    args+=(-- sh -c 'for t in mongodump mongorestore mongosh; do printf "%s " "$(command -v "$t" || echo -)"; done')
    say "  tools in $pod: $("${args[@]}")"
  done
  say "source side (DOKS, read-only):"
  put_uri "$DOKS_CTX" "$DO_NS" mongo-creds server-uri "$dpod" -
  counts  "$DOKS_CTX" "$DO_NS" "$dpod" - "$OUT/selfcheck-source.txt"
  if [ -s "$OUT/selfcheck-source.txt" ]; then sed 's/^/  /' "$OUT/selfcheck-source.txt"; else say "  (no counts returned)"; fi
  if [ "$DRY" -eq 0 ]; then
    kubectl --context "$DOKS_CTX" -n "$DO_NS" exec -i "$dpod" -- sh -c 'rm -f /tmp/.juush-uri /tmp/.juush-cfg'
  fi
  say "target side (platform, read-only):"
  PLATFORM_IN_TLS=strip put_uri "$PLATFORM_CTX" "$MONGO_NS" mongo-databaseadmin-conn-str \
    databaseAdmin_rs0_connectionString "$ppod" mongod
  counts  "$PLATFORM_CTX" "$MONGO_NS" "$ppod" mongod "$OUT/selfcheck-target.txt"
  if [ -s "$OUT/selfcheck-target.txt" ]; then sed 's/^/  /' "$OUT/selfcheck-target.txt"; else say "  (juush is empty here, as it should be before cutover)"; fi
  if [ "$DRY" -eq 0 ]; then
    kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" exec -i "$ppod" -c mongod -- sh -c 'rm -f /tmp/.juush-uri /tmp/.juush-cfg'
  fi
  say "selfcheck done; no freeze, no writes"
}

cmd_status() {
  say "writers:"
  for t in "${FREEZE_TARGETS[@]}"; do
    read -r ctx ns deploy <<<"$t"
    printf '  %-16s %-8s %-26s %s\n' "$ctx" "$ns" "$deploy" \
      "$(kubectl --context "$ctx" -n "$ns" get deploy "$deploy" \
        -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || echo missing)"
  done
  say "controllers:"
  local app
  for app in "${HOME_ARGO_APPS[@]}"; do
    printf '  argo %-16s skip-reconcile=%s\n' "$app" \
      "$(kubectl --context "$HOME_CTX" -n argocd get application "$app" \
        -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/skip-reconcile}' 2>/dev/null)"
  done
  printf '  workerdeployment %s replicas=%s\n' "$WORKER_CR" \
    "$(kubectl --context "$HOME_CTX" -n default get workerdeployments.temporal.io "$WORKER_CR" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
  printf '  flux %s suspend=%s\n' "$DOKS_FLUX_KS" \
    "$(kubectl --context "$DOKS_CTX" -n flux-system get kustomizations.kustomize.toolkit.fluxcd.io "$DOKS_FLUX_KS" -o jsonpath='{.spec.suspend}' 2>/dev/null)"
  say "platform replica set:"
  kubectl --context "$PLATFORM_CTX" -n "$MONGO_NS" get psmdb mongo \
    -o jsonpath='  {.status.ready}/{.status.size} ready, {.status.state}{"\n"}' 2>/dev/null || echo "  not found"
  say "local state:"
  if [ -r "$STATE" ]; then sed 's/^/  /' "$STATE"; else echo "  not frozen"; fi
  if [ -r "$OUT/juush.gz" ]; then
    printf '  dump: %s bytes, %s\n' "$(wc -c < "$OUT/juush.gz")" "$(date -r "$OUT/juush.gz" '+%Y-%m-%d %H:%M')"
  else
    echo "  dump: none"
  fi
}

case "$CMD" in
  freeze) cmd_freeze ;;
  dump) cmd_dump ;;
  restore) cmd_restore ;;
  verify) cmd_verify ;;
  unfreeze) cmd_unfreeze ;;
  status) cmd_status ;;
  selfcheck) cmd_selfcheck ;;
  '') sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
  *) die "unknown command '$CMD' (freeze dump restore verify unfreeze status selfcheck)" ;;
esac
