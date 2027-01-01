#!/usr/bin/env bash
# The pinned feed relay image (versions.yml): signed by the sensor release
# workflow at the pinned tag, and it starts with the hardening the kit gives it
# and prints the seccomp profile the role installs. Pulls two images and runs
# them once, without names or volumes. Needs Docker and network.
#   tests/relay-image.sh
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin() { sed -n "s/^$1: *//p" "$kit/versions.yml"; }
version="$(pin openctem_sensor_relay_version)"
image="$(pin openctem_sensor_relay_image)"
cosign="$(pin openctem_cosign_image)"
case "$image" in
*":$version-relay@sha256:"*) ;;
*) echo "openctem_sensor_relay_image does not match openctem_sensor_relay_version $version: $image" >&2; exit 1 ;;
esac

docker run --rm "$cosign" verify \
	--certificate-identity "https://github.com/openctemio/sensor/.github/workflows/docker-publish.yml@refs/tags/$version" \
	--certificate-oidc-issuer https://token.actions.githubusercontent.com \
	"${image%%:*}@${image#*@}" >/dev/null

profile="$(docker run --rm --network=none --read-only --cap-drop=ALL --security-opt=no-new-privileges:true "$image" seccomp-profile)"
printf '%s' "$profile" | python3 -I -c 'import json,sys; assert json.load(sys.stdin)["defaultAction"]'
echo "relay image $version: signature and seccomp profile OK"
