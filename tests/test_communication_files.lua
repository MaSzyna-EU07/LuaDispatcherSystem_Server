-- Communication files: saving the log buffer when the file cannot be opened, and not losing commands appended while executing.
-- Uses the `logs` folder of the repository (ignored by git). Existing command files there are restored afterwards.
local T = dofile("tests/helper.lua")
T.mkdir("logs")
-- Keep the developer's own command files, the tests below overwrite them.
local backups = {}
for _, path in ipairs({"logs/command.txt", "logs/command.txt.work"}) do
	local file = io.open(path, "rb")
	if file then
		backups[path] = file:read("*a")
		file:close()
	end
end
local function restoreBackups()
	for _, path in ipairs({"logs/command.txt", "logs/command.txt.work"}) do
		os.remove(path)
		if backups[path] then
			local file = assert(io.open(path, "wb"))
			file:write(backups[path])
			file:close()
		end
	end
end
local dispatched = {}
_API = {eventDispatch = function(_, name) table.insert(dispatched, name) end}
_CreateLoopEvent = function() end
local com = require("lua.Communication.Communication")()
_Obj = {entrySchedule = require("lua.Traffic.EntrySchedule")()}

local SCENARIO = "test_communication_files_dir/scenario"
local function logFiles()
	local files = {}
	local windows = package.config:sub(1, 1) == "\\"
	local list = assert(io.popen(windows and 'dir /b "logs\\test_communication_files_dir" 2>nul' or "ls logs/test_communication_files_dir 2>/dev/null"))
	for line in list:lines() do table.insert(files, line) end
	list:close()
	return files
end

T.test("nothing is saved before the log file is started, and what has been written waits for it", function()
	local LogFileWriter = require("lua.Communication.LogFileWriter")
	local logFile = LogFileWriter()
	logFile:write("early")
	logFile:save()
	assert(logFile.path == nil and #logFile.buffer == 1, "kept until the file is started")
end)

T.test("the log buffer is kept while the file cannot be opened and saved afterwards", function()
	T.rmdir("logs/test_communication_files_dir")
	com:init(SCENARIO) -- The folder does not exist, so the log file cannot be opened.
	com:print("first")
	assert(pcall(com.logFile.save, com.logFile), "saving must not throw")
	assert(#logFiles() == 0)
	com:print("second")
	T.mkdir("logs/test_communication_files_dir")
	com.logFile:save()
	local files = logFiles()
	assert(#files == 1, "expected one log file, got " .. #files)
	local data = assert(_Utils.loadFile("logs/test_communication_files_dir/" .. files[1]))
	assert(data:sub(1, 4) == string.char(0x70, 0xA0, 0xE0, 0x07), "header missing")
	assert(data:find("first", 1, true) and data:find("second", 1, true), "buffered contents missing")
	T.rmdir("logs/test_communication_files_dir")
end)

T.test("commands appended while the previous ones run are executed in the next tick", function()
	_Utils.saveFile("logs/command.txt", "e first\n")
	-- Simulate the client appending a command while `e first` is being executed.
	_API.eventDispatch = function(_, name)
		table.insert(dispatched, name)
		if name == "first" then
			_Utils.saveFile("logs/command.txt", "e second\n", true)
		end
	end
	dispatched = {}
	com:readCommands()
	assert(#dispatched == 1 and dispatched[1] == "first")
	com:readCommands()
	assert(#dispatched == 2 and dispatched[2] == "second", "the command appended during execution was lost")
	com:readCommands()
	assert(#dispatched == 2, "a command must not run twice")
end)

T.test("no command file means nothing to do, and no work file is left behind", function()
	os.remove("logs/command.txt")
	assert(pcall(com.readCommands, com))
	assert(io.open("logs/command.txt.work", "r") == nil)
end)

T.test("bytes which are not whole numbers from 0 to 255, or a missing one, are an error, and none of them is sent", function()
	local sent = {}
	local send = com.send
	---@diagnostic disable-next-line: duplicate-set-field
	com.send = function(_, text) table.insert(sent, text:byte()) end
	for _, bytes in ipairs({{1, 256}, {1, -1}, {1, 2.5}, {1, nil, 3}, {1, math.huge}, {1, "2"}}) do
		assert(not pcall(com.sendBytes, com, bytes) and #sent == 0, string.format("%s sent of %s", #sent, table.maxn(bytes)))
	end
	com:sendBytes({0, 255})
	com.send = send
	assert(#sent == 2 and sent[1] == 0 and sent[2] == 255, table.concat(sent, ","))
end)

T.test("a notification is written to the log once, as an error if it is red and as an information otherwise, unless told how", function()
	local NotificationColor = require("lua.core.Enums.NotificationColor")
	local Severity = require("lua.core.Utils.LogSeverity")
	local logged = {}
	local log, send = _Log, com.send
	_Log = {write = function(text, severity) table.insert(logged, severity .. " " .. text) end}
	---@diagnostic disable-next-line: duplicate-set-field
	com.send = function() end
	com:notify("a", NotificationColor.RED)
	com:notify("b", NotificationColor.ORANGE)
	com:notify("c")
	com:notify("d", NotificationColor.ORANGE, Severity.ERROR)
	_Log, com.send = log, send
	local expected = {"ERROR [COMMUNICATION] Notification: a", "INFO [COMMUNICATION] Notification: b", "INFO [COMMUNICATION] Notification: c",
		"ERROR [COMMUNICATION] Notification: d"}
	assert(table.concat(logged, "|") == table.concat(expected, "|"), table.concat(logged, "|"))
end)

restoreBackups()
T.finish()
