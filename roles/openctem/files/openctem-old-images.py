#!/usr/bin/env python3
# Managed by Ansible (roles/openctem). Removes the images of old OpenCTEM
# releases after a verified deploy. Read from stdin by the role; the one
# argument is a JSON object:
#   repositories  repositories whose images may go (exact, registry included)
#   digests       {"repository@sha256:...": ["vX.Y.Z", ...]} from versions.yml
#   running       the release just deployed
#   keep          releases to keep, the running one included
#   root          the OpenCTEM directory (its compose files name images to keep)
#   dry_run       list only
# It never uses force or prune and never touches a volume. An image is removed
# by its references in the listed repositories only. Prints a JSON report.
import glob
import json
import os
import re
import subprocess
import sys


def docker(*args, check=True):
    run = subprocess.run(["docker", *args], capture_output=True, text=True, timeout=600)
    if check and run.returncode != 0:
        raise RuntimeError("docker %s: %s" % (" ".join(args[:2]), run.stderr.strip()))
    return run


def repository(ref):
    if "@" in ref:
        ref = ref.split("@", 1)[0]
    head, _, last = ref.rpartition("/")
    last = last.split(":", 1)[0]
    return head + "/" + last if head else last


def release_order(version):
    match = re.match(r"^v?(\d+)\.(\d+)\.(\d+)(.*)$", version)
    if not match:
        return ((0, 0, 0), 0, version)
    numbers = tuple(int(n) for n in match.group(1, 2, 3))
    return (numbers, 0 if match.group(4) else 1, match.group(4))


def compose_digests(root):
    """Digests named by any compose file kept here: the running release, the
    rollback target (compose.prev.yml) and the one rolled back from."""
    found = set()
    for pattern in ("*compose*.yml", "*compose*.yaml"):
        for path in glob.glob(os.path.join(glob.escape(root), pattern)):
            with open(path, encoding="utf-8") as handle:
                found.update(re.findall(r"(?m)^\s*image:.*@(sha256:[0-9a-f]{64})", handle.read()))
    return found


def inspect(kind, ids):
    if not ids:
        return []
    return json.loads(docker(kind, "inspect", *ids).stdout)


def free_bytes():
    """Free space of the disks that hold Docker's images."""
    data_root = docker("info", "--format", "{{.DockerRootDir}}", check=False).stdout.strip()
    disks = {}
    for path in (data_root, "/var/lib/containerd"):
        if path and os.path.isdir(path):
            stat = os.statvfs(path)
            disks[os.stat(path).st_dev] = stat.f_bavail * stat.f_frsize
    return sum(disks.values())


def main(config):
    repositories = set(config["repositories"])
    digests = config["digests"]
    running = config["running"]
    keep = int(config["keep"])
    dry_run = config["dry_run"]

    # Containers first: any doubt about what is in use ends the run.
    containers = inspect("container", docker("ps", "-aq", "--no-trunc").stdout.split())
    used_ids = {c["Image"] for c in containers}
    used_refs = {c.get("Config", {}).get("Image", "") for c in containers}
    named = compose_digests(config["root"])
    named.update(r.split("@", 1)[1] for r in used_refs if "@" in r)

    ids = sorted(set(docker("image", "ls", "-a", "-q", "--no-trunc").stdout.split()))
    ours, unknown = [], []
    for image in inspect("image", ids):
        tags = image.get("RepoTags") or []
        by_digest = image.get("RepoDigests") or []
        refs = [r for r in tags + by_digest if repository(r) in repositories]
        if not refs:
            continue
        versions = set()
        for ref in refs:
            versions.update(digests.get(ref, []))
        if not versions:
            unknown.append(refs[0])
            continue
        in_use = (
            image["Id"] in used_ids
            or any(r in used_refs for r in tags + by_digest)
            or any(r.split("@", 1)[1] in named for r in by_digest)
        )
        ours.append({"id": image["Id"], "refs": refs, "versions": versions, "in_use": in_use})

    # An image several releases share counts for the newest of them, so that a
    # release which is not really here takes no place among those kept.
    present = {max(i["versions"], key=release_order) for i in ours}
    older = sorted((v for v in present if release_order(v) < release_order(running)),
                   key=release_order, reverse=True)
    kept = {running, *older[:keep - 1]}
    kept.update(v for v in present if release_order(v) > release_order(running))

    candidates = [i for i in ours if not i["versions"] & kept]
    going = [i for i in candidates if not i["in_use"]]
    report = {
        "dry_run": dry_run,
        "kept_versions": sorted(kept, key=release_order, reverse=True),
        "images": [{"ref": i["refs"][0], "version": max(i["versions"], key=release_order)} for i in going],
        "in_use": [i["refs"][0] for i in candidates if i["in_use"]],
        "unknown": sorted(unknown),
        "removed": 0,
        "freed_bytes": 0,
        "failed": [],
    }
    if dry_run or not going:
        return report

    before = free_bytes()
    for image in going:
        # Tags before digests. Removing one reference can take the others along.
        for ref in image["refs"]:
            run = docker("image", "rm", "--no-prune", ref, check=False)
            if run.returncode != 0 and "No such image" not in run.stderr:
                report["failed"].append("%s: %s" % (ref, run.stderr.strip()))
    left = set(docker("image", "ls", "-a", "-q", "--no-trunc").stdout.split())
    report["removed"] = sum(1 for i in going if i["id"] not in left)
    report["freed_bytes"] = max(0, free_bytes() - before)
    return report


if __name__ == "__main__":
    print(json.dumps(main(json.loads(sys.argv[1]))))
