#!/usr/bin/env bash
# The recovery kit script: the passphrase reaches the container on stdin only
# (never an argument), the container is locked down (no network, read-only
# mounts, one capability, no log), a kit is written 0600 and never over a
# file, and the settings are checked before a deploy. A stub docker stands in
# for the daemon; the passphrase is generated per run.
#   tests/recovery-kit.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
cd "$kit"
fix="@$kit/tests/fixtures/console-release.yml"
fail() { echo "FAIL: $*" >&2; exit 1; }

render() { # render <name> [-e k=v ...]
	local name="$1"; shift
	ansible-playbook tests/render.yml -e "$fix" -e render_dir="$work/$name" -e openctem_root="$work/$name" "$@" >/dev/null
}
render pass -e openctem_recovery_kit_passphrase=placeholder-not-used
render recipient -e openctem_recovery_kit_recipient=age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq
render nosigner -e openctem_job_signer=false -e openctem_recovery_kit_passphrase=placeholder-not-used

s="$work/pass/scripts/openctem-recovery-kit"
grep -q -- '--network none' "$s" || fail "the kit container has a network"
grep -q -- '--cap-drop ALL --cap-add DAC_READ_SEARCH' "$s" || fail "capabilities"
grep -q -- '--log-driver none' "$s" || fail "the kit container keeps a log"
grep -q -- '--read-only' "$s" || fail "not read-only"
[ "$(grep -c -- '-v .*:ro' "$s")" = 4 ] || fail "every mount read-only (secrets, signer-keys, gateway-data, api-data)"
grep -q '_signer-keys:/kit/signer-keys:ro' "$s" || fail "signer keys not in the kit"
! grep -q 'signer-keys' "$work/nosigner/scripts/openctem-recovery-kit" || fail "a signer volume is mounted without the signer"
grep -qx "RECIPIENT=''" "$s" || fail "passphrase mode renders a recipient"
grep -qx "RECIPIENT='age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq'" "$work/recipient/scripts/openctem-recovery-kit" || fail "recipient not rendered"
! grep -q placeholder-not-used "$s" || fail "the passphrase is in the rendered script"

# Functional: a stub docker records its arguments and stdin.
bin="$work/bin"
mkdir -p "$bin"
cat >"$bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$*" in
*" help") exit 0 ;;
*" create "*) cat >"$STUB_DIR/stdin"; printf 'age-encryption.org/v1 stub\n'; echo "check_code: K7Q2XM" >&2 ;;
*" verify"*) cat >"$STUB_DIR/verify-stdin"; echo "result: PASS" ;;
*"ps --format"*) echo running ;;
*"key-check"*) printf '%s=%s\n' APP_ENCRYPTION_KEY "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" ;;
esac
STUB
chmod +x "$bin/docker"
pass="generated-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
run() { env PATH="$bin:$PATH" STUB_LOG="$work/log" STUB_DIR="$work" bash "$s" "$@"; }

run available || fail "available"
printf '%s\n' "$pass" | run create "$work/kit.age" 2>/dev/null || fail "create"
[ "$(stat -c %a "$work/kit.age")" = 600 ] || fail "kit not 0600"
[ "$(cat "$work/stdin")" = "$pass" ] || fail "the passphrase did not reach the container on stdin"
! grep -qF -- "$pass" "$work/log" || fail "the passphrase is on a command line"
! ls "$work"/kit.age.partial.* >/dev/null 2>&1 || fail "a partial file was left"
! (printf '%s\n' "$pass" | run create "$work/kit.age" 2>/dev/null) || fail "a kit was written over a file"
out="$(printf '%s\n' "$pass" | run verify "$work/kit.age")" || fail "verify"
[ "$out" = "result: PASS" ] || fail "verify output: $out"
[ "$(head -n 1 "$work/verify-stdin")" = "$pass" ] || fail "verify: the passphrase is not the first stdin line"
cmp -s <(tail -n +2 "$work/verify-stdin") "$work/kit.age" || fail "verify: the kit does not follow the passphrase"
grep -q 'verify -running APP_ENCRYPTION_KEY=' "$work/log" || fail "verify does not compare with the running API"

# Settings checks: a short or multi-line passphrase, a private key as recipient, a relative path.
check() { ansible-playbook tests/recovery-kit-checks.yml -e "$fix" "$@" >/dev/null 2>&1; }
check || fail "defaults refused"
check -e openctem_recovery_kit_passphrase=correct-horse-battery || fail "a good passphrase refused"
! check -e openctem_recovery_kit_passphrase=short || fail "a short passphrase accepted"
! check -e openctem_recovery_kit_recipient=AGE-SECRET-KEY-1QQQQ || fail "an identity accepted as recipient"
! check -e openctem_recovery_kit_out=kit.age || fail "a relative path accepted"
echo "recovery kit: ok"
