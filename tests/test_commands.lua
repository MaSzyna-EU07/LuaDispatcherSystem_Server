-- Command table: parsing, validation and execution of every command.
local T = dofile("tests/helper.lua")
local PathMode = require("lua.core.Enums.PathMode")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local com = require("lua.Communication.Communication")()

-- Records every call made on mock objects.
local calls = {}
local function record(...) table.insert(calls, {...}) end
local function mock(kind, id)
	return setmetatable({kind = kind, id = id}, {__index = function(self, method)
		return function(obj, ...)
			record(kind .. ":" .. method, obj.id, ...)
			if method == "pathfind" or method == "pathfindTiles" then
				return {"itinerary"}
			end
			-- A switch which is not forced can be set.
			return method == "setState" or nil
		end
	end})
end
-- What the drivers are told goes through `TrainCommands`, recorded as the calls on the track.
local TrainCommands = require("lua.Dispatcher.TrainCommands")
---@diagnostic disable-next-line: duplicate-set-field
TrainCommands.send = function(track, ...) record("TrainCommands.send", track.id, ...) end
---@diagnostic disable-next-line: duplicate-set-field
TrainCommands.giveTimetable = function(track, ...) record("TrainCommands.giveTimetable", track.id, ...) end
local objects = {track = {T1 = mock("track", "T1")}, switch = {J1 = mock("switch", "J1")}, semaphore = {A = mock("semaphore", "A"), B = mock("semaphore", "B")}, schematic = {Sch = mock("schematic", "Sch")}, blockade = {Bl = mock("blockade", "Bl")}}
local function getter(kind) return function(_, name) return assert(objects[kind][name], "Tried to access an invalid " .. kind .. ": " .. tostring(name)) end end
_Obj = {assertGetTrack = getter("track"), assertGetSwitch = getter("switch"), assertGetSemaphore = getter("semaphore"), assertGetSchematic = getter("schematic"), assertGetBlockade = getter("blockade"), startRunAround = function(_, track) record("startRunAround", track) end, stopRunAround = function(_, track) record("stopRunAround", track) end, setBlockadeClosed = function(_, blockade, closed) record("setBlockadeClosed", blockade, closed) end, setBlockadeAdmitted = function(_, blockade, id, admitted) record("setBlockadeAdmitted", blockade, id, admitted) end,
	entrySchedule = require("lua.Traffic.EntrySchedule")(),
	substituteWays = {cancel = function(_, id) record("substituteWays:cancel", id) end, getSwitchLock = function() return nil end}}
_MapIndex = {getSwitchTrack = function() return nil end}
_API = {eventDispatch = function(_, e) record("eventDispatch", e) end, spawnTrainset = function(_, t) record("spawnTrainset", t) end}
_LoadSchematics = function(id) record("loadSchematics", id) end
_SetRandomSeed = function(seed) record("setRandomSeed", seed) end
objects.schematic.Sch.setRoute = function() record("setRoute") return true end
objects.schematic.Sch.assertGetTile = function(_, x, y) return {id = "tile" .. x .. "," .. y, getLocation = function(self) return self.id end} end

local function fmt(v) if type(v) == "table" then return v.id or "table" end return tostring(v) end
local function dump(list)
	local out = {}
	for _, c in ipairs(list) do
		local p = {}
		for k = 1, table.maxn(c) do p[k] = fmt(c[k]) end
		table.insert(out, table.concat(p, " "))
	end
	return table.concat(out, " | ")
end
---Runs a command and compares the calls it made on the objects with the expected ones. `E` means an error is expected.
local function test(command, expected)
	T.test(string.format("`%s`", (command:gsub("\r", "\\r"))), function()
		calls = {}
		local ok, err = pcall(com.doCommand, com, command)
		local got = dump(ok and calls or {{"ERROR"}})
		local exp = dump(expected)
		assert(got == exp, "expected: " .. exp .. "\n       got:      " .. got .. (ok and "" or ("\n       error: " .. tostring(err))))
	end)
end
local E = {{"ERROR"}}

-- s
test("s A 1", {{"semaphore:setW24", "A", false}, {"semaphore:setSpeed", "A", math.huge, nil}})
test("s A 40 1 w24", {{"semaphore:setW24", "A", true}, {"semaphore:setSpeed", "A", 40, math.huge}})
test("s A 1 :B", {{"semaphore:setW24", "A", false}, {"semaphore:setSpeed", "A", math.huge, objects.semaphore.B}})
test("s A 1 B", {{"semaphore:setW24", "A", false}, {"semaphore:setSpeed", "A", math.huge, objects.semaphore.B}})
test("s A", E)                 -- missing speed
test("s A fast", E)            -- invalid speed
test("s A 1 1 w23", E)         -- invalid flag
test("s A 1 1 w24 extra", E)   -- too many parameters
test("s Nope 1", E)            -- unknown semaphore
-- su, j, ju, t, tr, tc, nt
test("su A", {{"semaphore:stop", "A"}, {"semaphore:unreserveAllTracks", "A"}, {"substituteWays:cancel", "A"}})
test("j J1 +", {{"switch:setState", "J1", true}})
test("j J1 -", {{"switch:setState", "J1", false}})
test("j J1 x", E)
test("ju J1", {{"switch:setForced", "J1", false}})
test("t T1 free", {{"track:free", "T1"}})
test("t T1 busy", {{"track:busy", "T1"}})
test("t T1 res", {{"track:reserve", "T1"}})
test("t T1 nope", E)
test("tr T1", {{"track:reserve", "T1", nil}})
test("tr T1 A", {{"track:reserve", "T1", objects.semaphore.A}})
test("tc T1 Shunt", {{"TrainCommands.send", "T1", "Shunt", 0, 0}})
test("tc T1 Shunt 5 2.5", {{"TrainCommands.send", "T1", "Shunt", 5, 2.5}})
test("tc T1 Shunt x", E)
test("nt NewTrack", E) -- tracks are registered by indexing the schematics
test("ob T1", {{"startRunAround", "T1"}})
test("obx T1", {{"stopRunAround", "T1"}})
test("ob", E)
-- b
test("b Bl p", {{"blockade:setDirection", "Bl", BlockadeDirection.FORWARD}})
test("b Bl n", {{"blockade:setDirection", "Bl", BlockadeDirection.BACKWARD}})
test("b Bl", {{"blockade:setDirection", "Bl", BlockadeDirection.OFF}})
test("b Bl q", E)
-- bc
test("bc Bl", {{"setBlockadeClosed", "Bl", true}})
test("bc Bl 1", {{"setBlockadeClosed", "Bl", true}})
test("bc Bl 0", {{"setBlockadeClosed", "Bl", false}})
test("bc Bl 2", E)
-- bca
test("bca Bl WRK1", {{"setBlockadeAdmitted", "Bl", "WRK1", true}})
test("bca Bl WRK1 0", {{"setBlockadeAdmitted", "Bl", "WRK1", false}})
test("bca Bl", E)
-- p, pm
test("p Sch t1 t2", {{"schematic:pathfind", "Sch", "t1", "t2", PathMode.TRAIN, false}, {"setRoute"}})
test("p Sch t1 t2 s", {{"schematic:pathfind", "Sch", "t1", "t2", PathMode.SHUNT, false}, {"setRoute"}})
test("p Sch t1", E)
test("pm Sch 1 2 3 4", {{"schematic:pathfindTiles", "Sch", "tile1,2", "tile3,4", PathMode.TRAIN, false}, {"setRoute"}})
test("pm Sch 1 2 3 x", E)
-- r, e, st, tt, ttd
test("r", {{"loadSchematics", nil}})
test("r NewSch", {{"loadSchematics", "NewSch"}})
test("e some_event", {{"eventDispatch", "some_event"}})
test("st trainset loco a b c 0 endtrainset", {{"spawnTrainset", "trainset loco a b c 0 endtrainset"}})
_Obj.trainTracker = {getTrainsOnTrack = function(_, track) record("getTrainsOnTrack", track) return {} end}
test("seed", {})
test("seed 42", {{"setRandomSeed", 42}})
test("seed abc", E)
test("tt T1", {{"getTrainsOnTrack", objects.track.T1}})
test("ttd T1 ROJ1 10:30 {\"stations\": [{\"name\": \"A B\"}]}", {{"TrainCommands.giveTimetable", "T1", "ROJ1", "table", "10:30"}})
test("ttd T1 ROJ1 10:30 {broken", E)
T.test("`ttd` warns about a station of the map the timetable leaves out, and gives the timetable anyway", function()
	calls = {}
	local mapIndex = _MapIndex
	---@diagnostic disable-next-line: missing-fields
	_MapIndex = {findMissingStation = function(_, from, to) return (from == "A" and to == "C") and "B" or nil end}
	local notify = com.notify
	com.notify = function(_, message, color) record("notify", tostring(message), color) end
	local ok, err = pcall(com.doCommand, com, 'ttd T1 ROJ1 10:30 {"stations": [{"name": "A"}, {"name": "C"}, {"name": "Beyond"}]}')
	com.notify, _MapIndex = notify, mapIndex
	assert(ok, err)
	local NotificationColor = require("lua.core.Enums.NotificationColor")
	assert(#calls >= 2 and calls[1][1] == "notify" and calls[1][2]:find("between A and C the train passes the station B", 1, true) and calls[1][3] == NotificationColor.ORANGE, dump(calls))
	assert(calls[2][1] == "TrainCommands.giveTimetable", dump(calls))
end)
-- mnpp, mnpg, mnr: the shunting programs by their IDs, which may have spaces
_Obj.controlShuntingProgramByID = function(_, id, action) record("controlShuntingProgramByID", id, action) end
_Obj.startShuntingProgram = function(_, id, task) record("startShuntingProgram", id, task) end
_Obj.circulations = {reloadShunting = function() record("reloadShunting") end}
test("mnpp w Rem 1", {{"controlShuntingProgramByID", "Rem 1", "resume"}})
test("mnpp x P1", {{"controlShuntingProgramByID", "P1", "stop"}})
test("mnpp q P1", E)
test("mnpp p", E)
test("mnpg 3 Rem 1", {{"startShuntingProgram", "Rem 1", 3}})
test("mnpg x P1", E)
test("mnr", {{"reloadShunting"}})
-- tz, tzx: the hold of a track by hand
_Obj.holdTrackByHand = function(_, track) record("holdTrackByHand", track.id) end
_Obj.releaseTrackByHand = function(_, track) record("releaseTrackByHand", track.id) end
test("tz T1", {{"holdTrackByHand", "T1"}})
test("tzx T1", {{"releaseTrackByHand", "T1"}})
test("tz", E)
-- mn: all the cars, a number of them, or as many as fit, and in pieces
_Obj.startShunting = function(_, track, from, to, passenger, count, options) record("startShunting", passenger, count, options.fill, options.pieces) end
test("mn T1 T1 T1", {{"startShunting", false, nil, false, false}})
test("mn T1 T1 T1 o 3", {{"startShunting", true, 3, false, false}})
test("mn T1 T1 T1 t z k", {{"startShunting", false, nil, true, true}})
test("mn T1 T1 T1 t 2 k", {{"startShunting", false, 2, false, true}})
test("mn T1 T1 T1 t w k", {{"startShunting", false, nil, false, true}})
test("mn T1 T1 T1 t 0", {})
test("mn T1 T1 T1 t x", {})
-- general
test("", {})
test("j J1 +\r", {{"switch:setState", "J1", true}}) -- Windows line ending
test("j J1 +   ", {{"switch:setState", "J1", true}}) -- trailing spaces
test("xyz 1 2", E)

T.test("usage strings", function()
	assert(com:getCommandUsage("s") == "s <semaphore> <speed> [next] [w24]")
	assert(com:getCommandUsage("st") == "st <trainset...>")
	assert(com:getCommandUsage("b") == "b <blockade> [p|n|x]")
	assert(com:getCommandUsage("bc") == "bc <blockade> [1|0]")
	assert(com:getCommandUsage("bca") == "bca <blockade> <train> [1|0]")
end)

T.test("error messages name the parameter and the usage", function()
	local _, err = pcall(com.doCommand, com, "j J1 x")
	assert(tostring(err):find("parameter `+|-`", 1, true) and tostring(err):find("Usage: j <switch> <+|->", 1, true), tostring(err))
end)

T.test("a command which is not executed is told to the client, with why, and the next one still runs", function()
	local notified = {}
	local notify = com.notify
	---@diagnostic disable-next-line: duplicate-set-field
	com.notify = function(_, message) table.insert(notified, message) end
	calls = {}
	-- An earlier `st` has left its trainset waiting for the simulator, which would keep the commands after the first one waiting.
	com.spawnPending, com.waitingCommands = false, nil
	com:doCommands("xyz 1\nj J1 x\ne ev1")
	com.notify = notify
	assert(#notified == 2 and notified[1].key == "command.invalid" and notified[1].values.command == "xyz 1", tostring(notified[1]))
	assert(tostring(notified[1].values.problem):find("Unrecognized command", 1, true), tostring(notified[1].values.problem))
	assert(tostring(notified[2].values.problem):find("Usage: j", 1, true))
	assert(dump(calls) == "eventDispatch ev1", dump(calls))
end)

T.finish()
