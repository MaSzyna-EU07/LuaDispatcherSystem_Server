-- Replays a session of the server from its log file outside the simulator, and prints where the server does something else now
-- than in the session, e.g. after a change (see "Tools" in README.md and `tools/lib/session.lua`).
-- Usage, from the root of the repository:
--   luajit tools/replays/session.lua <file.dsl> [log.txt] [project.json] [--all] [--no-wakes]
-- With `log.txt` of the same session, the lines the server has written to it are compared too. With `--all`, every differing event
-- is printed, not only the first ones. The project file is needed only for the log files older than protocol 5.6, which do not
-- hold it. With `--no-wakes`, the dispatchers tick only regularly, for the sessions from before 2026-12-26, when they did not react
-- to what happens yet (see `Dispatcher:wake()`). Exits with 1 if anything differs.
local session = require("tools.lib.session")
local dsl = require("tools.lib.dsl")

-- The arguments are told apart by their extensions, so that their order does not matter.
local projectPath, dslPath, logPath, all, noWakes = nil, nil, nil, false, false
for i, a in ipairs(arg) do
	if a == "--all" then
		all = true
	elseif a == "--no-wakes" then
		noWakes = true
	elseif a:match("%.dsl$") then
		dslPath = a
	elseif a:match("%.json$") then
		projectPath = a
	else
		logPath = a
	end
end
if not dslPath then
	io.stderr:write("Usage: luajit tools/replays/session.lua <file.dsl> [log.txt] [project.json] [--all] [--no-wakes]\n")
	io.stderr:write("The project file is needed only for the log files older than protocol 5.6.\n")
	os.exit(1)
end
local scenario = dslPath:match("([^/\\]+)@[^/\\]*$") or "replay"
local messages, version = dsl.read(dslPath)
local Protocol = require("lua.core.Protocol")
if Protocol.isOlderThan(version, 5, 4) then
	io.stderr:write(string.format("The log file has the protocol %s.%s, but only the sessions of 5.4 or newer can be replayed: the older ones have no inputs.\n", version[1], version[2]))
	os.exit(1)
end
if Protocol.isOlderThan(version, 5, 6) and not projectPath then
	io.stderr:write("The log file is older than protocol 5.6 and does not hold the project file: give the one the session has been played with.\n")
	os.exit(1)
end

-- The server writes to the console while it runs; only the report is printed.
local realPrint = print
print = function() end
local result = session.replay(projectPath, messages, scenario, version, noWakes)
print = realPrint

local SHOWN = 5
local function formatTime(n)
	if not n then return "--:--" end
	return string.format("%02d:%02d:%02d", math.floor(n / 3600) % 24, math.floor(n / 60) % 60, n % 60)
end
if Protocol.isOlderThan(version, 5, 5) then
	print("The log file has the protocol 5.4, which does not write where the handling of an event ends, so the events nested in another one are taken for the ones after it.")
end
print(string.format("Events: %d, differing: %d", result.events, #result.differences))
for i, difference in ipairs(result.differences) do
	if i > SHOWN and not all then
		print(string.format("... and %d more differing events (--all shows them)", #result.differences - SHOWN))
		break
	end
	local node = difference.node
	local what = node.kind == "root" and "the start of the server" or string.format("event %d (%s%s)", node.index, difference.path, node.vehicle and (" by " .. node.vehicle) or "")
	print(string.format("%s %s, tick %d, time %s:", i == 1 and "First difference at" or "Then at", what, node.tick, formatTime(node.time)))
	for j, line in ipairs(difference.lines) do
		print("  " .. line)
	end
end
for i, text in ipairs(result.divergences) do
	print(text)
end
for i, name in ipairs(result.missingHandlers) do
	print("No handler in the replay for the event " .. name)
end
for i, question in ipairs(result.unanswered) do
	print("The log file has no answer for " .. question)
end
for i, err in ipairs(result.errors) do
	print("Error: " .. err)
end
local logDiffers = false
if logPath then
	local logLines = session.readSimulatorLog(logPath)
	local at, n, notCompared = session.compareLogs(logLines, result.logLines, result.cut)
	if at then
		logDiffers = true
		print(string.format("The log of the server differs from line %d of %d:", at, n))
		for j = math.max(1, at - 3), at + 3 do
			if logLines[j] or result.logLines[j] then
				print(string.format("  %s session: %s", j == at and ">" or " ", tostring(logLines[j])))
				print(string.format("  %s replay:  %s", j == at and ">" or " ", tostring(result.logLines[j])))
			end
		end
	else
		print(string.format("The log of the server is the same (%d lines)%s", n, notCompared > 0 and string.format(", and %d lines at its end, after the log file ends, are not compared", notCompared) or ""))
	end
end
local same = #result.differences == 0 and #result.errors == 0 and #result.missingHandlers == 0 and #result.unanswered == 0 and not logDiffers
print(same and "The replay is the same as the session." or "The replay differs from the session.")
os.exit(same and 0 or 1)
