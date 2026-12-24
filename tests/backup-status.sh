#!/usr/bin/env bash
# The console's Health page knows the backups, the web app and the gateway: the
# API gets their addresses and a read-only status file, and the backup script
# writes that file on success and on failure (stub docker, no daemon, no host
# touched). Needs ansible-core, PyYAML and ssh-keygen.
#   tests/backup-status.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
cd "$kit"
failed=0
bad() { echo "FAIL: $*" >&2; failed=1; }

render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e render_dir="$work/$name" -e openctem_root=/opt/openctem "$@" > /dev/null
}
render old -e openctem_version=v0.11.0
render new -e openctem_version=v0.36.1
render own -e openctem_version=v0.36.1 -e '{"openctem_api_env":{"SYSTEM_WEB_HEALTH_URL":"http://web:3000/own"}}'

python3 -I - "$work" <<'PY' || failed=1
import sys, yaml
class Strict(yaml.SafeLoader):
    """PyYAML keeps the last of two equal keys; Compose refuses the file."""
def mapping(loader, node, deep=False):
    keys = [k.value for k, _ in node.value if k.value != "<<"]
    twice = {k for k in keys if keys.count(k) > 1}
    if twice:
        sys.exit(f"FAIL: set twice: {twice}")
    loader.flatten_mapping(node)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)
Strict.add_constructor("tag:yaml.org,2002:map", mapping)
def api(name):
    with open(f"{sys.argv[1]}/{name}/compose.yml") as f:
        return yaml.load(f, Strict)["services"]["api"]
errors = []
def need(cond, msg):
    if not cond:
        errors.append(msg)
a = api("new")
e = a["environment"]
need(e.get("SYSTEM_WEB_HEALTH_URL") == "http://web:3000/api/health", "web health address")
need(e.get("SYSTEM_GATEWAY_HEALTH_URL") == "http://gateway:2020/health", "gateway health address")
need(e.get("SYSTEM_BACKUP_STATUS_FILE") == "/backup-status/openctem_backup.prom", "backup status file")
need("/opt/openctem/backup-status:/backup-status:ro" in a["volumes"], "backup status directory, read-only")
need(api("own")["environment"].get("SYSTEM_WEB_HEALTH_URL") == "http://web:3000/own", "the inventory's own address wins")
need(not [k for k in api("old")["environment"] if k.startswith("SYSTEM_")], "a release without these settings gets none")
sys.exit("FAIL: compose: " + "; ".join(errors) if errors else 0)
PY

# --- The backup script writes the file the API reads.
h="$work/host"
mkdir -p "$work/bin" "$h/secrets" "$h/state" "$h/etc"
cat > "$work/bin/docker" <<'S'
#!/usr/bin/env bash
case "$*" in
*pg_dump*) [ ! -e "$STUB_FAIL" ] || exit 1; echo dump ;;
*"volume inspect"*) exit 1 ;;
*" tar "*) echo tar ;;
esac
S
chmod +x "$work/bin/docker"
export STUB_FAIL="$h/fail" PATH="$work/bin:$PATH"
for f in db_superuser_password db_migrate_password db_app_password db_console_password redis_password \
	app_encryption_key fingerprint_key metrics_token; do echo x > "$h/secrets/$f"; done
[ -e "$h/etc/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$h/etc/id_ed25519"
echo "services: {}" > "$h/compose.yml"
sed -e "s|/opt/openctem|$h|g" -e "s|/var/backups/openctem|$h/dest|g" -e "s|/var/lib/openctem-backup|$h/bstate|g" \
	-e "s|/etc/openctem/backup-signing|$h/etc|g" -e "s|/etc/openctem/|$h/etc/|g" \
	"$work/new/scripts/openctem-backup" > "$h/openctem-backup"
chmod +x "$h/openctem-backup"
prom="$h/backup-status/openctem_backup.prom"
value() { awk -v m="openctem_backup_$1" '$1 == m { print $2 }' "$prom" 2> /dev/null || true; }

"$h/openctem-backup" > "$h/log" 2>&1 || { cat "$h/log"; bad "the backup run failed"; }
first="$(value last_success_timestamp_seconds)"
[ "$(value last_exit_code)" = 0 ] || bad "a good run does not report exit code 0"
[ -n "$first" ] && [ "$first" = "$(cat "$h/bstate/last_success")" ] || bad "a good run does not report its time"
# The API runs as another user: it must be able to read the file, and only the file's two figures are in it.
[ "$(stat -c %a "$prom" 2> /dev/null)" = 644 ] || bad "the status file is not readable by the API"
[ "$(stat -c %a "$h/backup-status" 2> /dev/null)" = 755 ] || bad "the status directory is not readable by the API"
! grep -v '^#' "$prom" 2> /dev/null | grep -vE '^openctem_backup_last_(exit_code|success_timestamp_seconds) [0-9]+$' > /dev/null || bad "unexpected content: $(cat "$prom")"

: > "$h/fail"; sleep 1
! "$h/openctem-backup" > "$h/log" 2>&1 || bad "a failing dump did not fail the run"
[ "$(value last_exit_code)" = 1 ] || bad "a failed run is not reported"
[ "$(value last_success_timestamp_seconds)" = "$first" ] || bad "a failed run lost the time of the last good one"
rm "$h/fail"; mv "$h/etc/id_ed25519" "$h/etc/away"
! "$h/openctem-backup" > "$h/log" 2>&1 || bad "a run without a signing key did not fail"
[ "$(value last_exit_code)" = 1 ] || bad "an early stop is not reported"
mv "$h/etc/away" "$h/etc/id_ed25519"

# --- An existing installation: the file is written from the last run at the
# next apply, without waiting for the next backup.
find "$h/backup-status" -delete 2> /dev/null || true
"$h/openctem-backup" --status > "$h/log" 2>&1 || bad "--status failed: $(cat "$h/log")"
[ "$(value last_success_timestamp_seconds)" = "$first" ] && [ "$(value last_exit_code)" = 1 ] || bad "--status does not report the last run"
grep -q CHANGED "$h/log" || bad "--status does not say that it wrote the file"
"$h/openctem-backup" --status > "$h/log" 2>&1 || bad "--status failed: $(cat "$h/log")"
! grep -q CHANGED "$h/log" || bad "--status is not idempotent"
find "$h/backup-status" "$h/bstate" -delete 2> /dev/null || true
"$h/openctem-backup" --status > "$h/log" 2>&1 || bad "--status failed before the first backup: $(cat "$h/log")"
[ -z "$(value last_success_timestamp_seconds)$(value last_exit_code)" ] || bad "a backup that never ran is reported"

# --- Continuous archiving: a refused upload is a failed run, for the WAL upload
# and for the base backup (the monitor reads these two results).
w="$work/wal"
mkdir -p "$w/bin" "$w/spool" "$w/bstate" "$w/etc"
cat > "$w/bin/docker" <<'S'
#!/usr/bin/env bash
case "$*" in
"ps -q "*) echo pg ;;
*"SHOW archive_mode"*) echo on ;;
*pg_basebackup*) cat "$BASE_TAR" ;;
*rclone*) [ ! -e "$UPLOAD_REFUSED" ] || exit 1 ;;
esac
S
echo "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)" > "$w/backup_label"
tar -C "$w" -cf "$w/base.tar" backup_label
echo age1x > "$w/etc/backup-recipients.txt"; : > "$w/etc/remote.conf"
cp "$h/etc/id_ed25519" "$w/etc/id_ed25519"
printf '#!/bin/sh\nwhile [ $# -gt 1 ]; do [ "$1" != -o ] || out="$2"; shift; done\ncat "$1" 2> /dev/null > "$out" || cat > "$out"\n' > "$w/bin/age"
chmod +x "$w/bin/docker" "$w/bin/age"
sed -e "s|^SPOOL=.*|SPOOL='$w/spool'|" -e "s|^BSTATE=.*|BSTATE='$w/bstate'|" -e "s|^WORK=.*|WORK='$w/bstate/work'|" \
	-e "s|^RCLONE_CONF=.*|RCLONE_CONF='$w/etc/remote.conf'|" -e "s|^RECIPIENTS=.*|RECIPIENTS='$w/etc/backup-recipients.txt'|" \
	-e "s|^SIGN_KEY=.*|SIGN_KEY='$w/etc/id_ed25519'|" "$work/new/scripts/wal-common.sh" > "$w/wal-common.sh"
export BASE_TAR="$w/base.tar" UPLOAD_REFUSED="$w/refused"
: > "$UPLOAD_REFUSED"
echo segment > "$w/spool/000000010000000000000001"
for job in wal-ship:wal base-backup:base; do
	sed "s|/usr/local/lib/openctem/wal-common.sh|$w/wal-common.sh|" "$work/new/scripts/openctem-${job%:*}" > "$w/${job%:*}"
	echo 0 > "$w/bstate/${job#*:}_last_exit"
	! PATH="$w/bin:$PATH" bash "$w/${job%:*}" > "$w/log" 2>&1 || bad "${job%:*}: a refused upload did not fail the run"
	[ "$(cat "$w/bstate/${job#*:}_last_exit")" = 1 ] || bad "${job%:*}: a refused upload is not recorded: $(cat "$w/log")"
	grep -q FAILED "$w/log" || bad "${job%:*}: no line about the failure: $(cat "$w/log")"
done
[ -e "$w/spool/000000010000000000000001" ] || bad "the segment left the spool without an upload"

[ "$failed" = 0 ] || exit 1
echo "backup status: all cases pass"
