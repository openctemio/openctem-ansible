#!/usr/bin/env bash
# Feed relay sensor: renders the compose file, the egress script, the verify
# script and openctem-relay-command for a fixture release flagged
# relay_tokens, and checks the settings validation and that the token never
# reaches a log. Needs ansible-core and PyYAML; no Docker, no host touched.
#   tests/feed-relay.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
cd "$kit"
fx="@$kit/tests/fixtures/relay-release.yml"

render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e "$fx" -e render_dir="$work/$name" -e openctem_root="$work/$name" "$@" >/dev/null
}

render off
render on -e openctem_feed_relay_sensor=true
# Off: nothing of the relay is rendered.
! grep -q 'relay-sensor\|SIGNER_PUBLISH_DIR\|relay_egress' "$work/off/compose.yml"
! grep -q '172\.30\.88' "$work/off/scripts/openctem-egress"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
c = yaml.safe_load(open(f"{w}/on/compose.yml"))
s = c["services"]
r = s["relay-sensor"]
# Hardened: read-only root, no capability, no privilege gain, the image's seccomp profile, limits.
assert r["read_only"] is True and r["cap_drop"] == ["ALL"], r
assert "no-new-privileges:true" in r["security_opt"], r
assert any(o.startswith("seccomp=") and o.endswith("/relay-sensor/seccomp.json") for o in r["security_opt"]), r
lim = r["deploy"]["resources"]["limits"]
assert lim["memory"] == "256m" and lim["cpus"] == "0.5" and lim["pids"] == 128, lim
assert "@sha256:" in r["image"] and "-relay@" in r["image"], r["image"]
e = r["environment"]
assert e["SENSOR_SHARED_MODE"] == "1" and e["SENSOR_FEED_RELAY"] == "1" and e["SENSOR_SANDBOX"] == "required", e
assert e["SENSOR_API_URL"].startswith("https://"), e
# The signer key comes from the signer's own volume, read-only; never from the API.
assert e["SENSOR_JOB_SIGNING_KEYS_FILE"] == "/etc/openctem/signer-pub/signer.pub", e
assert "signer-pub:/etc/openctem/signer-pub:ro" in r["volumes"], r["volumes"]
assert s["signer"]["environment"]["SIGNER_PUBLISH_DIR"] == "/var/lib/openctem-signer-pub"
assert not any("signer-pub" in v for v in s["api"].get("volumes", [])), "signer-pub mounted into the API"
# Its own outbound network only: no datastore, no origin network.
assert r["networks"] == ["relay_egress"], r["networks"]
assert c["networks"]["relay_egress"]["ipam"]["config"][0]["subnet"] == "172.30.88.0/24"
# Enrollment: a relay token from the server-side env file, no log driver.
en = s["relay-sensor-enrollment"]
assert en["command"][:3] == ["sensor-token", "-from-env", "SENSOR_RELAY_ENROLLMENT_TOKEN"] and "-feed-relay" in en["command"], en
assert en["logging"]["driver"] == "none", en
assert r["depends_on"]["relay-sensor-enrollment"]["condition"] == "service_completed_successfully"
assert "octe_" not in open(f"{w}/on/compose.yml").read()
PY
# The API is told it was installed by this kit (on or off), so the console can
# name the kit's commands.
python3 -I - "$work" <<'PY'
import sys, yaml
for n in ("off", "on"):
    e = yaml.safe_load(open(f"{sys.argv[1]}/{n}/compose.yml"))["services"]["api"]["environment"]
    assert e.get("OPENCTEM_INSTALL_KIND") == "kit", (n, e.get("OPENCTEM_INSTALL_KIND"))
PY
# A directory rendered to run without Ansible carries the relay command too
# (the newest vendored release, which is flagged relay_tokens).
newest="$(ls roles/openctem/files/release | sort -V | tail -n 1)"
ansible-playbook scripts/render-standalone.yml -e out_dir="$work/standalone" \
	-e openctem_version="$newest" -e openctem_app_host=ctem.example.com >/dev/null
[ -x "$work/standalone/scripts/openctem-relay-command" ] || { echo "standalone render lacks openctem-relay-command" >&2; exit 1; }
bash -n "$work/standalone/scripts/openctem-relay-command"
grep -q 'signer pubkey' "$work/standalone/scripts/openctem-relay-command"
grep -q 'scripts/openctem-relay-command' "$work/standalone/NEXT-STEPS.md"
# Egress: the relay's network is restricted to HTTPS.
grep -q "HTTPS_ONLY=(172.30.88.0/24)" "$work/on/scripts/openctem-egress"
grep -q -- '--dport 443 -j RETURN' "$work/on/scripts/openctem-egress"
# The scripts parse; verify checks the relay; the relay command reads the signer locally.
for f in openctem-egress openctem-verify openctem-relay-command; do bash -n "$work/on/scripts/$f"; done
grep -q 'feed relay sensor' "$work/on/scripts/openctem-verify"
! grep -q 'feed relay sensor' "$work/off/scripts/openctem-verify"
grep -q 'signer pubkey' "$work/on/scripts/openctem-relay-command"
grep -q -- '-print-run-command' "$work/on/scripts/openctem-relay-command"
# A release without the flag: the command refuses instead of printing.
ansible-playbook tests/render.yml -e render_dir="$work/legacy" >/dev/null
grep -q 'cannot print a relay command' "$work/legacy/scripts/openctem-relay-command"

# The token task never logs (no_log) and the token is generated on the server.
python3 -I - "$kit/roles/openctem/tasks/relay_sensor.yml" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
t = [x for x in tasks if "token" in x["name"].lower() and "ansible.builtin.shell" in x]
assert t and all(x.get("no_log") is True for x in t), t
assert "openssl rand" in t[0]["ansible.builtin.shell"]["cmd"]
PY

# Validation.
check() { ansible-playbook tests/feed-relay-checks.yml "$@" >/dev/null 2>&1; }
ok() { check -e "$fx" "$@" || { echo "expected to pass: $*" >&2; exit 1; }; }
no() { ! check -e "$fx" "$@" || { echo "expected to fail: $*" >&2; exit 1; }; }
ok
ok -e openctem_feed_relay_sensor=true
ok -e openctem_feed_relay_sensor=true -e openctem_feed_relay_sensor_name=relay-dc1
no -e openctem_feed_relay_sensor=true -e openctem_job_signer=false
no -e openctem_feed_relay_sensor=true -e 'openctem_feed_relay_sensor_name=relay;id'
no -e openctem_feed_relay_sensor=true -e openctem_feed_relay_sensor_api_url=http://ctem.example.com
no -e openctem_feed_relay_sensor=true -e openctem_feed_relay_sensor_api_url=https://ctem.example.com/x
no -e openctem_feed_relay_sensor=true -e openctem_feed_relay_sensor_mem=lots
# A release without the flag refuses the relay.
! ansible-playbook tests/feed-relay-checks.yml -e openctem_feed_relay_sensor=true >/dev/null 2>&1 || { echo "expected to fail without the release flag" >&2; exit 1; }
ansible-playbook tests/feed-relay-checks.yml >/dev/null 2>&1 || { echo "off must pass on any release" >&2; exit 1; }
echo "feed relay tests passed"
