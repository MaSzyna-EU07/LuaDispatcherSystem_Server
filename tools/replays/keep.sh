#!/bin/bash
# Keeps a session for the regression replays: copies its log file into the set of sessions, which tools/replays/all.sh replays.
# Only the log files of protocol 5.6 or newer can be kept, as only they hold the project file the session has been played with.
# With the log of the simulator (log.txt) of the same session, it is kept too, packed with gzip, so that the replays compare
# the lines the server has written there: a decision which changes nothing the server tells the simulator shows only there.
# Usage: tools/replays/keep.sh <file.dsl> [log.txt] [set]
# The set is the folder given, or the one in the DISPATCHER_SESSIONS variable, or DispatcherSessions next to this repository.
set -e
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DSL=""
LOG=""
SET=""
for a in "$@"; do
	case "$a" in
		*.dsl) DSL="$a" ;;
		*.txt) LOG="$a" ;;
		*) SET="$a" ;;
	esac
done
if [ ! -f "$DSL" ] || { [ -n "$LOG" ] && [ ! -f "$LOG" ]; }; then
	echo "Usage: tools/replays/keep.sh <file.dsl> [log.txt] [set]" >&2
	exit 1
fi
DSL="$(cd "$(dirname "$DSL")" && pwd)/$(basename "$DSL")"
NAME="$(basename "$DSL" .dsl)"
SET="${SET:-${DISPATCHER_SESSIONS:-$REPO/../DispatcherSessions}}"
cd "$REPO"
luajit - "$DSL" <<'LUA'
package.path = "./?.lua;" .. package.path
local messages, version = require("tools.lib.dsl").read(arg[1])
if require("lua.core.Protocol").isOlderThan(version, 5, 6) then
	io.stderr:write(string.format("The log file has the protocol %s.%s: only the ones of 5.6 or newer hold the project file, so it cannot be kept.\n", version[1], version[2]))
	os.exit(1)
end
LUA
if [ -n "$LOG" ] && ! grep -a -q "File Name: logs/$NAME.dsl" "$LOG"; then
	echo "$LOG is not the log of the session $NAME: the simulator writes a new one each time it starts." >&2
	exit 1
fi
mkdir -p "$SET"
cp "$DSL" "$SET/"
if [ -n "$LOG" ]; then
	gzip -9 -c "$LOG" > "$SET/$NAME.log.txt.gz"
	echo "Kept $NAME.dsl and its log in $(cd "$SET" && pwd)"
else
	echo "Kept $NAME.dsl in $(cd "$SET" && pwd)"
fi
