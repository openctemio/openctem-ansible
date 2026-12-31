#!/usr/bin/env bash
# Old release images after a deploy: which go and which stay (digest-only,
# used by a stopped container, named by compose.prev.yml, another registry,
# fewer releases than kept, unknown release), check mode, the off switch, a
# refused removal. Stub `docker`: no Docker, no host touched. Needs
# ansible-core.
#   tests/old-images.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
s="$work/state"
mkdir -p "$work/bin" "$work/opt" "$s"
fail() { echo "FAILED: $*" >&2; [ ! -f "$work/out" ] || cat "$work/out" >&2; exit 1; }

# State: images.json, containers.json, refuse (references Docker will not
# remove), calls. An image is gone when its last reference is removed.
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
s = os.environ["STUB"]
args = sys.argv[1:]
open(s + "/calls", "a").write(" ".join(args) + "\n")
def load(name):
    return json.load(open(s + "/" + name))
images, containers = load("images.json"), load("containers.json")
if args[:1] == ["ps"]:
    print("\n".join(c["Id"] for c in containers if "-aq" in args or c["Running"]))
elif args[:2] == ["container", "inspect"]:
    print(json.dumps([c for c in containers if c["Id"] in args[2:]]))
elif args[:2] == ["image", "ls"]:
    # As Docker 29 with the classic store: an image without a tag is listed
    # only with -a.
    print("\n".join(i["Id"] for i in images if i["RepoTags"] or "-a" in args or "-aq" in args))
elif args[:2] == ["image", "inspect"]:
    print(json.dumps([i for i in images if i["Id"] in args[2:]]))
elif args[:2] == ["image", "rm"]:
    ref = args[-1]
    if ref in open(s + "/refuse").read().split():
        sys.exit("Error response from daemon: conflict: unable to delete " + ref)
    for i in images:
        if ref in i["RepoTags"] + i["RepoDigests"]:
            i["RepoTags"] = [r for r in i["RepoTags"] if r != ref]
            i["RepoDigests"] = [r for r in i["RepoDigests"] if r != ref]
            break
    else:
        sys.exit("Error: No such image: " + ref)
    json.dump([i for i in images if i["RepoTags"] or i["RepoDigests"]], open(s + "/images.json", "w"))
elif args[:1] != ["info"]:
    sys.exit("stub docker: unexpected " + " ".join(args))
STUB
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" STUB="$s" ANSIBLE_CONFIG="$kit/ansible.cfg" ANSIBLE_ROLES_PATH="$kit/roles"

# Releases v9.0.0 ... v9.4.0 with a server and a web image each; the web image
# of v9.1.0 and v9.2.0 is the same one. v9.0.0 has the older server name.
python3 - "$work" <<'PY'
import json, sys
d = lambda c: "sha256:" + c * 64
o = "ghcr.io/openctemio/"
rel = {}
for v, server, a, w in [("v9.0.0", "openctem-api", "0", "5"), ("v9.1.0", "openctem-server", "1", "6"),
                        ("v9.2.0", "openctem-server", "2", "6"), ("v9.3.0", "openctem-server", "3", "8"),
                        ("v9.4.0", "openctem-server", "4", "9")]:
    rel[v] = {"api": o + server + "@" + d(a), "web": o + "openctem-web@" + d(w)}
json.dump({"openctem_releases": rel, "openctem_version": "v9.4.0", "openctem_app_host": "ctem.example.com",
           "openctem_root": sys.argv[1] + "/opt"}, open(sys.argv[1] + "/vars.json", "w"))
PY

# host <release numbers on the host...>: a fresh host with those releases'
# images, pulled by digest (no tag), and the running release's containers.
host() {
	python3 - "$s" "$work/vars.json" "$@" <<'PY'
import json, sys
s, v = sys.argv[1], json.load(open(sys.argv[2]))
images = {}
for n in sys.argv[3:]:
    for ref in v["openctem_releases"]["v9.%s.0" % n].values():
        images[ref] = {"Id": "id-" + ref, "RepoTags": [], "RepoDigests": [ref]}
json.dump(list(images.values()), open(s + "/images.json", "w"))
run = v["openctem_releases"]["v9.4.0"]["api"]
json.dump([{"Id": "c1", "Running": True, "Image": "id-" + run, "Config": {"Image": run}}], open(s + "/containers.json", "w"))
PY
	: > "$s/refuse"
	: > "$s/calls"
	rm -f "${work:?}/opt"/*
}
# add <ref> [tag]: one more image on the host
add() {
	python3 -c 'import json,sys
p, ref = sys.argv[1], sys.argv[2]
i = json.load(open(p))
tag = sys.argv[3:]
i.append({"Id": "id-" + ref, "RepoTags": tag, "RepoDigests": [] if "@" not in ref else [ref]})
json.dump(i, open(p, "w"))' "$s/images.json" "$@"
}
# stopped <ref>: a container that is not running uses it
stopped() {
	python3 -c 'import json,sys
p, ref = sys.argv[1], sys.argv[2]
c = json.load(open(p))
c.append({"Id": "c2", "Running": False, "Image": "id-" + ref, "Config": {"Image": ref}})
json.dump(c, open(p, "w"))' "$s/containers.json" "$1"
}
ref() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["openctem_releases"][sys.argv[2]][sys.argv[3]])' "$work/vars.json" "$@"; }
has() { python3 -c 'import json,sys; sys.exit(not any(sys.argv[2] in i["RepoDigests"] + i["RepoTags"] for i in json.load(open(sys.argv[1]))))' "$s/images.json" "$1"; }
kept() { local r; for r in "$@"; do has "$r" || fail "removed, should stay: $r"; done; }
gone() { local r; for r in "$@"; do ! has "$r" || fail "stayed, should go: $r"; done; }
play() { ansible-playbook -i localhost, "$kit/tests/old-images.yml" -e "@$work/vars.json" "$@" > "$work/out" 2>&1; }
said() { grep -qF -- "$1" <<< "$(tr -s ' \n' ' ' < "$work/out")" || fail "expected in the output: $1"; }
removals() { grep -c '^image rm' "$s/calls" || true; }

echo "== digest-only images: the running release and two to go back to stay"
host 0 1 2 3 4
play || fail "the play"
gone "$(ref v9.0.0 api)" "$(ref v9.0.0 web)" "$(ref v9.1.0 api)"
# v9.1.0's web image is also v9.2.0's.
kept "$(ref v9.2.0 api)" "$(ref v9.2.0 web)" "$(ref v9.3.0 api)" "$(ref v9.4.0 api)" "$(ref v9.4.0 web)"
said 'Releases kept: v9.4.0, v9.3.0, v9.2.0.'
said 'Removed 3 old image(s),'
said 'GB came free.'
said 'changed=1'
! grep -E '(^| )prune( |$)|^volume|^system| -f( |$)|--force' "$s/calls" || fail "prune, force or volumes"

echo "== used by a stopped container, named by compose.prev.yml"
host 0 1 2 3 4
stopped "$(ref v9.0.0 api)"
printf 'services:\n  api:\n    image: %s\n' "$(ref v9.1.0 api)" > "$work/opt/compose.prev.yml"
play || fail "the play"
kept "$(ref v9.0.0 api)" "$(ref v9.1.0 api)"
gone "$(ref v9.0.0 web)"
said 'Kept 2 old image(s) still used'

echo "== same names in another registry, other software, unknown release"
host 0 2 3 4
foreign="registry.example.com/openctemio/$(ref v9.0.0 web | cut -d/ -f3)"
other="docker.io/library/postgres@sha256:$(printf '%064d' 7)"
unknown="ghcr.io/openctemio/openctem-web@sha256:$(printf '%064d' 7)"
add "$foreign"; add "$other"; add "$unknown"
play || fail "the play"
kept "$foreign" "$other" "$unknown"
gone "$(ref v9.0.0 web)"
said 'whose release is not in versions.yml'
said "$unknown"

echo "== the registry mirror's images are the kit's too"
host 2 3 4
mirrored="$(ref v9.0.0 api | sed 's|ghcr.io/openctemio/|registry.example.com/mirror/|')"
add "$mirrored"
play -e openctem_registry_mirror=registry.example.com/mirror/ || fail "the play"
gone "$mirrored"

echo "== fewer releases than are kept"
host 3 4
play || fail "the play"
[ "$(removals)" = 0 ] || fail "removed with only two releases"
said 'Removed 0 old image(s)'
said 'changed=0'

echo "== how many are kept is a setting"
host 0 1 2 3 4
play -e openctem_keep_versions=1 || fail "the play"
gone "$(ref v9.3.0 api)" "$(ref v9.2.0 api)"
kept "$(ref v9.4.0 api)" "$(ref v9.4.0 web)"

echo "== check mode lists and removes nothing"
host 0 1 2 3 4
play --check || fail "check mode"
[ "$(removals)" = 0 ] || fail "removed in check mode"
said 'Would remove 3 image(s).'
said "v9.0.0 $(ref v9.0.0 api)"

echo "== switched off"
for off in 0 false False; do
	host 0 1 2 3 4
	play -e openctem_keep_versions="$off" || fail "off with $off"
	[ ! -s "$s/calls" ] || fail "asked Docker although off ($off)"
done

echo "== Docker refuses a removal: a warning, the play goes on"
host 0 1 2 3 4
ref v9.0.0 api > "$s/refuse"
play || fail "a refused removal failed the play"
said 'WARNING: not removed:'
said 'failed=0'
said 'Removed 2 old image(s),'
kept "$(ref v9.0.0 api)"

echo "== Docker does not answer: nothing removed, a warning"
host 0 1 2 3 4
echo 'not json' > "$s/containers.json"
play || fail "a broken docker failed the play"
said 'WARNING: old images were not removed'
[ "$(removals)" = 0 ] || fail "removed without knowing what is in use"

echo "== a long release list (more than one command-line argument may hold)"
python3 - "$work" <<'PY'
import json, sys
v = json.load(open(sys.argv[1] + "/vars.json"))
for n in range(700):
    v["openctem_releases"]["v8.0.%d" % n] = {k: "ghcr.io/openctemio/openctem-%s@sha256:%s%060d" % (name, k[0] * 4, n)
                                            for k, name in (("api", "server"), ("web", "web"))}
assert len(json.dumps(v["openctem_releases"])) > 150000
json.dump(v, open(sys.argv[1] + "/big.json", "w"))
PY
host 0 1 2 3 4
play -e "@$work/big.json" -e openctem_registry_mirror=registry.example.com/mirror || fail "the play"
said 'Removed 3 old image(s),'
gone "$(ref v9.0.0 api)"

echo "== only after a verified deploy: a failed one ends before this step"
python3 - "$kit/roles/openctem/tasks" <<'PY' || fail "the step is not after the verified deploy"
import sys, yaml
main = yaml.safe_load(open(sys.argv[1] + "/main.yml"))
names = [t["name"] for t in main]
assert names.index("Images of old releases") > names.index("Deploy with the backup timer paused")
deploy = yaml.safe_load(open(sys.argv[1] + "/deploy.yml"))
block = next(t for t in deploy if "rescue" in t)
assert "ansible.builtin.fail" in block["rescue"][-1]
assert "Verify health and routing" in [t["name"] for t in block["block"]]
PY
echo "old images: ok"
