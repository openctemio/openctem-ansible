#!/usr/bin/env bash
# The restore drill writes its status file only after it passed: a failed drill
# leaves the last good one. The rendered script with stub docker, on a made-up
# backup (no daemon, no host touched). Needs ansible-core.
#   tests/restore-drill.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
mkdir -p "$work/bin" "$work/lib" "$work/stub" "$work/tmp"
work="$(cd "$work" && pwd)"
cd "$kit"
failed=0
bad() { echo "FAIL: $*" >&2; failed=1; }

ansible-playbook tests/render.yml -e render_dir="$work/render" -e openctem_version=v0.36.1 > /dev/null
state="$work/state"
sed -e "s|/usr/local/lib/openctem/|$work/lib/|g" -e "s|/var/lib/openctem-backup|$state|g" \
	-e "s|/var/tmp/openctem-drill|$work/tmp/openctem-drill|g" \
	"$work/render/scripts/openctem-restore-drill" > "$work/drill"
sed -e "s|/var/lib/openctem-backup|$state|g" "$work/render/scripts/restore-common.sh" > "$work/lib/restore-common.sh"

# pg_restore fails while the file "broken" is there.
cat > "$work/bin/docker" <<'S'
#!/usr/bin/env bash
case "$*" in
*pg_restore*) cat > /dev/null; [ ! -e "$STUB/broken" ] ;;
*"psql"*) echo "public.assets 3" ;;
esac
S
printf '#!/bin/sh\n' > "$work/bin/sleep"
printf '#!/bin/sh\n' > "$work/bin/logger"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" STUB="$work/stub"

backup="$work/20270101T000000Z"
mkdir -p "$backup" "$work/secrets"
echo dump > "$backup/openctem.dump"
echo v0.36.1 > "$backup/VERSION"
echo key > "$work/secrets/app_encryption_key"
tar -C "$work/secrets" -czf "$backup/secrets.tar.gz" app_encryption_key
(cd "$backup" && sha256sum openctem.dump VERSION secrets.tar.gz > SHA256SUMS)
drill() { rc=0; bash "$work/drill" --allow-unsigned "$backup" > "$work/out" 2>&1 || rc=$?; }
status="$state/drill_last_success"

: > "$STUB/broken"; drill
[ "$rc" != 0 ] || bad "a drill whose restore fails succeeds"
[ ! -e "$status" ] || bad "a failed drill wrote a status file"

rm "$STUB/broken"; before="$(date +%s)"; drill
[ "$rc" = 0 ] || bad "the drill fails: $(cat "$work/out")"
if [ -f "$status" ]; then
	t="$(sed -n 's/^time=//p' "$status")"
	{ [ -n "$t" ] && [ "$t" -ge "$before" ]; } || bad "no time in: $(cat "$status")"
	grep -qx 'backup=20270101T000000Z' "$status" || bad "no backup id in: $(cat "$status")"
	grep -qxE 'duration_seconds=[0-9]+' "$status" || bad "no duration in: $(cat "$status")"
else
	bad "a passed drill wrote no status file"
fi

echo "time=1 old" > "$status"; : > "$STUB/broken"; drill
[ "$(cat "$status")" = "time=1 old" ] || bad "a failed drill changed the status file: $(cat "$status")"
rm "$STUB/broken"; echo junk > "$backup/broken.tar.gz"; (cd "$backup" && sha256sum broken.tar.gz >> SHA256SUMS); drill
[ "$rc" != 0 ] || bad "a drill with a corrupt archive succeeds"
[ "$(cat "$status")" = "time=1 old" ] || bad "a drill that failed on the archives changed the status file"

[ "$failed" = 0 ] || exit 1
echo "restore-drill: all cases pass"
