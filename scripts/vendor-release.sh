#!/usr/bin/env bash
# Vendor the gateway config and the least-privilege SQL of an OpenCTEM release
# into roles/openctem/files/release/<tag>/, and print the image digests to put
# into roles/openctem/defaults/main.yml (openctem_releases).
#
#   scripts/vendor-release.sh v0.9.7
#   scripts/vendor-release.sh --layout v0.21.0   # print the release's backend directory only
#   scripts/vendor-release.sh --audit-sink v0.22.0   # print removed, required or none only
#   scripts/vendor-release.sh --server-image v0.23.0 # print the server image name only
#
# Runs on the controller. Needs git and docker (buildx imagetools, read-only
# registry lookups). Review the diff against the previous release before use:
# the gateway's planes.caddy changes when the API adds a route plane.
set -euo pipefail
layout_only=false
audit_only=false
server_image_only=false
if [ "${1:-}" = --layout ]; then layout_only=true; shift; fi
if [ "${1:-}" = --audit-sink ]; then audit_only=true; shift; fi
if [ "${1:-}" = --server-image ]; then server_image_only=true; shift; fi
tag="${1:?usage: $0 [--layout|--audit-sink|--server-image] vX.Y.Z}"
case "$tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "not a release tag: $tag" >&2; exit 2 ;; esac
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="$kit/roles/openctem/files/release/$tag"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# OPENCTEM_REPO points the tests at a local repository.
git clone -q --depth 1 --branch "$tag" "${OPENCTEM_REPO:-https://github.com/openctemio/openctem.git}" "$work/src"
# The Go backend directory of the OpenCTEM repository, read from the release
# itself: server/ since the backend directory rename, api/ in the releases
# before it (source layout only; image names and contents are unchanged).
backend=""
for d in server api; do
  if [ -d "$work/src/$d/deploy" ]; then backend="$d"; break; fi
done
if [ -z "$backend" ]; then
  echo "$tag has neither server/deploy nor api/deploy: not an OpenCTEM release layout this script knows" >&2
  exit 1
fi
if [ "$layout_only" = true ]; then echo "$backend"; exit 0; fi
# The administrators' audit stream, read from the release itself:
#   removed   its server refuses ADMIN_AUDIT_SINK* without an extension that
#             declares it (the release's own images do not include the stream);
#   required  its server has the stream and refuses MANAGED_SERVICE=true without it;
#   none      a release from before the stream.
# Getting this wrong renders a sink the API refuses at start, so it is not left
# to a hand edit of versions.yml.
audit_sink=none
if grep -qs '"ADMIN_AUDIT_SINK"' "$work/src/$backend/internal/extensionhost/removed_settings.go"; then
  audit_sink=removed
elif grep -qs 'ADMIN_AUDIT_SINK' "$work/src/$backend/internal/config/config.go"; then
  audit_sink=required
fi
if [ "$audit_only" = true ]; then echo "$audit_sink"; exit 0; fi
# The server image's name, read from the release's own publish workflow:
# openctem-server from v0.23.0, openctem-api in the releases before it (a
# hotfix of an older line keeps its line's name). Both go under the key `api`
# of openctem_releases, so the entries of older releases stay valid.
publish="$work/src/.github/workflows/docker-publish.yml"
server_image=""
for n in openctem-server openctem-api; do
  if grep -qE "^[[:space:]]*- \{ name: $n," "$publish" 2>/dev/null; then server_image="$n"; break; fi
done
if [ -z "$server_image" ]; then
  echo "$tag publishes neither openctem-server nor openctem-api (.github/workflows/docker-publish.yml): not a release this script knows" >&2
  exit 1
fi
if [ "$server_image_only" = true ]; then echo "$server_image"; exit 0; fi
src="$work/src/$backend/deploy"
mkdir -p "$dest/gateway/modes" "$dest/gateway/sensors" "$dest/postgres"
cp "$src/gateway/Caddyfile" "$src/gateway/planes.caddy" "$src/gateway/entrypoint.sh" "$dest/gateway/"
cp "$src/gateway/modes/http.global" "$dest/gateway/modes/"
cp "$src/gateway/sensors/off.wrappers" "$dest/gateway/sensors/"
cp "$src/postgres/least-privilege-roles.sql" "$dest/postgres/"
sums=(gateway/Caddyfile gateway/entrypoint.sh gateway/modes/http.global
  gateway/planes.caddy gateway/sensors/off.wrappers postgres/least-privilege-roles.sql)
# The platform console's own site (releases that ship the console plane).
admin_plane=false
if [ -f "$src/gateway/admin/on.site" ]; then
  admin_plane=true
  mkdir -p "$dest/gateway/admin"
  cp "$src/gateway/admin/off.site" "$src/gateway/admin/off.tenant" "$src/gateway/admin/on.site" "$src/gateway/admin/on.tenant" "$dest/gateway/admin/"
  cp "$src/gateway/modes/http.admin" "$dest/gateway/modes/"
  sums+=(gateway/admin/off.site gateway/admin/off.tenant gateway/admin/on.site gateway/admin/on.tenant gateway/modes/http.admin)
fi
# The console as its own service (image openctem-console) shares the gateway's
# server settings with the main site; the release flags then console_service.
console_service=false
if [ -f "$src/gateway/servers.common" ]; then
  console_service=true
  cp "$src/gateway/servers.common" "$dest/gateway/"
  sums+=(gateway/servers.common)
fi
# The console's own database role (the bootstrap script knows admin_user).
console_db_role=false
if grep -qF ':{?admin_user}' "$src/postgres/least-privilege-roles.sql"; then
  console_db_role=true
fi
# Relay tokens: the release's bootstrap-admin designates a relay sensor when it
# enrolls and prints the relay command for another host (-print-run-command).
relay_tokens=false
if grep -qs 'print-run-command' "$work/src/$backend/internal/tools/bootstrapadmin/sensor_token.go"; then
  relay_tokens=true
fi
( cd "$dest" && sha256sum "${sums[@]}" > SHA256SUMS )
echo "vendored into $dest"
echo "openctem_releases entry (verify each with cosign before committing):"
echo "  $tag:"
[ "$admin_plane" = false ] || echo "    admin_plane: true"
[ "$console_service" = false ] || echo "    console_service: true"
[ "$console_db_role" = false ] || echo "    console_db_role: true"
[ "$relay_tokens" = false ] || echo "    relay_tokens: true"
[ "$audit_sink" != removed ] || echo "    admin_audit_sink_removed: true"
[ "$audit_sink" != required ] || echo "    admin_audit_sink_required: true"
names=("$server_image" openctem-web openctem-gateway migrations)
[ "$console_service" = false ] || names+=(openctem-console)
for name in "${names[@]}"; do
  d="$(docker buildx imagetools inspect "ghcr.io/openctemio/$name:$tag" --format '{{json .Manifest.Digest}}' | tr -d '"')"
  case "$name" in
    openctem-server | openctem-api) key=api ;;
    *) key="${name#openctem-}" ;;
  esac
  echo "    $key: ghcr.io/openctemio/$name@$d"
done
echo "not in the entry: add 'migrates_while_serving: true' only after reading every migration since the entry below it (versions.yml says when)"
echo "then, with the entry in versions.yml: tests/gateway-config.sh $tag   # its gateway accepts these files (CI runs it too)"
