#!/usr/bin/env bash
# On a VMware guest with a time service, the guest tools' time sync is turned
# off in tools.conf; other lines stay, and the tools service is never restarted.
# Stub systemctl, a file in the work directory: no host touched.
#   tests/vmware-time.sh [workdir]
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$(mktemp -d)}"
mkdir -p "$work/bin"
work="$(cd "$work" && pwd)"
cd "$kit" # ansible.cfg: collections from ./collections
failed=0
bad() { echo "FAIL: $*" >&2; failed=1; }

# The units named in $ACTIVE are active; every call is recorded.
cat > "$work/bin/systemctl" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
[ "$1" = is-active ] || exit 1
rc=3
for u in "${@:2}"; do
	case " $ACTIVE " in *" ${u%.service} "*) rc=0 ;; esac
done
exit "$rc"
S
chmod +x "$work/bin/systemctl"
export PATH="$work/bin:$PATH" CALLS="$work/calls"
: > "$CALLS"
dir="$work/vmware-tools"
conf="$dir/tools.conf"
run() { # run <active units> <virtualization type> [-e k=v ...]
	ACTIVE="$1" ansible-playbook -i localhost, "$kit/tests/vmware-time.yml" \
		-e ansible_virtualization_type="$2" -e ansible_virtualization_role=guest \
		-e os_baseline_vmware_tools_conf="$conf" "${@:3}" > "$work/play.log" 2>&1 ||
		{ cat "$work/play.log"; bad "the play fails"; }
}
fresh() { rm -rf "$dir"; mkdir -p "$dir"; printf '[logging]\nlog = true\n' > "$conf"; cp "$conf" "$work/before"; }
off() { awk '/^\[/ { s = $0 } s == "[timeSync]" && $0 == "disable-all=true" { f = 1 } END { exit !f }' "$conf"; }
untouched() { cmp -s "$conf" "$work/before" || bad "$1: tools.conf changed: $(cat "$conf")"; }

for unit in chrony chronyd systemd-timesyncd; do
	fresh; run "$unit" VMware
	off || bad "$unit active: $(cat "$conf")"
	{ grep -qx '\[logging\]' "$conf" && grep -qx 'log = true' "$conf"; } || bad "other lines are lost: $(cat "$conf")"
done
cp "$conf" "$work/before"; run chrony VMware
untouched "a second run"
grep -q 'changed=0' "$work/play.log" || bad "a second run reports a change"

rm -rf "$dir"; mkdir -p "$dir"; run chrony VMware
grep -qx 'disable-all=true' "$conf" || bad "no tools.conf is created"
fresh; printf '[timeSync]\ndisable-all = false\ndisable-periodic=false\n' > "$conf"; run chrony VMware
{ grep -qx 'disable-all=true' "$conf" && grep -qx 'disable-periodic=false' "$conf" && [ "$(grep -c disable-all "$conf")" = 1 ]; } ||
	bad "an existing section: $(cat "$conf")"

fresh; run chrony kvm; untouched "not a VMware guest"
fresh; run "" VMware; untouched "no time service active"
fresh; run chrony VMware -e '{"os_baseline_vmware_timesync_off": false}'; untouched "switched off"
rm -rf "$dir"; run chrony VMware
[ ! -e "$dir" ] || bad "a guest without the tools gets their directory"

! grep -qvE '^is-active ' "$CALLS" || bad "systemctl is asked to do more than report: $(grep -vE '^is-active ' "$CALLS")"
! grep -qE '^\s*(notify|ansible\.builtin\.(service|systemd|systemd_service)):' "$kit/roles/os_baseline/tasks/vmware_time.yml" ||
	bad "the task file restarts a service or notifies a handler"

[ "$failed" = 0 ] || exit 1
echo "vmware-time: all cases pass"
