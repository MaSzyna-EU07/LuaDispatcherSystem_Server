local json = require("lua.core.json")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local Speed = require("lua.core.Enums.Speed")

local com = {}

local COM_IMAGES = {
	uszk=0x00, ciemny=0x00,
	s1=0x01, s2=0x02, s3=0x03, s4=0x04, s5=0x05, s6=0x06, s7=0x07, s8=0x08, s9=0x09, s10=0x0A, s11=0x0B, s12=0x0C, s13=0x0D,
	os1=0x05, os2=0x02, os3=0x03, os4=0x04,
	s1a=0x21, s10a=0x2A, s11a=0x2B, s12a=0x2C, s13a=0x2D,
	sr1=0x41, sr2=0x42, sr3=0x43,
	ms1=0x80, ms2=0x81,
	sz=0xFF, sz1=0xFF
}
local COM_BLOCKADES = {
	p = BlockadeDirection.FORWARD,
	n = BlockadeDirection.BACKWARD,
	x = BlockadeDirection.OFF
} -- Used only for client->server communication

---@alias CommandParameterType "string"|"number"|"integer"|"speed"|"next"|"switchState"|"pathMode"|"blockadeDirection"|"enum"|"json"|"track"|"switch"|"semaphore"|"schematic"|"blockade"

---Describes a single command parameter.
--- - `name` is used in error messages and in the command usage.
--- - If `optional` is set, the parameter can be omitted and `default` is used instead. Optional parameters must come after the required ones.
--- - If `greedy` is set, the parameter takes the rest of the command, spaces included. Only the last parameter can be greedy.
--- - `values` maps the accepted raw values to the parsed ones. Used only by the `"enum"` type.
---@alias CommandParameterManifest {name: string, type: CommandParameterType, optional: boolean?, default: any?, greedy: boolean?, values: table<string, any>?}

---Describes a single command. `execute` is called with the parsed parameters, in order.
---@alias CommandManifest {description: string, parameters: CommandParameterManifest[], execute: fun(...)}

---Dispatches the given itineraries, or notifies the client if that is not possible.
---@param schematic Schematic The schematic the itineraries are on.
---@param itineraries Itinerary[]? The itineraries to be dispatched. `nil` means the path has not been found.
local function dispatchOrNotify(schematic, itineraries)
	if not itineraries or not schematic:dispatchItineraries(itineraries) then
		com.notify("Pathfinding failed... :(", NotificationColor.RED)
	end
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
		execute = function(semaphore, speed, next, w24)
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
		execute = function(semaphore)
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
		execute = function(switch, state)
			local success = switch:setState(state)
			if not success then
				com.notify(string.format("Switch %s is forced. Unforce it with `ju %s` first.", switch.id, switch.id), NotificationColor.ORANGE)
			end
		end
	},
	ju = {
		description = "Unforces a switch.",
		parameters = {
			{name = "switch", type = "switch"}
		},
		---@param switch Switch The switch to be unforced.
		execute = function(switch)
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
		execute = function(track, method)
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
		execute = function(track, semaphore)
			track:reserve(semaphore)
		end
	},
	tc = {
		description = "Sends a command to the train on a track.",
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
		execute = function(track, str, num1, num2)
			track:sendCommand(str, num1, num2)
		end
	},
	ob = {
		description = "Runs the locomotive of the train standing on a track around its train, to its other end.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is standing on.
		execute = function(track)
			_Obj:startRunAround(track)
		end
	},
	obx = {
		description = "Stops the run-around of the train standing on a track. The routes set for it stay.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train has been standing on.
		execute = function(track)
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
		execute = function(blockade, direction)
			blockade:setDirection(direction)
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
		execute = function(schematic, track1, track2, mode)
			dispatchOrNotify(schematic, schematic:pathfind(track1, track2, mode))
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
		execute = function(schematic, x1, y1, x2, y2, mode)
			dispatchOrNotify(schematic, schematic:pathfindTiles(schematic:assertGetTile(x1, y1), schematic:assertGetTile(x2, y2), mode))
		end
	},
	r = {
		description = "Reloads all schematics, or only the specified one.",
		parameters = {
			-- Not a `schematic`, because a new schematic which does not exist yet can be loaded too.
			{name = "schematic", type = "string", optional = true}
		},
		---@param schematicID string? The shortcut of the schematic to be (re)loaded. If not specified, all schematics are reloaded.
		execute = function(schematicID)
			_LoadSchematics(schematicID)
		end
	},
	e = {
		description = "Dispatches an event.",
		parameters = {
			{name = "event", type = "string"}
		},
		---@param event string The name of the event to be dispatched.
		execute = function(event)
			_API:eventDispatch(event)
		end
	},
	st = {
		description = "Spawns a trainset.",
		parameters = {
			{name = "trainset", type = "string", greedy = true}
		},
		---@param trainset string The trainset entry to be parsed and spawned.
		execute = function(trainset)
			_API:spawnTrainset(trainset)
		end
	},
	tt = {
		description = "Creates a notification specifying what timetable the train on the given track has.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is on.
		execute = function(track)
			local result = track:getTimetable()
			com.notify(result and "Timetable: " .. result or "No timetable found! :(", result and NotificationColor.GREEN or NotificationColor.RED)
		end
	},
	ttd = {
		description = "Generates a timetable and gives it to the train on the given track. Timetable data is in stringified JSON.",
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
		execute = function(track, number, time, data)
			track:setTimetable(number, data, time)
		end
	}
}

-- Settings that should be changeable by the player!
local COM_IO_INTERVAL = 0.25
local COM_INPUT_FILE = "logs/command.txt"
-- The command file is moved here before reading, see `com.readCommands()`.
local COM_INPUT_WORK_FILE = "logs/command.txt.work"
local COM_SAVE_BUFFER = true

local com_path = ""
---@type file*?
local com_file = nil -- File handle. If present, the log contents will be instantly saved there.
---Log buffer. If `com_file` is `nil`, this will be populated with contents.
---The pieces are joined only when saving, as concatenating strings one by one would be quadratic.
---@type string[]
local com_buffer = {}
---`true` if the last attempt to save the buffer has failed. Used to log the failure only once.
local com_saveFailed = false
---Example index: `com_ids.tracks.sta1_iz2.id`
---@alias ComIDTable table<string, {id: integer}>
---@type table<string, ComIDTable>
local com_ids = {schematics = {}, tracks = {}, switches = {}, semaphores = {}, blockades = {}, vehicles = {}, timetables = {}}
---The last timetable name sent for each vehicle, so that `setVehicleTimetable` is only sent when it changes.
---@type table<string, string|false>
local com_vehicleTimetables = {}
local com_counters = {}

function com.init(scenario)
	com_path = "logs/" .. scenario .. "@" .. os.date("%Y-%m-%d_%H-%M-%S") .. ".dsl"
	if not COM_SAVE_BUFFER then
		com_file = io.open(com_path, "ab")
		if not com_file then
			_Log.write("Could not open the log file at " .. com_path .. ", falling back to buffered mode", Severity.ERROR)
		end
	end
	_Log.write("[COMMUNICATION] File Name: " .. com_path, Severity.INFO)
	com.sendBytes({0x70, 0xA0, 0xE0, 0x07})
	com.sendBytes({0x05, 0x03, 0x00, 0xFF}) -- version ID
	-- Clear any residue commands so that they aren't executed right at the start of the next session.
	_Utils.saveFile(COM_INPUT_FILE, "")
	os.remove(COM_INPUT_WORK_FILE)
	_CreateLoopEvent("tick_com", com.tick, COM_IO_INTERVAL)
end

---Sends some bytes. A list of bytes is expected, not the raw byte value.
---Values out of the 0..255 range will be modulo-ed, `math.huge` equals 255, anything else will log a warning and will be ignored.
---@param bytes integer[] List of bytes to be sent.
function com.sendBytes(bytes)
	for i, n in ipairs(bytes) do
		if type(n) == "number" then
			com.send(string.char(n == math.huge and 255 or n % 256))
		else
			_Log.write("Ignored illegal byte in `com.sendBytes()`: " .. tostring(n), Severity.ERROR)
		end
	end
end

---Sends a text message in bytes, alongside a null terminator byte.
---@param text string Text to be sent to the log file.
function com.sendText(text)
	com.send(text .. string.char(0x00))
end

---Sends a raw string of bytes directly to the buffer or to the log file.
---@param str string Raw string to be added.
function com.send(str)
	if com_file then
		com_file:write(str)
		com_file:flush()
	else
		table.insert(com_buffer, str)
	end
end

function com.tick()
	com.readCommands()
	com.saveBuffer()
end

---Reads and executes the commands from the command file.
---The file is moved away before it is read, so that commands which the client appends while these ones are executed
---go to a new command file instead of being lost when the file would be cleared afterwards.
---The client opens the file for appending only for the moment of writing a single command, so the move is safe.
function com.readCommands()
	-- A leftover work file would make the move fail on Windows. It can only remain after an interrupted tick.
	os.remove(COM_INPUT_WORK_FILE)
	local moved = os.rename(COM_INPUT_FILE, COM_INPUT_WORK_FILE)
	if not moved then
		-- No command file: the client has not sent anything since the last read.
		return
	end
	local data = _Utils.loadFile(COM_INPUT_WORK_FILE)
	os.remove(COM_INPUT_WORK_FILE)
	if not data or data == "" then
		return
	end
	com.doCommands(data)
end

---Processes multiple commands, separated by newline characters.
---@param commands string The commands.
function com.doCommands(commands)
	local lines = _Utils.strSplit(commands, "\n")
	for i, line in ipairs(lines) do
		local success, result = pcall(function() com.doCommand(line) end)
		if not success then
			_Log.write("[COMMUNICATION] Error executing command `" .. line .. "`: " .. result, Severity.ERROR)
		end
	end
end

---Executes a single command. Throws an error if the command is unknown or its parameters are invalid.
---@param command string The command, with the name and the parameters separated by spaces.
function com.doCommand(command)
	-- Ignore trailing whitespace, including `\r` from Windows line endings.
	command = command:gsub("%s+$", "")
	if command == "" then
		return
	end
	_Log.write("[COMMUNICATION] Processing command: `" .. command .. "`", Severity.INFO)
	local operands = _Utils.strSplit(command, " ")
	local name = operands[1]
	local manifest = COM_COMMANDS[name]
	if not manifest then
		error("Unrecognized command: " .. tostring(name), 0)
	end
	local parameters = com.parseParameters(name, operands)
	manifest.execute(unpack(parameters, 1, #manifest.parameters))
end

---Parses the parameters of the given command.
---Returns the parsed parameters in order. Omitted optional parameters get their default values, which can be `nil`.
---Throws an error if a required parameter is missing, a parameter is invalid or there are too many parameters.
---@param name string The command name. It must exist in the command table.
---@param operands string[] The command split by spaces. The first element is the command name.
---@return any[]
function com.parseParameters(name, operands)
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
				error(string.format("Missing parameter `%s`. Usage: %s", manifest.name, com.getCommandUsage(name)), 0)
			end
			parameters[i] = manifest.default
		else
			local value = com.parseParameter(manifest, raw)
			if value == nil then
				error(string.format("Invalid value `%s` for parameter `%s` (expected %s). Usage: %s", raw, manifest.name, manifest.type, com.getCommandUsage(name)), 0)
			end
			parameters[i] = value
		end
	end
	local lastManifest = manifests[#manifests]
	if #operands - 1 > #manifests and not (lastManifest and lastManifest.greedy) then
		error(string.format("Too many parameters. Usage: %s", com.getCommandUsage(name)), 0)
	end
	return parameters
end

---Parses a command parameter.
---Returns `nil` if the raw value is not valid for this parameter.
---Object parameters (tracks, semaphores, etc.) throw an error if the object does not exist.
---@param manifest CommandParameterManifest The parameter manifest.
---@param raw string The raw string to be parsed.
---@return any?
function com.parseParameter(manifest, raw)
	if manifest.type == "string" then
		return raw
	elseif manifest.type == "number" then
		return tonumber(raw)
	elseif manifest.type == "integer" then
		local n = tonumber(raw)
		return n and math.floor(n)
	elseif manifest.type == "speed" then
		local speed = tonumber(raw)
		-- 1 is an alias for `math.huge` (Vmax)
		return speed == 1 and math.huge or speed
	elseif manifest.type == "next" then
		-- Convert the next speed/semaphore to a number.
		---@type Speed|Semaphore|string?
		local next = tonumber(raw) or raw
		if type(next) == "string" then
			-- Remove the leading `:` character. This allows using fully numeric semaphore IDs, like 442 (enter `:442` as the argument).
			next = _Obj:assertGetSemaphore(_Utils.strStartsWith(next, ":") and next:sub(2) or next)
		elseif next == 1 then
			-- 1 is an alias for `math.huge` (Vmax)
			next = math.huge
		end
		return next
	elseif manifest.type == "switchState" then
		if raw == "+" then
			return true
		elseif raw == "-" then
			return false
		end
	elseif manifest.type == "pathMode" then
		if raw == "t" then
			return PathMode.TRAIN
		elseif raw == "s" then
			return PathMode.SHUNT
		end
	elseif manifest.type == "blockadeDirection" then
		return COM_BLOCKADES[raw]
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
function com.getCommandUsage(name)
	local usage = name
	for i, manifest in ipairs(COM_COMMANDS[name].parameters) do
		local text = manifest.name .. (manifest.greedy and "..." or "")
		usage = usage .. " " .. (manifest.optional and ("[" .. text .. "]") or ("<" .. text .. ">"))
	end
	return usage
end

---Appends the buffered log contents to the log file.
---If the file cannot be opened, the contents stay in the buffer and the next call tries again, so nothing is lost.
function com.saveBuffer()
	if #com_buffer == 0 then return end
	local file, err = io.open(com_path, "ab")
	if not file then
		-- Log only the first failure in a row, as this is retried every tick.
		if not com_saveFailed then
			_Log.write(string.format("[COMMUNICATION] Could not open the log file at %s (%s), will retry: %s", com_path, tostring(err), "check whether the `logs` folder exists"), Severity.ERROR)
			com_saveFailed = true
		end
		return
	end
	if com_saveFailed then
		_Log.write("[COMMUNICATION] The log file can be written again.", Severity.SUCCESS)
		com_saveFailed = false
	end
	file:write(table.concat(com_buffer))
	file:close()
	com_buffer = {}
end

---Converts an object ID into a list of two bytes.
---@param id integer The numeric object ID used in the binary communication protocol.
---@return [integer, integer]
function com.idToBytes(id)
	return {math.floor(id / 256), id % 256}
end

---Converts a string object ID of the provided type into a list of two bytes.
---@param idTable ComIDTable The ID table for the desired object type.
---@param id string? The string object ID of that type. If not present, a null identifier `{0x00, 0x00}` will be returned.
---@return [integer, integer]
function com.getObjID(idTable, id)
	if not id or not idTable[id] then
		if id then
			_Log.write("[COMMUNICATION] Tried to access a nonexistent ID: " .. tostring(id), Severity.ERROR)
		end
		return {0, 0}
	end
	return com.idToBytes(idTable[id].id)
end

---Registers a new object into the integer object table, used for the binary communication file.
---Sends an appropriate object registration function.
---@param typeByte integer The command opcode responsible for registering this type of object. Must match the client to recognize a new object and properly match integer IDs with string IDs.
---@param idTable ComIDTable The ID table for the desired object type.
---@param counter string The object counter ID. Each object type has its own object index namespace. Indices have 2 bytes, so they can fit a total of 65,535 objects of any type.
---@param name string The object name to be registered.
function com.initObject(typeByte, idTable, counter, name)
	com_counters[counter] = (com_counters[counter] or 0) + 1
	idTable[name] = {id = com_counters[counter]}
	com.sendBytes({typeByte})
	com.sendText(name)
end

function com.initSchematic(name)
	com.initObject(0xF0, com_ids.schematics, "schematic", name)
end

function com.initTrack(name)
	com.initObject(0xF2, com_ids.tracks, "track", name)
end

function com.initSwitch(name)
	com.initObject(0xF3, com_ids.switches, "switch", name)
end

function com.initSemaphore(name, type)
	com.initObject(0xF4, com_ids.semaphores, "semaphore", name)
	com.sendBytes({type})
end

function com.initBlockade(name)
	com.initObject(0xF5, com_ids.blockades, "blockade", name)
end

function com.initVehicle(name)
	com.initObject(0xF6, com_ids.vehicles, "vehicle", name)
end

---Registers a timetable by its name (train number), unless it has already been registered.
---A timetable which is issued again under the same name keeps its ID.
---@param name string The timetable name, e.g. `"ROJ55101"`.
function com.initTimetable(name)
	if not com_ids.timetables[name] then
		com.initObject(0xF7, com_ids.timetables, "timetable", name)
	end
end

function com.setTrack(id, occupied, reserved)
	com.sendBytes({0x12})
	com.sendBytes(com.getObjID(com_ids.tracks, id))
	com.sendBytes({(occupied and 1 or 0) + (reserved and 2 or 0)})
end

---Sends the switch state. Since protocol 5.2, the state bit is set for the "+" position, as in the simulator.
---In older versions it was set for the "-" position.
---@param id string The switch ID.
---@param state boolean `true` for "+", `false` for "-".
---@param forced boolean Whether the switch is forced ("rozprucie").
function com.setSwitch(id, state, forced)
	com.sendBytes({0x13})
	com.sendBytes(com.getObjID(com_ids.switches, id))
	com.sendBytes({(state and 1 or 0) + (forced and 16 or 0)})
end

---Returns the byte for a speed sent to the client. Since protocol 5.3, both the speed and the next speed are encoded the same way:
--- - `0x00` - stop, `0x05`-`0x08` - Ms1, Ms2, Sz, S1a, `10`-`250` - the speed in km/h,
--- - `0xFD` - dimmed (`Speed.DIM`), `0xFE` - Vmax (`math.huge`), `0xFF` - none.
---In older versions, Vmax was `0x01` as the speed and `0xFF` as the next speed, and `0xFF` was also the dimmed state.
---@param speed integer? The speed.
---@return integer
function com.speedToByte(speed)
	if speed == nil then
		return 0xFF
	elseif speed == math.huge then
		return 0xFE
	elseif speed == Speed.DIM then
		return 0xFD
	end
	assert(speed >= 0 and speed <= 250, "Speed out of range: " .. tostring(speed))
	return speed
end

---Sends the state of a semaphore: its displayed speed and next speed, and its image.
---@param id string The semaphore ID.
---@param speed integer The displayed speed.
---@param nextSpeed integer? The displayed speed on the next semaphore.
---@param image string The image.
function com.setSemaphore(id, speed, nextSpeed, image)
	com.sendBytes({0x14})
	com.sendBytes(com.getObjID(com_ids.semaphores, id))
	com.sendBytes({com.speedToByte(speed), com.speedToByte(nextSpeed)})
	com.sendBytes({COM_IMAGES[image]})
end

function com.setBlockade(id, direction)
	com.sendBytes({0x15})
	com.sendBytes(com.getObjID(com_ids.blockades, id))
	com.sendBytes({direction})
end

function com.setTrackReservation(id, semaphoreID)
	com.sendBytes({0x21})
	com.sendBytes(com.getObjID(com_ids.tracks, id))
	com.sendBytes(com.getObjID(com_ids.semaphores, semaphoreID))
end

function com.incTrackVehicle(id, vehicleID)
	-- Register the vehicle ad-hoc when not registered yet.
	if not com_ids.vehicles[vehicleID] then
		com.initVehicle(vehicleID)
	end
	com.sendBytes({0x24})
	com.sendBytes(com.getObjID(com_ids.tracks, id))
	com.sendBytes(com.getObjID(com_ids.vehicles, vehicleID))
end

function com.decTrackVehicle(id, vehicleID)
	com.sendBytes({0x25})
	com.sendBytes(com.getObjID(com_ids.tracks, id))
	com.sendBytes(com.getObjID(com_ids.vehicles, vehicleID))
end

---Converts a time into a list of three bytes: the number of seconds since 00:00 of day 0. Fractions of a second are dropped.
---`nil`, as well as times which do not fit (before day 0 or after about 194 days), become `{0xFF, 0xFF, 0xFF}`.
---@param time Time? The time to be converted.
---@return [integer, integer, integer]
function com.timeToBytes(time)
	local n = time and math.floor(time:getInt())
	if not n or n < 0 or n >= 0xFFFFFF then
		if n then
			_Log.write("[COMMUNICATION] Time out of range: " .. tostring(time), Severity.ERROR)
		end
		return {0xFF, 0xFF, 0xFF}
	end
	return {math.floor(n / 65536), math.floor(n / 256) % 256, n % 256}
end

---(Re)creates a timetable on the client side, with `stopCount` empty stops. Any previous stops of this timetable are removed.
---Registers the timetable if necessary. The stops should be sent with `com.setTimetableStop()` afterwards.
---@param id string The timetable name (train number).
---@param category string? The train category.
---@param name string? The train name.
---@param line string? The train line.
---@param stopCount integer The number of stops in this timetable.
function com.setTimetable(id, category, name, line, stopCount)
	com.initTimetable(id)
	com.sendBytes({0x30})
	com.sendBytes(com.getObjID(com_ids.timetables, id))
	com.sendText(category or "")
	com.sendText(name or "")
	com.sendText(line or "")
	com.sendBytes({stopCount})
end

---Sends the planned data of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param entry TimetableEntry The stop data.
function com.setTimetableStop(id, index, entry)
	com.sendBytes({0x31})
	com.sendBytes(com.getObjID(com_ids.timetables, id))
	com.sendBytes({index})
	com.sendText(entry.name)
	com.sendText(entry.track or "")
	com.sendBytes(com.timeToBytes(entry.arrival))
	com.sendBytes(com.timeToBytes(entry.departure))
	com.sendBytes({entry.speed and math.min(entry.speed, 255) or 0})
	com.sendText(entry.km and tostring(entry.km) or "")
	com.sendBytes({entry.tracks or 0})
end

---Sends the actual arrival and departure times of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param arrivalAct Time? The actual arrival time, if the train has arrived.
---@param departureAct Time? The actual departure time, if the train has departed.
function com.setTimetableStopProgress(id, index, arrivalAct, departureAct)
	com.sendBytes({0x32})
	com.sendBytes(com.getObjID(com_ids.timetables, id))
	com.sendBytes({index})
	com.sendBytes(com.timeToBytes(arrivalAct))
	com.sendBytes(com.timeToBytes(departureAct))
end

---Sends the index of the stop the train is currently at or heading to.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
function com.setTimetableCurrentStop(id, index)
	com.sendBytes({0x33})
	com.sendBytes(com.getObjID(com_ids.timetables, id))
	com.sendBytes({index})
end

---Tells the client which timetable the given vehicle has. Only sent when it changes.
---If the server does not know the timetable's data (e.g. it comes from the scenario file), only its name is registered.
---@param vehicleID string The vehicle ID.
---@param timetableID string? The timetable name (train number), or `nil` if the vehicle has no timetable.
function com.setVehicleTimetable(vehicleID, timetableID)
	if com_vehicleTimetables[vehicleID] == (timetableID or false) then
		return
	end
	com_vehicleTimetables[vehicleID] = timetableID or false
	if timetableID then
		com.initTimetable(timetableID)
	end
	com.sendBytes({0x34})
	com.sendBytes(com.getObjID(com_ids.vehicles, vehicleID))
	com.sendBytes(com.getObjID(com_ids.timetables, timetableID))
end

function com.print(message)
	com.sendBytes({0x01})
	com.sendText(message)
end

function com.notify(message, color)
	com.sendBytes({0x02})
	com.sendBytes({NotificationColorID[color or NotificationColor.GREEN]})
	com.sendText(message)
	_Log.write("[COMMUNICATION] Notification: " .. message, Severity.INFO)
end

function com.highlightTile(schematicID, x, y, type)
	com.sendBytes({0x03})
	com.sendBytes(com.getObjID(com_ids.schematics, schematicID))
	com.sendBytes({x, y, type})
end

return com