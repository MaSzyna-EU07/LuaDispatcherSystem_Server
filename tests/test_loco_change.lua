-- The locomotive change of the real circulations: circulations of locomotives and of cars (`"part"`), the split of a train whose locomotive
-- goes on to another timetable than its cars (`Circulations:getExchange()`), and the moves of the locomotives (`LocoChange`): the old one
-- leaves the cars for a locomotive track, the new one comes to them and couples. The station of the parking (`test_parking.lua`).
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible, param-type-mismatch, undefined-field, inject-field, assign-type-mismatch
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
local Circulations = require("lua.Traffic.Circulations")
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

---Sets the station up, with the train A on T1. With other tiles given, they are added to the ones of the station (`false` removes one),
---and all of them are moved one row down, so that the given ones may be in the row 0.
---@param extra table<string, table|false>?
local function setUp(extra)
	_Obj = Objects()
	local all, h = tiles, 2
	if extra then
		all, h = {}, 3
		local merged = {}
		for key, tile in pairs(tiles) do merged[key] = tile end
		for key, tile in pairs(extra) do merged[key] = tile or nil end
		for key, tile in pairs(merged) do
			local x, y = key:match("^(%d+),(%d+)$")
			all[x .. "," .. (tonumber(y) + 1)] = tile
		end
	end
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 15, h = h, tiles = all})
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
	_Obj.circulations:setCarsWaiting("B", "T1", "timetable A")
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
	-- The train A still stands with the cars, e.g. having left them there: the locomotive comes only once it has left.
	local write, said = _Log.write, nil
	rawset(_Log, "write", function(text) said = text end)
	_CurrentTime = comeAt
	wait(1)
	assert(change.state == "waiting" and #commands == 0, change.state)
	assert(tostring(said):find("wait till A leaves the track", 1, true), tostring(said))
	rawset(_Log, "write", write)
	track("T1"):removeVehicle(loco)
	wait(LocoChange.RETRY_DELAY + 1)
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

T.test("a locomotive leaving its cars gives way to another train, but not to the one it has come with nor to its next one", function()
	setUp()
	local trains = _Obj:assertGetSchematic("ST").dispatcher.trains
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A"))))
	trains.R1 = T.trainOver({"TW2"})
	assert(not waitForSignal("S_1E", 60), "the train goes first")
	assert(assert(_Obj.locoChanges.loco).waitingFor == "R1")
	trains.R1, trains.A, trains.X = nil, T.trainOver({"TW2"}), T.trainOver({"TW2"})
	assert(waitForSignal("S_1E", 2), "its own trains")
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

T.test("the new locomotive waits while it cannot come to the cars through the end their next timetable leaves through, not coupling at the other end", function()
	-- B leaves to the east, past TX, but the locomotive L2 stands on TA, west of the cars: it could only couple at their west end.
	local before = tiles["15,2"]
	tiles["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	setUp()
	tiles["15,2"] = before
	local schematic = _Obj:assertGetSchematic("ST")
	local data = fileData()
	assert(LocoChange.findLeavingEnd(schematic, "T1", "B", data.timetables.B) == "TW2", tostring(LocoChange.findLeavingEnd(schematic, "T1", "B", data.timetables.B)))
	_Obj.circulations:setCarsWaiting("B", "T1", "timetable A")
	track("T1"):removeVehicle(loco)
	loco2.timetable = "loco2"
	enter("TW1", loco2)
	enter("TA", loco2)
	free("TW1")
	local next = {number = "B", data = data.timetables.B, start = Time.hm(10, 45), cars = true}
	assert(_Obj:startLocoWaiting(track("TA"), loco2, "L2", next, nil))
	local change = assert(_Obj.locoChanges.loco2)
	commands, notifications = {}, {}
	_CurrentTime = assert(change.comeAt)
	wait(1)
	assert(change.state == "waiting" and #commands == 0, change.state .. " " .. table.concat(commands, ","))
	assert(notifications[#notifications]:find("through the end the train leaves through (TW2): the locomotive waits", 1, true), tostring(notifications[#notifications]))
	-- Tried again, told once.
	local told = #notifications
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "waiting" and #notifications == told and #commands == 0)
end)

T.test("a timetable without a way through the map to its final station is told by the check of the file", function()
	local before = tiles["15,2"]
	-- The end of the scenery towards Start, east of TX, with a way to it.
	tiles["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	setUp()
	assert(Circulations.checkMapWay("B", fileData().timetables.B) == nil)
	-- Without the track ID of the end: no way to it.
	tiles["15,2"] = {id = "arrow3", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	setUp()
	tiles["15,2"] = before
	local problem = Circulations.checkMapWay("B", fileData().timetables.B)
	assert(problem and tostring(problem):find("Timetable B: there is no way through the map from Station", 1, true), tostring(problem))
	local texts = {}
	for i, message in ipairs(_Obj.circulations:check()) do
		texts[i] = tostring(message)
	end
	assert(table.concat(texts, "|"):find("Timetable B: there is no way", 1, true), table.concat(texts, "|"))
end)

T.test("the new locomotive comes from a dead-end track to the far end of the cars through two tracks it changes its direction on", function()
	-- The dead-end track D is left to the west only, by the switch W4 of the track T2 by T1, to TA: from there through T2 to TX, from which
	-- it comes to the east end of the cars, the one B leaves through.
	--   y=0:                           /TW4 <S_D  D  D*
	--   y=1:                 /T2   T2  W4  T2b  T2b\
	--   y=2:  TA  TA*  >    W1    <   T1  T1*  T1  T1   >    W2    <   TX  TX*  E
	setUp({
		["5,1"] = {id = "curve6", trackID = "T2"},
		["6,1"] = {id = "track-", trackID = "T2"},
		["7,1"] = {id = "switchL7", trackID = "TW4", switchID = "W4"},
		["8,1"] = {id = "track-", trackID = "T2b"},
		["9,1"] = {id = "track-", trackID = "T2b"},
		["10,1"] = {id = "curve7", trackID = "T2b"},
		["8,0"] = {id = "curve6", trackID = "TW4"},
		["9,0"] = {id = "semaphore7", trackID = "TW4", semaphoreID = "S_D", semaphoreAllowShunt = true},
		["10,0"] = {id = "track-", trackID = "D"},
		["11,0"] = {id = "track-", trackID = "D", shuntTarget = true},
		["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true},
	})
	local data = fileData()
	_Obj.circulations:setCarsWaiting("B", "T1", "timetable A")
	track("T1"):removeVehicle(loco)
	-- The locomotive L2 stands on D, having come there from the west: it faces the end of the track.
	loco2.timetable = "loco2"
	enter("TW4", loco2)
	enter("D", loco2)
	free("TW4")
	local next = {number = "B", data = data.timetables.B, start = Time.hm(10, 45), cars = true}
	assert(_Obj:startLocoWaiting(track("D"), loco2, "L2", next, nil))
	local change = assert(_Obj.locoChanges.loco2)
	commands = {}
	_CurrentTime = assert(change.comeAt)
	wait(1)
	assert(change.state == "coming" and commands[1] == "loco2:Change_direction 0 0", change.state .. " " .. table.concat(commands, ",") .. " " .. tostring(notifications[#notifications]))
	local turn = assert(change.afterTurn).turn
	assert(change.current.start == "S_D" and change.current.target == "TA" and turn.start == "S_A" and turn.next.via == "TX" and turn.next.start == "S_X", tostring(change.current.target))
	-- To TA: the direction changed only once it has stood there, not while it still goes on past the semaphore at the entrance.
	assert(waitForSignal("S_D", 300), "the move to TA")
	commands = {}
	for i, id in ipairs({"TW4", "T2", "TW1", "TA"}) do
		enter(id, loco2)
	end
	for i, id in ipairs({"D", "TW4", "T2", "TW1"}) do
		free(id)
	end
	local standing = false
	rawset(_API, "canReadVelocity", function() return true end)
	rawset(_API, "vehicleIsStanding", function() return standing end)
	wait(10)
	assert(#commands == 0 and change.current.target == "TA", "still going: " .. table.concat(commands, ","))
	standing = true
	wait(ShuntingJob.TURN_STAND_TIME)
	assert(#commands == 0, "not stood long enough: " .. table.concat(commands, ","))
	wait(1)
	rawset(_API, "canReadVelocity", nil)
	rawset(_API, "vehicleIsStanding", nil)
	assert(commands[1] == "loco2:Change_direction 0 0" and change.current.start == "S_A" and change.current.target == "TX", table.concat(commands, ","))
	-- To TX.
	assert(waitForSignal("S_A", 300), "the move to TX")
	commands = {}
	for i, id in ipairs({"TW1", "T2", "TW4", "T2b", "TW2", "TX"}) do
		enter(id, loco2)
	end
	for i, id in ipairs({"TA", "TW1", "T2", "TW4", "T2b", "TW2"}) do
		free(id)
	end
	wait(1)
	assert(commands[1] == "loco2:Change_direction 0 0" and change.current.start == "S_X" and change.current.target == "T1", table.concat(commands, ","))
	assert(change.afterTurn == nil)
	-- To the cars: told to couple only now.
	commands = {}
	assert(waitForSignal("S_X", 300), "the move to the cars")
	assert(table.concat(commands, ",") == "loco2:Shunt -3 -3", table.concat(commands, ","))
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
	_Obj.circulations:setCarsWaiting("B", "TA", "start TA")
	local schematic = _Obj:assertGetSchematic("ST")
	-- Through TX, back to TA, over T1, which it has left by then, to the cars on TA.
	local turn = ShuntingJob.findReversal(schematic, false, assert(schematic.index:getSemaphore("S_1E")), "T1", "TA", TrackHoldHolder.SHUNTING, "loco", nil, true)
	assert(turn and turn.via == "TX" and turn.start == "S_X", "the cars do not block their own track")
	assert(ShuntingJob.findReversal(schematic, false, assert(schematic.index:getSemaphore("S_1E")), "T1", "TA", TrackHoldHolder.SHUNTING, "loco", nil, false) == nil,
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

---The file of a train A split at the station: its locomotive L1 goes on as X with the group G1 (car1, next to it), and the group G2 (car2)
---waits for B, which L2 takes. L1 is not parked during its layover.
local function splitData()
	local data = fileData()
	data.circulations = {
		{id = "L1", part = "locomotive", parking = 0, start = {track = "TA"}, timetables = {"A", "X"}},
		{id = "L2", part = "locomotive", start = {track = "TA"}, timetables = {"B"}},
		{id = "G1", part = "cars", vehicles = {"car1"}, start = {track = "T1"}, timetables = {"A", "X"}},
		{id = "G2", part = "cars", vehicles = {"car2"}, start = {track = "T1"}, timetables = {"A", "B"}},
	}
	return data
end

---Makes the simulator tell the couplers of the given vehicles, coupled one after another, each by its rear end to the front end of the next one,
---as the train stands on T1 with the locomotive at its east end. Undone by `uncoupleAll()`.
---@param ... table[] The lines of vehicles coupled.
local function couple(...)
	local places = {}
	for i, line in ipairs({...}) do
		for j, vehicle in ipairs(line) do
			places[vehicle] = {line = line, index = j}
		end
	end
	_API.canReadConsists = function() return true end
	_API.vehicleGetCoupler = function(_, vehicle, vehicleEnd)
		local place = places[vehicle]
		local other = place and place.line[place.index + (vehicleEnd == 1 and 1 or -1)]
		if other then
			return other, vehicleEnd == 1 and 0 or 1, 1
		end
		return nil
	end
end

local function uncoupleAll()
	_API.canReadConsists = nil
	_API.vehicleGetCoupler = nil
end

---Sets up the train A on T1, split as `splitData()` gives, with the end of the scenery east of TX, towards Start, unless told otherwise.
---Returns the finished timetable A and how the train is split.
local function setUpSplit(noEnd)
	local before = tiles["15,2"]
	if not noEnd then
		tiles["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	end
	setUp()
	tiles["15,2"] = before
	_Obj.circulations:setData(splitData())
	-- The timetable known as the train has come, its front where it has been seen.
	local head = assert(_Obj.trainTracker:getHead("A"))
	local timetable = _Obj:addTimetable("A", splitData().timetables.A, "09:40")
	_Obj.trainTracker:setHead("A", track("T1"), head.from)
	timetable.stationTrackID = "T1"
	_Obj.returnTimetables.trains[timetable] = {driver = loco, canReverse = false, canLead = true}
	return timetable, assert(_Obj.circulations:getExchange("A"))
end

T.test("a train whose locomotive goes on with some groups of its cars only is split: the groups next to it go on, the others wait for their locomotive", function()
	local timetable, exchange = setUpSplit()
	assert(exchange.split and table.concat(exchange.split.vehicles, ",") == "car1" and exchange.carsNext == "B" and exchange.next.number == "X")
	-- All groups going on with the locomotive: not split.
	local data = splitData()
	data.circulations[4].timetables = {"A", "X"}
	data.circulations[2].timetables = {}
	_Obj.circulations:setData(data)
	assert(_Obj.circulations:getExchange("A") == nil)
	_Obj.circulations:setData(splitData())
	couple({loco, car1, car2})
	local returns = _Obj.returnTimetables
	commands, notifications = {}, {}
	local done, delay = returns:splitCars(timetable, exchange)
	assert(not done and delay == 1 and table.concat(commands, ",") == "loco:Shunt 1 0", table.concat(commands, ","))
	-- Not split yet: asked again.
	done = returns:splitCars(timetable, exchange)
	assert(not done and #commands == 1)
	couple({loco, car1}, {car2})
	commands = {}
	done = returns:splitCars(timetable, exchange)
	assert(done and table.concat(commands, ",") == "loco:timetable X 0", table.concat(commands, ","))
	assert(_Obj.circulations:getWaitingCars("B") == "T1", "car2 waits for B")
	assert(notifications[1] == "Splitting A on T1: the locomotive keeps 1 cars and uncouples the rest of the train", tostring(notifications[1]))
	assert(notifications[2] == "Splitting A on T1: split: the other cars wait on T1 for the locomotive of B", tostring(notifications[2]))
	uncoupleAll()
end)

T.test("a train whose groups going on do not stand next to the locomotive, or whose next timetable leaves the other way, goes on whole", function()
	local timetable, exchange = setUpSplit()
	couple({loco, car2, car1})
	commands, notifications = {}, {}
	local done = _Obj.returnTimetables:splitCars(timetable, exchange)
	assert(done and table.concat(commands, ",") == "loco:timetable X 0", table.concat(commands, ","))
	assert(notifications[1] == "Splitting A on T1 is not possible: not only the groups going on (car1) stand next to the locomotive, but car2; the train goes on whole",
		tostring(notifications[1]))
	assert(_Obj.circulations:getWaitingCars("B") == nil)
	-- No end of the scenery to the east: X leaves to the west, behind the cars.
	timetable, exchange = setUpSplit(true)
	couple({loco, car1, car2})
	commands, notifications = {}, {}
	assert(_Obj.returnTimetables:splitCars(timetable, exchange))
	assert(notifications[1]:find("the next timetable X leaves the other way", 1, true), tostring(notifications[1]))
	-- A train which does not split in time goes on whole.
	timetable, exchange = setUpSplit()
	couple({loco, car1, car2})
	commands, notifications = {}, {}
	assert(not _Obj.returnTimetables:splitCars(timetable, exchange))
	_Ticks = _Ticks + ReturnTimetables.SPLIT_TIMEOUT
	assert(_Obj.returnTimetables:splitCars(timetable, exchange))
	assert(notifications[2]:find("the train has not split within 60 s", 1, true), tostring(notifications[2]))
	uncoupleAll()
end)

T.test("a locomotive with no next timetable keeps the groups with none and is parked with them ahead, and the others wait for their locomotive", function()
	local parking = tiles["14,2"]
	tiles["14,2"] = {id = "track-", trackID = "TX", shuntTarget = true, parkingTrack = true}
	tiles["2,2"].parkingTrack = true
	local timetable = setUpSplit(true)
	tiles["14,2"], tiles["2,2"].parkingTrack = parking, nil
	local data = splitData()
	data.circulations[1].timetables, data.circulations[1].parking, data.circulations[3].timetables = {"A"}, nil, {"A"}
	data.timetables.X = nil
	assert(#TimetableFile.check(data) == 0, tostring(TimetableFile.check(data)[1]))
	_Obj.circulations:setData(data)
	local exchange = assert(_Obj.circulations:getExchange("A"))
	assert(not exchange.next and exchange.carsNext == "B" and table.concat(assert(exchange.split).vehicles, ",") == "car1")
	couple({loco, car1, car2})
	local returns = _Obj.returnTimetables
	local isFinished, hasStood = timetable.isFinished, _Obj.trainTracker.hasStood
	timetable.isFinished = function() return true end
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.hasStood = function() return true end
	local function pass(seconds)
		for _ = 1, seconds do
			_Ticks = _Ticks + 1
			returns:update()
		end
	end
	commands, notifications = {}, {}
	pass(ReturnTimetables.ISSUE_DELAY)
	assert(table.concat(commands, ",") == "loco:Shunt 1 0", table.concat(commands, ","))
	couple({loco, car1}, {car2})
	-- TX ahead is taken: TA would be free, but the cars left stand in front of it. Told once.
	track("TX"):busy()
	pass(1 + ReturnTimetables.SPLIT_STAND_DELAY)
	assert(_Obj.circulations:getWaitingCars("B") == "T1", "car2 waits for B")
	assert(table.concat(commands, ",") == "loco:Shunt 1 0,loco:ShuntVelocity 0 0" and not _Obj:getParking("A"), table.concat(commands, ","))
	assert(#notifications == 3 and notifications[2] == "Splitting A on T1: split: the other cars wait on T1 for the locomotive of B", tostring(notifications[2]))
	track("TX"):free()
	pass(ReturnTimetables.PARKING_RETRY)
	local parked = assert(_Obj:getParking("A"), "parked once TX is free")
	assert(parked:getParkingTrack() == "TX" and not parked.plan.changeDirection and #notifications == 4, tostring(notifications[4]))
	pass(ReturnTimetables.PARKING_RETRY)
	assert(#notifications == 4 and returns.done[timetable], "done with")
	-- A train which cannot be split stays whole, without another timetable.
	timetable = setUpSplit(true)
	_Obj.circulations:setData(data)
	couple({loco, car2, car1})
	commands, notifications = {}, {}
	assert(_Obj.returnTimetables:splitCars(timetable, exchange) and #commands == 0 and #notifications == 1)
	assert(notifications[1]:find("stand next to the locomotive, but car2; the train stays whole", 1, true), tostring(notifications[1]))
	timetable.isFinished, _Obj.trainTracker.hasStood = isFinished, hasStood
	uncoupleAll()
end)

T.test("a train to be split whose driver is not found is tried again, and the client is told once", function()
	local timetable, exchange = setUpSplit()
	couple({loco, car1, car2})
	local returns = _Obj.returnTimetables
	local findNameless = _Obj.trainTracker.findNamelessDriver
	loco.timetable = nil
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findNamelessDriver = function() return nil end
	commands, notifications = {}, {}
	for _ = 1, 2 do
		local done, delay = returns:splitCars(timetable, exchange)
		assert(not done and delay == nil and #commands == 0)
	end
	assert(#notifications == 1 and notifications[1] == "Splitting A on T1 is not possible yet: its driver is not found; it is tried again", tostring(notifications[1]))
	_Obj.trainTracker.findNamelessDriver = findNameless
	loco.timetable = "A"
	assert(not returns:splitCars(timetable, exchange) and commands[1] == "loco:Shunt 1 0", tostring(commands[1]))
	uncoupleAll()
end)

-- Parking the cars: TA, west of T1, is a parking track, and the locomotive track is TX.

---Sets the station up with the parking track TA, with the train A on T1 whose cars of C1 go on as B at the given time. The end of the scenery
---towards Start is east of TX, or west of TA, if told so.
local function setUpParking(start, west)
	local east, end1 = tiles["15,2"], tiles["1,2"]
	if west then
		tiles["1,2"] = {id = "arrow7", trackID = "TA", warpID = "W", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	else
		tiles["15,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Start"}, sceneryEndOut = true}
	end
	setUp()
	tiles["15,2"], tiles["1,2"] = east, end1
	local info = _Obj:assertGetSchematic("ST").index:getTrack("TA")
	info.loco, info.parking = false, true
	local data = fileData()
	data.timetables.B.start = start or "11:30"
	_Obj.circulations:setData(data)
	return data
end

---The locomotive with its cars goes from the first track to the last one of the given ones.
local function go(...)
	local ids = {...}
	for i = 2, #ids do
		enter(ids[i], loco)
		free(ids[i - 1])
	end
end

T.test("cars with a long layover are taken to a parking track their locomotive can leave, and left there", function()
	setUpParking()
	local exchange = assert(_Obj.circulations:getExchange("A"))
	assert(exchange.cars.parking == TimetableFile.PARKING_DEFAULT and exchange.cars.start == Time.hm(11, 30))
	assert(_Obj.returnTimetables:parksCars("A", track("T1"), exchange))
	assert(_Obj:startLocoChange(track("T1"), loco, "A", exchange, true))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "parking" and _Obj:getTrackHold("TA") and _Obj:getTrackHold("TX"), change.state)
	assert(table.concat(commands, ",") == "loco:timetable loco 0.01,loco:Shunt -2 0", table.concat(commands, ","))
	commands = {}
	-- Pushed back to TA, so that the locomotive is not closed in behind the cars.
	wait(LocoChange.UNCOUPLE_DELAY - 1)
	assert(#commands == 0, table.concat(commands, ","))
	assert(waitForSignal("S_1W", 300), "the move to TA")
	assert(table.concat(commands, ",") == "loco:Change_direction 0 0", table.concat(commands, ","))
	commands = {}
	go("T1", "TW1", "TA")
	wait(1)
	assert(change.state == "uncoupling" and change.trackID == "TA" and not _Obj:getTrackHold("TA"), change.state)
	assert(_Obj.circulations:getWaitingCars("B") == nil, "not before the locomotive has left")
	wait(ShuntingJob.STOP_DELAY)
	assert(table.concat(commands, ",") == "loco:Shunt 0 0", table.concat(commands, ","))
	-- It faces the cars it has pushed: it stands, and changes its direction.
	commands = {}
	assert(waitForSignal("S_A", 300), "the move to the locomotive track")
	assert(table.concat(commands, ",") == "loco:ShuntVelocity 0 0,loco:Change_direction 0 0", table.concat(commands, ","))
	enter("TA", car1)
	go("TA", "TW1", "T1", "TW2", "TX")
	enter("TA", car1)
	wait(1)
	assert(_Obj.circulations:getWaitingCars("B") == "TA" and _Obj.circulations:getCarsParkedFrom("TA") == "T1", tostring(_Obj.circulations:getWaitingCars("B")))
end)

T.test("cars which cannot be pushed to the parking track straight go there through a track they change their direction on", function()
	setUpParking()
	rawset(_Obj:assertGetSemaphore("S_1W"), "canShowProceed", function() return false end)
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A")), true))
	local change = assert(_Obj.locoChanges.loco)
	assert(change.state == "parking", change.state)
	commands = {}
	-- Pulled to TX, and pushed from there to TA, past T1.
	assert(waitForSignal("S_1E", 60), "the move to TX")
	assert(#commands == 0, table.concat(commands, ","))
	go("T1", "TW2", "TX")
	wait(1)
	assert(table.concat(commands, ",") == "loco:Change_direction 0 0", table.concat(commands, ","))
	assert(waitForSignal("S_X", 300), "the move to TA")
	go("TX", "TW2", "T1", "TW1", "TA")
	wait(1)
	assert(change.state == "uncoupling" and change.trackID == "TA" and change.outPlan.start == "S_A", change.state)
end)

T.test("cars are left at the platform where the locomotive would be closed in behind them on the parking track", function()
	setUpParking()
	-- TX is a dead end the locomotive would pull them into, and TA is the locomotive track.
	local index = _Obj:assertGetSchematic("ST").index
	index:getTrack("TA").loco, index:getTrack("TA").parking = true, false
	index:getTrack("TX").loco, index:getTrack("TX").parking = false, true
	local change = assert(_Obj:createLocoChange(track("T1"), loco, "L1", nil, nil))
	assert(change:findCarParking("A", false, false, nil) == nil)
	-- Another carrier than the one of the parking track.
	setUpParking()
	index = _Obj:assertGetSchematic("ST").index
	index:getTrack("TA").carrier = "PKPC"
	change = assert(_Obj:createLocoChange(track("T1"), loco, "L1", nil, nil))
	assert(change:findCarParking("A", false, false, "KM") == nil)
	local plan, outPlan = change:findCarParking("A", false, false, "PKPC")
	assert(plan and outPlan and plan.parkingTrack == "TA" and plan.start == "S_1W" and plan.changeDirection and outPlan.start == "S_A" and outPlan.target == "TX")
	-- Left at the platform then, as without the parking.
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A")), true))
	assert(_Obj.locoChanges.loco.state == "uncoupling" and _Obj:getTrackHold("TA") == nil, _Obj.locoChanges.loco.state)
end)

T.test("cars whose way to the parking track stays taken are left at the platform", function()
	setUpParking()
	assert(_Obj:startLocoChange(track("T1"), loco, "A", assert(_Obj.circulations:getExchange("A")), true))
	local change = assert(_Obj.locoChanges.loco)
	-- Neither the way to TA nor the one to TX is free: it goes on waiting.
	enter("TW1", car2)
	enter("TW2", car2)
	wait(LocoChange.UNCOUPLE_DELAY + LocoChange.PARK_LIMIT + 5)
	assert(change.state == "parking" and _Obj:getTrackHold("TA") and _Obj:getTrackHold("TX"), change.state)
	-- Free for the locomotive alone.
	free("TW2")
	wait(LocoChange.PARK_LIMIT - 10)
	assert(change.state == "parking", change.state)
	commands = {}
	wait(10)
	assert(change.state == "uncoupling" and change.trackID == "T1" and change.outPlan.start == "S_1E" and not _Obj:getTrackHold("TA"), change.state)
	assert(notifications[#notifications]:find("the cars stay on T1", 1, true), notifications[#notifications])
	assert(waitForSignal("S_1E", 300), "the move to TX")
	assert(table.concat(commands, ","):find("loco:Shunt 0 0,loco:ShuntVelocity 0 0", 1, true), table.concat(commands, ","))
	go("T1", "TW2", "TX")
	enter("T1", car1)
	wait(1)
	assert(_Obj.circulations:getWaitingCars("B") == "T1" and _Obj.circulations:getCarsParkedFrom("T1") == nil)
end)

T.test("the cars are parked only if they, and the locomotive, have the time, and nobody else is to take them", function()
	local returns
	local function parks(change, start)
		local data = setUpParking(start)
		if change then
			change(data)
			_Obj.circulations:setData(data)
		end
		returns = _Obj.returnTimetables
		return returns:parksCars("A", track("T1"), assert(_Obj.circulations:getExchange("A")))
	end
	assert(parks())
	-- It is 10:00.
	assert(parks(nil, "11:00") and not parks(nil, "10:59"), "their layover too short for the moves")
	assert(not parks(function(data) data.circulations[3].parking = 0 end), "never parked")
	assert(not parks(function(data) data.circulations[3].parking = 91 end) and parks(function(data) data.circulations[3].parking = 90 end))
	assert(not parks(function(data) data.timetables.X.start = "10:44" end), "the locomotive leaves too soon")
	-- The end of their circulation: parked for good.
	assert(parks(function(data) data.circulations[3].timetables = {"A"} end))
	assert(not parks(function(data) data.circulations[3].timetables, data.circulations[3].parking = {"A"}, 0 end))
	-- A shunting program takes them after the arrival.
	assert(parks())
	_Obj.circulations.shuntingPrograms = {{takesCarsOf = function(_, id) return id == "A" end}}
	assert(not returns:parksCars("A", track("T1"), assert(_Obj.circulations:getExchange("A"))))
	-- Standing on a parking track already.
	assert(parks())
	_Obj:assertGetSchematic("ST").index:getTrack("T1").parking = true
	assert(not returns:parksCars("A", track("T1"), assert(_Obj.circulations:getExchange("A"))))
end)

---Has the locomotive L2 on TX wait for the cars of B parked on TA. Returns its job.
local function waitForParked(data)
	track("T1"):removeVehicle(loco)
	free("T1")
	for i, vehicle in ipairs({car1, car2}) do
		track("T1"):removeVehicle(vehicle)
	end
	enter("TA", car1)
	_Obj.circulations:setCarsWaiting("B", "TA", "timetable A", "T1")
	loco2.timetable = "loco2"
	enter("TW2", loco2)
	enter("TX", loco2)
	free("TW2")
	local next = {number = "B", data = data.timetables.B, start = Time.hm(11, 30), cars = true}
	assert(_Obj:startLocoWaiting(track("TX"), loco2, "L2", next, nil))
	commands = {}
	return assert(_Obj.locoChanges.loco2)
end

T.test("the locomotive comes earlier to parked cars, and takes them to the platform as a train parked whole", function()
	local change = waitForParked(setUpParking())
	-- Leaving to the east, it leads the train at the platform: no run-around.
	_CurrentTime = change.comeAt - LocoChange.PARKED_LEAD_RUN_AROUND * 60
	wait(LocoChange.RETRY_DELAY + 1)
	_CurrentTime = change.comeAt - (LocoChange.PARKED_LEAD * 60 + 1)
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "waiting" and #commands == 0, change.state)
	_CurrentTime = change.comeAt - LocoChange.PARKED_LEAD * 60
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "coming" and change.carsTrack == "TA", change.state .. " " .. tostring(notifications[#notifications]))
	-- An end it would have to run around the cars from is taken only once it is late.
	change.ends = {key = "TA T1", list = {{through = "a", runAround = false}, {through = "b", runAround = true}}}
	assert(#change:getEnds("TA", "T1", change.next, true) == 1 and #change:getEnds("TA", "T1", change.next, false) == 2)
	assert(waitForSignal("S_X", 300), "the move to the cars")
	for i, id in ipairs({"TW2", "T1", "TW1", "TA"}) do
		enter(id, loco2)
	end
	for i, id in ipairs({"TX", "TW2", "T1", "TW1"}) do
		free(id)
	end
	commands = {}
	wait(ShuntingJob.CAB_CHANGE_DELAY + 3)
	assert(table.concat(commands, ",") == "loco2:timetable B 0.01,loco2:Shunt -2 0", table.concat(commands, ","))
	local parking = assert(_Obj:getParking("B"))
	assert(parking.trackID == "T1" and parking.plan.parkingTrack == "TA" and parking.departure == Time.hm(11, 30), parking.trackID)
	assert(_Obj.circulations:getWaitingCars("B") == nil and _Obj.circulations:getCarsParkedFrom("TA") == nil)
end)

T.test("the locomotive waits again if the cars are shunted to another track before its route to them has been set", function()
	local change = waitForParked(setUpParking())
	_CurrentTime = change.comeAt - LocoChange.PARKED_LEAD * 60
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "coming" and change.carsTrack == "TA", change.state)
	_Obj.shuntingTasks.SM42 = {from = "TA", isDone = function() return false end, getHolder = function() return 1, "SM42" end}
	change:updateMove()
	assert(change.state == "waiting" and change.current == nil, change.state)
	_Obj.shuntingTasks.SM42 = nil
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "coming", "they are still there: " .. change.state)
	assert(waitForSignal("S_X", 300), "the move to the cars")
	assert(change.state == "coming" and not change:haveCarsGone(), "on its way, it goes on")
end)

T.test("the locomotive comes earlier still to parked cars it will have to run around at the platform", function()
	local data = setUpParking(nil, true)
	local change = waitForParked(data)
	local ends = LocoChange.findEnds(_Obj:assertGetSchematic("ST"), false, "TA", "T1", change.next, nil)
	assert(#ends == 1 and ends[1].through == "TW1" and ends[1].runAround, "it pulls the cars to T1, leaving to the west")
	_CurrentTime = change.comeAt - (LocoChange.PARKED_LEAD_RUN_AROUND * 60 + 1)
	wait(LocoChange.RETRY_DELAY + 1)
	assert(change.state == "waiting", change.state)
	_CurrentTime = change.comeAt - LocoChange.PARKED_LEAD_RUN_AROUND * 60
	wait(1)
	assert(change.state == "coming", change.state)
end)

T.test("parked cars go to the track their next timetable gives, or back where they have been parked from", function()
	local data = setUpParking()
	local change = waitForParked(data)
	assert(change:findPlatformOfCars("TA", change.next) == "T1")
	data.timetables.B.stations[1].track = nil
	assert(change:findPlatformOfCars("TA", change.next) == "T1")
	-- TA as a track of the station too, e.g. a freight track: cars parked there go back, and others depart from there.
	_Obj:assertGetSchematic("ST").index:getTrack("TA").stationID = "Station"
	assert(change:findPlatformOfCars("TA", change.next) == "T1")
	_Obj.circulations:setCarsWaiting("B", "TA", "timetable A")
	assert(change:findPlatformOfCars("TA", change.next) == nil)
	assert(change:findPlatformOfCars("T1", change.next) == nil, "not on a parking track")
end)

T.finish()
