#!/bin/bash
# Regression test for ovs-save producing a snapshot that OVS rejects on
# restore because it was taken while a controller was rewriting the tables
# (PCD-12749).
#
# Groups, meters and flows are dumped with separate OpenFlow requests. When
# ovn-controller has just restarted it is still reinstalling its groups and
# flows, so a flow dump taken a moment after the group dump can refer to a
# group the group dump does not contain. Replaying that fails the whole
# replace-flows bundle with OFPBAC_BAD_OUT_GROUP.
#
# This runs the real ovs-save against a fake ovs-ofctl whose answers change
# from one call to the next, and checks that ovs-save:
#   1. takes the capture again when the flows refer to a group that the
#      group dump does not have, and publishes the consistent one - also
#      when the missing group is only referred to by another group's
#      bucket, or when what is missing is a tun_metadata mapping in the TLV
#      map;
#   2. takes the capture again when the flow table changed while it was
#      being captured;
#   3. leaves a bridge out of the snapshot, without failing and without
#      dropping the other bridges, when its capture never becomes
#      replayable;
#   4. still publishes a capture that is self-consistent but kept changing;
#   5. generates a restore script in which one bridge failing does not stop
#      the bridges after it from being restored, and which still reports
#      the failure through its exit status.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVS_SAVE_SRC="$SCRIPT_DIR/utilities/ovs-save"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

cp "$OVS_SAVE_SRC" "$WORKDIR/ovs-save"
printf '#!/bin/sh\n' > "$WORKDIR/ovs-lib"
chmod +x "$WORKDIR/ovs-save" "$WORKDIR/ovs-lib"

FAKEBIN="$WORKDIR/bin"
mkdir -p "$FAKEBIN"
STATE="$WORKDIR/state"
SNAPDIR="$WORKDIR/tmp"

cat > "$FAKEBIN/ovs-vsctl" <<'EOF'
#!/bin/bash
case "$*" in
    "get bridge "*" protocols") echo "[OpenFlow15]" ;;
    *) exit 0 ;;
esac
EOF
cat > "$FAKEBIN/ovs-appctl" <<'EOF'
#!/bin/bash
case "$*" in
    version) echo "ovs-vswitchd (Open vSwitch) 3.3.6" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$FAKEBIN/ovs-vsctl" "$FAKEBIN/ovs-appctl"

# The fake ovs-ofctl counts how often each "<dump command> <bridge>" was
# asked for and hands that count to a scenario-specific function, which
# prints the reply for that call. Scenarios are written as shell snippets
# defining groups_reply/flows_reply/meters_reply (args: bridge, call count).
write_fake_ofctl() {
    cat > "$FAKEBIN/ovs-ofctl" <<EOF
#!/bin/bash
tlv_reply() { :; }
$1
bridge=
for arg in "\$@"; do
    case "\$arg" in br*) bridge=\$arg ;; esac
done
count() {
    local f="$STATE/\$1.\$bridge" n=0
    [ -e "\$f" ] && n=\$(cat "\$f")
    n=\$((n + 1))
    echo \$n > "\$f"
    echo \$n
}
case "\$*" in
    --version) echo "ovs-ofctl (Open vSwitch) 3.3.6" ;;
    *dump-tlv-map*)
        echo "NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):"
        echo " max option space=256 max fields=64"
        echo " allocated option space=4"
        echo
        echo " mapping table:"
        echo "  class  type  length  match field"
        echo " ------  ----  ------  --------------"
        tlv_reply "\$bridge" "\$(count tlv)" ;;
    *dump-meters*)
        echo "OFPST_METER_CONFIG reply (OF1.5) (xid=0x2):"
        meters_reply "\$bridge" "\$(count meters)" ;;
    *dump-groups*)
        echo "OFPST_GROUP_DESC reply (OF1.5) (xid=0x2):"
        groups_reply "\$bridge" "\$(count groups)" ;;
    *dump-flows*)
        echo "OFPST_FLOW reply (OF1.5) (xid=0x2):"
        flows_reply "\$bridge" "\$(count flows)" ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$FAKEBIN/ovs-ofctl"
}

# run_save TIMEOUT BRIDGE...: runs ovs-save, leaving the generated restore
# script in $WORKDIR/restore.sh, its stderr in $WORKDIR/stderr and its exit
# status in $save_rc.
run_save() {
    local timeout="$1"
    shift
    rm -rf "$STATE" "$SNAPDIR"
    mkdir -p "$STATE" "$SNAPDIR"
    save_rc=0
    PATH="$FAKEBIN:$PATH" TMPDIR="$SNAPDIR" \
        OVS_SAVE_SETTLE_TIMEOUT="$timeout" OVS_SAVE_SETTLE_INTERVAL=0 \
        "$WORKDIR/ovs-save" save-flows "$@" \
        > "$WORKDIR/restore.sh" 2> "$WORKDIR/stderr" || save_rc=$?
}

calls() {
    cat "$STATE/$1.$2" 2>/dev/null || echo 0
}

dump_file() {
    # $1: bridge, $2: flows|groups - the dump file the restore script replays.
    echo "$SNAPDIR"/ovs-save.*/"$1.$2.dump"
}

fail() {
    echo "FAIL: $*" >&2
    echo "--- ovs-save stderr ---" >&2
    cat "$WORKDIR/stderr" >&2
    echo "--- restore script ---" >&2
    cat "$WORKDIR/restore.sh" >&2
    exit 1
}

FLOW_G1=" cookie=0x1, table=0, priority=100,ip actions=group:1"
FLOW_G2=" cookie=0x2, table=0, priority=100,ipv6 actions=group:2"
GROUP_1=" group_id=1,type=select,bucket=bucket_id:0,actions=output:1"
GROUP_2=" group_id=2,type=select,bucket=bucket_id:0,actions=output:2"

# --- 1. The PCD-12749 race: the group dump lags behind the flow dump. ---
write_fake_ofctl '
meters_reply() { :; }
flows_reply() { echo "'"$FLOW_G1"'"; echo "'"$FLOW_G2"'"; }
groups_reply() {
    echo "'"$GROUP_1"'"
    [ "$2" -ge 2 ] && echo "'"$GROUP_2"'"
    return 0
}'
run_save 30 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
[ "$(calls groups br0)" -eq 2 ] \
    || fail "expected the capture to be taken twice, group dump ran" \
            "$(calls groups br0) time(s)"
grep -q "replace-flows br0" "$WORKDIR/restore.sh" \
    || fail "br0 is missing from the restore script"
grep -q "group_id=2" "$(dump_file br0 groups)" \
    || fail "the published group dump still lacks group 2, which its flows use"
echo "PASS: a capture whose flows use a group missing from the group dump" \
     "is taken again, and the consistent one is published."

# --- 1b. The flows only use group 1, but group 1 is chained to group 2, ---
# --- which the group dump does not have yet.                           ---
GROUP_1_CHAINED=" group_id=1,type=all,bucket=bucket_id:0,actions=group:2"
write_fake_ofctl '
meters_reply() { :; }
flows_reply() { echo "'"$FLOW_G1"'"; }
groups_reply() {
    echo "'"$GROUP_1_CHAINED"'"
    [ "$2" -ge 2 ] && echo "'"$GROUP_2"'"
    return 0
}'
run_save 30 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
[ "$(calls groups br0)" -eq 2 ] \
    || fail "a group whose bucket refers to a missing group was accepted:" \
            "group dump ran $(calls groups br0) time(s), expected 2"
grep -q "group_id=2" "$(dump_file br0 groups)" \
    || fail "the published group dump lacks group 2, which group 1 uses"
echo "PASS: a group chained to a group missing from the group dump is" \
     "detected too."

run_save 0 br0
if grep -q "br0" "$WORKDIR/restore.sh"; then
    fail "br0 is in the restore script although group 1 is chained to a" \
         "group its group dump does not contain"
fi
grep -q "groups \[2\]" "$WORKDIR/stderr" \
    || fail "the diagnostic does not name the missing chained group"
echo "PASS: and the bridge is left out if that never resolves."

# --- 1c. The flows match tun_metadata0, but the TLV map does not have ---
# --- the mapping yet: the map must be captured again, not reused.     ---
FLOW_TUN=" cookie=0x3, table=0, priority=100,tun_metadata0=0x1 actions=drop"
write_fake_ofctl '
meters_reply() { :; }
groups_reply() { :; }
flows_reply() { echo "'"$FLOW_TUN"'"; }
tlv_reply() {
    [ "$2" -ge 2 ] && echo " 0x102   0x80       4  tun_metadata0"
    return 0
}'
run_save 30 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
[ "$(calls tlv br0)" -eq 2 ] \
    || fail "expected the TLV map to be captured twice, it was captured" \
            "$(calls tlv br0) time(s)"
grep -q "add-tlv-map br0 '{class=0x102,type=0x80,len=4}->tun_metadata0'" \
        "$WORKDIR/restore.sh" \
    || fail "the restore script does not carry the tun_metadata0 mapping" \
            "its flows need"
echo "PASS: a TLV map lacking a mapping the flows use is captured again."

run_save 0 br0
if grep -q "br0" "$WORKDIR/restore.sh"; then
    fail "br0 is in the restore script although its flows use a" \
         "tun_metadata field the TLV map does not contain"
fi
grep -q "tun_metadata fields \[0\]" "$WORKDIR/stderr" \
    || fail "the diagnostic does not name the missing tun_metadata field"
echo "PASS: and the bridge is left out if that never resolves."

# --- 2. The flow table changes while it is being captured. ---
write_fake_ofctl '
meters_reply() { :; }
groups_reply() { echo "'"$GROUP_1"'"; echo "'"$GROUP_2"'"; }
flows_reply() {
    echo "'"$FLOW_G1"'"
    [ "$2" -ge 2 ] && echo "'"$FLOW_G2"'"
    return 0
}'
run_save 30 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
[ "$(grep -c "actions=" "$(dump_file br0 flows)")" -eq 2 ] \
    || fail "the published flow dump is the one taken before the table" \
            "finished changing"
if grep -q "still changing" "$WORKDIR/stderr"; then
    fail "a capture that did settle was reported as still changing"
fi
echo "PASS: a capture taken while the flow table was changing is taken again."

# --- 3. br0 never becomes replayable; br1 is fine. ---
write_fake_ofctl '
meters_reply() { :; }
flows_reply() { echo "'"$FLOW_G1"'"; echo "'"$FLOW_G2"'"; }
groups_reply() {
    echo "'"$GROUP_1"'"
    [ "$1" = br1 ] && echo "'"$GROUP_2"'"
    return 0
}'
run_save 0 br0 br1
[ "$save_rc" -eq 0 ] \
    || fail "ovs-save exited $save_rc - one unreplayable bridge must not" \
            "discard the snapshot of every other bridge"
if grep -q "br0" "$WORKDIR/restore.sh"; then
    fail "br0 is in the restore script although its flows refer to a group" \
         "its group dump does not contain - replaying it is bound to fail"
fi
grep -q "replace-flows br1" "$WORKDIR/restore.sh" \
    || fail "br1 was dropped from the restore script along with br0"
grep -q "leaving br0 out of the snapshot" "$WORKDIR/stderr" \
    || fail "no diagnostic for leaving br0 out of the snapshot"
grep -q "groups \[2\]" "$WORKDIR/stderr" \
    || fail "the diagnostic does not name the missing group"
echo "PASS: a bridge whose capture cannot be replayed is left out of the" \
     "snapshot; the other bridges are still saved."

# --- 3b. The same for a meter the flows use but the meter dump lacks. ---
write_fake_ofctl '
meters_reply() { :; }
groups_reply() { :; }
flows_reply() { echo " cookie=0x1, table=0, priority=1 actions=meter:7,drop"; }'
run_save 0 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
if grep -q "br0" "$WORKDIR/restore.sh"; then
    fail "br0 is in the restore script although its flows use a meter the" \
         "meter dump does not contain"
fi
grep -q "meters \[7\]" "$WORKDIR/stderr" \
    || fail "the diagnostic does not name the missing meter"
echo "PASS: a missing meter is detected the same way."

# --- 3c. A pair of meters needs both of them. ---
# OVN programs a QoS rule that has a peak rate as two meters, a peak and an
# average one, applied by two flows, the first of which resubmits to the
# second. Restoring only one of the two would fail the replay of the whole
# bridge.
write_fake_ofctl '
meters_reply() {
    echo "meter=7 kbps burst stats bands="
    echo "type=drop rate=4000 burst_size=600"
    echo
    [ "$1" = br1 ] || return 0
    echo "meter=8 kbps burst stats bands="
    echo "type=drop rate=1000 burst_size=800"
}
groups_reply() { :; }
flows_reply() {
    echo " cookie=0x1, table=18, priority=100 actions=meter:7,resubmit(,19)"
    echo " cookie=0x2, table=19, priority=100 actions=meter:8,resubmit(,20)"
}'
run_save 0 br0 br1
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
if grep -q "br0" "$WORKDIR/restore.sh"; then
    fail "br0 is in the restore script although the meter dump lacks one" \
         "meter of the pair its flows use"
fi
grep -q "meters \[8\]" "$WORKDIR/stderr" \
    || fail "the diagnostic does not name the missing second meter"
grep -qF "add-meter br1 'meter=7 kbps burst stats bands=type=drop rate=4000 burst_size=600'" \
    "$WORKDIR/restore.sh" \
    || fail "the first meter of the pair is not restored"
grep -qF "add-meter br1 'meter=8 kbps burst stats bands=type=drop rate=1000 burst_size=800'" \
    "$WORKDIR/restore.sh" \
    || fail "the second meter of the pair is not restored"
grep -q "replace-flows br1" "$WORKDIR/restore.sh" \
    || fail "br1, which has both meters, is missing from the restore script"
echo "PASS: a peak and an average meter are restored only as a pair."

# --- 4. Self-consistent, but never stops changing. ---
write_fake_ofctl '
meters_reply() { :; }
groups_reply() { echo "'"$GROUP_1"'"; }
flows_reply() {
    echo "'"$FLOW_G1"'"
    echo " cookie=0x9, table=1, priority=$2 actions=drop"
}'
run_save 0 br0
[ "$save_rc" -eq 0 ] || fail "ovs-save exited $save_rc"
grep -q "replace-flows br0" "$WORKDIR/restore.sh" \
    || fail "a replayable capture was dropped only because the table kept" \
            "changing"
grep -q "still changing" "$WORKDIR/stderr" \
    || fail "no diagnostic that the capture may be incomplete"
echo "PASS: a replayable capture of a table that keeps changing is still" \
     "published, with a warning."

# --- 5. The restore script: one bridge failing must not stop the next. ---
write_fake_ofctl '
meters_reply() { :; }
groups_reply() { echo "'"$GROUP_1"'"; }
flows_reply() { echo "'"$FLOW_G1"'"; }'
run_save 30 br0 br1

RESTORE_LOG="$WORKDIR/restore.log"
: > "$RESTORE_LOG"
cat > "$FAKEBIN/ovs-ofctl" <<EOF
#!/bin/bash
echo "\$*" >> "$RESTORE_LOG"
case "\$*" in
    *"replace-flows br0"*) echo "OFPT_ERROR: OFPBAC_BAD_OUT_GROUP" >&2; exit 1 ;;
esac
exit 0
EOF

restore_rc=0
PATH="$FAKEBIN:$PATH" sh "$WORKDIR/restore.sh" 2> "$WORKDIR/stderr" \
    || restore_rc=$?
[ "$restore_rc" -ne 0 ] \
    || fail "the restore script exited 0 although restoring br0 failed"
grep -q "replace-flows br1" "$RESTORE_LOG" \
    || fail "br1 was not restored because br0, earlier in the script, failed"
grep -q "flow restore failed for bridge br0" "$WORKDIR/stderr" \
    || fail "the restore script did not say which bridge failed"
[ -e "$(dump_file br0 flows)" ] \
    || fail "the dump files were removed although the restore failed -" \
            "nothing is left to inspect"
echo "PASS: a bridge that fails to restore does not stop the bridges after" \
     "it, and the script still exits non-zero (rc=$restore_rc)."

: > "$RESTORE_LOG"
cat > "$FAKEBIN/ovs-ofctl" <<EOF
#!/bin/bash
echo "\$*" >> "$RESTORE_LOG"
exit 0
EOF
PATH="$FAKEBIN:$PATH" sh "$WORKDIR/restore.sh" \
    || fail "the restore script failed although every command succeeded"
if ls -d "$SNAPDIR"/ovs-save.* >/dev/null 2>&1; then
    fail "the dump directory was not removed after a successful restore"
fi
echo "PASS: a fully successful restore exits 0 and removes its dump files."
