-- Dispatching by the timetable: the route out of a station is set only when the train stands there, shortly before its departure.
local T = dofile("tests/helper.lua")
-- The trains on a track are the ones the track mock gives; finding a train by its wagons is tested in `test_wagons.lua`.
require("lua.main_utils")
local Time = require("lua.core.Time")
local Dispatcher = require("lua.Dispatcher.Dispatcher")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
-- No station is on another schematic of the map.
_MapIndex = {getSchematicForStation = function() return nil end}

-- Tracks and who is standing on them.
local occupants = {}
local function tile(trackID, station)
	return {
		trackID = trackID, stationName = station,
		getLocation = function() return trackID end,
		getTrack = function() return {getTimetable = function() return occupants[trackID] end} end,
	}
end
local stationTracks = {st1 = "X", st2 = "Y"}
local dispatched
local schematic = {
	shortcut = "TEST",
	index = {
		getTrack = function(_, id) return {stationID = stationTracks[id]} end,
		getThroughTracks = function() return {} end,
		stations = {},
	},
	pathfind = function(_, from, to) return {{route = from .. "->" .. to, speed = 100, trackList = {}}} end,
	setRoute = function(_, route) table.insert(dispatched, route.itineraries[1].route) return true, route:count() end,
	doesPathExist = function() return true end,
}
T.routeSchematic(schematic)
-- The shunting locomotives the trains wait for, see `Objects:getShuntingHold()`.
local shuntingHolds = {}
_Obj = {trainTracker = T.simpleTrainTracker(), getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function(_, id) return shuntingHolds[id] end, getTrackHold = function() return nil end, getSemaphore = function() return nil end}
_Com = T.noop()

local function entry(name, arrival, departure)
	return {name = name, arrival = arrival, departure = departure}
end
---Registers a train with the given steps (track ID and timetable entry pairs) and returns its timetable.
local function train(dispatcher, id, steps, stations)
	local timetable = {id = id, currentStation = 1, stations = stations, hasReversalsToGive = function() return false end}
	local t = DispatcherTrain(dispatcher.schematic, timetable)
	for _, s in ipairs(steps) do
		table.insert(t.steps, {tile = tile(s[1], stationTracks[s[1]]), entry = s[2]})
	end
	dispatcher.trains[id] = t
	return timetable
end
local function newDispatcher()
	dispatched, occupants = {}, {}
	return setmetatable({schematic = schematic, trains = {}}, {__index = Dispatcher})
end
local function at(h, m) _CurrentTime = Time.hm(h, m) end
local function routes() return table.concat(dispatched, ",") end

T.test("the route out is set only when the train stands there and 1 minute before the departure", function()
	local d = newDispatcher()
	local stop = entry("X", Time.hm(10, 20), Time.hm(10, 25))
	local tt = train(d, "R1", {{"exitW"}, {"st1", stop}, {"exitE"}}, {entry("A", Time.hm(10, 0), Time.hm(10, 1)), stop})
	at(10, 10)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1" and d.trains.R1.step == 2, "only the entry route, the train is not there yet: " .. routes())
	occupants.st1 = "R1"
	at(10, 23)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1", "too early: " .. routes())
	at(10, 24)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->exitE" and d.trains.R1.step == 3, routes())
end)

T.test("a train waiting for the cars a shunting locomotive brings to it gets no route out, and says so", function()
	local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
	local d = newDispatcher()
	local stop = entry("X", Time.hm(10, 20), Time.hm(10, 25))
	local tt = train(d, "R3", {{"exitW"}, {"st1", stop}, {"exitE"}}, {entry("A", Time.hm(10, 0), Time.hm(10, 1)), stop})
	occupants.st1 = "R3"
	at(10, 30)
	shuntingHolds.R3 = "SM42-550"
	d.trains[tt.id]:dispatch()
	local status = assert(d.trains[tt.id].status)
	assert(routes() == "" and status.reason == TrainWaitReason.SHUNTING and status.by == "SM42-550", routes())
	shuntingHolds.R3 = nil
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->exitE", routes())
end)

T.test("a delayed train gets the route out as soon as it stands on the track", function()
	local d = newDispatcher()
	local stop = entry("X", Time.hm(10, 20), Time.hm(10, 25))
	local tt = train(d, "R2", {{"exitW"}, {"st1", stop}, {"exitE"}}, {entry("A", Time.hm(10, 0), Time.hm(10, 1)), stop})
	at(10, 26)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1", "another train on the track must not count: " .. routes())
	occupants.st1 = "OTHER"
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1")
	occupants.st1 = "R2"
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->exitE", routes())
end)

T.test("a stop without a stopping time is passed through", function()
	local d = newDispatcher()
	local pass = entry("X", Time.hm(10, 20), Time.hm(10, 20))
	local tt = train(d, "R3", {{"exitW"}, {"st1", pass}, {"exitE"}}, {entry("A", Time.hm(10, 0), Time.hm(10, 1)), pass})
	at(10, 0)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->exitE", routes())
end)

T.test("the first station waits for the departure even without a stopping time", function()
	local d = newDispatcher()
	local first = entry("X", Time.hm(10, 0), Time.hm(10, 0))
	local tt = train(d, "R4", {{"st1", first}, {"exitE"}}, {first, entry("B", Time.hm(10, 30))})
	occupants.st1 = "R4"
	at(9, 50)
	d.trains[tt.id]:dispatch()
	assert(routes() == "", routes())
	at(9, 59)
	d.trains[tt.id]:dispatch()
	assert(routes() == "st1->exitE", routes())
end)

T.test("a train which changes its direction on its way gets the marks of it right before it leaves its first track, once", function()
	local d = newDispatcher()
	local first = entry("X", Time.hm(10, 0), Time.hm(10, 0))
	local tt = train(d, "R13", {{"st1", first}, {"exitE"}}, {first, entry("B", Time.hm(10, 30), Time.hm(10, 40)), entry("C", Time.hm(11, 0))})
	local pending = true
	tt.hasReversalsToGive = function() return pending end
	local given = {}
	local TrainCommands = require("lua.Dispatcher.TrainCommands")
	local giveReversals = TrainCommands.giveReversals
	---@diagnostic disable-next-line: duplicate-set-field
	TrainCommands.giveReversals = function(track, timetable) table.insert(given, timetable.id) pending = false return true end
	occupants.st1 = "R13"
	at(9, 50)
	d.trains[tt.id]:dispatch()
	assert(#given == 0 and routes() == "", "not before the departure")
	at(9, 59)
	d.trains[tt.id]:dispatch()
	d.trains[tt.id]:dispatch()
	TrainCommands.giveReversals = giveReversals
	assert(#given == 1 and given[1] == "R13" and routes() == "st1->exitE", table.concat(given, ",") .. " " .. routes())
end)

T.test("two stops on one schematic: the train is held at the first one", function()
	local d = newDispatcher()
	local s1, s2 = entry("X", Time.hm(10, 20), Time.hm(10, 22)), entry("Y", Time.hm(10, 30), Time.hm(10, 31))
	local tt = train(d, "R5", {{"exitW"}, {"st1", s1}, {"st2", s2}, {"exitE"}}, {entry("A", nil, Time.hm(10, 0)), s1, s2})
	at(10, 25)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1", routes())
	occupants.st1 = "R5"
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->st2", routes())
	occupants.st1, occupants.st2 = nil, "R5"
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->st2", "the second stop waits for 10:30: " .. routes())
	at(10, 30)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->st2,st2->exitE", routes())
end)

T.test("a train going back from a station where it does not stop gets the way back only once it is on the station track", function()
	local d = newDispatcher()
	local pass = entry("X", nil, nil)
	local tt = train(d, "R10", {{"exitW"}, {"st1", pass}, {"exitW"}}, {entry("A", nil, Time.hm(10, 0)), pass, entry("A", Time.hm(10, 30))})
	d.trains[tt.id].steps[2].reverses = true
	at(10, 10)
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1", routes())
	occupants.st1 = "R10"
	d.trains[tt.id]:dispatch()
	assert(routes() == "exitW->st1,st1->exitW", routes())
end)

---Registers the train R12 going back from the station X with a stop there, marked with `@` in its timetable, with a train tracker which tells
---whether it can be driven from its rear end, and the train standing there. Returns the train, the run-arounds started, and the cab changes.
local function turningTrain(canReverse)
	local d = newDispatcher()
	local stop = entry("X", Time.hm(10, 10), Time.hm(10, 20))
	local tt = train(d, "R12", {{"exitW"}, {"st1", stop}, {"exitW"}}, {entry("A", nil, Time.hm(10, 0)), stop, entry("A", Time.hm(10, 40))})
	tt.currentStation = 2
	tt.hasRunAroundAt = function(_, index) return index == 2 end
	local t = d.trains[tt.id]
	t.steps[2].reverses = true
	t.step = 2
	local runArounds, cabChanges = {}, {}
	local tracker = T.simpleTrainTracker()
	tracker.canReverse = function() return canReverse end
	tracker.startCabChange = function(_, id) table.insert(cabChanges, id) return 60 end
	tracker.getCabChangeTime = function() return 180 end
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.getHead = function() return {track = "st1"} end
	_Obj.trainTracker = tracker
	_Obj.startRunAround = function(_, track) table.insert(runArounds, track) _Obj.getRunAround = function() return {} end return true end
	occupants.st1 = "R12"
	_Ticks = 0
	at(10, 12)
	return t, runArounds, cabChanges
end

local function restoreObjects()
	_Obj.trainTracker = T.simpleTrainTracker()
	_Obj.startRunAround = nil
	_Obj.getRunAround = function() return nil end
end

T.test("a train with a locomotive going back from a station marked with @ gets the locomotive run around it there", function()
	local t, runArounds, cabChanges = turningTrain(false)
	t:dispatch()
	t:dispatch()
	assert(#runArounds == 1 and #cabChanges == 0 and routes() == "", "the run-around is started once, and no route is set: " .. routes())
	restoreObjects()
end)

T.test("a run-around at a station marked with @ which has not started, e.g. with no free way around the train, is tried again after a while, quietly", function()
	local t, runArounds = turningTrain(false)
	local quiet = {}
	_Obj.startRunAround = function(_, track, _, q) table.insert(runArounds, track) table.insert(quiet, tostring(q)) return false end
	t:dispatch()
	_Ticks = 29
	t:dispatch()
	assert(#runArounds == 1 and quiet[1] == "false", "tried again too early")
	_Ticks = 30
	t:dispatch()
	assert(#runArounds == 2 and quiet[2] == "true" and routes() == "", "not tried again quietly: " .. table.concat(quiet, ","))
	-- It starts: not tried again.
	_Obj.startRunAround = function(_, track) table.insert(runArounds, track) _Obj.getRunAround = function() return {} end return true end
	_Ticks = 60
	t:dispatch()
	_Ticks = 90
	t:dispatch()
	assert(#runArounds == 3 and t.steps[2].turnStarted, "started more than once")
	restoreObjects()
end)

T.test("a multiple unit going back from a station marked with @ changes the cab on its own there, and is told to if it has not in time", function()
	local t, runArounds, cabChanges = turningTrain(true)
	local sent = {}
	local TrainCommands = require("lua.Dispatcher.TrainCommands")
	local send = TrainCommands.send
	---@diagnostic disable-next-line: duplicate-set-field
	TrainCommands.send = function(_, command) table.insert(sent, command) return true end
	local behind = true
	---@diagnostic disable-next-line: invisible, duplicate-set-field
	t.startsBehind = function() return behind end
	_Ticks = 1000
	t:dispatch()
	assert(#cabChanges == 0 and #sent == 0 and #runArounds == 0 and routes() == "", "the cab change is waited for, without telling the driver")
	assert(t.steps[2].turnStarted and t.steps[2].ownCabChangeUntil == 1000 + 60 + 180)
	-- The driver has changed the cab: the way out starts in front of the train now.
	behind = false
	at(10, 20)
	t:dispatch()
	assert(#sent == 0 and routes() == "st1->exitW", routes())
	-- A driver who has not changed the cab in time, e.g. without a W4 of the station, is told to.
	t, runArounds, cabChanges = turningTrain(true)
	---@diagnostic disable-next-line: invisible, duplicate-set-field
	t.startsBehind = function() return true end
	_Ticks = 1000
	t:dispatch()
	_Ticks = 1000 + 239
	t:dispatch()
	assert(#sent == 0, "still waited for")
	_Ticks = 1000 + 240
	local assertGetTrack = _Obj.assertGetTrack
	_Obj.assertGetTrack = function(_, id) return {id = id} end
	t:dispatch()
	_Obj.assertGetTrack = assertGetTrack
	TrainCommands.send = send
	assert(#sent == 1 and sent[1] == "Change_direction" and #cabChanges == 1, table.concat(sent, ","))
	restoreObjects()
end)

T.test("a track where the locomotive can be run around the train is picked where it goes back, or where its timetable has a run-around", function()
	local a, b, c = entry("A", nil, Time.hm(10, 0)), entry("B", Time.hm(10, 10), Time.hm(10, 20)), entry("C", Time.hm(10, 30), nil)
	local marked = {}
	local train = {timetable = {id = "R13", stations = {a, b, c}, hasRunAroundAt = function(_, i) return marked[i] == true end}}
	local tracker = T.simpleTrainTracker()
	---@type boolean?
	local canReverse = false
	tracker.canReverse = function() return canReverse end
	_Obj.trainTracker = tracker
	local exitTile = {warpID = "W"}
	---@diagnostic disable-next-line: invisible
	local function index(entries, reverses, tile) return DispatcherTrain.getRunAroundIndex(train, entries, reverses, tile or exitTile) end
	assert(index({b, c}, true) == 2, "the last station, where it goes back")
	assert(index({b}, false) == nil, "no run-around")
	marked[2] = true
	assert(index({b, c}, false) == 1, "the station with the run-around in the timetable")
	local mapIndex = _MapIndex
	_MapIndex = {getStationForTrack = function(_, trackID) return trackID == "B1" and "B" or nil end} --[[@as MapIndex]]
	assert(index({b, c}, false, {trackID = "B1"}) == nil, "not for the train standing there already, e.g. after its run-around")
	_MapIndex = mapIndex
	assert(index({a}, true) == nil, "not where it does not stop")
	canReverse = nil
	assert(index({b, c}, true) == nil, "not if it is not known whether a cab leads it the other way")
	canReverse = true
	assert(index({b, c}, true) == nil, "not for a train which can be driven from its rear end")
	restoreObjects()
end)

T.test("only the stations of the time the train comes through the schematic are its station steps", function()
	local elsewhere = {shortcut = "ELSE"}
	local mapIndex = _MapIndex
	_MapIndex = {getSchematicForStation = function(_, name) return name == "X" and schematic or elsewhere end}
	schematic.index.stations = {X = {tracks = {}, platforms = {}}}
	local first, again = entry("X", Time.hm(10, 10), Time.hm(10, 12)), entry("X", Time.hm(10, 40), Time.hm(10, 42))
	local passing = entry("X", nil, nil)
	local timetable = {id = "R11", currentStation = 1, stations = {entry("A", nil, Time.hm(10, 0)), first, entry("B", Time.hm(10, 20), Time.hm(10, 25)), again, passing, entry("C", Time.hm(11, 0))}}
	local t = DispatcherTrain(schematic, timetable)
	local entries = t:getStationEntries(false)
	assert(#entries == 1 and entries[1] == first, "the first time")
	timetable.currentStation = 4
	entries = t:getStationEntries(false)
	assert(#entries == 1 and entries[1] == again, "the second time, without the station it passes")
	entries = t:getStationEntries(true)
	assert(#entries == 2 and entries[2] == passing, "with it, if the train goes back from here")
	_MapIndex = mapIndex
	schematic.index.stations = {}
end)

T.test("the train departing earlier is dispatched first", function()
	local d = newDispatcher()
	train(d, "LATE", {{"st1", entry("X", Time.hm(10, 0), Time.hm(10, 40))}, {"exitE"}}, {})
	train(d, "EARLY", {{"st2", entry("Y", Time.hm(10, 0), Time.hm(10, 10))}, {"exitE"}}, {})
	train(d, "COMING", {{"exitW"}, {"st1", entry("X", Time.hm(10, 20), Time.hm(10, 21))}}, {})
	train(d, "B_TIE", {{"st1", entry("X", Time.hm(10, 0), Time.hm(10, 10))}, {"exitE"}}, {})
	train(d, "NONE", {{"exitW"}, {"exitE"}}, {})
	assert(table.concat(d:getTrainOrder(), ",") == "B_TIE,EARLY,COMING,LATE,NONE", table.concat(d:getTrainOrder(), ","))
end)

T.test("a train standing on the picked station track departs from there", function()
	local d = newDispatcher()
	local stTile = tile("st1", "X")
	schematic.index.stations = {X = {tracks = {["1"] = stTile}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile("exitE") end
	local stop = entry("X", Time.hm(10, 0), Time.hm(10, 5))
	local timetable = {id = "R6", currentStation = 1, stations = {stop, entry("B", Time.hm(10, 30))}, isFinished = function() return false end, getPriority = function() return 2 end}
	d:registerTrain(tile("st1", "X"), timetable)
	local steps = d.trains.R6.steps
	assert(#steps == 2 and steps[1].entry == stop and steps[2].entry == nil, "steps: " .. #steps)
end)

T.test("no step to the exit if it cannot be reached through the picked station tracks", function()
	local d = newDispatcher()
	local stTile = tile("st1", "X")
	schematic.index.stations = {X = {tracks = {["1"] = stTile}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile("exitE") end
	local reachable = schematic.doesPathExist
	schematic.doesPathExist = function(_, tiles) return tiles[2].trackID ~= "exitE" end
	local timetable = {id = "R7", currentStation = 1, stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end, getPriority = function() return 2 end}
	d:registerTrain(tile("exitW"), timetable)
	schematic.doesPathExist = reachable
	local steps = d.trains.R7.steps
	assert(#steps == 2 and steps[2].tile.trackID == "st1", "steps: " .. #steps)
end)

T.test("a train is dispatched only up to the step before a tile without a track", function()
	local d = newDispatcher()
	schematic.index.stations = {X = {tracks = {["1"] = tile("st1", "X")}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile(nil) end
	local timetable = {id = "R8", currentStation = 1, stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end, getPriority = function() return 2 end}
	d:registerTrain(tile("exitW"), timetable)
	local steps = d.trains.R8.steps
	assert(#steps == 2 and steps[2].tile.trackID == "st1", "steps: " .. #steps)
end)

T.test("a train coming from a tile without a track keeps only that step and is not dispatched", function()
	local d = newDispatcher()
	schematic.index.stations = {X = {tracks = {["1"] = tile("st1", "X")}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile("exitE") end
	local timetable = {id = "R9", currentStation = 1, stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end, getPriority = function() return 2 end}
	d:registerTrain(tile(nil), timetable)
	local train = d.trains.R9
	assert(#train.steps == 1, "steps: " .. #train.steps)
	train:dispatch()
	assert(routes() == "", routes())
end)

T.finish()
