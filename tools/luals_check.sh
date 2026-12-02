#!/bin/bash
# Checks the types of a repository (this one by default) with lua-language-server, with the settings of its .vscode/settings.json,
# and prints a summary of the problems which can be compared with `diff` (see tools/luals_summary.lua).
# Usage: tools/luals_check.sh [repository] [path prefix to leave out]... > after.txt
# The server of the VSCodium extension is used, unless the LUALS variable gives another one.
set -e
TOOLS="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "${1:-$TOOLS/..}" && pwd)"
shift || true
LUALS="${LUALS:-$HOME/.var/app/com.vscodium.codium/data/codium/extensions/sumneko.lua-3.19.2-linux-x64/server/bin/lua-language-server}"
if [ ! -x "$LUALS" ]; then
	echo "lua-language-server not found at $LUALS; give its path in the LUALS variable." >&2
	exit 1
fi
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
(cd "$REPO" && "$LUALS" --check . --configpath="$REPO/.vscode/settings.json" --checklevel=Warning --logpath="$TEMP/log" > "$TEMP/output.txt" 2>&1) || true # It fails when it finds problems.
luajit "$TOOLS/luals_summary.lua" "$TEMP/output.txt" "$@"
