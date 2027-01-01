#!/usr/bin/env bash
# The host monitor and the destination warning of openctem-verify, on the
# rendered scripts with stub commands and a set clock (no daemon, no network,
# no host touched): which addresses must answer with the access proxy's
# challenge, the heartbeat on every run, and when a message is sent.
# Needs ansible-core.
#   tests/monitor.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
cd "$kit"
failed=0
bad() { echo "FAIL: $*" >&2; failed=1; }
app=https://ctem.example.com
admin=https://admin.example.com

render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e render_dir="$work/$name" -e openctem_version=v0.36.1 "$@" > /dev/null
}
render protected
render protected-admin -e openctem_admin_site=host -e openctem_admin_host=admin.example.com
render relay -e openctem_feed_relay_sensor=true
render public-admin -e openctem_admin_site=host -e openctem_admin_host=admin.example.com -e monitoring_app_behind_proxy=false

# --- Stubs. State is under $STUB: now, disk, answers (<url> TAB <code> <redirect>),
# sent (one line for each request to the webhook or the heartbeat), args.
mkdir -p "$work/bin"
stub() { cat > "$work/bin/$1"; chmod +x "$work/bin/$1"; }
stub curl <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/args"
url="" fmt="" data="" cfg=no fail=no
while [ $# -gt 0 ]; do
	case "$1" in
	-w) fmt="$2"; shift ;;
	-K) cfg=yes; shift ;;
	--data-binary) data="${2#@}"; shift ;;
	-A | -o | -m | -H) shift ;;
	-*f*) fail=yes ;;
	http*) url="$1" ;;
	esac
	shift
done
[ "$cfg" = no ] || url="$(sed -n 's/^url = "\(.*\)"$/\1/p')"
answer="$(awk -F'\t' -v u="$url" '$1 == u { print $2 }' "$STUB/answers" | tail -n 1)"
code="${answer%% *}" redirect=""
[ "$answer" = "$code" ] || redirect="${answer#* }"
case "$url" in
https://hooks.example/*) echo "webhook ${code:-200} $([ -z "$data" ] || cat "$data")" >> "$STUB/sent" ;;
https://beat.example/*) echo "heartbeat" >> "$STUB/sent" ;;
https://api.telegram.org/bot1:key/sendMessage) echo "telegram ${code:-200} $(cat "$data")" >> "$STUB/sent" ;;
esac
# "silent" names an address whose next request gets no answer.
if [ -n "$url" ] && grep -qxF "$url" "$STUB/silent" 2> /dev/null; then : > "$STUB/silent"; code=none; fi
[ "$code" != none ] || { [ -z "$fmt" ] || printf '000'; exit 7; }
fmt="${fmt//'%{http_code}'/${code:-200}}"
printf '%s' "${fmt//'%{redirect_url}'/$redirect}"
[ "$fail" = no ] || [ "${code:-200}" -lt 400 ] || exit 22
S
stub sleep <<'S'
#!/usr/bin/env bash
echo "$1" >> "$STUB/slept"
S
stub sendmail <<'S'
#!/usr/bin/env bash
cat > "$STUB/mail.last"
echo "mail" >> "$STUB/sent"
[ ! -e "$STUB/mail-refused" ]
S
stub date <<'S'
#!/usr/bin/env bash
[ "$*" = "+%s" ] && exec cat "$STUB/now"
exec /usr/bin/date "$@"
S
# Everything is on / at the use in "disk", except the data-root Docker reports
# (file "data_root"), which is its own filesystem at the use in "data_disk".
stub df <<'S'
#!/usr/bin/env bash
use="$(cat "$STUB/disk")" mount=/
if [ -s "$STUB/data_root" ] && [ "${*: -1}" = "$(cat "$STUB/data_root")" ]; then
	use="$(cat "$STUB/data_disk")" mount=/srv/docker
fi
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 1 1 %s%% %s\n' "$use" "$mount"
S
stub logger <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB/journal"
S
# A certificate far from its end, unless the file "cert-old" is there; each line
# of "cert-silent" is one connection without an answer.
stub openssl <<'S'
#!/usr/bin/env bash
in="$(cat)"
case "$*" in
s_client*)
	if [ -s "$STUB/cert-silent" ]; then sed -i 1d "$STUB/cert-silent"; exit 1; fi
	echo certificate ;;
*-checkend*) [ -n "$in" ] && [ ! -e "$STUB/cert-old" ] ;;
*-enddate*) echo "notAfter=Jan  5 00:00:00 2027 GMT" ;;
*) [ -n "$in" ] && echo "$in" ;;
esac
S
# The gateway answers as a healthy stack does; api and postgres are its
# services, a file "stopped" names the ones without a running container; a file
# "relay-away" adds a feed relay that has run for years and is not online.
stub docker <<'S'
#!/usr/bin/env bash
case "$*" in
info*) cat "$STUB/data_root" 2> /dev/null || true ;;
*" config --services") printf 'api\npostgres\n'; [ ! -e "$STUB/relay-away" ] || echo relay-sensor ;;
*StartedAt*) echo 2020-01-01T00:00:00Z ;;
*"SELECT count(*) FROM sensors"*) echo 0 ;;
*"FROM pg_stat_statements"*) echo 0 ;;
*" ps -q "*) grep -qx "${*: -1}" "$STUB/stopped" 2> /dev/null || echo "id-${*: -1}" ;;
inspect*) echo "running healthy" ;;
*" exec -T gateway "*)
	[ "$1" = compose ] || exit 1
	host="" path="${*: -1}"
	case " $* " in *" unknown.invalid "*) host=unknown ;; esac
	case "$host$path" in
	unknown* | /metrics | /ready | /debug/*) echo 404 ;;
	/api/v2/sensor/hello) echo 401 ;;
	/api/v1/ci/oidc/exchange) echo 400 ;;
	*) echo 200 ;;
	esac ;;
esac
S
# The clock: "chrony" holds "<offset> <leap status>" (no file: chrony is on
# time), "steps" the journal of chronyd; "ntp" is what timedatectl answers when
# "no-chronyc" is there. "needs-restart" is the RPM hosts' answer.
stub journalctl <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/journalctl.args"
cat "$STUB/steps" 2> /dev/null || true
S
stub chronyc <<'S'
#!/usr/bin/env bash
[ ! -e "$STUB/no-chronyc" ] || exit 127
read -r off leap < <(cat "$STUB/chrony" 2> /dev/null || echo "0.000012 Normal")
printf 'Reference ID    : 0A000001 (ntp.example)\nSystem time     : %s seconds fast of NTP time\nLeap status     : %s\n' "$off" "$leap"
S
stub timedatectl <<'S'
#!/usr/bin/env bash
cat "$STUB/ntp" 2> /dev/null || echo yes
S
stub needs-restarting <<'S'
#!/usr/bin/env bash
[ ! -e "$STUB/needs-restart" ]
S
export PATH="$work/bin:$PATH"

n=0
scene() { # scene <render>: a fresh host with that rendered monitor
	n=$((n + 1))
	host="$work/host$n"
	export STUB="$host/stub"
	mkdir -p "$STUB" "$host/etc" "$host/units" "$host/backup" "$host/sbin" "$host/run"
	echo boot-1 > "$host/boot_id"
	echo 1800000000 > "$STUB/now"
	echo 10 > "$STUB/disk"
	: > "$STUB/answers"; : > "$STUB/sent"; : > "$STUB/args"; : > "$STUB/journal"
	answer "$app/api/v2/sensor/hello" 401
	for s in openctem-monitor openctem-verify; do
		sed -e "s|/var/lib/openctem-monitor|$host/state|g" -e "s|/etc/openctem/|$host/etc/|g" \
			-e "s|/var/lib/openctem-backup|$host/backup|g" -e "s|/etc/systemd/system/|$host/units/|g" \
			-e "s|/var/lib/aide/|$host/aide/|g" -e "s|/usr/local/sbin/|$host/sbin/|g" \
			-e "s|/var/run/reboot-required|$host/run/reboot-required|g" -e "s|/proc/sys/kernel/random/boot_id|$host/boot_id|g" \
			"$work/$1/scripts/$s" > "$host/$s"
		chmod +x "$host/$s"
	done
}
answer() { printf '%s\t%s\n' "$1" "$2" >> "$STUB/answers"; }
run() { rc=0; "$host/openctem-monitor" > "$host/out" 2>&1 || rc=$?; }
later() { echo $(($(cat "$STUB/now") + $1)) > "$STUB/now"; }
count() { grep -c "^$1" "$STUB/sent" || true; }
sent() { # sent <what> <want> <case>
	[ "$(count "$1")" = "$2" ] || bad "$3: $1 sent $(count "$1") times, want $2"
}
alerts() { grep -c ' ALERT ' "$STUB/journal" || true; }
alerted() { grep ' ALERT ' "$STUB/journal" | grep -F -- "$1" > /dev/null || bad "$2: no alert with '$1' in: $(cat "$STUB/journal")"; }
quiet() { [ "$rc" = 0 ] && [ "$(alerts)" = 0 ] || bad "$1: exit $rc, $(cat "$STUB/journal")"; }
webhook() { echo "WEBHOOK_URL=https://hooks.example/x" > "$host/etc/monitor.env"; }
heartbeat() { echo "DEADMAN_URL=https://beat.example/b" > "$host/etc/monitor-deadman.env"; }
telegram() { printf "TELEGRAM_BOT_TOKEN=1:key\nTELEGRAM_CHAT_ID=-100\n" > "$host/etc/monitor-telegram.env"; }
mailto() { printf 'EMAIL_TO=ops@example.com\nEMAIL_FROM=monitor@example.com\n' > "$host/etc/monitor-email.env"; }
challenge='302 https://team.cloudflareaccess.com/login'
protect() { for p in "$@"; do answer "$p" "$challenge"; done; }
open_app() { answer "$app/" "307 $app/login"; answer "$app/login" 200; answer "$app/api/v1/users/me" 401; }

# --- Which addresses must be challenged.
scene public-admin; open_app; protect "$admin/" "$admin/login"; run
quiet "a public application with a protected console is healthy"

scene public-admin; open_app; answer "$admin/" 200; protect "$admin/login"; run
alerted "$admin/" "a console without the challenge"

scene public-admin; answer "$app/login" 502; answer "$app/api/v1/users/me" 401; protect "$admin/" "$admin/login"; run
alerted "$app/login" "a public application that does not answer"

scene public-admin; answer "$app/login" 200; answer "$app/api/v1/users/me" 502; protect "$admin/" "$admin/login"; run
alerted "$app/api/v1/users/me" "a public application whose API does not answer"

scene public-admin; protect "$app/login" "$app/api/v1/users/me" "$admin/" "$admin/login"; run
alerted "monitoring_app_behind_proxy" "an application said to be public that is behind the proxy"

# --- One request without an answer is a short break: asked again, told only
# when the second one is silent too.
asked() { grep -c "$1\$" "$STUB/args" || true; }
for u in "$app/login" "$app/api/v1/users/me" "$app/api/v2/sensor/hello" "$admin/login"; do
	scene public-admin; open_app; protect "$admin/" "$admin/login"; echo "$u" > "$STUB/silent"; run
	quiet "one request to $u without an answer"
	grep -F "no answer from $u (curl exit 7)" "$host/out" > /dev/null || bad "the journal does not keep the miss of $u: $(cat "$host/out")"
done
scene public-admin; answer "$app/login" none; answer "$app/api/v1/users/me" none; protect "$admin/" "$admin/login"; run
alerted "$app/login answered 'no answer, curl exit 7'" "an application that stays silent"
[ "$(asked "$app/login")" = 2 ] || bad "a silent address is asked $(asked "$app/login") times, want 2"
[ "$(asked "$app/api/v1/users/me")" = 1 ] || bad "the wait is repeated for every address of an outage"
scene public-admin; answer "$app/login" 502; answer "$app/api/v1/users/me" 401; protect "$admin/" "$admin/login"; run
[ "$(asked "$app/login")" = 1 ] || bad "an answer that is wrong is told at once, not asked again"

scene protected; answer "$app/" 200; protect "$app/api/v1/users/me"; run
alerted "$app/" "the default keeps the check of the application"

scene protected; protect "$app/" "$app/api/v1/users/me"; run
quiet "a protected application is healthy"
! grep -q admin.example.com "$STUB/args" || bad "a console address is asked although none is set"

scene protected-admin; protect "$app/" "$app/api/v1/users/me" "$admin/login"; answer "$admin/" 200; run
alerted "$admin/" "the console is also checked when the application is protected"

# --- Heartbeat on every run.
healthy() { protect "$app/" "$app/api/v1/users/me"; }

# --- Docker's data on another disk (a moved data-root) is watched too.
data() { mkdir "$host/data"; echo "$host/data" > "$STUB/data_root"; echo "$1" > "$STUB/data_disk"; }
scene protected; healthy; data 90; run
alerted "disk $host/data at 90% (warn 85%)" "a full data-root on its own disk"
[ "$(alerts)" = 1 ] || bad "only the data-root is full: $(cat "$STUB/journal")"
scene protected; healthy; data 50; run
quiet "a data-root with room"
scene protected; healthy; webhook; heartbeat; echo 90 > "$STUB/disk"
for _ in 1 2 3 4; do run; later 300; done
sent heartbeat 4 "an alert stands for four runs"
sent webhook 1 "an alert stands for four runs"
[ "$rc" = 1 ] || bad "the unit must fail while an alert stands, got $rc"
! grep -q 'beat.example\|hooks.example' "$STUB/args" || bad "a credential URL is on curl's command line"
scene protected; healthy; heartbeat; run; run
sent heartbeat 2 "no alert"

# --- "Sent" only after the channel took it.
for refusal in none 500 302; do
	scene protected; healthy; webhook; echo 90 > "$STUB/disk"
	answer https://hooks.example/x "$refusal"; run
	later 300; answer https://hooks.example/x 200; run
	sent webhook 2 "a webhook that answered '$refusal' is tried again on the next run"
	later 300; run
	sent webhook 2 "a delivered message is not sent again"
	later 3600; run
	sent webhook 3 "a standing alert is repeated after monitoring_repeat_seconds"
done
scene protected; healthy; webhook; mailto; echo 90 > "$STUB/disk"; : > "$STUB/mail-refused"
run; later 300; run; later 300; rm "$STUB/mail-refused"; run; later 300; run
sent webhook 1 "a refused e-mail does not repeat the webhook"
sent mail 3 "a refused e-mail is tried again until it is taken"
scene protected; healthy; mailto; echo 90 > "$STUB/disk"
printf 'WEBHOOK_URL=$'"'"'https://hooks.example/x\\nurl = "https://other.example"'"'"'\n' > "$host/etc/monitor.env"
run
sent mail 1 "a webhook URL with a line break does not stop the e-mail"
! grep -q 'other.example' "$STUB/args" "$STUB/sent" || bad "a line break in the webhook URL reached curl"

# --- Telegram: told like the webhook, on its own, and never on a command line.
scene protected; healthy; telegram; webhook; mailto; echo 90 > "$STUB/disk"
answer https://api.telegram.org/bot1:key/sendMessage 401; run
later 300; answer https://api.telegram.org/bot1:key/sendMessage 200; run; later 300; run
sent telegram 2 "a refused Telegram message is tried again until it is taken"
sent webhook 1 "a refused Telegram message does not repeat the webhook"
sent mail 1 "a refused Telegram message does not repeat the e-mail"
grep '^telegram 200' "$STUB/sent" | grep '"chat_id": "-100"' | grep '90%' > /dev/null || bad "the Telegram message lacks the chat or the alert"
! grep -q 'bot1:key' "$STUB/args" "$STUB/journal" || bad "the Telegram token is on curl's command line or in the journal"
! grep -q 'nobody was told' "$STUB/journal" || bad "Telegram does not count as a destination"
scene protected; healthy; telegram; ln -s "$host/openctem-verify" "$host/sbin/openctem-verify"; : > "$host/units/openctem-monitor.timer"
"$host/openctem-verify" > "$host/out" 2>&1 || true
! grep -q 'no destination' "$host/out" || bad "verify warns although Telegram is set"

# --- A changing number is the same alert; another alert is a new one.
scene protected; healthy; webhook; : > "$host/units/openctem-backup.service"
echo 90 > "$STUB/disk"; echo $((1800000000 - 111700)) > "$host/backup/last_success"; echo 0 > "$host/backup/last_exit"
run; later 1200; echo 91 > "$STUB/disk"; run
[ "$(alerts)" -ge 4 ] || bad "disk and backup alerts expected: $(cat "$STUB/journal")"
sent webhook 1 "disk 90 to 91 % and a backup 31 h to 32 h old"
echo 1 > "$host/backup/last_exit"; later 300; run
sent webhook 2 "a failed backup is a new alert"
grep '^webhook' "$STUB/sent" | tail -n 1 | grep '91%' > /dev/null || bad "the message lost its figures"
scene protected; healthy; webhook
fake_verify() { printf '#!/bin/sh\necho "FAIL %s"\nexit 1\n' "$1" > "$host/sbin/openctem-verify"; chmod +x "$host/sbin/openctem-verify"; }
fake_verify "feed relay sensor r not designated and online after 1000s (docker compose logs relay-sensor)"; run
later 300; fake_verify "feed relay sensor r not designated and online after 1300s (docker compose logs relay-sensor)"; run
sent webhook 1 "the same stack alert with a higher count of seconds"
later 300; fake_verify "ctem.example.com:80/health -> 502 (want 200)"; run
sent webhook 2 "another stack alert"
later 300; fake_verify "ctem.example.com:80/health -> no answer (want 200)"; run
sent webhook 2 "the same address with another answer"
later 300; fake_verify "ctem.example.com:8443/login -> no answer (must not be 404)"; run
sent webhook 3 "another address"
# Gone and back within the repeat time: a new occurrence, told at once.
scene protected; healthy; webhook; echo 90 > "$STUB/disk"; run
later 300; echo 10 > "$STUB/disk"; run; [ "$rc" = 0 ] || bad "a cleared alert still fails the unit"
later 300; echo 90 > "$STUB/disk"; run
sent webhook 2 "an alert that came back"

# --- The certificate: one unread answer is not an alert, two are, and an
# unread certificate is never called one that expires.
scene protected; healthy; webhook; echo x > "$STUB/cert-silent"; run
quiet "a certificate read on the second try"
scene protected; healthy; webhook; printf 'x\nx\n' > "$STUB/cert-silent"; run
alerted "edge certificate of ctem.example.com could not be read" "a certificate that cannot be read"
! grep -q 'expires within' "$host/out" || bad "an unread certificate is called one that expires"
scene protected; healthy; webhook; : > "$STUB/cert-old"; run
alerted "expires within 14 days (notAfter=" "a certificate near its end"

# --- A stopped database is told although the application cannot tell it.
scene protected; healthy; webhook; ln -s "$host/openctem-verify" "$host/sbin/openctem-verify"; run
quiet "a running stack"
echo postgres > "$STUB/stopped"; later 300; run
sent webhook 1 "a stopped database"
grep '^webhook' "$STUB/sent" | grep 'postgres' > /dev/null || bad "the message does not name the database"

# --- openctem-verify says when nobody would be told; never a failure.
verify() { rc=0; "$host/openctem-verify" "$@" > "$host/out" 2>&1 || rc=$?; }
says() { grep -q "^WARN.*$1" "$host/out" || bad "$2: no warning '$1' in: $(cat "$host/out")"; }
scene protected; verify
[ "$rc" = 0 ] || bad "verify fails without a destination: $(cat "$host/out")"
says "host monitor is not installed" "no monitor"
: > "$host/units/openctem-monitor.timer"; verify
[ "$rc" = 0 ] || bad "verify fails without a destination: $(cat "$host/out")"
says "no destination" "no destination"
webhook; verify
! grep -q '^WARN' "$host/out" || bad "warning although a destination is set: $(cat "$host/out")"
! grep -q 'hooks.example' "$host/out" || bad "verify prints a credential URL"

# --- A relay that is revoked or cannot reach the platform: told by the monitor,
# never a reason to undo a deploy, a rollback or a restore (--deploy).
scene relay; healthy; webhook; : > "$host/units/openctem-monitor.timer"; : > "$STUB/relay-away"
ln -s "$host/openctem-verify" "$host/sbin/openctem-verify"; run
alerted "feed relay sensor relay-sensor not designated and online" "a relay that is away"
verify --deploy
[ "$rc" = 0 ] || bad "a relay that is away fails a deploy: $(cat "$host/out")"
says "feed relay sensor relay-sensor not designated and online" "a deploy with a relay that is away"
echo postgres > "$STUB/stopped"; verify --deploy
[ "$rc" = 1 ] || bad "--deploy hides a stopped database"
for f in roles/openctem/tasks/deploy.yml roles/openctem/tasks/rollback.yml roles/backup/templates/openctem-restore.sh.j2; do
	! grep -E 'sbin/openctem-verify$' "$f" || bad "$f calls openctem-verify without --deploy"
done

# --- The clock. A step of more than 60 s in the last day, or an offset of more
# than 1 s, is told; chrony puts the time back, so only the journal shows a jump.
stepped() { echo "System clock was stepped by $1 seconds" >> "$STUB/steps"; }
for step in 14400.000000 -14400.000000 60.500000; do
	scene protected; healthy; stepped "$step"; run
	alerted "clock was stepped" "a step of $step s"
done
grep -e '--since 24 hours ago' "$STUB/journalctl.args" > /dev/null || bad "the journal is not asked for the last day only: $(cat "$STUB/journalctl.args")"
scene protected; healthy; stepped 60.000000; stepped -0.734000; run
quiet "steps of 60 s and less"
scene protected; healthy; echo "1.000000 Normal" > "$STUB/chrony"; run
quiet "an offset of 1 s"
scene protected; healthy; echo "1.010000 Normal" > "$STUB/chrony"; run
alerted "clock is 1.01" "an offset over 1 s"
scene protected; healthy; echo "0.000000 Not synchronised" > "$STUB/chrony"; run
alerted "clock is not synchronised" "chrony without a source"
scene protected; healthy; : > "$STUB/no-chronyc"; run
quiet "no chronyc, timedatectl says synchronised"
scene protected; healthy; : > "$STUB/no-chronyc"; echo no > "$STUB/ntp"; run
alerted "clock is not synchronised" "no chronyc, timedatectl says no"

# --- A restart that stays pending for more than 7 days.
week=$((7 * 86400))
pending() { : > "$host/run/reboot-required"; touch -d "@$(cat "$STUB/now")" "$host/run/reboot-required"; }
for kind in flag rpm; do
	scene protected; healthy
	if [ "$kind" = flag ]; then pending; else : > "$STUB/needs-restart"; fi
	run; quiet "$kind: a restart pending since now"
	later "$week"
	# Later updates write the flag again: the first time counts.
	[ "$kind" != flag ] || pending
	run; quiet "$kind: pending for 7 days"
	later 60; run
	alerted "restart has been pending" "$kind: pending for over 7 days"
done
scene protected; healthy; pending; later $((week + 60)); run
alerted "restart has been pending" "a flag older than the monitor"
scene protected; healthy; : > "$STUB/needs-restart"; run; later $((week + 60)); echo boot-2 > "$host/boot_id"; run
quiet "a restart happened and another is pending since then"
scene protected; healthy; : > "$STUB/needs-restart"; run; rm "$STUB/needs-restart"; run
later $((week + 60)); : > "$STUB/needs-restart"; run
quiet "a pending restart that went away starts again"

# --- The restore drill: older than 35 days, or never done within 35 days.
drill_limit=$((35 * 86400))
installed() { : > "$host/units/openctem-backup.service"; echo 0 > "$host/backup/last_exit"; fresh; }
fresh() { cat "$STUB/now" > "$host/backup/last_success"; }
drilled() { printf 'time=%s\nbackup=20270101T000000Z\nduration_seconds=90\n' "$(($(cat "$STUB/now") - $1))" > "$host/backup/drill_last_success"; }
scene protected; healthy; installed; drilled "$drill_limit"; run
quiet "a drill 35 days ago"
scene protected; healthy; installed; drilled $((drill_limit + 60)); run
alerted "restore drill" "a drill over 35 days ago"
scene protected; healthy; installed; run
quiet "no drill yet, right after the backups were installed"
later "$drill_limit"; fresh; run; quiet "no drill for 35 days"
later 60; fresh; run
alerted "no restore drill" "no drill for over 35 days"
scene protected; healthy; run; later $((drill_limit * 2)); run
quiet "no backups installed: no drill is asked for"

# --- A message that was taken is logged by the kind of channel, never its address.
scene protected; healthy; webhook; telegram; mailto; echo 90 > "$STUB/disk"; run
for channel in webhook telegram e-mail; do
	grep "alert sent to $channel" "$STUB/journal" > /dev/null || bad "the send by $channel is not logged: $(cat "$STUB/journal")"
done
! grep -qE 'hooks\.example|bot1|1:key|-100|ops@example|monitor@example' "$STUB/journal" || bad "the journal holds a token or an address: $(cat "$STUB/journal")"
scene protected; healthy; webhook; echo 90 > "$STUB/disk"; answer https://hooks.example/x 500; run
! grep -q 'alert sent to' "$STUB/journal" || bad "a refused message is logged as sent"

[ "$failed" = 0 ] || exit 1
echo "monitor: all cases pass"
