-- A shunting locomotive takes the cars from one track to another and goes back (`ShuntingTask`): starting it, planning the moves,
-- and doing them step by step.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

local commands, notifications, timetables = {}, {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle.scenery end,
	canSetTimetableText = function() return true end,
	-- The driver takes the name of the timetable from its header.
	vehicleSetTimetable = function(_, vehicle, text, speed)
		vehicle.timetable = text:match("Rodzaj i numer pociągu%s*|%s*(%S+)")
		table.insert(timetables, string.format("%s:%s %s", vehicle.scenery, vehicle.timetable, speed))
		return true
	end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, string.format("%s %s %s", values.str, values.num1, values.num2)) end,
	-- The length of a vehicle, if the test gives it.
	vehicleGetData = function(_, vehicle) return vehicle.length end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
_MapIndex = require("lua.core.MapIndex")()

-- The station of `test_run_around.lua`: the track T1 between the switches W1 and W2, T2 next to it, and the stubs TA and TX behind them.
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

-- The locomotive has a driver, and its name in the scenery; the cars have neither.
local loco, car1, car2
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
-- The number of vehicles of the consist of the locomotive, as the simulator tells them by the couplers, and the cars coupled to it,
-- in their order from it, if the test gives them.
local consistLength, consistCars

-- The same station, with the sidings TX and TY left to the west only through the switch zone TZ, which has no semaphore of its own:
-- the route from S_X does not set its switch W3.
--   y=1:                                                    /TZ  TY  TY* TY
--   y=2:  ...  T1  T1   >    W2    <   TZ(W3)  TX  TX*  TX
--             (x=6..9)  x10  x11   x12  x13    (x=14..16)
local zoneTiles = {}
for key, tile in pairs(tiles) do
	zoneTiles[key] = tile
end
zoneTiles["13,2"] = {id = "switchL7", trackID = "TZ", switchID = "W3"}
zoneTiles["14,1"] = {id = "curve6", trackID = "TZ"}
zoneTiles["15,1"] = {id = "track-", trackID = "TY", shuntTarget = true}
zoneTiles["16,1"] = {id = "track-", trackID = "TY"}
zoneTiles["14,2"] = {id = "track-", trackID = "TX"}
zoneTiles["15,2"] = {id = "track-", trackID = "TX", shuntTarget = true}
zoneTiles["16,2"] = {id = "track-", trackID = "TX"}

---Sets up the station with the locomotive standing on TX, having come there from the west, and the cars on TA.
---@param name string? The name of the timetable of the driver, `"SM42-550"` (the technical one) by default.
---@param zone boolean? Whether TX is left through the switch zone TZ.
local function setUp(name, zone)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = zone and 16 or 15, h = 2, tiles = zone and zoneTiles or tiles})
	_MapIndex:generate(_Obj:getSchematics())
	commands, notifications, timetables = {}, {}, {}
	_Ticks = 0
	loco, car1, car2 = {scenery = "SM42-550", timetable = name or "SM42-550"}, {scenery = "car1"}, {scenery = "car2"}
	enter("TW2", loco)
	if zone then
		enter("TZ", loco)
		free("TW2")
		enter("TX", loco)
		free("TZ")
	else
		enter("TX", loco)
		free("TW2")
	end
	enter("TA", car1)
	enter("TA", car2)
	consistLength, consistCars = 1, nil
	-- Only the length counts, the locomotive first.
	_Obj.trainTracker.getConsist = function(self, id)
		local consist, set = {}, {}
		for i = 1, consistLength do
			local vehicle = i == 1 and loco or (consistCars and consistCars[i - 1]) or {}
			table.insert(consist, {vehicle = vehicle, reversed = false})
			set[vehicle] = true
		end
		self.consistCache[id] = {consist = consist, set = set, tick = _Ticks}
		return consist
	end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.startCabChange = function() return 15 end
end

---Waits the given number of seconds, updating the shunting every second.
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_Obj:updateShuntingTasks()
	end
end

---Makes the locomotive go over the tracks of the route of the given move and stop on its target track: it enters each of them, and they
---are freed behind it, the target track being entered last. Its front is set there, coming from the last track of the route before it.
local function go(move, from)
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(move.tracks)) do
		if trackID ~= move.target then
			enter(trackID, loco)
		end
	end
	enter(move.target, loco)
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(move.tracks)) do
		if trackID ~= move.target then
			free(trackID)
		end
	end
	_Obj.trainTracker:setHead("SM42-550", track(move.target), from)
end

local function start(passenger)
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), passenger == true)
	return _Obj.shuntingTasks["SM42-550"]
end

T.test("the moves are planned to the cars, with them pulled to the target track, and back through its other end", function()
	setUp()
	local task = assert(start(), notifications[1])
	wait(1)
	assert(#task.steps == 3, notifications[#notifications])
	local function describe(step) return string.format("%s>%s%s", step.move.start, step.move.target, step.changeDirection and "<" or "") end
	local plan = describe(task.steps[1]) .. " " .. describe(task.steps[2]) .. " " .. describe(task.steps[3])
	assert(plan == "S_X>TA< S_A>T1< S_1E>TX", plan)
	assert(_Obj:getTrackHold("T1") and _Obj:getTrackHold("T1").id == "SM42-550" and _Obj:getTrackHold("TA").id == "SM42-550", "the target track and the track of the cars are held for the shunting")
	assert(not _Obj:getTrackHold("TX"), "not the track of the locomotive")
	assert(#timetables == 0, "the driver has the technical timetable already")
end)

T.test("cars which can be taken on through the other end of their track are pushed there, and the locomotive goes back the way it has come", function()
	setUp()
	free("TA")
	enter("T1", car1)
	_Obj:startShunting(track("TX"), track("T1"), track("TA"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	wait(1)
	local function describe(step) return string.format("%s>%s%s", step.move.start, step.move.target, step.changeDirection and "<" or "") end
	local plan = describe(task.steps[1]) .. " " .. describe(task.steps[2]) .. " " .. describe(task.steps[3])
	assert(plan == "S_X>T1< S_1W>TA S_A>TX<", plan)
end)

T.test("the locomotive takes the cars step by step: coupling, the move with them, uncoupling and going back", function()
	setUp()
	local task = assert(start())
	wait(2)
	-- It faces away from the cars.
	assert(commands[1] == "Change_direction 0 0", table.concat(commands, ","))
	-- The route after the time of the cab change.
	wait(30)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP, "too early for the route")
	wait(5)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2, "move 1: shunting signal to the cars")
	assert(commands[2] == "Shunt -2 3", "couple to the freight cars at the end of the route: " .. table.concat(commands, ","))
	go(task.steps[1].move, "TW1")
	wait(1)
	assert(task.state == "coupling", task.state)
	-- Coupled: three vehicles now.
	wait(20)
	assert(task.state == "coupling", "not coupled yet")
	consistLength = 3
	wait(11)
	assert(#commands == 2, table.concat(commands, ","))
	wait(1)
	assert(task.step == 2 and commands[3] == "Change_direction 0 0", table.concat(commands, ","))
	wait(40)
	assert(_Obj:assertGetSemaphore("S_A").speed == Speed.MS2, "move 2: shunting signal from TA to T1")
	assert(_Obj:getTrackHold("TA"), "the track of the cars, until they have left it")
	-- With the cars to T1, which they keep occupied.
	free("TA")
	go(task.steps[2].move, "TW1")
	wait(1)
	assert(task.state == "uncoupling", task.state)
	assert(not _Obj:getTrackHold("TA") and _Obj:getTrackHold("T1"), "the cars have left their track, the target is held until the end")
	wait(10)
	assert(commands[4] == "Shunt 0 0", table.concat(commands, ","))
	consistLength = 1
	wait(12)
	assert(task.step == 3 and _Obj:assertGetSemaphore("S_1E").speed == Speed.MS2, "move 3: back to TX, going on the way it faces")
	-- Told to stand once uncoupled, as the driver would go on on its own.
	assert(commands[5] == "ShuntVelocity 0 0" and #commands == 5, "no direction change: " .. table.concat(commands, ","))
	go(task.steps[3].move, "TW2")
	wait(1)
	assert(_Obj.shuntingTasks["SM42-550"] == nil and not _Obj:getTrackHold("T1"), "done")
	assert(notifications[#notifications]:find("wróciła na TX", 1, true) or notifications[#notifications]:find("back on TX", 1, true), notifications[#notifications])
end)

-- The cars of B, left there by A: car1 and car2, waiting on TA for their locomotive.
local function setCarsWaiting()
	local circulations = _Obj.circulations
	circulations:setData({
		timetables = {A = {start = "09:00", stations = {{name = "X"}, {name = "Station"}}}, B = {start = "12:00", stations = {{name = "Station"}, {name = "X"}}}},
		circulations = {{id = "W", part = "cars", start = {track = "TA"}, vehicles = {"CAR1", "car2"}, timetables = {"A", "B"}}},
	})
	circulations:setCarsWaiting("B", "TA", "timetable A")
	return circulations
end

T.test("cars waiting for their next timetable do not wait anywhere while they are shunted, and wait on the target track after it", function()
	setUp()
	local circulations = setCarsWaiting()
	assert(circulations:getWaitingCars("B") == "TA")
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	assert(circulations:getWaitingCars("B") == nil, "to be taken from there")
	-- Taken from TA, whose hold has been released, but not left on T1 yet.
	free("TA")
	enter("T1", car1)
	enter("T1", car2)
	task:releaseTrack("TA")
	assert(circulations:getWaitingCars("B") == nil, "still being shunted")
	task.state, task.step, task.steps = "moving", 1, {{move = {routeSet = true, target = "TX"}, role = "back"}}
	---@diagnostic disable-next-line: invisible
	task.advanceMove = function() return true end
	wait(1)
	assert(task.succeeded and _Obj.shuntingTasks["SM42-550"] == nil)
	assert(circulations:getWaitingCars("B") == "T1", tostring(circulations:getWaitingCars("B")))
	assert(table.concat(notifications, "|"):find("The cars of B wait on T1 now, not on TA", 1, true), table.concat(notifications, "|"))
end)

T.test("cars waiting next to the ones taken may be fetched once the shunting has left their track, and a stopped shunting leaves them there", function()
	setUp()
	local circulations = setCarsWaiting()
	enter("TA", {scenery = "car3"})
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, 1)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	assert(circulations:getWaitingCars("B") == nil)
	task:releaseTrack("TA")
	assert(circulations:getWaitingCars("B") == "TA", "only car3 has been taken")
	local told = #notifications
	_Obj:stopShunting(track("TX"))
	assert(circulations:getWaitingCars("B") == "TA" and #notifications == told + 1, "nothing told about the cars")
end)

T.test("a shunting stopped with the cars already on another track is no reason to look for them on the old one", function()
	setUp()
	local circulations = setCarsWaiting()
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false)
	free("TA")
	enter("T1", car1)
	enter("T1", car2)
	_Obj:stopShunting(track("TX"))
	assert(circulations:getWaitingCars("B") == "T1")
end)

T.test("no cab change is noted for a driver who has not been told to change the direction, as they are not found: the shunting stops", function()
	setUp()
	local task = assert(start())
	local cabChanges = 0
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.startCabChange = function()
		cabChanges = cabChanges + 1
		return 15
	end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return nil end
	wait(2)
	assert(task:isDone() and #commands == 0 and cabChanges == 0, task.state .. " " .. table.concat(commands, ",") .. " " .. cabChanges)
end)

T.test("the locomotive couples to passenger cars with the air pipe and the heating", function()
	setUp()
	local task = assert(start(true))
	wait(40)
	assert(commands[2] == "Shunt -2 99", table.concat(commands, ","))
	assert(task.couplers == 99)
end)

T.test("a route waits for a train which needs one of its tracks soon", function()
	setUp()
	local task = assert(start())
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = T.trainOver({"TW2"})
	wait(40)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP and task.waitingFor == "R1", "the train goes first")
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = nil
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and task.waitingFor == nil)
end)

T.test("the shunting waits for a train however long it takes, but not for one which cannot go before it", function()
	setUp()
	local task = assert(start())
	local trains = _Obj:assertGetSchematic("ST").dispatcher.trains
	trains.R1 = T.trainOver({"TW2"})
	wait(1200)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP and task.waitingFor == "R1", "less important than the trains")
	-- The locomotive stands on TX, which the train is to go over: it would wait for the locomotive.
	trains.R1 = T.trainOver({"TW2", "TX"})
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and task.waitingFor == nil)
end)

T.test("a route does not wait for a train planned through its tracks which needs them only after the move has cleared them", function()
	setUp()
	local task = assert(start())
	-- To TA over TW2, T1 and TW1, none of a known length, TA, where it stops, not counted: 3 * 150 m and the locomotive, of 100 m,
	-- at 4 m/s, and 2 minutes more.
	local moveTime = (3 * 150 + 100) / 4 + 120
	local neededIn = moveTime + 1
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = T.trainOver({"TW2"}, neededIn)
	wait(40)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and task.waitingFor == nil, "the train comes after the move")
	setUp()
	task = assert(start())
	neededIn = moveTime
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = T.trainOver({"TW2"}, neededIn)
	wait(40)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP and task.waitingFor == "R1", "the train would come before the move has cleared its tracks")
end)

T.test("a locomotive without the technical timetable gets it, named after the locomotive, starting shunting and waiting for a signal", function()
	setUp("none")
	local task = assert(start(), notifications[1])
	assert(timetables[1] == "SM42-550:SM42-550 0.01", tostring(timetables[1]))
	assert(commands[1] == "Shunt -2 0", table.concat(commands, ","))
	assert(task.timetableID == "SM42-550" and _Obj:getTimetable("SM42-550") == nil, "no timetable of a train, so no dispatcher leads it")
end)

T.test("no shunting with a train, on the same tracks, without the name of the locomotive, or twice", function()
	setUp()
	_Obj:startShunting(track("TX"), track("TA"), track("TA"), false)
	assert(notifications[1]:find("muszą być różne", 1, true) or notifications[1]:find("must differ", 1, true), notifications[1])
	assert(next(_Obj.shuntingTasks) == nil)
	setUp("ROJ1")
	_Obj:addTimetable("ROJ1", {category = "ROJ", stations = {{name = "Station", stopTime = 1}, {name = "Other", travelTime = 10}}}, "10:00")
	notifications = {}
	start()
	assert(notifications[1]:find("ROJ1", 1, true) and next(_Obj.shuntingTasks) == nil, notifications[1])
	setUp()
	loco.scenery = nil
	start()
	assert(notifications[1]:find("nazw pojazdów", 1, true) or notifications[1]:find("names of the vehicles", 1, true), notifications[1])
	setUp()
	assert(start())
	notifications = {}
	start()
	assert(notifications[1]:find("SM42-550", 1, true), notifications[1])
end)

---Waits until the route from the given semaphore is set, at most the given number of seconds (120 by default).
local function untilRoute(semaphoreID, limit)
	for _ = 1, limit or 120 do
		if _Obj:assertGetSemaphore(semaphoreID).speed == Speed.MS2 then
			return true
		end
		wait(1)
	end
	return false
end

---Describes the steps of the given task, e.g. `S_X>TA< S_A>T1<`: the semaphore, the target and `<` for a direction change before.
local function describeSteps(task)
	local texts = {}
	for i, step in ipairs(task.steps) do
		texts[i] = string.format("%s>%s%s", step.move.start, step.move.target, step.changeDirection and "<" or "")
	end
	return table.concat(texts, " ")
end

T.test("the track of the cars, reserved by the route though occupied, is released once the locomotive is there, so that cars can be brought back to it", function()
	setUp()
	local task = assert(start())
	wait(1)
	assert(untilRoute("S_X"))
	assert(track("TA").reserved, "the route reserves the track of the cars, which is occupied, so entering it does not release it")
	go(task.steps[1].move, "TW1")
	wait(1)
	assert(task.state == "coupling" and not track("TA").reserved, task.state)
end)

T.test("a number of the cars is taken: the locomotive is uncoupled from the rest, which stays on their track, and pulls the ones it has", function()
	setUp()
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, 1)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	assert(notifications[1]:find("1 wag.", 1, true) or notifications[1]:find("1 cars", 1, true), notifications[1])
	wait(1)
	assert(describeSteps(task) == "S_X>TA< S_A>T1< S_1E>TX", describeSteps(task))
	assert(untilRoute("S_X"), "move 1")
	go(task.steps[1].move, "TW1")
	-- Coupled to both cars.
	consistLength = 3
	wait(13)
	assert(task.state == "cutting" and commands[#commands] == "Shunt 1 0", task.state .. ": " .. table.concat(commands, ","))
	wait(30)
	assert(task.state == "cutting" and task.step == 1, "not before the consist has only the cars taken")
	consistLength = 2
	wait(1)
	assert(commands[#commands] == "ShuntVelocity 0 0", "told to stand: " .. table.concat(commands, ","))
	wait(11)
	assert(task.state == "moving" and task.step == 2, task.state)
	assert(untilRoute("S_A"), "move 2: with the car taken")
end)

T.test("the locomotive is not uncoupled from the cars when it has coupled to no more of them than taken", function()
	setUp()
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, 5)
	local task = assert(_Obj.shuntingTasks["SM42-550"])
	wait(1)
	assert(untilRoute("S_X"))
	go(task.steps[1].move, "TW1")
	consistLength = 3
	wait(12)
	assert(task.state == "moving" and task.step == 2 and not table.concat(commands, ","):find("Shunt 5 0", 1, true), task.state)
end)

T.test("the shunting stops if the locomotive is not uncoupled from the cars which stay", function()
	setUp()
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, 1)
	local task = assert(_Obj.shuntingTasks["SM42-550"])
	wait(1)
	assert(untilRoute("S_X"))
	go(task.steps[1].move, "TW1")
	consistLength = 3
	wait(12)
	assert(task.state == "cutting")
	wait(121)
	assert(task:isDone() and not task.succeeded and tostring(task.problem):find("120", 1, true), tostring(task.problem))
end)

T.test("with only some of the cars taken, they are not pushed on through the other end of their track, where the rest stays", function()
	setUp()
	free("TA")
	enter("T1", car1)
	_Obj:startShunting(track("TX"), track("T1"), track("TA"), false, 1)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	wait(1)
	local plan = describeSteps(task)
	assert(plan ~= "S_X>T1< S_1W>TA S_A>TX<" and plan:find("^S_X>T1< S_1E>"), plan)
end)

T.test("the cars brought are coupled to the ones on the target track, and the locomotive is uncoupled from all of them", function()
	setUp()
	-- The cars to take on T1, and another one on TA, where they are taken.
	free("TA")
	enter("T1", car1)
	enter("TA", car2)
	_Obj:startShunting(track("TX"), track("T1"), track("TA"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	wait(1)
	assert(describeSteps(task) == "S_X>T1< S_1W>TA S_A>TX<", describeSteps(task))
	assert(untilRoute("S_X"))
	go(task.steps[1].move, "TW2")
	consistLength = 2
	wait(12)
	assert(untilRoute("S_1W"), "move 2")
	assert(task.joining and commands[#commands] == "Shunt -2 3", "pushed to the car on TA to couple: " .. table.concat(commands, ","))
	go(task.steps[2].move, "TW1")
	wait(1)
	assert(task.state == "coupling", task.state)
	wait(20)
	assert(task.state == "coupling", "not joined yet")
	consistLength = 3
	wait(11)
	assert(task.state == "uncoupling" and not task.joining, task.state)
	wait(1)
	assert(commands[#commands] == "Shunt 0 0", table.concat(commands, ","))
	consistLength = 1
	wait(12)
	assert(task.step == 3 and task.state == "moving", "back home: " .. task.state)
end)

T.test("the cars brought are left next to the ones on the target track without coupling, if the task says so", function()
	setUp()
	free("TA")
	enter("T1", car1)
	enter("TA", car2)
	local task = assert(_Obj:createShuntingTask(track("TX"), "T1", "TA", false, nil, false))
	wait(1)
	assert(untilRoute("S_X"))
	go(task.steps[1].move, "TW2")
	consistLength = 2
	wait(12)
	assert(untilRoute("S_1W"))
	local _, couplings = table.concat(commands, ","):gsub("Shunt %-2 3", "")
	assert(not task.joining and couplings == 1, "only to the cars taken: " .. table.concat(commands, ","))
	go(task.steps[2].move, "TW1")
	wait(1)
	assert(task.state == "uncoupling", task.state)
end)

T.test("cars on the target track keep the locomotive from pulling the cars straight there, as it would run into them", function()
	setUp()
	enter("T1", {scenery = "car3"})
	_Obj:startShunting(track("TX"), track("TA"), track("T1"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	wait(1)
	local plan = describeSteps(task)
	assert(not plan:find("S_A>T1< S_1E>TX", 1, true), plan)
end)

T.test("the locomotive comes to the cars of a train from the end away from its front, and does not give way to that train", function()
	setUp()
	-- The train R1 on T1 has come from the east, so its front, with its locomotive, is at the west end.
	free("TA")
	enter("T1", {timetable = "R1"})
	enter("T1", car1)
	_Obj.trainTracker:setHead("R1", track("T1"), "TW2")
	local dispatcher = _Obj:assertGetSchematic("ST").dispatcher
	dispatcher.trains.R1 = T.trainOver({"TW1", "T1", "TW2"})
	local task = assert(_Obj:createShuntingTask(track("TX"), "T1", "TA", false, 1, true, "R1"))
	wait(1)
	assert(describeSteps(task):find("^S_X>T1<"), describeSteps(task))
	assert(untilRoute("S_X") and task.waitingFor == nil, "R1 waits for the shunting")
	-- Another train needing the tracks goes first.
	dispatcher.trains.R1, dispatcher.trains.R2 = nil, T.trainOver({"TW2"})
	go(task.steps[1].move, "TW2")
	consistLength = 3
	wait(12)
	assert(task.state == "cutting", task.state)
	wait(12)
	consistLength = 2
	for _ = 1, 120 do
		if task.waitingFor then
			break
		end
		wait(1)
	end
	assert(task.waitingFor == "R2" and _Obj:assertGetSemaphore("S_1E").speed == Speed.STOP, tostring(task.waitingFor))
	-- Come from the west, the train has its front at the east end, the only one the locomotive can come to from TX.
	setUp()
	free("TA")
	enter("T1", {timetable = "R1"})
	_Obj.trainTracker:setHead("R1", track("T1"), "TW1")
	local other = assert(_Obj:createShuntingTask(track("TX"), "T1", "TA", false, 1, true, "R1"))
	wait(1)
	assert(other:isDone() and other.problem and other.problem.key == "shunting.noWay", notifications[#notifications])
end)

T.test("the shunting tied to a train waits for the direction of the train, and stops if it is not known", function()
	setUp()
	free("TA")
	enter("T1", {timetable = "R9"})
	local task = assert(_Obj:createShuntingTask(track("TX"), "TA", "T1", false, nil, true, "R9"))
	wait(30)
	assert(task.state == "planning" and #task.steps == 0)
	wait(40)
	assert(task:isDone() and task.problem and task.problem.key == "shunting.trainDirectionUnknown", tostring(task.problem))
end)

T.test("a shunting program of the file starts its task from the home track of the locomotive, and is paused once the task is stopped", function()
	setUp()
	_Obj.circulations:setData({shunting = {{id = "P1", locomotive = "SM42-550", home = "TX", tasks = {{start = "10:00", from = "TA", to = "T1"}}}}})
	assert(#_Obj.circulations:check() == 0, tostring(_Obj.circulations:check()[1]))
	_Obj.circulations:update()
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[#notifications])
	assert(task.trackID == "TX" and task.from == "TA" and task.to == "T1")
	local program = _Obj.circulations.shuntingPrograms[1]
	assert(program.state == "running" and _Obj.circulations:findShuntingProgram(track("TA")) == program)
	_Obj:stopShunting(track("TX"))
	_Obj.circulations:update()
	assert(program.state == "paused", program.state)
	_Obj:controlShuntingProgram(track("TX"), "resume")
	_Obj.circulations:update()
	assert(_Obj.shuntingTasks["SM42-550"] and _Obj.shuntingTasks["SM42-550"] ~= task, "the task again")
	_Obj:controlShuntingProgram(track("T2"), "stop")
	assert(notifications[#notifications]:find("T2", 1, true), notifications[#notifications])
	_Obj:controlShuntingProgram(track("T1"), "stop")
	assert(program.state == "stopped" and _Obj.shuntingTasks["SM42-550"] == nil)
end)

T.test("a siding left through a switch zone without a semaphore starts its moves from the semaphore past the zone, whose switches are set first", function()
	setUp(nil, true)
	local ShuntingJob = require("lua.Shunting.ShuntingJob")
	local schematic = _Obj:assertGetSchematic("ST")
	local exits = ShuntingJob.getZoneExits(schematic, "TY")
	assert(#exits == 1 and exits[1].tile.semaphoreID == "S_X" and exits[1].via == "TZ", "TY: " .. #exits)
	assert(#ShuntingJob.getZoneExits(schematic, "T1") == 0, "T1 has its own semaphores")
	-- W3 leads to TY now.
	local w3, w3Tile = assert(_Obj:getSwitch("W3")), schematic:assertGetTile(13, 2)
	local toTX = w3Tile:getSwitchStatesForDirections(7, 3)[""]
	w3:setState(not toTX)
	local task = assert(start(), notifications[1])
	wait(1)
	local function describe(step) return string.format("%s>%s%s", step.move.start, step.move.target, step.changeDirection and "<" or "") end
	local plan = describe(task.steps[1]) .. " " .. describe(task.steps[2]) .. " " .. describe(task.steps[3])
	assert(plan == "S_X>TA< S_A>T1< S_1E>TX", plan)
	wait(40)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and w3.state == toTX, "W3 set to TX with the route from S_X")
end)

T.test("the switches of the zone are not set while it is a part of another route", function()
	setUp(nil, true)
	local w3, w3Tile = assert(_Obj:getSwitch("W3")), _Obj:assertGetSchematic("ST"):assertGetTile(13, 2)
	local toTX = w3Tile:getSwitchStatesForDirections(7, 3)[""]
	w3:setState(not toTX)
	assert(start(), notifications[1])
	track("TZ").reserved = true
	wait(41)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP and w3.state ~= toTX)
	track("TZ").reserved = false
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and w3.state == toTX)
end)

T.test("no route starts from a semaphore with a switch zone behind it while the driver of another train is behind it, as it would go too", function()
	setUp(nil, true)
	-- Another shunting locomotive on TY, which is left through TZ to S_X too, as at Rembertów 101 and 102 to Tm11.
	local other = {scenery = "ST44-1201", timetable = "st44-1201"}
	enter("TY", other)
	local task = assert(start(), notifications[1])
	wait(80)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.STOP and task.steps[1].move.behind == "st44-1201", "waits for it")
	assert(#notifications == 1, notifications[#notifications])
	wait(ShuntingJob.BEHIND_LIMIT)
	assert(#notifications == 2 and (notifications[2]:find("st44-1201", 1, true)) and notifications[2]:find("TY", 1, true), notifications[#notifications])
	free("TY")
	wait(1)
	assert(_Obj:assertGetSemaphore("S_X").speed == Speed.MS2 and task.steps[1].move.behind == nil)
end)

T.test("no move goes to a track behind such a semaphore while the driver of another train is behind it, but its own cars and train do not count", function()
	setUp(nil, true)
	local task = assert(start(), notifications[1])
	enter("TY", {scenery = "ST44-1201", timetable = "ST44-1201"})
	---@diagnostic disable-next-line: invisible
	assert(task:waitsForDriverBehind({target = "TX"}, nil), "TX is left through S_X, and ST44-1201 is behind it")
	---@diagnostic disable-next-line: invisible
	assert(not task:waitsForDriverBehind({target = "T1"}, nil), "T1 has semaphores of its own")
	free("TY")
	enter("TY", car1)
	---@diagnostic disable-next-line: invisible
	assert(not task:waitsForDriverBehind({target = "TY"}, nil), "cars and its own locomotive on TX")
	enter("TY", {scenery = "EU07-001", timetable = "R1"})
	task.train = "R1"
	---@diagnostic disable-next-line: invisible
	assert(not task:waitsForDriverBehind({target = "TY"}, nil), "the train it is tied to waits for it")
end)

-- A station like Rembertów 14: the target track TD is left to the west only through the switch zone TZ, where no semaphore faces west,
-- straight to the home track TH of the locomotive. The cars stand on TC.
--   y=1:                       /TZ  <S_C  TC  TC*  TC
--   y=2:  TH  TH*  TH  S_H>  W(TZ)  TD   TD*  TD
--        (x=1..3)      x4    x5    (x=6..8)
local wayTiles = {
	["1,2"] = {id = "track-", trackID = "TH"},
	["2,2"] = {id = "track-", trackID = "TH", shuntTarget = true},
	["3,2"] = {id = "track-", trackID = "TH"},
	["4,2"] = {id = "semaphore3", trackID = "TZ", semaphoreID = "S_H", semaphoreAllowShunt = true},
	["5,2"] = {id = "switchL7", trackID = "TZ", switchID = "W"},
	["6,2"] = {id = "track-", trackID = "TD"},
	["7,2"] = {id = "track-", trackID = "TD", shuntTarget = true},
	["8,2"] = {id = "track-", trackID = "TD"},
	["6,1"] = {id = "curve6", trackID = "TZ"},
	["7,1"] = {id = "semaphore7", trackID = "TZ", semaphoreID = "S_C", semaphoreAllowShunt = true},
	["8,1"] = {id = "track-", trackID = "TC"},
	["9,1"] = {id = "track-", trackID = "TC", shuntTarget = true},
	["10,1"] = {id = "track-", trackID = "TC"},
}

---Sets up the station of `wayTiles` with the locomotive on TH, having come there from the east, and the cars on TC, and starts the shunting
---of the cars to TD, or with the cars on TD, to TC. Returns the task.
---@param fromTD boolean? Whether the cars stand on TD and go to TC.
---@return ShuntingTask
local function setUpWay(fromTD)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 10, h = 2, tiles = wayTiles})
	_MapIndex:generate(_Obj:getSchematics())
	commands, notifications, timetables = {}, {}, {}
	_Ticks = 0
	loco, car1 = {scenery = "SM42-550", timetable = "SM42-550"}, {scenery = "car1"}
	enter("TZ", loco)
	enter("TH", loco)
	free("TZ")
	enter(fromTD and "TD" or "TC", car1)
	consistLength = 1
	_Obj.trainTracker.getConsist = function(self, id)
		---@diagnostic disable-next-line: assign-type-mismatch
		self.consistCache[id] = {consist = {{vehicle = loco, reversed = false}}, set = {[loco] = true}, tick = _Ticks}
		return self.consistCache[id].consist
	end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.startCabChange = function() return 15 end
	_Obj:startShunting(track("TH"), track(fromTD and "TD" or "TC"), track(fromTD and "TC" or "TD"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	wait(1)
	return task
end

---Puts the locomotive of the given task, uncoupled, on TD, at the last step of its moves, ready to go back.
---@param task ShuntingTask The task.
local function goToLastStep(task)
	free("TH")
	enter("TD", loco)
	task.step, task.state, task.routeAllowedAt = #task.steps, "moving", _Ticks
	task.current = task.steps[task.step].move
	task.steps[task.step].directionChanged = true
	commands = {}
end

T.test("with no route home, the locomotive goes back without a semaphore, through the switch zone, once the moves by signals are not possible", function()
	local task = setUpWay()
	local function describe(step) return string.format("%s>%s%s", step.move.start or ("[" .. table.concat(step.move.way and step.move.way.tracks or {}, ",") .. "]"), step.move.target, step.changeDirection and "<" or "") end
	local plan = {}
	for i, step in ipairs(task.steps) do
		table.insert(plan, describe(step))
	end
	assert(table.concat(plan, " ") == "S_H>TC< S_C>TH< S_H>TD< [TZ]>TH<", table.concat(plan, " "))
end)

T.test("the cars on a track left only through the switch zone are pulled out of it without a semaphore, to a head track", function()
	local task = setUpWay(true)
	local function describe(step) return string.format("%s>%s%s", step.move.start or ("[" .. table.concat(step.move.way and step.move.way.tracks or {}, ",") .. "]"), step.move.target, step.changeDirection and "<" or "") end
	local plan = {}
	for i, step in ipairs(task.steps) do
		table.insert(plan, describe(step))
	end
	assert(table.concat(plan, " ") == "S_H>TD< [TZ]>TH< S_H>TC< S_C>TH<", table.concat(plan, " "))
	assert(task.steps[2].move.way.arrival.track == "TH" and task.steps[2].move.way.arrival.dir == 7)
	assert(_Obj:getTrackHold("TH").reason == require("lua.core.Enums.TrackHoldReason").SHUNTING_HEAD, "the head track held for the shunting")
end)

T.test("a move without a semaphore sets the switches of the zone, reserves it and tells the driver to go, and to stop once done", function()
	local task = setUpWay()
	goToLastStep(task)
	local w, wTile = assert(_Obj:getSwitch("W")), _Obj:assertGetSchematic("ST"):assertGetTile(5, 2)
	local toTH = wTile:getSwitchStatesForDirections(3, 7)[""]
	w:setState(not toTH)
	wait(1)
	assert(commands[1] == "ShuntVelocity 20 0", table.concat(commands, ","))
	assert(w.state == toTH and track("TZ").reserved, "W set towards TH, and TZ reserved")
	assert(_Obj:assertGetSemaphore("S_H").speed == Speed.STOP, "no signal")
	local move = task.steps[task.step].move
	go(move, "TZ")
	wait(1)
	assert(commands[2] == "ShuntVelocity 0 0" and task:isDone(), table.concat(commands, ","))
end)

T.test("after uncoupling, the locomotive found facing away from the cars it has pushed goes back without a direction change", function()
	local task = setUpWay()
	-- On TD with the cars, after pushing them there.
	free("TH")
	enter("TD", loco)
	task.step, task.state, task.uncoupleAt, task.uncoupleSent = 3, "uncoupling", _Ticks, false
	commands = {}
	-- The driver has turned away from the cars to uncouple, as MaSzyna does: the cab tells it goes west, to TZ, from the end of the tracks.
	local looked = 0
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDirectionByCab = function(self, id)
		looked = looked + 1
		self.heads[id] = {track = "TD"}
		self.towards[id] = "TZ"
		return true
	end
	wait(15)
	assert(commands[1] == "Shunt 0 0" and commands[2] == "ShuntVelocity 0 0", table.concat(commands, ","))
	assert(looked == 1 and task.step == 4 and task.steps[4].changeDirection == false, "planned with a change, found facing the way back")
	-- After the time to set the first route from the start of the shunting.
	wait(15)
	assert(commands[3] == "ShuntVelocity 20 0" and #commands == 3, table.concat(commands, ","))
end)

T.test("a move without a semaphore waits for a train which needs its tracks, and a stopped shunting releases its tracks", function()
	local task = setUpWay()
	goToLastStep(task)
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = T.trainOver({"TZ"})
	wait(5)
	assert(#commands == 0 and not track("TZ").reserved and task.waitingFor == "R1", table.concat(commands, ","))
	_Obj:assertGetSchematic("ST").dispatcher.trains.R1 = nil
	wait(1)
	assert(commands[1] == "ShuntVelocity 20 0" and track("TZ").reserved)
	_Obj:stopShunting(track("TD"))
	assert(not track("TZ").reserved, "released")
end)

T.test("a stopped shunting does nothing more", function()
	setUp()
	local task = assert(start())
	_Obj:stopShunting(track("TA"))
	assert(_Obj.shuntingTasks["SM42-550"] == nil and task:isDone() and not _Obj:getTrackHold("T1"))
	commands = {}
	wait(60)
	assert(#commands == 0 and _Obj:assertGetSemaphore("S_X").speed == Speed.STOP)
end)

---Gives the vehicles and the tracks the given lengths for the given function, see `ShuntingLength`: the locomotive 14 m, the cars standing
---on TA, as many as given, 14 m each, and the tracks by the given table.
local function withLengths(cars, trackLengths, fn)
	loco.length = 14
	free("TA")
	local list = {}
	for i = 1, cars do
		list[i] = {scenery = "c" .. i, length = 14}
		enter("TA", list[i])
	end
	_MapIndex.getTrackLength = function(_, trackID) return trackLengths[trackID] end
	local ok, problem = pcall(fn, list)
	_MapIndex.getTrackLength = nil
	assert(ok, problem)
end

T.test("cars which do not fit on the target track with the locomotive are not taken: the shunting stops, telling the lengths", function()
	setUp()
	withLengths(3, {T1 = 60}, function()
		start()
		wait(1)
		assert(_Obj.shuntingTasks["SM42-550"] == nil, "stopped")
		local text = notifications[#notifications]
		assert(text:find("56 m", 1, true) and text:find("50 m", 1, true), text)
	end)
	-- A number of them: the longest ones are counted.
	setUp()
	withLengths(3, {T1 = 60}, function(cars)
		cars[3].length = 30
		_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, 2)
		wait(1)
		assert(_Obj.shuntingTasks["SM42-550"] == nil and notifications[#notifications]:find("58 m", 1, true), notifications[#notifications])
	end)
	-- With the lengths not known, they are taken to fit.
	setUp()
	withLengths(3, {}, function()
		local task = assert(start())
		wait(1)
		assert(#task.steps == 3 and task.state == "moving")
	end)
end)

T.test("as many cars as fit on the target track are taken, counted once the locomotive has coupled to them, and the rest stays", function()
	setUp()
	withLengths(3, {T1 = 60}, function(cars)
		_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, nil, {fill = true})
		local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
		wait(1)
		assert(task.fillLimited and describeSteps(task) == "S_X>TA< S_A>T1< S_1E>TX", describeSteps(task))
		assert(untilRoute("S_X"))
		go(task.steps[1].move, "TW1")
		consistLength, consistCars = 4, cars
		wait(13)
		assert(task.count == 2 and task.state == "cutting" and commands[#commands] == "Shunt 2 0", table.concat(commands, ","))
	end)
	-- Not even one car fits.
	setUp()
	withLengths(3, {T1 = 37}, function()
		_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, nil, {fill = true})
		wait(1)
		assert(_Obj.shuntingTasks["SM42-550"] == nil, "stopped")
	end)
end)

T.test("cars which fit on no head track are taken in pieces, if the task allows: each one is coupled to the one before it on the target track", function()
	-- Without pieces: no head track holds them.
	setUp()
	enter("T1", {scenery = "car3", length = 14})
	withLengths(7, {T1 = 300, TX = 74}, function()
		start()
		wait(1)
		local text = notifications[#notifications]
		assert(_Obj.shuntingTasks["SM42-550"] == nil and text:find("TX", 1, true) and text:find("64 m", 1, true), text)
	end)
	setUp()
	enter("T1", {scenery = "car3", length = 14})
	withLengths(7, {T1 = 300, TX = 74}, function(cars)
		_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, nil, {pieces = true})
		local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
		wait(1)
		assert(task.pieceMode and task.headTrack == "TX", describeSteps(task))
		local plan = describeSteps(task)
		assert(untilRoute("S_X"))
		go(task.steps[1].move, "TW1")
		consistLength, consistCars = 8, cars
		wait(13)
		-- Three cars each time, or 3 + 2 + 2.
		local counts = table.concat(assert(task.pieceCounts), "+")
		assert(counts == "3+3+1" or counts == "3+2+2", counts)
		assert(task.count == 3 and commands[#commands] == "Shunt 3 0", table.concat(commands, ","))
		consistLength = 4
		wait(13)
		assert(task.state == "moving" and task.step == 2)
		-- Pulled to TX, pushed to T1 and coupled to the car there.
		assert(untilRoute(task.steps[2].move.start))
		go(task.steps[2].move, "TW1")
		wait(1)
		assert(untilRoute(task.steps[3].move.start))
		assert(task.joining)
		go(task.steps[3].move, "TW2")
		consistLength = 5
		wait(12)
		wait(1)
		consistLength = 1
		wait(12)
		-- The next piece, from T1 back to the cars: the track of the cars and the head track are still held.
		local Reason = require("lua.core.Enums.TrackHoldReason")
		assert(_Obj:getTrackHold("TA").reason == Reason.SHUNTING_CARS and _Obj:getTrackHold("TX").reason == Reason.SHUNTING_HEAD)
		assert(task.piece == 2 and task.moved == 3 and task.count == assert(task.pieceCounts)[2], task.state)
		wait(1)
		assert(task.state == "moving" and task.steps[1].move.target == "TA" and #task.steps == #task.template + 1, describeSteps(task))
		assert(describeSteps(task):gsub("^%S+ ", "") == plan:gsub("^%S+ ", ""), describeSteps(task) .. " / " .. plan)
		assert(notifications[#notifications]:find("2 z 3", 1, true) or notifications[#notifications]:find("2 of 3", 1, true), notifications[#notifications])
		-- A problem now tells how many cars have been moved.
		---@diagnostic disable-next-line: invisible
		task:fail(require("lua.core.Message")("shunting.directionUnknown"))
		assert(notifications[#notifications]:find("3 z 7", 1, true) or notifications[#notifications]:find("3 of 7", 1, true), notifications[#notifications])
	end)
end)

T.test("the target track held for the shunting keeps other moves off it, and released by the dispatcher, stops the shunting", function()
	setUp()
	local task = assert(start())
	local PathMode = require("lua.core.Enums.PathMode")
	local schematic = _Obj:assertGetSchematic("ST")
	local function canGo(holder) return schematic:pathfind("TX", "T1", PathMode.SHUNT, false, nil, nil, nil, holder) ~= nil end
	assert(not canGo("0:R1"), "a train keeps off it")
	assert(canGo("1:SM42-550") and canGo(nil), "the shunting itself, and a route by hand, go there")
	-- With the other way through T2 held too, nor over it.
	_Obj.trackHolds:hold("T2", require("lua.core.Enums.TrackHoldHolder").DISPATCHER, "dyspozytor", require("lua.core.Enums.TrackHoldReason").DISPATCHER)
	assert(schematic:pathfind("TX", "TA", PathMode.SHUNT, false, nil, nil, nil, nil), "by hand")
	assert(not schematic:pathfind("TX", "TA", PathMode.SHUNT, false, nil, nil, nil, "0:R1"), "nor over it")
	_Obj:releaseTrackByHand(track("T2"))
	_Obj:releaseTrackByHand(track("T1"))
	assert(task:isDone() and task.problem and not _Obj:getTrackHold("T1"))
	wait(1)
	assert(_Obj.shuntingTasks["SM42-550"] == nil)
	assert(notifications[#notifications - 1]:find("T1", 1, true), table.concat(notifications, "|"))
end)

T.test("a track held by the dispatcher by hand is not the target of a shunting, until it is released", function()
	setUp()
	_Obj:holdTrackByHand(track("T1"))
	assert(_Obj:getTrackHold("T1").holder == require("lua.core.Enums.TrackHoldHolder").DISPATCHER)
	notifications = {}
	start()
	assert(_Obj.shuntingTasks["SM42-550"] == nil and notifications[1]:find("T1", 1, true), notifications[1])
	_Obj:releaseTrackByHand(track("T1"))
	assert(not _Obj:getTrackHold("T1") and start())
	-- Held for another: not by hand.
	notifications = {}
	_Obj:holdTrackByHand(track("T1"))
	assert(notifications[1]:find("już", 1, true) or notifications[1]:find("already", 1, true), notifications[1])
	notifications = {}
	_Obj:releaseTrackByHand(track("T2"))
	assert(notifications[1]:find("nie jest", 1, true) or notifications[1]:find("not held", 1, true), notifications[1])
end)

T.test("a shunting does not start while another train than the one it is tied to has its route set to one of its tracks, or stands there", function()
	setUp()
	track("T1"):reserve(_Obj:assertGetSemaphore("S_A"))
	rawset(_Obj.setRoutes, "getTrain", function(_, semaphoreID) return semaphoreID == "S_A" and {timetable = {id = "R5"}} or nil end)
	local task, problem, held = _Obj:createShuntingTask(track("TX"), "TA", "T1", false)
	assert(not task and held and held.track == "T1" and held.route and held.hold.id == "R5", tostring(problem))
	assert(tostring(problem):find("R5", 1, true), tostring(problem))
	-- The train has come, and stands there.
	track("T1"):unreserve()
	enter("T1", {timetable = "R5"})
	task, problem, held = _Obj:createShuntingTask(track("TX"), "TA", "T1", false)
	assert(not task and held and held.track == "T1" and not held.route and held.hold.id == "R5", tostring(problem))
	-- It has gone.
	free("T1")
	assert(_Obj:createShuntingTask(track("TX"), "TA", "T1", false), "starts once the track is free")
end)

T.test("a second locomotive does not take the cars from, or bring them to, a track held for the shunting of the first one", function()
	setUp()
	assert(start())
	-- The second locomotive on T1, the target of the first one.
	enter("T1", {scenery = "ST44-1201", timetable = "ST44-1201"})
	-- The cars on TA, held for SM42-550: the second locomotive does not take them, and is told who holds them.
	local task, problem, held = _Obj:createShuntingTask(track("T1"), "TA", "TX", false)
	assert(not task and held and held.track == "TA" and held.hold.id == "SM42-550", tostring(problem))
	assert(tostring(problem):find("SM42-550", 1, true), tostring(problem))
	-- Nor brings cars there.
	task, problem, held = _Obj:createShuntingTask(track("T1"), "TX", "TA", false)
	assert(not task and held and held.track == "TA", tostring(problem))
	assert(_Obj.shuntingTasks["ST44-1201"] == nil)
end)

T.test("the moves wait for a head track held for another move if no other one will do, and hold it once planned through it", function()
	setUp()
	enter("T1", {scenery = "car3", length = 14})
	withLengths(7, {T1 = 300, TX = 74}, function()
		_Obj:startShunting(track("TX"), track("TA"), track("T1"), false, nil, {pieces = true})
		local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
		_Obj:holdTrackByHand(track("TX"))
		notifications = {}
		wait(1)
		assert(task.state == "planning" and task.trackWait and task.trackWait.track == "TX", task.state)
		wait(10 * 60)
		assert(task.state == "planning" and #notifications == 1 and notifications[1]:find("TX", 1, true), table.concat(notifications, "|"))
		_Obj:releaseTrackByHand(track("TX"))
		wait(1)
		local Reason = require("lua.core.Enums.TrackHoldReason")
		assert(task.state == "moving" and not task.trackWait and _Obj:getTrackHold("TX").reason == Reason.SHUNTING_HEAD, task.state)
		assert(_Obj:getTrackHold("TX").id == "SM42-550")
	end)
end)

-- The station with the siding TG, reached from TA only, through the switch W0: from T1 the cars are taken there only from its west end.
--   y=1:                       /T2 ═ T2 ═ T2 ═ T2 ═ T2\
--   y=2:  TA  TA*  >    W0    W1    <   T1  T1*  T1  T1   >    W2    <   TX  TX*  TX
--   y=3:                  \TW1   <   TG  TG*
--        (x=1..2)  x3   x4    x5    x6  (x=7..10)         x11   x12  x13  (x=14..16)      * = shunting target
local reversalTiles = {
	["1,2"] = {id = "track-", trackID = "TA"},
	["2,2"] = {id = "track-", trackID = "TA", shuntTarget = true},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_A", semaphoreAllowShunt = true},
	["4,2"] = {id = "switchR7", trackID = "TW1", switchID = "W0"},
	["5,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1"},
	["6,2"] = {id = "semaphore7", trackID = "TW1", semaphoreID = "S_1W", semaphoreAllowShunt = true},
	["7,2"] = {id = "track-", trackID = "T1"},
	["8,2"] = {id = "track-", trackID = "T1", shuntTarget = true},
	["9,2"] = {id = "track-", trackID = "T1"},
	["10,2"] = {id = "track-", trackID = "T1"},
	["11,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_1E", semaphoreAllowShunt = true},
	["12,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2"},
	["13,2"] = {id = "semaphore7", trackID = "TW2", semaphoreID = "S_X", semaphoreAllowShunt = true},
	["14,2"] = {id = "track-", trackID = "TX"},
	["15,2"] = {id = "track-", trackID = "TX", shuntTarget = true},
	["16,2"] = {id = "track-", trackID = "TX"},
	["6,1"] = {id = "curve6", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2"},
	["8,1"] = {id = "track-", trackID = "T2"},
	["9,1"] = {id = "track-", trackID = "T2"},
	["10,1"] = {id = "track-", trackID = "T2"},
	["11,1"] = {id = "curve7", trackID = "T2"},
	["5,3"] = {id = "curve3", trackID = "TW1"},
	["6,3"] = {id = "semaphore7", trackID = "TW1", semaphoreID = "S_G", semaphoreAllowShunt = true},
	["7,3"] = {id = "track-", trackID = "TG", shuntTarget = true},
	["8,3"] = {id = "track-", trackID = "TG"},
}

---Sets up the station of `reversalTiles` with the locomotive on TX, having come there from the west, and the car on T1, and starts the shunting
---of it to TG. Returns the task, once it has planned its moves.
---@return ShuntingTask
local function setUpReversal()
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 16, h = 3, tiles = reversalTiles})
	_MapIndex:generate(_Obj:getSchematics())
	commands, notifications, timetables = {}, {}, {}
	_Ticks = 0
	loco, car1 = {scenery = "SM42-550", timetable = "SM42-550"}, {scenery = "car1"}
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	enter("T1", car1)
	consistLength = 1
	_Obj.trainTracker.getConsist = function(self, id)
		local consist, set = {}, {}
		for i = 1, consistLength do
			local vehicle = i == 1 and loco or car1
			table.insert(consist, {vehicle = vehicle, reversed = false})
			set[vehicle] = true
		end
		self.consistCache[id] = {consist = consist, set = set, tick = _Ticks}
		return consist
	end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.startCabChange = function() return 15 end
	_Obj:startShunting(track("TX"), track("T1"), track("TG"), false)
	local task = assert(_Obj.shuntingTasks["SM42-550"], notifications[1])
	return task
end

T.test("the locomotive alone goes through a track it changes its direction on, to the cars and back home, if the moves need it", function()
	local task = setUpReversal()
	wait(1)
	-- To the west end of the cars through TA, as TG is reached only from there, and back through TA, as TG is left only towards it.
	assert(describeSteps(task) == "S_X>TA< S_A>T1< S_1W>TA< S_A>TG< S_G>TA< S_A>TX<", describeSteps(task) .. " " .. table.concat(notifications, "|"))
	local Reason = require("lua.core.Enums.TrackHoldReason")
	assert(_Obj:getTrackHold("TA") and _Obj:getTrackHold("TA").reason == Reason.SHUNTING_HEAD and _Obj:getTrackHold("TA").id == "SM42-550", "the track changed the direction on is held")
	assert(_Obj:getTrackHold("T1").reason == Reason.SHUNTING_CARS and _Obj:getTrackHold("TG").reason == Reason.SHUNTING_TARGET)
	-- Alone to TA: no coupling there.
	assert(untilRoute("S_X"), "move 1")
	assert(commands[1] == "Change_direction 0 0" and #commands == 1, table.concat(commands, ","))
	go(task.steps[1].move, "TW1")
	wait(1)
	assert(task.state == "moving" and task.step == 2, task.state)
	assert(untilRoute("S_A"), "move 2: to the cars")
	assert(commands[#commands] == "Shunt -2 3", table.concat(commands, ","))
	free("TA")
	wait(1)
	assert(_Obj:getTrackHold("TA"), "left, but the car is pulled there next")
	go(task.steps[2].move, "TW1")
	wait(1)
	assert(task.state == "coupling", task.state)
	consistLength = 2
	wait(12)
	assert(untilRoute("S_1W"), "move 3: pulling the car to TA")
	free("T1")
	go(task.steps[3].move, "TW1")
	wait(1)
	assert(not _Obj:getTrackHold("T1") and _Obj:getTrackHold("TA"), "the car has left its track; TA is needed to go back")
	assert(untilRoute("S_A"), "move 4: pushing the car to TG")
	free("TA")
	go(task.steps[4].move, "TW1")
	wait(1)
	assert(task.state == "uncoupling", task.state)
	wait(10)
	assert(commands[#commands] == "Shunt 0 0", table.concat(commands, ","))
	consistLength = 1
	wait(12)
	assert(untilRoute("S_G"), "move 5: alone to TA")
	go(task.steps[5].move, "TW1")
	wait(1)
	assert(task.state == "moving" and task.step == 6 and _Obj:getTrackHold("TA"), task.state)
	assert(untilRoute("S_A"), "move 6: home")
	assert(_Obj:getTrackHold("TA"), "TA is left only now")
	-- Released once left, not only at the end.
	free("TA")
	wait(1)
	assert(not _Obj:getTrackHold("TA") and _Obj:getTrackHold("TG") and not task:isDone(), "left")
	go(task.steps[6].move, "TW2")
	wait(1)
	assert(_Obj.shuntingTasks["SM42-550"] == nil and task.succeeded, "done")
	assert(not _Obj:getTrackHold("TA") and not _Obj:getTrackHold("TG"), "all released")
end)

T.test("no track to change the direction on is gone through if the moves can be done without it, and one held for another move is waited for", function()
	setUp()
	local task = assert(start())
	wait(1)
	assert(describeSteps(task) == "S_X>TA< S_A>T1< S_1E>TX" and task.fetchVia == nil and task.backVia == nil, describeSteps(task))
	task = setUpReversal()
	_Obj:holdTrackByHand(track("TA"))
	wait(1)
	assert(task.state == "planning" and task.trackWait and task.trackWait.track == "TA", task.state)
	_Obj:releaseTrackByHand(track("TA"))
	wait(1)
	assert(task.state == "moving" and task.fetchVia == "TA" and task.backVia == "TA", task.state)
end)

T.test("the next piece of the cars is fetched through a track the locomotive changes its direction on, if it cannot go back to them straight", function()
	local task = setUpReversal()
	wait(1)
	-- As if the first piece had been brought to TG: from there, the west end of the cars is reached only through TA.
	free("TX")
	enter("TW1", loco)
	enter("TG", loco)
	free("TW1")
	_Obj.trainTracker:setHead("SM42-550", track("TG"), "TW1")
	task.piece, task.state, task.planningSince = 2, "planning", _Ticks
	wait(1)
	assert(task.state == "moving", task.state .. " " .. table.concat(notifications, "|"))
	assert(describeSteps(task) == "S_G>TA< S_A>T1< S_1W>TA< S_A>TG< S_G>TA< S_A>TX<", describeSteps(task))
	assert(task.fetchVia == "TA" and _Obj:getTrackHold("TA").id == "SM42-550")
end)

T.finish()
