#!/usr/bin/env bash
# Installs the collections of tests/ci-collections.txt from git, for CI.
#   tests/ci-collections.sh --check          only: the pins match requirements.yml
#   tests/ci-collections.sh <collections dir>
# PINS and REQUIREMENTS name other files (tests of this script).
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pins="${PINS:-$kit/tests/ci-collections.txt}"
requirements="${REQUIREMENTS:-$kit/requirements.yml}"
dest="${1:?usage: $0 --check | <collections dir>}"
test_only=" community.docker community.library_inventory_filtering_v1 "

fail=0
bad() { echo "$*" >&2; fail=1; }
declare -A pinned=()
urls=()
while read -r name version repository commit rest; do
	case "$name" in "" | "#"*) continue ;; esac
	[[ "$commit" =~ ^[0-9a-f]{40}$ && -z "$rest" ]] || bad "$name: want '<collection> <version> <repository> <40-digit commit>'"
	[[ "$repository" == https://github.com/*.git ]] || bad "$name: not an https GitHub repository: $repository"
	pinned["$name"]="$version"
	urls+=("git+$repository,$commit")
done < "$pins"

wanted="$(python3 - "$requirements" <<'P'
import sys, yaml
for c in yaml.safe_load(open(sys.argv[1]))["collections"]:
    print(c["name"], c["version"])
P
)"
[ -n "$wanted" ] || bad "no collection found in $requirements"
while read -r name version; do
	[ "${pinned[$name]:-}" = "$version" ] ||
		bad "$name is $version in requirements.yml and ${pinned[$name]:-missing} in tests/ci-collections.txt: resolve the new commit and update the pin"
done <<< "$wanted"
for name in "${!pinned[@]}"; do
	case "$test_only" in *" $name "*) continue ;; esac
	grep -q "^$name " <<< "$wanted" || bad "$name is pinned in tests/ci-collections.txt but not in requirements.yml"
done
# tests/role-e2e-inner.sh names community.docker's version for runs without the pins.
grep -qF "community.docker:${pinned[community.docker]:-missing} " "$kit/tests/role-e2e-inner.sh" ||
	bad "community.docker has another version in tests/role-e2e-inner.sh than in tests/ci-collections.txt"
[ "$fail" = 0 ] || exit 1
echo "collections: the pins match requirements.yml"
[ "$dest" != --check ] || exit 0

# Every collection is listed, so nothing is looked up on Galaxy (--no-deps).
ansible-galaxy collection install --no-deps -p "$dest" "${urls[@]}"
for name in "${!pinned[@]}"; do
	[ -f "$dest/ansible_collections/${name/.//}/MANIFEST.json" ] || { echo "$name was not installed" >&2; exit 1; }
done
