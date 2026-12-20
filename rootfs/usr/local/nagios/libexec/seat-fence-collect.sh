#!/bin/bash
# seat-fence-collect.sh — read the seat-fence markers off the NRPE hot path (a1038)
#
# WHY. The seat egress fence on Dolza and breetai lives in each seat's own
# netns, where only a process on that host can see it, and neither has an NRPE
# agent. A timer there (seat-fence-push <host>) runs check_seat_fence every 5
# minutes and copies its verdict to pcloud:Backups/Monitoring/SeatFence/<host>. This is
# the skills-sync collector for those markers: one read of the directory
# returns every host's marker, so a new host needs no change here.
#
# WHO RUNS THIS. check_seat_fence.sh, detached through podman_exec.sh, when
# the status file is older than its REFRESH or missing.
#
# WHAT IT WRITES. $STATE_DIR/seat-fence.status, replaced atomically:
#
#   SEATF generated=<epoch> seen=<epoch> rc=<rclone exit> [lastfail=<why>]
#   SEATF marker=SEATFENCE host=<h> written=<epoch> rc=<0-3> state=<word>
#   SEATF end=1
#
# A read that fails keeps the previous run's markers and their seen.
set -uo pipefail
# shellcheck source=collector-lib.sh
. "$(dirname "$0")/collector-lib.sh" || exit 3
RCLONE=${RCLONE:-/usr/local/bin/rclone}
CONF=${CONF:-/etc/nagios/rclone.conf}
REMOTE=${REMOTE:-pcloud:Backups/Monitoring/SeatFence}
# OLD_REMOTE is the pre-a2615 folder, read best-effort as a fallback (see the
# read below). Drop it once every writer has moved to Backups/Monitoring.
OLD_REMOTE=${OLD_REMOTE:-pcloud:Monitoring/SeatFence}
READ_T=${READ_T:-60}
STATUS="$STATE_DIR/seat-fence.status"

cl_lock seat-fence   # exits 0 when a run is already in progress
[ -x "$RCLONE" ] || { echo "$RCLONE not mounted into agent container" >&2; exit 3; }
[ -r "$CONF" ]   || { echo "$CONF not readable" >&2; exit 3; }

START=$(date +%s)
TMP=$(mktemp -d) || exit 3
trap 'rm -rf "$TMP"' EXIT

markers=$(timeout "$READ_T" "$RCLONE" --config "$CONF" cat "$REMOTE" 2>"$TMP/rclone.err")
rc=$?
# Fallback read of the old folder (a2615). Its exit is ignored and never
# changes rc -- the folder no longer existing is a normal, expected failure --
# so a reader at the new path lets the old one simply vanish. breetai's laptop
# is off and keeps writing the old path until it is back; its markers arrive
# here through this read until then. DROP this once breetai's writer has moved
# to Backups/Monitoring.
old_markers=$(timeout "$READ_T" "$RCLONE" --config "$CONF" cat "$OLD_REMOTE" 2>/dev/null)
if [ "$rc" -ne 0 ]; then
    echo "seat-fence-collect: rclone exit $rc: $(head -c 300 "$TMP/rclone.err" | tr -cd '\040-\176')" >&2
fi
{
    if [ "$rc" -ne 0 ] && [ -n "$(cl_previous "$STATUS" '^SEATF marker=')" ]; then
        prev_seen=$(cl_previous "$STATUS" '^SEATF generated=' | grep -oE 'seen=[0-9]+' | cut -d= -f2)
        echo "SEATF generated=$START seen=${prev_seen:-0} rc=$rc lastfail=rclone-exit-$rc"
        cl_previous "$STATUS" '^SEATF marker='
    else
        echo "SEATF generated=$START seen=$START rc=$rc"
        # New-path markers FIRST, old-path ones after: the plugin's grep -m1
        # per host takes the new path, and the old only fills a host whose
        # writer has not moved yet.
        printf '%s\n' "$markers" "$old_markers" | tr -cd '\012\040-\176' \
            | grep -E '^SEATFENCE( [a-z_]+=[A-Za-z0-9-]+)+$' | sed 's/^/SEATF marker=/'
    fi
    echo "SEATF end=1"
} > "$TMP/status"
cl_publish "$TMP/status" "$STATUS"
