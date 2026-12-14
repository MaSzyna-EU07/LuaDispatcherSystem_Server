-- The trains coming into the scenery through its ends: planned with `spe` and their trainsets, put on the tracks behind their end at their
-- time, given their timetables once their drivers are on the track of the end, and then led in by the dispatcher.
-- `DispatcherTrain:letOntoLine()` is checked directly, as it tells whether a train may go out through an end.
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
-- `main.lua` sets up the real logger when loaded; keep the test output quiet.
local realPrint = print
print = function() end
require("lua.main")
print = realPrint
local logs = {}
_Log = {write = function(text, severity) table.insert(logs, {text = text, severity = severity}) end}
local Time = require("lua.core.Time")
local Severity = require("lua.core.Utils.LogSeverity")
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local EntrySchedule = require("lua.Traffic.EntrySchedule")

-- The simulator: the trainsets spawned, the timetables given, and the timetable name of the driver of each vehicle (a vehicle is its name here).
local spawned, given, driverNames = {}, {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	spawnTrainset = function(_, trainset) table.insert(spawned, trainset) return false end,
	trainGetName = function(_, vehicle) return driverNames[vehicle] end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle end,
	canSetTimetableText = function() return true end,
	-- Only IN1 gets its timetable this way here.
	vehicleSetTimetable = function(_, vehicle)
		table.insert(given, vehicle)
		driverNames[vehicle] = "IN1"
		return true
	end,
}, {__index = function() return function() end end})
local notifications = {}
_Com = T.noop()
---@diagnostic disable-next-line: duplicate-set-field
_Com.notify = function(_, text) table.insert(notifications, tostring(text)) end
local com = require("lua.Communication.Communication")()
---@diagnostic disable-next-line: duplicate-set-field
com.notify = _Com.notify

-- Station ST between two ends of the scenery: W, out only, towards West, and E, both ways (a single track), towards Far.
-- The trains coming in through E are put on track t_portal of the scenery, within the circuit TP, and wait there in front of S_E.
-- ST: [W]  SA  <S_W  T1  T1  S_X>  TE  <S_E  TP  [E]          T1 = track 1 of the station
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 10, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "SA", warpID = "W", sceneryEnd = true, sceneryEndOut = true, sceneryEndStations = {"West"}},
		["2,1"] = {id = "track-", trackID = "SA", trainTarget = true},
		["3,1"] = {id = "semaphore7", trackID = "SA", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["4,1"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["5,1"] = {id = "track-", trackID = "T1"},
		["6,1"] = {id = "semaphore3", trackID = "TE", semaphoreID = "S_X", semaphoreAllowTrain = true},
		["7,1"] = {id = "track-", trackID = "TE"},
		["8,1"] = {id = "semaphore7", trackID = "TE", semaphoreID = "S_E", semaphoreAllowTrain = true},
		["9,1"] = {id = "track-", trackID = "TP", trainTarget = true},
		["10,1"] = {id = "arrow3", trackID = "TP", warpID = "E", sceneryEnd = true, sceneryEndOut = true, sceneryEndIn = true,
			sceneryEndStations = {"Far"}, sceneryEndSpawnTrack = "t_portal", sceneryEndSpawnOffset = 150, sceneryEndSpawnReversed = true},
	}},
}}
_Filename = "test.lua"
_Utils.loadFile = function() return json.encode(project) end

-- IN1 comes from Far through E at 10:00 and stops on track 1 of the station at 10:10.
local TIMETABLE = json.encode({category = "R", stations = {{name = "Far", speed = 100}, {name = "Station", track = "1", travelTime = 10}}})
local TRAINSET = "st trainset rozklad somewhere 0 0.1 node -1 0 loco1 dynamic a b c 0 headdriver 99 0 enddynamic node -1 0 car1 dynamic a b c 0 nobody 99 0 enddynamic endtrainset"

---Loads the project again at 10:00, with nothing planned.
local function load()
	_CurrentTime = Time.hm(10, 0)
	_Obj = Objects()
	_MapIndex = MapIndex()
	_LoadSchematics()
	spawned, given, driverNames, notifications, logs = {}, {}, {}, {}, {}
end

---Plans IN1 through E.
local function plan()
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	com:doCommand(TRAINSET)
end

---Returns whether anything with the given text has been logged with the given severity.
local function logged(text, severity)
	for i, entry in ipairs(logs) do
		if entry.text:find(text, 1, true) and (not severity or entry.severity == severity) then
			return true
		end
	end
	return false
end

---Puts the vehicles of IN1 onto the track of E, as the simulator does after placing its trainset.
local function placeOnEndTrack()
	local track = _Obj:assertGetTrack("TP")
	driverNames.loco1 = "rozklad"
	---@diagnostic disable-next-line: param-type-mismatch
	track:addVehicle("loco1")
	---@diagnostic disable-next-line: param-type-mismatch
	track:addVehicle("car1")
	track:busy()
end

T.test("a trainset given turned the other way is put on the tracks turned, the end of the scenery turning it too", function()
	load()
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	com:doCommand((TRAINSET:gsub("0%.1 node", "0.1 reversed node", 1)))
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	-- The end of the scenery turns the trains, so the trainset turned is put on the tracks as it is.
	assert(#spawned == 1 and spawned[1] == "trainset rozklad t_portal 150 0.1 node -1 0 loco1 dynamic a b c 0 headdriver 99 0 enddynamic node -1 0 car1 dynamic a b c 0 nobody 99 0 enddynamic endtrainset", tostring(spawned[1]))
end)

T.test("a train coming in is put on the tracks before its first station on the map, with its trainset on the track of its end", function()
	load()
	plan()
	assert(notifications[#notifications] == "Train IN1 comes in through end of the scenery E of ST at 10:08", tostring(notifications[#notifications]))
	assert(_Obj:getTimetable("IN1"), "its timetable is issued, so that the client shows the train")
	_CurrentTime = Time.hm(10, 7)
	_Obj.entrySchedule:update()
	assert(#spawned == 0, "not before its time")
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	assert(#spawned == 1 and spawned[1] == "trainset rozklad t_portal 150 0.1 reversed node -1 0 loco1 dynamic a b c 0 headdriver 99 0 enddynamic node -1 0 car1 dynamic a b c 0 nobody 99 0 enddynamic endtrainset", tostring(spawned[1]))
	_Obj.entrySchedule:update()
	assert(#spawned == 1, "put on the tracks once")
end)

T.test("the driver of a train put on the tracks is known by the name of its vehicle in lower case, as the simulator gives it", function()
	load()
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	-- The trainset names the locomotive in upper case; the simulator gives it as `loco1`.
	com:doCommand((TRAINSET:gsub("loco1", "LOCO1")))
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	placeOnEndTrack()
	_Obj.entrySchedule:update()
	assert(#given == 1 and given[1] == "loco1", "given to the driver")
end)

T.test("a train put on the tracks gets its timetable once its driver is on the track of its end, and the dispatcher leads it in", function()
	load()
	plan()
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	_Obj.entrySchedule:update()
	assert(#given == 0, "not before its driver is there")
	placeOnEndTrack()
	_Obj.entrySchedule:update()
	assert(#given == 1 and given[1] == "loco1", "given to the driver")
	assert(notifications[#notifications] == "Train IN1 has come in through end of the scenery E of ST", tostring(notifications[#notifications]))
	assert(_Obj.entrySchedule:describe() == nil, "done")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	local train = assert(st.dispatcher.trains.IN1, "registered as coming in through E")
	assert(train.steps[1].tile.warpID == "E" and train.steps[#train.steps].tile.stationTrack == "1")
	assert(_Obj:assertGetTrack("T1").reserved, "led into track 1")
end)

T.test("a train is not put on the tracks while the track of its end is taken, e.g. by a train going out", function()
	load()
	plan()
	_CurrentTime = Time.hm(10, 8)
	_Obj:assertGetTrack("TP"):reserve()
	_Obj.entrySchedule:update()
	assert(#spawned == 0, "the track is reserved")
	assert(logged("Train IN1 is not put on the tracks yet: a route is set onto track TP of its end of the scenery", Severity.INFO), "told why")
	_Obj:assertGetTrack("TP"):unreserve()
	_Obj.entrySchedule:update()
	assert(#spawned == 1, "put on the tracks once it is free")
end)

T.test("no train goes out through an end used both ways while a train coming in through it is due", function()
	load()
	plan()
	local tile = _Obj:assertGetSchematic("ST").index:assertGetExit("E")
	_Obj:addTimetable("OUT1", {category = "R", stations = {{name = "West", speed = 100}, {name = "Far", travelTime = 10}}}, "9:55")
	local train = DispatcherTrain(_Obj:assertGetSchematic("ST"), _Obj:assertGetTimetable("OUT1"))
	_CurrentTime = Time.hm(9, 57)
	assert(train:letOntoLine(tile), "IN1 is due in 11 minutes")
	_CurrentTime = Time.hm(9, 58)
	local letIn, reason = train:letOntoLine(tile)
	assert(not letIn and reason == "train IN1 comes in through end of the scenery E at 10:08", tostring(reason))
	-- IN1 has come in.
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	placeOnEndTrack()
	_Obj.entrySchedule:update()
	assert(train:letOntoLine(tile), "nothing is due any longer")
	-- An end used only one way does not wait.
	assert(train:letOntoLine(_Obj:assertGetSchematic("ST").index:assertGetExit("W")))
end)

T.test("a train whose driver does not come onto the track of its end is reported, and the entry is dropped", function()
	load()
	plan()
	_CurrentTime = Time.hm(10, 8)
	_Obj.entrySchedule:update()
	_CurrentTime = _CurrentTime + EntrySchedule.SPAWN_TIMEOUT
	_Obj.entrySchedule:update()
	assert(notifications[#notifications]:find("its driver has not come onto track TP", 1, true), tostring(notifications[#notifications]))
	assert(_Obj.entrySchedule:describe() == nil, "dropped")
end)

T.test("an entry needs an end letting the trains in, with a track to put them on, and its trainset right after the command", function()
	load()
	com:doCommand("spe ST W IN1 10:00 " .. TIMETABLE)
	assert(notifications[#notifications] == "Entry of IN1 not planned: end of the scenery W on schematic ST lets no train in", tostring(notifications[#notifications]))
	-- Its trainset, which comes right after, is not spawned either.
	com:doCommand(TRAINSET)
	assert(#spawned == 0, tostring(spawned[1]))
	com:doCommand("spe ST X IN1 10:00 " .. TIMETABLE)
	assert(notifications[#notifications] == "Entry of IN1 not planned: X is not an end of the scenery on schematic ST", tostring(notifications[#notifications]))
	-- An end without a track ID: the train put behind it would not be seen.
	_Obj:assertGetSchematic("ST").index:assertGetExit("E").trackID = nil
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	assert(notifications[#notifications] == "Entry of IN1 not planned: end of the scenery E on schematic ST has no track ID, so a train put behind it would not be seen", tostring(notifications[#notifications]))
	_Obj:assertGetSchematic("ST").index:assertGetExit("E").trackID = "TP"
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	com:doCommand("spl")
	assert(notifications[#notifications - 1] == "Entry of IN1 not planned: its trainset must come right after the command `spe`", tostring(notifications[#notifications - 1]))
	assert(notifications[#notifications] == "No trains are planned to come in", tostring(notifications[#notifications]))
	assert(_Obj.entrySchedule:getPending() == nil)
	assert(_Obj:getTimetable("IN1") == nil, "no timetable is left by an entry not planned")
	-- A trainset which cannot be taken.
	com:doCommand("spe ST E IN1 10:00 " .. TIMETABLE)
	com:doCommand("st trainset rozklad x 0 0.1 endtrainset")
	assert(notifications[#notifications] == "Entry not planned: the trainset has no vehicles", tostring(notifications[#notifications]))
	assert(_Obj:getTimetable("IN1") == nil and _Obj.entrySchedule:getPending() == nil)
	plan()
	com:doCommand("spl")
	assert(notifications[#notifications] == "IN1: ST E at 10:08 (planned)", tostring(notifications[#notifications]))
end)

T.test("an entry planned again replaces the one before only once its trainset has been taken", function()
	load()
	plan()
	com:doCommand("spe ST E IN1 10:05 " .. TIMETABLE)
	com:doCommand("spl")
	assert(notifications[#notifications - 1] == "Entry of IN1 not planned: its trainset must come right after the command `spe`", tostring(notifications[#notifications - 1]))
	assert(notifications[#notifications] == "IN1: ST E at 10:08 (planned)", "the one before stays: " .. tostring(notifications[#notifications]))
	com:doCommand("spe ST E IN1 10:05 " .. TIMETABLE)
	com:doCommand(TRAINSET)
	com:doCommand("spl")
	assert(notifications[#notifications] == "IN1: ST E at 10:13 (planned)", tostring(notifications[#notifications]))
end)

T.test("a train going through the scenery with no station on the map leaves through the end behind which its next station lies", function()
	load()
	local timetable = _Obj:addTimetable("TH1", {category = "R", stations = {{name = "Far", speed = 100}, {name = "West", travelTime = 10}}}, "10:00")
	local schematic, exits = _MapIndex:getSceneryEnd(timetable)
	assert(schematic and exits and table.concat(exits, ",") == "W", "not back out through E: " .. table.concat(exits or {}, ","))
	-- Its time is its departure from the last station behind its end.
	assert(EntrySchedule.getSpawnTime(timetable, assert(schematic), "E"):getInt() == Time.hm(10, 0):getInt())
end)

T.finish()
