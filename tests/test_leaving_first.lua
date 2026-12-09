-- A train leaving first: the route of a train coming in is not set while another train of the station needs a track of it, and leaves
-- before the train coming in arrives: a train standing there, ready to leave, or one whose timetable ends there and which turns around.
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
_Log = {write = function() end}
local DispatcherTrain = require("lua.DispatcherTrain")
local TrainWays = require("lua.TrainWays")
local LineTraffic = require("lua.LineTraffic")
local ReturnTimetables = require("lua.ReturnTimetables")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

---Returns a stand-in route over the given tracks.
local function route(...)
	local tracks = {}
	for i, trackID in ipairs({...}) do
		tracks[trackID] = true
	end
	return {getTracks = function() return tracks end}
end

---Returns a stand-in train of the station, which leaves by the given route at the given time, or does not leave if no route is given.
local function leaving(way, departure)
	return {steps = {}, getWayLeaving = function() return way, departure end}
end

-- A1 comes in through the exit W at 40 km/h, the given number of semaphores before its entrance semaphore: 1.3 km and 117 s each, the entrance
-- semaphore too.
---@type integer?
local distance = 9
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getDistanceToEntrance = function() return distance end
local dispatcher = {trains = {}}
local schematic = {shortcut = "ST", dispatcher = dispatcher}
local timetable = {id = "A1", getRunningTime = function(_, km) return km / 40 * 3600 end}
local train = DispatcherTrain(schematic, timetable)
train.approachExit = "W"
dispatcher.trains.A1 = train

---Sets the trains of the station besides A1.
local function others(trains)
	dispatcher.trains = {A1 = train}
	for id, other in pairs(trains) do
		dispatcher.trains[id] = other
	end
end

T.test("a train coming in waits while a train of the station leaves first by a track of its route", function()
	distance = 9
	others({B1 = leaving(route("T1", "X1"), _CurrentTime)})
	local id, departure = train:getTrainLeavingFirst(route("X1", "X2"))
	assert(id == "B1" and departure and departure:getInt() == _CurrentTime:getInt(), tostring(id))
	-- A late train leaves now.
	others({B1 = leaving(route("T1", "X1"), Time.hm(9, 50))})
	id, departure = train:getTrainLeavingFirst(route("X1", "X2"))
	assert(id == "B1" and departure and departure:getInt() == _CurrentTime:getInt())
end)

T.test("it does not wait for a train leaving by other tracks, or after it comes in, or too close to it, or waiting for it", function()
	distance = 9 -- it comes in after 1170 s
	others({B1 = leaving(route("T1", "X1"), _CurrentTime)})
	assert(train:getTrainLeavingFirst(route("X2", "X3")) == nil, "no track in common")
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 20 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it leaves after A1 comes in")
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 1170 - 119)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it would clear the track less than a minute before A1 comes in")
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 1170 - 120)})
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "just in time")
	local waitingForA1 = leaving(route("T1", "X1"), _CurrentTime)
	waitingForA1.steps = {{hold = {by = "A1"}}}
	others({B1 = waitingForA1})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it waits to let A1 pass")
	others({B1 = leaving(nil, nil)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it does not leave")
end)

T.test("only the routes of a train still coming are held", function()
	others({B1 = leaving(route("X1"), _CurrentTime)})
	train.entered = true
	assert(train:getTrainLeavingFirst(route("X1")) == nil)
	train.entered = false
	distance = nil
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "its distance is not known")
	distance = 9
end)

T.test("a train leaves onto a blockade only if it is set its way, or can be turned so", function()
	local traffic = LineTraffic()
	local free, reserved = true, false
	local blockade = {closed = false, direction = BlockadeDirection.FORWARD, bidirectional = true,
		isFree = function() return free end, getEntryTrack = function() return {reserved = reserved} end}
	assert(traffic:canEnter(blockade, BlockadeDirection.FORWARD), "set its way")
	assert(traffic:canEnter(blockade, BlockadeDirection.BACKWARD), "free: turned")
	free = false
	assert(not traffic:canEnter(blockade, BlockadeDirection.BACKWARD), "a train goes the other way on it")
	assert(traffic:canEnter(blockade, BlockadeDirection.FORWARD), "following it")
	free, reserved = true, true
	assert(not traffic:canEnter(blockade, BlockadeDirection.BACKWARD), "a route from the other end")
	blockade.bidirectional, reserved = false, false
	assert(not traffic:canEnter(blockade, BlockadeDirection.BACKWARD), "only the other way")
	blockade.closed = true
	assert(not traffic:canEnter(blockade, BlockadeDirection.FORWARD), "closed")
end)

-- R1 ends at D at 10:20, and turns around.
local function finishing()
	return {id = "R1", category = "R", stations = {{name = "A"}, {name = "D", track = "1", arrival = Time.hm(10, 20)}},
		data = {category = "R", ["return"] = true, stations = {{name = "A", track = "2"}, {name = "D", track = "1", travelTime = 20}}}}
end

T.test("a train turning around is expected to leave after its time to turn around, or now if it comes late", function()
	_Obj = {trainTracker = {canReverse = function() return true end}}
	_CurrentTime = Time.hm(10, 0)
	assert(ReturnTimetables.predictStart(finishing()):str() == "10:30", "10 minutes for a cab change")
	_CurrentTime = Time.hm(10, 45)
	assert(ReturnTimetables.predictStart(finishing()):str() == "10:45", "late: now")
	_CurrentTime = Time.hm(10, 0)
	local preview = ReturnTimetables.preview(finishing())
	assert(preview.id == "R0" and preview.stations[1].name == "D" and preview.stations[2].name == "A" and preview.stations[2].track == "2")
end)

T.test("a train turning around stays with its dispatcher until it gets its return timetable", function()
	local timetable = finishing()
	timetable.stations[2].arrivalAct = Time.hm(10, 20)
	timetable.isFinished = function() return true end
	local done = false
	_Obj = {
		getTimetable = function() return timetable end,
		returnTimetables = {isDone = function() return done end},
		trainTracker = {isOnSchematic = function() return true end},
	}
	local finished = DispatcherTrain(schematic, timetable)
	assert(finished:getRemovalReason() == nil, "it waits for its return timetable")
	done = true
	assert(finished:getRemovalReason() == "its timetable is finished")
end)

T.finish()
