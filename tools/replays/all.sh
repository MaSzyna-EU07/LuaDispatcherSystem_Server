#!/bin/bash
# Replays all sessions of the set (see tools/replays/keep.sh), each one in a process of its own, and prints for each one whether
# the server does the same as in it, or where it first does something else. A session kept with its log of the simulator
# (<name>.log.txt.gz) is compared with it too. Exits with 1 if any session differs.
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
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
shopt -s nullglob
SESSIONS=("$SET"/*.dsl)
if [ ${#SESSIONS[@]} -eq 0 ]; then
	echo "No sessions in $SET; keep one with tools/replays/keep.sh." >&2
	exit 1
fi
FAILED=0
for DSL in "${SESSIONS[@]}"; do
	NAME="$(basename "$DSL" .dsl)"
	LOG=()
	WITH=""
	if [ -f "$SET/$NAME.log.txt.gz" ]; then
		gzip -dc "$SET/$NAME.log.txt.gz" > "$TEMP/log.txt"
		LOG=("$TEMP/log.txt")
		WITH=", with its log"
	fi
	REPORT="$(luajit tools/replays/session.lua "$DSL" "${LOG[@]}" 2>&1)"
	CODE=$?
	EVENTS="$(echo "$REPORT" | grep -m1 '^Events:' | sed 's/^Events: \([0-9]*\).*/\1 events/')"
	if [ $CODE -eq 0 ]; then
		echo "OK    $NAME ($EVENTS$WITH)"
	else
		FAILED=1
		FIRST="$(echo "$REPORT" | grep -m1 '^First difference\|^Error\|^No handler\|^The log file\|^The log of the server differs' || echo "$REPORT" | tail -1)"
		echo "DIFF  $NAME ($EVENTS$WITH): $FIRST"
		if $VERBOSE; then
			echo "$REPORT" | sed 's/^/      /'
		fi
	fi
done
exit $FAILED
