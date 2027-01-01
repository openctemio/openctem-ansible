#!/usr/bin/env bash
# Inside the DinD container of tests/role-e2e.sh only.
set -euo pipefail
expected="${1:?usage: role-e2e-inner.sh <dind container name> <from release> <to release>}"
from="${2:?from release}"
to="${3:?to release}"
[ -f /.dockerenv ] || { echo "not inside a container: refusing" >&2; exit 64; }
[ -z "${DOCKER_HOST:-}" ] || { echo "DOCKER_HOST is set: refusing" >&2; exit 64; }
[ "$(docker info --format '{{.Name}}')" = "$expected" ] && [ "$(hostname)" = "$expected" ] ||
	{ echo "not the DinD daemon: refusing" >&2; exit 64; }
echo "daemon: $expected (DinD, isolated storage)"
root=/e2e/opt
mkdir -p /e2e/inv/group_vars "$root"

# Target: Ubuntu 26.04 (python3.14, classic sudo as sudo.ws, uutils), with
# the DinD daemon's socket and CLI as its "host" Docker.
docker run -d --name e2e-target -v /var/run/docker.sock:/var/run/docker.sock \
	-v /usr/local/bin/docker:/usr/bin/docker:ro -v /usr/local/libexec/docker/cli-plugins:/usr/libexec/docker/cli-plugins:ro \
	-v /e2e:/e2e ubuntu:26.04 sleep infinity > /dev/null
docker exec e2e-target bash -c 'apt-get update -qq > /dev/null && apt-get install -y -qq python3 sudo openssl ca-certificates > /dev/null 2>&1'

cat > /e2e/inv/hosts.ini <<INV
[openctem]
target ansible_connection=community.docker.docker_api ansible_host=e2e-target ansible_python_interpreter=/usr/bin/python3.14 ansible_become_exe=/usr/bin/sudo.ws
INV
cat > /e2e/inv/group_vars/all.yml <<VARS
openctem_app_host: ctem.example.com
openctem_version: $from
openctem_ingress: loopback
openctem_root: $root
openctem_project: e2e
openctem_backup_before_upgrade: false
# The DinD daemon has no journal.
openctem_app_log_driver: json-file
apply_openctem: true
apply_rollback: true
VARS

# Controller: Python 3.13 + ansible-core 2.18 (the supported pair), the kit
# read-only, the pinned collections from the kit plus community.docker.
controller() {
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v /kit:/kit:ro -v /e2e:/e2e \
		-e ANSIBLE_COLLECTIONS_PATH=/kit/collections:/e2e/testcollections -e ANSIBLE_CONFIG=/kit/ansible.cfg \
		-e ANSIBLE_LOCAL_TEMP=/tmp/ansible -e ANSIBLE_FORCE_COLOR=0 -w /kit python:3.13-slim bash -c "
		set -e
		pip install -q 'ansible-core>=2.18,<2.19' 'requests' 'docker' > /dev/null 2>&1
		$1"
}
# CI has it in the kit's own collections already (tests/ci-collections.txt).
[ -d /kit/collections/ansible_collections/community/docker ] ||
	controller "ansible-galaxy collection install community.docker:5.4.0 -p /e2e/testcollections > /dev/null"

echo "== first deploy"
controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/50-openctem.yml" > /e2e/run1.log || true
grep -E 'PLAY RECAP' -A1 /e2e/run1.log | tail -1
grep -q 'failed=0' /e2e/run1.log || { tail -n 60 /e2e/run1.log; exit 1; }
grep -q 'unreachable=0' /e2e/run1.log

echo "== idempotence: second run changes nothing in the stack"
controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/50-openctem.yml" > /e2e/run2.log || true
grep -E 'PLAY RECAP' -A1 /e2e/run2.log | tail -1
grep -q 'failed=0' /e2e/run2.log || { tail -n 60 /e2e/run2.log; exit 1; }
if [ -e "$root/compose.prev.yml" ]; then echo "an unchanged redeploy created a rollback target"; exit 1; fi

echo "== a configuration the gateway refuses changes nothing of the running installation"
running() {
	docker inspect -f '{{.Id}} {{.State.StartedAt}}' "$(docker ps -q --filter label=com.docker.compose.project=e2e --filter label=com.docker.compose.service=gateway)"
	find "$root" -maxdepth 1 -name 'compose*' -exec sha256sum {} + | sort
	find "$root/releases" -type f -exec sha256sum {} + | sort
}
running > /e2e/before.txt
unchanged() { # unchanged <what> <said> <extra vars as JSON>
	printf '%s\n' "$3" > /e2e/refused.json
	controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/50-openctem.yml -e @/e2e/refused.json" > /e2e/run2b.log || true
	tr -s ' \n' ' ' < /e2e/run2b.log > /e2e/run2b.txt
	grep "$2.*running installation was not changed" /e2e/run2b.txt > /dev/null || { tail -n 60 /e2e/run2b.log; exit 1; }
	running > /e2e/after.txt
	diff /e2e/before.txt /e2e/after.txt || { echo "$1: the running installation was changed"; exit 1; }
	echo "  $1: refused; same gateway container, compose files and release files"
}
unchanged "a wrong setting" 'refuses its new configuration' '{"openctem_trusted_proxies":["not-an-address"]}'
unchanged "an image that cannot be pulled" 'could not be checked' '{"openctem_registry_mirror":"registry.invalid/openctemio","openctem_verify_signatures":false}'

echo "== secret files on the target: modes and numeric owners"
docker exec e2e-target bash -c "stat -c '%a %u:%g %n' $root/secrets $root/secrets/* | sort -k3"

echo "== upgrade $from -> $to, then rollback"
sed -i "s/^openctem_version: .*/openctem_version: $to/" /e2e/inv/group_vars/all.yml
controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/50-openctem.yml" > /e2e/run3.log || true
grep -q 'failed=0' /e2e/run3.log || { tail -n 60 /e2e/run3.log; exit 1; }
[ "$(cat "$root/state/deployed-version")" = "$to" ] || { echo "deployed-version not $to"; exit 1; }
grep -q "^# OpenCTEM $to\." "$root/compose.yml"
grep -q 'openctem-signer' "$root/compose.yml"  # the signer is on by default, in both versions
echo "  upgraded to $to, verify passed"

# A migration's database session that outlives its job: the rollback refuses
# while it is there, changes nothing, and goes on once it has ended.
e2e_pg="$(docker ps -q --filter label=com.docker.compose.project=e2e --filter label=com.docker.compose.service=postgres)"
docker exec -d "$e2e_pg" psql -U openctem_migrator -d openctem -c "SELECT pg_sleep(3600)"
sleep 2
session() { docker exec "$e2e_pg" psql -U postgres -qAt -c "SELECT $1 FROM pg_stat_activity WHERE usename = 'openctem_migrator'"; }
[ "$(session 'count(*)')" -ge 1 ] || { echo "no migrator session to test with"; exit 1; }
running > /e2e/before.txt
controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/71-rollback.yml -e openctem_migrate_stop_timeout=5" > /e2e/run3b.log || true
tr -s ' \n' ' ' < /e2e/run3b.log | grep -q 'Not rolled back, nothing was changed' || { tail -n 60 /e2e/run3b.log; exit 1; }
running > /e2e/after.txt
diff /e2e/before.txt /e2e/after.txt || { echo "a refused rollback changed the installation"; exit 1; }
[ "$(session 'count(*)')" -ge 1 ] || { echo "the refused rollback ended the session"; exit 1; }
session 'pg_terminate_backend(pid)' > /dev/null
echo "  rollback refused while a migration session was there; nothing changed"
controller "ansible-playbook -i /e2e/inv/hosts.ini playbooks/71-rollback.yml" > /e2e/run4.log || true
grep -q 'failed=0' /e2e/run4.log || { tail -n 60 /e2e/run4.log; exit 1; }
grep -q "^# OpenCTEM $from\." "$root/compose.yml" || { echo "rollback did not restore the previous compose file"; exit 1; }
[ "$(cat "$root/state/deployed-version")" = "$from" ] || { echo "deployed-version not $from after rollback"; exit 1; }
grep -E 'Rolled back' /e2e/run4.log | head -1

# ---- edge sensor (playbooks/70-edge-sensor.yml) with the REAL signed images ----
# The newest sensor release in versions.yml (openctem_sensor_releases): cosign
# verifies the sensor (and outbox) image against the sensor release workflow's
# identity at that tag, the images are pulled by digest, the seccomp profile is
# taken from the image, and compose starts what can start without a relay: in
# `public` mode the outbox. The edge itself stays down until paired (no code
# is given here). The folders are under /e2e, which the target and the DinD daemon share (bind mounts resolve in the daemon). The firewall is off: the target container has no CAP_NET_ADMIN
# (the rules are checked by tests/edge-sensor.sh with nft -c). The outbox uses 18443:
# it shares the daemon host with the stack deployed above, which holds 8443.
edge_rel="$(awk '/^openctem_sensor_releases:/{f=1;next} f&&/^[^ #]/{f=0} f&&/^  v[0-9]/{gsub(/[: ]/,"");print}' /kit/versions.yml | sort -V | tail -n 1)"
if [ -z "$edge_rel" ]; then echo "== edge sensor: no openctem_sensor_releases entry, skipped"; exit 0; fi
echo "== edge sensor $edge_rel: dir mode, then public mode (outbox)"
cat > /e2e/inv/hosts-edge.ini <<INV
[openctem_edge]
target ansible_connection=community.docker.docker_api ansible_host=e2e-target ansible_python_interpreter=/usr/bin/python3.14 ansible_become_exe=/usr/bin/sudo.ws
INV
cat > /e2e/inv/edge-vars.yml <<VARS
apply_edge_sensor: true
edge_sensor_version: $edge_rel
edge_sensor_firewall: false
edge_sensor_root: /e2e/edge
edge_sensor_data_root: /e2e/edge-data
edge_sensor_outbox_port: 18443
edge_outbox_allow_from: ["203.0.113.0/28"]
edge_sensor_outbox_client_pins: ["sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"]
VARS
edge_play() { controller "ansible-playbook -i /e2e/inv/hosts-edge.ini playbooks/70-edge-sensor.yml -e @/e2e/inv/edge-vars.yml $1"; }

edge_play "-e edge_sensor_mode=dir" > /e2e/edge1.log || true
grep -q 'failed=0' /e2e/edge1.log || { tail -n 60 /e2e/edge1.log; exit 1; }
grep -E 'PLAY RECAP' -A1 /e2e/edge1.log | tail -1
echo "  signed images verified and pulled; compose file rendered"
edge_play "-e edge_sensor_mode=dir" > /e2e/edge2.log || true
grep -q 'failed=0' /e2e/edge2.log || { tail -n 60 /e2e/edge2.log; exit 1; }
if ! grep -E 'PLAY RECAP' -A1 /e2e/edge2.log | tail -1 | grep -q 'changed=0'; then
	grep -E 'PLAY RECAP' -A1 /e2e/edge2.log | tail -1
	echo "an unchanged edge redeploy changed something"; exit 1
fi
echo "  second run: changed=0"
docker exec e2e-target bash -c "docker compose -p openctem-edge -f /e2e/edge/compose.yml config -q"
# Unpaired: the edge is not running, the status says so.
[ -z "$(docker exec e2e-target docker ps -q --filter label=com.docker.compose.project=openctem-edge)" ] || { echo "the edge ran without pairing"; exit 1; }
docker exec e2e-target bash -c "docker compose -p openctem-edge -f /e2e/edge/compose.yml run --rm --no-deps -T edge edge status" | tee /e2e/edge-status.txt
grep -q 'Paired: no' /e2e/edge-status.txt || { echo "edge status does not say unpaired"; exit 1; }
docker exec e2e-target bash -c "stat -c '%a %u:%g %n' /e2e/edge-data/dir /e2e/edge"

edge_play "-e edge_sensor_mode=public" > /e2e/edge3.log || true
grep -q 'failed=0' /e2e/edge3.log || {
	tail -n 60 /e2e/edge3.log
	docker exec e2e-target bash -c "docker ps -a --filter label=com.docker.compose.project=openctem-edge; docker logs --tail 30 openctem-edge-outbox-1 2>&1"
	exit 1
}
grep -E 'PLAY RECAP' -A1 /e2e/edge3.log | tail -1
outbox_state="$(docker exec e2e-target docker ps --filter label=com.docker.compose.project=openctem-edge --filter label=com.docker.compose.service=outbox --format '{{.Status}}')"
case "$outbox_state" in Up*) echo "  outbox running: $outbox_state" ;; *) echo "outbox not running: '$outbox_state'"; exit 1 ;; esac
echo "== edge sensor passed"
