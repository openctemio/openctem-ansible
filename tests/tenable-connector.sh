#!/usr/bin/env bash
# Bundled Tenable.sc connector: renders the compose file, the secrets, egress and verify
# scripts for a fixture release flagged connector_token and checks hardening, the own
# network, the deny ranges, the token handling and the settings validation. Needs
# ansible-core and PyYAML; no Docker daemon is used, no host touched.
#   tests/tenable-connector.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
cd "$kit"
fx="@$kit/tests/fixtures/tenable-release.yml"

render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e "$fx" -e render_dir="$work/$name" -e openctem_root="$work/$name" "$@" >/dev/null
}

render on
render off -e openctem_tenable_connector_enabled=false
# A release without the flag renders nothing (default on, nothing to register with).
ansible-playbook tests/render.yml -e render_dir="$work/legacy" -e openctem_root="$work/legacy" >/dev/null
for d in off legacy; do
	! grep -q 'tenable-connector\|TENABLE_SC\|tenable_connector' "$work/$d/compose.yml"
	! grep -q 'tenable_connector_enrollment_token\|tenable-connector.env' "$work/$d/scripts/openctem-secrets"
	! grep -q 'Tenable.sc connector' "$work/$d/scripts/openctem-verify"
done
# Off: the signer publishes nothing (no relay, no connector).
! grep -q 'SIGNER_PUBLISH_DIR' "$work/off/compose.yml"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
raw = open(f"{w}/on/compose.yml").read()
c = yaml.safe_load(raw)
s = c["services"]
t = s["tenable-connector"]
assert t["read_only"] is True and t["cap_drop"] == ["ALL"], t
assert "no-new-privileges:true" in t["security_opt"], t
assert not any(o.startswith("seccomp=") for o in t["security_opt"]), "default seccomp expected"
assert t["user"] == "65532:65532" and "healthcheck" not in t and t["restart"] == "unless-stopped"
assert "ports" not in t
lim = t["deploy"]["resources"]["limits"]
assert lim["memory"] == "256m" and lim["cpus"] == "0.5" and lim["pids"] == 128, lim
assert t["image"].startswith("ghcr.io/openctemio/connector-tenable:v0.4.0@sha256:"), t["image"]
e = t["environment"]
assert e["TENABLE_SC_MANAGED"] == "1" and e["SENSOR_API_URL"] == "https://ctem.example.com", e
assert "SENSOR_CA_CERT_FILE" not in e and e["SENSOR_NAME"] == "platform-tenable-sc"
assert e["SENSOR_JOB_SIGNING_KEYS_FILE"] == "/etc/openctem/signer-pub/signer.pub"
assert "signer-pub:/etc/openctem/signer-pub:ro" in t["volumes"], t["volumes"]
assert not any("signer-pub" in v for v in s["api"].get("volumes", []))
# Its own network, and only that one: never a datastore, the api, the signer or the console.
assert t["networks"] == ["tenable_connector_egress"], t["networks"]
for name, svc in s.items():
    if name != "tenable-connector":
        nets = svc.get("networks", [])
        nets = list(nets) if not isinstance(nets, dict) else list(nets)
        assert "tenable_connector_egress" not in nets, name
assert c["networks"]["tenable_connector_egress"]["ipam"]["config"][0]["subnet"] == "172.30.89.0/24"
assert "internal" not in c["networks"]["tenable_connector_egress"]
# Deny ranges: every subnet of the kit, its own included.
deny = e["TENABLE_SC_DENY_RANGES"].split(",")
for n in (80, 81, 82, 83, 84, 86, 87, 88, 89):
    assert f"172.30.{n}.0/24" in deny, (n, deny)
# Registration: the installer's token from the env file, after migrations, same DB env as the other one-shots.
en = s["tenable-connector-enrollment"]
assert en["command"] == ["connector-token", "-if-missing", "-optional", "-from-env", "TENABLE_CONNECTOR_ENROLLMENT_TOKEN",
                         "-ttl", "720h", "-name", "platform-tenable-sc"], en["command"]
assert en["entrypoint"] == ["/app/bootstrap-admin"] and en["networks"] == ["data"]
assert en["depends_on"]["migrate"]["condition"] == "service_completed_successfully"
assert t["depends_on"]["tenable-connector-enrollment"]["condition"] == "service_completed_successfully"
assert en["environment"]["DB_HOST"] == "postgres"
assert "octe_" not in raw
PY
# The rendered file is valid compose (client-side only: no daemon, no container).
if docker compose version >/dev/null 2>&1; then
	for f in $(grep -oE "$work/on/[^ ]*\.env$" "$work/on/compose.yml" | sort -u); do mkdir -p "$(dirname "$f")"; : > "$f"; done
	docker compose -p ci-tenable -f "$work/on/compose.yml" config --quiet
fi
# Extra deny entries are appended.
render extra -e '{"openctem_tenable_connector_deny_extra": ["192.0.2.10", "198.51.100.0/24"]}'
grep -q 'TENABLE_SC_DENY_RANGES:.*172.30.89.0/24,192.0.2.10,198.51.100.0/24' "$work/extra/compose.yml"
# Secrets: generated once on the server, 49 [A-Za-z0-9], files 0400, nothing printed.
bash -n "$work/on/scripts/openctem-secrets"
grep -q 'tenable_connector_enrollment_token' "$work/on/scripts/openctem-secrets"
grep -q "tr -dc 'A-Za-z0-9' | cut -c1-49" "$work/on/scripts/openctem-secrets"
grep -q 'put tenable-connector.env' "$work/on/scripts/openctem-secrets"
# Run the generator for real in a scratch directory and check the shape.
sed -e "s#^d='.*'#d='$work/secrets'#" -e '/^chown /d' "$work/on/scripts/openctem-secrets" > "$work/gen.sh"
mkdir -p "$work/secrets"
bash "$work/gen.sh" > "$work/gen.out" 2>&1 || { cat "$work/gen.out" >&2; exit 1; }
grep -Eq '^octe_[A-Za-z0-9]{49}$' "$work/secrets/tenable_connector_enrollment_token"
[ "$(stat -c %a "$work/secrets/tenable_connector_enrollment_token")" = 400 ]
[ "$(stat -c %a "$work/secrets/tenable-connector.env")" = 400 ]
! grep -q 'octe_' "$work/gen.out"
tok="$(cat "$work/secrets/tenable_connector_enrollment_token")"
grep -qx "SENSOR_ENROLLMENT_TOKEN=$tok" "$work/secrets/tenable-connector.env"
grep -qx "TENABLE_CONNECTOR_ENROLLMENT_TOKEN=$tok" "$work/secrets/tenable-connector.env"
# Kept across runs.
bash "$work/gen.sh" > /dev/null 2>&1
[ "$(cat "$work/secrets/tenable_connector_enrollment_token")" = "$tok" ]
# Egress: the connector network may reach private addresses but never the kit's subnets or the host.
bash -n "$work/on/scripts/openctem-egress"
grep -q 'CONNECTOR_SRC=172.30.89.0/24' "$work/on/scripts/openctem-egress"
grep -q 'CONNECTOR_BLOCK=(0.0.0.0/8 127.0.0.0/8 169.254.0.0/16 172.30.80.0/24' "$work/on/scripts/openctem-egress"
! grep -Eq '^SOURCES=.*172\.30\.89' "$work/on/scripts/openctem-egress"
grep -q 'CONNECTOR_SRC=$' "$work/off/scripts/openctem-egress"
# Verify reports the connector without printing a token.
bash -n "$work/on/scripts/openctem-verify"
grep -q 'Tenable.sc connector running and enrolled' "$work/on/scripts/openctem-verify"
! grep -q 'octe_' "$work/on/scripts/openctem-verify"

# Tasks that carry the token never log (no_log); the signature of the image is checked.
python3 -I - "$kit" <<'PY'
import sys, yaml
k = sys.argv[1]
d = yaml.safe_load(open(f"{k}/roles/openctem/tasks/deploy.yml"))
def walk(x):
    if isinstance(x, list):
        for i in x: yield from walk(i)
    elif isinstance(x, dict):
        yield x
        for v in x.values(): yield from walk(v)
names = {t.get("name", ""): t for t in walk(d)}
reg = names["What the Tenable.sc connector registration said"]
assert "tenable-connector-enrollment" in reg["ansible.builtin.command"]["cmd"]
assert any("registered the installer" in str(c) for c in names["Restart the Tenable.sc connector so it enrolls at once (a new token was registered)"]["when"])
sig = open(f"{k}/roles/openctem/tasks/signatures.yml").read()
assert "openctem_tenable_connector_cosign_identity" in sig
sec = open(f"{k}/roles/openctem/defaults/main.yml").read()
assert "connector-tenable/.github/workflows/images.yml@refs/tags/" in sec
PY
# Secrets task of the role already runs with no_log.
grep -A6 'Generate secrets on the server' roles/openctem/tasks/main.yml | grep -q 'no_log: true'

# Validation.
check() { ansible-playbook tests/tenable-connector-checks.yml "$@" >/dev/null 2>&1; }
ok() { check -e "$fx" "$@" || { echo "expected to pass: $*" >&2; exit 1; }; }
no() { ! check -e "$fx" "$@" || { echo "expected to fail: $*" >&2; exit 1; }; }
ok
ok -e openctem_tenable_connector_name=tenable-dc1
ok -e '{"openctem_tenable_connector_deny_extra": ["192.0.2.0/24", "2001:db8::/32"]}'
ok -e openctem_tenable_connector_enabled=false -e 'openctem_tenable_connector_name=x;y'
no -e openctem_job_signer=false
no -e 'openctem_tenable_connector_name=x;id'
no -e openctem_tenable_connector_api_url=http://ctem.example.com
no -e openctem_tenable_connector_api_url=https://ctem.example.com/x
no -e openctem_tenable_connector_mem=lots
no -e '{"openctem_tenable_connector_deny_extra": ["192.0.2.1;rm"]}'
no -e openctem_tenable_connector_deny_extra=192.0.2.1
no -e openctem_net_tenable_connector_egress=172.30.88      # the relay's network
no -e openctem_net_tenable_connector_egress=10.0.0.0
no -e openctem_tenable_connector_image=ghcr.io/other/connector-tenable:v0.4.0
# A release without the flag with the signer off still passes: nothing is installed there.
ansible-playbook tests/tenable-connector-checks.yml -e openctem_job_signer=false >/dev/null 2>&1 || { echo "legacy release must pass" >&2; exit 1; }
echo "tenable connector tests passed"
