-- Replays a session of the server from its log file (.dsl, protocol 5.4 or newer), outside the simulator, and compares what the server
-- does now with what it did in the session (see "Tools" in README.md and `Protocol`).
--
-- The real server (`lua/main.lua`) runs with a stand-in for the module of the simulator (`eu07.events`). The events written
-- in the log file call the handlers the server has created, in the same order, and the stand-in answers the questions
-- of the server with the answers written in the log file. Everything the server writes is caught and compared with the log file,
-- one event at a time. What has happened in the code of the scenery (the events it has created, and that code going on after it
-- has started the server) is replayed only as far as it has called the server, and not compared.
--
-- After the first event the server handles differently, the comparison loses its meaning: the trains of the log file still go
-- the way they went in the session, not the way the server would send them now. So that first event matters most.
local dsl = require("tools.lib.dsl")
local Protocol = require("lua.core.Protocol")

local Op = Protocol.Op
local session = {}

---The texts of the log lines of the server which differ between a session and its replay for a reason other than the behavior
---of the server, e.g. the name of the log file, which has the date in it.
local VOLATILE_LOG_LINES = {"File Name: ", "Project file (re)loaded: ", "Project file could not be loaded: "}

---Creates the stand-in for the module of the simulator. Its answers are set by `session.replay()`.
---@return table
function session.createSimulator()
	local sim = {
		---The handlers of the events, keyed by the event names, as the server has created them.
		handlers = {},
		---The timetable name of each vehicle, keyed by the vehicle name, `false` for none.
		names = {},
		---The values of each memory cell, keyed by its name.
		memcells = {},
		---Whether each event exists, keyed by its name.
		existing = {},
		---The stand-ins for the vehicles, keyed by their names.
		vehicles = {},
		---The lines the server has written to the log of the simulator.
		logLines = {},
		---The questions the log file has no answer for, which the server has asked.
		unanswered = {},
	}
	local function unanswered(question)
		if not sim.unanswered[question] then
			sim.unanswered[question] = true
			table.insert(sim.unanswered, question)
		end
	end
	local function noop() end
	sim.module = {
		event_create = function(name, delay, randomDelay, handler) sim.handlers[name] = handler end,
		event_getname = function(event) return event.name end,
		event_exists = function(name)
			if sim.existing[name] == nil then
				unanswered("event_exists " .. name)
				return false
			end
			return sim.existing[name]
		end,
		event_dispatch = noop,
		event_dispatch_n = noop,
		train_getname = function(vehicle)
			local name = sim.names[tostring(vehicle)]
			if name == nil then
				unanswered("train_getname " .. tostring(vehicle))
			end
			return name or nil
		end,
		memcell_read_n = function(name)
			if not sim.memcells[name] then
				unanswered("memcell_read_n " .. name)
				return {}
			end
			return sim.memcells[name]
		end,
		dynobj_putvalues = noop,
		spawn_trainset = noop,
		memcell_update_n = noop,
		writelog = function(text) table.insert(sim.logLines, text) end,
		writeerrorlog = function(text) table.insert(sim.logLines, "(error log) " .. text) end,
	}
	---Returns the stand-in for the vehicle of the given name, which `tostring()` gives that name for, as for the vehicle in the session.
	function sim.getVehicle(name)
		if not name then
			return nil
		end
		if not sim.vehicles[name] then
			sim.vehicles[name] = setmetatable({}, {__tostring = function() return name end})
		end
		return sim.vehicles[name]
	end
	return sim
end

---A part of a log file: the messages of one event, from its `SIM_EVENT` message to the next event, or the start of the server,
---or the code of the scenery going on after it (`SCENERY_SCRIPT_RESUMED`).
---@alias SessionSegment {first: integer, last: integer, kind: "init"|"event"|"scenery", event: string?, vehicle: string?}

---Splits the given messages into the segments of the events.
---@param messages DslMessage[] The messages.
---@return SessionSegment[]
function session.split(messages)
	local segments = {{first = 1, kind = "init"}}
	for i, message in ipairs(messages) do
		local segment
		if message.op == Op.SIM_EVENT then
			segment = {first = i, kind = message[3] == 1 and "scenery" or "event", event = message[1], vehicle = message[2]}
		elseif message.op == Op.SCENERY_SCRIPT_RESUMED then
			segment = {first = i, kind = "scenery"}
		end
		if segment then
			segments[#segments].last = i - 1
			table.insert(segments, segment)
		end
	end
	segments[#segments].last = #messages
	return segments
end

---Returns the lines of the messages of the given segment which are compared: all except the registrations of the objects,
---as the objects are named in the other messages, and the numbers they get depend on everything before.
---@param messages DslMessage[] The messages.
---@param segment SessionSegment The segment.
---@return string[]
local function getComparedLines(messages, segment)
	local lines = {}
	for i = segment.first, segment.last do
		if not dsl.isInit(messages[i].op) then
			table.insert(lines, dsl.render(messages[i]))
		end
	end
	return lines
end

---Returns the differences between two lists of lines, as lines starting with `-` (only in the first list) or `+` (only in the second one),
---with the lines both have between them starting with a space.
---@param a string[] The first list.
---@param b string[] The second list.
---@return string[]
function session.diff(a, b)
	if #a * #b > 4000000 then
		local lines = {}
		for i, line in ipairs(a) do table.insert(lines, "-" .. line) end
		for i, line in ipairs(b) do table.insert(lines, "+" .. line) end
		return lines
	end
	-- The lengths of the longest common subsequences of the suffixes.
	local lengths = {}
	for i = #a + 1, 1, -1 do
		lengths[i] = {}
		for j = #b + 1, 1, -1 do
			if i > #a or j > #b then
				lengths[i][j] = 0
			elseif a[i] == b[j] then
				lengths[i][j] = lengths[i + 1][j + 1] + 1
			else
				lengths[i][j] = math.max(lengths[i + 1][j], lengths[i][j + 1])
			end
		end
	end
	local lines = {}
	local i, j = 1, 1
	while i <= #a or j <= #b do
		if i <= #a and j <= #b and a[i] == b[j] then
			table.insert(lines, " " .. a[i])
			i, j = i + 1, j + 1
		elseif j > #b or (i <= #a and lengths[i + 1][j] >= lengths[i][j + 1]) then
			table.insert(lines, "-" .. a[i])
			i = i + 1
		else
			table.insert(lines, "+" .. b[j])
			j = j + 1
		end
	end
	return lines
end

---A difference between the session and its replay: the segment of the session, its index, the tick and the time it happened at,
---and the differing lines (see `session.diff()`).
---@alias SessionDifference {index: integer, segment: SessionSegment, tick: integer, time: integer?, lines: string[]}

---The result of a replay: the differences, the events the server has no handler for, the questions the log file has no answer for,
---the errors thrown by the handlers, and the lines the server has written to the log.
---@alias SessionResult {differences: SessionDifference[], segments: integer, missingHandlers: string[], unanswered: string[], errors: string[], logLines: string[], output: DslMessage[]}

---Loads the server with the given stand-in simulator, catching what it writes instead of saving it to a file.
---The commands come from the returned list instead of the command file: the server takes them all on its next `tick_com` event.
---@param sim table The stand-in simulator, see `session.createSimulator()`.
---@return string[], string[] # The pieces of the log file written, and the commands for the server.
-- The functions of the server are replaced here on purpose, by the stand-ins of the simulator and of the files.
---@diagnostic disable: duplicate-set-field
local function loadServer(sim)
	package.path = "./?.lua;" .. package.path
	package.preload["eu07.events"] = function() return sim.module end
	require("lua.main")
	local output = {}
	_Com.send = function(text) table.insert(output, text) end
	_Com.saveBuffer = function() end
	-- The files the server writes for the simulator (the command file, the timetables) are not written, as the server does not read them back.
	_Utils.saveFile = function() end
	local commands = {}
	_Com.readCommands = function()
		if #commands > 0 then
			local text = table.concat(commands, "\n")
			_Utils.emptyTable(commands)
			_Com.doCommands(text)
		end
	end
	return output, commands
end
---@diagnostic enable: duplicate-set-field

---Replays the given session. Must be called once in a fresh process, as the server lives in the global variables.
---Run from the root of the repository.
---@param projectPath string The path to the project file the session has been played with.
---@param messages DslMessage[] The messages of the log file of the session.
---@param scenario string The name of the scenario, as in the name of the log file.
---@return SessionResult
function session.replay(projectPath, messages, scenario)
	local sim = session.createSimulator()
	-- The commands come from the log file.
	local output, pending = loadServer(sim)
	local Random = require("lua.core.Random")
	for i, message in ipairs(messages) do
		if message.op == Op.SET_RANDOM_SEED then
			_Random = Random(tonumber(message[1]) or 0)
			break
		end
	end

	local result = {differences = {}, missingHandlers = {}, errors = {}}
	local segments = session.split(messages)
	---Sets the answers written while the given segment was handled. They were true already when it started,
	---as the simulator stands while the server handles an event.
	local function applyAnswers(segment)
		for i = segment.first, segment.last do
			local message = messages[i]
			if message.op == Op.SIM_VEHICLE_NAME and message[1] then
				sim.names[message[1]] = Protocol.decodeOptionalText(message[2]) or false
			elseif message.op == Op.SIM_MEMCELL_VALUE then
				sim.memcells[message[1]] = {str = Protocol.decodeOptionalText(message[2]), num1 = Protocol.decodeOptionalNumber(message[3]), num2 = Protocol.decodeOptionalNumber(message[4])}
			elseif message.op == Op.SIM_EVENT_EXISTS then
				sim.existing[message[1]] = message[2] == 1
			elseif message.op == Op.CLIENT_COMMAND then
				table.insert(pending, message[1])
			end
		end
	end
	local function try(what, fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			table.insert(result.errors, what .. ": " .. tostring(err))
		end
	end
	for i, segment in ipairs(segments) do
		applyAnswers(segment)
		if segment.kind == "init" then
			try("start", _TryInit, scenario, projectPath)
		elseif segment.kind == "scenery" then
			if segment.event then
				_Com.recordSimEvent(segment.event, sim.getVehicle(segment.vehicle), true)
			end
			-- The code of the scenery has called the server only by these commands, as far as the log file tells.
			for j, command in ipairs(pending) do
				try("command " .. command, _Com.doCommand, command)
			end
			_Utils.emptyTable(pending)
		else
			local handler = sim.handlers[segment.event]
			if handler then
				try("event " .. segment.event, handler, {name = segment.event}, sim.getVehicle(segment.vehicle))
			else
				if not result.missingHandlers[segment.event] then
					result.missingHandlers[segment.event] = true
					table.insert(result.missingHandlers, segment.event)
				end
				_Com.recordSimEvent(segment.event, sim.getVehicle(segment.vehicle), false)
			end
			_Utils.emptyTable(pending)
		end
	end

	-- Compare the segments of the session and of the replay, one by one.
	local replayed = dsl.parse(table.concat(output), "the replay")
	local replayedSegments = session.split(replayed)
	local tick, time = 0, nil
	for i, segment in ipairs(segments) do
		local other = replayedSegments[i]
		if segment.kind ~= "scenery" then
			local a = getComparedLines(messages, segment)
			local b = other and getComparedLines(replayed, other) or {}
			local same = #a == #b
			for j = 1, #a do
				same = same and a[j] == b[j]
			end
			if not same then
				table.insert(result.differences, {index = i, segment = segment, tick = tick, time = time, lines = session.diff(a, b)})
			end
		end
		for j = segment.first, segment.last do
			if messages[j].op == Op.NEXT_TICK then
				tick = tick + 1
			elseif messages[j].op == Op.SET_SIM_TIME then
				time = messages[j][1]
			end
		end
	end
	if #replayedSegments ~= #segments then
		table.insert(result.errors, string.format("The session has %d events, the replay %d", #segments, #replayedSegments))
	end
	result.segments = #segments
	result.unanswered = sim.unanswered
	result.logLines = sim.logLines
	result.output = replayed
	return result
end

---Starts the server with a stand-in simulator which a script drives, to record a session without the simulator, e.g. for a test
---of the replay. Must be called once in a fresh process, as the server lives in the global variables. Run from the root of the repository.
---Every event exists, and a vehicle has no timetable until the script gives it one.
---@param projectPath string The path to the project file.
---@param scenario string The name of the scenario.
---@param seed integer The random seed.
---@return table # `sim` (see `session.createSimulator()`), `fire(event, vehicle)`, `setTime(h, m)`, `setName(vehicle, name)`,
---`command(text)` (read by the server on the next `tick_com` event), `tick()` (the events of one second), and `getLog()` (the bytes written).
function session.startLive(projectPath, scenario, seed)
	local sim = session.createSimulator()
	sim.module.event_exists = function(name) return true end
	sim.module.train_getname = function(vehicle) return sim.names[tostring(vehicle)] or nil end
	local output, pending = loadServer(sim)
	_Random = require("lua.core.Random")(seed)
	local live = {sim = sim}
	function live.fire(event, vehicle)
		local handler = assert(sim.handlers[event], "No handler for the event " .. event)
		handler({name = event}, sim.getVehicle(vehicle))
	end
	function live.setTime(h, m)
		sim.memcells["__simulation.time"] = {num1 = h, num2 = m}
	end
	function live.setName(vehicle, name)
		sim.names[vehicle] = name
	end
	function live.command(text)
		table.insert(pending, text)
	end
	function live.tick()
		live.fire("tick_com")
		live.fire("loop")
		-- The ticks of the dispatchers of the schematics.
		for i, shortcut in ipairs(_Obj:getSchematicList()) do
			if sim.handlers["s_" .. shortcut] then
				live.fire("s_" .. shortcut)
			end
		end
	end
	function live.getLog()
		return table.concat(output)
	end
	live.setTime(10, 0)
	_TryInit(scenario, projectPath)
	return live
end

---Reads the lines of the server from the given log of the simulator (`log.txt`), as the stand-in of the simulator gets them:
---`LuaDispatcher -> [<severity>] <text>`, the lines of a text of many lines joined back.
---@param path string The path to the log of the simulator.
---@return string[]
function session.readSimulatorLog(path)
	local file = assert(io.open(path, "rb"))
	local entries = {}
	local current = nil
	for line in file:lines() do
		line = line:gsub("\r$", "")
		local text = line:match("^%[%s*[%d%.]+ %]%s*(.*)$")
		if text then
			current = nil
			local message = text:match("^lua: log: (LuaDispatcher %-> .*)$")
			if message then
				table.insert(entries, message)
				current = #entries
			end
		elseif current then
			entries[current] = entries[current] .. "\n" .. line
		end
	end
	file:close()
	return entries
end

---Compares the lines of the server in the log of the simulator with the ones of the replay.
---Returns the index of the first line which differs, or `nil` if none does, and the number of lines compared.
---The lines which differ for a reason other than the behavior of the server (see `VOLATILE_LOG_LINES`) are compared only up to that text.
---@param session_ string[] The lines of the session.
---@param replay string[] The lines of the replay.
---@return integer?, integer
function session.compareLogs(session_, replay)
	local function normalize(line)
		for i, text in ipairs(VOLATILE_LOG_LINES) do
			local at = line and line:find(text, 1, true)
			if at then
				return line:sub(1, at + #text - 1)
			end
		end
		return line
	end
	local n = math.max(#session_, #replay)
	for i = 1, n do
		if normalize(session_[i]) ~= normalize(replay[i]) then
			return i, n
		end
	end
	return nil, n
end

return session
