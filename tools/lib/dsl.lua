-- Reads a log file of the server (.dsl) into a list of messages, for the tools. See `Protocol` for the format.
-- The parameters of each message are read as `main_communication.lua` writes them, and the object IDs are turned back into names.
local Protocol = require("lua.core.Protocol")

local dsl = {}

local Op = Protocol.Op

---The parameters of each message, in order: `"id:<kind>"` (2 bytes, an object of that kind), `"byte"`, `"time"` (3 bytes) or `"text"`.
---An `INIT_*` message registers an object of its kind under the next number.
local PARAMETERS = {
	[Op.PRINT] = {"text"},
	[Op.NOTIFY] = {"byte", "text"},
	[Op.HIGHLIGHT_TILE] = {"id:schematic", "byte", "byte", "byte"},
	[Op.SET_TRACK] = {"id:track", "byte"},
	[Op.SET_SWITCH] = {"id:switch", "byte"},
	[Op.SET_SEMAPHORE] = {"id:semaphore", "byte", "byte", "byte"},
	[Op.SET_BLOCKADE] = {"id:blockade", "byte"},
	[Op.SET_TRACK_RESERVATION] = {"id:track", "id:semaphore"},
	[Op.INC_TRACK_VEHICLE] = {"id:track", "id:vehicle"},
	[Op.DEC_TRACK_VEHICLE] = {"id:track", "id:vehicle"},
	[Op.SET_TIMETABLE] = {"id:timetable", "text", "text", "text", "byte"},
	[Op.SET_TIMETABLE_STOP] = {"id:timetable", "byte", "text", "text", "time", "time", "byte", "text", "byte"},
	[Op.SET_TIMETABLE_STOP_PROGRESS] = {"id:timetable", "byte", "time", "time"},
	[Op.SET_TIMETABLE_CURRENT_STOP] = {"id:timetable", "byte"},
	[Op.SET_VEHICLE_TIMETABLE] = {"id:vehicle", "id:timetable"},
	[Op.INIT_SCHEMATIC] = {"text"},
	[Op.INIT_TRACK] = {"text"},
	[Op.INIT_SWITCH] = {"text"},
	[Op.INIT_SEMAPHORE] = {"text", "byte"},
	[Op.INIT_BLOCKADE] = {"text"},
	[Op.INIT_VEHICLE] = {"text"},
	[Op.INIT_TIMETABLE] = {"text"},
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
}

---The name of each opcode, for messages.
dsl.OP_NAMES = {}
for name, op in pairs(Op) do
	dsl.OP_NAMES[op] = name
end

---A message of a log file: its opcode and its parameters. An object ID is given as the name of the object, or `nil` for no object.
---@alias DslMessage {op: integer, [integer]: any}

---Reads the given log file. Only the current version of the protocol is read, as the other ones may have other parameters.
---@param path string The path to the log file.
---@return DslMessage[]
function dsl.read(path)
	local file = assert(io.open(path, "rb"))
	local data = file:read("*a")
	file:close()
	for i = 1, 4 do
		assert(data:byte(i) == Protocol.HEADER[i], "Not a log file of the server: " .. path)
	end
	for i = 1, 2 do
		assert(data:byte(4 + i) == Protocol.VERSION[i], string.format("The log file %s has the protocol %s.%s, but only %s.%s is read", path, data:byte(5), data:byte(6), Protocol.VERSION[1], Protocol.VERSION[2]))
	end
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
		local op = readByte()
		local parameters = PARAMETERS[op]
		assert(parameters, string.format("Unknown opcode 0x%02X at byte %s of %s", op, pos - 1, path))
		local message = {op = op}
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
	return messages
end

return dsl
