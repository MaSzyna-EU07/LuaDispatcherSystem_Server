-- Parking a train of a circulation during its long layover: planning the parking track, the move there and back, and the decision
-- when its next timetable is issued. The station of the run-around (`test_run_around.lua`), with TX behind the east switch as its parking track.
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
local Parking = require("lua.Parking")
_Random = require("lua.core.Random")(1)
_CurrentTime = Time.hm(10, 0)

local commands, notifications = {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, string.format("%s:%s %s %s", vehicle.name, values.str, values.num1, values.num2)) end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
_MapIndex = require("lua.MapIndex")()

-- A station with the platform track T1 between the switches W1 and W2, and the track T2 next to it. TA and TX are behind the switches.
--   y=1:                 /T2 ═ T2 ═ T2 ═ T2 ═ T2\
--   y=2:  TA  TA*  >    W1    <   T1  T1*  T1  T1   >    W2    <   TX  TX*  TX
--        (x=1..2)  x3   x4   x5  (x=6..9)         x10   x11  x12  (x=13..15)      * = shunting target
local tiles = {
	["1,2"] = {id = "track-", trackID = "TA"},
	["2,2"] = {id = "track-", trackID = "TA", shuntTarget = true},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_A", semaphoreAllowShunt = true},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1"},
	["5,2"] = {id = "semaphore7", trackID = "TW1", semaphoreID = "S_1W", semaphoreAllowShunt = true},
	["6,2"] = {id = "track-", trackID = "T1"},
	["7,2"] = {id = "track-", trackID = "T1", shuntTarget = true, stationName = "Station", stationTrack = "1"},
	["8,2"] = {id = "track-", trackID = "T1"},
	["9,2"] = {id = "track-", trackID = "T1"},
	["10,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_1E", semaphoreAllowShunt = true},
	["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2"},
	["12,2"] = {id = "semaphore7", trackID = "TW2", semaphoreID = "S_X", semaphoreAllowShunt = true},
	["13,2"] = {id = "track-", trackID = "TX"},
	["14,2"] = {id = "track-", trackID = "TX", shuntTarget = true, parkingTrack = true},
	["15,2"] = {id = "track-", trackID = "TX"},
	["5,1"] = {id = "curve6", trackID = "T2"},
	["6,1"] = {id = "track-", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2", stationName = "Station", stationTrack = "2"},
	["8,1"] = {id = "track-", trackID = "T2"},
	["9,1"] = {id = "track-", trackID = "T2"},
	["10,1"] = {id = "curve7", trackID = "T2"},
}

-- Only the locomotive has a driver, and so the name of the train: the cars have none, as in the simulator.
local loco, car1, car2 = {name = "loco", timetable = "TME1"}, {name = "car1"}, {name = "car2"}
local function track(id) return _Obj:assertGetTrack(id) end
---A vehicle enters a track, as the simulator reports it.
local function enter(trackID, vehicle)
	_Ticks = _Ticks + 1
	track(trackID):addVehicle(vehicle)
	if not track(trackID).occupied then
		track(trackID):busy()
	end
end
local function free(trackID) track(trackID):free() end

---Creates the station and the timetable of the train, which is at its second station, with or without a run-around there.
---@param runAround boolean Whether the timetable has a run-around at the station.
---@param stopTime number|false? The stopping time at the station in minutes, 20 by default, `false` for no stop.
local function createStation(runAround, stopTime)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 15, h = 2, tiles = tiles})
	_MapIndex:generate()
	local timetable = _Obj:addTimetable("TME1", {category = "TME", stations = {
		{name = "Start", stopTime = 1},
		{name = "Station", travelTime = 10, stopTime = stopTime == nil and 20 or stopTime, runAround = runAround},
		{name = "Start", travelTime = 10},
	}}, "10:00")
	timetable.currentStation = 2
	commands, notifications = {}, {}
	_Ticks = 0
end

---Sets up the station with the train standing on T1, having arrived from the west: the locomotive is at its east end.
---@param runAround boolean? `false` if the timetable has no run-around at the station.
---@param stopTime number|false? See `createStation()`.
local function setUp(runAround, stopTime)
	createStation(runAround ~= false, stopTime)
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	enter("T1", car2)
end

---Waits the given number of seconds, updating the parkings every second.
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_Obj:updateParkings()
	end
end

T.test("a parking track is found ahead of the train, and not one which is taken, of another carrier, or too short", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local plan = assert(Parking.plan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TX" and plan.start == "S_1E" and not plan.changeDirection)
	-- Of a carrier: only for its trains.
	schematic.index:getTrack("TX").carrier = "KM"
	assert(Parking.plan(schematic, "T1", "TME1", nil) == nil and Parking.plan(schematic, "T1", "TME1", "IC") == nil)
	assert(Parking.plan(schematic, "T1", "TME1", "KM"), "of its carrier")
	schematic.index:getTrack("TX").carrier = nil
	-- Taken by a train.
	enter("TX", {name = "other"})
	assert(Parking.plan(schematic, "T1", "TME1", nil) == nil)
end)

T.test("a parking track behind the train is gone to the other way, the driver changing the cab first", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.index:getTrack("TX").parking = nil
	schematic.index:getTrack("TA").parking = true
	local plan = assert(Parking.plan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TA" and plan.start == "S_1W" and plan.changeDirection)
	_Obj:startParking(track("T1"), "TME1", plan, Time.hm(11, 0))
	assert(commands[1] == "loco:Change_direction 0 0", table.concat(commands, ","))
end)

T.test("the whole train goes to the parking track, stays there, and comes back before its departure, its driver waiting for orders", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.dispatcher.trains.TME1 = {}
	local plan = assert(Parking.plan(schematic, "T1", "TME1", nil))
	_Obj:startParking(track("T1"), "TME1", plan, Time.hm(10, 30))
	local parking = assert(_Obj:getParking("TME1"))
	assert(#commands == 0, "no uncoupling: " .. table.concat(commands, ","))
	assert(_Obj:isParkingTaken("TX") and not Parking.canTake(schematic, "TX", nil, nil), "taken by the parking")
	wait(19)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "too early")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the shunting signal in front of the train")
	-- The whole train goes to TX.
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	wait(1)
	assert(parking.state == "parked", parking.state)
	-- Not back before its time.
	wait(60)
	assert(parking.state == "parked" and #commands == 0)
	_CurrentTime = Time.hm(10, 30)
	wait(1)
	assert(parking.state == "back" and commands[1] == "loco:Change_direction 0 0", parking.state .. " " .. table.concat(commands, ","))
	-- The cab change: to another vehicle, as the consist is not known here (`TrainTracker:startCabChange()`).
	wait(180 + 19)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "too early")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "the shunting signal back to the platform")
	commands = {}
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T1", vehicle)
	end
	free("TX")
	free("TW2")
	wait(1)
	assert(_Obj:getParking("TME1") == nil and commands[1] == "loco:Wait_for_orders 0 0", table.concat(commands, ","))
	assert(schematic.dispatcher.trains.TME1 == nil, "a new plan from the platform")
	_CurrentTime = Time.hm(10, 0)
end)

T.test("the way back taken by another train is tried again, and the client is told once", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	_Obj:startParking(track("T1"), "TME1", assert(Parking.plan(schematic, "T1", "TME1", nil)), Time.hm(10, 0))
	local parking = assert(_Obj:getParking("TME1"))
	wait(20)
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	wait(1)
	enter("T1", {name = "intruder"})
	notifications = {}
	wait(100)
	assert(parking.state == "parked" and #notifications == 1 and notifications[1]:find("no free way back", 1, true), table.concat(notifications, "|"))
end)

T.test("the train of a circulation is parked when its layover is long enough, the parking of its circulation allows it, and it stays long enough", function()
	setUp()
	local ReturnTimetables = require("lua.ReturnTimetables")
	local returns = ReturnTimetables()
	local timetable = _Obj:assertGetTimetable("TME1")
	local function next(start, parking)
		return {start = start, circulation = "C1", parking = parking, data = {stations = {{}}}}
	end
	_CurrentTime = Time.hm(10, 0)
	assert(returns:planParking(timetable, next(Time.hm(10, 20)), track("T1"), false) == nil, "20 minutes: shorter than 30")
	local planned = assert(returns:planParking(timetable, next(Time.hm(10, 45)), track("T1"), false))
	local back = planned.backAt:getInt()
	-- The cab change to the other end of the train comes on top: the consist is not known here (`TrainTracker:getCabChangeTime()`).
	assert(back >= Time.hm(10, 32):getInt() and back <= Time.hm(10, 37):getInt(), "5 to 10 minutes and the cab change before: " .. planned.backAt:str())
	assert(returns:planParking(timetable, next(Time.hm(10, 25), 20), track("T1"), true) == nil, "with a run-around back 20-30 minutes before: too short a stay")
	planned = assert(returns:planParking(timetable, next(Time.hm(11, 30)), track("T1"), true))
	back = planned.backAt:getInt()
	assert(back >= Time.hm(10, 57):getInt() and back <= Time.hm(11, 7):getInt(), planned.backAt:str())
	assert(returns:planParking(timetable, next(Time.hm(11, 30), 0), track("T1"), false) == nil, "not parked in its circulation")
	assert(returns:planParking(timetable, next(Time.hm(10, 45), 60), track("T1"), false) == nil, "shorter than the parking of its circulation")
	local noCirculation = next(Time.hm(11, 30))
	noCirculation.circulation = nil
	assert(returns:planParking(timetable, noCirculation, track("T1"), false) == nil, "a mirror is not parked")
	-- The carrier of the circulation: only its parking tracks besides the ones of nobody.
	_Obj:assertGetSchematic("ST").index:getTrack("TX").carrier = "KM"
	assert(returns:planParking(timetable, next(Time.hm(11, 30)), track("T1"), false) == nil, "a track of another carrier")
	local ofKM = next(Time.hm(11, 30))
	ofKM.carrier = "KM"
	assert(returns:planParking(timetable, ofKM, track("T1"), false), "of its carrier")
end)

-- A circulation starting on the parking track TX: its train goes to its platform before it departs.
local START_DATA = {category = "TME", stations = {{name = "Station", track = "1"}, {name = "Start", travelTime = 10}}}

---Starts the circulation C1 of the timetable of the given data, departing at 10:30, on the given track, and returns the data given
---to the train and whether it goes shunting first, see `Circulations:startCirculation()`.
---@param trackID string The track.
---@param data table The data of the timetable.
---@return table?, boolean?
local function startCirculation(trackID, data)
	local circulations = _Obj.circulations
	circulations.timetables.TME1 = data
	local given, shunting = nil, nil
	---@diagnostic disable-next-line: duplicate-set-field
	track(trackID).setTimetable = function(_, number, timetableData, start, driver, shuntingFirst)
		given, shunting = timetableData, shuntingFirst
		return true
	end
	circulations:startCirculation({id = "C1", start = {track = trackID}, timetables = {"TME1"}}, {index = 1, spawned = true}, {{start = Time.hm(10, 30)}})
	return given, shunting
end

---Sets up the station with the train of a circulation standing on TX, its timetable given, departing at 10:30 from track 1.
---@param facingOut boolean Whether it faces west, towards the platform, from the end of the tracks, so that its front is not known.
---@return Parking
local function setUpStart(facingOut)
	createStation(false)
	_CurrentTime = Time.hm(10, 0)
	if facingOut then
		for _, vehicle in ipairs({car2, car1, loco}) do
			enter("TX", vehicle)
		end
		_Obj.trainTracker.towards.TME1 = "TW2"
	else
		for _, vehicle in ipairs({loco, car1, car2}) do
			enter("TW2", vehicle)
			enter("TX", vehicle)
		end
		free("TW2")
	end
	local given, shunting = startCirculation("TX", START_DATA)
	-- Shunting until the train is back at the platform, without the mark of the run-around, which would turn a multiple unit round there.
	assert(given == START_DATA and shunting == true and not START_DATA.stations[1].runAround, "the timetable given, the driver shunting")
	return assert(_Obj:getParking("TME1"), "taken for parked")
end

---Lets the train of `setUpStart()` go back: when it goes, after the given cab change, gets the shunting signal to the platform, and is back there.
---@param parking Parking The parking.
---@param cabChange boolean Whether the driver changes the cab first.
local function goBackFromStart(parking, cabChange)
	wait(1)
	local backAt = assert(parking.backAt, "the time to go back known")
	-- The cab change to the other end of the train comes on top: the consist is not known here (`TrainTracker:getCabChangeTime()`).
	local earliest, latest = cabChange and Time.hm(10, 17) or Time.hm(10, 20), cabChange and Time.hm(10, 22) or Time.hm(10, 25)
	assert(backAt:getInt() >= earliest:getInt() and backAt:getInt() <= latest:getInt(), "5 to 10 minutes and the cab change before: " .. backAt:str())
	wait(60)
	assert(parking.state == "parked" and #commands == 0, "not before its time: " .. table.concat(commands, ","))
	_CurrentTime = backAt
	wait(1)
	assert(parking.state == "back", parking.state)
	assert((commands[1] == "loco:Change_direction 0 0") == cabChange, table.concat(commands, ","))
	wait(cabChange and 180 + 19 or 19)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "too early")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "the shunting signal to the platform")
	commands = {}
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T1", vehicle)
	end
	free("TX")
	free("TW2")
	wait(1)
	assert(_Obj:getParking("TME1") == nil and commands[1] == "loco:Wait_for_orders 0 0", table.concat(commands, ","))
	-- Told as a train taken from the parking track, not one parked from the platform.
	assert(notifications[#notifications] == "Taking TME1 from parking track TX to T1: there, waits for its departure", tostring(notifications[#notifications]))
	_CurrentTime = Time.hm(10, 0)
end

T.test("a train of a circulation starting on a parking track facing away from the platform goes there before its departure, its driver changing the cab", function()
	goBackFromStart(setUpStart(false), true)
end)

T.test("a train of a circulation starting on a parking track facing the platform from the end of the tracks goes there without a cab change", function()
	goBackFromStart(setUpStart(true), false)
end)

T.test("the train of a circulation starting on a parking track goes to the track of its first station, or any one, and the client is told if there is none", function()
	createStation(false)
	local function platformOf(station, stationTrack)
		return Parking.findPlatform(_Obj:assertGetSchematic("ST"), station, stationTrack)
	end
	assert(platformOf("Station", "1") == "T1")
	assert(platformOf("Station", nil) == "T1", "the first track a shunting move can go to")
	assert(platformOf("Station", "2") == nil, "no shunting target")
	assert(platformOf("Elsewhere", "1") == nil)
	enter("TX", loco)
	local given, shunting = startCirculation("TX", {stations = {{name = "Elsewhere"}, {name = "Start"}}})
	assert(given and _Obj:getParking("TME1") == nil and not shunting, "not taken for parked")
	local told = 0
	for _, text in ipairs(notifications) do
		told = told + (text:find("Elsewhere", 1, true) and 1 or 0)
	end
	assert(told == 1, table.concat(notifications, "|"))
	-- Not a parking track: the train departs from where it stands.
	enter("T1", {name = "loco2", timetable = "TME1"})
	given, shunting = startCirculation("T1", START_DATA)
	assert(given and _Obj:getParking("TME1") == nil and not shunting)
end)

T.test("a train which has come back to the platform before its route has been set is back, and is dispatched from there", function()
	local parking = setUpStart(false)
	wait(1)
	_CurrentTime = assert(parking.backAt)
	wait(1)
	assert(parking.state == "back")
	-- Its driver goes at once, past the shunting signal at stop.
	commands = {}
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T1", vehicle)
	end
	wait(1)
	assert(parking.state == "back", "not back while still on the parking track too")
	free("TX")
	free("TW2")
	wait(1)
	assert(_Obj:getParking("TME1") == nil and commands[1] == "loco:Wait_for_orders 0 0", table.concat(commands, ","))
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "no route set after it")
	_CurrentTime = Time.hm(10, 0)
end)

T.finish()
