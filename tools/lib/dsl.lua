-- Reads a log file of the server (.dsl) into a list of messages, for the tools. See `Protocol` for the format.
-- The parameters of each message are read as `Protocol.MESSAGES` tells, and the object IDs are turned back into names.
local Protocol = require("lua.core.Protocol")

local dsl = {}

---Returns whether the given opcode registers an object.
---@param op integer The opcode.
---@return boolean
function dsl.isInit(op)
	return Protocol.INIT_KINDS[op] ~= nil
end

---The name of each opcode, for messages.
dsl.OP_NAMES = {}
for name, op in pairs(Protocol.Op) do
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
		local parameters = Protocol.MESSAGES[op]
		assert(parameters, string.format("Unknown opcode 0x%02X at byte %s of %s", op, pos - 1, path))
		local message = {op = op, pos = start}
		for i, param in ipairs(parameters) do
			local value
			if param.type == "text" then
				local stop = assert(data:find("\0", pos, true), "The log file ends in the middle of a text")
				value = data:sub(pos, stop - 1)
				pos = stop + 1
			else
				value = 0
				for j = 1, Protocol.SIZES[param.type] do
					value = value * 256 + readByte()
				end
				if param.type == "id" then
					value = names[param.kind] and names[param.kind][value]
				end
			end
			message[i] = value
		end
		local kind = Protocol.INIT_KINDS[op]
		if kind then
			names[kind] = names[kind] or {}
			table.insert(names[kind], message[1])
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
	for i = 1, #(Protocol.MESSAGES[message.op] or {}) do
		local value = message[i]
		if type(value) == "string" then
			value = string.format("%q", value):gsub("\\\n", "\\n")
		end
		table.insert(parts, tostring(value))
	end
	return table.concat(parts, " ")
end

return dsl
