#!/usr/bin/env bash
# Set where the host monitor sends its alerts: Telegram, Slack or both.
# Asks for the keys without showing them, sends a test message to each place,
# saves them in the inventory (mode 0600) and runs the monitoring play.
#   scripts/setup-alerts.sh -i /path/to/inventory/hosts.ini [-n] [-- ansible options, such as -K]
#   -n  save only, do not run the play
set -euo pipefail
umask 077
usage() { sed -n '2,7s/^# \{0,1\}//p' "$0"; exit "${1:-0}"; }
stop() { echo "$1 Nothing was saved." >&2; exit 1; }

inventory="" apply=1
while getopts i:nh opt; do
	case $opt in
		i) inventory=$OPTARG ;;
		n) apply="" ;;
		h) usage ;;
		*) usage 2 >&2 ;;
	esac
done
shift $((OPTIND - 1))
[ -n "$inventory" ] || usage 2 >&2
[ -f "$inventory" ] || stop "$inventory is not an inventory file."
inventory=$(realpath "$inventory")
kit=$(cd "$(dirname "$0")/.." && pwd)
api=${TELEGRAM_API:-https://api.telegram.org}

# Ansible reads group_vars/openctem/ and ignores openctem.yml when both exist.
group=$(dirname "$inventory")/group_vars
vars=$group/openctem.yml
[ ! -d "$group/openctem" ] || vars=$group/openctem/alerts.yml
if [ -e "$vars" ] && grep -q '^\$ANSIBLE_VAULT' "$vars"; then
	stop "$vars is encrypted. Add the settings with ansible-vault edit (README, 3.11)."
fi
if git -C "$(dirname "$inventory")" rev-parse --is-inside-work-tree > /dev/null 2>&1 &&
	! git -C "$(dirname "$inventory")" check-ignore -q "$vars"; then
	stop "$vars would be committed by git. Keep the inventory outside the repository."
fi

# The addresses hold a key: curl reads them from stdin, not from its arguments.
ask_url() { local url=$1; shift; printf 'url = "%s"\n' "$url" | curl -sS -K - -m 20 "$@"; }
json() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }
post() { ask_url "$1" -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "$2" || true; }

echo "Leave a question empty to skip that place. A skipped place keeps its settings."
echo
echo "1. Telegram: write to @BotFather, send /newbot and copy the token it gives you."
read -rsp "   Bot token (not shown): " token; echo
chat=""
if [ -n "$token" ]; then
	[[ $token =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || stop "This is not a bot token (digits, a colon, letters)."
	echo "   Now send the bot any message, or add it to a group and send /start there."
	while [ -z "$chat" ]; do
		read -rp "   Press Enter when done. "
		list=$(ask_url "$api/bot$token/getUpdates" | python3 -I -c '
import json, sys
answer = json.load(sys.stdin)
if not answer.get("ok"):
    sys.exit("   Telegram refused this token: " + str(answer.get("description")))
seen = {}
for update in answer["result"]:
    for kind in ("message", "channel_post", "my_chat_member"):
        c = update.get(kind, {}).get("chat")
        if c:
            seen[c["id"]] = c.get("title") or c.get("first_name") or c.get("username") or ""
for number, name in seen.items():
    print(number, " ".join(name.split()))') || stop "No answer from Telegram that can be used."
		if [ -z "$list" ]; then
			echo "   No message seen yet, try again."
		elif [ "$(wc -l <<< "$list")" = 1 ]; then
			chat=${list%% *}; echo "   Alerts go to: ${list#* }"
		else
			while IFS= read -r line; do echo "      $line"; done <<< "$list"
			read -rp "   Number of the chat that gets the alerts: " chat
			[[ $chat =~ ^-?[0-9]+$ ]] && grep -q -- "^$chat " <<< "$list" || { echo "   That number is not in the list."; chat=""; }
		fi
	done
fi
echo
echo "2. Slack: at api.slack.com/apps create an app, turn on Incoming Webhooks,"
echo "   choose a channel and copy the address. Mattermost takes the same kind of webhook."
read -rsp "   Webhook address (not shown): " hook; echo
[ -z "$hook" ] || [[ $hook =~ ^https://[A-Za-z0-9.:/_-]+$ ]] || stop "This is not an https address."
[ -n "$token$hook" ] || { echo "No place given, nothing changed."; exit 0; }

text="OpenCTEM: test message. Alerts of this server will arrive here."
if [ -n "$token" ]; then
	code=$(post "$api/bot$token/sendMessage" "{\"chat_id\":$(json "$chat"),\"text\":$(json "$text")}")
	[ "$code" = 200 ] || stop "Telegram did not take the test message (status $code)."
	echo "Test message sent to Telegram."
fi
if [ -n "$hook" ]; then
	code=$(post "$hook" "{\"text\":$(json "$text")}")
	[[ $code == 2?? ]] || stop "The webhook did not take the test message (status $code)."
	echo "Test message sent to the webhook."
fi

mkdir -p "$(dirname "$vars")"
new=$(mktemp "$(dirname "$vars")/.alerts.XXXXXX")
trap 'rm -f "$new"' EXIT
drop='^$'
[ -z "$token" ] || drop="$drop|^monitoring_telegram_(bot_token|chat_id):"
[ -z "$hook" ] || drop="$drop|^monitoring_webhook_url:"
[ ! -e "$vars" ] || grep -vE "$drop" "$vars" > "$new" || true
[ -z "$token" ] || printf 'monitoring_telegram_bot_token: %s\nmonitoring_telegram_chat_id: %s\n' "$(json "$token")" "$(json "$chat")" >> "$new"
[ -z "$hook" ] || printf 'monitoring_webhook_url: %s\n' "$(json "$hook")" >> "$new"
mv "$new" "$vars"
echo "Saved in $vars."

if [ -z "$apply" ]; then
	echo "Run playbooks/60-monitoring.yml with -e apply_monitoring=true to use it."
	exit 0
fi
cd "$kit"
ansible-playbook -i "$inventory" playbooks/60-monitoring.yml -e apply_monitoring=true "$@"
echo "Done. Alerts of the host monitor go to the places above."
