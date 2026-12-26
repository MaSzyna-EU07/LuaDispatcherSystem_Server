-- Replays a session of the server from its log file (.dsl, protocol 5.4 or newer), outside the simulator, and compares what the server
-- does now with what it did in the session (see "Tools" in README.md and `Protocol`).
--
-- The real server (`lua/main.lua`) runs with a stand-in for the module of the simulator (`eu07.events`). The events written
-- in the log file call the handlers the server has created, in the same order, and the stand-in answers the questions
-- of the server with the answers written in the log file. Everything the server writes is caught and compared with the log file,
-- one event at a time. What has happened in the code of the scenery (the events it has created, the callbacks it has set, and that code
-- going on after it has started the server) is replayed only as far as it has called the server, and not compared.
--
-- The events nest: the simulator calls some events while another one is handled, e.g. the events of the tracks while the server
-- spawns a trainset. So when the server tells the stand-in something (an output), the events written right after the same output
-- in the log file are replayed right there. The answers of the simulator are taken as they were between its calls, see `replayNode()`.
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

---The opcodes of what the server tells the simulator.
local OUTPUT_OPS = {
	[Op.DISPATCH_SIM_EVENT] = true,
	[Op.SEND_VEHICLE_COMMAND] = true,
	[Op.UPDATE_SIM_MEMCELL] = true,
	[Op.SPAWN_TRAINSET] = true,
	[Op.WRITE_SIM_FILE] = true,
	[Op.SEND_VEHICLE_TIMETABLE] = true,
	[Op.SET_SIM_MODEL_TEXTURE] = true,
}

---Creates the stand-in for the module of the simulator. Its answers are set by `session.replay()`.
---@return table
function session.createSimulator()
	local sim = {
		---The handlers of the events, keyed by the event names, as the server has created them.
		handlers = {},
		---The timetable name of each vehicle, keyed by the vehicle name, `false` for none.
		names = {},
		---The name in the scenery of each vehicle which has one, keyed by the vehicle name (see `SessionRecorder:onVehicleSceneryName()`).
		sceneryNames = {},
		---The length and the kind of drive of each vehicle, keyed by the vehicle name (see `SessionRecorder:onVehicleData()`).
		---@type table<string, {length: number?, engineType: string?}>
		vehicleData = {},
		---What stands at each end of each vehicle, keyed by the vehicle name and the end (see `SessionRecorder:onVehicleCoupler()`).
		---@type table<string, table<integer, {other: string?, otherEnd: integer?, couplings: number?}>>
		couplers = {},
		---The cabs of each vehicle, keyed by the vehicle name (see `SessionRecorder:onVehicleCabs()`).
		---@type table<string, {front: boolean, rear: boolean, occupied: integer?}>
		cabs = {},
		---The isolated circuit past each end of each vehicle, keyed by the vehicle name and the end, `false` for none
		---(see `SessionRecorder:onVehicleNextIsolated()`).
		---@type table<string, table<integer, string|false>>
		nextIsolated = {},
		---Whether each vehicle stands, keyed by the vehicle name (see `SessionRecorder:onVehicleStanding()`).
		---@type table<string, boolean>
		standing = {},
		---The length of each isolated circuit, keyed by its name, `false` for none (see `SessionRecorder:onIsolatedLength()`).
		---@type table<string, number|false>
		isolatedLengths = {},
		---The values of each memory cell, keyed by its name.
		memcells = {},
		---The contents of the files the server has read (the project file), keyed by their paths, `false` for a file which could not be read.
		files = {},
		---Whether each event exists, keyed by its name.
		existing = {},
		---Whether each event exists, as the simulator has answered anywhere in the session, keyed by its name: the answer when the replay
		---asks before it has come to the answer written, e.g. as the server asks in another order than in the session. The events
		---of the scenery do not change during the session.
		existingAnywhere = {},
		---The stand-ins for the vehicles, keyed by their names.
		vehicles = {},
		---The lines the server has written to the log of the simulator (`log.txt`). The simulator writes there the lines of the log
		---of the errors too, in their order, unless `logErrors` is unset.
		logLines = {},
		---The lines the server has written to the log of the errors of the simulator (`errors.txt`).
		errorLines = {},
		---Whether the lines of the log of the errors are written to `logLines` too. Before protocol 5.7, the server has not written them
		---as its own lines (`LuaDispatcher -> `), so they are not read from the log of the simulator, see `session.readSimulatorLog()`.
		logErrors = true,
		---The questions the log file has no answer for, which the server has asked.
		unanswered = {},
		---Called when the server tells the simulator something: the opcode of the message which writes it, and for a trainset, its entry.
		---@type fun(op: integer, trainset: string?)
		onOutput = function() end,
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
				if sim.existingAnywhere[name] ~= nil then
					return sim.existingAnywhere[name]
				end
				unanswered("event_exists " .. name)
				return false
			end
			return sim.existing[name]
		end,
		event_dispatch = noop,
		event_dispatch_n = function() sim.onOutput(Op.DISPATCH_SIM_EVENT) end,
		train_getname = function(vehicle)
			local name = sim.names[tostring(vehicle)]
			if name == nil then
				unanswered("train_getname " .. tostring(vehicle))
			end
			return name or nil
		end,
		-- A name not written is no answer: the simulator of the session has not given it, or has no `dynobj_getname`.
		dynobj_getname = function(vehicle) return sim.sceneryNames[tostring(vehicle)] end,
		memcell_read_n = function(name)
			if not sim.memcells[name] then
				unanswered("memcell_read_n " .. name)
				return {}
			end
			return sim.memcells[name]
		end,
		dynobj_putvalues = function() sim.onOutput(Op.SEND_VEHICLE_COMMAND) end,
		spawn_trainset = function(trainset) sim.onOutput(Op.SPAWN_TRAINSET, trainset) end,
		memcell_update_n = function() sim.onOutput(Op.UPDATE_SIM_MEMCELL) end,
		writelog = function(text) table.insert(sim.logLines, text) end,
		writeerrorlog = function(text)
			table.insert(sim.errorLines, text)
			if sim.logErrors then
				table.insert(sim.logLines, text)
			end
		end,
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
	---Makes the stand-in tell the couplers, the lengths and the kinds of drive of the vehicles, as a simulator with `dynobj_getcoupler`
	---and the rest does (see `API:canReadConsists()`), from what has been set in `vehicleData` and `couplers`. Only for a session of such
	---a simulator: the server guesses the consists otherwise.
	function sim.tellConsists()
		sim.module.dynobj_getlength = function(vehicle) return (sim.vehicleData[tostring(vehicle)] or {}).length end
		sim.module.dynobj_getenginetype = function(vehicle) return (sim.vehicleData[tostring(vehicle)] or {}).engineType end
		sim.module.dynobj_getcoupler = function(vehicle, vehicleEnd)
			local entry = sim.couplers[tostring(vehicle)] and sim.couplers[tostring(vehicle)][vehicleEnd]
			if not entry then
				unanswered(string.format("dynobj_getcoupler %s %d", tostring(vehicle), vehicleEnd))
				return nil
			end
			if not entry.other then
				return nil
			end
			return sim.getVehicle(entry.other), entry.otherEnd, entry.couplings
		end
	end
	---Makes the stand-in tell the cabs of the vehicles, as a simulator with `dynobj_getcabs` does (see `API:canReadCabs()`),
	---from what has been set in `cabs`; a vehicle not set there has none. Only for a session of such a simulator.
	function sim.tellCabs()
		sim.module.dynobj_getcabs = function(vehicle)
			local entry = sim.cabs[tostring(vehicle)] or {}
			return entry.front == true, entry.rear == true, entry.occupied
		end
	end
	---Makes the stand-in tell the isolated circuits past the ends of the vehicles, as a simulator with `dynobj_getnextisolated` does
	---(see `API:canReadIsolated()`), from what has been set in `nextIsolated`. Only for a session of such a simulator.
	function sim.tellIsolated()
		sim.module.dynobj_getnextisolated = function(vehicle, vehicleEnd)
			local ends = sim.nextIsolated[tostring(vehicle)]
			if not ends or ends[vehicleEnd] == nil then
				unanswered(string.format("dynobj_getnextisolated %s %d", tostring(vehicle), vehicleEnd))
				return nil
			end
			return ends[vehicleEnd] or nil
		end
	end
	---Makes the stand-in tell the speeds of the vehicles, as a simulator with `dynobj_getvelocity` does (see `API:canReadVelocity()`),
	---from what has been set in `standing`: `0` for a vehicle which stands, `1` otherwise. Only for a session of such a simulator.
	function sim.tellVelocity()
		sim.module.dynobj_getvelocity = function(vehicle)
			local standing = sim.standing[tostring(vehicle)]
			if standing == nil then
				unanswered(string.format("dynobj_getvelocity %s", tostring(vehicle)))
				return nil
			end
			return standing and 0 or 1
		end
	end
	---Makes the stand-in tell the lengths of the isolated circuits, as a simulator with `isolated_getlength` does
	---(see `API:canReadTrackLength()`), from what has been set in `isolatedLengths`. Only for a session of such a simulator.
	function sim.tellTrackLengths()
		sim.module.isolated_getlength = function(name)
			local length = sim.isolatedLengths[name]
			if length == nil then
				unanswered(string.format("isolated_getlength %s", name))
				return nil
			end
			return length or nil
		end
	end
	---Makes the stand-in take the timetables as text, as a simulator with `dynobj_settimetable` does (see `API:canSetTimetableText()`).
	---Only for a session of such a simulator: the server gives the timetables otherwise without it.
	function sim.takeTimetableText()
		sim.module.dynobj_settimetable = function()
			sim.onOutput(Op.SEND_VEHICLE_TIMETABLE)
			return true
		end
	end
	---Makes the stand-in put textures on models, as a simulator with `model_settexture_n` does (see `API:canSetModelTexture()`).
	---Only for a session of such a simulator.
	function sim.setModelTextures()
		sim.module.model_settexture_n = function() sim.onOutput(Op.SET_SIM_MODEL_TEXTURE) end
	end
	return sim
end

---An event written in a log file, with what happened while it was handled: the messages written then (`message`) and the events
---called then (`node`), in their order. The root is the start of the server, followed by the code of the scenery going on after it.
---`index` is the number of the event in the order of the file, `tick` and `time` are the tick and the time when it started,
---`sceneryFrom` (only the root) is the item from which the code of the scenery runs, and `cut` is set if the log file ends
---while the event is handled: the server saves the file while it handles an event, so the rest of the last one is never saved.
---@alias SessionItem {message: DslMessage?, node: SessionNode?}
---A node of the callbacks of the code of the scenery (`callback`) has the callback name as its `event`.
---@alias SessionNode {kind: "root"|"event"|"scenery"|"callback", event: string?, vehicle: string?, index: integer, tick: integer, time: integer?, items: SessionItem[], parent: SessionNode?, sceneryFrom: integer?, cut: boolean?}

---Builds the tree of the events of the given messages. Before protocol 5.5, the end of an event is not written,
---so each event is taken to end where the next one starts, and the events nested in it are taken for the ones after it.
---@param messages DslMessage[] The messages.
---@param nested boolean Whether the ends of the events are written (protocol 5.5 or newer).
---@return SessionNode, SessionNode[] # The root, and all the events in the order of the file.
function session.buildTree(messages, nested)
	local root = {kind = "root", index = 0, tick = 0, items = {}}
	local events = {}
	local current = root
	local tick, time = 0, nil
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_EVENT then
			if not nested and current ~= root then
				current = current.parent
			end
			local node = {kind = message[3] == 1 and "scenery" or "event", event = message[1], vehicle = message[2], index = #events + 1,
				tick = tick, time = time, items = {{message = message}}, parent = current}
			table.insert(current.items, {node = node})
			table.insert(events, node)
			current = node
		elseif message.op == Op.SCENERY_CALLBACK then
			local node = {kind = "callback", event = message[1], index = #events + 1, tick = tick, time = time, items = {{message = message}}, parent = current}
			table.insert(current.items, {node = node})
			table.insert(events, node)
			current = node
		elseif message.op == Op.SIM_EVENT_END or message.op == Op.SCENERY_CALLBACK_END then
			-- The replay of a session of an older protocol writes the ends, which its log file has not got: they are left out of both.
			if nested then
				table.insert(current.items, {message = message})
				current = current.parent or root
			end
		else
			table.insert(current.items, {message = message})
			if message.op == Op.SCENERY_SCRIPT_RESUMED and current == root then
				root.sceneryFrom = #root.items
			elseif message.op == Op.NEXT_TICK then
				tick = tick + 1
			elseif message.op == Op.SET_SIM_TIME then
				time = message[1]
			end
		end
	end
	if nested then
		while current ~= root do
			current.cut = true
			current = current.parent or root
		end
	end
	return root, events
end

---Returns the event names from the root to the given event, e.g. `spawn_test > rem_it8:dec`, or `s_Rem > callback station_Rem`.
---@param node SessionNode The event.
---@return string
function session.getPath(node)
	local names = {}
	while node and node.kind ~= "root" do
		table.insert(names, 1, node.kind == "callback" and "callback " .. node.event or node.event)
		node = node.parent
	end
	return table.concat(names, " > ")
end

---Returns the lines of the messages of the given event which are compared: its own messages, not the ones of the events nested in it,
---and not the registrations of the objects, as the objects are named in the other messages, and the numbers they get depend on everything before.
---A file written for the simulator takes a line for its path and then one for each of its lines, so that a difference shows where it is.
---Nothing is compared for an event or the callbacks of the scenery, nor for the code of the scenery after the start of the server.
---@param node SessionNode The event.
---@param skipped table<integer, true>? The opcodes of the messages which are not compared, e.g. the ones the log file is too old to have.
---@return string[]
local function getComparedLines(node, skipped)
	local lines = {}
	if node.kind == "scenery" or node.kind == "callback" then
		return lines
	end
	for i, item in ipairs(node.items) do
		if node.sceneryFrom and i > node.sceneryFrom then
			break
		end
		local message = item.message
		if message and not dsl.isInit(message.op) and not (skipped and skipped[message.op]) then
			if message.op == Op.WRITE_SIM_FILE then
				table.insert(lines, string.format("%s %q", dsl.OP_NAMES[message.op], message[1]))
				for line in (message[2] .. "\n"):gmatch("(.-)\r?\n") do
					table.insert(lines, "  | " .. line)
				end
			else
				table.insert(lines, dsl.render(message))
			end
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

---A difference between the session and its replay: the event of the session, the tick and the time it started at, the names of the events
---it is nested in (see `session.getPath()`), and the differing lines (see `session.diff()`).
---@alias SessionDifference {node: SessionNode, path: string, lines: string[]}

---The result of a replay: the differences, the number of events, the events the server has no handler for, the questions the log file
---has no answer for, the errors, the places where the replay has gone another way than the session, the lines the server has written
---to the log, and the messages the replay has written.
---`cut` is set if the log file ends while an event is handled, see `SessionNode.cut`.
---@alias SessionResult {differences: SessionDifference[], events: integer, missingHandlers: string[], unanswered: string[], errors: string[], divergences: string[], logLines: string[], errorLines: string[], output: DslMessage[], cut: boolean}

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
	_Com.send = function(_, text) table.insert(output, text) end
	-- The files the server writes for the simulator (the command file, the timetables) are not written, as the server does not read them back.
	_Utils.saveFile = function() end
	local writeSimFile = _API.writeSimFile
	_API.writeSimFile = function(self, path, contents)
		writeSimFile(self, path, contents)
		sim.onOutput(Op.WRITE_SIM_FILE)
	end
	local commands = {}
	-- Called on each read, also without new commands, as commands of the last read may wait (see `Communication:doCommands()`).
	_Com.readCommands = function()
		local text = #commands > 0 and table.concat(commands, "\n") or nil
		_Utils.emptyTable(commands)
		_Com:doCommands(text)
	end
	return output, commands
end
---@diagnostic enable: duplicate-set-field

---Replays the given session. Must be called once in a fresh process, as the server lives in the global variables.
---Run from the root of the repository.
---@param projectPath string? The path to the project file the session has been played with. Needed only before protocol 5.6:
---since then, the log file holds the project file each time the server has loaded it.
---@param messages DslMessage[] The messages of the log file of the session.
---@param scenario string The name of the scenario, as in the name of the log file.
---@param version integer[] The version of the protocol of the log file.
---@param noWakes boolean? Whether the dispatchers tick only regularly, as they did in the sessions before 2026-12-26, see `Dispatcher:wake()`.
---@return SessionResult
function session.replay(projectPath, messages, scenario, version, noWakes)
	local sim = session.createSimulator()
	-- The commands come from the log file.
	local output, pending = loadServer(sim)
	require("lua.Dispatcher.Dispatcher").WAKES = not noWakes
	-- So does the project file, if it is written there.
	local loadFile = _Utils.loadFile
	---@diagnostic disable-next-line: duplicate-set-field
	_Utils.loadFile = function(path)
		if sim.files[path] ~= nil then
			return sim.files[path] or nil
		end
		return loadFile(path)
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_PROJECT_FILE then
			projectPath = message[1]
			break
		end
	end
	assert(projectPath, "The log file does not hold the project file (it is older than protocol 5.6), so its path must be given")
	-- The simulator of the session has taken the timetables as text if any is written so, and has told the couplers if any is written.
	for i, message in ipairs(messages) do
		if message.op == Op.SEND_VEHICLE_TIMETABLE then
			sim.takeTimetableText()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SET_SIM_MODEL_TEXTURE then
			sim.setModelTextures()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_VEHICLE_COUPLER or message.op == Op.SIM_VEHICLE_DATA then
			sim.tellConsists()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_VEHICLE_CABS then
			sim.tellCabs()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_VEHICLE_STANDING then
			sim.tellVelocity()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_VEHICLE_NEXT_ISOLATED then
			sim.tellIsolated()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_ISOLATED_LENGTH then
			sim.tellTrackLengths()
			break
		end
	end
	for i, message in ipairs(messages) do
		if message.op == Op.SIM_EVENT_EXISTS and sim.existingAnywhere[message[1]] == nil then
			sim.existingAnywhere[message[1]] = message[2] == 1
		end
	end
	local Random = require("lua.core.Random")
	for i, message in ipairs(messages) do
		if message.op == Op.SET_RANDOM_SEED then
			_Random = Random(tonumber(message[1]) or 0)
			break
		end
	end
	local nested = not Protocol.isOlderThan(version, 5, 5)
	-- Before protocol 5.7, the files written for the simulator are not written to the log file, nor are the lines of the log of the errors
	-- written as the lines of the server.
	local skipped = nil
	if Protocol.isOlderThan(version, 5, 7) then
		skipped = {[Op.WRITE_SIM_FILE] = true}
		sim.logErrors = false
	end
	local root, events = session.buildTree(messages, nested)
	local result = {differences = {}, missingHandlers = {}, errors = {}, divergences = {}}

	local function try(what, fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			table.insert(result.errors, what .. ": " .. tostring(err))
		end
	end
	---Sets the answers of the simulator written in the given event from the given item until the next nested event, or until the next
	---output of the server: the simulator stands between its calls, so these answers were true already from that item on, but what the server
	---tells it may change them, e.g. a driver takes a timetable at once, and its vehicle answers with the new name from then on.
	---The answers after an output are set when the replay comes to it, see `sim.onOutput`.
	local function applyAnswers(node, from)
		for i = from, #node.items do
			local message = node.items[i].message
			if not message or OUTPUT_OPS[message.op] then
				return
			elseif message.op == Op.SIM_VEHICLE_NAME and message[1] then
				sim.names[message[1]] = Protocol.decodeOptionalText(message[2]) or false
			elseif message.op == Op.SIM_VEHICLE_SCENERY_NAME and message[1] then
				sim.sceneryNames[message[1]] = message[2]
			elseif message.op == Op.SIM_VEHICLE_DATA and message[1] then
				sim.vehicleData[message[1]] = {length = Protocol.decodeOptionalNumber(message[2]), engineType = Protocol.decodeOptionalText(message[3])}
			elseif message.op == Op.SIM_VEHICLE_COUPLER and message[1] then
				sim.couplers[message[1]] = sim.couplers[message[1]] or {}
				sim.couplers[message[1]][message[2]] = {other = message[3], otherEnd = message[4], couplings = Protocol.decodeOptionalNumber(message[5])}
			elseif message.op == Op.SIM_VEHICLE_CABS and message[1] then
				sim.cabs[message[1]] = {front = message[2] % 2 == 1, rear = message[2] >= 2, occupied = message[3] > 0 and message[3] - 1 or nil}
			elseif message.op == Op.SIM_VEHICLE_STANDING and message[1] then
				sim.standing[message[1]] = message[2] == 1
			elseif message.op == Op.SIM_VEHICLE_NEXT_ISOLATED and message[1] then
				sim.nextIsolated[message[1]] = sim.nextIsolated[message[1]] or {}
				sim.nextIsolated[message[1]][message[2]] = Protocol.decodeOptionalText(message[3]) or false
			elseif message.op == Op.SIM_ISOLATED_LENGTH then
				sim.isolatedLengths[message[1]] = Protocol.decodeOptionalNumber(message[2]) or false
			elseif message.op == Op.SIM_MEMCELL_VALUE then
				sim.memcells[message[1]] = {str = Protocol.decodeOptionalText(message[2]), num1 = Protocol.decodeOptionalNumber(message[3]), num2 = Protocol.decodeOptionalNumber(message[4])}
			elseif message.op == Op.SIM_EVENT_EXISTS then
				sim.existing[message[1]] = message[2] == 1
			elseif message.op == Op.SIM_PROJECT_FILE then
				sim.files[message[1]] = Protocol.decodeOptionalText(message[2]) or false
			end
		end
	end

	---The event being replayed and the item of it reached so far, by the outputs the server has sent.
	---@type SessionNode?
	local current = nil
	local cursor = 1
	local replayNode
	---Replays the nested event of the current event at the given item, and the answers written after it.
	local function replayNested(i)
		local node = assert(current, "No event is being replayed")
		local saved = cursor
		replayNode(node.items[i].node)
		current, cursor = node, math.max(saved, i + 1)
		applyAnswers(node, i + 1)
	end
	-- An output of the server: the events which the simulator called right after it in the session are replayed now.
	sim.onOutput = function(op)
		local node = current
		if not node then
			return
		end
		local at = nil
		for i = cursor, #node.items do
			local message = node.items[i].message
			if message and message.op == op then
				at = i
				break
			end
		end
		if not at then
			return
		end
		for i = cursor, at - 1 do
			if node.items[i].node then
				table.insert(result.divergences, string.format("Event %d (%s) replayed late, as the server has not sent what came before it", node.items[i].node.index, session.getPath(node.items[i].node)))
				replayNested(i)
			end
		end
		cursor = at + 1
		applyAnswers(node, cursor)
		-- The registrations of the event and of its vehicle are written right before the event.
		-- The callbacks of the scenery are replayed where the server calls them, see `_RunSceneryCallbacks` below.
		while node.items[cursor] and ((node.items[cursor].node and node.items[cursor].node.kind ~= "callback") or (node.items[cursor].message and dsl.isInit(node.items[cursor].message.op))) do
			if node.items[cursor].node then
				replayNested(cursor)
			else
				cursor = cursor + 1
			end
		end
	end
	---Replays the items of the given event from the given one on in their order, as for the code of the scenery, which does not run here:
	---the commands it has given the server are executed, the events nested in it are replayed.
	local function replayItems(node, from)
		current, cursor = node, from
		while node.items[cursor] do
			local item = node.items[cursor]
			if item.node then
				replayNested(cursor)
			else
				if item.message.op == Op.CLIENT_COMMAND then
					try("command " .. item.message[1], _Com.doCommand, _Com, item.message[1])
				end
				applyAnswers(node, cursor)
				cursor = cursor + 1
			end
		end
	end
	---Replays the given event of the session, with the events nested in it.
	function replayNode(node)
		applyAnswers(node, 1)
		if node.kind == "callback" then
			_Recorder:runAsScenery(node.event, replayItems, node, 2)
			return
		end
		if node.kind == "scenery" then
			_Com:recordSimEvent(node.event, sim.getVehicle(node.vehicle), true)
			replayItems(node, 2)
			_Com:recordSimEventEnd()
			return
		end
		local handler = sim.handlers[node.event]
		if not handler then
			if not result.missingHandlers[node.event] then
				result.missingHandlers[node.event] = true
				table.insert(result.missingHandlers, node.event)
			end
			_Com:recordSimEvent(node.event, sim.getVehicle(node.vehicle), false)
			replayItems(node, 2)
			_Com:recordSimEventEnd()
			return
		end
		_Utils.emptyTable(pending)
		for i, item in ipairs(node.items) do
			if item.message and item.message.op == Op.CLIENT_COMMAND then
				table.insert(pending, item.message[1])
			end
		end
		current, cursor = node, 2
		try("event " .. node.event, handler, {name = node.event}, sim.getVehicle(node.vehicle))
		current = node
		-- The events the replayed handler has not come to.
		local missed = cursor
		for i = missed, #node.items do
			if node.items[i].node then
				table.insert(result.divergences, string.format("Event %d (%s) replayed after its parent, as the server has not sent what came before it", node.items[i].node.index, session.getPath(node.items[i].node)))
				replayNested(i)
			end
		end
		_Utils.emptyTable(pending)
	end

	-- The callbacks of the code of the scenery, which does not run here: where the server has called them in the session,
	-- what they have done is replayed.
	_RunSceneryCallbacks = function(name)
		local node = current
		if not node then
			return
		end
		for i = cursor, #node.items do
			local item = node.items[i]
			if item.node then
				if item.node.kind == "callback" and item.node.event == name then
					replayNested(i)
				end
				return
			elseif OUTPUT_OPS[item.message.op] then
				-- Something the server has told the simulator after the callbacks in the session: they have not run here.
				return
			end
		end
	end

	-- The start of the server, and then the code of the scenery.
	applyAnswers(root, 1)
	current, cursor = root, 1
	try("start", _TryInit, scenario, projectPath)
	local sceneryFrom = root.sceneryFrom or #root.items + 1
	for i = cursor, sceneryFrom - 1 do
		if root.items[i].node then
			table.insert(result.divergences, string.format("Event %d (%s) replayed after the start of the server", root.items[i].node.index, session.getPath(root.items[i].node)))
			replayNested(i)
		end
	end
	replayItems(root, sceneryFrom + 1)

	-- Compare the events of the session and of the replay, one by one, also the nested ones.
	local replayed = dsl.parse(table.concat(output), "the replay")
	local replayedRoot = session.buildTree(replayed, nested)
	local function compare(a, b)
		local linesA, linesB = getComparedLines(a), b and getComparedLines(b, skipped) or {}
		if a.cut then
			-- The log file ends here: what the replay has written after that is not compared.
			for i = #linesB, #linesA + 1, -1 do
				linesB[i] = nil
			end
		end
		local same = #linesA == #linesB
		for i = 1, #linesA do
			same = same and linesA[i] == linesB[i]
		end
		if not same then
			table.insert(result.differences, {node = a, path = session.getPath(a), lines = session.diff(linesA, linesB)})
		end
		local childrenB = {}
		for i, item in ipairs(b and b.items or {}) do
			if item.node then
				table.insert(childrenB, item.node)
			end
		end
		local n = 0
		for i, item in ipairs(a.items) do
			if item.node then
				n = n + 1
				compare(item.node, childrenB[n])
			end
		end
		if n ~= #childrenB and not (a.cut and n < #childrenB) then
			table.insert(result.errors, string.format("%s has %d nested events in the session, %d in the replay", a.kind == "root" and "The start of the server" or ("Event " .. a.index), n, #childrenB))
		end
	end
	compare(root, replayedRoot)
	result.events = #events
	-- The events open when the log file ends are the last one and the ones it is nested in.
	result.cut = false
	for i, node in ipairs(events) do
		result.cut = result.cut or node.cut == true
	end
	result.unanswered = sim.unanswered
	result.logLines = sim.logLines
	result.errorLines = sim.errorLines
	result.output = replayed
	return result
end

---Starts the server with a stand-in simulator which a script drives, to record a session without the simulator, e.g. for a test
---of the replay. Must be called once in a fresh process, as the server lives in the global variables. Run from the root of the repository.
---Every event exists, and a vehicle has no timetable until the script gives it one.
---@param projectPath string The path to the project file.
---@param scenario string The name of the scenario.
---@param seed integer The random seed.
---@return table # `sim` (see `session.createSimulator()`), `fire(event, vehicle)`, `setTime(h, m)`, `setName(vehicle, name)`, `setSceneryName(vehicle, name)`,
---`command(text)` (read by the server on the next `tick_com` event), `tick()` (the events of one second), `getLog()` (the bytes written),
---and `onSpawn(trainset)`, which the script can set: called when the server spawns a trainset, e.g. to fire the events of its tracks
---right there, as the simulator does.
function session.startLive(projectPath, scenario, seed)
	local sim = session.createSimulator()
	sim.module.event_exists = function(name) return true end
	sim.module.train_getname = function(vehicle) return sim.names[tostring(vehicle)] or nil end
	local output, pending = loadServer(sim)
	_Random = require("lua.core.Random")(seed)
	local live = {sim = sim}
	sim.onOutput = function(op, trainset)
		if op == Op.SPAWN_TRAINSET and live.onSpawn then
			live.onSpawn(trainset)
		end
	end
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
	function live.setSceneryName(vehicle, name)
		sim.sceneryNames[vehicle] = name
	end
	---Couples the given vehicles: the given end of the first one to the given end of the second one, with the given couplings
	---(`0` for vehicles which only touch), or uncouples the end of the first one if no second vehicle is given.
	function live.couple(vehicle, vehicleEnd, other, otherEnd, couplings)
		local old = sim.couplers[vehicle] and sim.couplers[vehicle][vehicleEnd]
		if old and old.other then
			sim.couplers[old.other][old.otherEnd] = {}
		end
		sim.couplers[vehicle] = sim.couplers[vehicle] or {}
		sim.couplers[vehicle][vehicleEnd] = other and {other = other, otherEnd = otherEnd, couplings = couplings} or {}
		if other then
			sim.couplers[other] = sim.couplers[other] or {}
			sim.couplers[other][otherEnd] = {other = vehicle, otherEnd = vehicleEnd, couplings = couplings}
		end
	end
	function live.setVehicleData(vehicle, length, engineType)
		sim.vehicleData[vehicle] = {length = length, engineType = engineType}
	end
	function live.setCabs(vehicle, front, rear, occupied)
		sim.cabs[vehicle] = {front = front, rear = rear, occupied = occupied}
	end
	function live.setNextIsolated(vehicle, vehicleEnd, name)
		sim.nextIsolated[vehicle] = sim.nextIsolated[vehicle] or {}
		sim.nextIsolated[vehicle][vehicleEnd] = name or false
	end
	function live.setTrackLength(name, length)
		sim.isolatedLengths[name] = length or false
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
---Returns the index of the first line which differs, or `nil` if none does, the number of lines compared, and the number of lines
---of the session at its end which are not compared.
---The lines which differ for a reason other than the behavior of the server (see `VOLATILE_LOG_LINES`) are compared only up to that text.
---If the log file of the session ends while an event is handled, the log of the simulator goes on after it: the server saves the log file
---while it handles an event, and the simulator writes its log at once. The lines after the end of the replay are not compared then.
---@param session_ string[] The lines of the session.
---@param replay string[] The lines of the replay.
---@param cut boolean? Whether the log file of the session ends while an event is handled (see `SessionResult.cut`).
---@return integer?, integer, integer
function session.compareLogs(session_, replay, cut)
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
	if cut and #session_ > #replay then
		n = #replay
	end
	for i = 1, n do
		if normalize(session_[i]) ~= normalize(replay[i]) then
			return i, n, 0
		end
	end
	return nil, n, #session_ - n
end

return session
