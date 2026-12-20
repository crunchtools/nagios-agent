#!/bin/bash
# check_seat_fence.sh — is a host's seat egress fence live and current? (a1038)
#
# Usage: check_seat_fence.sh <host>
#
# Judges the marker seat-fence-push copies from the host (read by
# seat-fence-collect.sh). The marker carries the host-side verdict of
# check_seat_fence: its rc is this check's rc, its state the reason.
#
#   OK        the host reports the fence loaded and current
#   WARNING   the host reports a seat without HTTPS_PROXY; or the marker is
#             older than WARN_AGE (15m): the timer or the push stopped
#   CRITICAL  the host reports a seat unfenced in its netns, a seat in a pod,
#             a shared PID namespace or netns, a squatted seat address; the
#             marker is missing
#             or older than CRIT_AGE (1h): a fence nobody checks is a fence
#             that may have failed open
#   UNKNOWN   the collector is stale or could not read pCloud
#
# exedore is a server, so a missing or old marker is CRITICAL there like
# Dolza's. Its fence is two host tables (check_seat_fence_exedore, pushed by
# seat-fence-push-exedore as root), so its states are fence-*, not table-*.
#
# breetai is a laptop that is off for days at a time: there a missing marker
# or one older than CRIT_AGE is WARNING, not CRITICAL (nobody can be paged for
# a lid that is shut). A seat it reports unfenced is still CRITICAL: that
# marker was written by a machine that was on.
HOST="${1:-}"
if ! [[ $HOST =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    echo "SEAT FENCE UNKNOWN - usage: check_seat_fence.sh <host>"
    exit 3
fi

# shellcheck source=collector-lib.sh
. "$(dirname "$0")/collector-lib.sh" || { echo "SEAT FENCE UNKNOWN - cannot load collector-lib.sh"; exit 3; }
STATUS=${STATUS:-$STATE_DIR/seat-fence.status}
COLLECT=${COLLECT:-/usr/local/nagios/libexec/seat-fence-collect.sh}
CONTAINER=${CONTAINER:-nagios-agent.crunchtools.com}
REFRESH=${REFRESH:-180}
STALE=${STALE:-1800}
# A healthy marker is at most ~8m old when read: a 5m timer plus the
# collector's 3m refresh.
WARN_AGE=${WARN_AGE:-900}
CRIT_AGE=${CRIT_AGE:-3600}
SKEW=${SKEW:-300}
NOW=$(date +%s)
# Hosts that are allowed to be off: the age states below are WARNING there.
GONE_RC=2 GONE_WORD=CRITICAL
case $HOST in breetai) GONE_RC=1 GONE_WORD=WARNING ;; esac

cl_open SEATF "SEAT FENCE"   # exits UNKNOWN "collector stale" when it must
raw=$CL_RAW collected=$CL_AGE kicked=$CL_KICKED

head_line=$(grep -m1 -E '^SEATF generated=[0-9]+ seen=[0-9]+ rc=[0-9]+' <<< "$raw")
if [ -z "$head_line" ]; then
    cl_kick
    echo "SEAT FENCE UNKNOWN - collector stale: $STATUS is truncated or unrecognised"
    exit 3
fi
seen=$(cl_field seen "$head_line")
rc=$(cl_field rc "$head_line")
if [ $((NOW - seen)) -ge "$STALE" ]; then
    echo "SEAT FENCE UNKNOWN - collector stale: pCloud last answered $(cl_hm $((NOW - seen))) ago"
    exit 3
fi
line=$(grep -m1 -E "^SEATF marker=SEATFENCE host=$HOST " <<< "$raw" | cut -d= -f2-)
if [ -z "$line" ]; then
    if [ "$rc" -ne 0 ]; then
        echo "SEAT FENCE UNKNOWN - cannot read markers at pcloud:Backups/Monitoring/SeatFence (rclone exit $rc)"
        exit 3
    fi
    echo "SEAT FENCE $GONE_WORD - $HOST: no marker: seat-fence-push.timer has never reported, the fence is unverified${kicked}"
    exit "$GONE_RC"
fi

written=$(cl_field written "$line"); hrc=$(cl_field rc "$line"); state=$(cl_field state "$line")
# At most 11 digits: longer overflows to a negative age, which reads as fresh.
if ! [[ $written =~ ^[0-9]{1,11}$ && $hrc =~ ^[0-3]$ && -n $state ]]; then
    echo "SEAT FENCE CRITICAL - $HOST: unreadable marker"
    exit 2
fi
age=$((NOW - 10#$written))
if [ $((-age)) -gt "$SKEW" ]; then
    echo "SEAT FENCE WARNING - $HOST: marker dated $(cl_hm $((-age))) in the future: the host's clock is wrong"
    exit 1
fi
if [ "$age" -ge "$CRIT_AGE" ]; then
    echo "SEAT FENCE $GONE_WORD - $HOST: last report $(cl_hm "$age") ago: seat-fence-push.timer or the push stopped, the fence is unverified"
    exit "$GONE_RC"
fi
if [ "$age" -ge "$WARN_AGE" ]; then
    echo "SEAT FENCE WARNING - $HOST: last report $(cl_hm "$age") ago: seat-fence-push.timer or the push stopped"
    exit 1
fi
case $hrc in 0) word=OK;; 1) word=WARNING;; 2) word=CRITICAL;; *) word=UNKNOWN;; esac
case $state in
    ok)            what="fence loaded and current" ;;
    table-missing) what="a seat runs WITHOUT seat_fence in its netns: it is unfenced" ;;
    table-differs) what="a seat's seat_fence differs from its class ruleset" ;;
    fence-missing) what="a fence table is missing on the host (exedore): its seats are unfenced" ;;
    fence-differs) what="a fence table is not the shipped ruleset (exedore): its seats may be unfenced" ;;
    fence-healed)  what="a fence table was gone or altered and the host reloaded it (exedore): find what removed it" ;;
    seat-off-bridge) what="a seat is not only on podman0 (exedore): it bypasses the host fence" ;;
    seat-in-pod)   what="a seat runs in a pod, sharing namespaces it should not" ;;
    shared-pidns)  what="two of Prime (Dolza only) and the seats share a PID namespace" ;;
    shared-netns)  what="two of Prime (Dolza only) and the seats share a netns" ;;
    address-squatted) what="a container other than the seat holds a seat's address (and its gateway grant)" ;;
    hooks-missing) what="the seat fence hooks are missing: a seat restart would run unfenced" ;;
    seat-down)     what="an expected seat is not running, or podman cannot inspect it" ;;
    unproxied)     what="a seat runs without HTTPS_PROXY" ;;
    seat-address)  what="a seat runs at an address other than its own" ;;
    unknown)       what="the host could not judge: podman failed" ;;
    *)             what="state $state" ;;
esac
echo "SEAT FENCE $word - $HOST: $what (reported $(cl_hm "$age") ago)${kicked} | age=${age}s;$WARN_AGE;$CRIT_AGE;0 collected_age=${collected}s;;${STALE}"
exit "$hrc"
