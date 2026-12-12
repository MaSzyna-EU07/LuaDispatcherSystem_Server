local Class = require("lua.core.class")
local json = require("lua.core.json")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Protocol = require("lua.core.Protocol")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local LogFileWriter = require("lua.Communication.LogFileWriter")
local CommandFileReader = require("lua.Communication.CommandFileReader")

---The communication with the client: the log file of the session, which the client reads (see `Protocol`), with the outputs of the server
---and the inputs and the outputs of the simulator, and the commands of the client, read from the command file.
---@class Communication : Class
---@overload fun(): Communication
local Communication = Class:derive("Communication")

---The IDs of the objects of one kind in the log file, keyed by their names, e.g. `ids.tracks.sta1_iz2.id`.
---@alias ComIDTable table<string, {id: integer}>

---@alias CommandParameterType "string"|"number"|"integer"|"speed"|"next"|"switchState"|"pathMode"|"blockadeDirection"|"enum"|"json"|"track"|"switch"|"semaphore"|"schematic"|"blockade"

---Describes a single command parameter.
--- - `name` is used in error messages and in the command usage.
--- - If `optional` is set, the parameter can be omitted and `default` is used instead. Optional parameters must come after the required ones.
--- - If `greedy` is set, the parameter takes the rest of the command, spaces included. Only the last parameter can be greedy.
--- - `values` maps the accepted raw values to the parsed ones. Used only by the `"enum"` type.
---@alias CommandParameterManifest {name: string, type: CommandParameterType, optional: boolean?, default: any?, greedy: boolean?, values: table<string, any>?}

---Describes a single command. `execute` is called with the communication object and the parsed parameters, in order.
---@alias CommandManifest {description: string, parameters: CommandParameterManifest[], execute: fun(com: Communication, ...)}

---Sets the route asked for by hand, or tells the client what keeps it from being set (see `Schematic:reportRouteProblems()`).
---If no route is free, the best one, as if no track was occupied or reserved, tells what is in the way; if there is none either,
---no route leads there in the given mode. Called by the commands, which are in this file.
---@package
---@param schematic Schematic The schematic of the route.
---@param from string What the route starts from, e.g. the track or the semaphore, for the client.
---@param to string What the route leads to, e.g. the track ID, for the client.
---@param mode PathMode Whether it is a train or a shunting route.
---@param find fun(ignoreOccupied: boolean): Route? Finds the route.
function Communication:setRouteByHand(schematic, from, to, mode, find)
	local route = find(false)
	if route then
		schematic:setRoute(route, to)
		return
	end
	local best = find(true)
	if best then
		schematic:reportRouteProblems(best:getStartSemaphore() or from, to, best:getProblems())
		return
	end
	local message = Message(mode == PathMode.SHUNT and "route.noShuntRoute" or "route.noTrainRoute", {from = from, to = to})
	self:notify(message, NotificationColor.RED, Severity.INFO)
end

---All commands which can be sent to the server, keyed by the command name.
---A command is a single line, with the name and the parameters separated by spaces.
---@type table<string, CommandManifest>
local COM_COMMANDS = {
	s = {
		description = "Sets a semaphore. Speed `1` means Vmax. If `next` is a semaphore ID, it should be prefixed with a `:` character, like `s MMz_A 1 :MMz_X`.",
		parameters = {
			{name = "semaphore", type = "semaphore"},
			{name = "speed", type = "speed"},
			{name = "next", type = "next", optional = true},
			{name = "w24", type = "enum", values = {w24 = true}, optional = true, default = false}
		},
		---@param semaphore Semaphore The semaphore to be set.
		---@param speed number The speed to be displayed.
		---@param next Semaphore|number? The next semaphore or the speed on it. If not specified, the semaphore's default is used.
		---@param w24 boolean Whether the W24 sign should be displayed.
		execute = function(com, semaphore, speed, next, w24)
			semaphore:setW24(w24)
			semaphore:setSpeed(speed, next)
		end
	},
	su = {
		description = "Stops a semaphore and unreserves all tracks it has claimed.",
		parameters = {
			{name = "semaphore", type = "semaphore"}
		},
		---@param semaphore Semaphore The semaphore to be stopped.
		execute = function(com, semaphore)
			semaphore:stop()
			semaphore:unreserveAllTracks()
		end
	},
	j = {
		description = "Sets a switch.",
		parameters = {
			{name = "switch", type = "switch"},
			{name = "+|-", type = "switchState"}
		},
		---@param switch Switch The switch to be set.
		---@param state boolean `true` for `+`, `false` for `-`.
		execute = function(com, switch, state)
			local success = switch:setState(state)
			if not success then
				com:notify(Message("command.switchForced", {switch = switch.id}), NotificationColor.ORANGE)
			end
		end
	},
	ju = {
		description = "Unforces a switch.",
		parameters = {
			{name = "switch", type = "switch"}
		},
		---@param switch Switch The switch to be unforced.
		execute = function(com, switch)
			switch:setForced(false)
		end
	},
	t = {
		description = "Sets a track state.",
		parameters = {
			{name = "track", type = "track"},
			-- The values are names of the `Track` methods to be called.
			{name = "free|busy|res", type = "enum", values = {free = "free", busy = "busy", res = "reserve"}}
		},
		---@param track Track The track to be set.
		---@param method "free"|"busy"|"reserve" The name of the `Track` method to be called.
		execute = function(com, track, method)
			track[method](track)
		end
	},
	tr = {
		description = "Reserves a track, optionally for a semaphore.",
		parameters = {
			{name = "track", type = "track"},
			{name = "semaphore", type = "semaphore", optional = true}
		},
		---@param track Track The track to be reserved.
		---@param semaphore Semaphore? The semaphore the track should be reserved for, if any.
		execute = function(com, track, semaphore)
			track:reserve(semaphore)
		end
	},
	tc = {
		description = "Sends a command to the driver of the train on a track, if it is the only train with a driver there.",
		parameters = {
			{name = "track", type = "track"},
			{name = "str", type = "string"},
			{name = "num1", type = "number", optional = true, default = 0},
			{name = "num2", type = "number", optional = true, default = 0}
		},
		---@param track Track The track the train is on.
		---@param str string The command string.
		---@param num1 number The first number.
		---@param num2 number The second number.
		execute = function(com, track, str, num1, num2)
			local sent, problem = track:sendCommand(str, num1, num2)
			if not sent then
				com:notify(Message("command.notSent", {command = str, problem = problem}), NotificationColor.RED)
			end
		end
	},
	ob = {
		description = "Runs the locomotive of the train standing on a track around its train, to its other end.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is standing on.
		execute = function(com, track)
			_Obj:startRunAround(track)
		end
	},
	obx = {
		description = "Stops the run-around of the train standing on a track. The routes set for it stay.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train has been standing on.
		execute = function(com, track)
			_Obj:stopRunAround(track)
		end
	},
	b = {
		description = "Switches the blockade direction: `p` - forward, `n` - backward, `x` - off.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "p|n|x", type = "blockadeDirection", optional = true, default = BlockadeDirection.OFF}
		},
		---@param blockade Blockade The blockade to be switched.
		---@param direction BlockadeDirection The new direction.
		execute = function(com, blockade, direction)
			blockade:setDirection(direction)
		end
	},
	bca = {
		description = "Admits a train onto the closed track of a blockade (`1`), e.g. a work train, so that it is let onto it, or takes the admission back (`0`). The admission ends when the train has left the track.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "train", type = "string"},
			{name = "1|0", type = "enum", values = {["1"] = true, ["0"] = false}, optional = true, default = true},
		},
		---@param blockade Blockade The blockade whose closed track the train is admitted onto.
		---@param timetableID string The timetable ID of the train.
		---@param admitted boolean Whether to admit the train.
		execute = function(com, blockade, timetableID, admitted)
			_Obj:setBlockadeAdmitted(blockade, timetableID, admitted)
		end
	},
	bc = {
		description = "Closes the track of a blockade (`1`), so that no train is let onto it and the trains take the other track, or opens it (`0`). Only an empty track can be closed.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "1|0", type = "enum", values = {["1"] = true, ["0"] = false}, optional = true, default = true},
		},
		---@param blockade Blockade The blockade whose track is to be closed or opened.
		---@param closed boolean Whether to close the track.
		execute = function(com, blockade, closed)
			_Obj:setBlockadeClosed(blockade, closed)
		end
	},
	p = {
		description = "Pathfinds and dispatches a route between two tracks: `t` - train, `s` - shunting.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "track1", type = "string"},
			{name = "track2", type = "string"},
			{name = "t|s", type = "pathMode", optional = true, default = PathMode.TRAIN}
		},
		---@param schematic Schematic The schematic to pathfind on.
		---@param track1 string The ID of the track to pathfind from.
		---@param track2 string The ID of the track to pathfind to.
		---@param mode PathMode Whether to display a train or a shunting signal.
		execute = function(com, schematic, track1, track2, mode)
			com:setRouteByHand(schematic, track1, track2, mode, function(ignoreOccupied)
				return schematic:pathfind(track1, track2, mode, ignoreOccupied)
			end)
		end
	},
	pm = {
		description = "Pathfinds and dispatches a route between two tiles given by their coordinates: `t` - train, `s` - shunting.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "x1", type = "integer"},
			{name = "y1", type = "integer"},
			{name = "x2", type = "integer"},
			{name = "y2", type = "integer"},
			{name = "t|s", type = "pathMode", optional = true, default = PathMode.TRAIN}
		},
		---@param schematic Schematic The schematic to pathfind on.
		---@param x1 integer The X coordinate of the tile to pathfind from. Must be a semaphore tile.
		---@param y1 integer The Y coordinate of the tile to pathfind from.
		---@param x2 integer The X coordinate of the tile to pathfind to.
		---@param y2 integer The Y coordinate of the tile to pathfind to.
		---@param mode PathMode Whether to display a train or a shunting signal.
		execute = function(com, schematic, x1, y1, x2, y2, mode)
			local tile1, tile2 = schematic:assertGetTile(x1, y1), schematic:assertGetTile(x2, y2)
			com:setRouteByHand(schematic, tile1.semaphoreID or tile1:getLocation(), tile2.trackID or tile2:getLocation(), mode, function(ignoreOccupied)
				return schematic:pathfindTiles(tile1, tile2, mode, ignoreOccupied)
			end)
		end
	},
	r = {
		description = "Reloads all schematics, or only the specified one.",
		parameters = {
			-- Not a `schematic`, because a new schematic which does not exist yet can be loaded too.
			{name = "schematic", type = "string", optional = true}
		},
		---@param schematicID string? The shortcut of the schematic to be (re)loaded. If not specified, all schematics are reloaded.
		execute = function(com, schematicID)
			_LoadSchematics(schematicID)
		end
	},
	e = {
		description = "Dispatches an event.",
		parameters = {
			{name = "event", type = "string"}
		},
		---@param event string The name of the event to be dispatched.
		execute = function(com, event)
			_API:eventDispatch(event)
		end
	},
	st = {
		description = "Spawns a trainset. Right after `spe`, the trainset is the one of the train coming in, put on the tracks at its time instead.",
		parameters = {
			{name = "trainset", type = "string", greedy = true}
		},
		---@param trainset string The trainset entry to be parsed and spawned.
		execute = function(com, trainset)
			if com.entryRejected then
				com.entryRejected = false
				_Log.write("[COMMUNICATION] The trainset of the entry not planned is not spawned", Severity.INFO)
				return
			end
			if _Obj.entrySchedule:getPending() then
				local entry, problem = _Obj.entrySchedule:setTrainset(trainset)
				if not entry then
					_Obj.entrySchedule:dropPending()
					com:notify(Message("entry.notPlanned", {problem = problem}), NotificationColor.RED)
					return
				end
				local message = Message("entry.planned", {train = entry.timetableID, exit = entry.exitID, schematic = entry.schematic.shortcut, time = entry.time:str()})
				com:notify(message, NotificationColor.GREEN)
				return
			end
			local placed = _API:spawnTrainset(trainset)
			com.spawnPending = not placed
		end
	},
	spe = {
		description = "Plans a train coming into the scenery through an end of it: the server puts it on the tracks behind that end at its time and gives it the timetable, in stringified JSON as for `ttd`. The trainset of the train must come right after, as for `st`.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "end", type = "string"},
			{name = "number", type = "string"},
			{name = "time", type = "string"},
			{name = "data", type = "json", greedy = true}
		},
		---@param schematic Schematic The schematic of the end of the scenery.
		---@param exitID string The ID of the end of the scenery.
		---@param number string The full train number, e.g. `"ROJ55101"`.
		---@param time string The starting timetable time, e.g. `"10:30"`.
		---@param data table The timetable data.
		execute = function(com, schematic, exitID, number, time, data)
			local entry, problem = _Obj.entrySchedule:plan(schematic, exitID, number, time, data)
			if not entry then
				com.entryRejected = true
				com:notify(Message("entry.notPlannedOf", {train = number, problem = problem}), NotificationColor.RED)
			end
		end
	},
	spl = {
		description = "Lists the trains planned to come into the scenery through its ends, see `spe`.",
		parameters = {},
		execute = function(com)
			com:notify(_Obj.entrySchedule:describe() or Message("entry.nonePlanned"), NotificationColor.GREEN)
		end
	},
	tt = {
		description = "Creates a notification specifying what timetable the train on the given track has.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is on.
		execute = function(com, track)
			-- Also the train whose wagons, which do not tell their train, are on the track.
			local names = _Obj.trainTracker:getTrainsOnTrack(track)
			if #names == 0 then
				com:notify(Message("command.noTimetable"), NotificationColor.RED)
			elseif #names == 1 then
				com:notify(Message("command.timetable", {name = names[1]}), NotificationColor.GREEN)
			else
				com:notify(Message("command.timetables", {names = table.concat(names, ", ")}), NotificationColor.GREEN)
			end
		end
	},
	seed = {
		description = "Shows the seed of the random decisions of the session, or sets a new one, e.g. to repeat a session.",
		parameters = {
			{name = "seed", type = "integer", optional = true}
		},
		---@param seed integer? The new seed. If not specified, the current one is only shown.
		execute = function(com, seed)
			if seed then
				_SetRandomSeed(seed)
			end
			com:notify(Message("command.seed", {seed = _Random:getSeed()}), NotificationColor.GREEN)
		end
	},
	ttd = {
		description = "Generates a timetable and gives it to the train on the given track, if it is the only train with a driver there. Timetable data is in stringified JSON.",
		parameters = {
			{name = "track", type = "track"},
			{name = "number", type = "string"},
			{name = "time", type = "string"},
			{name = "data", type = "json", greedy = true}
		},
		---@param track Track The track the train is on.
		---@param number string The full train number, e.g. `"ROJ55101"`.
		---@param time string The starting timetable time, e.g. `"10:30"`.
		---@param data table The timetable data.
		execute = function(com, track, number, time, data)
			local sent, problem = track:setTimetable(number, data, time)
			if not sent then
				com:notify(Message("command.timetableNotGiven", {train = number, problem = problem}), NotificationColor.RED)
			end
		end
	}
}

-- Settings that should be changeable by the player!
local COM_IO_INTERVAL = 0.25

---Creates the communication, with no log file started yet (see `:init()`).
function Communication:new()
	---The commands of the last read which wait for the next one, as they came after a command which has spawned a trainset that the simulator
	---has not placed yet (see `API:spawnTrainset()`), joined by newline characters. `nil` if none wait.
	---@type string?
	self.waitingCommands = nil
	---Set by a command which has spawned a trainset that the simulator places only later: the commands after it wait for the next read,
	---e.g. a timetable for that train, which needs the train on its track.
	self.spawnPending = false
	---Set by the command `spe` which has not planned its entry: the trainset of that entry, which comes right after it, is not spawned either.
	self.entryRejected = false
	---The log file of the session, which this communication writes the messages to, see `LogFileWriter`.
	self.logFile = LogFileWriter()
	---The command file, which this communication reads the commands of the client from, see `CommandFileReader`.
	self.commandFile = CommandFileReader()
	---The IDs of the objects in the log file, by their kinds, see `ComIDTable`.
	---@type table<string, ComIDTable>
	self.ids = {schematics = {}, tracks = {}, switches = {}, semaphores = {}, blockades = {}, vehicles = {}, timetables = {}, events = {}}
	---The last timetable name sent for each vehicle, so that `setVehicleTimetable` is only sent when it changes.
	---@type table<string, string|false>
	self.vehicleTimetables = {}
	---The consist and the length last written for each train, as one text, keyed by its timetable ID, see `Communication:setTrainConsist()`.
	---@type table<string, string>
	self.trainConsists = {}
	self.counters = {}
	---Whether the log file has been started (see `Communication:init()`). The inputs and the outputs of the simulator are written only after that,
	---as nothing may come before the header.
	self.initialized = false
end

---Starts the log file of the session of the given scenario (see `LogFileWriter:start()`) with its header, clears the command file,
---and starts reading the commands and saving the log file regularly.
---@param scenario string The name of the scenario.
function Communication:init(scenario)
	self.logFile:start(scenario)
	self:sendHeader()
	self.commandFile:clear()
	_CreateLoopEvent("tick_com", function() self:tick() end, COM_IO_INTERVAL)
end

---Starts the log file: sends its header and the version of the protocol.
function Communication:sendHeader()
	self:sendBytes(Protocol.HEADER)
	self:sendBytes(Protocol.VERSION)
	self.initialized = true
end

---Sends some bytes. A list of bytes is expected, not the raw byte value.
---Each one must be a whole number from 0 to 255, and none may be missing: anything else is an error of the server, raised before any of them
---is sent, as a byte left out or cut down would put the client out of step with the rest of the log file. A missing last one cannot be told
---from a shorter list, so an optional value is checked by its caller, e.g. `:setSemaphore()`.
---@param bytes integer[] List of bytes to be sent.
function Communication:sendBytes(bytes)
	local count = table.maxn(bytes)
	for i = 1, count do
		local n = bytes[i]
		if type(n) ~= "number" or n < 0 or n > 255 or n % 1 ~= 0 then
			error(string.format("Illegal byte %s at %s of %s in `Communication:sendBytes()`", tostring(n), i, count))
		end
	end
	for i = 1, count do
		self:send(string.char(bytes[i]))
	end
end

---Sends a text message in bytes, alongside a null terminator byte.
---@param text string Text to be sent to the log file.
function Communication:sendText(text)
	self:send(text .. string.char(0x00))
end

---Sends a raw string of bytes to the contents of the log file, see `LogFileWriter:write()`.
---@param str string Raw string to be added.
function Communication:send(str)
	self.logFile:write(str)
end

---Reads the commands of the client and saves the log file (see `LogFileWriter:save()`). Called every `COM_IO_INTERVAL` seconds.
function Communication:tick()
	self:readCommands()
	self.logFile:save()
end

---Reads the commands which have come to the command file (see `CommandFileReader:read()`) and executes them, after the commands of the last
---read which wait (see `:doCommands()`). These are executed also when no new commands have come.
function Communication:readCommands()
	self:doCommands(self.commandFile:read())
end

---Processes multiple commands, separated by newline characters, after the commands of the last read which wait.
---The commands after one which has spawned a trainset that the simulator places only in its next update wait for the next read.
---@param commands string? The commands, or `nil` if there are no new ones.
function Communication:doCommands(commands)
	local all = {}
	for i, text in ipairs({self.waitingCommands or "", commands or ""}) do
		if text ~= "" then
			table.insert(all, text)
		end
	end
	self.waitingCommands = nil
	if #all == 0 then
		return
	end
	local lines = _Utils.strSplit(table.concat(all, "\n"), "\n")
	for i, line in ipairs(lines) do
		local success, result = pcall(function() self:doCommand(line) end)
		if not success then
			_Log.write("[COMMUNICATION] Error executing command `" .. line .. "`: " .. result, Severity.ERROR)
		end
		if self.spawnPending then
			self.spawnPending = false
			-- Written also when no command comes after it, as a replay gives the commands which have waited only in the read they have run in.
			_Log.write("[COMMUNICATION] The trainset is placed by the simulator in its next update, so the commands after it wait for the next read", Severity.INFO)
			if i < #lines then
				self.waitingCommands = table.concat(lines, "\n", i + 1)
			end
			return
		end
	end
end

---Executes a single command. Throws an error if the command is unknown or its parameters are invalid.
---@param command string The command, with the name and the parameters separated by spaces.
function Communication:doCommand(command)
	-- Ignore trailing whitespace, including `\r` from Windows line endings.
	command = command:gsub("%s+$", "")
	if command == "" then
		return
	end
	_Log.write("[COMMUNICATION] Processing command: `" .. command .. "`", Severity.INFO)
	self:recordClientCommand(command)
	local operands = _Utils.strSplit(command, " ")
	local name = operands[1]
	local manifest = COM_COMMANDS[name]
	if not manifest then
		error("Unrecognized command: " .. tostring(name), 0)
	end
	local parameters = self:parseParameters(name, operands)
	-- Only the command right after a rejected `spe` is its trainset.
	if name ~= "st" then
		self.entryRejected = false
	end
	-- The trainset of a train coming in comes right after the command `spe`: without it, the entry is not planned.
	if name ~= "st" and _Obj.entrySchedule:getPending() then
		local entry = assert(_Obj.entrySchedule:dropPending())
		local message = Message("entry.trainsetMissing", {train = entry.timetableID})
		self:notify(message, NotificationColor.RED)
	end
	manifest.execute(self, unpack(parameters, 1, #manifest.parameters))
end

---Parses the parameters of the given command.
---Returns the parsed parameters in order. Omitted optional parameters get their default values, which can be `nil`.
---Throws an error if a required parameter is missing, a parameter is invalid or there are too many parameters.
---@param name string The command name. It must exist in the command table.
---@param operands string[] The command split by spaces. The first element is the command name.
---@return any[]
function Communication:parseParameters(name, operands)
	local manifests = COM_COMMANDS[name].parameters
	local parameters = {}
	for i, manifest in ipairs(manifests) do
		local raw = operands[i + 1]
		if manifest.greedy and raw then
			-- Take the rest of the command.
			raw = table.concat(operands, " ", i + 1)
		end
		if not raw or raw == "" then
			if not manifest.optional then
				error(string.format("Missing parameter `%s`. Usage: %s", manifest.name, self:getCommandUsage(name)), 0)
			end
			parameters[i] = manifest.default
		else
			local value = self:parseParameter(manifest, raw)
			if value == nil then
				error(string.format("Invalid value `%s` for parameter `%s` (expected %s). Usage: %s", raw, manifest.name, manifest.type, self:getCommandUsage(name)), 0)
			end
			parameters[i] = value
		end
	end
	local lastManifest = manifests[#manifests]
	if #operands - 1 > #manifests and not (lastManifest and lastManifest.greedy) then
		error(string.format("Too many parameters. Usage: %s", self:getCommandUsage(name)), 0)
	end
	return parameters
end

---Parses a command parameter.
---Returns `nil` if the raw value is not valid for this parameter.
---Object parameters (tracks, semaphores, etc.) throw an error if the object does not exist.
---@param manifest CommandParameterManifest The parameter manifest.
---@param raw string The raw string to be parsed.
---@return any?
function Communication:parseParameter(manifest, raw)
	if manifest.type == "string" then
		return raw
	elseif manifest.type == "number" then
		return tonumber(raw)
	elseif manifest.type == "integer" then
		local n = tonumber(raw)
		return n and math.floor(n)
	elseif manifest.type == "speed" then
		return Protocol.Command.decodeSpeed(raw)
	elseif manifest.type == "next" then
		-- The next speed, or the next semaphore.
		local next = Protocol.Command.decodeNext(raw)
		if type(next) == "string" then
			return _Obj:assertGetSemaphore(next)
		end
		return next
	elseif manifest.type == "switchState" then
		return Protocol.Command.decodeSwitchState(raw)
	elseif manifest.type == "pathMode" then
		return Protocol.Command.decodePathMode(raw)
	elseif manifest.type == "blockadeDirection" then
		return Protocol.Command.decodeBlockadeDirection(raw)
	elseif manifest.type == "enum" then
		return manifest.values[raw]
	elseif manifest.type == "json" then
		local success, data = pcall(json.decode, raw)
		if success then
			return data
		end
	elseif manifest.type == "track" then
		return _Obj:assertGetTrack(raw)
	elseif manifest.type == "switch" then
		return _Obj:assertGetSwitch(raw)
	elseif manifest.type == "semaphore" then
		return _Obj:assertGetSemaphore(raw)
	elseif manifest.type == "schematic" then
		return _Obj:assertGetSchematic(raw)
	elseif manifest.type == "blockade" then
		return _Obj:assertGetBlockade(raw)
	end
end

---Returns the usage of the given command, for example `s <semaphore> <speed> [next] [w24]`.
---Required parameters are in angle brackets, optional ones are in square brackets. Greedy parameters end with `...`.
---@param name string The command name. It must exist in the command table.
---@return string
function Communication:getCommandUsage(name)
	local usage = name
	for i, manifest in ipairs(COM_COMMANDS[name].parameters) do
		local text = manifest.name .. (manifest.greedy and "..." or "")
		usage = usage .. " " .. (manifest.optional and ("[" .. text .. "]") or ("<" .. text .. ">"))
	end
	return usage
end

---Converts a string object ID of the provided type into a list of two bytes.
---@param idTable ComIDTable The ID table for the desired object type.
---@param id string? The string object ID of that type. If not present, a null identifier `{0x00, 0x00}` will be returned.
---@return [integer, integer]
function Communication:getObjID(idTable, id)
	if not id or not idTable[id] then
		if id then
			_Log.write("[COMMUNICATION] Tried to access a nonexistent ID: " .. tostring(id), Severity.ERROR)
		end
		return {0, 0}
	end
	return Protocol.intToBytes(idTable[id].id, 2)
end

---Registers a new object into the integer object table, used for the binary communication file.
---Sends an appropriate object registration function.
---@param typeByte integer The command opcode responsible for registering this type of object. Must match the client to recognize a new object and properly match integer IDs with string IDs.
---@param idTable ComIDTable The ID table for the desired object type.
---@param counter string The object counter ID. Each object type has its own object index namespace. Indices have 2 bytes, so they can fit a total of 65,535 objects of any type.
---@param name string The object name to be registered.
function Communication:initObject(typeByte, idTable, counter, name)
	self.counters[counter] = (self.counters[counter] or 0) + 1
	idTable[name] = {id = self.counters[counter]}
	self:sendBytes({typeByte})
	self:sendText(name)
end

function Communication:initSchematic(name)
	self:initObject(Protocol.Op.INIT_SCHEMATIC, self.ids.schematics, "schematic", name)
end

function Communication:initTrack(name)
	self:initObject(Protocol.Op.INIT_TRACK, self.ids.tracks, "track", name)
end

function Communication:initSwitch(name)
	self:initObject(Protocol.Op.INIT_SWITCH, self.ids.switches, "switch", name)
end

function Communication:initSemaphore(name, type)
	self:initObject(Protocol.Op.INIT_SEMAPHORE, self.ids.semaphores, "semaphore", name)
	self:sendBytes({type})
end

function Communication:initBlockade(name)
	self:initObject(Protocol.Op.INIT_BLOCKADE, self.ids.blockades, "blockade", name)
end

function Communication:initVehicle(name)
	self:initObject(Protocol.Op.INIT_VEHICLE, self.ids.vehicles, "vehicle", name)
end

---Registers a timetable by its name (train number), unless it has already been registered.
---A timetable which is issued again under the same name keeps its ID.
---@param name string The timetable name, e.g. `"ROJ55101"`.
function Communication:initTimetable(name)
	if not self.ids.timetables[name] then
		self:initObject(Protocol.Op.INIT_TIMETABLE, self.ids.timetables, "timetable", name)
	end
end

function Communication:setTrack(id, occupied, reserved)
	self:sendBytes({Protocol.Op.SET_TRACK})
	self:sendBytes(self:getObjID(self.ids.tracks, id))
	self:sendBytes({Protocol.encodeTrackState(occupied, reserved)})
end

---Sends the switch state. See `Protocol.encodeSwitchState()`.
---@param id string The switch ID.
---@param state boolean `true` for "+", `false` for "-".
---@param forced boolean Whether the switch is forced ("rozprucie").
function Communication:setSwitch(id, state, forced)
	self:sendBytes({Protocol.Op.SET_SWITCH})
	self:sendBytes(self:getObjID(self.ids.switches, id))
	self:sendBytes({Protocol.encodeSwitchState(state, forced)})
end

---Sends the state of a semaphore: its displayed speed and next speed, and its image.
---@param id string The semaphore ID.
---@param speed integer The displayed speed.
---@param nextSpeed integer? The displayed speed on the next semaphore.
---@param image string The image.
function Communication:setSemaphore(id, speed, nextSpeed, image)
	self:sendBytes({Protocol.Op.SET_SEMAPHORE})
	self:sendBytes(self:getObjID(self.ids.semaphores, id))
	self:sendBytes({Protocol.encodeSpeed(speed), Protocol.encodeSpeed(nextSpeed)})
	local imageByte = assert(Protocol.IMAGES[image], string.format("Semaphore %s: no image %s in the protocol", id, tostring(image)))
	self:sendBytes({imageByte})
end

---Sends the signs a semaphore shows besides its image to the client, see `Protocol.encodeSemaphoreSigns()`.
---@param id string The semaphore ID.
---@param w24 boolean Whether it shows W24.
---@param w26 boolean? The tracks its W26 shows: `true` for the suburban ones, `false` for the long-distance ones, `nil` when it is off.
function Communication:setSemaphoreSigns(id, w24, w26)
	self:sendBytes({Protocol.Op.SET_SEMAPHORE_SIGNS})
	self:sendBytes(self:getObjID(self.ids.semaphores, id))
	self:sendBytes({Protocol.encodeSemaphoreSigns(w24, w26)})
end

function Communication:setBlockade(id, direction)
	self:sendBytes({Protocol.Op.SET_BLOCKADE})
	self:sendBytes(self:getObjID(self.ids.blockades, id))
	self:sendBytes({direction})
end

---Sends the trains admitted onto the closed track of a blockade, see `LineTraffic:setAdmitted()`.
---@param id string The blockade ID.
---@param timetableIDs string[] The timetable IDs of the trains, in alphabetical order.
function Communication:setBlockadeAdmitted(id, timetableIDs)
	self:sendBytes({Protocol.Op.SET_BLOCKADE_ADMITTED})
	self:sendBytes(self:getObjID(self.ids.blockades, id))
	self:sendText(table.concat(timetableIDs, ","))
end

---Sends the trains waiting to go onto a blockade, and why, see `LineTraffic:sendQueues()`.
---@param id string The blockade ID.
---@param text string The trains, see `Protocol.encodeLineQueue()`.
function Communication:setBlockadeQueue(id, text)
	self:sendBytes({Protocol.Op.SET_BLOCKADE_QUEUE})
	self:sendBytes(self:getObjID(self.ids.blockades, id))
	self:sendText(text)
end

---Sends whether the track of a blockade is closed, see `Blockade:setClosed()`.
---@param id string The blockade ID.
---@param closed boolean Whether the track is closed.
function Communication:setBlockadeClosed(id, closed)
	self:sendBytes({Protocol.Op.SET_BLOCKADE_CLOSED})
	self:sendBytes(self:getObjID(self.ids.blockades, id))
	self:sendBytes({closed and 1 or 0})
end

function Communication:setTrackReservation(id, semaphoreID)
	self:sendBytes({Protocol.Op.SET_TRACK_RESERVATION})
	self:sendBytes(self:getObjID(self.ids.tracks, id))
	self:sendBytes(self:getObjID(self.ids.semaphores, semaphoreID))
end

function Communication:incTrackVehicle(id, vehicleID)
	-- Register the vehicle ad-hoc when not registered yet.
	if not self.ids.vehicles[vehicleID] then
		self:initVehicle(vehicleID)
	end
	self:sendBytes({Protocol.Op.INC_TRACK_VEHICLE})
	self:sendBytes(self:getObjID(self.ids.tracks, id))
	self:sendBytes(self:getObjID(self.ids.vehicles, vehicleID))
end

function Communication:decTrackVehicle(id, vehicleID)
	self:sendBytes({Protocol.Op.DEC_TRACK_VEHICLE})
	self:sendBytes(self:getObjID(self.ids.tracks, id))
	self:sendBytes(self:getObjID(self.ids.vehicles, vehicleID))
end

---Converts a time into a list of three bytes, see `Protocol.encodeTime()`. A time which does not fit is logged and sent as no time.
---@param time Time? The time to be converted.
---@return [integer, integer, integer]
function Communication:timeToBytes(time)
	local n, outOfRange = Protocol.encodeTime(time)
	if outOfRange then
		_Log.write("[COMMUNICATION] Time out of range: " .. tostring(time), Severity.ERROR)
	end
	return Protocol.intToBytes(n, 3)
end

---(Re)creates a timetable on the client side, with `stopCount` empty stops. Any previous stops of this timetable are removed.
---Registers the timetable if necessary. The stops should be sent with `self:setTimetableStop()` afterwards.
---@param id string The timetable name (train number).
---@param category string? The train category.
---@param name string? The train name.
---@param line string? The train line.
---@param stopCount integer The number of stops in this timetable.
function Communication:setTimetable(id, category, name, line, stopCount)
	self:initTimetable(id)
	self:sendBytes({Protocol.Op.SET_TIMETABLE})
	self:sendBytes(self:getObjID(self.ids.timetables, id))
	self:sendText(Protocol.encodeOptionalText(category))
	self:sendText(Protocol.encodeOptionalText(name))
	self:sendText(Protocol.encodeOptionalText(line))
	self:sendBytes({stopCount})
end

---Sends the planned data of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param entry TimetableEntry The stop data.
function Communication:setTimetableStop(id, index, entry)
	self:sendBytes({Protocol.Op.SET_TIMETABLE_STOP})
	self:sendBytes(self:getObjID(self.ids.timetables, id))
	self:sendBytes({index})
	self:sendText(entry.name)
	self:sendText(Protocol.encodeOptionalText(entry.track))
	self:sendBytes(self:timeToBytes(entry.arrival))
	self:sendBytes(self:timeToBytes(entry.departure))
	self:sendBytes({Protocol.encodeOptionalByte(entry.speed)})
	self:sendText(Protocol.encodeOptionalText(entry.km and tostring(entry.km)))
	self:sendBytes({Protocol.encodeOptionalByte(entry.tracks)})
end

---Sends the actual arrival and departure times of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param arrivalAct Time? The actual arrival time, if the train has arrived.
---@param departureAct Time? The actual departure time, if the train has departed.
function Communication:setTimetableStopProgress(id, index, arrivalAct, departureAct)
	self:sendBytes({Protocol.Op.SET_TIMETABLE_STOP_PROGRESS})
	self:sendBytes(self:getObjID(self.ids.timetables, id))
	self:sendBytes({index})
	self:sendBytes(self:timeToBytes(arrivalAct))
	self:sendBytes(self:timeToBytes(departureAct))
end

---Sends the index of the stop the train is currently at or heading to.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
function Communication:setTimetableCurrentStop(id, index)
	self:sendBytes({Protocol.Op.SET_TIMETABLE_CURRENT_STOP})
	self:sendBytes(self:getObjID(self.ids.timetables, id))
	self:sendBytes({index})
end

---Tells the client which timetable the given vehicle has. Only sent when it changes.
---If the server does not know the timetable's data (e.g. it comes from the scenario file), only its name is registered.
---@param vehicleID string The vehicle ID.
---@param timetableID string? The timetable name (train number), or `nil` if the vehicle has no timetable.
function Communication:setVehicleTimetable(vehicleID, timetableID)
	if self.vehicleTimetables[vehicleID] == (timetableID or false) then
		return
	end
	self.vehicleTimetables[vehicleID] = timetableID or false
	if timetableID then
		self:initTimetable(timetableID)
	end
	self:sendBytes({Protocol.Op.SET_VEHICLE_TIMETABLE})
	self:sendBytes(self:getObjID(self.ids.vehicles, vehicleID))
	self:sendBytes(self:getObjID(self.ids.timetables, timetableID))
end

---Marks the passing of a tick of the main loop, once per second.
function Communication:nextTick()
	self:sendBytes({Protocol.Op.NEXT_TICK})
end

function Communication:print(message)
	self:sendBytes({Protocol.Op.PRINT})
	self:sendText(message)
end

---Shows the given message in the client, in the given color: in Polish if it is a `Message`, and writes it to the log in English, once,
---so that the callers do not write it themselves.
---@param message string|Message The message.
---@param color NotificationColor? The color, green by default.
---@param severity LogSeverity? The severity it is logged with: by default an error for a red one, and an information otherwise.
function Communication:notify(message, color, severity)
	self:sendBytes({Protocol.Op.NOTIFY})
	self:sendBytes({Protocol.encodeNotificationColor(color or NotificationColor.GREEN)})
	-- The client is told in Polish, and the log is in English (see `Message`).
	self:sendText(Message.toText(message, "pl"))
	_Log.write("[COMMUNICATION] Notification: " .. tostring(message), severity or (color == NotificationColor.RED and Severity.ERROR or Severity.INFO))
end

function Communication:highlightTile(schematicID, x, y, type)
	self:sendBytes({Protocol.Op.HIGHLIGHT_TILE})
	self:sendBytes(self:getObjID(self.ids.schematics, schematicID))
	self:sendBytes({x, y, type})
end

---Sends the seed of the random decisions of the session (see `_Random`).
---@param seed integer The seed.
function Communication:setRandomSeed(seed)
	self:sendBytes({Protocol.Op.SET_RANDOM_SEED})
	self:sendText(tostring(seed))
end

---Sends the simulation time, when it changes.
---@param time Time The time.
function Communication:setSimTime(time)
	self:sendBytes({Protocol.Op.SET_SIM_TIME})
	self:sendBytes(self:timeToBytes(time))
end

--------------------------------------------------------------------------------------------
-- The inputs and the outputs of the simulator, to replay a session (see `Protocol` and `API`).

---Returns the ID of the given event, registering it first if needed.
---@param name string The event name.
---@return [integer, integer]
---@private
function Communication:getEventID(name)
	if not self.ids.events[name] then
		self:initObject(Protocol.Op.INIT_SIM_EVENT, self.ids.events, "event", name)
	end
	return self:getObjID(self.ids.events, name)
end

---Returns the ID of the given vehicle, registering it first if needed, or a null ID for no vehicle.
---@param vehicle TDynamicObject*? The vehicle.
---@return [integer, integer]
---@private
function Communication:getVehicleID(vehicle)
	if not vehicle then
		return {0, 0}
	end
	local name = tostring(vehicle)
	if not self.ids.vehicles[name] then
		self:initVehicle(name)
	end
	return self:getObjID(self.ids.vehicles, name)
end

---Writes the given values of a memory cell or of a command for a vehicle: the text and the two numbers, each one if present.
---@param values MemcellValues The values.
---@private
function Communication:sendValues(values)
	self:sendText(Protocol.encodeOptionalText(values.str))
	self:sendText(Protocol.encodeOptionalNumber(values.num1))
	self:sendText(Protocol.encodeOptionalNumber(values.num2))
end

---Writes that an event has called the server, before it is handled.
---@param name string The event name.
---@param activator TDynamicObject*? The vehicle which has launched it, if any.
---@param fromScenery boolean Whether the event has been created by the code of the scenery, not of the server.
function Communication:recordSimEvent(name, activator, fromScenery)
	if not self.initialized then return end
	local eventID, vehicleID = self:getEventID(name), self:getVehicleID(activator)
	self:sendBytes({Protocol.Op.SIM_EVENT})
	self:sendBytes(eventID)
	self:sendBytes(vehicleID)
	self:sendBytes({fromScenery and 1 or 0})
end

---Writes that the handling of the last event which has called the server (see `self:recordSimEvent()`) has ended.
function Communication:recordSimEventEnd()
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SIM_EVENT_END})
end

---Writes the project file the server has loaded.
---@param path string The path to the project file.
---@param contents string? Its contents, or `nil` if it could not be read.
function Communication:recordSimProjectFile(path, contents)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SIM_PROJECT_FILE})
	self:sendText(path)
	self:sendText(Protocol.encodeOptionalText(contents))
end

---Writes that the server calls the callbacks of the given name which the code of the scenery has set, and so the code of the scenery runs
---until `self:recordSceneryCallbackEnd()`.
---@param name string The callback name.
function Communication:recordSceneryCallback(name)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SCENERY_CALLBACK})
	self:sendText(name)
end

---Writes that the callbacks of the code of the scenery (see `self:recordSceneryCallback()`) have ended.
function Communication:recordSceneryCallbackEnd()
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SCENERY_CALLBACK_END})
end

---Writes that the code of the scenery goes on after it has started the server, until the next event.
function Communication:recordSceneryScriptResumed()
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SCENERY_SCRIPT_RESUMED})
end

---Writes a command which is executed.
---@param command string The command.
function Communication:recordClientCommand(command)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.CLIENT_COMMAND})
	self:sendText(command)
end

---Writes the timetable name the simulator has given for a vehicle, when it differs from the last one written.
---@param vehicle TDynamicObject* The vehicle.
---@param name string? The name, or `nil` for none.
function Communication:recordSimVehicleName(vehicle, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_NAME})
	self:sendBytes(vehicleID)
	self:sendText(Protocol.encodeOptionalText(name))
end

---Writes the name in the scenery the simulator has given for a vehicle, see `SessionRecorder:onVehicleSceneryName()`.
---@param vehicle TDynamicObject* The vehicle.
---@param name string The name.
function Communication:recordSimVehicleSceneryName(vehicle, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_SCENERY_NAME})
	self:sendBytes(vehicleID)
	self:sendText(name)
end

---Writes the length and the kind of drive the simulator has given for a vehicle, see `SessionRecorder:onVehicleData()`.
---@param vehicle TDynamicObject* The vehicle.
---@param length number? The length.
---@param engineType string? The kind of drive.
function Communication:recordSimVehicleData(vehicle, length, engineType)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_DATA})
	self:sendBytes(vehicleID)
	self:sendText(Protocol.encodeOptionalNumber(length))
	self:sendText(Protocol.encodeOptionalText(engineType))
end

---Writes what the simulator has said to stand at an end of a vehicle, see `SessionRecorder:onVehicleCoupler()`.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param other TDynamicObject*? The vehicle touching that end.
---@param otherEnd integer? The end of that vehicle facing it.
---@param couplings integer? What the coupling joins.
function Communication:recordSimVehicleCoupler(vehicle, vehicleEnd, other, otherEnd, couplings)
	if not self.initialized then return end
	local vehicleID, otherID = self:getVehicleID(vehicle), self:getVehicleID(other)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_COUPLER})
	self:sendBytes(vehicleID)
	self:sendBytes({vehicleEnd})
	self:sendBytes(otherID)
	self:sendBytes({otherEnd or 0})
	self:sendText(Protocol.encodeOptionalNumber(couplings))
end

---Writes the cabs the simulator has given for a vehicle, see `SessionRecorder:onVehicleCabs()`: a byte of the cabs (bit 1 the front one,
---bit 2 the rear one) and a byte of the cab the driver sits in (`0` none, `1` the front one, `2` the rear one).
---@param vehicle TDynamicObject* The vehicle.
---@param front boolean Whether it has a cab at its front end.
---@param rear boolean Whether it has a cab at its rear end.
---@param occupied integer? The end of the cab its driver sits in.
function Communication:recordSimVehicleCabs(vehicle, front, rear, occupied)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_CABS})
	self:sendBytes(vehicleID)
	self:sendBytes({(front and 1 or 0) + (rear and 2 or 0), occupied and occupied + 1 or 0})
end

---Writes the isolated circuit the simulator has said to be past an end of a vehicle, see `SessionRecorder:onVehicleNextIsolated()`.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param name string? The name of the circuit, `nil` for none.
function Communication:recordSimVehicleNextIsolated(vehicle, vehicleEnd, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SIM_VEHICLE_NEXT_ISOLATED})
	self:sendBytes(vehicleID)
	self:sendBytes({vehicleEnd})
	self:sendText(Protocol.encodeOptionalText(name))
end

---Writes the length of an isolated circuit the simulator has given, see `SessionRecorder:onIsolatedLength()`.
---@param name string The name of the isolated circuit.
---@param length number? The length in metres, `nil` for none.
function Communication:recordSimIsolatedLength(name, length)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SIM_ISOLATED_LENGTH})
	self:sendText(name)
	self:sendText(Protocol.encodeOptionalNumber(length))
end

---Writes the vehicles of the consist of the given train in their order, and its length, when they differ from the last ones written.
---@param timetableID string The timetable ID of the train.
---@param vehicles {vehicle: TDynamicObject*, reversed: boolean}[] The vehicles, from one end of the train to the other.
---@param length number? The length of the train in metres, if known.
function Communication:setTrainConsist(timetableID, vehicles, length)
	local entries = {}
	for i, entry in ipairs(vehicles) do
		self:getVehicleID(entry.vehicle)
		table.insert(entries, {id = self.ids.vehicles[tostring(entry.vehicle)].id, reversed = entry.reversed})
	end
	local text, lengthText = Protocol.encodeConsist(entries), Protocol.encodeOptionalNumber(length)
	if self.trainConsists[timetableID] == text .. "\0" .. lengthText then
		return
	end
	if #entries == 0 and not self.trainConsists[timetableID] then
		-- No consist has been told for the train, so there is none to forget.
		return
	end
	self.trainConsists[timetableID] = text .. "\0" .. lengthText
	self:initTimetable(timetableID)
	self:sendBytes({Protocol.Op.SET_TRAIN_CONSIST})
	self:sendBytes(self:getObjID(self.ids.timetables, timetableID))
	self:sendText(text)
	self:sendText(lengthText)
end

---Sends what the dispatcher of a schematic does with a train, or why the train waits there, see `Dispatcher:sendStatuses()`.
---@param timetableID string The timetable ID of the train.
---@param schematic string The shortcut of the schematic.
---@param entered boolean Whether the train has been on the schematic.
---@param status TrainStatus? The status, or `nil` if the train is no longer handled there.
function Communication:setTrainStatus(timetableID, schematic, entered, status)
	self:initTimetable(timetableID)
	self:sendBytes({Protocol.Op.SET_TRAIN_STATUS})
	self:sendBytes(self:getObjID(self.ids.timetables, timetableID))
	self:sendText(schematic)
	self:sendBytes({entered and 1 or 0, Protocol.encodeOptionalEnum(status and status.reason)})
	-- E.g. why the train cannot go on, in Polish (see `Message`).
	self:sendText(status and status.by and Message.toText(status.by, "pl") or "")
	self:sendBytes(self:timeToBytes(status and status.time))
	self:sendBytes(self:timeToBytes(status and Time({s = status.since})))
end

---Writes the values the simulator has given for a memory cell, when they differ from the last ones written.
---@param name string The memory cell name.
---@param values MemcellValues The values.
function Communication:recordSimMemcellValue(name, values)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SIM_MEMCELL_VALUE})
	self:sendText(name)
	self:sendValues(values)
end

---Writes whether the simulator has an event of the given name, when it differs from the last answer written.
---@param name string The event name.
---@param exists boolean Whether it exists.
function Communication:recordSimEventExists(name, exists)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SIM_EVENT_EXISTS})
	self:sendText(name)
	self:sendBytes({exists and 1 or 0})
end

---Writes that the server has dispatched an event of the simulator.
---@param name string The event name.
---@param activator TDynamicObject*? The vehicle it has been dispatched as, if any.
---@param delay number? The delay.
function Communication:recordDispatchSimEvent(name, activator, delay)
	if not self.initialized then return end
	local eventID, vehicleID = self:getEventID(name), self:getVehicleID(activator)
	self:sendBytes({Protocol.Op.DISPATCH_SIM_EVENT})
	self:sendBytes(eventID)
	self:sendBytes(vehicleID)
	self:sendText(Protocol.encodeOptionalNumber(delay))
end

---Writes that the server has sent a command to a vehicle.
---@param vehicle TDynamicObject* The vehicle.
---@param values MemcellValues The command.
function Communication:recordSendVehicleCommand(vehicle, values)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SEND_VEHICLE_COMMAND})
	self:sendBytes(vehicleID)
	self:sendValues(values)
end

---Writes that the server has given a vehicle a timetable as text, see `API:vehicleSetTimetable()`.
---@param vehicle TDynamicObject* The vehicle.
---@param text string The timetable.
---@param speed number The first value of the command `Timetable`.
---@param shift number The second value of the command `Timetable`.
function Communication:recordSendVehicleTimetable(vehicle, text, speed, shift)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendBytes({Protocol.Op.SEND_VEHICLE_TIMETABLE})
	self:sendBytes(vehicleID)
	self:sendText(text)
	self:sendText(Protocol.encodeOptionalNumber(speed))
	self:sendText(Protocol.encodeOptionalNumber(shift))
end

---Writes that the server has put values into a memory cell.
---@param name string The memory cell name.
---@param values MemcellValues The values.
function Communication:recordUpdateSimMemcell(name, values)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.UPDATE_SIM_MEMCELL})
	self:sendText(name)
	self:sendValues(values)
end

---Writes that the server has written a file for the simulator to read.
---@param path string The path to the file.
---@param contents string The contents of the file.
function Communication:recordWriteSimFile(path, contents)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.WRITE_SIM_FILE})
	self:sendText(path)
	self:sendText(contents)
end

---Writes that the server has spawned a trainset.
---@param trainset string The trainset entry.
function Communication:recordSpawnTrainset(trainset)
	if not self.initialized then return end
	self:sendBytes({Protocol.Op.SPAWN_TRAINSET})
	self:sendText(trainset)
end

return Communication