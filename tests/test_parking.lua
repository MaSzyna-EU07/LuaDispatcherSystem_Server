-- Parking a train of a circulation during its long layover: planning the parking track, the move there and back, and the decision
-- when its next timetable is issued. The station of the run-around (`test_run_around.lua`), with TX behind the east switch as its parking track.
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local Parking = require("lua.Shunting.Parking")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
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
_MapIndex = require("lua.core.MapIndex")()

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
local TrainCommands = require("lua.Dispatcher.TrainCommands")
---How the timetables given on each track are taken, keyed by the track IDs, see `TrainCommands.giveTimetable()`. A track without one
---is given its timetable as the simulator would.
local timetableTakers = {}
local giveTimetable = TrainCommands.giveTimetable
---@diagnostic disable-next-line: duplicate-set-field
TrainCommands.giveTimetable = function(givenOn, ...)
	return (timetableTakers[givenOn.id] or giveTimetable)(givenOn, ...)
end
---A vehicle enters a track, as the simulator reports it.
local function enter(trackID, vehicle)
	_Ticks = _Ticks + 1
	track(trackID):addVehicle(vehicle)
	if not track(trackID).occupied then
		track(trackID):busy()
	end
end
local function free(trackID) track(trackID):free() end

---Creates the station and the timetable of the train, which is at its second station.
---@param stopTime number|false? The stopping time at the station in minutes, 20 by default, `false` for no stop.
local function createStation(stopTime)
	timetableTakers = {}
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 15, h = 2, tiles = tiles})
	_MapIndex:generate(_Obj:getSchematics())
	local timetable = _Obj:addTimetable("TME1", {category = "TME", stations = {
		{name = "Start", stopTime = 1},
		{name = "Station", travelTime = 10, stopTime = stopTime == nil and 20 or stopTime},
		{name = "Start", travelTime = 10},
	}}, "10:00")
	timetable.currentStation = 2
	-- The name of the train its driver has, also after a timetable given in a test before; the cars have no driver.
	loco.timetable, car1.timetable, car2.timetable = "TME1", nil, nil
	commands, notifications = {}, {}
	_Ticks = 0
end

---Sets up the station with the train standing on T1, having arrived from the west: the locomotive is at its east end.
---@param stopTime number|false? See `createStation()`.
local function setUp(stopTime)
	createStation(stopTime)
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	enter("T1", car2)
end

---Returns the next timetable TME2 of the train, which has finished TME1, departing at the given time: given to it on the parking track,
---see `Parking:giveTimetable()`. The track TX takes it as the simulator does: the driver takes its name.
---@param start Time? The departure, 10:45 by default.
---@return ParkingTimetable
local function nextTimetable(start)
	timetableTakers.TX = function(_, number, data, startTime, driver, shunting)
		assert(driver.timetable and shunting == true, "to the driver, shunting")
		table.insert(commands, string.format("%s:timetable %s", driver.name, number))
		_Obj:addTimetable(number, data, startTime)
		driver.timetable = number
		return true
	end
	local data = {category = "TME", stations = {{name = "Station", track = "1"}, {name = "Start", travelTime = 10}}}
	return {data = data, start = start or Time.hm(10, 45), driver = loco, previousID = "TME1", circulation = "C1"}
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
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TX" and plan.start == "S_1E" and not plan.changeDirection)
	-- Of a carrier: only for its trains.
	schematic.index:getTrack("TX").carrier = "KM"
	assert(Parking.findPlan(schematic, "T1", "TME1", nil) == nil and Parking.findPlan(schematic, "T1", "TME1", "IC") == nil)
	assert(Parking.findPlan(schematic, "T1", "TME1", "KM"), "of its carrier")
	schematic.index:getTrack("TX").carrier = nil
	-- Without an isolated circuit in the simulator, the train would never be seen there.
	---@diagnostic disable-next-line: duplicate-set-field
	_MapIndex.hasSimCircuit = function(_, trackID) return trackID ~= "TX" end
	local unseen = Parking.findPlan(schematic, "T1", "TME1", nil)
	_MapIndex.hasSimCircuit = nil
	assert(unseen == nil, "without a circuit")
	-- Taken by a train.
	enter("TX", {name = "other"})
	assert(Parking.findPlan(schematic, "T1", "TME1", nil) == nil)
end)

T.test("a parking track behind the train is gone to the other way, the driver changing the cab first", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.index:getTrack("TX").parking = nil
	schematic.index:getTrack("TA").parking = true
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TA" and plan.start == "S_1W" and plan.changeDirection)
	-- The driver has dropped the name of the finished timetable: the commands go to its vehicle.
	loco.timetable = "none"
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(11, 0), nextTimetable())
	loco.timetable = "TME1"
	assert(table.concat(commands, ",") == "loco:Shunt -2 0,loco:Change_direction 0 0", table.concat(commands, ","))
end)

T.test("the whole train goes to the parking track with its timetable finished, gets its next one there, and comes back before its departure", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.dispatcher.trains.TME2 = T.trainOver({})
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 30), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
	-- Shunting, waiting for the signal, and no uncoupling.
	assert(table.concat(commands, ",") == "loco:Shunt -2 0", table.concat(commands, ","))
	assert(_Obj:getTrackHold("TX") and not Parking.canTake(schematic, "TX", nil, nil), "held for the parking")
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
	commands, notifications = {}, {}
	wait(1)
	-- There, the next timetable, and the train known by it, its front where the finished one has been seen. When it goes back is found next.
	assert(parking.state == "planning", parking.state)
	assert(table.concat(commands, ",") == "loco:timetable TME2", table.concat(commands, ","))
	assert(notifications[1] == "Train TME1 goes on as TME2 at 10:45", tostring(notifications[1]))
	assert(_Obj.trainTracker:getHead("TME1") == nil and _Obj.trainTracker:getHead("TME2").track == "TX")
	wait(1)
	assert(parking.state == "parked" and parking.backAt == Time.hm(10, 30), "the time told before: " .. tostring(parking.backAt))
	assert(#notifications == 1, "the parking told before, not again: " .. table.concat(notifications, "|"))
	-- Not back before its time.
	commands = {}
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
	-- Standing at the W4 with its rear on the switches yet: not told to go on shunting (see `ShuntingJob:goPastStop()`), as the driver would not
	-- become a train there.
	rawset(_API, "canReadVelocity", function() return true end)
	rawset(_API, "vehicleIsStanding", function() return true end)
	_Obj.trainTracker:setHead("TME2", track("T1"), "TW2")
	wait(30)
	rawset(_API, "canReadVelocity", nil)
	rawset(_API, "vehicleIsStanding", nil)
	assert(parking.state == "back" and #commands == 0, parking.state .. " " .. table.concat(commands, ","))
	free("TW2")
	wait(1)
	-- No command: the driver drives as a train from the W4 on by itself, and one now would stop the train short of it.
	assert(_Obj:getParking("TME2") == nil and #commands == 0, table.concat(commands, ","))
	assert(schematic.dispatcher.trains.TME2 == nil, "a new plan from the platform")
	assert(notifications[#notifications] == "Parking of TME2 from T1: back, waits for its departure", tostring(notifications[#notifications]))
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train going to its parking track gives way to another train, but not to itself by its finished timetable nor by its next one", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local trains = schematic.dispatcher.trains
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 30), nextTimetable())
	trains.R1 = T.trainOver({"TW2"})
	wait(60)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP and assert(_Obj:getParking("TME2")).waitingFor == "R1", "the train goes first")
	trains.R1, trains.TME1, trains.TME2 = nil, T.trainOver({"TW2"}), T.trainOver({"TW2"})
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "its own timetables")
end)

T.test("the driver who has gone to the other end of the train to change the cab gets the timetable there, and one not taken is given again", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	-- As a multiple unit: the driver changes the cab going to the vehicle at the other end.
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	plan.changeDirection = true
	loco.timetable = "none"
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 30), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
	loco.timetable, car2.timetable = nil, "none"
	wait(20 + 180)
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	-- Given at first to no driver at all: tried again, and told once.
	car2.timetable = nil
	commands, notifications = {}, {}
	wait(1)
	assert(parking.state == "timetable" and #commands == 0, table.concat(commands, ","))
	assert(#notifications == 1 and notifications[1]:find("not given on TX", 1, true), table.concat(notifications, "|"))
	car2.timetable = "none"
	wait(29)
	assert(#commands == 0, "not before the retry")
	wait(1)
	assert(table.concat(commands, ",") == "car2:timetable TME2", table.concat(commands, ","))
	assert(#notifications == 2 and notifications[2] == "Train TME1 goes on as TME2 at 10:45", table.concat(notifications, "|"))
	-- Not followed by the tracker without the name of a timetable: its front is known from the move there.
	local head = assert(_Obj.trainTracker:getHead("TME2"))
	assert(head.track == "TX" and head.from == "TW2", tostring(head.track) .. " " .. tostring(head.from))
	wait(1)
	assert(parking.backAt == Time.hm(10, 30), "the time told before: " .. tostring(parking.backAt))
end)

T.test("a train back at the platform gets a new plan, so that its dispatcher turns it there, with no run-around started by the parking", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local removed = {}
	schematic.dispatcher.removeTrain = function(_, id) table.insert(removed, id) end
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 30), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
	local runArounds = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.startRunAround = function(_, platform) table.insert(runArounds, platform.id) end
	wait(20)
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	wait(1)
	_CurrentTime = Time.hm(10, 30)
	wait(1 + 180 + 20)
	assert(parking.state == "back", parking.state)
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T1", vehicle)
	end
	free("TX")
	free("TW2")
	wait(1)
	_Obj.startRunAround = nil
	_CurrentTime = Time.hm(10, 0)
	-- Its locomotive leads it there: the dispatcher finds it standing the wrong way, see `DispatcherTrain.runAroundOn`.
	assert(_Obj:getParking("TME2") == nil and #runArounds == 0 and table.concat(removed, ",") == "TME2", table.concat(runArounds, ","))
end)

T.test("a train given its next timetable at the platform, as its way out is taken, ends its parking there, with no run-around started by it", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local givenOn = {}
	timetableTakers.T1 = function(self, number, data, start, driver, shunting)
		table.insert(givenOn, string.format("%s:%s:%s", self.id, number, tostring(shunting)))
		loco.timetable = number
		return true
	end
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 10), nextTimetable())
	local runArounds = {}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.startRunAround = function(_, platform) table.insert(runArounds, platform.id) end
	enter("TW2", {name = "intruder"})
	wait(60)
	_CurrentTime = Time.hm(10, 10)
	wait(1)
	assert(table.concat(givenOn, ",") == "T1:TME2:false" and #runArounds == 0 and _Obj:getParking("TME2") == nil, table.concat(givenOn, ",") .. " / " .. table.concat(runArounds, ","))
	_Obj.startRunAround = nil
	timetableTakers.T1 = nil
	_CurrentTime = Time.hm(10, 0)
end)

T.test("the way back taken by another train is tried again, and the client is told once", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 5), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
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
	_CurrentTime = Time.hm(10, 5)
	wait(100)
	assert(parking.state == "parked" and #notifications == 1 and notifications[1]:find("no free way back", 1, true), table.concat(notifications, "|"))
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train which cannot leave the platform by the time it would have come back gets its next timetable there, as one which is not parked", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local timetable = nextTimetable()
	-- Given at the platform, at once driving as a train.
	local givenOn = {}
	timetableTakers.T1 = function(self, number, data, start, driver, shunting)
		table.insert(givenOn, string.format("%s:%s:%s", self.id, number, tostring(shunting)))
		loco.timetable = number
		return true
	end
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 10), timetable)
	local parking = assert(_Obj:getParking("TME2"))
	enter("TW2", {name = "intruder"})
	wait(60)
	assert(parking.state == "out" and #givenOn == 0, "the way taken: still trying")
	_CurrentTime = Time.hm(10, 10)
	notifications = {}
	wait(1)
	assert(_Obj:getParking("TME2") == nil and table.concat(givenOn, ",") == "T1:TME2:false", table.concat(givenOn, ","))
	assert(notifications[1]:find("stays at the platform", 1, true) and notifications[2] == "Train TME1 goes on as TME2 at 10:45", table.concat(notifications, "|"))
	_CurrentTime = Time.hm(10, 0)
end)

T.test("the train of a circulation is parked when its layover is long enough, the parking of its circulation allows it, and it stays long enough", function()
	setUp()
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
	timetableTakers[trackID] = function(_, number, timetableData, start, driver, shuntingFirst)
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
	createStation()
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
	assert(_Obj:getParking("TME1") == nil and #commands == 0, table.concat(commands, ","))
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

T.test("a train which cannot be driven the other way after its cab change comes back as early as for a run-around", function()
	local parking = setUpStart(false)
	local tracker = _Obj.trainTracker
	-- Its locomotive leads it now, but not the other way.
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.canReverse = function() return false end
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.canLead = function() return true end
	wait(1)
	local backAt = assert(parking.backAt):getInt()
	tracker.canReverse, tracker.canLead = nil, nil
	-- 20 to 30 minutes before 10:30, and the cab change before.
	assert(backAt >= Time.hm(9, 57):getInt() and backAt <= Time.hm(10, 7):getInt(), Time({s = backAt}):str())
end)

T.test("the train of a circulation starting on a parking track goes to the track of its first station, or any one, and the client is told if there is none", function()
	createStation()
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

T.test("a train starting on a parking track of its first station departs from there, unless its timetable gives another track", function()
	-- T2: track 2 of the station, a parking track too, which shunting moves go to.
	local function startOnT2(data)
		tiles["7,1"].shuntTarget, tiles["7,1"].parkingTrack = true, true
		createStation()
		tiles["7,1"].shuntTarget, tiles["7,1"].parkingTrack = nil, nil
		enter("T2", loco)
		return startCirculation("T2", data)
	end
	local given, shunting = startOnT2({category = "TME", stations = {{name = "Station"}, {name = "Start", travelTime = 10}}})
	assert(given and _Obj:getParking("TME1") == nil and not shunting, "no track given: from where it stands")
	given, shunting = startOnT2({category = "TME", stations = {{name = "Station", track = "2"}, {name = "Start", travelTime = 10}}})
	assert(given and _Obj:getParking("TME1") == nil and not shunting, "its own track given")
	given, shunting = startOnT2(START_DATA)
	assert(given and _Obj:getParking("TME1") ~= nil and shunting, "track 1 given: it goes there first")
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
	assert(_Obj:getParking("TME1") == nil and #commands == 0, table.concat(commands, ","))
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "no route set after it")
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a parking track released by the dispatcher before the train has gone is replaced by another one, or the train stays at the platform", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.dispatcher.trains.TME2 = T.trainOver({})
	schematic.index:getTrack("TA").parking = true
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TA", plan.parkingTrack)
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 30), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
	assert(_Obj:getTrackHold("TA").id == "TME2" and not _Obj:getTrackHold("TX"))
	_Obj:releaseTrackByHand(track("TA"))
	assert(parking.plan.parkingTrack == "TX" and _Obj:getTrackHold("TX") and not _Obj:getTrackHold("TA"), parking.plan.parkingTrack)
	assert(parking.state == "out" and notifications[#notifications]:find("TX", 1, true), notifications[#notifications])
	-- No other one: the train stays at the platform, and gets its next timetable there.
	_Obj:releaseTrackByHand(track("TX"))
	assert(parking.state == "done" or parking.state == "platform", parking.state)
	wait(1)
	assert(_Obj:getParking("TME2") == nil and not _Obj:getTrackHold("TX"))
end)

T.test("a parking track released by the dispatcher while the train goes there or stands there leaves the parking as it is", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	schematic.dispatcher.trains.TME2 = T.trainOver({})
	_Obj:startParking(track("T1"), "TME2", assert(Parking.findPlan(schematic, "T1", "TME1", nil)), Time.hm(10, 30), nextTimetable())
	local parking = assert(_Obj:getParking("TME2"))
	wait(20)
	assert(parking.current.routeSet)
	_Obj:releaseTrackByHand(track("TX"))
	assert(parking.state == "out" and parking.plan.parkingTrack == "TX" and not _Obj:getTrackHold("TX"))
	assert(notifications[#notifications]:find("jedzie albo stoi", 1, true) or notifications[#notifications]:find("going there", 1, true), notifications[#notifications])
end)

---Sets up the train standing on T1 having finished its timetable TME1 there, the last one of the circulation C1 with the given parking,
---and returns the register of the return timetables, which parks it.
---@param parking number? The parking of the circulation, in minutes.
---@return ReturnTimetables
local function finishCirculation(parking)
	setUp()
	_Obj.circulations:setData({timetables = {}, circulations = {{id = "C1", start = {track = "T1"}, timetables = {"TME1"}, parking = parking}}})
	local timetable = _Obj:assertGetTimetable("TME1")
	timetable.stations[#timetable.stations].arrivalAct = Time.hm(10, 20)
	timetable.stationTrackID = "T1"
	-- At the end of its route the driver drops the name of the timetable.
	loco.timetable = nil
	_Obj.trainTracker.findDriverVehicle = function() return loco end
	_Obj.trainTracker.findNamelessDriver = function() return loco end
	return _Obj.returnTimetables
end

---Runs the loop of the server for the given number of seconds: the return timetables and the parkings.
---@param returns ReturnTimetables The register of the return timetables.
local function waitFinished(returns, seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		returns:update()
		_Obj:updateParkings()
	end
end

T.test("the train of a circulation which has finished its last timetable is parked, and stays on the parking track until the session ends", function()
	local returns = finishCirculation()
	waitFinished(returns, ReturnTimetables.ISSUE_DELAY - 1)
	assert(_Obj:getParking("TME1") == nil and #commands == 0, "not before it has stopped")
	waitFinished(returns, 1)
	local parking = assert(_Obj:getParking("TME1"), "parked under its finished timetable")
	assert(table.concat(commands, ",") == "loco:Shunt -2 0", table.concat(commands, ","))
	assert(notifications[#notifications] == "Parking of TME1 from T1: end of its circulation, parked on TX", tostring(notifications[#notifications]))
	waitFinished(returns, 20)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the shunting signal in front of the train")
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	commands = {}
	waitFinished(returns, 1)
	assert(parking.state == "stays" and #commands == 0, parking.state .. " " .. table.concat(commands, ","))
	assert(notifications[#notifications] == "Parking of TME1 from T1: parked on TX until the session ends", tostring(notifications[#notifications]))
	-- No timetable, no way back, the track kept for it: also hours later.
	_CurrentTime = Time.hm(14, 0)
	waitFinished(returns, 600)
	assert(_Obj:getParking("TME1") == parking and parking.state == "stays" and #commands == 0)
	assert(_Obj:getTrackHold("TX"), "held for the train")
	-- Released by the dispatcher: the train stays where it is, the parking ends.
	_Obj:releaseTrackByHand(track("TX"))
	waitFinished(returns, 1)
	assert(_Obj:getParking("TME1") == nil and #commands == 0)
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train which has finished its circulation stays at the platform if its circulation is not parked, and waits for a free parking track", function()
	local returns = finishCirculation(0)
	waitFinished(returns, ReturnTimetables.ISSUE_DELAY + 60)
	assert(_Obj:getParking("TME1") == nil and #commands == 0 and #notifications == 0, "not parked in its circulation")
	-- TX taken: the client is told once, and it is tried again every minute.
	returns = finishCirculation()
	enter("TX", {name = "other"})
	waitFinished(returns, ReturnTimetables.ISSUE_DELAY)
	assert(_Obj:getParking("TME1") == nil)
	assert(notifications[#notifications] == "Parking of TME1 from T1: end of its circulation, but no parking track can take it; tried again", tostring(notifications[#notifications]))
	local told = #notifications
	waitFinished(returns, ReturnTimetables.PARKING_RETRY)
	assert(_Obj:getParking("TME1") == nil and #notifications == told, "told once")
	free("TX")
	waitFinished(returns, ReturnTimetables.PARKING_RETRY)
	assert(_Obj:getParking("TME1"), "parked once TX is free")
end)

T.test("a parking track without a way back takes only a train which has finished its circulation, as it does not come back", function()
	setUp()
	local schematic = _Obj:assertGetSchematic("ST")
	local ShuntingJob = require("lua.Shunting.ShuntingJob")
	local findReturn, findReversal = ShuntingJob.findReturn, ShuntingJob.findReversal
	ShuntingJob.findReturn = function() return nil end
	-- Not through a track it changes its direction on either, but on the way there.
	ShuntingJob.findReversal = function(s, electrified, start, onTrack, ...)
		return onTrack == "T1" and findReversal(s, electrified, start, onTrack, ...) or nil
	end
	local during, final = Parking.findPlan(schematic, "T1", "TME1", nil), Parking.findPlan(schematic, "T1", "TME1", nil, nil, true)
	ShuntingJob.findReturn, ShuntingJob.findReversal = findReturn, findReversal
	assert(during == nil and final and final.parkingTrack == "TX")
end)

T.test("a train is not parked before the timetable starting from the track where a group of cars is to wait for it, unless it stands there itself", function()
	setUp()
	local function stations(from, to, track) return {start = "10:00", stations = {{name = from}, {name = to, track = track}}} end
	local next = {start = "11:30", stations = {{name = "Station", track = "2"}, {name = "Start", travelTime = 10}}}
	_Obj.circulations:setData({timetables = {TME1 = stations("Start", "Station", "1"), TME2 = next, TME5 = stations("Start", "Station", "2")}, circulations = {
		{id = "L", part = "locomotive", start = {track = "TA"}, timetables = {"TME1", "TME2"}}, {id = "C", part = "cars", start = {track = "TA"}, timetables = {"TME1", "TME2"}},
		{id = "G", part = "cars", start = {track = "TX"}, timetables = {"TME5", "TME2"}}}})
	local circulations, returns = _Obj.circulations, ReturnTimetables()
	assert(circulations:getStartTrackWithCars("TME2") == "T2" and circulations:getStartTrackWithCars("TME1") == nil, tostring(circulations:getStartTrackWithCars("TME2")))
	local timetable = _Obj:assertGetTimetable("TME1") --[[@as ServerTimetable]]
	local given = {number = "TME2", circulation = "L", start = Time.hm(11, 30)}
	assert(returns:planParking(timetable, given, track("T1"), false) == nil, "it backs to T2")
	-- The group is to wait elsewhere.
	circulations.timetables.TME5.stations[2].track = "1"
	assert(circulations:getStartTrackWithCars("TME2") == nil and returns:planParking(timetable, given, track("T1"), false), "parked")
end)

T.test("a train of a circulation which has not finished it is not parked at its end", function()
	setUp()
	_Obj.circulations:setData({timetables = {}, circulations = {{id = "C1", start = {track = "T1"}, timetables = {"TME1", "TME2"}}}})
	assert(_Obj.circulations:getEnd("TME1") == nil and _Obj.circulations:getEnd("TME3") == nil)
	assert(_Obj.circulations:getEnd("TME2").circulation == "C1")
end)


---Makes T2 the only parking track, with the semaphores S_2W and S_2E at its ends, its curves behind them on the tracks of the switches:
---a train goes there from T1 only through TA or TX, changing its direction there, as the switches lead to T2 only from TA and TX.
---Undone by `restoreT2()`.
---@param noTurnTracks boolean? Whether TA and TX are no shunting targets either, so that no way leads from T2 to T1 at all.
local function makeT2Parking(noTurnTracks)
	tiles["5,1"].trackID, tiles["10,1"].trackID = "TW1", "TW2"
	tiles["6,1"] = {id = "semaphore7", trackID = "T2", semaphoreID = "S_2W", semaphoreAllowShunt = true}
	tiles["9,1"] = {id = "semaphore3", trackID = "T2", semaphoreID = "S_2E", semaphoreAllowShunt = true}
	tiles["7,1"].shuntTarget, tiles["7,1"].parkingTrack = true, true
	tiles["14,2"].parkingTrack = nil
	if noTurnTracks then
		tiles["2,2"].shuntTarget, tiles["14,2"].shuntTarget = nil, nil
	end
end

local function restoreT2()
	tiles["5,1"].trackID, tiles["10,1"].trackID = "T2", "T2"
	tiles["6,1"] = {id = "track-", trackID = "T2"}
	tiles["9,1"] = {id = "track-", trackID = "T2"}
	tiles["7,1"].shuntTarget, tiles["7,1"].parkingTrack = nil, nil
	tiles["14,2"].parkingTrack = true
	tiles["2,2"].shuntTarget, tiles["14,2"].shuntTarget = true, true
end

T.test("a train goes to a parking track it cannot go to straight through a track it changes its direction on, and back the same way", function()
	makeT2Parking()
	setUp()
	restoreT2()
	local schematic = _Obj:assertGetSchematic("ST")
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "T2" and plan.start == "S_1E" and not plan.changeDirection, plan.parkingTrack)
	assert(plan.turn and plan.turn.via == "TX" and plan.turn.start == "S_X", "through TX")
	-- Too long for TX: through TA, behind it, changing the direction first.
	local getLength, getTrackLength = _Obj.trainTracker.getLength, _MapIndex.getTrackLength
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getLength = function() return 100 end
	---@diagnostic disable-next-line: duplicate-set-field
	_MapIndex.getTrackLength = function(_, trackID) return trackID == "TX" and 50 or nil end
	local other = assert(Parking.findPlan(schematic, "T1", "TME1", nil), "not through a track shorter than the train")
	assert(other.start == "S_1W" and other.changeDirection and other.turn and other.turn.via == "TA" and other.turn.start == "S_A")
	_Obj.trainTracker.getLength, _MapIndex.getTrackLength = getLength, getTrackLength
	local next = nextTimetable()
	timetableTakers.T2 = timetableTakers.TX
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 30), next)
	local parking = assert(_Obj:getParking("TME2"))
	wait(20)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the shunting signal to TX")
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	commands = {}
	wait(1)
	-- On TX, the driver changes the cab, and the train goes on to T2.
	assert(parking.state == "out" and parking.turned and commands[1] == "loco:Change_direction 0 0", table.concat(commands, ","))
	assert(parking.current.start == "S_X" and parking.current.target == "T2")
	-- Not given its next timetable at the platform, as it has left it, even when it would go back by now.
	_CurrentTime = Time.hm(10, 30)
	wait(180 + 19)
	assert(parking.state == "out" and _Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "too early")
	_CurrentTime = Time.hm(10, 0)
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "the shunting signal to T2")
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T2", vehicle)
	end
	free("TX")
	free("TW2")
	commands = {}
	wait(1)
	assert(table.concat(commands, ",") == "loco:timetable TME2", table.concat(commands, ","))
	wait(1)
	assert(parking.state == "parked", parking.state)
	-- Back to T1: on the way it faces, to TA, its direction changed there.
	_CurrentTime = Time.hm(10, 30)
	commands = {}
	wait(1)
	assert(parking.state == "back" and parking.afterTurn and parking.afterTurn.target == "T1", parking.state)
	assert(parking.current.start == "S_2W" and parking.current.target == "TA" and #commands == 0, table.concat(commands, ","))
	wait(20)
	assert(_Obj:assertGetSemaphore("S_2W").speed == Speed.MS2, "the shunting signal to TA")
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW1", vehicle)
		enter("TA", vehicle)
	end
	free("T2")
	free("TW1")
	wait(1)
	assert(commands[1] == "loco:Change_direction 0 0" and parking.current.start == "S_A" and parking.current.target == "T1", table.concat(commands, ","))
	wait(180 + 20)
	assert(_Obj:assertGetSemaphore("S_A").speed == Speed.MS2, "the shunting signal to T1")
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW1", vehicle)
		enter("T1", vehicle)
	end
	free("TA")
	free("TW1")
	wait(1)
	assert(_Obj:getParking("TME2") == nil, "back at the platform")
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train does not change its direction on a track whose semaphore it would go back from can show no signal to go on", function()
	makeT2Parking()
	-- Asked for once and remembered, so the semaphores are made anew.
	local eventExists = _API.eventExists
	---@diagnostic disable-next-line: duplicate-set-field
	_API.eventExists = function(_, event) return not event:find("^s_x_") end
	setUp()
	restoreT2()
	local schematic = _Obj:assertGetSchematic("ST")
	assert(not _Obj:assertGetSemaphore("S_X"):canShowProceed() and _Obj:assertGetSemaphore("S_A"):canShowProceed())
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	_API.eventExists = eventExists
	assert(plan.parkingTrack == "T2" and plan.turn and plan.turn.via == "TA", "through TA, not TX: " .. tostring(plan.turn and plan.turn.via))
end)

---Has the train go from T1 to TX, to change its direction there on its way to T2, with its driver never standing.
---Returns the commands sent within the given number of seconds since it has cleared its way onto TX.
---@param seconds integer The number of seconds.
---@return string
local function goToTurnTrack(seconds)
	makeT2Parking()
	setUp()
	restoreT2()
	local plan = assert(Parking.findPlan(_Obj:assertGetSchematic("ST"), "T1", "TME1", nil))
	assert(plan.turn and plan.turn.via == "TX")
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 30), nextTimetable())
	wait(20)
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	commands = {}
	local hasStood = _Obj.trainTracker.hasStood
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.hasStood = function() return false end
	wait(seconds)
	_Obj.trainTracker.hasStood = hasStood
	return table.concat(commands, ",")
end

T.test("a train is told to stop on a track it changes its direction on if the track leads on with no semaphore, e.g. onto a line", function()
	local sent = goToTurnTrack(30)
	assert(sent == "", "TX ends there, so the driver stops on their own: " .. sent)
	tiles["15,2"].trackID = "LX"
	sent = goToTurnTrack(3)
	assert(sent == "", "still going past the semaphore it goes back from: " .. sent)
	sent = goToTurnTrack(30)
	assert(sent == "loco:Wait_for_orders 0 0", "told once: " .. sent)
	-- The train needs the room to brake there.
	local getLength, getTrackLength = _Obj.trainTracker.getLength, _MapIndex.getTrackLength
	local trackLength = 100 + ShuntingJob.TURN_STOP_DISTANCE
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getLength = function() return 100 end
	---@diagnostic disable-next-line: duplicate-set-field
	_MapIndex.getTrackLength = function(_, trackID) return trackID == "TX" and trackLength or nil end
	local schematic = _Obj:assertGetSchematic("ST")
	local start = assert(schematic.index:getSemaphore("S_1E"))
	local function findVia()
		local turn = ShuntingJob.findReversal(schematic, false, start, "T1", "T2", TrackHoldHolder.PARKING, "TME2", nil, true, 100)
		return turn and turn.via
	end
	track("TX").occupied = false
	local long = findVia()
	trackLength = trackLength - 1
	local short = findVia()
	track("TX").occupied = true
	_Obj.trainTracker.getLength, _MapIndex.getTrackLength = getLength, getTrackLength
	assert(long == "TX" and short ~= "TX", tostring(long) .. ", " .. tostring(short))
	-- Once it stands, it goes on as from any other track.
	commands = {}
	wait(1)
	assert(commands[1] == "loco:Change_direction 0 0" and assert(_Obj:getParking("TME2")).current.start == "S_X", table.concat(commands, ","))
	-- A semaphore in front of the train stops it.
	tiles["15,2"] = {id = "semaphore3", trackID = "LX", semaphoreID = "S_LX", semaphoreAllowShunt = true}
	tiles["14,2"].trackID = "TX"
	local atSemaphore = goToTurnTrack(30)
	tiles["15,2"] = {id = "track-", trackID = "TX"}
	assert(atSemaphore == "", atSemaphore)
end)

---Has the train parked on TX from T1, to come back at 10:35 for its departure at 10:45 to the west, off the end of the scenery, with T2 next to T1
---as another track of the station, and something in its way back, as the given function makes it. Returns its parking a second after it was to come back.
---@param block function Takes the way back, called with the station as it is then.
---@param platforms {T1: string?, T2: string?}? The platforms of the tracks.
---@return Parking
local function comeBack(block, platforms)
	platforms = platforms or {}
	_CurrentTime = Time.hm(10, 0)
	local kept = {}
	for _, key in ipairs({"1,2", "5,1", "6,1", "9,1", "10,1", "7,1", "7,2"}) do
		kept[key] = tiles[key]
	end
	tiles["1,2"] = {id = "arrow7", trackID = "TA", warpID = "W", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true, trainTarget = true}
	tiles["5,1"] = {id = "curve6", trackID = "TW1"}
	tiles["6,1"] = {id = "semaphore7", trackID = "T2", semaphoreID = "S_2W", semaphoreAllowShunt = true}
	tiles["7,1"] = {id = "track-", trackID = "T2", stationName = "Station", stationTrack = "2", stationPlatform = platforms.T2, shuntTarget = true}
	tiles["7,2"] = {id = "track-", trackID = "T1", stationName = "Station", stationTrack = "1", stationPlatform = platforms.T1, shuntTarget = true}
	tiles["9,1"] = {id = "semaphore3", trackID = "T2", semaphoreID = "S_2E", semaphoreAllowShunt = true}
	tiles["10,1"] = {id = "curve7", trackID = "TW2"}
	setUp()
	for key, tile in pairs(kept) do
		tiles[key] = tile
	end
	local schematic = _Obj:assertGetSchematic("ST")
	local plan = assert(Parking.findPlan(schematic, "T1", "TME1", nil))
	assert(plan.parkingTrack == "TX")
	_Obj:startParking(track("T1"), "TME2", plan, Time.hm(10, 35), nextTimetable())
	wait(20)
	for _, vehicle in ipairs({loco, car1, car2}) do
		enter("TW2", vehicle)
		enter("TX", vehicle)
	end
	free("T1")
	free("TW2")
	wait(2)
	local parking = assert(_Obj:getParking("TME2"))
	assert(parking.state == "parked", parking.state)
	block(schematic)
	commands, notifications = {}, {}
	_CurrentTime = Time.hm(10, 35)
	wait(1)
	return parking
end

---A train of a dispatcher standing on T1 until the given time.
---@param departure Time When it departs.
---@return function
local function standsOnT1Until(departure)
	return function(schematic)
		enter("T1", {name = "other", timetable = "TME9"})
		_Obj:addTimetable("TME9", {category = "TME", stations = {{name = "Station", track = "1"}, {name = "Start", travelTime = 10}}}, departure:str())
		schematic.dispatcher:registerTrain(assert(schematic.index:getTrack("T1")).tiles[1], _Obj:assertGetTimetable("TME9"), true)
		assert(schematic.dispatcher.trains.TME9, "led by the dispatcher")
	end
end

T.test("a train whose platform stays taken goes from the parking track to another track of the station, and departs from there", function()
	local parking = comeBack(function() enter("T1", {name = "wagon"}) end)
	assert(parking.state == "back" and parking.trackID == "T2", parking.state .. " " .. parking.trackID)
	assert(table.concat(notifications, "|"):find("track T1 will not be available in time: the train goes to T2", 1, true), table.concat(notifications, "|"))
	local hold = _Obj:getTrackHold("T2")
	assert(hold and hold.id == "TME2", "held for it, so that no train coming in takes it")
	-- The boards tell the passengers where it departs from at once.
	assert(require("lua.Traffic.PlatformBoards").getTrack(_Obj:assertGetTimetable("TME2"), 1) == "2")
	wait(180 + 20)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "the shunting signal to T2")
	for _, vehicle in ipairs({car2, car1, loco}) do
		enter("TW2", vehicle)
		enter("T2", vehicle)
	end
	free("TX")
	free("TW2")
	wait(1)
	assert(_Obj:getParking("TME2") == nil and _Obj:getTrackHold("T2") == nil, "done, and T2 no longer held")
	-- The dispatcher takes it for standing there.
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(assert(st.index:getTrack("T2")).tiles[1], _Obj:assertGetTimetable("TME2"), true)
	local steps = assert(st.dispatcher.trains.TME2).steps
	assert(steps[1].tile.trackID == "T2" and steps[1].entry.name == "Station" and steps[#steps].tile.warpID == "W", tostring(steps[1].tile.trackID))
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train waits on the parking track for its way back which is to be free soon, and goes to another track if it has waited long", function()
	-- The other train departs in two minutes.
	local parking = comeBack(standsOnT1Until(Time.hm(10, 37)))
	assert(parking.state == "parked" and parking.trackID == "T1", parking.state .. " " .. parking.trackID)
	wait(60)
	assert(parking.state == "parked" and #notifications == 1, table.concat(notifications, "|"))
	-- It has gone.
	free("T1")
	wait(30)
	assert(parking.state == "back" and parking.trackID == "T1", parking.state .. " " .. parking.trackID)
	-- It has not gone.
	parking = comeBack(standsOnT1Until(Time.hm(10, 37)))
	wait(280)
	assert(parking.state == "parked", parking.state)
	wait(50)
	assert(parking.state == "back" and parking.trackID == "T2", parking.state .. " " .. parking.trackID)
	-- It departs too late for this train.
	parking = comeBack(standsOnT1Until(Time.hm(10, 43)))
	assert(parking.state == "back" and parking.trackID == "T2", parking.state .. " " .. parking.trackID)
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train does not go from the parking track to another track which is held, needed by another train, or has no platform when its own one has", function()
	local function blockT1() enter("T1", {name = "wagon"}) end
	local parking = comeBack(blockT1, {T1 = "1"})
	assert(parking.state == "parked", "no platform at T2")
	parking = comeBack(blockT1, {T1 = "1", T2 = "2"})
	assert(parking.state == "back" and parking.trackID == "T2", parking.state)
	parking = comeBack(function()
		blockT1()
		_Obj:holdTrackByHand(track("T2"))
	end)
	assert(parking.state == "parked", "T2 held")
	parking = comeBack(function(schematic)
		blockT1()
		schematic.dispatcher.getTrainNeedingTrack = function(_, trackID, except, within)
			-- Until its departure in 10 minutes, and 5 minutes more, as it may leave late.
			assert(trackID == "T2" and except.TME2 and within == 15 * 60, tostring(within))
			return "TME9"
		end
	end)
	assert(parking.state == "parked", "T2 needed by another train")
	_CurrentTime = Time.hm(10, 0)
end)

T.test("a train on a parking track no way leads from at all is told so once, in red, and not as a way which is taken", function()
	makeT2Parking(true)
	createStation()
	restoreT2()
	_CurrentTime = Time.hm(10, 0)
	enter("TW2", loco)
	enter("T2", loco)
	free("TW2")
	local given, shunting = startCirculation("T2", START_DATA)
	assert(given and shunting, "to go to track 1 first")
	local parking = assert(_Obj:getParking("TME1"))
	wait(1)
	_CurrentTime = assert(parking.backAt)
	notifications = {}
	wait(100)
	assert(parking.state == "parked" and #notifications == 1, table.concat(notifications, "|"))
	assert(notifications[1]:find("no shunting way from T2 to T1", 1, true), notifications[1])
	_CurrentTime = Time.hm(10, 0)
end)

T.finish()
