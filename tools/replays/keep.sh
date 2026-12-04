#!/bin/bash
# Keeps a session for the regression replays: copies its log file into the set of sessions, which tools/replays/all.sh replays.
# Only the log files of protocol 5.6 or newer can be kept, as only they hold the project file the session has been played with.
# Usage: tools/replays/keep.sh <file.dsl> [set]
# The set is the folder given, or the one in the DISPATCHER_SESSIONS variable, or DispatcherSessions next to this repository.
set -e
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DSL="$1"
if [ ! -f "$DSL" ]; then
	echo "Usage: tools/replays/keep.sh <file.dsl> [set]" >&2
	exit 1
fi
DSL="$(cd "$(dirname "$DSL")" && pwd)/$(basename "$DSL")"
SET="${2:-${DISPATCHER_SESSIONS:-$REPO/../DispatcherSessions}}"
cd "$REPO"
luajit - "$DSL" <<'LUA'
package.path = "./?.lua;" .. package.path
local messages, version = require("tools.lib.dsl").read(arg[1])
if require("lua.core.Protocol").isOlderThan(version, 5, 6) then
	io.stderr:write(string.format("The log file has the protocol %s.%s: only the ones of 5.6 or newer hold the project file, so it cannot be kept.\n", version[1], version[2]))
	os.exit(1)
end
LUA
mkdir -p "$SET"
cp "$DSL" "$SET/"
echo "Kept $(basename "$DSL") in $(cd "$SET" && pwd)"
