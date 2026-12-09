local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")

---The log file of the session, which the client reads: where it is, and what is written to it. What is given to it is kept in a buffer
---and appended to the file on each save, as the file is opened only then. What it contains is made by `Communication`.
---@class LogFileWriter : Class
---@overload fun(): LogFileWriter
local LogFileWriter = Class:derive("LogFileWriter")

---Creates the log file, not started yet (see `:start()`): what is written to it is kept until then.
function LogFileWriter:new()
	---The path to the log file, or `nil` until it has been started.
	---@type string?
	self.path = nil
	---What has been written to the log file and not saved yet.
	---The pieces are joined only when saving, as concatenating strings one by one would be quadratic.
	---@type string[]
	self.buffer = {}
	---`true` if the last attempt to save the buffer has failed. Used to log the failure only once.
	self.saveFailed = false
end

---Starts the log file of the session of the given scenario: `logs/<scenario>@<date and time>.dsl`. Its name is written to the log of the
---simulator, where the client finds it.
---@param scenario string The name of the scenario.
function LogFileWriter:start(scenario)
	self.path = "logs/" .. scenario .. "@" .. os.date("%Y-%m-%d_%H-%M-%S") .. ".dsl"
	_Log.write("[COMMUNICATION] File Name: " .. self.path, Severity.INFO)
end

---Writes the given text to the log file, at its next save (see `:save()`).
---@param text string The text, any bytes.
function LogFileWriter:write(text)
	table.insert(self.buffer, text)
end

---Appends what has been written since the last save to the log file. If the file cannot be opened, e.g. as its folder does not exist,
---it is kept for the next save, and the failure is logged once until a save succeeds. Nothing is saved before the file has been started.
function LogFileWriter:save()
	if #self.buffer == 0 or not self.path then return end
	local file, err = io.open(self.path, "ab")
	if not file then
		-- Log only the first failure in a row, as this is retried every tick.
		if not self.saveFailed then
			_Log.write(string.format("[COMMUNICATION] Could not open the log file at %s (%s), will retry: %s", self.path, tostring(err), "check whether the `logs` folder exists"), Severity.ERROR)
			self.saveFailed = true
		end
		return
	end
	if self.saveFailed then
		_Log.write("[COMMUNICATION] The log file can be written again.", Severity.SUCCESS)
		self.saveFailed = false
	end
	file:write(table.concat(self.buffer))
	file:close()
	self.buffer = {}
end

return LogFileWriter
