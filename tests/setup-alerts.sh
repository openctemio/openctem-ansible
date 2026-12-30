#!/usr/bin/env bash
# scripts/setup-alerts.sh against a stub curl: what it sends, saves and refuses.
#   tests/setup-alerts.sh <new empty dir>
set -euo pipefail
cd "$(dirname "$0")/.."
kit=$PWD dir=$1 failed=0
mkdir -p "$dir/bin"
bad() { echo "FAIL $1" >&2; failed=1; }
token=123456:not-a-real-token hook=https://hooks.example.com/services/T/B/x

# The stub answers by address and keeps its arguments, to prove no key is in them.
cat > "$dir/bin/curl" <<'STUB'
#!/usr/bin/env bash
address=$(cat)
echo "$*" >> "$STUB/args"
case $address in
	*getUpdates*) cat "$STUB/updates" ;;
	*sendMessage*) echo "telegram" >> "$STUB/sent"; cat "$STUB/telegram" ;;
	*) echo "webhook" >> "$STUB/sent"; cat "$STUB/webhook" ;;
esac
STUB
cat > "$dir/bin/ansible-playbook" <<'STUB'
#!/usr/bin/env bash
echo "$PWD $*" >> "$STUB/played"
STUB
chmod +x "$dir"/bin/*

n=0
scene() {
	n=$((n + 1)); export STUB=$dir/$n; inv=$STUB/inventory; vars=$inv/group_vars/openctem.yml
	mkdir -p "$inv/group_vars"; : > "$inv/hosts.ini"; : > "$STUB/args"; : > "$STUB/sent"
	echo 200 | tee "$STUB/telegram" > "$STUB/webhook"
	echo '{"ok":true,"result":[{"message":{"chat":{"id":-42,"title":"On call"}}}]}' > "$STUB/updates"
}
run() { rc=0; printf '%s\n' "${answers[@]}" | PATH="$dir/bin:$PATH" "$kit/scripts/setup-alerts.sh" -i "$inv/hosts.ini" "$@" > "$STUB/out" 2>&1 || rc=$?; }
has() { grep -qxF -- "$1" "$vars" || bad "$2: no line '$1' in the saved file"; }
unsaved() { [ "$rc" != 0 ] || bad "$1: accepted"; [ ! -e "$vars" ] || bad "$1: saved"; [ ! -e "$STUB/played" ] || bad "$1: play ran"; }

scene; answers=("$token" "" "$hook"); run -- -K
[ "$rc" = 0 ] || bad "both places: $(cat "$STUB/out")"
has "monitoring_telegram_bot_token: \"$token\"" "both places"
has 'monitoring_telegram_chat_id: "-42"' "both places"
has "monitoring_webhook_url: \"$hook\"" "both places"
[ "$(stat -c %a "$vars")" = 600 ] || bad "others can read the saved file"
grep -q -- "60-monitoring.yml -e apply_monitoring=true -K$" "$STUB/played" || bad "the play did not run with -K"
[ "$(sort "$STUB/sent" | tr '\n' ' ')" = "telegram webhook " ] || bad "one test message to each place expected"
! grep -qE "$token|hooks.example" "$STUB/args" "$STUB/out" "$STUB/played" || bad "a key is in arguments or output"

scene; printf 'openctem_version: v1\nmonitoring_telegram_bot_token: "1:old"\nmonitoring_telegram_chat_id: "7"\nmonitoring_webhook_url: "https://old.example"\n' > "$vars"
answers=("" "$hook"); run -n
has 'openctem_version: v1' "Slack only"; has 'monitoring_telegram_bot_token: "1:old"' "Slack only"
has "monitoring_webhook_url: \"$hook\"" "Slack only"
[ "$(grep -c webhook_url "$vars")" = 1 ] || bad "the old webhook stayed"
[ ! -e "$STUB/played" ] || bad "-n ran the play"

scene; mkdir "$inv/group_vars/openctem"; vars=$inv/group_vars/openctem/alerts.yml
answers=("" "$hook"); run -n; has "monitoring_webhook_url: \"$hook\"" "a group directory"

scene; echo '{"ok":true,"result":[{"message":{"chat":{"id":1,"first_name":"A"}}},{"message":{"chat":{"id":-42,"title":"B"}}}]}' > "$STUB/updates"
answers=("$token" "" "5" "" "-42" ""); run -n
has 'monitoring_telegram_chat_id: "-42"' "a choice of chats"

scene; answers=("" ""); run; [ "$rc" = 0 ] && [ ! -e "$vars" ] && [ ! -e "$STUB/played" ] || bad "no place given: something changed"
scene; answers=("not a token"); run; unsaved "a wrong token"
scene; echo '{"ok":false,"description":"Unauthorized"}' > "$STUB/updates"; answers=("$token" ""); run; unsaved "a refused token"
scene; echo 403 > "$STUB/telegram"; answers=("$token" "" ""); run; unsaved "a refused Telegram message"
scene; echo 404 > "$STUB/webhook"; answers=("" "$hook"); run; unsaved "a refused webhook"
scene; answers=("" "http://hooks.example.com/x"); run; unsaved "a webhook without TLS"
scene; git -C "$inv" init -q; answers=("" "$hook"); run; unsaved "an inventory that git would commit"
# shellcheck disable=SC2016 # the header is literal
scene; echo '$ANSIBLE_VAULT;1.1;AES256' > "$vars"; answers=("" "$hook"); run
[ "$rc" != 0 ] && [ "$(wc -l < "$vars")" = 1 ] || bad "an encrypted file was changed"

[ "$failed" = 0 ] || exit 1
echo "setup-alerts: all cases pass"
