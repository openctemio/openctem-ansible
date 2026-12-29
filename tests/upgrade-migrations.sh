#!/usr/bin/env bash
# The migrations of an upgrade: the API stops first unless every release passed
# allows it to serve; the job has its own time limit and its failure
# is shown; openctem-migrate-stop ends the job and waits for its database
# session, never cutting an index build short; the backup timer is paused and
# a running backup waited for. Stub `docker` and `systemctl`: no Docker, no
# host touched. Needs ansible-core and fakeroot (the tasks own files as root).
#   tests/upgrade-migrations.sh [workdir]
set -euo pipefail
if [ "$(id -u)" -ne 0 ] && [ -z "${FAKEROOTKEY:-}" ]; then
	exec fakeroot -- "$0" "$@"
fi
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
s="$work/state"
mkdir -p "$work/bin" "$work/opt" "$work/bstate" "$s"
calls="$work/calls"
fail() { echo "FAILED: $*" >&2; [ ! -f "$work/out" ] || cat "$work/out" >&2; exit 1; }

# State files: job, db (container ids), sessions.<n> (the n-th answer of the
# database, the last one stays), exit (the job's exit code), slow (seconds).
cat > "$work/bin/docker" <<STUB
#!/usr/bin/env bash
echo "docker \$*" >> "$calls"
s="$s"
case "\$*" in
	"compose "*" up -d migrate") exit "\$(cat "\$s/up" 2> /dev/null || echo 0)" ;;
	"compose "*" ps -aq migrate") echo job1 ;;
	"wait job1") sleep "\$(cat "\$s/slow" 2> /dev/null || echo 0)"; cat "\$s/exit" ;;
	"logs "*) echo "table assets is busy" >&2 ;;
	"ps -q "*"service=migrate") cat "\$s/job" 2> /dev/null || true ;;
	"ps -q "*"service=postgres") cat "\$s/db" 2> /dev/null || true ;;
	"exec db1 "*)
		n=\$((\$(cat "\$s/n" 2> /dev/null || echo 0) + 1)); echo "\$n" > "\$s/n"
		while [ "\$n" -gt 1 ] && [ ! -f "\$s/sessions.\$n" ]; do n=\$((n - 1)); done
		[ -f "\$s/sessions.\$n" ] || exit 1
		cat "\$s/sessions.\$n" ;;
	"stop "*) : > "\$s/job" ;;
	"inspect "*) echo 1 ;;
esac
STUB
cat > "$work/bin/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$calls"
case "\$*" in
	"is-enabled openctem-backup.timer") cat "$s/timer"; [ "\$(cat "$s/timer")" = enabled ] ;;
	*show*) printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\n' ;;
esac
STUB
chmod +x "$work/bin/docker" "$work/bin/systemctl"
export PATH="$work/bin:$PATH"

reset() { find "$s" -mindepth 1 -delete; : > "$calls"; }
part() { # part <task file> [-e k=v ...]
	local p="$1"
	shift
	ansible-playbook -i localhost, "$kit/tests/upgrade-migrations.yml" -e part="$p" \
		-e openctem_root="$work/opt" -e openctem_project=octtest -e openctem_ingress=loopback \
		-e backup_state_dir="$work/bstate" "$@" > "$work/out" 2>&1
}
said() { tr -s ' \n' ' ' < "$work/out" | grep -q -- "$1" || fail "expected in the output: $1"; }

echo "== the previous release serves during the migrations only when every release passed allows it"
stopped() { # stopped <yes|no> <previous version> <extra JSON> : upgrade to v9.3.0
	reset
	printf '%s\n' '{"openctem_version": "v9.3.0", "openctem_prev_version": "'"$2"'", "openctem_compose_changed": true,
		"openctem_compose_before": {"stat": {"exists": true}}, "openctem_releases": {
		"v9.10.0": {}, "v9.3.0": {"migrates_while_serving": true}, "v9.2.0": {"migrates_while_serving": true},
		"v9.1.0": {}, "v9.0.0": {"migrates_while_serving": true}}}' > "$work/vars.json"
	printf '%s\n' "$3" > "$work/more.json"
	part stop_writers -e "@$work/vars.json" -e "@$work/more.json" || fail "stop_writers from $2"
	local got=no
	grep -q '^docker compose .* stop api$' "$calls" && got=yes
	[ "$got" = "$1" ] || fail "from '$2' with $3: API stopped: $got, want $1"
}
unmarked='{"openctem_releases": {"v9.3.0": {}, "v9.2.0": {"migrates_while_serving": true}}}'
custom='{"openctem_custom_api_image": "registry.example.com/api", "openctem_custom_api_migrate_command": ["/app/migrate"]}'
stopped no v9.2.0 '{}'          # marked
stopped no v9.1.0 '{}'          # two releases passed, both marked
stopped yes v9.2.0 "$unmarked"
stopped yes v9.0.0 '{}'         # v9.1.0 is passed and not marked
stopped yes v8.0.0 '{}'         # not in versions.yml
stopped yes '' '{}'             # unknown
stopped yes v9.10.0 '{}'        # back to an older release
stopped yes v9.2.0 "$custom"    # the custom image's migrations have no mark
stopped yes v9.2.0 '{"openctem_releases": {"v9.3.0": {"migrates_while_serving": "yes"}, "v9.2.0": {}}}'
stopped no v9.3.0 "$unmarked"   # the same version again
stopped no v9.2.0 '{"openctem_releases": {"v9.3.0": {}, "v9.2.0": {}}, "openctem_compose_before": {"stat": {"exists": false}}}'

echo "== the migration job"
reset; echo 0 > "$s/exit"
part migrate_job || fail "a job that succeeds"
reset; echo 1 > "$s/exit"
part migrate_job && fail "a job that fails must stop the deploy"
said 'migrate failed with exit code 1'
said 'table assets is busy'
reset; echo 0 > "$s/exit"; echo 5 > "$s/slow"
part migrate_job -e openctem_migrate_timeout=1 && fail "a job over its limit must stop the deploy"
said 'did not end within 1 s'
# The limit for healthy services does not apply to the job.
part migrate_job -e openctem_health_timeout=2 || fail "a job longer than openctem_health_timeout"

echo "== openctem-migrate-stop"
ansible-playbook "$kit/tests/render.yml" -e render_dir="$work/render" -e openctem_root="$work/opt" \
	-e openctem_project=octtest > "$work/out" 2>&1 || fail "render"
stop() { OPENCTEM_MIGRATE_STOP_TIMEOUT="$1" bash "$work/render/scripts/openctem-migrate-stop" > "$work/out" 2>&1; }
stops() { grep -c '^docker stop' "$calls" || true; }

reset; echo db1 > "$s/db"; : > "$s/sessions.1"
stop 5 || fail "nothing runs"
[ "$(stops)" = 0 ] || fail "stopped something although no job runs"

reset; echo db1 > "$s/db"; echo job1 > "$s/job"
echo '41|3|' > "$s/sessions.1"; echo '41|4|' > "$s/sessions.2"; : > "$s/sessions.3"
stop 20 || fail "a waiting job"
said 'stopping the migration job'
said 'process 41'
[ "$(cat "$s/n")" = 3 ] || fail "did not wait for the database session to end"

reset; echo db1 > "$s/db"; echo job1 > "$s/job"
echo '41|3|assets (CREATE INDEX CONCURRENTLY)' > "$s/sessions.1"; echo '41|1|' > "$s/sessions.2"; : > "$s/sessions.3"
stop 20 || fail "an index build that ends"
said 'building an index on assets'
grep -n '^docker \(stop\|exec\)' "$calls" | sed -n 2p | grep -q exec || fail "the job was stopped during the index build"
[ "$(stops)" = 1 ] || fail "the job was not stopped after the index build"

reset; echo db1 > "$s/db"; echo job1 > "$s/job"
echo '41|3|assets (CREATE INDEX)' > "$s/sessions.1"
stop 2 && fail "an index build over the limit must be reported"
said 'still building an index on assets.* Nothing was ended by force'
[ "$(stops)" = 0 ] || fail "the job was stopped during the index build"

reset; echo db1 > "$s/db"
stop 2 && fail "a database that does not answer must be reported"
said 'the database does not answer'

reset; echo job1 > "$s/job"
stop 5 || fail "a database that is not running has no session"
[ "$(stops)" = 1 ] || fail "the job was not stopped"
! grep -q pg_terminate_backend "$calls" || fail "a database session was ended"

echo "== backup"
reset; echo enabled > "$s/timer"
part backup_pause || fail "pause without a backup"
grep -q '^systemctl stop openctem-backup.timer' "$calls" || fail "the timer was not stopped"
: > "$work/bstate/lock"
flock "$work/bstate/lock" sleep 6 &
sleep 1
part backup_pause -e openctem_backup_wait=1 && fail "went on while a backup runs"
said 'A backup still runs after 1 s'
part backup_pause -e openctem_backup_wait=30 || fail "a backup that ends"
wait
reset; echo disabled > "$s/timer"
part backup_pause || fail "a disabled timer"
! grep -q '^systemctl stop' "$calls" || fail "touched a timer the operator disabled"
echo "upgrade migrations: ok"
