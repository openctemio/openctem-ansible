#!/usr/bin/env bash
# The gateway of a release accepts the files vendored in this kit and every
# way the kit can set it up, and a configuration it refuses is stopped before
# any file the running gateway uses is changed. Uses the role's own tasks and
# the release's own gateway image (docker run, no network, removed at once).
#   tests/gateway-config.sh [vX.Y.Z ...]    (default: the newest release of versions.yml)
# Needs ansible-core, docker and fakeroot (the role's files belong to root).
set -euo pipefail
if [ "$(id -u)" -ne 0 ] && [ -z "${FAKEROOTKEY:-}" ]; then
	exec fakeroot -- "$0" "$@"
fi
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/octgateway.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
chmod 0755 "$work"
if [ "$#" -eq 0 ]; then
	set -- "$(awk '/^openctem_releases:/{f=1;next} f&&/^[^ #]/{f=0} f&&/^  v[0-9]/{gsub(/[: ]/,"");print}' "$kit/versions.yml" | sort -V | tail -n 1)"
fi
checked="$work/opt/state/gateway-check"
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; tail -n 25 "$work/play.log" | cut -c1-400; fails=$((fails + 1)); }

play() { # play <kit> <release> [-e k=v ...]
	local from="$1" version="$2"
	shift 2
	(cd "$from" && ansible-playbook tests/gateway-config.yml -e openctem_version="$version" -e openctem_root="$work/opt" "$@") > "$work/play.log" 2>&1
}
accepts() { # accepts <what> [-e k=v ...]
	local what="$1"
	shift
	if play "$kit" "$version" "$@"; then ok "$version: $what"; else bad "$version: $what"; fi
}
# A refused configuration leaves the directory the running gateway mounts as it was.
refuses() { # refuses <kit> <what> <said> [-e k=v ...]
	local from="$1" what="$2" said="$3" live="$work/opt/releases/$version" before rc=0
	shift 3
	echo "in use" > "$live/gateway/Caddyfile"
	before="$(cd "$live" && find . -type f -exec sha256sum {} + | sort)"
	play "$from" "$version" "$@" || rc=$?
	if [ "$rc" = 0 ]; then bad "$version: $what was accepted"
	elif ! [[ "$(tr -s ' \n' ' ' < "$work/play.log")" == *"running installation was not changed."*$said* ]]; then bad "$version: $what does not say what is wrong"
	elif [ "$before" != "$(cd "$live" && find . -type f -exec sha256sum {} + | sort)" ]; then bad "$version: $what changed files in use"
	else ok "$version: $what is refused, files in use unchanged"; fi
}

for version in "$@"; do
	accepts "tunnel, no console site" -e openctem_admin_site=off
	accepts "loopback, no console site" -e openctem_ingress=loopback -e openctem_admin_site=off
	accepts "loopback behind a named proxy" -e openctem_ingress=loopback -e openctem_admin_site=off \
		-e '{"openctem_trusted_proxies":["192.0.2.10/32"],"openctem_client_ip_headers":"True-Client-Ip"}'
	accepts "tunnel, console on its own name" -e openctem_admin_site=host -e openctem_admin_host=admin.example.com
	accepts "loopback, console on its own name" -e openctem_ingress=loopback -e openctem_admin_site=host -e openctem_admin_host=admin.example.com
	accepts "loopback, console on its own port" -e openctem_ingress=loopback -e openctem_admin_site=port
	refuses "$kit" "a proxy address that is none" 'It says: '*'not-an-address' -e openctem_ingress=loopback -e '{"openctem_trusted_proxies":["not-an-address"]}'
done

# The check itself cannot run: nothing is known about the configuration, so
# nothing is deployed either.
version="${*: -1}"
refuses "$kit" "a gateway image that cannot be pulled" 'The check needs docker and the image registry.invalid/' \
	-e openctem_admin_site=off -e openctem_registry_mirror=registry.invalid/openctemio
refuses "$kit" "a docker daemon that does not answer" 'The check needs docker' \
	-e openctem_admin_site=off -e "{\"test_environment\":{\"DOCKER_HOST\":\"unix://$work/no.sock\"}}"
refuses "$kit" "a server without docker" 'The check needs docker' \
	-e openctem_admin_site=off -e "{\"test_environment\":{\"PATH\":\"$work/none\"}}"

# A gateway file this kit does not carry: the reason a new release can be
# refused although every file it has is intact.
broken="$work/kit"
mkdir -p "$broken"
cp -R "$kit/roles" "$kit/tests" "$kit/versions.yml" "$kit/ansible.cfg" "$broken/"
files="$broken/roles/openctem/files/release/$version"
rm -- "$files/gateway/sensors/off.wrappers"
sed -i '\#gateway/sensors/off.wrappers$#d' "$files/SHA256SUMS"
refuses "$broken" "a kit without one of the gateway's files" 'off.wrappers' -e openctem_admin_site=off
[ ! -e "$checked" ] || { echo "FAIL the checked copy was left behind"; fails=$((fails + 1)); }

# A run cut off in the middle of the check (the connection is lost): the files
# in use are untouched, what is left lies outside the releases the containers
# mount, and the next run removes it. The stub stops the play where the
# gateway would run, and keeps what docker was called with.
mkdir -p "$work/stub"
cat > "$work/stub/docker" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$work/docker.args"
stat -c %a "$checked/env" > "$work/env.mode"
touch "$work/reached"
sleep 60
STUB
chmod 0755 "$work/stub/docker"
live="$work/opt/releases/$version"
echo "in use" > "$live/gateway/Caddyfile"
before="$(cd "$live" && find . -type f -exec sha256sum {} + | sort)"
(cd "$kit" && PATH="$work/stub:$PATH" exec setsid ansible-playbook tests/gateway-config.yml -e openctem_version="$version" -e openctem_root="$work/opt" -e openctem_admin_site=off) > "$work/play.log" 2>&1 &
pid=$!
for _ in $(seq 1 120); do [ ! -e "$work/reached" ] || break; sleep 0.5; done
kill -9 -- "-$pid" 2> /dev/null || true
wait "$pid" 2> /dev/null || true
if [ ! -e "$work/reached" ]; then bad "$version: the cut-off run never reached the check"
elif [ "$before" != "$(cd "$live" && find . -type f -exec sha256sum {} + | sort)" ]; then bad "$version: a cut-off run changed files in use"
else ok "$version: a cut-off run leaves the files in use unchanged"; fi
if [ "$(cat "$work/env.mode")" = 400 ] && ! grep -q OPENCTEM_ "$work/docker.args"; then ok "$version: settings go to docker in a file only its owner reads"
else bad "$version: a setting is visible in docker's arguments"; fi
if [ -e "$checked" ]; then echo leftover > "$checked/gateway/Caddyfile"; else bad "$version: the cut-off run left nothing to test with"; fi
accepts "the run after a cut-off one" -e openctem_admin_site=off
if [ ! -e "$checked" ] && ! grep -q leftover "$live/gateway/Caddyfile"; then ok "$version: the leftovers are gone"; else bad "$version: leftovers of the cut-off run remain"; fi
if grep -rn gateway-check "$kit/roles" | grep -v 'tasks/gateway_check.yml'; then bad "something else uses the checked copy"; else ok "no compose file or script names the checked copy"; fi

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
