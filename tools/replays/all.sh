#!/bin/bash
# Replays all sessions of the set (see tools/replays/keep.sh), each one in a process of its own, and prints for each one whether
# the server does the same as in it, or where it first does something else. Exits with 1 if any session differs.
# Usage: tools/replays/all.sh [set] [-v]
# With -v, the whole report of each differing session is printed (see tools/replays/session.lua).
# The set is the folder given, or the one in the DISPATCHER_SESSIONS variable, or DispatcherSessions next to this repository.
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SET=""
VERBOSE=false
for a in "$@"; do
	if [ "$a" = "-v" ]; then
		VERBOSE=true
	else
		SET="$a"
	fi
done
SET="${SET:-${DISPATCHER_SESSIONS:-$REPO/../DispatcherSessions}}"
if [ ! -d "$SET" ]; then
	echo "No set of sessions at $SET; keep one with tools/replays/keep.sh." >&2
	exit 1
fi
SET="$(cd "$SET" && pwd)"
cd "$REPO"
shopt -s nullglob
SESSIONS=("$SET"/*.dsl)
if [ ${#SESSIONS[@]} -eq 0 ]; then
	echo "No sessions in $SET; keep one with tools/replays/keep.sh." >&2
	exit 1
fi
FAILED=0
for DSL in "${SESSIONS[@]}"; do
	NAME="$(basename "$DSL" .dsl)"
	REPORT="$(luajit tools/replays/session.lua "$DSL" 2>&1)"
	CODE=$?
	EVENTS="$(echo "$REPORT" | grep -m1 '^Events:' | sed 's/^Events: \([0-9]*\).*/\1 events/')"
	if [ $CODE -eq 0 ]; then
		echo "OK    $NAME ($EVENTS)"
	else
		FAILED=1
		FIRST="$(echo "$REPORT" | grep -m1 '^First difference\|^Error\|^No handler\|^The log file' || echo "$REPORT" | tail -1)"
		echo "DIFF  $NAME ($EVENTS): $FIRST"
		if $VERBOSE; then
			echo "$REPORT" | sed 's/^/      /'
		fi
	fi
done
exit $FAILED
