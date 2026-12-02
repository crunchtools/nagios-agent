#!/bin/bash
# Count the lines of one syslog source that contain a fixed string within the
# last WINDOW seconds (a2192).
#
# Written for the Exedore CI runners. A watchdog in gha-runner kills a VM whose
# job runs past its wall-clock cap and logs "gha-runner-vm: job cap exceeded" to
# the host journal. Exedore has no NRPE agent, but its journal is forwarded to
# the central collector, so the marker is read from there, on gloval.
#
# The collector writes <LOG_ROOT>/<source>/<YYYY-MM-DD>.log (.log.gz once
# settled), one line per event, led by the sender's RFC 3339 timestamp:
#   2026-12-02T09:14:03.120345+00:00 <host> <source> <program> <SEV> <message>
# The file name is bucketed on arrival time, so it cannot say whether a line is
# inside the window. Only files modified since the window opened can hold such a
# line, so only those are read, streamed through grep; then each matching line's
# OWN timestamp is judged against the window. A line with no timestamp is not
# counted.
#
#   OK        WARN lines or fewer
#   WARNING   more than WARN
#   CRITICAL  more than CRIT
#   UNKNOWN   the source's directory is missing or unreadable, or bad arguments
#
# The newest matching line is named in the output (printable characters only,
# trimmed) so the alert says which slot or job without a trip to the logs.
#
# Usage: check_syslog_pattern_count.sh <source> <window-secs> <warn> <crit> <label> <string>
#   check_syslog_pattern_count.sh exedore.dc2.crunchtools.com 21600 0 0 "runner jobs past the cap" "gha-runner-vm: job cap exceeded"
#
# LOG_ROOT may be set in the environment (the tests do).

LOG_ROOT="${LOG_ROOT:-/srv/syslog.crunchtools.com/data/logs}"
SOURCE="${1:-}"
WINDOW="${2:-}"
WARN="${3:-}"
CRIT="${4:-}"
LABEL="${5:-}"
STRING="${6:-}"

unknown() { echo "SYSLOG COUNT UNKNOWN - $1"; exit 3; }

# No slash, no "..": the name becomes a path under LOG_ROOT.
[[ "$SOURCE" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && "$SOURCE" != *..* ]] || unknown "invalid source name"
[[ "$WINDOW" =~ ^[1-9][0-9]*$ && "$WARN" =~ ^[0-9]+$ && "$CRIT" =~ ^[0-9]+$ ]] \
    || unknown "window, warn and crit must be whole numbers"
[ "$WARN" -le "$CRIT" ] || unknown "warning threshold above critical"
[ -n "$LABEL" ] && [ -n "$STRING" ] || unknown "label and string are required"

DIR="$LOG_ROOT/$SOURCE"
[ -d "$DIR" ] && [ -r "$DIR" ] && [ -x "$DIR" ] || unknown "$LABEL: no readable log directory for $SOURCE"

NOW=$(date +%s)
SINCE=$(( NOW - WINDOW ))
# A line dated more than SKEW seconds ahead of this clock is a wrong clock, not
# an event, and must not hold the alert past its window.
UNTIL=$(( NOW + ${SKEW:-300} ))
# find -newermt @N: a file last written before the window opened cannot hold a
# line from inside it. zcat -f reads plain and gzipped alike. grep runs first so
# the per-line date parse below only sees real matches. The loop prints
# "epoch<TAB>line" for in-window matches; awk keeps the count and the newest, so
# nothing accumulates. -a: a stray binary byte must not turn grep's output into
# "Binary file matches". A file find or zcat could not read is UNKNOWN, not a
# zero: their stderr goes to ERR and any line there fails the check.
ERR=$(mktemp) || unknown "$LABEL: cannot create a temporary file"
trap 'rm -f "$ERR"' EXIT
RESULT=$(find "$DIR" -maxdepth 1 -type f \( -name '*.log' -o -name '*.log.gz' \) \
             -newermt "@$SINCE" -print0 2>>"$ERR" \
         | xargs -0 -r zcat -f -- 2>>"$ERR" \
         | grep -aF -- "$STRING" \
         | while IFS= read -r line; do
               ts=${line%% *}
               [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]] || continue
               epoch=$(date -d "$ts" +%s 2>/dev/null) || continue
               [ "$epoch" -ge "$SINCE" ] && [ "$epoch" -le "$UNTIL" ] && printf '%s\t%s\n' "$epoch" "$line"
           done \
         | awk -F'\t' '{ n++; if ($1 >= max) { max = $1; last = $2 } }
                       END { printf "%d\t%s\n", n, last }')
[ -s "$ERR" ] && unknown "$LABEL: cannot read $SOURCE's logs: $(head -c 200 "$ERR" | tr -cd '[:print:]')"
COUNT=${RESULT%%$'\t'*}
NEWEST=${RESULT#*$'\t'}
[[ "$COUNT" =~ ^[0-9]+$ ]] || unknown "$LABEL: no count"

MINS=$(( (WINDOW + 59) / 60 ))
PERF="lines=${COUNT};${WARN};${CRIT};0"
SEEN=""
if [ "$COUNT" -gt 0 ]; then
    # Printable ASCII only, capped: the line came off the network.
    NEWEST=$(printf '%s' "$NEWEST" | tr -cd '[:print:]' | cut -c1-200)
    SEEN="; newest: $NEWEST"
fi
if [ "$COUNT" -gt "$CRIT" ]; then
    echo "SYSLOG COUNT CRITICAL - $LABEL: $COUNT in ${MINS}m in $SOURCE (over $CRIT)$SEEN | $PERF"; exit 2
elif [ "$COUNT" -gt "$WARN" ]; then
    echo "SYSLOG COUNT WARNING - $LABEL: $COUNT in ${MINS}m in $SOURCE (over $WARN)$SEEN | $PERF"; exit 1
fi
echo "SYSLOG COUNT OK - $LABEL: $COUNT in ${MINS}m in $SOURCE$SEEN | $PERF"
exit 0
