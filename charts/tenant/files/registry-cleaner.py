#!/usr/bin/env python3
"""Keep a tenant registry (zot) below a disk threshold.

Runs as a sidecar next to zot, with the registry volume mounted read-only.
Every cycle it measures the volume, works out how much of it zot's garbage
collector is already going to free, and, while the rest is above the
threshold, deletes the oldest images through zot's API. The newest image of
each repository is never deleted, so no repository is ever emptied. It never
deletes files itself: zot's GC frees the space once a deleted image's blobs
are unreferenced and older than gcDelay.

Accounting is by inode, because zot's dedupe hard-links blobs that several
repositories share: a blob only counts as freed once no link to it is still
referenced.

Environment: REGISTRY_ROOT, REGISTRY_URL, CLEANER_THRESHOLD, CLEANER_USER
(default "cleaner") and CLEANER_PASSWORD. Standard library only.
"""

import argparse
import base64
import datetime
import json
import os
import stat
import sys
import time
import urllib.error
import urllib.request

TAG_ANNOTATION = "org.opencontainers.image.ref.name"


def log(msg):
    print(msg, flush=True)


class Repo:
    def __init__(self, root, name):
        self.name = name
        self.path = os.path.join(root, name)
        self.images = {}  # digest -> {"tags": set, "time": mtime}
        self._children = {}

    def blob(self, digest):
        algo, _, hexdigest = digest.partition(":")
        return os.path.join(self.path, "blobs", algo, hexdigest)

    def load(self):
        with open(os.path.join(self.path, "index.json")) as f:
            index = json.load(f)
        for m in index.get("manifests", []):
            digest = m["digest"]
            image = self.images.setdefault(digest, {"tags": set(), "time": 0.0})
            tag = (m.get("annotations") or {}).get(TAG_ANNOTATION)
            if tag:
                image["tags"].add(tag)
        for digest, image in self.images.items():
            try:
                image["time"] = os.stat(self.blob(digest)).st_mtime
            except OSError:
                log(f"warn {self.name}@{digest}: manifest blob missing")

    def children(self, digest):
        """(manifests to follow, leaf blobs) referenced by a manifest or index."""
        if digest not in self._children:
            follow, leaves = [], []
            try:
                with open(self.blob(digest)) as f:
                    doc = json.load(f)
            except (OSError, ValueError) as e:
                log(f"warn {self.name}@{digest}: unreadable manifest ({e.__class__.__name__})")
                doc = {}
            if "manifests" in doc:
                follow = [m["digest"] for m in doc["manifests"]]
            else:
                if "config" in doc:
                    leaves.append(doc["config"]["digest"])
                leaves += [layer["digest"] for layer in doc.get("layers", [])]
            self._children[digest] = (follow, leaves)
        return self._children[digest]

    def referenced(self, tops):
        seen, stack = set(), list(tops)
        while stack:
            digest = stack.pop()
            if digest in seen:
                continue
            seen.add(digest)
            follow, leaves = self.children(digest)
            seen.update(leaves)
            stack.extend(follow)
        return seen


def find_repos(root):
    repos = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith((".", "_")))
        if dirpath != root and "index.json" in filenames and "oci-layout" in filenames:
            repos.append(Repo(root, os.path.relpath(dirpath, root)))
            if "blobs" in dirnames:
                dirnames.remove("blobs")
    return repos


def scan_inodes(repos):
    """inode -> allocated bytes, and inode -> [(repo, digest)] of its links."""
    sizes, links = {}, {}
    for repo in repos:
        blobs = os.path.join(repo.path, "blobs", "sha256")
        try:
            names = os.listdir(blobs)
        except FileNotFoundError:
            continue
        for name in names:
            st = os.lstat(os.path.join(blobs, name))
            if not stat.S_ISREG(st.st_mode):
                continue
            key = (st.st_dev, st.st_ino)
            sizes[key] = st.st_blocks * 512
            links.setdefault(key, []).append((repo.name, "sha256:" + name))
    return sizes, links


def pending_bytes(sizes, links, refsets):
    return sum(
        size
        for key, size in sizes.items()
        if not any(digest in refsets[repo] for repo, digest in links[key])
    )


def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def request(method, url, user, password):
    req = urllib.request.Request(url, method=method)
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    req.add_header("Authorization", f"Basic {token}")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status
    except urllib.error.HTTPError as e:
        return e.code


def cycle(args, user, password):
    """One pass. Returns False if an HTTP call failed."""
    repos = find_repos(args.root)
    for repo in repos:
        repo.load()
    by_name = {repo.name: repo for repo in repos}

    if args.fake_usage:
        total, used = args.fake_usage
    else:
        st = os.statvfs(args.root)
        total = st.f_blocks * st.f_frsize
        used = (st.f_blocks - st.f_bfree) * st.f_frsize

    sizes, links = scan_inodes(repos)
    remaining = {repo.name: set(repo.images) for repo in repos}
    refsets = {repo.name: repo.referenced(remaining[repo.name]) for repo in repos}
    pending = pending_bytes(sizes, links, refsets)
    projected = used - pending
    limit = args.threshold * total
    pct = 100.0 * projected / total if total else 0.0
    log(
        f"usage total={total} used={used} pending={pending} "
        f"projected={pct:.1f}% threshold={100.0 * args.threshold:.1f}%"
    )
    if projected <= limit:
        log("nothing to delete")
        return True

    candidates = []
    for repo in repos:
        if not repo.images:
            continue
        newest = max(repo.images, key=lambda d: (repo.images[d]["time"], d))
        candidates += [
            (image["time"], repo.name, digest)
            for digest, image in repo.images.items()
            if digest != newest
        ]
    candidates.sort()

    plan, freed = [], 0
    for _, name, digest in candidates:
        if projected - freed <= limit:
            break
        remaining[name].discard(digest)
        refsets[name] = by_name[name].referenced(remaining[name])
        after = pending_bytes(sizes, links, refsets)
        plan.append((name, digest, after - pending))
        freed += after - pending
        pending = after

    for name, digest, frees in plan:
        image = by_name[name].images[digest]
        tags = ",".join(sorted(image["tags"]))
        log(f"delete {name}@{digest} tags={tags} pushed={iso(image['time'])} frees={frees}")
        if args.dry_run or args.fake_usage:
            continue
        try:
            status = request("DELETE", f"{args.url}/v2/{name}/manifests/{digest}", user, password)
        except (urllib.error.URLError, OSError) as e:
            status = e
        if status not in (202, 404):
            log(f"delete failed {status}")
            return False

    if projected - freed > limit:
        log("cannot reach threshold: only the newest image of each repository is left")
    return True


def fake_usage(value):
    total, used = (int(x) for x in value.split(","))
    return total, used


def main():
    p = argparse.ArgumentParser(description="Delete the oldest registry images while the volume is above a threshold.")
    p.add_argument("--root", default=os.environ.get("REGISTRY_ROOT"), help="zot rootDirectory (default $REGISTRY_ROOT)")
    p.add_argument("--url", default=os.environ.get("REGISTRY_URL"), help="zot base URL (default $REGISTRY_URL)")
    p.add_argument(
        "--threshold",
        type=float,
        default=float(os.environ.get("CLEANER_THRESHOLD") or 0.80),
        help="fraction of the volume to stay under (default $CLEANER_THRESHOLD or 0.80)",
    )
    p.add_argument("--interval", type=int, default=300, help="seconds between cycles (default 300)")
    p.add_argument("--once", action="store_true", help="run one cycle and exit")
    p.add_argument("--dry-run", action="store_true", help="log the plan, delete nothing")
    p.add_argument(
        "--fake-usage",
        type=fake_usage,
        metavar="TOTAL,USED",
        help="volume size and usage in bytes instead of statvfs; skips all HTTP (tests)",
    )
    args = p.parse_args()
    if not args.root:
        p.error("--root or REGISTRY_ROOT is required")

    user = os.environ.get("CLEANER_USER", "cleaner")
    password = os.environ.get("CLEANER_PASSWORD", "")
    if not args.fake_usage:
        if not args.url:
            p.error("--url or REGISTRY_URL is required")
        args.url = args.url.rstrip("/")
        if not password:
            log("auth failed CLEANER_PASSWORD is not set")
            return 1
        try:
            status = request("GET", f"{args.url}/v2/", user, password)
        except (urllib.error.URLError, OSError) as e:
            status = e
        if status != 200:
            log(f"auth failed {status}")
            return 1
        log("auth ok")

    while True:
        try:
            ok = cycle(args, user, password)
        except (OSError, ValueError, KeyError) as e:
            log(f"error {e.__class__.__name__}: {e}")
            ok = False
        if args.once:
            return 0 if ok else 1
        time.sleep(args.interval)


if __name__ == "__main__":
    sys.exit(main())
