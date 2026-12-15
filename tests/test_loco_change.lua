-- The locomotive change of the real circulations: circulations of locomotives and of cars (`"part"`), the split of a train whose locomotive
-- goes on to another timetable than its cars (`Circulations:getExchange()`), and the moves of the locomotives (`LocoChange`): the old one
-- leaves the cars for a locomotive track, the new one comes to them and couples. The station of the parking (`test_parking.lua`).
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible, param-type-mismatch, undefined-field, inject-field
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local TimetableFile = require("lua.core.TimetableFile")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
_Random = require("lua.core.Random")(1)
_CurrentTime = Time.hm(10, 0)

local commands, notifications = {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle.name end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, string.format("%s:%s %s %s", vehicle.name, values.str, values.num1, values.num2)) end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
_MapIndex = require("lua.core.MapIndex")()

-- The driver takes the name of each timetable given, as in the simulator.
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local LocoChange = require("lua.Shunting.LocoChange")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
---@diagnostic disable-next-line: duplicate-set-field
TrainCommands.sendTimetable = function(track, driver, timetable, speed)
	table.insert(commands, string.format("%s:timetable %s %s", driver.name, timetable.id, speed))
	driver.timetable = timetable.id
	return true
end

-- A station with the platform track T1 between the switches W1 and W2. TA and TX behind the switches are locomotive tracks.
--   y=2:  TA  TA*  >    W1    <   T1  T1*  T1  T1   >    W2    <   TX  TX*  TX
local tiles = {
	["1,2"] = {id = "track-", trackID = "TA"},
	["2,2"] = {id = "track-", trackID = "TA", shuntTarget = true, locoTrack = true},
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
	["14,2"] = {id = "track-", trackID = "TX", shuntTarget = true, locoTrack = true},
	["15,2"] = {id = "track-", trackID = "TX"},
}

local loco, loco2, car1, car2 = {name = "loco"}, {name = "loco2"}, {name = "car1"}, {name = "car2"}
local function track(id) return _Obj:assertGetTrack(id) end
local function enter(trackID, vehicle)
	_Ticks = _Ticks + 1
	track(trackID):addVehicle(vehicle)
	if not track(trackID).occupied then
		track(trackID):busy()
	end
end
local function free(trackID) track(trackID):free() end
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_Obj:updateLocoChanges()
	end
end
---Waits until the given semaphore shows the shunting signal, at most the given number of seconds. Returns whether it does.
local function waitForSignal(semaphoreID, limit)
	for _ = 1, limit do
		if _Obj:assertGetSemaphore(semaphoreID).speed == Speed.MS2 then
			return true
		end
		wait(1)
	end
	return false
end

---A timetable of the file from the station to Start, at the given time.
local function timetable(start, category)
	return {start = start, category = category or "TME", stations = {{name = "Station", track = "1"}, {name = "Start", travelTime = 10}}}
end

---The file: the train A from Start to the station, whose cars go on as B, while its locomotive L1 goes on as X alone, and the locomotive L2
---takes B.
local function fileData()
	return {
		timetables = {
			A = {start = "09:40", category = "TME", stations = {{name = "Start"}, {name = "Station", travelTime = 10, track = "1"}}},
			B = timetable("10:45"),
			X = timetable("11:30"),
		},
		circulations = {
			{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"A", "X"}},
			{id = "L2", part = "locomotive", start = {track = "TA"}, timetables = {"B"}},
			{id = "C1", part = "cars", start = {track = "T1"}, timetables = {"A", "B"}},
		},
	}
end

local function setUp()
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 15, h = 2, tiles = tiles})
	_MapIndex:generate(_Obj:getSchematics())
	_Obj.circulations:setData(fileData())
	loco.timetable, loco2.timetable, car1.timetable, car2.timetable = "A", nil, nil, nil
	commands, notifications = {}, {}
	_Ticks = 0
	_CurrentTime = Time.hm(10, 0)
	-- The train A stands on T1, having come from the west: its locomotive is at the east end.
	enter("TW1", loco)
	enter("T1", loco)
	free("TW1")
	enter("T1", car1)
	enter("T1", car2)
end

T.test("a timetable may be in a circulation of a locomotive and in one of cars, not with one of the whole train", function()
	local data = fileData()
	local problems = TimetableFile.check(data)
	assert(#problems == 0, tostring(problems[1]))
	-- In the whole train too.
	table.insert(data.circulations, {id = "W", start = {track = "T1"}, timetables = {"B"}})
	problems = TimetableFile.check(data)
	assert(#problems == 1 and tostring(problems[1]) == tostring(Message("circulations.problem", {circulation = "W",
		problem = Message("circulations.timetableTwice", {train = "B", other = "L2"})})), tostring(problems[1]))
	-- Cars without a locomotive, an unknown part, and a part starting at an end of the scenery.
	data = fileData()
	table.remove(data.circulations, 2)
	data.circulations[1].part = "loco"
	data.circulations[1].start = {sceneryEnd = "ST E", trainset = "trainset x endtrainset"}
	data.circulations[2] = {id = "C1", part = "cars", start = {sceneryEnd = "ST E", trainset = "trainset x endtrainset"}, timetables = {"A", "B"}}
	local texts = {}
	for i, problem in ipairs(TimetableFile.check(data)) do
		texts[i] = tostring(problem)
	end
	local text = table.concat(texts, "|")
	assert(text:find(tostring(Message("circulations.badPart", {part = "loco"})), 1, true), text)
	assert(text:find(tostring(Message("circulations.partStartTrack")), 1, true), text)
	assert(text:find(tostring(Message("circulations.carsWithoutLocomotive", {train = "B"})), 1, true), text)
	-- `loco` is not a part: L1 is of the whole train, so A is twice, and B has no locomotive.
	assert(text:find(tostring(Message("circulations.timetableTwice", {train = "A", other = "L1"})), 1, true), text)
end)

T.test("the train splits where its locomotive and its cars go on to different timetables", function()
	setUp()
	local circulations = _Obj.circulations
	local exchange = assert(circulations:getExchange("A"))
	assert(exchange.carsNext == "B" and exchange.circulation == "L1", exchange.carsNext)
	local next = assert(exchange.next)
	assert(next.number == "X" and next.cars == false and next.start == Time.hm(11, 30), next.number)
	assert(circulations:hasCars("B") and not circulations:hasCars("X"))
	-- B ends both circulations: the whole train is parked, see `getEnd()`.
	assert(circulations:getExchange("B") == nil and circulations:getEnd("B"))
	-- Not split, and no next timetable to give to the train as a whole.
	assert(not ReturnTimetables.hasNext(_Obj:addTimetable("A", fileData().timetables.A, "09:40")))
	-- The locomotive goes on with its cars: no change.
	local data = fileData()
	data.circulations[1].timetables = {"A", "B"}
	data.circulations[2].timetables = {"X"}
	circulations:setData(data)
	assert(circulations:getExchange("A") == nil and circulations:getNext("A").number == "B")
end)

T.test("the old locomotive leaves the cars for a locomotive track ahead of it, and the cars wait for their next one", function()
	setUp()
	local exchange = assert(_Obj.circulations:getExchange("A"))
	-- The technical timetable, and the train known by its locomotive from then on.
	assert(_Obj:startLocoChange(track("T1"), loco, "A", exchange))
	local change = assert(_Obj.locoChanges.loco)
	assert(table.concat(commands, ",") == "loco:timetable loco 0.01,loco:Shunt -2 0", table.concat(commands, ","))
	assert(_Obj.trainTracker:getHead("loco").track == "T1" and _Obj:getTrackHold("TX"), "the locomotive track held")
	-- Uncoupled later, and the move once it is (unknown consist: after the delay of the route).
	commands = {}
	wait(9)
	assert(#commands == 0)
	wait(1)
	assert(table.concat(commands, ",") == "loco:Shunt 0 0", table.concat(commands, ","))
	assert(waitForSignal("S_1E", 40), "the move ahead of it, to TX")
	assert(change.state == "out")
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	assert(_Obj.circulations:getWaitingCars("B") == nil, "not before it has left")
	wait(1)
	assert(_Obj.circulations:getWaitingCars("B") == "T1")
	-- Its next timetable is its own run, without cars: given on TX, from which it goes to the platform as from a parking track.
	assert(change.state == "done" and loco.timetable == "X", change.state)
	assert(_Obj:getParking("X") and _Obj:getParking("X").state == "planning")
	assert(_Obj:getTrackHold("TX") ~= nil, "held by the parking now")
end)

T.test("the new locomotive comes to the cars before the departure, couples, and gets the timetable", function()
	setUp()
	_Obj.circulations:setCarsWaiting("B", "T1")
	-- The locomotive L2 stands on TA, having come there from the east: it faces the end of the tracks.
	loco2.timetable = "loco2"
	enter("TW1", loco2)
	enter("TA", loco2)
	free("TW1")
	commands = {}
	local next = {number = "B", data = fileData().timetables.B, start = Time.hm(10, 45), cars = true}
	assert(_Obj:startLocoWaiting(track("TA"), loco2, "L2", next, nil))
	local change = assert(_Obj.locoChanges.loco2)
	assert(change.state == "waiting")
	local comeAt = assert(change.comeAt)
	assert(comeAt:getInt() >= Time.hm(10, 20):getInt() and comeAt:getInt() <= Time.hm(10, 30):getInt(), comeAt:str())
	commands = {}
	wait(5)
	assert(#commands == 0, "too early")
	_CurrentTime = comeAt
	wait(1)
	assert(change.state == "coming" and commands[1] == "loco2:Change_direction 0 0", change.state .. " " .. table.concat(commands, ",") .. " " .. tostring(change.problem))
	commands = {}
	assert(waitForSignal("S_A", 300), "the move to the cars")
	assert(table.concat(commands, ",") == "loco2:Shunt -3 -3", "couple, change the cab and wait as a train: " .. table.concat(commands, ","))
	enter("TW1", loco2)
	enter("T1", loco2)
	free("TA")
	free("TW1")
	wait(1)
	assert(change.state == "coupling", change.state)
	-- Coupled: its consist is longer (the train tracker does not tell it here, so at once), and the cab changed.
	commands = {}
	wait(15)
	assert(#commands == 0 and change.coupledAt, tostring(change.coupledAt))
	wait(1)
	assert(commands[1] == "loco2:timetable B 0", table.concat(commands, ","))
	assert(change.state == "done" and _Obj.locoChanges.loco2 == nil)
	assert(_Obj.circulations:getWaitingCars("B") == nil, "the cars taken")
	assert(notifications[#notifications]:find("B", 1, true), notifications[#notifications])
end)

T.test("a locomotive which has finished its circulation stays on the locomotive track", function()
	setUp()
	local data = fileData()
	data.circulations[1].timetables = {"A"}
	_Obj.circulations:setData(data)
	local exchange = assert(_Obj.circulations:getExchange("A"))
	assert(exchange.next == nil and exchange.carsNext == "B")
	assert(_Obj:startLocoChange(track("T1"), loco, "A", exchange))
	wait(10)
	assert(waitForSignal("S_1E", 40))
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	wait(1)
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "stays" and _Obj.circulations:getWaitingCars("B") == "T1", change.state)
	assert(_Obj:getTrackHold("TX") == nil, "not held: the locomotive takes it")
end)

T.test("no locomotive track ahead: the locomotive does not leave its cars, and is tried again", function()
	setUp()
	_Obj:assertGetSchematic("ST").index:getTrack("TX").loco = nil
	local started, problem = _Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A")))
	assert(not started and tostring(problem) == tostring(Message("locoChange.noLocoTrack")), tostring(problem))
	assert(#commands == 0 and _Obj.locoChanges.loco == nil and loco.timetable == "A")
end)
T.test("a locomotive whose next timetable leaves from its track the way it faces uncouples, and gets the timetable there", function()
	-- The end of the scenery east of TX, towards Start.
	local before = tiles["15,2"]
	tiles["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	setUp()
	tiles["15,2"] = before
	-- The cars of A stay on T1: their circulation ends with it.
	local data = fileData()
	data.circulations[3].timetables = {"A"}
	_Obj.circulations:setData(data)
	local exchange = assert(_Obj.circulations:getExchange("A"))
	assert(exchange.next.number == "X" and exchange.carsNext == nil)
	local schematic = _Obj:assertGetSchematic("ST")
	local function canLeave(semaphoreID)
		return LocoChange.canLeaveFrom(schematic, "T1", assert(schematic.index:getSemaphore(semaphoreID)), exchange.next)
	end
	assert(canLeave("S_1E") and not canLeave("S_1W"), "only the way to the east")
	assert(_Obj:startLocoChange(track("T1"), loco, "A", exchange))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.outPlan == nil and not _Obj:getTrackHold("TX"), "no locomotive track")
	commands = {}
	wait(10)
	assert(table.concat(commands, ",") == "loco:Shunt 0 0", table.concat(commands, ","))
	commands = {}
	wait(40)
	-- Not shunting: it departs from T1, where it stands.
	assert(change.state == "done" and loco.timetable == "X", change.state)
	assert(table.concat(commands, ",") == "loco:timetable X 0", table.concat(commands, ","))
	assert(_Obj:getParking("X") == nil)
end)

T.test("a locomotive which has come alone, and whose next timetable has cars, goes to a locomotive track and waits there for them", function()
	setUp()
	-- A is run by the locomotive alone: no circulation of cars has it. Its next one, B, has the cars of C1.
	local data = fileData()
	data.circulations = {
		{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"A", "B"}},
		{id = "C1", part = "cars", start = {track = "T1"}, timetables = {"B"}},
	}
	_Obj.circulations:setData(data)
	local exchange = assert(_Obj.circulations:getExchange("A"), "not the next timetable at once")
	assert(exchange.alone and exchange.next.number == "B" and exchange.next.cars and exchange.carsNext == nil)
	assert(_Obj:startLocoChange(track("T1"), loco, "A", exchange))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "out" and _Obj:getTrackHold("TX"), change.state)
	commands = {}
	assert(waitForSignal("S_1E", 40), "the move to TX")
	assert(#commands == 0, "nothing to uncouple: " .. table.concat(commands, ","))
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	free("T1")
	wait(1)
	assert(change.state == "waiting" and change.next.number == "B", change.state)
	-- With no locomotive track, it waits where it stands.
	setUp()
	_Obj.circulations:setData(data)
	_Obj:assertGetSchematic("ST").index:getTrack("TX").loco = nil
	_Obj:assertGetSchematic("ST").index:getTrack("TA").loco = nil
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A"))))
	change = assert(_Obj.locoChanges.loco)
	assert(change.state == "waiting" and change.trackID == "T1", change.state)
end)

T.test("a locomotive which cannot go to the locomotive track straight goes there through a track it changes its direction on", function()
	setUp()
	local data = fileData()
	data.circulations = {
		{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"A", "B"}},
		{id = "C1", part = "cars", start = {track = "T1"}, timetables = {"B"}},
	}
	_Obj.circulations:setData(data)
	-- Only TA, behind it: through TX ahead of it, from which it comes back.
	_Obj:assertGetSchematic("ST").index:getTrack("TX").loco = nil
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A"))))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "out" and change.current.target == "TX" and change.afterTurn.turn.start == "S_X", tostring(change.current.target))
	assert(_Obj:getTrackHold("TA") ~= nil, "the locomotive track held")
	assert(waitForSignal("S_1E", 40), "the move to TX")
	enter("TW2", loco)
	enter("TX", loco)
	free("TW2")
	free("T1")
	commands = {}
	wait(1)
	assert(commands[1] == "loco:Change_direction 0 0", table.concat(commands, ","))
	assert(change.current.start == "S_X" and change.current.target == "TA")
	assert(waitForSignal("S_X", 300), "the move on to TA")
	enter("TW2", loco)
	free("TX")
	enter("T1", loco)
	free("TW2")
	enter("TW1", loco)
	free("T1")
	enter("TA", loco)
	free("TW1")
	wait(1)
	assert(change.state == "waiting" and change.trackID == "TA", change.state)
end)

T.test("a locomotive come alone to cars which wait already goes to them at once, also through a track it changes its direction on", function()
	setUp()
	local data = fileData()
	data.circulations = {
		{id = "L1", part = "locomotive", start = {track = "TA"}, timetables = {"A", "B"}},
		{id = "C1", part = "cars", start = {track = "TA"}, timetables = {"B"}},
	}
	_Obj.circulations:setData(data)
	-- The cars of B on TA, behind the locomotive standing on T1, facing east.
	enter("TA", car1)
	_Obj.circulations:setCarsWaiting("B", "TA")
	local schematic = _Obj:assertGetSchematic("ST")
	-- Through TX, back to TA, over T1, which it has left by then, to the cars on TA.
	local turn = ShuntingJob.findReversal(schematic, assert(schematic.index:getSemaphore("S_1E")), "T1", "TA", TrackHoldHolder.SHUNTING, "loco", nil, true)
	assert(turn and turn.via == "TX" and turn.start == "S_X", "the cars do not block their own track")
	assert(ShuntingJob.findReversal(schematic, assert(schematic.index:getSemaphore("S_1E")), "T1", "TA", TrackHoldHolder.SHUNTING, "loco", nil, false) == nil,
		"not over its own track, if it leaves cars there")
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A"))))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "waiting" and change.comeAt == _CurrentTime and not _Obj:getTrackHold("TX"), "to the cars at once, not to TX")
	wait(ShuntingJob.ROUTE_DELAY + 1)
	assert(change.state == "coming" and change.carsTrack == "TA", change.state)
end)

T.test("a locomotive and cars starting together on one track are one trainset: the train gets its timetable at once", function()
	setUp()
	loco.timetable = "rozklad"
	local data = fileData()
	data.circulations = {
		{id = "C2", part = "cars", start = {track = "T1"}, timetables = {"B"}},
		{id = "L2", part = "locomotive", start = {track = "T1", trainset = "trainset x endtrainset"}, timetables = {"B"}},
	}
	assert(#TimetableFile.check(data) == 0, tostring(TimetableFile.check(data)[1]))
	_Obj.circulations:setData(data)
	commands = {}
	_Obj.circulations:update()
	_Obj.circulations:update()
	assert(table.concat(commands, ",") == "loco:timetable B 0", table.concat(commands, ","))
	assert(_Obj.circulations:getWaitingCars("B") == nil and _Obj.locoChanges.loco == nil, "no locomotive change")
	-- Only one of them may give the trainset.
	data.circulations[1].start.trainset = "trainset y endtrainset"
	local problems = TimetableFile.check(data)
	assert(#problems == 1 and tostring(problems[1]) == tostring(Message("circulations.problem", {circulation = "C2",
		problem = Message("circulations.twoTrainsetsTogether", {other = "L2"})})), tostring(problems[1]))
end)

T.finish()
