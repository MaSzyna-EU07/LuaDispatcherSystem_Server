-- The return timetables: a train whose timetable has the field `"return"` gets the mirror of it under the other number of its pair once it has
-- finished it, departing after the time to turn around, and its locomotive runs around it if it cannot go the other way otherwise. The way back
-- of the way back is the timetable it has come from again.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
local logs = {}
_Log = {write = function(text) table.insert(logs, text) end}

local notifications, given, consists = {}, {}, {}
_API = setmetatable({
	canSetTimetableText = function() return true end,
	vehicleSetTimetable = function(_, vehicle, text) table.insert(given, text) return true end,
	-- A vehicle with a driver who has dropped the timetable name at the end of its route.
	trainGetName = function(_, vehicle) return vehicle.driver and "none" or nil end,
}, {__index = function() return function() end end})
-- No station is on a schematic, so no way through the map is looked for (see `ServerTimetable:markReversals()`).
_MapIndex = {getSchematicForStation = function() return nil end}
_Com = setmetatable({
	notify = function(_, text) table.insert(notifications, tostring(text)) end,
	setTrainConsist = function(_, timetableID, vehicles) consists[timetableID] = #vehicles end,
}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")

-- R1: A (10:00, track 2) -> B (stop 1 min) -> C (pass) -> D (10:20, track 1), the speed 100 up to C and 60 from there, two tracks up to B
-- and one from there.
local DATA = {category = "R", name = "Test", stations = {
	{name = "A", track = "2", km = 0, speed = 100, tracks = 2},
	{name = "B", km = 5, travelTime = 6, stopTime = 1, tracks = 1},
	{name = "C", km = 9, travelTime = 4},
	{name = "D", track = "1", km = 15, speed = 60, travelTime = 9},
}}

---Returns a copy of the timetable data with the given field `"return"`.
local function withReturn(value)
	local data = {}
	for k, v in pairs(DATA) do data[k] = v end
	data["return"] = value
	return data
end

T.test("the mirror goes back through the stations with their stops, travel times and kilometers, each section keeping its speed and tracks", function()
	local back = ReturnTimetables.mirror(withReturn(15), "R1", "3", false)
	local names, travel, stop, speed, tracks, km = {}, {}, {}, {}, {}, {}
	for i, station in ipairs(back.stations) do
		names[i], travel[i], stop[i] = station.name, tostring(station.travelTime), tostring(station.stopTime)
		speed[i], tracks[i], km[i] = tostring(station.speed), tostring(station.tracks), tostring(station.km)
	end
	assert(table.concat(names, ",") == "D,C,B,A")
	assert(table.concat(travel, ",") == "nil,9,4,6", table.concat(travel, ","))
	assert(table.concat(stop, ",") == "nil,nil,1,nil", table.concat(stop, ","))
	-- A speed applies before its station: D-C at 60 (also from the start at D), C-B and B-A at 100, given at B, before which it applies.
	assert(table.concat(speed, ",") == "60,nil,100,nil", table.concat(speed, ","))
	-- D-C and C-B on one track (past B on the way there), B-A on two.
	assert(table.concat(tracks, ",") == "1,nil,2,nil", table.concat(tracks, ","))
	assert(table.concat(km, ",") == "15,9,5,0")
	assert(back.stations[1].track == "3" and back.stations[2].track == nil and back.stations[4].track == "2", "where it stands, and the first track")
	assert(back["return"].turnaround == 15 and back["return"].number == "R1", "it comes back under its number now")
	assert(back.category == "R" and back.name == "Test")
	assert(ReturnTimetables.mirror(DATA, "R1", nil, true).stations[1].runAround == true)
end)

T.test("the way back of the way back is the timetable it has come from, with the tracks of the stations between", function()
	local data = withReturn(true)
	data.stations = {DATA.stations[1], {name = "B", track = "3", km = 5, travelTime = 6, stopTime = 1, tracks = 1}, DATA.stations[3], DATA.stations[4]}
	local back = ReturnTimetables.mirror(data, "R1", "1", false)
	assert(back.stations[3].name == "B" and back.stations[3].track == nil, "the trains of the other direction stop on other tracks")
	local again = ReturnTimetables.mirror(back, "R0", "4", true)
	assert(again.stations[2].name == "B" and again.stations[2].track == "3", "track 3 again")
	assert(again.stations[1].track == "4" and again.stations[1].runAround == true, "where it stands, running around")
	assert(again["return"] == true and again.category == "R", "under its own return again")
	assert(data.stations[1].track == "2" and data.stations[1].runAround == nil, "the timetable it has come from stays")
	assert(ReturnTimetables.mirror(again, "R1", "1", false).stations[3].track == nil, "and back the same way")
end)

T.test("the number of the way back is the other one of its pair, unless one is given", function()
	-- The first two digits swap, and the last one changes its parity.
	assert(ReturnTimetables.getNumber("MPE1213") == "MPE2112")
	assert(ReturnTimetables.getNumber("MPE2112") == "MPE1213", "and back")
	-- X0 and XX go into each other.
	assert(ReturnTimetables.getNumber("ROJ11899") == "ROJ10898")
	assert(ReturnTimetables.getNumber("ROJ10898") == "ROJ11899")
	assert(ReturnTimetables.getNumber("TLK30100") == "TLK33101" and ReturnTimetables.getNumber("TLK33101") == "TLK30100")
	-- Fewer than three digits: only the parity.
	assert(ReturnTimetables.getNumber("R12") == "R13" and ReturnTimetables.getNumber("R1") == "R0")
	assert(ReturnTimetables.getNumber("ROJ11899", "ROJ5") == "ROJ5")
	assert(ReturnTimetables.getNumber("EXTRA") == nil)
end)

T.test("the way back departs after the time to turn around from the planned arrival, also if the train has come late", function()
	local timetable = {stations = {{arrival = Time.hm(10, 20), arrivalAct = Time.hm(10, 18)}}}
	assert(ReturnTimetables.getStartTime(timetable, 15):str() == "10:35", "early")
	timetable.stations[1].arrivalAct = Time.hm(10, 31)
	assert(ReturnTimetables.getStartTime(timetable, 15):str() == "10:35", "late: it leaves late")
	timetable.stations[1].arrival = Time.hms(10, 20, 30)
	assert(ReturnTimetables.getStartTime(timetable, 15):str() == "10:36", "rounded up to the whole minute")
	timetable.stations[1].arrival = nil
	assert(ReturnTimetables.getStartTime(timetable, 15):str() == "10:46", "the actual arrival only without a planned one")
end)

---Loads a station track T1 and the train R1 with the given field `"return"`, finished on T1 at 10:20, whose driver can or cannot go
---the other way. Returns the timetable and the runs-around started.
local function finish(value, canReverse)
	_CurrentTime = Time.hm(10, 0)
	notifications, given, logs = {}, {}, {}
	_Obj = Objects()
	_Obj:addTrack("T1")
	local timetable = _Obj:addTimetable("R1", withReturn(value), "10:00")
	_CurrentTime = Time.hm(10, 20)
	local final = timetable.stations[#timetable.stations]
	final.arrivalAct = _CurrentTime
	timetable.stationTrackID = "T1"
	local driver = {driver = true}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return driver end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return canReverse end
	-- The train is on no track the stand-ins know of, so that its driver can be found only by its vehicle.
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getTracks = function() return {} end
	local runArounds = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.startRunAround = function(_, track, givenStanding) table.insert(runArounds, track.id .. (givenStanding and " standing" or "")) end
	return timetable, runArounds
end

---Runs the loop of the server for the given number of seconds.
local function wait(seconds)
	for i = 1, seconds do
		_Obj.circulations:update()
		_Obj.returnTimetables:update()
	end
end

T.test("a train with a return gets its return timetable once it has stopped, and it comes back under its number again", function()
	finish(true, true)
	wait(ReturnTimetables.ISSUE_DELAY - 1)
	assert(_Obj:getTimetable("R0") == nil and #given == 0, "not before it has stopped")
	wait(1)
	local back = assert(_Obj:getTimetable("R0"), "issued")
	assert(#given == 1 and notifications[#notifications] == "Train R1 goes back as R0 at 10:30", tostring(notifications[#notifications]))
	-- A cab change: 10 minutes after the planned arrival at 10:20.
	assert(back.stations[1].name == "D" and back.stations[1].departure:str() == "10:30" and back.stations[4].name == "A")
	assert(consists.R1 == 0, "the client forgets the consist of R1, as its vehicles go on as R0")
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(#given == 1, "issued once")
	-- R0 finishes too, and goes back as R1 again.
	back.stations[#back.stations].arrivalAct = Time.hm(10, 50)
	back.stationTrackID = "T1"
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(#given == 2 and _Obj:getTimetable("R1").stations[1].name == "A", "R1 again: " .. tostring(notifications[#notifications]))
end)

T.test("a locomotive which cannot go the other way runs around its train, which takes longer", function()
	local _, runArounds = finish(true, false)
	wait(ReturnTimetables.ISSUE_DELAY)
	local back = assert(_Obj:getTimetable("R0"))
	assert(back:hasRunAroundAt(1) and #runArounds == 1 and runArounds[1] == "T1 standing", "the run-around is started, uncoupling by a command: " .. tostring(runArounds[1]))
	-- The station it stands at is left out of the timetable for the driver until it leaves, so that its W4 does not turn shunting
	-- into driving as a train (see `TrainCommands.giveRunAroundHere()`).
	assert(back.runAroundHere == 1 and #given == 1 and not given[1]:find("| D %d") and given[1]:find("| C %d") and not given[1]:find("@", 1, true), given[1])
	assert(back.stations[1].departure:str() == "10:40", "20 minutes: " .. back.stations[1].departure:str())
end)

T.test("the time to turn around and the number can be given, and a train without a return gets none", function()
	finish({turnaround = 5, number = "R7"}, true)
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(_Obj:getTimetable("R7") and _Obj:getTimetable("R7").stations[1].departure:str() == "10:25")
	finish(nil, true)
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(#given == 0 and _Obj:getTimetable("R0") == nil)
end)

T.test("the driver is found by the vehicle known when the train has finished, as it drops the timetable name at the end of its route", function()
	finish(true, false)
	local driver = _Obj.trainTracker:findDriverVehicle("R1")
	-- The run-around is known now, and not later, as the consist is read by the driver too.
	---@type boolean?
	local canReverse = false
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return canReverse end
	_Obj.circulations:update()
	_Obj.returnTimetables:update()
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return nil end
	canReverse = nil
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(driver and _Obj:getTimetable("R0") and _Obj:getTimetable("R0"):hasRunAroundAt(1), tostring(notifications[#notifications]))
end)

T.test("a driver who has left the vehicle known since the end of the timetable is looked for on the tracks of the train", function()
	finish(true, true)
	local known = assert(_Obj.trainTracker:findDriverVehicle("R1"))
	_Obj.circulations:update()
	_Obj.returnTimetables:update()
	-- Gone to the other end of the train, e.g. to change the cab.
	known.driver = nil
	local other = {driver = true}
	local givenTo = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findNamelessDriver = function() return other end
	local setTimetable = _API.vehicleSetTimetable
	_API.vehicleSetTimetable = function(_, vehicle, text) table.insert(givenTo, vehicle) return true end
	wait(ReturnTimetables.ISSUE_DELAY)
	_API.vehicleSetTimetable = setTimetable
	assert(#givenTo == 1 and givenTo[1] == other, tostring(notifications[#notifications]))
end)

T.test("a train whose driver is not found gets no return timetable, and the client is told why", function()
	finish(true, true)
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return nil end
	wait(ReturnTimetables.ISSUE_DELAY)
	assert(#given == 0 and notifications[#notifications] == "Train R1 gets no return timetable: its driver is not found", tostring(notifications[#notifications]))
end)

T.finish()
