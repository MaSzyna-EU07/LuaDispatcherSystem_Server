-- Reads a log file of the server (.dsl) into a list of messages, for the tools. See `Protocol` for the format.
-- The parameters of each message are read as `Communication` writes them, and the object IDs are turned back into names.
local Protocol = require("lua.core.Protocol")

local dsl = {}

local Op = Protocol.Op

---The parameters of each message, in order: `"id:<kind>"` (2 bytes, an object of that kind), `"byte"`, `"time"` (3 bytes) or `"text"`.
---An `INIT_*` message registers an object of its kind under the next number.
local PARAMETERS = {
	[Op.PRINT] = {"text"},
	[Op.NOTIFY] = {"byte", "text"},
	[Op.HIGHLIGHT_TILE] = {"id:schematic", "byte", "byte", "byte"},
	[Op.SET_RANDOM_SEED] = {"text"},
	[Op.SET_SIM_TIME] = {"time"},
	[Op.SET_TRACK] = {"id:track", "byte"},
	[Op.SET_SWITCH] = {"id:switch", "byte"},
	[Op.SET_SEMAPHORE] = {"id:semaphore", "byte", "byte", "byte"},
	[Op.SET_BLOCKADE] = {"id:blockade", "byte"},
	[Op.SET_BLOCKADE_CLOSED] = {"id:blockade", "byte"},
	[Op.SET_BLOCKADE_ADMITTED] = {"id:blockade", "text"},
	[Op.SET_BLOCKADE_QUEUE] = {"id:blockade", "text"},
	[Op.SET_SEMAPHORE_SIGNS] = {"id:semaphore", "byte"},
	[Op.SET_TRACK_RESERVATION] = {"id:track", "id:semaphore"},
	[Op.INC_TRACK_VEHICLE] = {"id:track", "id:vehicle"},
	[Op.DEC_TRACK_VEHICLE] = {"id:track", "id:vehicle"},
	[Op.SET_TIMETABLE] = {"id:timetable", "text", "text", "text", "byte"},
	[Op.SET_TIMETABLE_STOP] = {"id:timetable", "byte", "text", "text", "time", "time", "byte", "text", "byte"},
	[Op.SET_TIMETABLE_STOP_PROGRESS] = {"id:timetable", "byte", "time", "time"},
	[Op.SET_TIMETABLE_CURRENT_STOP] = {"id:timetable", "byte"},
	[Op.SET_VEHICLE_TIMETABLE] = {"id:vehicle", "id:timetable"},
	[Op.SET_TRAIN_CONSIST] = {"id:timetable", "text", "text"},
	[Op.SET_TRAIN_STATUS] = {"id:timetable", "text", "byte", "byte", "text", "time", "time"},
	[Op.SET_SHUNTING_PROGRAM] = {"text", "text", "byte", "byte", "byte", "byte", "byte", "text", "time", "time"},
	[Op.SET_SHUNTING_TASKS] = {"text", "text"},
	[Op.SET_TRACK_HOLD] = {"id:track", "byte", "text", "byte"},
	[Op.SIM_EVENT] = {"id:event", "id:vehicle", "byte"},
	[Op.SCENERY_SCRIPT_RESUMED] = {},
	[Op.CLIENT_COMMAND] = {"text"},
	[Op.SIM_VEHICLE_NAME] = {"id:vehicle", "text"},
	[Op.SIM_MEMCELL_VALUE] = {"text", "text", "text", "text"},
	[Op.SIM_EVENT_EXISTS] = {"text", "byte"},
	[Op.SIM_EVENT_END] = {},
	[Op.SIM_PROJECT_FILE] = {"text", "text"},
	[Op.SCENERY_CALLBACK] = {"text"},
	[Op.SCENERY_CALLBACK_END] = {},
	[Op.SIM_VEHICLE_SCENERY_NAME] = {"id:vehicle", "text"},
	[Op.SIM_VEHICLE_DATA] = {"id:vehicle", "text", "text"},
	[Op.SIM_VEHICLE_COUPLER] = {"id:vehicle", "byte", "id:vehicle", "byte", "text"},
	[Op.SIM_VEHICLE_CABS] = {"id:vehicle", "byte", "byte"},
	[Op.SIM_VEHICLE_NEXT_ISOLATED] = {"id:vehicle", "byte", "text"},
	[Op.SIM_ISOLATED_LENGTH] = {"text", "text"},
	[Op.DISPATCH_SIM_EVENT] = {"id:event", "id:vehicle", "text"},
	[Op.SEND_VEHICLE_COMMAND] = {"id:vehicle", "text", "text", "text"},
	[Op.UPDATE_SIM_MEMCELL] = {"text", "text", "text", "text"},
	[Op.SPAWN_TRAINSET] = {"text"},
	[Op.WRITE_SIM_FILE] = {"text", "text"},
	[Op.SIM_VEHICLE_STANDING] = {"id:vehicle", "byte"},
	[Op.SEND_VEHICLE_TIMETABLE] = {"id:vehicle", "text", "text", "text"},
	[Op.SET_SIM_MODEL_TEXTURE] = {"text", "byte", "text"},
	[Op.INIT_SCHEMATIC] = {"text"},
	[Op.INIT_TRACK] = {"text"},
	[Op.INIT_SWITCH] = {"text"},
	[Op.INIT_SEMAPHORE] = {"text", "byte"},
	[Op.INIT_BLOCKADE] = {"text"},
	[Op.INIT_VEHICLE] = {"text"},
	[Op.INIT_TIMETABLE] = {"text"},
	[Op.INIT_SIM_EVENT] = {"text"},
	[Op.NEXT_TICK] = {},
}

---The kind of object each `INIT_*` message registers.
local INIT_KINDS = {
	[Op.INIT_SCHEMATIC] = "schematic",
	[Op.INIT_TRACK] = "track",
	[Op.INIT_SWITCH] = "switch",
	[Op.INIT_SEMAPHORE] = "semaphore",
	[Op.INIT_BLOCKADE] = "blockade",
	[Op.INIT_VEHICLE] = "vehicle",
	[Op.INIT_TIMETABLE] = "timetable",
	[Op.INIT_SIM_EVENT] = "event",
}

---Returns whether the given opcode registers an object.
---@param op integer The opcode.
---@return boolean
function dsl.isInit(op)
	return INIT_KINDS[op] ~= nil
end

---The name of each opcode, for messages.
dsl.OP_NAMES = {}
for name, op in pairs(Op) do
	dsl.OP_NAMES[op] = name
end

---A message of a log file: its opcode and its parameters. An object ID is given as the name of the object, or `nil` for no object.
---The position of its first byte in the file is `pos`.
---@alias DslMessage {op: integer, pos: integer, [integer]: any}

---Reads the given log file, of a version of the protocol this code can read (see `Protocol.canRead()`).
---Returns the messages and the version.
---@param path string The path to the log file.
---@return DslMessage[], integer[]
function dsl.read(path)
	local file = assert(io.open(path, "rb"))
	local data = file:read("*a")
	file:close()
	return dsl.parse(data, path)
end

---Reads the messages of a log file from its contents, see `dsl.read()`.
---@param data string The contents of the log file.
---@param path string? The path to the log file, for the messages of errors.
---@return DslMessage[], integer[]
function dsl.parse(data, path)
	path = path or "the log file"
	for i = 1, 4 do
		assert(data:byte(i) == Protocol.HEADER[i], "Not a log file of the server: " .. path)
	end
	local version = {data:byte(5, 8)}
	assert(Protocol.canRead(version), string.format("The log file %s has the protocol %s.%s, which this code cannot read (up to %s.%s)", path, version[1], version[2], Protocol.VERSION[1], Protocol.VERSION[2]))
	local pos = 9
	local names = {}
	local counts = {}
	local messages = {}
	local function readByte()
		local byte = data:byte(pos)
		assert(byte, "The log file ends in the middle of a message")
		pos = pos + 1
		return byte
	end
	while pos <= #data do
		local start = pos
		local op = readByte()
		local parameters = PARAMETERS[op]
		assert(parameters, string.format("Unknown opcode 0x%02X at byte %s of %s", op, pos - 1, path))
		local message = {op = op, pos = start}
		for i, kind in ipairs(parameters) do
			local value
			if kind == "byte" then
				value = readByte()
			elseif kind == "time" then
				value = readByte() * 65536 + readByte() * 256 + readByte()
			elseif kind == "text" then
				local stop = assert(data:find("\0", pos, true), "The log file ends in the middle of a text")
				value = data:sub(pos, stop - 1)
				pos = stop + 1
			else
				local objectKind = kind:match("^id:(.+)$")
				local n = readByte() * 256 + readByte()
				value = n ~= 0 and names[objectKind] and names[objectKind][n] or nil
			end
			message[i] = value
		end
		local kind = INIT_KINDS[op]
		if kind then
			counts[kind] = (counts[kind] or 0) + 1
			names[kind] = names[kind] or {}
			names[kind][counts[kind]] = message[1]
		end
		table.insert(messages, message)
	end
	return messages, version
end

---Returns the given message as a line of text, with the names of its objects, e.g. `SET_TRACK "T1" 3`.
---@param message DslMessage The message.
---@return string
function dsl.render(message)
	local parts = {dsl.OP_NAMES[message.op] or string.format("0x%02X", message.op)}
	for i = 1, #(PARAMETERS[message.op] or {}) do
		local value = message[i]
		if type(value) == "string" then
			value = string.format("%q", value):gsub("\\\n", "\\n")
		end
		table.insert(parts, tostring(value))
	end
	return table.concat(parts, " ")
end

return dsl
