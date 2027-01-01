#!/usr/bin/env bash
# What the database writes to its log, on the rendered files: safe settings and
# the journal for PostgreSQL, no slow line from backups and restores, role jobs
# that record nothing, and openctem-verify's count of statements that set a role password
# (run with a stub docker). Needs ansible-core and PyYAML.
#   tests/database-log.sh [workdir]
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
render off -e openctem_pg_log_slow_ms=-1 -e openctem_app_log_driver=json-file -e openctem_pg_stat_statements=false

python3 - "$work" <<'PY'
import re, sys, yaml
work, bad = sys.argv[1], []
def services(name):
    with open(f"{work}/{name}/compose.yml") as f:
        return yaml.safe_load(f)["services"]
def settings(svc):
    cmd = svc["command"]
    return [cmd[i + 1] for i, a in enumerate(cmd) if a == "-c"]
safe = ["log_parameter_max_length=0", "log_parameter_max_length_on_error=0",
        "log_error_verbosity=terse", "log_line_prefix=%m [%p] %u %a %e "]
for name, slow, driver in (("default", "2000", "journald"), ("off", "-1", "json-file")):
    pg = services(name)["postgres"]
    for want in safe + [f"log_min_duration_statement={slow}"]:
        if want not in settings(pg):
            bad.append(f"{name}: postgres lacks {want!r}")
    got = pg.get("logging", {}).get("driver")
    if got != driver:
        bad.append(f"{name}: postgres log driver {got}, want {driver}")
quiet = "-c log_min_duration_statement=-1 -c log_min_error_statement=panic -c pg_stat_statements.track_utility=off"
for job in ("db-roles", "db-grants"):
    got = services("default")[job]["environment"].get("PGOPTIONS")
    if got != quiet:
        bad.append(f"{job}: PGOPTIONS {got!r}")

# Every database client that backup and restore run in the stack's PostgreSQL.
opt = "-e PGOPTIONS='-c log_min_duration_statement=-1'"
call = re.compile(r'(dc exec\b.*\bpostgres|docker exec\b.*"\$(pg|cname)")\s+(psql|pg_dump|pg_restore|pg_basebackup)\b')
seen = {}
for script in ("openctem-backup", "openctem-base-backup", "openctem-restore", "openctem-restore-drill"):
    with open(f"{work}/default/scripts/{script}") as f:
        for n, line in enumerate(f, 1):
            if call.search(line):
                seen[script] = seen.get(script, 0) + 1
                if opt not in line:
                    bad.append(f"{script}:{n}: writes slow lines: {line.strip()}")
want = {"openctem-backup": 1, "openctem-base-backup": 2, "openctem-restore": 6, "openctem-restore-drill": 1}
if seen != want:
    bad.append(f"database calls found {seen}, want {want} (update this test)")
for b in bad:
    print("FAIL:", b, file=sys.stderr)
sys.exit(1 if bad else 0)
PY

# openctem-verify: counts, never shows text, never clears by itself.
mkdir -p "$work/bin"
cat > "$work/bin/docker" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$STUBLOG"
case "$*" in
*pg_extension*) echo "${PGSS_EXT-1}" ;;
*pg_stat_statements*) [ -z "${PGSS_FAIL:-}" ] || exit 1; echo "$PGSS_COUNT" ;;
esac
STUB
chmod +x "$work/bin/docker"
fail() { echo "FAIL: $*" >&2; exit 1; }
verify() { # verify <render> <count> [fail]
	: > "$work/calls"
	STUBLOG="$work/calls" PGSS_COUNT="$2" PGSS_FAIL="${3:-}" PGSS_EXT="${4-1}" PATH="$work/bin:$PATH" \
		bash "$work/$1/scripts/openctem-verify" > "$work/out" 2>&1 || true
}
verify default 0
grep -q '^OK .*no statement that sets a role password in pg_stat_statements' "$work/out" || fail "count 0 is not reported: $(grep -i statements "$work/out")"
verify default 3
line="$(grep '^WARN .*pg_stat_statements' "$work/out")" || fail "count 3 gives no warning"
case "$line" in *" 3 "*) ;; *) fail "the warning lacks the count: $line" ;; esac
grep -q "pg_stat_statements_reset(userid, dbid, queryid)" "$work/out" || fail "no command to clear the rows"
! grep -q '^FAIL .*pg_stat_statements' "$work/out" || fail "role statements must not fail a deploy"
! grep -q 'pg_stat_statements_reset' "$work/calls" || fail "verify cleared rows by itself"
q="$(grep 'FROM pg_stat_statements' "$work/calls")"
case "$q" in *"SELECT count(*) FROM pg_stat_statements"*) ;; *) fail "verify reads more than the count: $q" ;; esac
verify default "" fail
grep -q '^WARN could not check pg_stat_statements' "$work/out" || fail "a failed query is not reported"
! grep -q 'no statement that sets a role password' "$work/out" || fail "a failed query reads as clean"
verify default 3 "" 0
! grep -q 'pg_stat_statements' "$work/out" || fail "warned before the extension exists (a first install)"
verify off 3
! grep -q pg_stat_statements "$work/calls" || fail "checked although pg_stat_statements is off"
echo "database-log: all cases pass"
