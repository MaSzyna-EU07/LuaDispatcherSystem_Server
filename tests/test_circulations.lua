-- The circulations of the trains, known ahead (`Circulations`): the file of the timetables checked, the circulations started when the session starts,
-- and each timetable finished giving the train the next one of its circulation, at its time from the file.
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(9, 0)
local logs = {}
_Log = {write = function(text) table.insert(logs, text) end}

local notifications, given, spawned = {}, {}, {}
_API = setmetatable({
	canSetTimetableText = function() return true end,
	vehicleSetTimetable = function(_, vehicle, text) table.insert(given, text) return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	spawnTrainset = function(_, trainset) table.insert(spawned, trainset) return true end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
_Recorder = {onProjectFile = function(_, path, contents) return contents end}
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local Circulations = require("lua.Traffic.Circulations")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
local TrainWays = require("lua.core.TrainWays")
-- The stations are on no map here: each timetable is taken to have its way, unless a test says otherwise.
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getTarget = function() return {} end
_MapIndex = {getStationForTrack = function(_, trackID) return ({TA = "A", TD = "D"})[trackID] end, getShuntingSchematicForTrack = function() return nil end,
	-- No station of the map is left out, unless a test says otherwise.
	findMissingStation = function() return nil end,
	-- No station is on a schematic, so no way through the map is looked for.
	getSchematicForStation = function() return nil end}

---Returns the data of a timetable from A to D, or from D to A, of 20 minutes, starting at the given time.
local function timetable(start, back)
	local a, d = {name = "A", track = "1", speed = 100}, {name = "D", track = "2", travelTime = 20}
	if back then
		a, d = {name = "D", track = "2", speed = 100}, {name = "A", track = "1", travelTime = 20}
	end
	return {start = start, category = "R", stations = {a, d}}
end

---Returns the data of a file with the timetables R1 (A-D at 09:40), R2 (D-A at 10:10), R3 (A-D at 06:00 the next day, without the day given),
---and the circulation C1 of them, starting on the track TA.
local function file()
	return {version = 1, timetables = {R1 = timetable("09:40"), R2 = timetable("10:10", true), R3 = timetable("06:00")},
		circulations = {{id = "C1", start = {track = "TA"}, timetables = {"R1", "R2", "R3"}}}}
end

---Loads the given file of the timetables into a new register, on the tracks TA and TD.
local function load(data)
	notifications, given, spawned, logs = {}, {}, {}, {}
	_Obj = Objects()
	_Obj:addTrack("TA")
	_Obj:addTrack("TD")
	local circulations = _Obj.circulations
	circulations:setData(data)
	return circulations
end

---Makes the schematic E known, with the given end of the scenery W, while the given function runs.
---@param tile table The end of the scenery.
---@param f fun()
local function withEnd(tile, f)
	local getSchematic = _Obj.getSchematic
	tile.warpID = "W"
	tile.isSceneryEnd = function() return true end
	local schematic = {shortcut = "E", index = {getExit = function(_, exitID) return exitID == "W" and tile or nil end}}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.getSchematic = function(_, shortcut) return shortcut == "E" and schematic or getSchematic(_Obj, shortcut) end
	local ok, problem = pcall(f)
	_Obj.getSchematic = getSchematic
	assert(ok, problem)
end

T.test("a start is the time of day, maybe with the days after the first timetable, and a timetable takes the travel and stop times of its stations", function()
	local time, days = Circulations.parseStart("06:10+1")
	assert(time and time:str() == "06:10" and days == 1)
	time, days = Circulations.parseStart("9:40")
	assert(time and time:str() == "09:40" and days == nil)
	assert(Circulations.parseStart("soon") == nil and Circulations.parseStart(940) == nil)
	assert(Circulations.getDuration({stations = {{name = "A"}, {name = "B", travelTime = 6, stopTime = 1}, {name = "C", travelTime = 4, stopTime = 2}}}) == 11 * 60, "no stop at the final station")
	assert(Circulations.getPath("scenery/luascript/lk2dev.json") == "scenery/luascript/lk2dev_timetables.json")
end)

T.test("each timetable starts after the one before it, on the next day if its time has passed, or on the day given", function()
	local circulations = load(file())
	_CurrentTime = Time.hm(9, 0)
	local times = assert(circulations:findTimes(circulations.circulations[1], _CurrentTime))
	assert(times[1].start == Time.hm(9, 40) and times[1].arrival == Time.hm(10, 0))
	assert(times[2].start == Time.hm(10, 10), "the same day")
	assert(times[3].start == Time.dhms(1, 6, 0, 0), "06:00 has passed: the next day")
	local data = file()
	data.timetables.R2.start = "10:10+1"
	times = assert(load(data):findTimes(data.circulations[1], _CurrentTime))
	assert(times[2].start == Time.dhms(1, 10, 10, 0) and times[3].start == Time.dhms(2, 6, 0, 0), "a day given")
end)

T.test("the file is checked: the timetables, the circulations, their chains of stations and their starts", function()
	assert(#load(file()):check() == 0, "a good file")
	local data = file()
	data.timetables.R4 = {start = "later", stations = {{name = "A"}}}
	data.timetables.R2.stations[1].name = "X"
	-- R2 arrives at A at 10:30.
	data.timetables.R3.start = "10:35"
	table.insert(data.circulations, {id = "C1", start = {sceneryEnd = "Nowhere E"}, timetables = {"R1", "R9"}})
	local texts = {}
	for i, problem in ipairs(load(data):check()) do
		table.insert(texts, tostring(problem))
	end
	local all = table.concat(texts, "\n")
	for _, expected in ipairs({
		"Timetable R4 has no valid start time",
		"Timetable R4 has fewer than two stations",
		"Circulation C1: timetable R2 starts at X, not at D, where R1 ends",
		"Circulation C1: its ID is used twice",
		"Circulation C1: timetable R1 is in circulation C1 too",
		"Circulation C1: timetable R9 is not in the file",
		"Circulation C1: Nowhere E of its start is not an end of the scenery letting the trains in",
		"Circulation C1: its start through an end of the scenery needs a trainset (`trainset`)",
	}) do
		assert(all:find(expected, 1, true), "missing: " .. expected .. "\n" .. all)
	end
	data = file()
	data.circulations[1].start = {track = "NoSuchTrack", trainset = "trainset broken"}
	all = ""
	for i, problem in ipairs(load(data):check()) do
		all = all .. tostring(problem) .. "\n"
	end
	assert(all:find("track NoSuchTrack of its start does not exist", 1, true) and all:find("must start with `trainset`", 1, true), all)
	-- An end of the scenery without the track ID behind it, as when the entry is planned.
	data = file()
	data.circulations[1].start = {sceneryEnd = "E W", trainset = "trainset x endtrainset"}
	local circulations = load(data)
	withEnd({sceneryEndIn = true, sceneryEndSpawnTrack = "x"}, function()
		all = ""
		for i, problem in ipairs(circulations:check()) do
			all = all .. tostring(problem) .. "\n"
		end
	end)
	assert(all:find("end of the scenery W on schematic E has no track ID", 1, true), all)
	-- A station of the map the train passes between A and D: B.
	local findMissing = _MapIndex.findMissingStation
	_MapIndex.findMissingStation = function(_, from, to) return (from == "A" and to == "D") and "B" or nil end
	all = ""
	for i, problem in ipairs(load(file()):check()) do
		all = all .. tostring(problem) .. "\n"
	end
	_MapIndex.findMissingStation = findMissing
	assert(all:find("Timetable R1: between A and D the train passes the station B", 1, true) and not all:find("R2:", 1, true), all)
end)

---Puts a train with a driver, without a timetable yet, on the given track.
local function putTrain(trackID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[{timetable = "none"}] = 1
	track.occupied = true
end

T.test("a circulation on a track starts once its train is there, its trainset put on the tracks first, and the client is told if it does not come", function()
	local data = file()
	data.circulations[1].start.trainset = "trainset none TA 0 0 node -1 0 loco dynamic x y 0 headdriver 3 0 enddynamic endtrainset"
	local circulations = load(data)
	_CurrentTime = Time.hm(9, 0)
	circulations:update()
	assert(#spawned == 1 and #given == 0, "the trainset put on the tracks")
	circulations:update()
	assert(#spawned == 1, "once")
	_CurrentTime = Time.hm(9, 3)
	circulations:update()
	assert(notifications[#notifications] == "Circulation C1: no train with a driver has come onto track TA of its start", tostring(notifications[#notifications]))
	putTrain("TA")
	circulations:update()
	assert(#given == 1 and _Obj:getTimetable("R1") and _Obj:getTimetable("R1").stations[1].departure == Time.hm(9, 40))
	assert(notifications[#notifications] == "Circulation C1 starts with R1 at 09:40", tostring(notifications[#notifications]))
	-- Its crew has prepared it: its driver changes the cab at once, if it stands the wrong way.
	assert(_Obj.trainTracker:isPrepared("R1"))
	-- Not after it has moved.
	_Obj.trainTracker.frontEntered.R1 = {TD = 1}
	assert(not _Obj.trainTracker:isPrepared("R1"))
end)

T.test("a disabled circulation is as if it was not there: not checked, its trainset not put on the tracks, and no timetables given", function()
	local data = file()
	data.circulations[1].start.trainset = "trainset none TA 0 0 node -1 0 loco dynamic x y 0 headdriver 3 0 enddynamic endtrainset"
	data.circulations[1].disabled = true
	-- Its problems do not count either: an unknown track, and a timetable of another circulation.
	data.circulations[1].start.track = "TX"
	table.insert(data.circulations, {id = "C2", start = {track = "TD"}, timetables = {"R2"}})
	local circulations = load(data)
	assert(#circulations:check() == 0, tostring(circulations:check()[1]))
	_CurrentTime = Time.hm(9, 0)
	putTrain("TA")
	circulations:update()
	circulations:update()
	assert(#spawned == 0 and #given == 0 and _Obj:getTimetable("R1") == nil, "nothing of C1")
	local r1 = _Obj:addTimetable("R1", file().timetables.R1, Time.hm(9, 40))
	r1["return"] = nil
	assert(not ReturnTimetables.hasNext(r1), "R1 is of no circulation")
end)

T.test("the trainsets of no circulation are put on the tracks once when the session starts", function()
	local data = file()
	data.trainsets = {"trainset none T1 0 0 node -1 0 sm42 dynamic x y 0 headdriver 3 0 enddynamic endtrainset"}
	local circulations = load(data)
	_CurrentTime = Time.hm(9, 0)
	circulations:update()
	circulations:update()
	assert(#spawned == 1 and spawned[1]:find("sm42", 1, true))
end)

T.test("a circulation starting when the session runs starts from the timetable going on or coming next, at the station of its track", function()
	-- At 10:05, R1 has finished: R2 starts at D, but the train stands on TA, at A: R3 the next day.
	local circulations = load(file())
	_CurrentTime = Time.hm(10, 5)
	circulations:update()
	assert(circulations.starts.C1.index == 3, tostring(circulations.starts.C1.index))
	-- On TD, at D: R2.
	local data = file()
	data.circulations[1].start.track = "TD"
	circulations = load(data)
	circulations:update()
	assert(circulations.starts.C1.index == 2)
	putTrain("TD")
	circulations:update()
	assert(_Obj:getTimetable("R2") and _Obj:getTimetable("R1") == nil)
	assert(not _Obj.trainTracker:isPrepared("R2"), "a train the server has not placed: its crew may have to go to the other cab")
end)

T.test("a group of cars left on the way at the station of its track starts in the train it is left from, coupled to its locomotive", function()
	-- R4 A-B-D at 09:40 stops at B from 09:50 to 10:30: the group G2 is left there for R5, B-D at 11:00. The train stands at B on TB.
	local r4 = timetable("09:40")
	r4.stations = {{name = "A", track = "1", speed = 100}, {name = "B", track = "3", travelTime = 10, stopTime = 40}, {name = "D", track = "2", travelTime = 10}}
	local r5 = {start = "11:00", category = "R", stations = {{name = "B", track = "3", speed = 100}, {name = "D", track = "2", travelTime = 10}}}
	local data = {version = 1, timetables = {R4 = r4, R5 = r5}, circulations = {
		{id = "L", part = "locomotive", start = {track = "TB", trainset = "trainset x y 0 0 endtrainset"}, timetables = {"R4"}},
		{id = "G2", part = "cars", vehicles = {"b"}, start = {track = "TB"}, timetables = {"R4", "R5"}},
	}}
	local getStation = _MapIndex.getStationForTrack
	---@diagnostic disable-next-line: duplicate-set-field
	_MapIndex.getStationForTrack = function(_, trackID) return trackID == "TB" and "B" or getStation(_, trackID) end
	local circulations = load(data)
	_CurrentTime = Time.hm(10, 5)
	local times = assert(circulations:findTimes(data.circulations[2], _CurrentTime))
	assert(times[1].arrival:str() == "09:50" and times[1].departure:str() == "10:30", times[1].arrival:str())
	assert(circulations:pickStart(data.circulations[2], times) == 1, "in R4, not R5, starting at B")
	assert(circulations:getStartPartner(data.circulations[2], "R4") == data.circulations[1])
	-- Once the train has left B: R5.
	_CurrentTime = Time.hm(10, 35)
	assert(circulations:pickStart(data.circulations[2], assert(circulations:findTimes(data.circulations[2], _CurrentTime))) == 2)
	_MapIndex.getStationForTrack = getStation
end)

T.test("a circulation starting through an end of the scenery is planned to come in there", function()
	local data = file()
	data.circulations[1].start = {sceneryEnd = "E W", trainset = "trainset none X 0 0 node -1 0 loco dynamic x y 0 headdriver 3 0 enddynamic endtrainset"}
	local circulations = load(data)
	local planned = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.entrySchedule.plan = function(_, schematic, exitID, number, startTime) table.insert(planned, string.format("%s %s %s %s", schematic.shortcut, exitID, number, startTime:strDays())) return {} end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.entrySchedule.setTrainset = function(_, trainset) table.insert(planned, trainset:sub(1, 8)) return {} end
	_CurrentTime = Time.hm(9, 0)
	withEnd({sceneryEndIn = true}, function()
		circulations:update()
		assert(table.concat(planned, "|") == "E W R1 d:0 09:40:00|trainset", table.concat(planned, "|"))
		circulations:update()
	end)
	assert(#planned == 2, "once")
	-- Its next timetable starts on the next day, more than 12 hours ahead: the day is told, as the nearest 05:00 has passed.
	data.timetables.R2.start = "05:00+1"
	circulations = load(data)
	planned = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.entrySchedule.plan = function(_, _, _, number, startTime) table.insert(planned, number .. " " .. startTime:strDays()) return {} end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.entrySchedule.setTrainset = function() return {} end
	_CurrentTime = Time.hm(14, 0)
	withEnd({sceneryEndIn = true}, function() circulations:update() end)
	_CurrentTime = Time.hm(9, 0)
	assert(planned[1] == "R2 d:1 05:00:00", tostring(planned[1]))
end)

T.test("the preview of a timetable tells where the train stops, as the timetable issued does", function()
	local data = timetable("09:40")
	table.insert(data.stations, 2, {name = "B", travelTime = 5, stopTime = 2})
	table.insert(data.stations, 3, {name = "C", travelTime = 5})
	local preview = Circulations.preview("R1", data)
	local function stops(i)
		local entry = preview.stations[i]
		return entry.arrival ~= nil and entry.departure ~= entry.arrival
	end
	assert(#preview.stations == 4 and stops(2) and not stops(3) and stops(4))
	assert(preview.stations[1].track == "1" and preview.stations[1].speed == 100)
end)

T.test("a group of cars waiting for a train coming with other groups is taken at its first station, and the cars wait by station", function()
	-- L brings G1 from R1 to D, and goes on as R2 with G1; G2 has come to D by P, and joins R2 there.
	local p = timetable("08:00")
	local data = {version = 1, timetables = {R1 = timetable("09:00"), R2 = timetable("10:10", true), P = p},
		circulations = {
			{id = "L", part = "locomotive", start = {track = "TA"}, timetables = {"R1", "R2"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"R1", "R2"}},
			{id = "LP", part = "locomotive", start = {track = "TA"}, timetables = {"P"}},
			{id = "G2", part = "cars", start = {track = "TA"}, timetables = {"P", "R2"}},
		}}
	p.stations[2].track = "3"
	load(data)
	local circulations = _Obj.circulations
	assert(circulations:getJoin("R2", 1) == "D" and circulations:getJoin("R2", 2) == nil and circulations:getJoin("R1", 1) == nil)
	assert(circulations:getExchange("R1") == nil, "L goes on with G1: not split")
	-- With the locomotive coming alone, it comes to the cars instead.
	data.circulations[2].timetables = {"R1"}
	load(data)
	assert(_Obj.circulations:getJoin("R2", 1) == nil)
	-- The cars wait by station: the ones at D for R2 are not the ones at its first station, A.
	circulations = _Obj.circulations
	circulations:setCarsWaiting("R1", "TD", "start TA")
	assert(circulations:getWaitingCars("R1") == nil and circulations:getWaitingCars("R1", "D") == "TD")
	circulations:setCarsWaiting("R1", "TA", "start TA")
	assert(circulations:getWaitingCars("R1") == "TA")
	circulations:takeCars("R1", "D")
	assert(circulations:getWaitingCars("R1", "D") == nil and circulations:getWaitingCars("R1") == "TA")
	circulations:takeCars("R1")
	assert(circulations:getWaitingCars("R1") == nil)
	-- A group starting on a track of D, on the way of R4, joins it there, and waits there from the start.
	data.timetables.R4 = {start = "10:30", category = "R", stations = {{name = "A", track = "1"}, {name = "D", track = "3", travelTime = 10, stopTime = 5}, {name = "E", travelTime = 10}}}
	table.insert(data.circulations, {id = "L4", part = "locomotive", start = {track = "TA"}, timetables = {"R4"}})
	table.insert(data.circulations, {id = "G4", part = "cars", start = {track = "TD"}, timetables = {"R4"}})
	load(data)
	assert(_Obj.circulations:getJoin("R4", 2) == "D" and not _Obj.circulations:hasCars("R4"))
	_Obj.circulations:update()
	assert(_Obj.circulations:getWaitingCars("R4", "D") == "TD")
end)

---Puts a vehicle of the given name on the given track.
local function put(trackID, name)
	---@type any
	local vehicle = {name = name}
	_Obj:assertGetTrack(trackID):addVehicle(vehicle)
end

---Loads two groups waiting on TA for R2, G1 come by R1 and G2 by P, with the names of the vehicles of G1 only, which stand there with the given ones.
local function loadWaiting(vehicles)
	_API.vehicleGetSceneryName = function(_, vehicle) return vehicle.name end
	load({version = 1, timetables = {R1 = timetable("09:00", true), P = timetable("08:00", true), R2 = timetable("10:10")}, circulations = {
		{id = "G1", part = "cars", start = {track = "TD"}, vehicles = {"Car1", "Car2"}, timetables = {"R1", "R2"}},
		{id = "G2", part = "cars", start = {track = "TD"}, timetables = {"P", "R2"}},
	}})
	local circulations = _Obj.circulations
	circulations:setCarsWaiting("R2", "TA", "timetable R1")
	circulations:setCarsWaiting("R2", "TA", "timetable P")
	for trackID, names in pairs(vehicles) do
		for i, name in ipairs(names) do
			put(trackID, name)
		end
		_Obj:assertGetTrack(trackID):busy()
	end
	return circulations
end

T.test("the waiting cars are found on another track after a shunting by the names of their vehicles, and the ones left there stay", function()
	local circulations = loadWaiting({TD = {"car2", "car1"}, TA = {"other"}})
	circulations:onShuntingEnded("TA", "TD", true)
	-- TD is at another station: they still wait for R2 at the station it starts at.
	assert(circulations:getWaitingCars("R2", "A", "timetable R1") == "TD")
	assert(circulations:getWaitingCars("R2", "A", "timetable P") == "TA", "their names not known, and TA not empty")
	assert(#notifications == 1 and notifications[1]:find("wait on TD now", 1, true), table.concat(notifications, "|"))
end)

T.test("the waiting cars whose names are not known are on the target track of a shunting which has left theirs empty, if it has been done", function()
	local circulations = loadWaiting({TD = {"car1", "car2"}})
	circulations:onShuntingEnded("TA", "TD", false)
	assert(circulations:getWaitingCars("R2", "A", "timetable P") == "TA")
	assert(table.concat(notifications, "|"):find("do not stand together", 1, true), "the client is told")
	circulations:onShuntingEnded("TA", "TD", true)
	assert(circulations:getWaitingCars("R2", "A", "timetable P") == "TD")
end)

T.test("the client is told if a shunting has parted the waiting cars, and once the rest is brought, they wait there", function()
	local circulations = loadWaiting({TD = {"car1"}, TA = {"car2"}})
	circulations:onShuntingEnded("TA", "TD", true)
	assert(circulations:getWaitingCars("R2", "A", "timetable R1") == "TA")
	assert(#notifications == 1 and notifications[1]:find("do not stand together", 1, true), table.concat(notifications, "|"))
	_Obj:assertGetTrack("TA"):free()
	put("TD", "car2")
	circulations:onShuntingEnded("TA", "TD", true)
	assert(circulations:getWaitingCars("R2", "A", "timetable R1") == "TD")
end)

T.test("the waiting cars brought to their train by a shunting wait no more", function()
	local circulations = loadWaiting({TD = {"car1", "car2"}})
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getConsist = function(_, id) return id == "R2" and {{vehicle = {name = "loco"}}, {vehicle = {name = "car1"}}, {vehicle = {name = "car2"}}} or nil end
	assert(circulations:areInTrain("R2", "timetable R1") and not circulations:areInTrain("R2", "timetable P"))
	circulations:onShuntingEnded("TA", "TD", true)
	assert(circulations:getWaitingCars("R2", "A", "timetable R1") == nil and circulations:getWaitingCars("R2", "A", "timetable P") == "TD")
end)

T.test("cars shunted to a parking track are taken for parked from the track they have been on, and not any more once shunted from it", function()
	local circulations = loadWaiting({TD = {"car1", "car2"}})
	local info = {TD = {parking = true}, TA = {}}
	local getSchematic = _MapIndex.getShuntingSchematicForTrack
	_MapIndex.getShuntingSchematicForTrack = function() return {index = {getTrack = function(_, id) return info[id] end}} end
	circulations:onShuntingEnded("TA", "TD", true)
	assert(circulations:getCarsParkedFrom("TD") == "TA")
	_Obj:assertGetTrack("TD"):free()
	put("TA", "car1")
	put("TA", "car2")
	circulations:onShuntingEnded("TD", "TA", true)
	_MapIndex.getShuntingSchematicForTrack = getSchematic
	assert(circulations:getWaitingCars("R2", "A", "timetable R1") == "TA" and circulations:getCarsParkedFrom("TD") == nil and circulations:getCarsParkedFrom("TA") == nil)
end)

T.test("groups of cars from several trains waiting at one station are taken one by one, the ones leaving the train first taken first", function()
	-- R2 starts at D. G3 has come by Q and goes on with L to R3; G2 has come by P and ends with R2: G2 is taken first, to be at the end.
	local data = {version = 1, timetables = {R1 = timetable("09:00"), R2 = timetable("10:10", true), R3 = timetable("11:00"), P = timetable("08:00"), Q = timetable("08:30")},
		circulations = {
			{id = "L", part = "locomotive", start = {track = "TA"}, timetables = {"R1", "R2", "R3"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"R1", "R2"}},
			{id = "G3", part = "cars", start = {track = "TA"}, timetables = {"Q", "R2", "R3"}},
			{id = "G2", part = "cars", start = {track = "TA"}, timetables = {"P", "R2"}},
			{id = "LP", part = "locomotive", start = {track = "TA"}, timetables = {"P"}},
			{id = "LQ", part = "locomotive", start = {track = "TA"}, timetables = {"Q"}},
		}}
	load(data)
	local station, origins = _Obj.circulations:getJoin("R2", 1)
	assert(station == "D" and table.concat(origins, ",") == "timetable P,timetable Q", table.concat(origins, ","))
	-- L comes alone: to G2 first, and then G3 joins.
	data.circulations[2].timetables = {"R1"}
	load(data)
	local circulations = _Obj.circulations
	station, origins = circulations:getJoin("R2", 1)
	assert(station == "D" and table.concat(origins, ",") == "timetable Q", table.concat(origins, ","))
	-- G3 waits already, but the locomotive comes to G2 only.
	circulations:setCarsWaiting("R2", "TD", "timetable Q")
	assert(circulations:getWaitingCars("R2") == nil and circulations:getWaitingCars("R2", nil, "timetable Q") == "TD")
	-- On a track of no station known: at any.
	circulations:setCarsWaiting("R2", "TZ", "timetable P")
	assert(circulations:getWaitingCars("R2") == "TZ" and circulations:getWaitingCars("R2", nil, "timetable Q") == "TD")
	circulations:takeCars("R2")
	assert(circulations:getWaitingCars("R2") == nil and circulations:getWaitingCars("R2", nil, "timetable Q") == "TD")
	circulations:takeCars("R2", nil, "timetable Q")
	assert(circulations.waitingCars.R2 == nil)
end)

T.test("a group joining a train at its start is put at its rear if it stays at the end while the train's own cars go on, and the other way", function()
	-- L brings G1 to D by R1, and goes on by R2 and R3. G2, come by P, joins at D.
	local data = {version = 1, timetables = {R1 = timetable("09:00"), R2 = timetable("10:10", true), R3 = timetable("11:00"), P = timetable("08:00")},
		circulations = {
			{id = "L", part = "locomotive", start = {track = "TA"}, timetables = {"R1", "R2", "R3"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"R1", "R2", "R3"}},
			{id = "G2", part = "cars", start = {track = "TA"}, timetables = {"P", "R2"}},
			{id = "LP", part = "locomotive", start = {track = "TA"}, timetables = {"P"}},
		}}
	local function getPlace()
		load(data)
		local _, origins, places = _Obj.circulations:getJoin("R2", 1)
		assert(#origins == 1 and origins[1] == "timetable P", table.concat(origins, ","))
		return places["timetable P"]
	end
	assert(getPlace() == "rear", tostring(getPlace()))
	data.circulations[2].timetables, data.circulations[3].timetables = {"R1", "R2"}, {"P", "R2", "R3"}
	assert(getPlace() == "front", tostring(getPlace()))
	data.circulations[2].timetables = {"R1", "R2", "R3"}
	assert(getPlace() == nil, "all go on: anywhere")
	-- As the timetable wants it then.
	data.timetables.R2.groupOrder = {"G1", "G2"}
	assert(getPlace() == "rear", tostring(getPlace()))
	data.timetables.R2.groupOrder = {"G2", "G1"}
	assert(getPlace() == "front", tostring(getPlace()))
end)

T.test("a timetable finished gets the next one of its circulation at its time in the file, however short the layover, instead of its mirror", function()
	local circulations = load(file())
	_CurrentTime = Time.hm(9, 0)
	local r1 = _Obj:addTimetable("R1", file().timetables.R1, Time.hm(9, 40))
	r1["return"] = nil
	assert(ReturnTimetables.hasNext(r1))
	local next = assert(ReturnTimetables.getNext(r1, false))
	assert(next.number == "R2" and next.start == Time.hm(10, 10) and next.circulation == "C1")
	-- A run-around would take 20 minutes from the arrival at 10:00, but R2 starts at 10:10 as planned: a train not ready by then leaves late.
	next = assert(ReturnTimetables.getNext(r1, true))
	assert(next.start == Time.hm(10, 10) and next.data ~= circulations.timetables.R2, "a copy of the data, with its start as planned")
	-- A layover of 3 minutes, e.g. of a metro.
	circulations.timetables.R2.start = "10:03"
	circulations.times = {}
	next = assert(ReturnTimetables.getNext(r1, false))
	assert(next.start == Time.hm(10, 3), tostring(next.start))
	assert(ReturnTimetables.preview(r1).id == "R2")
	-- The last timetable of the circulation has none, and a timetable of no circulation has its mirror only with the field `"return"`.
	local r3 = _Obj:addTimetable("R3", file().timetables.R3, Time.dhms(1, 6, 0, 0))
	assert(not ReturnTimetables.hasNext(r3))
	local other = _Obj:addTimetable("X1", {category = "R", ["return"] = true, stations = timetable("09:00").stations}, "09:00")
	assert(ReturnTimetables.getNext(other, false).number == "X0")
end)

T.test("the train of a finished timetable is given the next one of its circulation, and the client is told it goes on", function()
	load(file())
	_CurrentTime = Time.hm(9, 40)
	local r1 = _Obj:addTimetable("R1", file().timetables.R1, Time.hm(9, 40))
	_CurrentTime = Time.hm(10, 0)
	r1.stations[2].arrivalAct = _CurrentTime
	r1.stationTrackID = "TD"
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return {timetable = "none"} end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return true end
	for i = 1, ReturnTimetables.ISSUE_DELAY do
		_Obj.circulations:update()
		_Obj.returnTimetables:update()
	end
	local r2 = assert(_Obj:getTimetable("R2"), "issued")
	assert(r2.stations[1].departure == Time.hm(10, 10))
	assert(notifications[#notifications] == "Train R1 goes on as R2 at 10:10", tostring(notifications[#notifications]))
end)

T.test("the shunting programs are loaded again: an unchanged one goes on, a changed one takes its tasks, a removed one stops, a new one starts", function()
	local data = file()
	data.shunting = {
		{id = "P1", locomotive = "SM42-1", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}},
		{id = "P2", locomotive = "SM42-2", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}},
		{id = "P3", locomotive = "SM42-3", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}},
	}
	local circulations = load(data)
	local p1, p2 = circulations.shuntingPrograms[1], circulations.shuntingPrograms[2]
	circulations.projectPath = "projects/x.json"
	local text = nil
	local loadFile = _Utils.loadFile
	---@diagnostic disable-next-line: duplicate-set-field
	_Utils.loadFile = function(path) assert(path == "projects/x_timetables.json", path) return text end
	circulations:reloadShunting()
	assert(#circulations.shuntingPrograms == 3 and notifications[#notifications]:find("no file", 1, true), "no file: nothing changes")
	text = "{bad"
	circulations:reloadShunting()
	assert(#circulations.shuntingPrograms == 3)
	data.shunting[2] = {id = "P2", locomotive = "SM42-2", home = "H", tasks = {{start = "09:00", from = "A", to = "C"}}}
	data.shunting[3] = {id = "P4", locomotive = "SM42-4", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}}
	text = require("lua.core.json").encode(data)
	circulations:reloadShunting()
	_Utils.loadFile = loadFile
	local ids = {}
	for i, program in ipairs(circulations.shuntingPrograms) do
		table.insert(ids, program.id)
	end
	assert(table.concat(ids, ",") == "P1,P2,P4", table.concat(ids, ","))
	assert(circulations.shuntingPrograms[1] == p1 and circulations.shuntingPrograms[2] == p2 and p2.tasks[1].to == "C")
	assert(circulations:getShuntingProgram("P4") and not circulations:getShuntingProgram("P3"))
	assert(#circulations.shunting == 3 and notifications[#notifications]:find("3", 1, true), notifications[#notifications])
	-- The commands by the ID of a program.
	_Obj:controlShuntingProgramByID("P3", "stop")
	assert(notifications[#notifications]:find("P3", 1, true) and p1.state == "ready")
	_Obj:startShuntingProgram("P1", 2)
	assert(notifications[#notifications]:find("2", 1, true) and p1.index == 1)
	_Obj:controlShuntingProgramByID("P1", "stop")
	assert(p1.state == "stopped")
	_Obj:startShuntingProgram("P1", 1)
	assert(p1.state == "ready" and p1.index == 1)
end)

T.finish()
