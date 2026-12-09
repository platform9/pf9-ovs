#!/bin/bash
# Regression test for openvswitch-switch.ovs-vswitchd.service's ExecStart:
# a saved-flows snapshot that cannot be replayed must not keep ovs-vswitchd
# down (PCD-12749).
#
# The unit used to fail ExecStart on a failed replay, leave
# flow-restore-wait set, and keep the script in place "to retry on the next
# start". A snapshot is a fixed file, so every retry failed the same way:
# Restart=on-failure used up its start limit in about a second and
# ovs-vswitchd stayed down until the file was removed by hand.
#
# What ExecStart must do instead on a failed replay:
#   - still succeed, so the daemon stays up;
#   - clear flow-restore-wait, so the daemon handles packets and the
#     controller's reinstalled flows take effect;
#   - move the script aside to .failed: kept for inspection, never replayed
#     again;
#   - log the failure.
#
# This extracts the literal ExecStart= command out of the real .service
# file (so a future edit to the unit is exercised as written, not
# retyped here) and runs it with fakes, forcing the saved-flows script to
# fail partway through.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE_FILE="$SCRIPT_DIR/debian/openvswitch-switch.ovs-vswitchd.service"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# Pull the ExecStart= value out of the unit file: everything from the
# "ExecStart=" line through the last line of its backslash continuation.
# systemd joins continued lines the same way before executing, so this
# exercises the directive as actually written, not retyped here.
exec_start=$(sed -n '/^ExecStart=/,/[^\\]$/p' "$SERVICE_FILE" | sed '1s/^ExecStart=//')

if [ -z "$exec_start" ]; then
    echo "FAIL: could not extract ExecStart= from $SERVICE_FILE" >&2
    exit 1
fi

FAKEBIN="$WORKDIR/bin"
mkdir -p "$FAKEBIN"
write_fake() {
    local name="$1" body="$2"
    cat > "$FAKEBIN/$name" <<EOF
#!/bin/bash
$body
EOF
    chmod +x "$FAKEBIN/$name"
}

# ovs-ctl's "start" succeeds (vswitchd itself starts fine - only the flow
# *replay* after that is made to fail below).
write_fake ovs-ctl 'exit 0'
VSCTL_LOG="$WORKDIR/vsctl.log"
: > "$VSCTL_LOG"
write_fake ovs-vsctl 'echo "$*" >> "'"$VSCTL_LOG"'"; exit 0'
LOGGER_LOG="$WORKDIR/logger.log"
: > "$LOGGER_LOG"
write_fake logger 'echo "$*" >> "'"$LOGGER_LOG"'"; exit 0'

flow_restore_wait_cleared() {
    grep -q -- '--if-exists remove open_vswitch \. other_config flow-restore-wait=true' "$1"
}

RUNDIR="$WORKDIR/run/openvswitch"
mkdir -p "$RUNDIR"
SAVED_FLOWS="$RUNDIR/vswitchd-saved-flows.sh"
# A saved-flows script shaped like the ones ovs-save generates, whose
# restore of one bridge fails as a real one would if e.g. replace-flows was
# rejected, so the script as a whole exits non-zero.
cat > "$SAVED_FLOWS" <<'EOF'
rc=0
(
set -e
echo "this command succeeds"
false
echo "this must never run"
)
[ $? -eq 0 ] || { echo "flow restore failed for bridge br0" >&2; rc=1; }
[ $rc -eq 0 ]
EOF
chmod 644 "$SAVED_FLOWS"   # deliberately not executable: it's read via
                            # "sh", never exec'd directly (see the fix for
                            # /run being noexec) - exec bit is irrelevant.

# The unit calls these by absolute path (deliberately - a PATH-dependent
# ExecStart would be a bug in its own right), so a PATH-only fake doesn't
# intercept them; redirect those two specific absolute paths at the fakes
# above instead of trying to fake out /usr itself.
exec_start=$(printf '%s' "$exec_start" \
    | sed -e "s#/usr/bin/ovs-vsctl#$FAKEBIN/ovs-vsctl#g" \
          -e "s#/usr/share/openvswitch/scripts/ovs-ctl#$FAKEBIN/ovs-ctl#g")

run_exec_start() {
    env \
        OVS_CTL_OPTS="" \
        OVS_SAVED_FLOWS="$SAVED_FLOWS" \
        PATH="$FAKEBIN:/bin:/usr/bin" \
        sh -c "$exec_start"
}

cp "$SAVED_FLOWS" "$WORKDIR/original-snapshot"

exec_start_rc=0
run_exec_start || exec_start_rc=$?

echo "--- ovs-vsctl calls ---"
cat "$VSCTL_LOG"
echo "--- logger calls ---"
cat "$LOGGER_LOG"
echo "-----------------------"

if [ "$exec_start_rc" -ne 0 ]; then
    echo "FAIL: ExecStart exited $exec_start_rc because the flow-restore" \
         "script failed - systemd would mark the start failed and" \
         "ovs-vswitchd would not stay up." >&2
    exit 1
fi
echo "PASS: ExecStart succeeds even though the restore failed."

if ! flow_restore_wait_cleared "$VSCTL_LOG"; then
    echo "FAIL: flow-restore-wait was left set after the failed restore -" \
         "ovs-vswitchd would handle no packets until it is cleared by hand." >&2
    exit 1
fi
echo "PASS: flow-restore-wait was cleared after the failed restore."

if [ -e "$SAVED_FLOWS" ]; then
    echo "FAIL: the failed saved-flows script is still at its live path -" \
         "the next start would replay the same broken snapshot again." >&2
    exit 1
fi
if ! cmp -s "$WORKDIR/original-snapshot" "$SAVED_FLOWS.failed"; then
    echo "FAIL: expected the failed script preserved unchanged at" \
         "$SAVED_FLOWS.failed" >&2
    exit 1
fi
echo "PASS: the failed script was moved to .failed and is no longer live."

if ! grep -q 'failed' "$LOGGER_LOG"; then
    echo "FAIL: no diagnostic logged for the restore failure" >&2
    exit 1
fi
echo "PASS: the restore failure was logged."

# --- Part 2: the next start (a restart by systemd or by hand, with no new ---
# --- snapshot taken) must be an ordinary clean start: nothing to replay,  ---
# --- nothing armed, and the .failed copy must not be picked up again.     ---
: > "$VSCTL_LOG"
: > "$LOGGER_LOG"

retry_rc=0
run_exec_start || retry_rc=$?

if [ "$retry_rc" -ne 0 ]; then
    echo "FAIL: the start after a failed restore exited $retry_rc" >&2
    exit 1
fi
if grep -q 'flow-restore-wait=true$' "$VSCTL_LOG" \
        && grep -q -- 'set open_vswitch' "$VSCTL_LOG"; then
    echo "FAIL: the start after a failed restore armed flow-restore-wait" \
         "again although there is no live snapshot to replay." >&2
    cat "$VSCTL_LOG" >&2
    exit 1
fi
if [ -s "$LOGGER_LOG" ]; then
    echo "FAIL: the start after a failed restore logged a failure again -" \
         "the .failed copy must not be replayed:" >&2
    cat "$LOGGER_LOG" >&2
    exit 1
fi
echo "PASS: the next start is clean and does not replay the failed snapshot."

# --- Part 3: a later stop/start cycle publishes a fresh snapshot that     ---
# --- replays fine: it must be restored and all leftovers cleaned up.      ---
: > "$VSCTL_LOG"
cat > "$SAVED_FLOWS" <<'EOF'
echo "restore step ran"
EOF

happy_rc=0
run_exec_start || happy_rc=$?

if [ "$happy_rc" -ne 0 ]; then
    echo "FAIL: ExecStart exited $happy_rc for a restore script that succeeded" >&2
    exit 1
fi
echo "PASS: ExecStart exits 0 when a later restore succeeds."

if [ -e "$SAVED_FLOWS" ] || [ -e "$SAVED_FLOWS.failed" ]; then
    echo "FAIL: the saved-flows script and the old .failed copy should both" \
         "be deleted after a successful restore" >&2
    exit 1
fi
echo "PASS: the saved-flows script is cleaned up after a successful restore."

if ! flow_restore_wait_cleared "$VSCTL_LOG"; then
    echo "FAIL: flow-restore-wait was not cleared after a successful restore" >&2
    exit 1
fi
echo "PASS: flow-restore-wait is cleared after a successful restore."
