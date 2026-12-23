-- A train leaving first: the route of a train coming in is not set while another train of the station needs a track of it, and leaves
-- before the train coming in arrives: a train standing there, ready to leave, or one whose timetable ends there and which turns around.
-- A train standing there lets a more important train leaving soon go first, and a train waiting for its way out does not wait long
-- on a track a more important train needs, nor, if it carries no passengers, on a platform.
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
_Log = {write = function() end}
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local TrainWays = require("lua.core.TrainWays")
local LineTraffic = require("lua.Dispatcher.LineTraffic")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

---Returns a stand-in route over the given tracks.
local function route(...)
	local tracks = {}
	for i, trackID in ipairs({...}) do
		tracks[trackID] = true
	end
	return {getTracks = function() return tracks end}
end

---Returns a stand-in train of the station, which leaves by the given route at the given time, or does not leave if no route is given,
---of the given priority (2 if not given).
local function leaving(way, departure, priority)
	return {steps = {}, getWayLeaving = function() return way, departure end, timetable = {getPriority = function() return priority or 2 end}}
end

-- A1 comes in through the exit W at 40 km/h, the given number of semaphores before its entrance semaphore: 1.3 km and 117 s each, the entrance
-- semaphore too.
---@type integer?
local distance = 9
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getDistanceToEntrance = function() return distance end
-- The schematics A1 goes through before the station, `nil` if they are not known.
---@type table<Schematic, true>?
local before = nil
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getSchematicsBefore = function() return before end
local dispatcher = {trains = {}}
local schematic = {shortcut = "ST", dispatcher = dispatcher}
local timetable = {id = "A1", getRunningTime = function(_, km) return km / 40 * 3600 end, getPriority = function() return 2 end,
	stations = {{name = "H1", arrival = Time.hm(10, 5), departure = Time.hm(10, 8)}, {name = "H2", arrival = Time.hm(10, 12), departure = Time.hm(10, 14)}},
	getStoppingTime = require("lua.core.Timetable").getStoppingTime}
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

T.test("the time a train coming in stands at the stations on its way counts: a train leaving meanwhile goes first", function()
	local h1, h2 = {index = {stations = {H1 = {}}}}, {index = {stations = {H2 = {}, H3 = {}}}}
	_MapIndex = {getSchematicForStation = function(_, name) return name == "H1" and h1 or h2 end}
	distance = 9 -- it runs for 1170 s, and stands for 3 minutes at H1 and for 2 minutes at H2
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 1170)})
	before = nil
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "no stops known: it comes in after 1170 s")
	before = {[h1] = true, [h2] = true}
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "it comes in after 1470 s")
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 1470 - 119)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it would clear the track less than a minute before A1 comes in")
	-- However near it is, it does not come in before its departure from H2 at 10:14.
	distance = 2
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 12 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "two minutes before that departure")
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 13 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "a minute before that departure")
	before = {[h1] = true}
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 7 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "H2 is not before the station: it waits only at H1, until 10:08")
	-- Once it has left the stations, it is as near as it runs.
	before = {[h1] = true, [h2] = true}
	local stations = timetable.stations
	stations[1].departureAct, stations[2].departureAct = Time.hm(10, 8), Time.hm(10, 14)
	others({B1 = leaving(route("T1", "X1"), _CurrentTime + 5 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "it comes in after 351 s")
	stations[1].departureAct, stations[2].departureAct = nil, nil
	before, distance = nil, 9
end)

---Returns a train standing at the station on T1, which leaves over X1 at the given time, while its locomotive is away on another track.
local function withLocomotiveAway(departure)
	local b = DispatcherTrain({shortcut = "ST", dispatcher = dispatcher, pathfind = function(_, from, to, _, ignoreOccupied)
		assert(from == "T1" and to == "X2" and ignoreOccupied, "its best way out")
		return route("X1", "X2")
	end}, {id = "B1", getPriority = function() return 1 end})
	b.entered = true
	b.steps = {{tile = {trackID = "T1", getTrack = function() return {id = "T1"} end}, entry = {name = "S", departure = departure}}, {tile = {trackID = "X2"}}}
	return b
end

T.test("a train shunting at its stop, with its locomotive running around it, or changing its cab, leaves before a train coming in later", function()
	local shunting, runAround, cabChangeLeft = true, nil, nil
	_Obj = {holdsForTrainShunting = function() return shunting end, getRunAround = function() return runAround end,
		trainTracker = {isOnTrack = function() return false end, isElectric = function() return false end,
			getCabChangeLeft = function() return cabChangeLeft end, isOnSchematic = function() return true end}}
	others({B1 = withLocomotiveAway(_CurrentTime + 3 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "it shunts")
	assert(train:getTrainLeavingFirst(route("X3")) == nil, "no track in common")
	shunting, runAround = false, {}
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "its locomotive runs around it")
	runAround, cabChangeLeft = nil, 43
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "its driver changes the cab")
	dispatcher.trains.B1.entered = false
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "planned again only now, after its locomotive has come back")
	runAround, cabChangeLeft = {}, nil
	-- Late: it leaves as soon as it is ready, but A1 is not held up by it.
	others({B1 = withLocomotiveAway(_CurrentTime - 10 * 60)})
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "late")
	distance = 0 -- A1 comes in after 117 s
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "A1 is near: it is not held up")
	distance = 9
	-- A train standing here does not wait for it, as it is not known for how long.
	train.entered = true
	local getPriority = timetable.getPriority
	---@diagnostic disable-next-line: duplicate-set-field
	timetable.getPriority = function() return 0 end
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "A1 stands here")
	timetable.getPriority = getPriority
	train.entered = false
	runAround = nil
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "its locomotive has gone away")
end)

T.test("a train standing here lets only a more important train go first, and only one leaving soon", function()
	train.entered = true
	others({B1 = leaving(route("X1"), _CurrentTime)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "as important: the order of the dispatcher decides")
	others({B1 = leaving(route("X1"), _CurrentTime + 4 * 60, 3)})
	assert(train:getTrainLeavingFirst(route("X1")) == "B1", "more important, leaving within 5 minutes")
	others({B1 = leaving(route("X1"), _CurrentTime + 6 * 60, 3)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "not soon enough")
	others({B1 = leaving(route("X1"), _CurrentTime, 1)})
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "less important")
	train.entered = false
end)

T.test("a train coming in whose distance is not known is not held", function()
	distance = nil
	assert(train:getTrainLeavingFirst(route("X1")) == nil, "its distance is not known")
	distance = 9
end)

T.test("a train leaves onto a blockade only if it is set its way, or can be turned so", function()
	_Obj = {isOnRoute = function(_, track) return track.reserved == true end}
	local traffic = LineTraffic()
	local free, reserved = true, false
	local blockade = {id = "B", direction = BlockadeDirection.FORWARD, bidirectional = true,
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
	traffic.closed[blockade.id] = true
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
	assert(tostring(finished:getRemovalReason()) == "its timetable is finished")
end)

-- Where a train waiting for its way out waits: station ST, track 3 with a platform, track 5 with none, track 4 with one too.
local index = T.index({stations = {ST = {tracks = {["3"] = {trackID = "T3"}, ["4"] = {trackID = "T4"}, ["5"] = {trackID = "T5"}}, platforms = {["3"] = true, ["4"] = true}}}})
local timetables = {}

---Returns a train of the given priority on its way through the station without a stop, waiting for its way out at the end of track T3,
---a more important train needing the given track, and the side track it would wait on instead.
local function waiting(priority, needed, side)
	_Obj = {getTimetable = function(_, id) return timetables[id] end}
	timetables.IC9 = {getPriority = function() return 3 end}
	timetables.R9 = {getPriority = function() return 2 end}
	local w = DispatcherTrain({shortcut = "ST", name = "Station", index = index, dispatcher = {trains = {}}}, {id = "TM1", getPriority = function() return priority end})
	w.steps = {{tile = {trackID = "IN"}}, {tile = {trackID = "OUT", warpID = "E"}}}
	w.getTrainNeedingTrack = function(_, trackID) return needed[trackID] end
	w.getSideTrackTile = function() return side end
	return w
end
local partOnT3 = {count = function() return 1 end, getLastTrackOf = function() return "T3" end}

T.test("a freight train does not wait for long on a platform: it waits on a side track without one, or in front of the station", function()
	local w = waiting(1, {}, {trackID = "T5", stationTrack = "5"})
	assert(w:mayWaitAt(partOnT3) == false and #w.steps == 3 and w.steps[2].waitsForLine and w.steps[2].tile.trackID == "T5", "on track 5")
	w = waiting(1, {}, {trackID = "T4", stationTrack = "4"})
	assert(w:mayWaitAt(partOnT3) == false and #w.steps == 2, "not on another platform: in front of the station")
	w = waiting(2, {}, nil)
	assert(w:mayWaitAt(partOnT3) == true, "a passenger train may")
end)

T.test("a train gives up the track it would wait on only to a more important train, and a train stopping there waits on its track", function()
	local w = waiting(2, {T3 = "IC9"}, {trackID = "T5", stationTrack = "5"})
	assert(w:mayWaitAt(partOnT3) == false and w.steps[2].waitsForLine, "to the more important IC9")
	w = waiting(2, {T3 = "R9"}, nil)
	assert(w:mayWaitAt(partOnT3) == true, "not to R9, as important")
	w = waiting(1, {}, nil)
	w.steps[2].entry = {name = "Station"}
	assert(w:mayWaitAt(partOnT3) == true, "it stops there")
end)

T.finish()
