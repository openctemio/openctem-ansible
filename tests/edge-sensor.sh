#!/usr/bin/env bash
# Edge sensor and relay roles: rendering per mode (what each container may
# mount and reach, what the firewall opens) and the settings checks (no digest,
# no allow-list, a code with strict pairing ... are refused).
# Needs ansible-core and PyYAML; no Docker, no host touched. With NFT_CHECK=1
# the rendered rules are also checked with `nft -c` (needs nft and root).
#   tests/edge-sensor.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
cd "$kit"

render() { # render <mode> [-e k=v ...]
	local mode="$1"; shift
	ansible-playbook tests/edge-render.yml -e render_dir="$work/$mode" \
		-e edge_sensor_mode="$mode" -e edge_relay_mode="$mode" "$@" >/dev/null
}

for m in s3 wireguard public dir; do
	if [ "$m" = public ]; then
		render "$m" -e '{"edge_outbox_allow_from": ["203.0.113.0/28", "198.51.100.64/26"]}'
	else
		render "$m"
	fi
done
render deny -e edge_sensor_mode=s3 -e edge_relay_mode=s3 -e edge_sensor_pair_mode=deny

python3 -I - "$work" <<'PY'
import json, re, sys, yaml
w = sys.argv[1]

def compose(mode):
    return yaml.safe_load(open(f"{w}/{mode}/compose.edge.yml"))

def nft(mode):
    return open(f"{w}/{mode}/firewall.nft").read()

for mode in ("s3", "wireguard", "public", "dir", "deny"):
    c = compose(mode)
    e = c["services"]["edge"]
    # The edge: the verified image by digest, unprivileged, read-only, no capabilities,
    # the sensor's seccomp profile, never a published port or the host network.
    assert re.fullmatch(r"ghcr\.io/openctemio/sensor@sha256:[0-9a-f]{64}", e["image"]), e["image"]
    assert e["command"] == ["edge", "run"], e["command"]
    assert e["user"] == "999:999" and e["read_only"] is True and e["cap_drop"] == ["ALL"], e
    assert "no-new-privileges:true" in e["security_opt"], e
    assert any(s.startswith("seccomp=") and s.endswith("/sensor-seccomp.json") for s in e["security_opt"]), e
    # The root file system is read-only and the tools write a settings directory when they
    # start: without one on /tmp they do not run and the edge restarts forever.
    assert e["tmpfs"] == ["/tmp"] and all(e["environment"][k].startswith("/tmp/") for k in ("XDG_CONFIG_HOME", "XDG_CACHE_HOME")), e
    assert "ports" not in e and "network_mode" not in e and "privileged" not in e, e
    assert "state:/var/lib/openctem" in e["volumes"], e["volumes"]
    # The pairing code never reaches a file.
    assert "SENSOR_EDGE_PAIR_CODE" not in json.dumps(c), mode
    assert "fixture-edge" not in json.dumps(c), "a bucket key reached the compose file"
    t = nft(mode)
    assert "policy drop;" in t and "ip saddr @admin_v4 tcp dport 22 accept" in t, t
    assert "192.0.2.0/24" in t and "flush ruleset" not in t, t
    assert "echo-request" not in t, "no ping"

# s3: nothing inbound but SSH; the bucket settings read-only; no outbox.
c, t = compose("s3"), nft("s3")
e = c["services"]["edge"]
assert set(c["services"]) == {"edge"}, c["services"]
assert e["environment"] == {"SENSOR_EDGE_MAILBOX": "/etc/openctem-edge/mailbox/mailbox.json",
                            "XDG_CONFIG_HOME": "/tmp/.config", "XDG_CACHE_HOME": "/tmp/.cache"}, e["environment"]
assert e["volumes"] == ["state:/var/lib/openctem", "/etc/openctem-edge/mailbox:/etc/openctem-edge/mailbox:ro"], e["volumes"]
assert "udp dport" not in t.replace("udp sport 67 udp dport 68", "").replace("udp sport 547 udp dport 546", ""), t
assert "443" not in t and "8443" not in t, t
mb = json.load(open(f"{w}/s3/edge-mailbox.json"))["mailboxes"]
assert list(mb) == ["edge"] and mb["edge"]["type"] == "s3" and mb["edge"]["endpoint"] == "https://s3.example.com", mb
assert mb["edge"]["access_key_file"] == "/etc/openctem-edge/mailbox/access_key", mb
assert "fixture" not in json.dumps(mb), "keys are files, never in the settings"
r = json.load(open(f"{w}/s3/relay-mailboxes.json"))["mailboxes"]["edge"]
assert r["type"] == "s3" and r["access_key_file"] == "/etc/openctem/edge/access_key" and "fixture" not in json.dumps(r), r

# strict pairing
assert compose("deny")["services"]["edge"]["environment"]["SENSOR_EDGE_PAIR"] == "deny"

# wireguard: only the WireGuard port; the outbox binds the tunnel address and
# never mounts the edge state; the edge reads scope documents read-only.
c, t = compose("wireguard"), nft("wireguard")
e, o = c["services"]["edge"], c["services"]["outbox"]
assert e["environment"] == {"SENSOR_EDGE_MAILBOX": "outbox:/srv/outbox", "SENSOR_EDGE_INBOX": "/srv/inbox"}, e
assert "/srv/openctem-edge/inbox:/srv/inbox:ro" in e["volumes"] and "/srv/openctem-edge/outbox:/srv/outbox" in e["volumes"], e
assert re.fullmatch(r"ghcr\.io/openctemio/sensor@sha256:b{64}", o["image"]), o["image"]
assert o["network_mode"] == "host" and o["read_only"] is True and o["cap_drop"] == ["ALL"] and o["user"] == "999:999", o
assert "--listen=10.77.0.1:8443" in o["command"] and "--public" not in o["command"], o["command"]
assert not any(a.startswith("--allow-from") for a in o["command"]), o["command"]
assert "--client-pin=sha256:" + "c" * 64 in o["command"], o["command"]
assert not any("state" in v or "/var/lib/openctem" in v for v in o["volumes"]), o["volumes"]
assert "/srv/openctem-edge/outbox:/srv/outbox:ro" in o["volumes"], o["volumes"]
assert "/etc/openctem-edge/outbox-tls:/etc/openctem-outbox:ro" in o["volumes"], o["volumes"]
assert not any("outbox-tls" in v for v in e["volumes"]), "the edge never mounts the outbox key"
assert "udp dport 51820 accept" in t, t
assert 'iifname "wg-openctem" ip saddr 10.77.0.2 ip daddr 10.77.0.1 tcp dport 8443 accept' in t, t
assert "443 redirect" not in t, t
wg = open(f"{w}/wireguard/edge-wireguard.conf").read()
assert "AllowedIPs = 10.77.0.2/32" in wg and "Endpoint" not in wg and "PrivateKey" not in wg, wg
assert "ListenPort = 51820" in wg, wg
rw = open(f"{w}/wireguard/relay-wireguard.conf").read()
assert "Endpoint = 198.51.100.20:51820" in rw and "AllowedIPs = 10.77.0.1/32" in rw, rw
assert "ListenPort" not in rw and "PrivateKey" not in rw, rw
r = json.load(open(f"{w}/wireguard/relay-mailboxes.json"))["mailboxes"]["edge"]
assert r == {"type": "outbox", "url": "https://10.77.0.1:8443", "key_file": "/etc/openctem/edge/outbox-client.key",
             "server_cert": "MIIB" * 30}, r

# public: TCP 443 from the allow-list only, redirected to the unprivileged port;
# the outbox enforces the same list.
c, t = compose("public"), nft("public")
o = c["services"]["outbox"]
assert "--listen=0.0.0.0:8443" in o["command"] and "--public" in o["command"], o["command"]
assert "--allow-from=203.0.113.0/28" in o["command"] and "--allow-from=198.51.100.64/26" in o["command"], o["command"]
assert "elements = { 203.0.113.0/28, 198.51.100.64/26 }" in t, t
assert "ip saddr @outbox_from_v4 tcp dport 8443 accept" in t, t
assert "ip saddr @outbox_from_v4 tcp dport 443 redirect to :8443" in t, t
assert "51820" not in t, t
assert not any("state" in v for v in o["volumes"]), o["volumes"]
r = json.load(open(f"{w}/public/relay-mailboxes.json"))["mailboxes"]["edge"]
assert r["url"] == "https://198.51.100.20" and r["type"] == "outbox", r

# dir: one carried folder, no outbox, nothing inbound.
c, t = compose("dir"), nft("dir")
e = c["services"]["edge"]
assert set(c["services"]) == {"edge"} and e["environment"] == {"SENSOR_EDGE_MAILBOX": "dir:/srv/mailbox"}, e
assert "/srv/openctem-edge/dir:/srv/mailbox" in e["volumes"], e
assert "8443" not in t and "51820" not in t, t
r = json.load(open(f"{w}/dir/relay-mailboxes.json"))["mailboxes"]["edge"]
assert r == {"type": "dir", "path": "/srv/openctem-edge-carry"}, r
print("edge rendering: ok")
PY

if [ "${NFT_CHECK:-0}" = 1 ]; then
	for m in s3 wireguard public dir; do nft -c -f "$work/$m/firewall.nft"; done
	echo "edge firewall rules: nft -c ok"
fi

# Settings checks.
check() { ansible-playbook tests/edge-checks.yml "$@" >/dev/null 2>&1; }
ok() { check "$@" || { echo "expected to pass: $*" >&2; exit 1; }; }
no() { ! check "$@" || { echo "expected to fail: $*" >&2; exit 1; }; }

ok
ok -e edge_sensor_mode=wireguard
ok -e edge_sensor_mode=dir
ok -e edge_sensor_mode=public -e '{"edge_outbox_allow_from": ["203.0.113.0/28"]}'
ok -e edge_pair_code=ABCD-EFGH-JKLM-NPQR
ok -e edge_sensor_mode=wireguard -e edge_sensor_wg_relay_public_key= -e '{"edge_sensor_outbox_client_pins": []}'  # first run
# No release entry or no digest: nothing is installed.
no -e edge_sensor_version=
no -e edge_sensor_version=v1.0.0
no -e edge_sensor_version=v0.98.0 -e edge_sensor_mode=wireguard              # the release has no outbox image
no -e '{"openctem_sensor_releases": {"v0.99.0": {"sensor": "ghcr.io/openctemio/sensor:v0.99.0"}}}'
no -e edge_sensor_mode=other
# The public outbox needs an allow-list, never the whole internet.
no -e edge_sensor_mode=public
no -e edge_sensor_mode=public -e '{"edge_outbox_allow_from": ["0.0.0.0/0"]}'
no -e edge_sensor_mode=public -e '{"edge_outbox_allow_from": ["203.0.113.0/28; accept"]}'
no -e edge_sensor_mode=public -e '{"edge_outbox_allow_from": ["2001:db8::/32"]}'
# Strict pairing refuses a code from the command line; codes have one form.
no -e edge_sensor_pair_mode=deny -e edge_pair_code=ABCD-EFGH-JKLM-NPQR
no -e edge_pair_code='ABCD-EFGH-JKLM-NPQR;x'
no -e edge_sensor_pair_mode=ask
# Values that reach the rules, the tunnel or a flag.
no -e '{"edge_sensor_outbox_client_pins": ["sha256:00"]}' -e edge_sensor_mode=wireguard
no -e '{"edge_sensor_outbox_client_pins": ["sha256:'"$(printf 'c%.0s' $(seq 64))"' --public"]}' -e edge_sensor_mode=wireguard
no -e edge_sensor_mode=wireguard -e edge_sensor_wg_relay_public_key='not-a-key'
no -e edge_sensor_mode=wireguard -e edge_sensor_wg_address=203.0.113.1
no -e edge_sensor_mode=wireguard -e '{"edge_sensor_wg_allow_from": ["0.0.0.0/0"]}'
no -e edge_sensor_s3_endpoint=http://s3.example.com
no -e edge_sensor_s3_access_key=
no -e edge_sensor_s3_prefix='../x'
no -e '{"admin_cidrs": []}'
no -e '{"admin_cidrs": ["0.0.0.0/0"]}'
no -e edge_sensor_root=/etc/../x
no -e edge_sensor_uid=0

# Relay side.
ok -e edge_checks=relay
ok -e edge_checks=relay -e edge_relay_mode=wireguard
ok -e edge_checks=relay -e edge_relay_mode=public
ok -e edge_checks=relay -e edge_relay_mode=dir
ok -e edge_checks=relay -e edge_relay_mode=wireguard -e edge_relay_outbox_server_cert= -e edge_relay_wg_edge_public_key= -e edge_relay_wg_endpoint=
no -e edge_checks=relay -e edge_relay_mailbox_name='Edge One'
no -e edge_checks=relay -e edge_relay_s3_secret_key=
no -e edge_checks=relay -e edge_relay_mode=wireguard -e edge_relay_version=v1.0.0
no -e edge_checks=relay -e edge_relay_mode=wireguard -e edge_relay_outbox_server_cert='not a cert'
no -e edge_checks=relay -e edge_relay_mode=wireguard -e edge_relay_wg_endpoint='198.51.100.20'
no -e edge_checks=relay -e edge_relay_mode=public -e edge_relay_outbox_host=
no -e edge_checks=relay -e edge_relay_mode=dir -e edge_relay_dir_path=relative
no -e edge_checks=relay -e edge_relay_sensor_container='x;y'
echo "edge settings checks: ok"
