#!/usr/bin/env bash
# The rendered compose file sends the logs of gateway, web, console, api and
# postgres to the journal (kept across deploys, limited by the journal's size limit), and the
# rendered gateway site sets HSTS on pages that set none. Needs ansible-core and
# PyYAML (part of ansible-core).
#   tests/journal-logs.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
cd "$kit"
render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e render_dir="$work/$name" -e openctem_version=v0.36.1 "$@" > /dev/null
}
render default -e openctem_console_service=true
render file -e openctem_console_service=true -e openctem_app_log_driver=json-file

python3 - "$work" <<'PY'
import sys, yaml
work, bad = sys.argv[1], []
def services(name):
    with open(f"{work}/{name}/compose.yml") as f:
        return yaml.safe_load(f)["services"]
apps = ["gateway", "web", "console", "api", "postgres"]
for name, svc in services("default").items():
    log = svc.get("logging", {})
    if name in apps:
        if log.get("driver") != "journald":
            bad.append(f"{name}: log driver {log.get('driver')}, want journald")
        elif log.get("options") != {"tag": "{{.Name}}"}:
            bad.append(f"{name}: journald options {log.get('options')}")
    elif log.get("driver") == "journald":
        bad.append(f"{name}: unexpectedly logs to the journal")
missing = [a for a in apps if a not in services("default")]
if missing:
    bad.append(f"services missing from the render: {missing}")
for name in apps:
    log = services("file")[name].get("logging", {})
    if log.get("driver") != "json-file" or log.get("options") != {"max-size": "20m", "max-file": "5"}:
        bad.append(f"{name}: openctem_app_log_driver=json-file gives {log}")

site = open(f"{work}/default/gateway/modes/http.site").read()
lines = [l.strip() for l in site.splitlines() if "Strict-Transport-Security" in l and not l.strip().startswith("#")]
if lines != ['header ?Strict-Transport-Security "max-age=31536000"']:
    bad.append(f"http.site HSTS lines: {lines}")
for b in bad:
    print("FAIL:", b, file=sys.stderr)
sys.exit(1 if bad else 0)
PY
echo "journal-logs: all cases pass"
