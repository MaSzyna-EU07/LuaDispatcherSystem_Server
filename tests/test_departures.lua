-- Dispatching by the timetable: the route out of a station is set only when the train stands there, shortly before its departure.
local T = dofile("tests/helper.lua")
-- The trains on a track are the ones the track mock gives; finding a train by its wagons is tested in `test_wagons.lua`.
require("lua.main_utils")
local Time = require("lua.core.Time")
local Dispatcher = require("lua.Dispatcher")
local DispatcherTrain = require("lua.DispatcherTrain")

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
_Obj = {trainTracker = T.simpleTrainTracker(), getRunAround = function() return nil end, getParking = function() return nil end, getSemaphore = function() return nil end}
_Com = T.noop()

local function entry(name, arrival, departure)
	return {name = name, arrival = arrival, departure = departure}
end
---Registers a train with the given steps (track ID and timetable entry pairs) and returns its timetable.
local function train(dispatcher, id, steps, stations)
	local timetable = {id = id, stations = stations}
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
	local timetable = {id = "R6", stations = {stop, entry("B", Time.hm(10, 30))}, isFinished = function() return false end}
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
	local timetable = {id = "R7", stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end}
	d:registerTrain(tile("exitW"), timetable)
	schematic.doesPathExist = reachable
	local steps = d.trains.R7.steps
	assert(#steps == 2 and steps[2].tile.trackID == "st1", "steps: " .. #steps)
end)

T.test("a train is dispatched only up to the step before a tile without a track", function()
	local d = newDispatcher()
	schematic.index.stations = {X = {tracks = {["1"] = tile("st1", "X")}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile(nil) end
	local timetable = {id = "R8", stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end}
	d:registerTrain(tile("exitW"), timetable)
	local steps = d.trains.R8.steps
	assert(#steps == 2 and steps[2].tile.trackID == "st1", "steps: " .. #steps)
end)

T.test("a train coming from a tile without a track keeps only that step and is not dispatched", function()
	local d = newDispatcher()
	schematic.index.stations = {X = {tracks = {["1"] = tile("st1", "X")}, platforms = {}}}
	DispatcherTrain.getExitTile = function() return tile("exitE") end
	local timetable = {id = "R9", stations = {entry("X", Time.hm(10, 0), Time.hm(10, 5)), entry("B", Time.hm(10, 30))}, isFinished = function() return false end}
	d:registerTrain(tile(nil), timetable)
	local train = d.trains.R9
	assert(#train.steps == 1, "steps: " .. #train.steps)
	train:dispatch()
	assert(routes() == "", routes())
end)

T.finish()
