#!/usr/bin/env bash
# Exercise platform/image-bumper/bump.sh against local bare repositories: no
# cluster, no GitHub, no credentials. Run it before touching the CronJob.
#
#     ./scripts/test-image-bumper.sh
#
# GIT_URL_TEMPLATE and a stubbed `api` are the only seams; everything else —
# clone, scan, tag gate, rewrite, commit, push, the no-op second run — is the
# code the CronJob runs.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/platform/image-bumper/bump.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bad=0
t_fail() { printf 'FAIL %s\n' "$*"; bad=$((bad + 1)); }
t_pass() { printf 'ok   %s\n' "$*"; }

command -v openssl >/dev/null || { echo "SKIP: openssl is not on PATH"; exit 0; }

export APP_ID=123456
export INSTALL_2143_LABS=1111
export INSTALL_SOFIAOLIVA=2222
export PRIVATE_KEY=$TMP/app.pem
export WORK=$TMP/work
export GIT_URL_TEMPLATE="file://$TMP/gh"
export DRY_RUN=0
openssl genrsa -out "$PRIVATE_KEY" 2048 2>/dev/null

mkdir -p "$TMP/gh/2143-Labs" "$TMP/gh/SofiaOliva"
git init -q --bare "$TMP/gh/2143-Labs/tenant-hamfie.git"
git init -q --bare "$TMP/gh/SofiaOliva/sendaisan-bot.git"
mkdir -p "$TMP/seed/bot" "$TMP/seed/tenant"

# --- the image repository: one main commit, tagged once the build succeeded ---
git -C "$TMP/seed/bot" init -q -b main
git -C "$TMP/seed/bot" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "bot main"
git -C "$TMP/seed/bot" remote add origin "file://$TMP/gh/SofiaOliva/sendaisan-bot.git" 2>/dev/null || true
git -C "$TMP/seed/bot" push -q origin main
BOT_SHA=$(git -C "$TMP/seed/bot" rev-parse HEAD)
BOT_SHA7=${BOT_SHA:0:7}

# --- the tenant repository: one governed manifest, one that is ignored --------
mkdir -p "$TMP/seed/tenant/deploy/sendaisan-bot" "$TMP/seed/tenant/deploy/other"
git -C "$TMP/seed/tenant" init -q -b main
cp "$ROOT/deploy/sendaisan-bot/deployment.yaml" "$TMP/seed/tenant/deploy/sendaisan-bot/deployment.yaml" 2>/dev/null || true
if [ ! -s "$TMP/seed/tenant/deploy/sendaisan-bot/deployment.yaml" ]; then
    # The tenant repository is not this one; build a stand-in with the contract.
    cat > "$TMP/seed/tenant/deploy/sendaisan-bot/deployment.yaml" <<'YAML'
# stand-in.
# image repo: SofiaOliva/sendaisan-bot
apiVersion: apps/v1
kind: Deployment
metadata: {name: sendaisan-bot, namespace: t-hamfie-web}
spec:
  selector: {matchLabels: {app: sendaisan-bot}}
  template:
    metadata: {labels: {app: sendaisan-bot}}
    spec:
      containers:
        - name: bot
          image: registry.hamfie.cloud.2143.me/sendaisan-bot:0000000 # image tag
YAML
fi
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: untouched}\n' \
    > "$TMP/seed/tenant/deploy/other/configmap.yaml"
git -C "$TMP/seed/tenant" add -A
git -C "$TMP/seed/tenant" -c user.name=t -c user.email=t@t commit -q -m "tenant main"
git -C "$TMP/seed/tenant" remote add origin "file://$TMP/gh/2143-Labs/tenant-hamfie.git" 2>/dev/null || true
git -C "$TMP/seed/tenant" push -q origin main

tenant_head() { git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" rev-parse main; }
tenant_subject() { git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" log -1 --format=%s main; }
tenant_tag() {
    git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" \
        show main:deploy/sendaisan-bot/deployment.yaml | sed -nE 's/.*sendaisan-bot:([0-9a-f]+) # image tag.*/\1/p'
}

# --- stubs -------------------------------------------------------------------
# shellcheck disable=SC1090
source "$SCRIPT"

api() {
    local method=$1 path=$2
    case $path in
        /app/installations/*)
            printf '{\n  "token": "ghs_stub"\n}\n' ;;
        /installation/repositories*)
            printf '{\n  "total_count": 2,\n  "repositories": [\n'
            printf '    {"full_name": "2143-Labs/tenant-hamfie"},\n'
            printf '    {"full_name": "2143-Labs/cloud-argo"}\n  ]\n}\n' ;;
        # Live, not captured: test 6 pushes a second commit to the image
        # repository and expects the bumper to see it.
        /repos/SofiaOliva/sendaisan-bot/commits/main)
            printf '{\n  "sha": "%s",\n  "commit": {"message": "bot main"}\n}\n' "$(git -C "$TMP/seed/bot" rev-parse HEAD)" ;;
        # An earlier cycle may have left a pull request open; the flag file
        # makes that pull request #9, which no create call can return.
        /repos/2143-Labs/tenant-hamfie/pulls\?state=open*)
            if [ -f "$TMP/open-pr" ]; then
                printf '[{"number": 9, "state": "open"}]\n'
            else
                printf '[]\n'
            fi ;;
        /repos/2143-Labs/tenant-hamfie/pulls)
            [ "$method" = POST ] || { printf 'unexpected %s %s\n' "$method" "$path" >&2; return 1; }
            printf '{"number": 7, "state": "open"}\n' ;;
        # Merging is simulated as a fast-forward of main to the bump branch: it
        # is what the branch holds, and it is what a squash merge leaves behind.
        /repos/2143-Labs/tenant-hamfie/pulls/[0-9]*/merge)
            local br
            br=$(git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" for-each-ref --format='%(refname)' 'refs/heads/bump/*' | sed -n 1p)
            [ -n "$br" ] || { printf 'no bump branch to merge\n' >&2; return 1; }
            git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" update-ref refs/heads/main \
                "$(git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" rev-parse "$br")"
            printf '{"merged": true}\n' ;;
        /repos/2143-Labs/tenant-hamfie/git/refs/heads/bump/*)
            [ "$method" = DELETE ] || { printf 'unexpected %s %s\n' "$method" "$path" >&2; return 1; }
            git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" \
                update-ref -d "refs/heads/${path#/repos/2143-Labs/tenant-hamfie/git/refs/heads/}"
            printf '{}' ;;
        *) printf 'unexpected %s %s\n' "$method" "$path" >&2; return 1 ;;
    esac
}

# --- 0. the JSON helpers take the first match, not the last ------------------
# /commits/main carries the commit, its tree and its parents; sed's greedy `.*`
# returned the last of them, which made the bumper compare the wrong sha.
sha=1111111111111111111111111111111111111111
tree=2222222222222222222222222222222222222222
parent=3333333333333333333333333333333333333333
compact="{\"sha\":\"$sha\",\"node_id\":\"x\",\"commit\":{\"tree\":{\"sha\":\"$tree\"},\"parents\":[{\"sha\":\"$parent\"}]}}"
pretty=$(printf '{\n  "sha": "%s",\n  "commit": {\n    "tree": {"sha": "%s"},\n    "parents": [{"sha": "%s"}]\n  }\n}\n' "$sha" "$tree" "$parent")
got=$(printf '%s' "$compact" | json_str sha)
[ "$got" = "$sha" ] && t_pass "json_str sha reads the commit sha from a compact payload" || t_fail "compact json_str sha = $got"
got=$(printf '%s' "$pretty" | json_str sha)
[ "$got" = "$sha" ] && t_pass "json_str sha reads the commit sha from a pretty payload" || t_fail "pretty json_str sha = $got"
got=$(printf '%s' '{"repositories":[{"full_name":"a/one"},{"full_name":"a/two"}]}' | json_all full_name | tr '\n' ' ')
[ "$got" = "a/one a/two " ] && t_pass "json_all lists every value, in order" || t_fail "json_all = '$got'"

# --- 1. build tag missing: a push that failed to build must not be deployed ---
before=$(tenant_head)
if ( main ) >"$TMP/out1" 2>&1; then
    t_pass "run 1 exits 0"
else
    t_fail "run 1 exited nonzero: $(cat "$TMP/out1")"
fi
grep -q "no build-$BOT_SHA7 tag yet" "$TMP/out1" \
    && t_pass "run 1 waits for the build tag" \
    || t_fail "run 1 did not report the missing build tag: $(cat "$TMP/out1")"
[ "$(tenant_head)" = "$before" ] && t_pass "run 1 wrote no commit" || t_fail "run 1 moved the tenant head"

# --- 2. build tag present: the tag is rewritten and pushed -------------------
git -C "$TMP/seed/bot" tag "build-$BOT_SHA7"
git -C "$TMP/seed/bot" push -q origin "refs/tags/build-$BOT_SHA7"
if ( main ) >"$TMP/out2" 2>&1; then
    t_pass "run 2 exits 0"
else
    t_fail "run 2 exited nonzero: $(cat "$TMP/out2")"
fi
[ "$(tenant_head)" != "$before" ] && t_pass "run 2 committed" || t_fail "run 2 did not commit"
[ "$(tenant_tag)" = "$BOT_SHA7" ] \
    && t_pass "tag rewritten to $BOT_SHA7" \
    || t_fail "tag is $(tenant_tag), wanted $BOT_SHA7"
[ "$(tenant_subject)" = "deploy: sendaisan-bot $BOT_SHA7 [skip ci]" ] \
    && t_pass "commit subject is 'deploy: sendaisan-bot $BOT_SHA7 [skip ci]'" \
    || t_fail "subject is '$(tenant_subject)'"
grep -q "merged #7 (bump/sendaisan-bot-$BOT_SHA7)" "$TMP/out2" \
    && t_pass "run 2 opened and merged pull request #7" \
    || t_fail "run 2 did not merge a pull request: $(cat "$TMP/out2")"
[ -z "$(git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" for-each-ref --format='%(refname)' 'refs/heads/bump/*')" ] \
    && t_pass "the bump branch is deleted after the merge" \
    || t_fail "a bump branch is left behind"
git -C "$TMP/gh/2143-Labs/tenant-hamfie.git" show main:deploy/other/configmap.yaml \
    | grep -q 'untouched' && t_pass "a manifest without the marker is untouched"

# --- 3. second run is a no-op ------------------------------------------------
before=$(tenant_head)
if ( main ) >"$TMP/out3" 2>&1; then
    t_pass "run 3 exits 0"
else
    t_fail "run 3 exited nonzero: $(cat "$TMP/out3")"
fi
grep -q "already at $BOT_SHA7" "$TMP/out3" && t_pass "run 3 reports 'already at'" || t_fail "run 3 output: $(cat "$TMP/out3")"
[ "$(tenant_head)" = "$before" ] && t_pass "run 3 wrote no commit" || t_fail "run 3 moved the tenant head"

# --- 4. a marker without '# image repo:' belongs to someone else ------------
git -C "$TMP/seed/tenant" fetch -q origin
git -C "$TMP/seed/tenant" reset -q --hard origin/main
cat >"$TMP/seed/tenant/deploy/sendaisan-bot/broken.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: broken}
spec:
  template:
    spec:
      containers:
        - name: broken
          image: registry.hamfie.cloud.2143.me/broken:0 # image tag
YAML
git -C "$TMP/seed/tenant" add -A
git -C "$TMP/seed/tenant" -c user.name=t -c user.email=t@t commit -q -m "broken manifest"
git -C "$TMP/seed/tenant" push -q origin main || t_fail "harness could not push the broken manifest"
before=$(tenant_head)
if ( main ) >"$TMP/out4" 2>&1; then
    t_pass "run 4 exits 0"
else
    t_fail "run 4 should exit 0: $(cat "$TMP/out4")"
fi
grep -q "broken.yaml: no '# image repo:', not managed here" "$TMP/out4" \
    && t_pass "run 4 leaves the unmanaged marker alone" \
    || t_fail "run 4 output: $(cat "$TMP/out4")"
[ "$(tenant_head)" = "$before" ] && t_pass "run 4 wrote no commit" || t_fail "run 4 moved the tenant head"

# --- 5. dry run changes nothing ---------------------------------------------
before=$(tenant_head)
DRY_RUN=1; ( main ) >"$TMP/out5" 2>&1
[ "$(tenant_head)" = "$before" ] && t_pass "dry run wrote no commit" || t_fail "dry run moved the tenant head"
DRY_RUN=0

# --- 6. a pull request left open by an earlier cycle is reused --------------
# The stub returns #9 from the open-pull-request lookup, a number the create
# call never returns, so seeing #9 proves the lookup path ran.
git -C "$TMP/seed/bot" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "bot main 2"
git -C "$TMP/seed/bot" push -q origin main
BOT2=$(git -C "$TMP/seed/bot" rev-parse HEAD)
BOT2_7=${BOT2:0:7}
git -C "$TMP/seed/bot" tag "build-$BOT2_7"
git -C "$TMP/seed/bot" push -q origin "refs/tags/build-$BOT2_7"
before=$(tenant_head)
touch "$TMP/open-pr"
if ( main ) >"$TMP/out6" 2>&1; then
    t_pass "run 6 exits 0"
else
    t_fail "run 6 exited nonzero: $(cat "$TMP/out6")"
fi
grep -q "merged #9 (bump/sendaisan-bot-$BOT2_7)" "$TMP/out6" \
    && t_pass "an open pull request is reused instead of a second one opened" \
    || t_fail "run 6 output: $(cat "$TMP/out6")"
[ "$(tenant_tag)" = "$BOT2_7" ] \
    && t_pass "the reused pull request carried the newer tag" \
    || t_fail "tag is $(tenant_tag), wanted $BOT2_7"
[ "$(tenant_head)" != "$before" ] && t_pass "run 6 moved main through the merge" || t_fail "run 6 did not merge"
rm -f "$TMP/open-pr"

echo
if [ "$bad" -gt 0 ]; then
    echo "$bad check(s) failed"
    exit 1
fi
echo "all checks passed"
