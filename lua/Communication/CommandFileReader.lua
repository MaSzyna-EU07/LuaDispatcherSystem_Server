local Class = require("lua.core.class")

---The command file, `logs/command.txt`, which the client appends its commands to, one per line: clearing it, and reading what has come.
---What the commands do is up to `Communication`.
---@class CommandFileReader : Class
---@overload fun(): CommandFileReader
local CommandFileReader = Class:derive("CommandFileReader")

---The command file.
local PATH = "logs/command.txt"
---The command file is moved here before reading, see `CommandFileReader:read()`.
local WORK_PATH = "logs/command.txt.work"

---Creates the reader of the command file.
function CommandFileReader:new()
end

---Clears the command file, so that the commands left over from the session before are not executed at the start of this one.
function CommandFileReader:clear()
	_Utils.saveFile(PATH, "")
	os.remove(WORK_PATH)
end

---Returns the commands which have come since the last read, joined by newline characters, or `nil` if there is no command file,
---as the client has not sent anything since.
---The file is moved away before it is read, so that commands which the client appends meanwhile go to a new command file instead of being lost
---when the file would be cleared afterwards. The client opens the file for appending only for the moment of writing a single command,
---so the move is safe.
---@return string?
function CommandFileReader:read()
	-- A leftover work file would make the move fail on Windows. It can only remain after an interrupted read.
	os.remove(WORK_PATH)
	local moved = os.rename(PATH, WORK_PATH)
	local data = moved and _Utils.loadFile(WORK_PATH) or nil
	if moved then
		os.remove(WORK_PATH)
	end
	return data
end

return CommandFileReader
