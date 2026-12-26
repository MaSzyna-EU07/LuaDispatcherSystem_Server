-- Running a locomotive around its train: planning the three shunting moves, and doing them step by step.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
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
	["14,2"] = {id = "track-", trackID = "TX", shuntTarget = true},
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
---Returns who the given track is held for and why, e.g. `"0:TME1 6"`, or `"-"`.
local function holdOf(trackID)
	local hold = _Obj:getTrackHold(trackID)
	return hold and string.format("%s:%s %s", hold.holder, hold.id, hold.reason) or "-"
end

---Creates the station and the timetable of the train, which is at its second station.
---@param stopTime number|false? The stopping time at the station in minutes, 20 by default, `false` for no stop.
local function createStation(stopTime)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 15, h = 2, tiles = tiles})
	_MapIndex:generate(_Obj:getSchematics())
	local timetable = _Obj:addTimetable("TME1", {category = "TME", stations = {
		{name = "Start", stopTime = 1},
		{name = "Station", travelTime = 10, stopTime = stopTime == nil and 20 or stopTime},
		{name = "Start", travelTime = 10},
	}}, "10:00")
	timetable.currentStation = 2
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

T.test("the moves are planned through the free tracks, back to the other end of the train", function()
	setUp()
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(runAround.moves[1].target == "TX" and runAround.moves[2].target == "TA" and runAround.moves[3].target == "T1")
	assert(runAround.moves[1].start == "S_1E" and runAround.moves[2].start == "S_X" and runAround.moves[3].start == "S_A")
	-- The train stands (the simulator tells no speeds here): the driver is told to uncouple the locomotive at once.
	assert(#commands == 1 and commands[1] == "loco:Shunt 0 0", table.concat(commands, ","))
	commands = {}
end)

---Waits the given number of seconds, updating the run-arounds every second.
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_Obj:updateRunArounds()
	end
end

T.test("the client is told once if the locomotive does not set off on its shunting signal, and the run-around goes on", function()
	setUp()
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"))
	wait(20)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "move 1: shunting signal in front of the locomotive")
	-- The driver does not take the signal, e.g. as the W4 of the station has made a train of them again.
	notifications = {}
	wait(179)
	assert(#notifications == 0, notifications[1])
	wait(1)
	assert(#notifications == 1 and notifications[1]:find("has not set off for TX", 1, true), notifications[1])
	wait(300)
	assert(#notifications == 1, "told only once: " .. tostring(notifications[2]))
	-- The driver sets off late after all: the run-around goes on.
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	_Obj:updateRunArounds()
	assert(runAround.moves[1].done and #notifications == 1)
end)

T.test("a locomotive setting off on its shunting signal is not reported as standing", function()
	setUp()
	_Obj:startRunAround(track("T1"))
	wait(20)
	notifications = {}
	-- It enters the switch, and goes slowly to TX.
	enter("TW2", loco)
	wait(299)
	assert(#notifications == 0, notifications[1])
	-- On TX, its rear still on the switch, it is no longer on its way, e.g. coupling to the cars there.
	enter("TX", loco)
	wait(400)
	assert(#notifications == 0, notifications[1])
end)

T.test("the client is told once if the locomotive stops on its way, its route set, and the run-around goes on", function()
	setUp()
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"))
	wait(20)
	notifications = {}
	-- It enters the switch, and stands there, e.g. as a semaphore further on shows nothing in the simulator.
	enter("TW2", loco)
	local since = _Ticks
	while #notifications == 0 and _Ticks < since + 400 do
		wait(1)
	end
	assert(_Ticks - since == 300 and notifications[1]:find("has stood for 300 s on its way to TX", 1, true), (_Ticks - since) .. " " .. tostring(notifications[1]))
	wait(400)
	assert(#notifications == 1, "told only once: " .. tostring(notifications[2]))
	-- It goes on after all.
	enter("TX", loco)
	free("TW2")
	wait(1)
	assert(runAround.moves[1].done and #notifications == 1)
end)

T.test("the locomotive goes around its train step by step, with time before each route", function()
	setUp()
	_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 = T.trainOver({}) -- the plan made for the train arriving
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"))
	-- The tracks X and Y are held for the train, so that no other move takes them meanwhile.
	assert(holdOf("TX") == "0:TME1 6" and holdOf("TA") == "0:TME1 6" and holdOf("T1") == "-", holdOf("TX") .. ", " .. holdOf("TA"))
	-- No route while the locomotive is being uncoupled.
	wait(19)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "too early for the first route")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "move 1: shunting signal in front of the locomotive")
	-- Move 1: to TX. The locomotive stays counted on T1, as its cars keep the track occupied (and the `:dec` events are not reliable).
	commands = {}
	enter("TW2", loco)
	enter("TX", loco)
	_Obj:updateRunArounds()
	assert(not runAround.moves[1].done, "the locomotive is still on the switch")
	free("TW2")
	_Obj:updateRunArounds()
	assert(runAround.moves[1].done and #commands == 0, "the locomotive may still be moving: " .. table.concat(commands, ","))
	-- Time to come to a stand (`STOP_DELAY`).
	wait(9)
	assert(#commands == 0, "too early to change the direction")
	wait(1)
	assert(runAround.move == 2 and commands[1] == "loco:Change_direction 0 0", table.concat(commands, ","))
	-- Time to change the cab, which the train tracker knows of, as it turns the front of the locomotive around.
	local cabChange = _Obj.trainTracker:getCabChangeTime("TME1")
	assert(cabChange > 0 and _Obj.trainTracker:getCabChangeLeft("TME1") == cabChange, "the train tracker is told of the cab change")
	wait(cabChange + 19)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "too early for the second route")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "move 2: shunting signal back through T2")
	assert(_Obj:assertGetSwitch("W2").state == false and _Obj:assertGetSwitch("W1").state == false, "both switches to T2")
	-- Move 2: through T2 to TA.
	commands = {}
	enter("TW2", loco)
	free("TX")
	enter("T2", loco)
	free("TW2")
	enter("TW1", loco)
	free("T2")
	enter("TA", loco)
	free("TW1")
	_Obj:updateRunArounds()
	assert(runAround.moves[2].done and #commands == 0)
	-- The locomotive has left TX: it is not held any longer.
	assert(holdOf("TX") == "-" and holdOf("TA") == "0:TME1 6", holdOf("TX") .. ", " .. holdOf("TA"))
	wait(10)
	assert(runAround.move == 3 and commands[1] == "loco:Change_direction 0 0", table.concat(commands, ","))
	-- Move 3: back to the train, coupling to it.
	commands = {}
	assert(_Obj.trainTracker:getCabChangeLeft("TME1") == cabChange, "another cab change")
	wait(cabChange + 19)
	assert(_Obj:assertGetSemaphore("S_A").speed == Speed.STOP, "too early for the third route")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_A").speed == Speed.MS2 and _Obj:assertGetSwitch("W1").state == true, "move 3: straight to T1")
	assert(commands[1] == "loco:Shunt -3 -3", "couple, change the cab, then wait as a train: " .. table.concat(commands, ","))
	enter("TW1", loco)
	free("TA")
	enter("T1", loco)
	free("TW1")
	_Obj:updateRunArounds()
	assert(_Obj:getRunAround("TME1") == nil and notifications[#notifications]:find("done", 1, true), notifications[#notifications])
	assert(_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 == nil, "the train must get a new plan, from the track it stands on")
	assert(holdOf("TA") == "-", "still held: " .. holdOf("TA"))
	for _, id in ipairs(_Obj:getTrackList()) do
		for _, listener in ipairs(track(id).monitoring.actions.busy or {}) do
			assert(listener.params[1] ~= runAround, "the run-around still watches " .. id)
		end
	end
	-- The locomotive has come back to T1 unnoticed by the train tracker, as it is still counted there. The train leaves to the west (7) now.
	local head = assert(_Obj.trainTracker:getHead("TME1"), "no front of " .. "TME1")
	assert(head.track == "T1" and head.from == "TW2" and head.tile.x == 9 and head.dir == 7, string.format("%s from %s", head.track, head.from))
	-- The locomotive has gone through T2, another track of the station: the timetable has taken leaving it for leaving the station.
	local timetable = _Obj:assertGetTimetable("TME1")
	assert(timetable.departureCandidate == nil and timetable.stationTrackID == "T1", "the train has not departed yet")
	-- And it is seen leaving that way, at its departure time.
	wait(30)
	enter("TW1", loco)
	head = assert(_Obj.trainTracker:getHead("TME1"), "no front of " .. "TME1")
	assert(head.track == "TW1" and head.from == "T1", string.format("%s from %s", head.track, head.from))
	assert(timetable.departureCandidate and timetable.departureCandidate.trackID == "T1", "the departure is from T1, when the train leaves it")
end)

---Starts the run-around with the given other train led by the dispatcher (see `T.trainOver()`), and waits until its first route could be set.
---@param other table The other train.
---@return RunAround, table<string, table>
local function startWith(other)
	setUp()
	local trains = _Obj:assertGetSchematic("ST").dispatcher.trains
	trains.R1 = other
	_Obj:startRunAround(track("T1"))
	wait(20)
	return assert(_Obj:getRunAround("TME1")), trains
end

T.test("the locomotive gives way to a train which needs the tracks of its move soon, and goes once that train has gone", function()
	local runAround, trains = startWith(T.trainOver({"TW2"}))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP and runAround.waitingFor == "R1", tostring(runAround.waitingFor))
	wait(60)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "still waiting")
	trains.R1 = nil
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2 and runAround.waitingFor == nil)
	-- A train needing the tracks only after the locomotive has cleared them: two tracks of 150 m and the locomotive, at 4 m/s, and 2 minutes more.
	startWith(T.trainOver({"TW2"}, 1000))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the train is still far away")
end)

T.test("the locomotive does not give way to a train which cannot go before it, as both would wait for each other", function()
	startWith(T.trainOver({"TW2"}, 0, "TME1"))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the train waits for the train of the run-around")
	startWith(T.trainOver({"TW2"}, 0, "TME7"))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "it waits for another one")
	startWith(T.trainOver({"TW2"}, 0, nil, true))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the train is busy at its stop itself")
	startWith(T.trainOver({"TW2", "T1"}))
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "the cars stand on its way")
	-- The locomotive has left its cars for TX, which is on the way of the train: it has to go back to let it through.
	local runAround, trains = startWith(T.trainOver({}))
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	trains.R1 = T.trainOver({"TW2", "TX"})
	-- Time to come to a stand, and then to change the cab.
	wait(11)
	wait(assert(runAround.routeAllowedAt) - _Ticks)
	assert(runAround.move == 2 and _Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and runAround.gaveWay == 0, "from TX: " .. runAround.gaveWay)
end)

T.test("the moves of a run-around wait for the trains only for a while, all of them together", function()
	local runAround, trains = startWith(T.trainOver({"TW2"}))
	wait(200)
	trains.R1, trains.R2 = nil, T.trainOver({"TW2"})
	wait(98)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP and runAround.waitingFor == "R2", tostring(runAround.waitingFor))
	wait(2)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "after 5 minutes: " .. runAround.gaveWay)
end)

T.test("the first route is set only once the locomotive has been uncoupled, as a driver who has not stopped would shunt with the whole train", function()
	setUp()
	local consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	local getConsist = _Obj.trainTracker.getConsist
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getConsist = function() return consist end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getTracks = function() return {"T1"} end
	_Obj:startRunAround(track("T1"))
	wait(60)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "the driver has not stopped and uncoupled yet")
	-- The driver has stopped at the W4 and uncoupled the locomotive: they get the time to go on shunting.
	consist = {{vehicle = loco}}
	wait(1) -- seen in the next update
	wait(9)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "too early for the first route")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "move 1")
	-- Uncoupled soon after the start: the time from the start is waited for, as before.
	setUp()
	consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	_Obj.trainTracker.getConsist = function() return consist end
	_Obj.trainTracker.getTracks = function() return {"T1"} end
	_Obj:startRunAround(track("T1"))
	wait(4)
	consist = {{vehicle = loco}}
	wait(15)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, "too early for the first route")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "move 1, after the time from the start")
	_Obj.trainTracker.getConsist = getConsist
end)

T.test("the driver is told to uncouple the locomotive only once the train has stood for a while, as it may still be braking to the W4", function()
	setUp()
	local standing = false
	_API.canReadVelocity = function() return true end
	_API.vehicleIsStanding = function() return standing end
	_Obj:startRunAround(track("T1"))
	wait(30)
	assert(#commands == 0, "the train is still moving: " .. table.concat(commands, ","))
	standing = true
	wait(5)
	assert(#commands == 0, "it has not stood long enough: " .. table.concat(commands, ","))
	wait(1)
	assert(#commands == 1 and commands[1] == "loco:Shunt 0 0", table.concat(commands, ","))
	wait(30)
	assert(#commands == 1, "told once: " .. table.concat(commands, ","))
	_API.canReadVelocity, _API.vehicleIsStanding = nil, nil
end)

T.test("the run-around is done once the locomotive has coupled to the cars and its driver has had the time to change the cab, which tells the direction", function()
	setUp()
	local consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	local found = {}
	local tracker = _Obj.trainTracker
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.getConsist = function() return consist end
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.findDirectionByCab = function(_, id) table.insert(found, id) return true end
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"))
	-- The locomotive has come back to the cars after its last move.
	consist = {{vehicle = loco}}
	runAround.state = "coupling"
	wait(30)
	assert(_Obj:getRunAround("TME1") and #found == 0, "not coupled yet")
	consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	wait(15)
	assert(_Obj:getRunAround("TME1") and #found == 0, "the driver is changing the cab")
	wait(1)
	assert(_Obj:getRunAround("TME1") == nil and #found == 1 and found[1] == "TME1", "the direction is found by the cab")
	assert(notifications[#notifications]:find("done", 1, true), notifications[#notifications])
end)

T.test("a train which has arrived from the other side is run around the other way", function()
	createStation()
	enter("TW2", loco)
	enter("T1", loco)
	free("TW2")
	enter("T1", car1)
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(runAround.moves[1].target == "TA" and runAround.moves[2].target == "TX" and runAround.moves[3].target == "T1")
	assert(runAround.moves[1].start == "S_1W" and runAround.moves[2].start == "S_A" and runAround.moves[3].start == "S_X")
end)

T.test("a run-around at a station of the timetable has the locomotive uncoupled by a command, and the station no mark @", function()
	setUp()
	local timetable = _Obj:assertGetTimetable("TME1") --[[@as ServerTimetable]]
	_Obj:startRunAround(track("T1"))
	-- Told to shunt while standing at the W4 of the station, the driver no longer looks at it (MaSzyna `shuntAtStop`).
	assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(#commands == 1 and commands[1] == "loco:Shunt 0 0", table.concat(commands, ","))
	-- The station stays in the timetable for the simulator, without any mark.
	local text = timetable:generateSimText()
	assert(text:find("Station", 1, true) and not text:find("@", 1, true), text)
end)

T.test("no run-around if the train does not stop at the station, as its departure time would not be waited for", function()
	setUp(false)
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("no stop", 1, true), notifications[1])
	-- A stop without any stopping time is passed through as well.
	setUp(0)
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("no stop", 1, true), notifications[1])
end)

T.test("a run-around at a station which is not in the timetable has the locomotive uncoupled by a command as well", function()
	createStation()
	-- The train goes from Start to Far, and waits at Station, e.g. as it cannot go on from there.
	_Obj:addTimetable("TME1", {category = "TME", stations = {{name = "Start", stopTime = 1}, {name = "Far", travelTime = 30}}}, "10:00")
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	enter("T1", car2)
	commands, notifications = {}, {}
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(#commands == 1 and commands[1] == "loco:Shunt 0 0", "only the locomotive: " .. table.concat(commands, ","))
end)

T.test("the client is told once if the locomotive has not coupled to its cars again in time, and the run-around still waits for it", function()
	setUp()
	local consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getConsist = function() return consist end
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(runAround.consistLength == 3, tostring(runAround.consistLength))
	-- Back on the track of its cars, but not coupled to them.
	consist = {{vehicle = loco}}
	---@diagnostic disable-next-line: invisible
	runAround:startCoupling()
	notifications = {}
	wait(299)
	assert(#notifications == 0 and runAround.state == "coupling", tostring(notifications[1]))
	wait(100)
	assert(#notifications == 1 and notifications[1]:find("has not coupled to the cars for 300 s", 1, true), tostring(notifications[1]))
	consist = {{vehicle = loco}, {vehicle = car1}, {vehicle = car2}}
	wait(1)
	assert(runAround.coupledAt == _Ticks and _Obj:getRunAround("TME1"), "coupled")
	wait(15)
	assert(_Obj:getRunAround("TME1") == nil and notifications[#notifications]:find("done", 1, true), notifications[#notifications])
end)

T.test("the commands go only to the locomotive of the train, not to another train on the same track, and the run-around stops without it", function()
	createStation()
	_Obj:addTimetable("TME1", {category = "TME", stations = {{name = "Start", stopTime = 1}, {name = "Far", travelTime = 30}}}, "10:00")
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	commands, notifications = {}, {}
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(#commands == 1 and commands[1] == "loco:Shunt 0 0", "not to the car: " .. table.concat(commands, ","))
	-- Another train with a driver comes to the other end of the same track.
	enter("T1", {name = "other", timetable = "TMS2"})
	commands = {}
	---@diagnostic disable-next-line: invisible
	assert(runAround:sendCommand("T1", "Shunt", -3, 3) and #commands == 1 and commands[1] == "loco:Shunt -3 3", table.concat(commands, ","))
	-- The locomotive is gone from the track: the run-around cannot go on.
	commands = {}
	track("T1").vehicles[loco] = nil
	---@diagnostic disable-next-line: invisible
	assert(runAround:sendCommand("T1", "Change_direction", 0, 0) == false and runAround:isDone() and #commands == 0)
	assert(notifications[#notifications]:find("has no driver on track T1", 1, true), notifications[#notifications])
end)

T.test("no run-around if there is more than one train on the track", function()
	setUp()
	enter("T1", {name = "other", timetable = "TMS2"})
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and _Obj:getRunAround("TMS2") == nil)
	assert(notifications[1]:find("there are 2 trains on the track (TME1, TMS2)", 1, true), notifications[1])
end)

T.test("no run-around without a free way around the train", function()
	setUp()
	enter("T2", {name = "other", timetable = "none"})
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("no free way around the train", 1, true), notifications[1])
	assert(#commands == 0, "nothing must be uncoupled")
end)

T.test("no run-around through a track held for another move, nor one which is stopped holding its tracks", function()
	setUp()
	_Obj.trackHolds:hold("TX", TrackHoldHolder.DISPATCHER, "dyspozytor", TrackHoldReason.DISPATCHER)
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("no free way around the train", 1, true), notifications[1])
	assert(holdOf("TA") == "-", "held without a run-around: " .. holdOf("TA"))
	_Obj.trackHolds:release("TX", TrackHoldHolder.DISPATCHER, "dyspozytor")
	assert(_Obj:startRunAround(track("T1"), true) and holdOf("TX") == "0:TME1 6")
	_Obj:stopRunAround(track("T1"))
	assert(holdOf("TX") == "-" and holdOf("TA") == "-", holdOf("TX") .. ", " .. holdOf("TA"))
end)

T.test("a locomotive pushing its train, at its rear end, is run around it from that end", function()
	setUp()
	-- The train has arrived from the west, but its locomotive is at its rear end, at the west end: it leaves from there.
	local tracker = _Obj.trainTracker
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.canLead = function() return false end
	_Obj:startRunAround(track("T1"))
	local runAround = assert(_Obj:getRunAround("TME1"), notifications[1])
	assert(runAround.moves[1].start == "S_1W" and runAround.moves[1].target == "TA" and runAround.moves[2].target == "TX", runAround.moves[1].start)
	assert(runAround.moves[3].start == "S_X" and runAround.moves[3].target == "T1" and runAround.farEnd == "TW1", runAround.moves[3].start)
	-- The front of the train is not turned around for it.
	assert(tracker:getHead("TME1").from == "TW1")
end)

T.test("no run-around on a track without a shunting target", function()
	setUp()
	-- The train is still entering its track.
	enter("TW1", {name = "loco2", timetable = "TME1"})
	_Obj:startRunAround(track("TW1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("no shunting target", 1, true), notifications[1])
end)

T.test("no run-around if the direction of the train is not known, or without a train", function()
	setUp()
	_Obj.trainTracker:forgetTrain("TME1")
	_Obj:startRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil and notifications[1]:find("direction", 1, true), notifications[1])
	_Obj:startRunAround(track("T2"))
	assert(notifications[2]:find("no train with a timetable", 1, true), notifications[2])
end)

T.test("a run-around is told possible on a track ahead of the train, from where it comes to it, regardless of the tracks occupied", function()
	-- A train comes from TA onto the station tracks.
	tiles["3,2"].semaphoreAllowTrain, tiles["8,2"].trainTarget, tiles["8,1"].trainTarget = true, true, true
	createStation()
	tiles["3,2"].semaphoreAllowTrain, tiles["8,2"].trainTarget, tiles["8,1"].trainTarget = nil, nil, nil
	local RunAround = require("lua.Shunting.RunAround")
	local schematic = _Obj:assertGetSchematic("ST")
	local fromWest = schematic:assertGetTile(1, 2)
	assert(RunAround.isPossibleOn(schematic, fromWest, "T1", nil, true, false) == true, "on T1, with TX ahead and TA behind")
	-- Occupied tracks do not matter, as the train is still coming.
	enter("TX", car1)
	assert(RunAround.isPossibleOn(schematic, fromWest, "T1", nil, true, false) == true)
	-- T2 has no shunting target, so the locomotive cannot be shunted from it.
	assert(RunAround.isPossibleOn(schematic, fromWest, "T2", nil, true, false) == false)
	local arrival = assert(RunAround.findArrival(schematic, fromWest, "T1", nil, true, false))
	assert(arrival.track == "T1" and arrival.from == "TW1" and arrival.dir == 3, string.format("%s from %s, %s", arrival.track, arrival.from, arrival.dir))
end)

T.test("the locomotive couples to passenger cars with the air pipe and the heating, and to freight cars without", function()
	createStation()
	local RunAround = require("lua.Shunting.RunAround")
	local stations = {{name = "Start", stopTime = 1}, {name = "Station", travelTime = 10}}
	_Obj:addTimetable("EIC1", {category = "EIC", stations = stations}, "10:00")
	_Obj:addTimetable("ROJ1", {stations = stations}, "10:00")
	local function couplers(id)
		---@diagnostic disable-next-line: invisible
		return RunAround(_Obj:assertGetSchematic("ST"), "T1", id):getCouplers()
	end
	assert(couplers("EIC1") == 99 and couplers("ROJ1") == 99, "passenger trains")
	assert(couplers("TME1") == 3, "a freight train")
	-- The couplings the locomotive has been seen coupled to its cars with, when the simulator tells them, come first.
	local seen = _Obj.trainTracker.getDriverCouplings
	_Obj.trainTracker.getDriverCouplings = function(_, id) return id == "TME1" and 35 or nil end
	assert(couplers("TME1") == 35 and couplers("EIC1") == 99)
	_Obj.trainTracker.getDriverCouplings = seen
end)

T.test("a stopped run-around does nothing more, and the train is not dispatched during one", function()
	setUp()
	_Obj:startRunAround(track("T1"))
	local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
	local train = DispatcherTrain(_Obj:assertGetSchematic("ST"), {id = "TME1", stations = {}})
	local stepped = false
	train.dispatchStep = function() stepped = true end
	train:dispatch()
	assert(not stepped, "the train must not be dispatched during its run-around")
	_Obj:stopRunAround(track("T1"))
	assert(_Obj:getRunAround("TME1") == nil)
	train:dispatch()
	assert(stepped)
end)

T.finish()
