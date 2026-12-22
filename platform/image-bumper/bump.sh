#!/usr/bin/env bash
# Keep tenant image tags equal to the newest successful build of the repository
# that publishes them. Runs as a central CronJob so no tenant ever holds a
# credential that can write another repository: the GitHub App key stays in
# namespace argocd, where Argo CD already uses it.
#
# Contract, declared in the tenant manifest itself (no central list to drift):
#
#     # image repo: <owner>/<name>          <- header comment, once per file
#     image: registry.../foo:1a2b3c4 # image tag
#
# Both lines are required: `# image tag` is also used by tenants' own CI to find
# the line it rewrites (tenant-ewan/deploy/demo.yaml, tenant-hamfie/deploy/chisato.yaml
# already carry it), so a file with the marker but no `# image repo:` belongs to
# somebody else and is left alone.
#
# One governed image per file: the first `image: ... # image tag` line is the
# one rewritten, so multi-document manifests must keep each image in its own
# file.
#
# The tag is the first seven characters of that repository's main commit, which
# is what .github/workflows/image.yml tags its image with; the workflow also
# pushes `refs/tags/build-<sha7>` once the push to the registry succeeded, so a
# build that failed is never deployed.
#
# The bump lands as a pull request this job opens and merges itself: a branch
# `bump/<image>-<sha7>` is pushed, a pull request is opened against `main`, it is
# merged immediately, and the branch is deleted. That keeps the job working on
# repositories whose ruleset requires a pull request instead of a direct push,
# and leaves one reviewable record per bump. Closing such a pull request instead
# of merging it is how a human vetoes that tag: the next cycle sees `main`
# unmoved and opens another one.
#
# It does mean the tenant's own `pull_request` workflows run for a bump, which
# they did not when this pushed straight to `main` with `[skip ci]`.
#
# The image is the Argo CD one: bash, git and openssl are present, and the
# GitHub API calls this needs (the installation token, then the pull request and
# its merge) go over `openssl s_client`. There is no curl, jq or python in it, on
# purpose: adding one would mean shipping a second image for a job this small.
set -uo pipefail

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

: "${APP_ID:?APP_ID is required}"
: "${INSTALL_2143_LABS:?INSTALL_2143_LABS is required}"
: "${INSTALL_SOFIAOLIVA:?INSTALL_SOFIAOLIVA is required}"
PRIVATE_KEY=${PRIVATE_KEY:-/secrets/privateKey}
DRY_RUN=${DRY_RUN:-0}
SELF_REPO=${SELF_REPO:-2143-Labs/tenant-hamfie}

API_HOST=api.github.com
WORK=${WORK:-/tmp/image-bumper}
mkdir -p "$WORK"
export HOME=$WORK GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true

failures=0
fail() { log "error: $*"; failures=$((failures + 1)); }

# --- HTTP ------------------------------------------------------------------
# The request is assembled where it is written to the socket, never passed
# through $(...): a command substitution strips the trailing newlines of the
# final CRLF CRLF, and GitHub then waits forever for the end of the headers —
# which is exactly how a GET here silently returned nothing while a POST (whose
# body follows the blank line) worked.
#
# A GitHub API response is small and, because the request is HTTP/1.0 with
# `Connection: close`, delivered with Content-Length and no chunking, so the
# body is everything after the first blank line.
#
# A dropped connection comes back as an empty read rather than an error, and
# that happens often enough on a fresh TLS session that one attempt is not
# enough: three, two seconds apart, and an empty final answer is a failure.
warn() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

https() { # method path [body] -> the whole response on stdout
    local method=$1 path=$2 body=${3-} out attempt
    for attempt in 1 2 3; do
        out=$(printf '%s %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: image-bumper\r\nAccept: application/vnd.github+json\r\nX-GitHub-Api-Version: 2022-11-28\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' \
            "$method" "$path" "$API_HOST" "${TOKEN:-}" "${#body}" "$body" \
            | timeout 60 openssl s_client -quiet -connect "$API_HOST:443" -servername "$API_HOST" 2>/dev/null)
        if [ -n "$out" ]; then
            printf '%s' "$out"
            return 0
        fi
        warn "empty response, retrying ($attempt/3)"
        sleep 2
    done
    return 1
}

# api METHOD PATH [BODY] -> body on stdout; logs and returns 1 on a non-2xx.
api() {
    local method=$1 path=$2 body=${3-} raw status resp
    raw=$(https "$method" "$path" "$body") || {
        warn "api $method $path -> no response after 3 attempts"
        return 1
    }
    status=$(printf '%s' "$raw" | head -1 | tr -d '\r' | awk '{print $2}')
    resp=$(printf '%s' "$raw" | sed '1,/^\r$/d')
    case $status in
        2??) printf '%s' "$resp" ;;
        *)
            warn "api $method $path -> HTTP ${status:-none}: $(printf '%s' "$resp" | tr -d '\n' | head -c 300)"
            return 1
            ;;
    esac
}

# Every value of a "key": "value" pair, one per line. The second sed reads to
# the end on purpose: `head -1` closes the pipe and, under pipefail, turns a
# perfectly good match into a failed pipeline.
# Every value of a "key": "value" pair, in the order they appear. `grep -o`
# rather than a sed `s///`: sed's `.*` is greedy, so on a compact payload it
# captures the LAST match on the line, and /commits/main carries several shas
# (the commit, its tree, its parents). `head -1` is avoided on purpose: it closes
# the pipe and, under pipefail, turns a good match into a failed pipeline.
json_all() { grep -o "\"$1\": *\"[^\"]*\"" | sed -n 's/.*: *"\([^"]*\)"$/\1/p'; }
json_str() { json_all "$1" | sed -n 1p; }
# Numbers are not quoted (`"number": 7`), so json_all does not see them. The
# first match wins here too: a list of pull requests carries them in order.
json_num() { grep -o "\"$1\": *[0-9][0-9]*" | sed -n 's/.*: *\([0-9][0-9]*\)$/\1/p' | sed -n 1p; }

# GIT_URL_TEMPLATE exists for scripts/test-image-bumper.sh, which points it at
# local bare repositories; the CronJob always uses the default.
git_url() { printf '%s/%s.git' "${GIT_URL_TEMPLATE:-https://x-access-token:$TOKEN@github.com}" "$1"; }

# --- GitHub App ------------------------------------------------------------
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

declare -A TOKENS=()

# token_for_owner OWNER -> sets TOKEN to a fresh installation token, and
# TOKENS[OWNER] to it. An owner missing from the case is a config error, not a
# reason to guess: a wrong installation would just 404 later.
token_for_owner() {
    local owner=$1 inst now header payload sig token
    if [ -n "${TOKENS[$owner]:-}" ]; then
        TOKEN=${TOKENS[$owner]}
        return 0
    fi
    case $owner in
        2143-Labs)  inst=$INSTALL_2143_LABS ;;
        SofiaOliva) inst=$INSTALL_SOFIAOLIVA ;;
        *) log "no installation configured for owner $owner"; return 1 ;;
    esac
    now=$(date +%s)
    header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | b64url)
    payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$APP_ID" | b64url)
    sig=$(printf '%s' "$header.$payload" | openssl dgst -sha256 -sign "$PRIVATE_KEY" -binary | b64url)
    TOKEN="$header.$payload.$sig"
    token=$(api POST "/app/installations/$inst/access_tokens" '{}' | json_str token)
    if [ -z "$token" ]; then
        log "installation $inst did not return a token"
        TOKEN=
        return 1
    fi
    TOKENS[$owner]=$token
    TOKEN=$token
}

# --- manifest rewriting ----------------------------------------------------
# bump_manifest FILE DESIRED_SHA7 REPO_DIR
bump_manifest() {
    local file=$1 want=$2 dir=$3 image_ref image_name have line
    line=$(grep -nE '^[[:space:]]*image: .* # image tag$' "$file" | head -1)
    if [ -z "$line" ]; then
        fail "$file: no 'image: ... # image tag' line"
        return 1
    fi
    image_ref=$(printf '%s' "$line" | sed -E 's/^[0-9]+:[[:space:]]*image: //; s/ # image tag$//')
    image_name=${image_ref%:*}
    have=${image_ref##*:}
    if [ "$have" = "$want" ]; then
        log "  already at $want"
        return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then
        log "  would set $image_name: $have -> $want"
        return 0
    fi
    sed -i -E "s|(image: $(printf '%s' "$image_name" | sed 's/[.]/[.]/g'):)[0-9a-f]+ # image tag\$|\1$want # image tag|" "$file"
    grep -qE "image: .*:$want # image tag\$" "$file" || {
        fail "$file: rewrite did not take"
        return 1
    }
    log "  $image_name: $have -> $want"
}

# --- pull request ----------------------------------------------------------
# The bump is published through a pull request, not a push to `main`, so a
# tenant ruleset that requires one is satisfied rather than bypassed. This job
# merges its own pull request: a bump that waits for a human is a tenant that
# stops being updated the first time nobody looks, and closing the pull request
# is the way to hold a tag where it is.

# pr_number REPO BRANCH -> the number of the open pull request for BRANCH, empty
# when there is none. The head filter is <owner>:<branch>; the branch keeps its
# slash, which is legal in a query value.
pr_number() {
    api GET "/repos/$1/pulls?state=open&head=${1%%/*}:$2" | json_num number
}

# pr_merge REPO BRANCH SUBJECT IMAGE_REPO SHA7 -> 0 once `main` carries the bump.
pr_merge() {
    local repo=$1 branch=$2 subject=$3 image_repo=$4 sha7=$5 num body
    num=$(pr_number "$repo" "$branch")
    if [ -z "$num" ]; then
        body=$(api POST "/repos/$repo/pulls" "$(printf '{"title":"%s","head":"%s","base":"main","body":"%s main is at %s. Opened and merged by platform/image-bumper in cloud-argo; close this without merging to hold the tag where it is."}' \
            "$subject" "$branch" "$image_repo" "$sha7")") || return 1
        num=$(printf '%s' "$body" | json_num number)
    fi
    if [ -z "$num" ]; then
        log "  no pull request number for $branch"
        return 1
    fi
    if ! api PUT "/repos/$repo/pulls/$num/merge" '{"merge_method":"merge"}' >/dev/null; then
        log "  pull request #$num did not merge"
        return 1
    fi
    api DELETE "/repos/$repo/git/refs/heads/$branch" >/dev/null 2>&1 \
        || log "  note: $branch not deleted"
    log "  merged #$num ($branch)"
}

# --- one tenant repository -------------------------------------------------
# A tenant is any 2143-Labs repository named tenant-*, which is what
# scripts/new-tenant.sh and tenants/*.yaml call them.
bump_tenant() {
    local repo=$1 dir manifest image_repo owner sha sha7 attempt pushed branch subject committed
    dir=$WORK/${repo#*/}
    rm -rf "$dir"
    # git_url embeds the global TOKEN, so select this repository owner's
    # installation before cloning: an earlier tenant's image owner may have
    # left TOKEN pointing at another installation.
    if ! token_for_owner "${repo%%/*}"; then
        fail "$repo: no token for owner ${repo%%/*}"
        return 1
    fi
    if ! err=$(git clone -q --depth=1 --branch main "$(git_url "$repo")" "$dir" 2>&1 >/dev/null); then
        fail "$repo: clone failed: $err"
        return 1
    fi
    local found=0
    while IFS= read -r manifest; do
        found=1
        image_repo=$(sed -n 's/^# image repo: *\([^ ]*\) *$/\1/p' "$manifest" | sed -n 1p)
        if [ -z "$image_repo" ]; then
            # Not ours: a tenant may use `# image tag` as the anchor for its own
            # workflow. Only the pair is an opt-in.
            log "  ${manifest#"$dir"/}: no '# image repo:', not managed here"
            continue
        fi
        owner=${image_repo%%/*}
        if ! token_for_owner "$owner"; then
            fail "$repo:${manifest#"$dir"/}: no token for owner $owner"
            continue
        fi
        sha=$(api GET "/repos/$image_repo/commits/main" | json_str sha)
        if [ -z "$sha" ]; then
            fail "$repo: cannot read $image_repo main"
            continue
        fi
        sha7=${sha:0:7}
        log "$repo:${manifest#"$dir"/} ($image_repo main $sha7)"
        # Only deploy what was actually pushed: the image workflow creates
        # refs/tags/build-<sha7> after a successful push to the registry.
        if ! git ls-remote --exit-code --quiet --tags \
            "$(git_url "$image_repo")" "refs/tags/build-$sha7" >/dev/null 2>&1; then
            log "  no build-$sha7 tag yet, waiting for the image build"
            continue
        fi
        bump_manifest "$manifest" "$sha7" "$dir" || continue
        git -C "$dir" diff --quiet && continue
        if [ "$DRY_RUN" = 1 ]; then
            continue
        fi
        # The token is scoped to the repository's owner, so it has to be the
        # one the manifest lives under; the image may belong to someone else.
        token_for_owner "${repo%%/*}" || continue
        git -C "$dir" remote set-url origin "$(git_url "$repo")"
        # One branch per image and tag: a retry after a failed merge finds the
        # same content, so the re-push is a no-op and pr_number returns the pull
        # request the earlier attempt left open.
        branch="bump/${image_repo##*/}-$sha7"
        subject="deploy: ${image_repo##*/} $sha7 [skip ci]"
        pushed=0 committed=0
        for attempt in 1 2 3; do
            git -C "$dir" fetch -q --depth=1 origin main
            git -C "$dir" reset -q --hard FETCH_HEAD
            # Re-apply on the freshest head: a human may have committed while
            # this cycle was running.
            bump_manifest "$manifest" "$sha7" "$dir" >/dev/null || break
            git -C "$dir" diff --quiet && { pushed=1; break; }
            git -C "$dir" -c user.name=image-bumper \
                -c user.email=image-bumper@users.noreply.github.com \
                commit -q -am "$subject"
            # --force: the branch belongs to this job alone, and forcing is what
            # lets a retry land after `main` moved under the earlier attempt.
            if git -C "$dir" push -q --force origin "HEAD:refs/heads/$branch" 2>/dev/null; then
                log "  pushed $branch"
                pushed=1 committed=1
                break
            fi
            log "  push attempt $attempt failed; retrying"
            sleep 3
        done
        [ "$pushed" = 1 ] || { fail "$repo: could not push the bump for $image_repo"; continue; }
        if [ "$committed" = 0 ]; then
            log "  main already has $sha7, nothing to publish"
            continue
        fi
        pr_merge "$repo" "$branch" "$subject" "$image_repo" "$sha7" \
            || fail "$repo: could not merge the bump for $image_repo"
    done < <(grep -rl --include='*.yaml' '# image tag' "$dir/deploy" 2>/dev/null | sort)
    if [ "$found" = 0 ]; then
        log "$repo: no manifest with '# image tag'"
    fi
}

# --- main ------------------------------------------------------------------
main() {
log "image-bumper start (dry run: $DRY_RUN)"
case $- in *x*) log "note: running with xtrace on, remove it before committing" ;; esac
[ -r "$PRIVATE_KEY" ] || { log "fatal: $PRIVATE_KEY is not readable"; exit 1; }

token_for_owner 2143-Labs || exit 1

# Every repository this installation can see, narrowed to the tenant repos.
# Paginated: the organization has more than a page of repositories and a quiet
# truncation would silently stop maintaining someone's tag. A short page ends
# the loop; the cap only exists so a broken answer cannot loop forever.
TENANTS=()
page=1
while [ "$page" -le 10 ]; do
    body=$(api GET "/installation/repositories?per_page=100&page=$page") || break
    names=$(printf '%s' "$body" | json_all full_name | grep -c .)
    while IFS= read -r name; do
        [ -n "$name" ] && TENANTS+=("$name")
    done < <(printf '%s' "$body" | json_all full_name | grep -E '^2143-Labs/tenant-' || true)
    [ "$names" -lt 100 ] && break
    page=$((page + 1))
done
if [ "${#TENANTS[@]}" -eq 0 ]; then
    log "fatal: no tenant-* repositories visible to the installation"
    exit 1
fi
log "tenants: ${TENANTS[*]}"

for repo in "${TENANTS[@]}"; do
    bump_tenant "$repo"
done

if [ "$failures" -gt 0 ]; then
    log "done with $failures failure(s)"
    exit 1
fi
log "done"
}

# Sourced by the test harness, executed by the CronJob.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main
fi
