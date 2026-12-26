-- A train shunts with its own locomotive at its stop, as its timetable tells (`TrainShunting`, `OwnShuntingTask`): dropping cars on another track,
-- or picking them up, with the locomotive at the front of the train again at the end.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
_CurrentTime = Time.hm(10, 11)

local commands, notifications = {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, string.format("%s %s %s", values.str, values.num1, values.num2)) end,
	-- The locomotive has a drive, the cars have none.
	vehicleGetData = function(_, vehicle) return vehicle.length, vehicle.engine end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle.name end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text, color) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local TrainShunting = require("lua.Shunting.TrainShunting")
_MapIndex = require("lua.core.MapIndex")()

-- The station of `test_run_around.lua`: the platform track T1 between the switches W1 and W2, the track T2 next to it, and the stubs TA
-- and TX behind the switches. TA is reached from T1 and T2 only through W1, TX only through W2.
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

-- Only the locomotive has a driver, and so the name of the train.
local loco, car1, car2, car3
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
-- The vehicles coupled to the locomotive, as the simulator tells them by the couplers, the locomotive first.
local consist = {}
local timetable

---Creates the station with the train TME1 standing on T1, having arrived from the west at 10:11: the locomotive is at its east end,
---with two cars behind it. Its timetable has the given shunting at the station, where it stops for 20 minutes.
---@param shunting table? The actions, if any.
---@param stationTiles table? The tiles of another station, with the same tracks T1 and TW1.
local function setUp(shunting, stationTiles)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = stationTiles and 17 or 15, h = stationTiles and 3 or 2, tiles = stationTiles or tiles})
	_MapIndex:generate(_Obj:getSchematics())
	timetable = _Obj:addTimetable("TME1", {category = "TME", stations = {
		{name = "Start", stopTime = 1},
		{name = "Station", travelTime = 10, stopTime = 20, shunting = shunting},
		{name = "Start", travelTime = 10},
	}}, "10:00") --[[@as ServerTimetable]]
	commands, notifications = {}, {}
	_Ticks = 0
	_CurrentTime = Time.hm(10, 11)
	loco = {name = "loco", timetable = "TME1", length = 20, engine = "ElectricSeriesMotor"}
	car1, car2, car3 = {name = "car1", length = 25, engine = "None"}, {name = "car2", length = 25, engine = "None"}, {name = "car3", length = 25, engine = "None"}
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	enter("T1", car2)
	timetable.currentStation = 2
	timetable.stations[2].arrivalAct = _CurrentTime
	consist = {loco, car1, car2}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getConsist = function(self, id)
		local list, set = {}, {}
		for i, vehicle in ipairs(consist) do
			list[i] = {vehicle = vehicle, reversed = false}
			set[vehicle] = true
		end
		self.consistCache[id] = {consist = list, set = set, tick = _Ticks}
		return list
	end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.startCabChange = function() return 15 end
	_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 = T.trainOver({}) -- the plan made for the train arriving
end

---Waits the given number of seconds, updating the shunting of the trains every second.
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_Obj:updateTrainShuntings()
	end
end

---Waits until the route from the given semaphore is set, at most 120 seconds.
local function untilRoute(semaphoreID)
	for _ = 1, 120 do
		if _Obj:assertGetSemaphore(semaphoreID).speed == Speed.MS2 then
			return true
		end
		wait(1)
	end
	return false
end

---Waits until the given command has been sent, at most 120 seconds.
local function untilCommand(command)
	for _ = 1, 120 do
		for i, sent in ipairs(commands) do
			if sent == command then
				return true
			end
		end
		wait(1)
	end
	return false
end

---Makes the locomotive go over the tracks of the route of the given move and stop on its target track, its front coming from the given track.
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
	_Obj.trainTracker:setHead("TME1", track(move.target), from)
end

---Describes the steps of the given task, e.g. `S_X>TA< S_A>T1<`: the semaphore, the target and `<` for a direction change before.
local function describeSteps(task)
	local texts = {}
	for i, step in ipairs(task.steps) do
		texts[i] = string.format("%s>%s%s", step.move.start, step.move.target, step.changeDirection and "<" or "")
	end
	return table.concat(texts, " ")
end

---Returns who the given track is held for and why, e.g. `"1:TME1 0"`, or `"-"`.
local function holdOf(trackID)
	local hold = _Obj:getTrackHold(trackID)
	return hold and string.format("%s:%s %s", hold.holder, hold.id, hold.reason) or "-"
end

T.test("the shunting starts once the train has stood at its stop for a while, and the train does not leave until it has been done", function()
	setUp({{drop = 1, to = "TA"}})
	assert(_Obj:holdsForTrainShunting(timetable), "held from the arrival")
	wait(30)
	assert(#commands == 0 and _Obj:getTrainShunting("TME1") == nil, "not yet: " .. table.concat(commands, ","))
	_CurrentTime = Time.hms(10, 12, 30)
	wait(1)
	local shunting = assert(_Obj:getTrainShunting("TME1"), "started 90 s after the arrival")
	wait(1)
	local task = assert(shunting.task)
	-- The cars are pulled out to TX, pushed to TA, and the locomotive goes back to the front of the train through TX: straight from TA,
	-- it would come to the rear end.
	assert(describeSteps(task) == "S_1E>TX< S_X>TA< S_A>TX< S_X>T1<", describeSteps(task))
	wait(1)
	-- Told to shunt while standing at the W4 of the station, the driver no longer looks at it (MaSzyna `shuntAtStop`): no timetable is given.
	assert(#commands == 1 and commands[1] == "Shunt 1 0", "the locomotive is uncoupled with the car nearest to it: " .. table.concat(commands, ","))
	assert(holdOf("TA"):find("TME1", 1, true) and holdOf("T1"):find("TME1", 1, true), holdOf("TA") .. ", " .. holdOf("T1"))
	local status = nil
	_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 = nil
	local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
	local train = DispatcherTrain(_Obj:assertGetSchematic("ST"), timetable)
	train:dispatch()
	status = train.status and train.status.reason
	assert(status == TrainWaitReason.TRAIN_SHUNTING, tostring(status))
end)

T.test("the locomotive drops the cars nearest to it, goes back to the front of the train and couples to it as a train", function()
	setUp({{drop = 1, to = "TA"}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local task = assert(_Obj:getTrainShunting("TME1")).task
	assert(task and untilCommand("Shunt 1 0"))
	-- Cut off with one car.
	consist = {loco, car1}
	assert(untilCommand("ShuntVelocity 0 0"))
	wait(11)
	-- It faces the way out: no direction change before pulling the car out.
	assert(task.step == 1 and not task.steps[1].changeDirection, describeSteps(task))
	assert(untilRoute("S_1E"), "move 1")
	go(task.steps[1].move, "TW2")
	assert(untilRoute("S_X"), "move 2: pushing the car to TA")
	free("TX")
	go(task.steps[2].move, "TW1")
	enter("TA", car1)
	assert(untilCommand("Shunt 0 0"), "uncoupled from the car on TA")
	consist = {loco}
	assert(untilRoute("S_A"), "move 3: to TX, to change the direction there")
	go(task.steps[3].move, "TW1")
	commands = {}
	assert(untilRoute("S_X"), "move 4: to the front of the train")
	assert(commands[#commands] == "Shunt -3 -3", "coupling to the train, then driving as a train: " .. table.concat(commands, ","))
	free("TX")
	go(task.steps[4].move, "TW2")
	consist = {loco, car2}
	wait(20)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(notifications[#notifications]:find("odjechać", 1, true) or notifications[#notifications]:find("may leave", 1, true), notifications[#notifications])
	assert(_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 == nil, "the train gets a new plan")
	assert(holdOf("TA") == "-" and holdOf("T1") == "-" and holdOf("TX") == "-", holdOf("TA") .. ", " .. holdOf("T1") .. ", " .. holdOf("TX"))
end)

T.test("the locomotive picks the cars up and brings them to the front of the train, between it and the rest", function()
	setUp({{pickup = "TA"}})
	enter("TA", car3)
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local task = assert(_Obj:getTrainShunting("TME1")).task
	assert(task, notifications[#notifications])
	-- Only the way it faces, as its cars stand behind it: to TX, changing the direction there to the cars on TA, with them back to TX,
	-- and pushing them to the front of the train.
	assert(describeSteps(task) == "S_1E>TX S_X>TA< S_A>TX< S_X>T1<", describeSteps(task))
	wait(1)
	assert(commands[1] == "Shunt 0 0", "the locomotive is uncoupled from its train: " .. table.concat(commands, ","))
	consist = {loco}
	assert(untilRoute("S_1E"), "move 1: to TX")
	go(task.steps[1].move, "TW2")
	assert(untilRoute("S_X"), "move 2: to the cars")
	assert(commands[#commands] == "Shunt -2 3", table.concat(commands, ","))
	go(task.steps[2].move, "TW1")
	consist = {loco, car3}
	assert(untilRoute("S_A"), "move 3: with the cars to TX")
	free("TA")
	go(task.steps[3].move, "TW2")
	commands = {}
	assert(untilRoute("S_X"), "move 4: pushing the cars to the train")
	-- Coupling and going on: the whole train is pushed on into its track, as the cars and the locomotive stand out of it.
	assert(commands[#commands] == "Shunt -1 3", table.concat(commands, ","))
	free("TX")
	go(task.steps[4].move, "TW2")
	consist = {loco, car3, car1, car2}
	commands = {}
	wait(20)
	assert(_Obj.trainShuntings.TME1 ~= nil and commands[1] == "Change_direction 0 0" and #commands == 1, "turned once it stands: " .. table.concat(commands, ","))
	wait(20)
	assert(commands[2] == "Shunt -3 0", "waits as a train: " .. table.concat(commands, ","))
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
end)

T.test("an electric locomotive does not go onto a track without the overhead line, e.g. to change its direction there, but a diesel one does", function()
	-- TX, the only track to change the direction on, has no overhead line.
	local saved = {}
	for i, key in ipairs({"13,2", "14,2", "15,2"}) do
		saved[key] = tiles[key]
		local tile = {}
		for k, v in pairs(tiles[key]) do
			tile[k] = v
		end
		tile.electrified = false
		tiles[key] = tile
	end
	setUp({{pickup = "TA"}})
	enter("TA", car3)
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(assert(_Obj:getTrainShunting("TME1")).task == nil and #commands == 0, "no way for the electric locomotive")
	assert(notifications[#notifications]:find("no way", 1, true), tostring(notifications[#notifications]))
	setUp({{pickup = "TA"}})
	loco.engine = "DieselEngine"
	enter("TA", car3)
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local task = assert(_Obj:getTrainShunting("TME1")).task
	assert(task and describeSteps(task) == "S_1E>TX S_X>TA< S_A>TX< S_X>T1<", tostring(task and describeSteps(task)))
	for key, tile in pairs(saved) do
		tiles[key] = tile
	end
end)

T.test("an action which cannot be planned is tried again every 30 s, the dispatcher told once, and the dispatcher can skip the shunting", function()
	-- TX is reached only through W2: pulling the car out there, there is no head track to push it back from to TX.
	setUp({{drop = 1, to = "TX"}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local shunting = assert(_Obj.trainShuntings.TME1)
	assert(shunting.state == "retry" and #commands == 0, "nothing sent: " .. shunting.state .. ": " .. table.concat(commands, ","))
	local told = #notifications
	assert(notifications[told]:find("mpx", 1, true), notifications[told])
	wait(70)
	assert(#notifications == told, "told only once: " .. notifications[#notifications])
	assert(_Obj:holdsForTrainShunting(timetable))
	_Obj:skipTrainShunting(track("T1"))
	wait(1)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "skipped")
	assert(_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 == nil, "a new plan: the action has started")
end)

T.test("an action whose tracks are wrong is tried again without the driver being told anything, so that the train is left as it is", function()
	-- The track the train stands on, as in session 2026-12-14 00-14 (TME119503 at Rembertów).
	setUp({{drop = 50, to = "T1"}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local shunting = assert(_Obj.trainShuntings.TME1)
	assert(shunting.state == "retry" and #commands == 0, "nothing given: " .. shunting.state .. ": " .. table.concat(commands, ","))
	assert(notifications[#notifications]:find("mpx", 1, true), notifications[#notifications])
	assert(notifications[#notifications]:find("leave", 1, true), "the action leaving them is told: " .. notifications[#notifications])
	assert(not shunting.started)
end)

T.test("the locomotive leaves the last cars of the train on its track, keeping the ones nearest to it, and the train goes on without them", function()
	setUp({{leave = 1}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(#commands == 1 and commands[1] == "Shunt 1 0", "the car nearest to the locomotive kept: " .. table.concat(commands, ","))
	assert(holdOf("T1") == "-", "no track held")
	wait(5)
	assert(_Obj:holdsForTrainShunting(timetable), "not uncoupled yet")
	consist = {loco, car1}
	local logged, write = {}, _Log.write
	---@diagnostic disable-next-line: duplicate-set-field
	_Log.write = function(text) table.insert(logged, text) end
	wait(1)
	_Log.write = write
	assert(commands[#commands] == "ShuntVelocity 0 0", table.concat(commands, ","))
	assert(table.concat(logged, "\n"):find("1 cars left, the locomotive keeps 1 cars", 1, true), table.concat(logged, "\n"))
	wait(10)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 == nil, "the train gets a new plan")
	-- All of them, the locomotive going on alone.
	setUp({{leave = true}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(commands[1] == "Shunt 0 0", table.concat(commands, ","))
	-- More than the train has: all of them too.
	setUp({{leave = 5}})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(commands[1] == "Shunt 0 0", table.concat(commands, ","))
	-- Not uncoupled in time: stopped halfway, the dispatcher finishes it.
	wait(300)
	assert(_Obj.trainShuntings.TME1.state == "stuck", _Obj.trainShuntings.TME1.state)
	assert(notifications[#notifications]:find("(mpx)", 1, true), notifications[#notifications])
end)

T.test("the train shunts on the track it stands on, not the one it has arrived on, once it has gone on to another one", function()
	-- Arrived on T1 (its front has entered a track of the station), gone on to T2, e.g. through a route set ahead to its planned track.
	setUp({{leave = true}})
	wait(1)
	assert(_Obj.trainShuntings.TME1.trackID == "T1", "the track it has arrived on, at first")
	for i, vehicle in ipairs({loco, car1, car2}) do
		enter("T2", vehicle)
	end
	free("T1")
	_Obj.trainTracker:setHead("TME1", track("T2"), "TW1")
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(_Obj.trainShuntings.TME1.trackID == "T2", tostring(_Obj.trainShuntings.TME1.trackID))
	assert(commands[1] == "Shunt 0 0", table.concat(commands, ","))
end)

T.test("a train without shunting at its stop, or not standing there, does not wait for it", function()
	setUp(nil)
	assert(not _Obj:holdsForTrainShunting(timetable))
	setUp({{pickup = "TA"}})
	timetable.stations[2].arrivalAct = nil
	assert(not _Obj:holdsForTrainShunting(timetable), "not arrived yet")
	wait(200)
	assert(_Obj.trainShuntings.TME1 == nil)
end)

---Makes the circulations of TME1 split it at the station on its way: its locomotive (L1) goes on with the group of car1 (G1), and the group of car2 (G2)
---is left there for the timetable TME2, starting from track 1 of the station, or from the given track.
local function setSplit(track)
	_Obj.circulations:setData({
		timetables = {
			TME1 = timetable.data,
			TME2 = {start = "11:00", category = "TME", stations = {{name = "Station", track = track or "1"}, {name = "Start", travelTime = 10}}},
		},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G1", part = "cars", vehicles = {"car1"}, start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G2", part = "cars", vehicles = {"car2"}, start = {track = "TA"}, timetables = {"TME1", "TME2"}},
		},
	})
end

T.test("a train leaving a group of its cars on its way keeps the groups going on, and the group left waits there for its next timetable", function()
	setUp(nil)
	setSplit()
	assert(_Obj:holdsForTrainShunting(timetable), "the train does not leave before it has been split")
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(table.concat(commands, ",") == "Shunt 1 0", table.concat(commands, ","))
	assert(notifications[1]:find("the locomotive keeps the groups going on (car1), the others wait for TME2", 1, true), notifications[1])
	consist = {loco, car1}
	wait(11)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(_Obj.circulations:getWaitingCars("TME2") == "T1", "car2 waits for TME2")
	assert(notifications[#notifications - 1] == "Splitting TME1 on T1: split: the other cars wait on T1 for the locomotive of TME2", notifications[#notifications - 1])
	-- The next timetable starting from another track than the train stops at: not left there.
	setUp(nil)
	timetable.data.stations[2].track = "1"
	setSplit("2")
	assert(not _Obj:holdsForTrainShunting(timetable))
end)

T.test("a train takes the group of cars waiting for it at a station on its way, where the timetable of the group before ends, once it waits there", function()
	setUp(nil)
	-- G3 comes to the station by P1, and waits on TA for TME1, which takes it there.
	_Obj.circulations:setData({
		timetables = {
			TME1 = timetable.data,
			P1 = {start = "09:30", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "A"}}},
		},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "LP", part = "locomotive", start = {track = "TX"}, timetables = {"P1"}},
			{id = "G3", part = "cars", start = {track = "TX"}, timetables = {"P1", "TME1"}},
		},
	})
	assert(_Obj.circulations:getJoin("TME1", 2) == "Station" and _Obj.circulations:getJoin("TME1", 1) == nil)
	assert(_Obj.circulations:hasCars("TME1"), "G1 from the start")
	assert(_Obj:holdsForTrainShunting(timetable), "the train does not leave without the group")
	-- Not there yet: tried again, told once.
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(#commands == 0 and notifications[#notifications]:find("the cars for TME1 do not wait at Station yet", 1, true), tostring(notifications[#notifications]))
	local told = #notifications
	wait(31)
	assert(#notifications == told and #commands == 0)
	-- Left on TA by P1, still standing there.
	---@type any
	local p1 = {name = "p1", timetable = "P1", length = 20, engine = "ElectricSeriesMotor"}
	enter("TA", car3)
	enter("TA", p1)
	_Obj.circulations:setCarsWaiting("TME1", "TA", "timetable P1")
	wait(31)
	assert(#commands == 0 and assert(_Obj:getTrainShunting("TME1")).task == nil, "not while P1 still stands with the cars")
	track("TA"):removeVehicle(p1)
	wait(31)
	local task = assert(_Obj:getTrainShunting("TME1")).task
	assert(task and describeSteps(task) == "S_1E>TX S_X>TA< S_A>TX< S_X>T1<", tostring(task and describeSteps(task)))
	wait(1)
	assert(commands[1] == "Shunt 0 0", table.concat(commands, ","))
	consist = {loco}
	assert(untilRoute("S_1E"), "move 1: to TX")
	go(task.steps[1].move, "TW2")
	assert(untilRoute("S_X"), "move 2: to the cars")
	go(task.steps[2].move, "TW1")
	consist = {loco, car3}
	assert(untilRoute("S_A"), "move 3: with the cars to TX")
	free("TA")
	go(task.steps[3].move, "TW2")
	assert(untilRoute("S_X"), "move 4: pushing the cars to the train")
	free("TX")
	go(task.steps[4].move, "TW2")
	consist = {loco, car3, car1, car2}
	wait(40)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(_Obj.circulations:getWaitingCars("TME1", "Station") == nil, "taken")
	local texts = table.concat(notifications, "|")
	assert(texts:find("Taking the cars for TME1 on TA: done", 1, true), texts)
end)

T.test("a train takes the groups of cars from two trains waiting for it at one station one after another, each from its own track", function()
	setUp(nil)
	-- G3 comes by P1 and G2 by P2, both ending with TME1: taken in the order of the file.
	local p = {start = "09:30", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "A"}}}
	_Obj.circulations:setData({
		timetables = {TME1 = timetable.data, P1 = p, P2 = p},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G3", part = "cars", start = {track = "TX"}, timetables = {"P1", "TME1"}},
			{id = "G2", part = "cars", start = {track = "TX"}, timetables = {"P2", "TME1"}},
			{id = "LP1", part = "locomotive", start = {track = "TX"}, timetables = {"P1"}},
			{id = "LP2", part = "locomotive", start = {track = "TX"}, timetables = {"P2"}},
		},
	})
	local TrainShunting = require("lua.Shunting.TrainShunting")
	local actions = assert(TrainShunting.getActions(timetable, 2))
	assert(#actions == 2 and actions[1].join.origin == "timetable P1" and actions[2].join.origin == "timetable P2")
	-- The cars of P2 wait already, but the ones of P1 are taken first.
	enter("TX", car3)
	_Obj.circulations:setCarsWaiting("TME1", "TX", "timetable P2")
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(#commands == 0 and notifications[#notifications]:find("the cars for TME1 do not wait at Station yet", 1, true), tostring(notifications[#notifications]))
	---@type any
	local car4 = {name = "car4", length = 25, engine = "None"}
	enter("TA", car4)
	_Obj.circulations:setCarsWaiting("TME1", "TA", "timetable P1")
	wait(31)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	assert(shunting.action == 1 and shunting.actions[1].pickup == "TA", "the cars of P1 on TA first: " .. tostring(shunting.actions[1].pickup))
	-- Once they have been taken (no way here, with TX taken by the other cars), the ones of P2 on TX.
	assert(shunting.task == nil, "the task has stopped")
	shunting.task = {update = function() end, isDone = function() return true end, releaseHolds = function() end, succeeded = true}
	shunting.state = "running"
	shunting:update()
	assert(shunting.action == 2 and shunting.actions[2].pickup == "TX", tostring(shunting.actions[2].pickup))
	assert(_Obj.circulations:getWaitingCars("TME1", "Station", "timetable P1") == nil and _Obj.circulations:getWaitingCars("TME1", "Station", "timetable P2") == "TX")
end)

T.test("a train does not wait for a group of cars which a shunting locomotive has brought to it already", function()
	setUp(nil)
	_Obj.circulations:setData({
		timetables = {TME1 = timetable.data, P1 = {start = "09:30", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "A"}}}},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G1", part = "cars", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "G3", part = "cars", start = {track = "TX"}, vehicles = {"car3"}, timetables = {"P1", "TME1"}},
		},
	})
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(_Obj:holdsForTrainShunting(timetable) and _Obj.trainShuntings.TME1, "they have not come yet")
	consist = {loco, car1, car2, car3}
	wait(31)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable) and #commands == 0, "nothing to do")
end)

T.test("a locomotive without cars takes the group waiting for it on its way by going to it, and the train goes on from the track of the group", function()
	setUp(nil)
	track("T1"):removeVehicle(car1)
	track("T1"):removeVehicle(car2)
	consist = {loco}
	_Obj.circulations:setData({
		timetables = {
			TME1 = timetable.data,
			P1 = {start = "09:30", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "A"}}},
		},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "LP", part = "locomotive", start = {track = "TX"}, timetables = {"P1"}},
			{id = "G3", part = "cars", start = {track = "TX"}, timetables = {"P1", "TME1"}},
		},
	})
	assert(not _Obj.circulations:hasCars("TME1") and _Obj:holdsForTrainShunting(timetable), "alone until it takes the group")
	enter("TA", car3)
	_Obj.circulations:setCarsWaiting("TME1", "TA", "timetable P1")
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	-- Straight to the cars, behind it: nothing to uncouple, and nothing to bring back.
	assert(describeSteps(task) == "S_1W>TA<", describeSteps(task))
	assert(untilRoute("S_1W"), "the move to the cars")
	local commandText = table.concat(commands, ",")
	assert(not commandText:find("Shunt 0 0", 1, true) and commandText:find("Shunt -3 ", 1, true), commandText)
	go(task.steps[1].move, "TW1")
	free("T1")
	consist = {loco, car3}
	wait(20)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(_Obj.circulations:getWaitingCars("TME1", "Station") == nil, "taken")
	local texts = table.concat(notifications, "|")
	assert(texts:find("Taking the cars for TME1 on TA: done", 1, true), texts)
end)

T.test("a locomotive without cars taking two groups takes the second one first, and brings it to the first one, not going to that one twice", function()
	-- TX is a track of the station too, where the locomotive stands, facing its end.
	local saved = tiles["14,2"]
	tiles["14,2"] = {id = "track-", trackID = "TX", shuntTarget = true, stationName = "Station", stationTrack = "X"}
	setUp(nil)
	tiles["14,2"] = saved
	track("T1"):removeVehicle(car1)
	track("T1"):removeVehicle(car2)
	track("T1"):removeVehicle(loco)
	free("T1")
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	_Obj.trainTracker:setHead("TME1", track("TX"), "TW2")
	consist = {loco}
	local p = {start = "09:30", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "A"}}}
	_Obj.circulations:setData({
		timetables = {TME1 = timetable.data, P1 = p, P2 = p},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"TME1"}},
			{id = "GA", part = "cars", start = {track = "TX"}, timetables = {"P1", "TME1"}},
			{id = "GB", part = "cars", start = {track = "TX"}, timetables = {"P2", "TME1"}},
			{id = "LP1", part = "locomotive", start = {track = "TX"}, timetables = {"P1"}},
			{id = "LP2", part = "locomotive", start = {track = "TX"}, timetables = {"P2"}},
		},
	})
	-- GA on TA is taken first, to be at the end; GB on T1 then, between the locomotive and GA. The train leaves TA through TW1.
	enter("TA", car3)
	enter("T1", car1)
	enter("T1", car2)
	_Obj.circulations:setCarsWaiting("TME1", "TA", "timetable P1")
	_Obj.circulations:setCarsWaiting("TME1", "T1", "timetable P2")
	-- Not known from the map of the test: given.
	local TrainShunting = require("lua.Shunting.TrainShunting") --[[@as table]]
	local findLeavingEnd = rawget(TrainShunting, "findLeavingEnd")
	rawset(TrainShunting, "findLeavingEnd", function(_, _, trackID) return trackID == "TA" and "TW1" or nil end)
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	local task = assert(shunting.task, notifications[#notifications])
	assert(shunting.actions[1].pickup == "T1" and shunting.actions[1].onto == "TA", tostring(shunting.actions[1].pickup))
	assert(notifications[#notifications]:find("taking the cars waiting for TME1 on T1, and bringing them to the ones on TA", 1, true), notifications[#notifications])
	-- To GB, and with it to GA: nothing to uncouple.
	assert(describeSteps(task) == "S_X>T1< S_1W>TA", describeSteps(task))
	assert(untilRoute("S_X"), "move 1: to GB")
	assert(not table.concat(commands, ","):find("Shunt 0 0", 1, true), table.concat(commands, ","))
	go(task.steps[1].move, "TW2")
	consist = {loco, car2, car1}
	commands = {}
	assert(untilRoute("S_1W"), "move 2: with GB to GA")
	assert(commands[#commands] == "Shunt -1 3", table.concat(commands, ","))
	free("TX")
	go(task.steps[2].move, "TW1")
	consist = {loco, car2, car1, car3}
	commands = {}
	wait(40)
	assert(commands[1] == "Change_direction 0 0" and commands[2] == "Shunt -3 0", table.concat(commands, ","))
	rawset(TrainShunting, "findLeavingEnd", findLeavingEnd)
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "done")
	assert(_Obj.circulations.waitingCars.TME1 == nil, "both taken")
	local texts = table.concat(notifications, "|")
	assert(texts:find("Taking the cars for TME1 on TA: done", 1, true) and texts:find("Taking the cars for TME1 on T1: done", 1, true), texts)
end)

---Returns the tiles of a station with the track T3 next to T1 from the other side, and, if told so, T2 around both of them.
---   y=1:                 /T2 ═ T2 ═ T2 ═ T2 ═ T2 ═ T2 ═ T2\
---   y=2:  TA  TA*  >    W1   W3   <   T1  T1*  T1  T1   >   W4   W2   <   TX  TX*  TX
---   y=3:                       \  <   T3*  T3   >   /
---        (x=1..2)  x3   x4   x5   x6  (x=7..10)        x11  x12  x13  x14  (x=15..17)
local function tilesWithT3(withT2)
	local result = {
		["1,2"] = {id = "track-", trackID = "TA"},
		["2,2"] = {id = "track-", trackID = "TA", shuntTarget = true},
		["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_A", semaphoreAllowShunt = true},
		["4,2"] = {id = withT2 and "switchL7" or "track-", trackID = "TW1", switchID = withT2 and "W1" or nil},
		["5,2"] = {id = "switchR7", trackID = "TW1", switchID = "W3"},
		["6,2"] = {id = "semaphore7", trackID = "TW1", semaphoreID = "S_1W", semaphoreAllowShunt = true},
		["7,2"] = {id = "track-", trackID = "T1"},
		["8,2"] = {id = "track-", trackID = "T1", shuntTarget = true, stationName = "Station", stationTrack = "1"},
		["9,2"] = {id = "track-", trackID = "T1"},
		["10,2"] = {id = "track-", trackID = "T1"},
		["11,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_1E", semaphoreAllowShunt = true},
		["12,2"] = {id = "switchL3", trackID = "TW2", switchID = "W4"},
		["13,2"] = {id = withT2 and "switchR3" or "track-", trackID = "TW2", switchID = withT2 and "W2" or nil},
		["14,2"] = {id = "semaphore7", trackID = "TW2", semaphoreID = "S_X", semaphoreAllowShunt = true},
		["15,2"] = {id = "track-", trackID = "TX"},
		["16,2"] = {id = "track-", trackID = "TX", shuntTarget = true},
		["17,2"] = {id = "track-", trackID = "TX"},
		["6,3"] = {id = "curve3", trackID = "TW1"},
		["7,3"] = {id = "semaphore7", trackID = "TW1", semaphoreID = "S_3W", semaphoreAllowShunt = true},
		["8,3"] = {id = "track-", trackID = "T3", shuntTarget = true, stationName = "Station", stationTrack = "3"},
		["9,3"] = {id = "track-", trackID = "T3"},
		["10,3"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_3E", semaphoreAllowShunt = true},
		["11,3"] = {id = "curve2", trackID = "TW2"},
	}
	for x = 5, withT2 and 12 or 0 do
		result[x .. ",1"] = {id = x == 5 and "curve6" or x == 12 and "curve7" or "track-", trackID = "T2"}
	end
	return result
end

---Creates such a station with TME1 on T1, going on through the given end of its tracks, and car3 waiting for it on T3, left there by P1:
---the group of car3 is put at the given end of the train.
---@param stationTiles table? The tiles of the station, if changed.
local function setUpPlace(withT2, place, leavingEnd, stationTiles)
	setUp(nil, stationTiles or tilesWithT3(withT2))
	enter("T3", car3)
	-- The front of the train is where it goes on, the locomotive at the east end.
	_Obj.trainTracker:setHead("TME1", track("T1"), "TW1")
	local TrainShunting = require("lua.Shunting.TrainShunting") --[[@as table]]
	local getActions, findLeavingEnd = rawget(TrainShunting, "getActions"), rawget(TrainShunting, "findLeavingEnd")
	rawset(TrainShunting, "getActions", function() return {{join = {train = "TME1", station = "Station", origin = "timetable P1"}, place = place}} end)
	rawset(TrainShunting, "findLeavingEnd", function() return leavingEnd end)
	_Obj.circulations:setCarsWaiting("TME1", "T3", "timetable P1")
	_CurrentTime = Time.hms(10, 12, 30)
	return function()
		rawset(TrainShunting, "getActions", getActions)
		rawset(TrainShunting, "findLeavingEnd", findLeavingEnd)
	end
end

T.test("a group leaving the train first is put at its rear: the locomotive goes around the train to it, and can be run around it back then", function()
	local restore = setUpPlace(true, "rear", "TW2")
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	-- To the west end through TX and T2, to the cars, out with them to TA, and pushing them to the west end of the train.
	assert(describeSteps(task) == "S_1E>TX S_X>TA< S_A>T3< S_3W>TA< S_A>T1<", describeSteps(task))
	assert(table.concat(notifications, "|"):find("the cars from T3 go to the end of the train on T1 away from the locomotive", 1, true), notifications[#notifications])
	assert(holdOf("TX"):find("TME1", 1, true) and holdOf("TA"):find("TME1", 1, true) and holdOf("T3"):find("TME1", 1, true), holdOf("TX") .. ", " .. holdOf("TA"))
	wait(1)
	assert(commands[1] == "Shunt 0 0" and #commands == 1, table.concat(commands, ","))
	consist = {loco}
	assert(untilRoute("S_1E"), "move 1: to TX")
	go(task.steps[1].move, "TW2")
	assert(untilRoute("S_X"), "move 2: around the train to TA")
	go(task.steps[2].move, "TW1")
	free("TX")
	assert(untilRoute("S_A"), "move 3: to the cars")
	assert(commands[#commands] == "Shunt -2 3", table.concat(commands, ","))
	assert(holdOf("TX") == "-", "left: " .. holdOf("TX"))
	assert(task.steps[3].move.coupling and not task.steps[2].move.coupling, "told to couple on this move only")
	go(task.steps[3].move, "TW1")
	free("TA")
	consist = {loco, car3}
	assert(untilRoute("S_3W"), "move 4: with the cars to TA")
	go(task.steps[4].move, "TW1")
	free("T3")
	commands = {}
	assert(untilRoute("S_A"), "move 5: pushing the cars to the rear end of the train")
	assert(commands[#commands] == "Shunt -1 3", table.concat(commands, ","))
	go(task.steps[5].move, "TW1")
	free("TA")
	consist = {loco, car3, car2, car1}
	commands = {}
	wait(40)
	assert(commands[1] == "Change_direction 0 0" and commands[2] == "Shunt -3 0", table.concat(commands, ","))
	assert(_Obj.trainShuntings.TME1 == nil and _Obj.circulations:getWaitingCars("TME1", "Station") == nil, "done, and taken")
	assert(_Obj:assertGetSchematic("ST").dispatcher.trains.TME1 == nil, "the train gets a new plan")
	-- The locomotive faces the west end now: it can be run around the train to the east end, which its dispatcher does.
	_Obj.trainTracker:setHead("TME1", track("T1"), "TW2")
	assert(_Obj:startRunAround(track("T1")), notifications[#notifications])
	local texts = {}
	for i, move in ipairs(_Obj:getRunAround("TME1").moves) do
		texts[i] = move.start .. ">" .. move.target
	end
	assert(table.concat(texts, " ") == "S_1W>TA S_A>TX S_X>T1", table.concat(texts, " "))
	restore()
end)

T.test("a locomotive stopped by the W4 of its next stop on its way through a platform track is told to go on shunting, but not on its way to cars", function()
	-- As in session 2026-12-23 18-33 (TME109508 at Mińsk Mazowiecki): uncoupled on a track without a W4, and stopped by the one of track 2.
	local stationTiles = tilesWithT3(true)
	stationTiles["8,1"] = {id = "track-", trackID = "T2", stationName = "Station", stationTrack = "2"}
	local restore = setUpPlace(true, "rear", "TW2", stationTiles)
	local standing = true
	rawset(_API, "canReadVelocity", function() return true end)
	rawset(_API, "vehicleIsStanding", function() return standing end)
	wait(20)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	consist = {loco}
	assert(untilRoute("S_1E"), "move 1: to TX")
	go(task.steps[1].move, "TW2")
	assert(untilRoute("S_X"), "move 2: around the train to TA")
	commands = {}
	wait(30)
	assert(#commands == 0, "it has not set off yet: " .. table.concat(commands, ","))
	-- Onto T2, still moving, then standing there.
	standing = false
	enter("TW2", loco)
	enter("T2", loco)
	free("TX")
	free("TW2")
	_Obj.trainTracker:setHead("TME1", track("T2"), "TW2")
	wait(30)
	assert(#commands == 0, "still moving: " .. table.concat(commands, ","))
	standing = true
	wait(10)
	assert(#commands == 0, "it has not stood long enough: " .. table.concat(commands, ","))
	wait(1)
	assert(#commands == 1 and commands[1] == "Shunt -1 0", table.concat(commands, ","))
	wait(100)
	assert(#commands == 1, "told once: " .. table.concat(commands, ","))
	-- A driver told to couple is not told anything else, which would take the coupling back.
	local move = task.steps[2].move
	move.toldOn, move.coupling = nil, true
	wait(30)
	assert(#commands == 1, "on its way to cars: " .. table.concat(commands, ","))
	-- Nor at a station which is not the next stop.
	move.coupling, timetable.currentStation = nil, 3
	wait(30)
	assert(#commands == 1, "no W4 of its stop: " .. table.concat(commands, ","))
	rawset(_API, "canReadVelocity", nil)
	rawset(_API, "vehicleIsStanding", nil)
	restore()
end)

T.test("where the locomotive cannot be run around the train, the whole train backs to the group, and goes on from its track", function()
	local restore = setUpPlace(false, "rear", "TW2")
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	local task = assert(shunting.task, notifications[#notifications])
	assert(describeSteps(task) == "S_1E>TX S_X>T3<", describeSteps(task))
	assert(table.concat(notifications, "|"):find("the whole train goes to TX and backs from there to the cars on T3", 1, true), notifications[#notifications])
	-- Nothing is uncoupled: the driver is told to shunt, waiting for a signal.
	assert(commands[1] == "Shunt -2 0" and #commands == 1, table.concat(commands, ","))
	assert(untilRoute("S_1E"), "move 1: the train to TX")
	for i, car in ipairs({car1, car2}) do
		track("T1"):removeVehicle(car)
		enter("TX", car)
	end
	go(task.steps[1].move, "TW2")
	free("T1")
	commands = {}
	assert(untilRoute("S_X"), "move 2: back to the cars")
	assert(commands[1] == "Change_direction 0 0" and commands[2] == "Shunt -1 3" and #commands == 2, table.concat(commands, ","))
	go(task.steps[2].move, "TW2")
	free("TX")
	consist = {loco, car1, car2, car3}
	commands = {}
	wait(40)
	assert(commands[1] == "Change_direction 0 0" and commands[2] == "Shunt -3 0", "pushed on into the track, and a train again: " .. table.concat(commands, ","))
	assert(_Obj.trainShuntings.TME1 == nil and shunting.trackID == "T3", "it stands on T3 now: " .. shunting.trackID)
	assert(_Obj.circulations:getWaitingCars("TME1", "Station") == nil, "taken")
	assert(holdOf("T3") == "-" and holdOf("TX") == "-" and holdOf("T1") == "-", holdOf("T3") .. ", " .. holdOf("TX") .. ", " .. holdOf("T1"))
	restore()
end)

---Has TME1, on T1 as `setUpPlace()` puts it, start its timetable at the station, from the track T3, where car3 waits.
---@param place TimetableJoinPlace? The end of the train the group is put at.
---@param leavingEnd string? The track the train leaves through.
---@param stationTiles table? The tiles of the station, if changed.
local function startFromT3(place, leavingEnd, stationTiles)
	local restore = setUpPlace(true, place, leavingEnd, stationTiles)
	local data = {start = "10:45", category = "TME", stations = {{name = "Station", track = "3"}, {name = "Start", travelTime = 10}}}
	_Obj.circulations.timetables = {TME1 = data}
	timetable = _Obj:addTimetable("TME1", data, "10:45") --[[@as ServerTimetable]]
	timetable.currentStation = 1
	-- Forgotten with the timetable before.
	_Obj.trainTracker:setHead("TME1", track("T1"), "TW1")
	wait(1)
	_CurrentTime = Time.hms(10, 15, 0)
	return restore
end

T.test("a train backs as a whole to the group waiting on the track its timetable starts from, and its locomotive runs around it there", function()
	local restore = startFromT3(nil, "TW1")
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"), notifications[#notifications])
	local task = assert(shunting.task, notifications[#notifications])
	-- Through the east end, as it leaves through the west one: car3 is next to the locomotive after the run-around.
	assert(task.backing and describeSteps(task) == "S_1E>TX S_X>T3<", describeSteps(task))
	assert(table.concat(notifications, "|"):find("the whole train goes to TX and backs from there to the cars on T3, from which it will depart", 1, true), notifications[#notifications])
	assert(commands[1] == "Shunt -2 0" and #commands == 1, "nothing is uncoupled: " .. table.concat(commands, ","))
	assert(untilRoute("S_1E"), "move 1: the train to TX")
	for i, car in ipairs({car1, car2}) do
		track("T1"):removeVehicle(car)
		enter("TX", car)
	end
	go(task.steps[1].move, "TW2")
	free("T1")
	commands = {}
	assert(untilRoute("S_X"), "move 2: back to the cars")
	assert(commands[#commands] == "Shunt -1 3", "coupled, and pushed on into the track: " .. table.concat(commands, ","))
	go(task.steps[2].move, "TW2")
	free("TX")
	consist = {loco, car1, car2, car3}
	commands = {}
	wait(40)
	assert(commands[1] == "Change_direction 0 0" and commands[2] == "Shunt -3 0", table.concat(commands, ","))
	assert(_Obj.trainShuntings.TME1 == nil and shunting.trackID == "T3" and _Obj.circulations:getWaitingCars("TME1", "Station") == nil, "done, on T3")
	-- The locomotive stands at the east end, facing it.
	_Obj.trainTracker:setHead("TME1", track("T3"), "TW1")
	assert(_Obj:startRunAround(track("T3")), notifications[#notifications])
	restore()
end)

T.test("a train which is whole on its track before it couples is not pushed on, but couples, changes its direction and waits", function()
	local restore = startFromT3(nil, "TW1")
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	local task = assert(shunting.task, notifications[#notifications])
	assert(untilRoute("S_1E"))
	for i, car in ipairs({car1, car2}) do
		track("T1"):removeVehicle(car)
		enter("TX", car)
	end
	go(task.steps[1].move, "TW2")
	free("T1")
	assert(untilRoute("S_X"))
	commands = {}
	-- On T3 as a whole, still going to car3.
	go(task.steps[2].move, "TW2")
	free("TX")
	wait(5)
	assert(table.concat(commands, ",") == "Shunt -3 -3" and not task.pushing, "told once: " .. table.concat(commands, ","))
	consist = {loco, car1, car2, car3}
	wait(20)
	assert(#commands == 1, "nothing more: " .. table.concat(commands, ","))
	assert(_Obj.trainShuntings.TME1 == nil and _Obj.circulations:getWaitingCars("TME1", "Station") == nil, "done, and taken")
	restore()
end)

T.test("a train backing from a track open to a line is told to couple only past the last semaphore, not to turn to the line", function()
	-- TX leads on, with no semaphore.
	local open = tilesWithT3(true)
	open["17,2"].trackID = "LX"
	local restore = startFromT3(nil, "TW1", open)
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(describeSteps(task) == "S_1E>TX S_X>T3<", describeSteps(task))
	assert(untilRoute("S_1E"))
	for i, car in ipairs({car1, car2}) do
		track("T1"):removeVehicle(car)
		enter("TX", car)
	end
	go(task.steps[1].move, "TW2")
	free("T1")
	assert(untilCommand("Change_direction 0 0"))
	-- Having changed its direction, it has the line behind it.
	_Obj.trainTracker:setHead("TME1", track("TX"), "LX")
	commands = {}
	assert(untilRoute("S_X"))
	wait(5)
	assert(#commands == 0, "by the signal alone: " .. table.concat(commands, ","))
	enter("TW2", loco)
	wait(2)
	assert(table.concat(commands, ",") == "Shunt -1 3" and task.current.coupling, "once: " .. table.concat(commands, ","))
	restore()
end)

T.test("a train backing to the group on the track it starts from comes from the end which puts it right, and otherwise has it brought to it after a while", function()
	-- At the rear end of the train: through the end it leaves through, with no run-around.
	local restore = startFromT3("rear", "TW2")
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(task.backing and describeSteps(task) == "S_1E>TX S_X>T3<", describeSteps(task))
	restore()
	-- The locomotive at the east end cannot take the train to the west one: the group is taken from T3 to the train after `BACKING_LIMIT`.
	restore = startFromT3("rear", "TW1")
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	assert(shunting.state == "retry" and #commands == 0 and notifications[#notifications]:find("cannot back to the cars on T3 now", 1, true), notifications[#notifications])
	wait(TrainShunting.BACKING_LIMIT + TrainShunting.RETRY)
	task = assert(shunting.task, notifications[#notifications])
	assert(not task.backs and task.steps[#task.steps].move.target == "T1", describeSteps(task))
	restore()
end)

T.test("a train does not back to a group onto a track it does not fit on, and waits with it, with nothing done to the train", function()
	local restore = setUpPlace(false, "rear", "TW2")
	_MapIndex.getTrackLength = function(_, trackID) return trackID == "TX" and 60 or 500 end
	wait(12)
	local shunting = assert(_Obj:getTrainShunting("TME1"))
	assert(shunting.state == "retry" and #commands == 0, shunting.state .. ": " .. table.concat(commands, ","))
	assert(notifications[#notifications]:find("no free way around the train", 1, true), notifications[#notifications])
	-- 70 m of the train, and the margin.
	_MapIndex.getTrackLength = function(_, trackID) return trackID == "TX" and 100 or 500 end
	wait(31)
	assert(shunting.task and shunting.task.backing, notifications[#notifications])
	_MapIndex.getTrackLength = nil
	restore()
end)

T.test("other cars standing on the track of the train are not taken for its rear end: the train backs to the group", function()
	local restore = setUpPlace(true, "rear", "TW2")
	-- Left there by the train before.
	consist = {loco, car1}
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(task.backing and describeSteps(task) == "S_1E>TX S_X>T3<", describeSteps(task))
	restore()
end)

T.test("a train changing its direction at the station has the groups the other way: the rear one next to the locomotive now", function()
	local restore = setUpPlace(true, "rear", "TW1")
	wait(12)
	local task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(not task.atRear and describeSteps(task) == "S_1E>TX S_X>T3< S_3E>TX< S_X>T1<", describeSteps(task))
	restore()
	-- The one which goes on with the locomotive comes to the end the train leaves through, and the locomotive stays there with it.
	restore = setUpPlace(true, "front", "TW1")
	wait(12)
	task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(task.atRear and not task.runAround and describeSteps(task) == "S_1E>TX S_X>TA< S_A>T3< S_3W>TA< S_A>T1<", describeSteps(task))
	restore()
	-- And as always where the train goes on the way it faces.
	restore = setUpPlace(true, "front", "TW2")
	wait(12)
	task = assert(assert(_Obj:getTrainShunting("TME1")).task, notifications[#notifications])
	assert(not task.atRear and describeSteps(task) == "S_1E>TX S_X>T3< S_3E>TX< S_X>T1<", describeSteps(task))
	restore()
end)

T.test("a train whose groups going on do not stand next to its locomotive is not split on its way, and goes on whole", function()
	setUp(nil)
	setSplit()
	consist = {loco, car2, car1}
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(#commands == 0, table.concat(commands, ","))
	assert(notifications[#notifications] == "Splitting TME1 on T1 is not possible: not only the groups going on (car1) stand next to the locomotive, but car2; the train goes on whole",
		notifications[#notifications])
	assert(_Obj.trainShuntings.TME1 == nil and not _Obj:holdsForTrainShunting(timetable), "the train may leave")
	assert(_Obj.circulations:getWaitingCars("TME2") == nil)
end)

T.test("a train given its timetable standing at a later station of it than the first one has arrived there, and is split there", function()
	-- Put on T1 before it has had the timetable, e.g. at the start of its circulation: its front has not been counted entering T1.
	setUp(nil)
	timetable.currentStation, timetable.stations[2].arrivalAct, timetable.stationTrackID = 1, nil, nil
	assert(not _Obj:holdsForTrainShunting(timetable))
	timetable:placeOn("TA")
	assert(timetable.currentStation == 1, "on a track of no station of it: nothing changes")
	timetable:placeOn("T1")
	assert(timetable.currentStation == 2 and timetable.stations[2].arrivalAct == _CurrentTime and timetable.stationTrackID == "T1")
	setSplit()
	_CurrentTime = Time.hms(10, 12, 30)
	wait(12)
	assert(table.concat(commands, ",") == "Shunt 1 0", table.concat(commands, ","))
end)

T.test("the locomotive of a train is all its vehicles with a drive at the end the driver is at, whichever of them the driver is in", function()
	setUp()
	local count = require("lua.Shunting.OwnShuntingTask").countLocomotiveOf
	local second = {name = "loco2", length = 15, engine = "DieselEngine"}
	local function check(vehicles, expected, expectedLength)
		consist = vehicles
		local found, length, total = count("TME1")
		assert(found == expected and length == expectedLength and total == #vehicles, string.format("%s vehicles, %s m", tostring(found), tostring(length)))
	end
	check({loco, car1, car2}, 1, 20)
	check({car1, car2, loco}, 1, 20)
	check({loco, second, car1}, 2, 35)
	check({second, loco, car1, car2}, 2, 35)
	check({car1, second, loco}, 2, 35)
	check({car1, loco, second}, 2, 35)
	check({loco}, 1, 20)
	-- A locomotive without the driver at the other end is not a part of it.
	check({loco, car1, second}, 1, 20)
	check({second, car1, loco}, 1, 20)
	-- Not at an end of the train: not taken for the cars, or the locomotive, at the other end.
	check({car1, loco, car2}, nil, nil)
	check({car1, loco, car2, second}, nil, nil)
end)

T.finish()
