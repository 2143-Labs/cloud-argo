#!/usr/bin/env python3
"""Offline test of charts/tenant/files/registry-cleaner.py.

Builds fake zot layouts (OCI image layouts with 1 MiB random blobs) in a
temporary directory and checks the cleaner's dry-run plan under faked volume
usage. Prints "ok" on success; exits 1 on the first failed case.
"""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

CLEANER = Path(__file__).resolve().parent.parent / "charts/tenant/files/registry-cleaner.py"
MIB = 1024 * 1024
# 10 MiB volume, 9 MiB used: at 0.80 the cleaner must free at least 1 MiB.
USAGE = f"{10 * MIB},{9 * MIB}"


def write_blob(repo, data):
    digest = hashlib.sha256(data).hexdigest()
    path = repo / "blobs" / "sha256" / digest
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return "sha256:" + digest


def layer(repo, size):
    data = os.urandom(size)
    return {"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": write_blob(repo, data), "size": size}


def image(repo, name, layers, mtime):
    """Writes config + manifest; returns the manifest digest."""
    config = json.dumps({"architecture": "amd64", "os": "linux", "name": name}).encode()
    manifest = json.dumps(
        {
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": {
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": write_blob(repo, config),
                "size": len(config),
            },
            "layers": layers,
        }
    ).encode()
    digest = write_blob(repo, manifest)
    os.utime(repo / "blobs" / "sha256" / digest.split(":")[1], (mtime, mtime))
    return digest, len(manifest), name


def write_index(repo, images):
    (repo / "oci-layout").write_text('{"imageLayoutVersion": "1.0.0"}')
    index = {
        "schemaVersion": 2,
        "manifests": [
            {
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "digest": digest,
                "size": size,
                "annotations": {"org.opencontainers.image.ref.name": tag},
            }
            for digest, size, tag in images
        ],
    }
    (repo / "index.json").write_text(json.dumps(index))


def run(root, threshold):
    out = subprocess.run(
        [sys.executable, str(CLEANER), "--root", str(root), "--once", "--dry-run",
         "--fake-usage", USAGE, "--threshold", threshold],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        fail(f"cleaner exited {out.returncode}:\n{out.stdout}{out.stderr}")
    return out.stdout.splitlines()


def fail(msg):
    print(f"FAIL {msg}")
    sys.exit(1)


def deletes(lines):
    return [line for line in lines if line.startswith("delete ")]


def deleted(lines, digest):
    return any(line.startswith(f"delete app@{digest} ") for line in deletes(lines))


def layout_a(root):
    """t1 < t2 < t3, each with its own 1 MiB layer, all sharing another."""
    repo = root / "app"
    shared = layer(repo, MIB)
    images = [image(repo, t, [shared, layer(repo, MIB)], 1_700_000_000 + i * 3600) for i, t in enumerate(["t1", "t2", "t3"])]
    write_index(repo, images)
    return repo, [d for d, _, _ in images]


def case_a():
    with tempfile.TemporaryDirectory() as tmp:
        _, (t1, _, _) = layout_a(Path(tmp))
        lines = run(tmp, "0.80")
        if len(deletes(lines)) != 1 or not deleted(lines, t1):
            fail("A: expected exactly one delete, of t1:\n" + "\n".join(lines))


def case_b():
    with tempfile.TemporaryDirectory() as tmp:
        _, (t1, t2, t3) = layout_a(Path(tmp))
        lines = run(tmp, "0")
        if not (deleted(lines, t1) and deleted(lines, t2)) or deleted(lines, t3):
            fail("B: expected deletes of t1 and t2, never t3:\n" + "\n".join(lines))
        last_delete = max(i for i, line in enumerate(lines) if line.startswith("delete "))
        if not any(line.startswith("cannot reach threshold") for line in lines[last_delete:]):
            fail("B: expected 'cannot reach threshold' after the deletes:\n" + "\n".join(lines))


def case_c():
    with tempfile.TemporaryDirectory() as tmp:
        repo, _ = layout_a(Path(tmp))
        write_blob(repo, os.urandom(2 * MIB))  # unreferenced: already pending GC
        lines = run(tmp, "0.80")
        if deletes(lines) or "nothing to delete" not in lines:
            fail("C: expected 'nothing to delete':\n" + "\n".join(lines))


def case_d():
    """t1 and t2 share a 2 MiB layer and have nothing of their own."""
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp) / "app"
        shared = layer(repo, 2 * MIB)
        images = [
            image(repo, "t1", [shared], 1_700_000_000),
            image(repo, "t2", [shared], 1_700_003_600),
            image(repo, "t3", [layer(repo, MIB)], 1_700_007_200),
        ]
        write_index(repo, images)
        t1, t2, t3 = (d for d, _, _ in images)
        lines = run(tmp, "0.80")
        if not (deleted(lines, t1) and deleted(lines, t2)) or deleted(lines, t3):
            fail("D: expected deletes of t1 and t2, not t3:\n" + "\n".join(lines))


def main():
    case_a()
    case_b()
    case_c()
    case_d()
    print("ok")


if __name__ == "__main__":
    main()
