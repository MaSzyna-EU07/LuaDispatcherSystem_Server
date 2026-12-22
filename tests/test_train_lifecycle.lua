-- The life of a train in a dispatcher: registered when approaching or standing, removed when it has left, did not come, or got a new timetable.
local T = dofile("tests/helper.lua")
-- The trains on a track are the ones the track mock gives; finding a train by its wagons is tested in `test_wagons.lua`.
require("lua.main_utils")
local Time = require("lua.core.Time")
local Dispatcher = require("lua.Dispatcher.Dispatcher")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
-- Whether the next station has a place to wait on is tested in `test_waiting_room_ahead.lua`.
---@diagnostic disable-next-line: duplicate-set-field, invisible
DispatcherTrain.findWaitingRoomAhead = function() return nil end

-- A schematic with two exits (W, E) and one station track between them: exitW -> st1 -> exitE.
local tracks, timetables, semaphores, approaching, notifications = {}, {}, {}, {}, {}
local function tile(trackID, extra)
	local t = {trackID = trackID, getLocation = function() return trackID end, getTrack = function() return tracks[trackID] end, isSceneryEnd = function() return false end}
	for k, v in pairs(extra or {}) do t[k] = v end
	return t
end
local exitW, exitE = tile("exitW", {warpID = "W"}), tile("exitE", {warpID = "E"})
local station = tile("st1", {stationName = "X", stationTrack = "1"})
local routes
local schematic = {
	shortcut = "TEST", name = "Test",
	index = T.index({
		hasControllableSemaphores = true,
		tracks = {exitW = {}, st1 = {stationID = "X"}, exitE = {}},
		exits = {W = exitW, E = exitE},
		stations = {X = {tracks = {["1"] = station}, platforms = {}}},
		semaphoresBeforeEntrance = {},
		assertGetExit = function(self, id) return self.exits[id] end,
		getTrack = function(self, id) return self.tracks[id] end,
	}),
	pathfind = function(_, from, to) return {{semaphore = "S_" .. from, route = from .. "->" .. to, speed = 100, trackList = {}}} end,
	setRoute = function(_, route)
		local itineraries = route.itineraries
		for _, it in ipairs(itineraries) do
			table.insert(routes, it.route)
			semaphores[it.semaphore].stop = false
		end
		return true, #itineraries
	end,
	doesPathExist = function() return true end,
}
T.routeSchematic(schematic)
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end, getSchematicForStation = function() return nil end}
_Obj = {
	getTimetable = function(_, id) return timetables[id] end,
	getTrack = function(_, id) return tracks[id] end,
	getSemaphore = function(_, id) return semaphores[id] end,
	trainTracker = T.simpleTrainTracker(),
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end, setRoutes = require("lua.Dispatcher.SetRoutes")(),
	getTrackHold = function() return nil end,
}
_API = {trainGetName = function(_, vehicle) return vehicle.timetable end}
_Com = {notify = function(_, text) table.insert(notifications, tostring(text)) end, setTrainStatus = function() end}

local dispatcher
local function reset()
	routes, notifications, approaching, timetables = {}, {}, {}, {}
	for _, id in ipairs({"exitW", "st1", "exitE"}) do
		tracks[id] = {id = id, vehicles = {}, getTimetable = function(self)
			for vehicle in pairs(self.vehicles) do return vehicle.timetable end
		end}
		semaphores["S_" .. id] = {isStop = function(self) return self.stop end, stop = true, showsOnlySubstitute = function() return false end}
	end
	dispatcher = setmetatable({schematic = schematic, trains = {}, sentStatuses = {}}, {__index = Dispatcher})
	schematic.dispatcher = dispatcher
	dispatcher.getApproachingTrainTimetableForExit = function(_, exitTile) return approaching[exitTile.warpID] end
	-- Whether the way of a train leads in through an exit is tested in `test_registration.lua`.
	dispatcher.isComingThrough = function() return true end
	DispatcherTrain.getExitTile = function() return exitE end
end
---Creates a timetable stopping at X from 10:20 to 10:25, or passing it without a stop.
local function timetable(id, stop)
	local entry = {name = "X", arrival = stop and Time.hm(10, 20) or nil, departure = stop and Time.hm(10, 25) or Time.hm(10, 20)}
	local t = {id = id, currentStation = 1, stations = {{name = "A", departure = Time.hm(10, 0)}, entry, {name = "B", arrival = Time.hm(10, 40)}}}
	t.isFinished = function(self) return self.stations[3].arrivalAct ~= nil end
	t.getPriority = function() return 2 end
	timetables[id] = t
	return t
end
local function place(trackID, vehicle) tracks[trackID].vehicles = vehicle and {[vehicle] = 1} or {} end

T.test("a stopping train stays until it has left the schematic", function()
	reset()
	timetable("R1", true)
	local v = {timetable = "R1"}
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R1"
	dispatcher:tick()
	assert(dispatcher.trains.R1 and table.concat(routes, ",") == "exitW->st1", table.concat(routes, ","))
	-- Entering: no longer seen approaching, but on the schematic.
	approaching.W = nil
	place("exitW", v)
	dispatcher:tick()
	assert(dispatcher.trains.R1 and dispatcher.trains.R1.entered)
	place("exitW"); place("st1", v)
	_CurrentTime = Time.hm(10, 24)
	dispatcher:tick()
	assert(table.concat(routes, ",") == "exitW->st1,st1->exitE" and dispatcher.trains.R1.step == 3)
	place("st1"); place("exitE", v)
	dispatcher:tick()
	assert(dispatcher.trains.R1, "still on the exit track")
	place("exitE")
	dispatcher:tick()
	assert(dispatcher.trains.R1 == nil, "left the schematic")
	assert(#notifications == 0)
end)

T.test("a train needs its tracks when expected here while far away, even with its routes set ahead, at once when near or on the schematic, and its way out only at its departure", function()
	reset()
	local TrainWays = require("lua.core.TrainWays")
	local getDistance = TrainWays.getDistanceToEntrance
	local distance = 5
	---@diagnostic disable-next-line: duplicate-set-field
	TrainWays.getDistanceToEntrance = function() return distance end
	local t = timetable("R6", true)
	t.getDelay = ServerTimetable.getDelay
	-- Its routes have been set ahead up to X: its step is X, though it has not come yet.
	local train = setmetatable({schematic = schematic, timetable = t, step = 2, steps = {{tile = exitW}, {tile = station, entry = t.stations[2]}, {tile = exitE}},
		entered = false, approachExit = "W", getRouteTracks = function() return {} end}, {__index = DispatcherTrain})
	_CurrentTime = Time.hm(10, 0)
	assert(train:getNeededIn("st1") == 20 * 60, "its arrival at X at 10:20")
	assert(train:getNeededIn("exitE") == 24 * 60, "its way out, a minute before its departure at 10:25")
	t.stations[1].departureAct = Time.hm(10, 4)
	assert(train:getNeededIn("st1") == 24 * 60, "4 minutes late")
	distance = 1
	assert(train:getNeededIn("st1") == 0, "near")
	assert(train:getNeededIn("exitE") == 24 * 60)
	-- At X, it waits for its departure at 10:25: its route out is set a minute before.
	train.entered = true
	_CurrentTime = Time.hm(10, 21)
	assert(train:getNeededIn("exitE") == 3 * 60, train:getNeededIn("exitE"))
	assert(train:getNeededIn("st1") == 0)
	TrainWays.getDistanceToEntrance = getDistance
end)

T.test("a passing train dispatched before it arrives is not removed until it has left", function()
	reset()
	timetable("R2", false)
	local v = {timetable = "R2"}
	approaching.W = "R2"
	dispatcher:tick()
	assert(table.concat(routes, ",") == "exitW->exitE", table.concat(routes, ","))
	dispatcher:tick()
	assert(dispatcher.trains.R2 and #routes == 1, "kept while approaching, nothing planned again")
	approaching.W = nil
	place("exitW", v)
	dispatcher:tick()
	place("exitW")
	dispatcher:tick()
	assert(dispatcher.trains.R2 == nil)
end)

T.test("a train out of sight for a moment stays, a train which does not come is removed after a while", function()
	reset()
	timetable("R3", true)
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R3"
	dispatcher:tick()
	assert(dispatcher.trains.R3)
	-- No route is held for it, so only the time matters here.
	semaphores.S_exitW.stop = true
	-- Out of sight for a moment, e.g. between two controlled tracks.
	approaching.W = nil
	_CurrentTime = Time.hm(10, 11)
	dispatcher:tick()
	assert(dispatcher.trains.R3, "removed too early")
	-- Seen again: the time starts over.
	approaching.W = "R3"
	dispatcher:tick()
	approaching.W = nil
	_CurrentTime = Time.hm(10, 12)
	dispatcher:tick()
	assert(dispatcher.trains.R3, "the time must start over when the train is seen again")
	_CurrentTime = Time.hm(10, 13)
	dispatcher:tick()
	assert(dispatcher.trains.R3 == nil and #notifications == 0, "not seen for 2 minutes")
end)

T.test("a train which does not come stays while a route is set for it", function()
	reset()
	timetable("R9", true)
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R9"
	dispatcher:tick()
	approaching.W = nil
	_CurrentTime = Time.hm(10, 20)
	dispatcher:tick()
	assert(dispatcher.trains.R9, "a train with a route set must stay")
	-- The route is canceled: the train is removed, and there is nothing to report.
	semaphores.S_exitW.stop = true
	dispatcher:tick()
	assert(dispatcher.trains.R9 == nil and #notifications == 0)
end)

T.test("leaving with unfinished steps is an error only if routes have been set for the train", function()
	reset()
	local t = timetable("R8", true)
	local train = DispatcherTrain(schematic, t)
	train.steps, train.entered = {{tile = exitW}, {tile = exitE}}, true
	local reason, early = train:getRemovalReason()
	assert(tostring(reason) == "it has left the schematic" and early == false, "nothing could be set here, e.g. on a line")
	train.routesSet = true
	reason, early = train:getRemovalReason()
	assert(early == true)
end)

T.test("a train which does not come is removed with an error only if some of its routes have been set", function()
	reset()
	local t = timetable("R7", true)
	local train = DispatcherTrain(schematic, t)
	_CurrentTime = Time.hm(10, 10)
	train.steps, train.approachExit, train.lastSeenApproaching = {{tile = exitW}}, "W", Time.hm(10, 0):getInt()
	local reason, early = train:getRemovalReason()
	assert(tostring(reason) == "it is no longer approaching exit W" and early == false, "a plan of one step has nothing to dispatch")
	train.steps = {{tile = exitW}, {tile = exitE}}
	reason, early = train:getRemovalReason()
	assert(reason and early == false, "no route has been set for it, e.g. it has gone away for a while")
	-- A route has been set for it, and its semaphore displays a stop signal again.
	train.routesSet = true
	reason, early = train:getRemovalReason()
	assert(reason and early == true)
end)

T.test("a timetable issued again with the same stops here is taken in, and the train keeps its plan and its routes", function()
	reset()
	local old = timetable("R4", true)
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R4"
	dispatcher:tick()
	local train = dispatcher.trains.R4
	assert(train.step == 2 and #routes == 1)
	local new = timetable("R4", true)
	assert(new ~= old)
	dispatcher:tick()
	assert(dispatcher.trains.R4 == train and train.timetable == new, "the same plan, with the new timetable")
	assert(train.step == 2 and train.steps[2].entry == new.stations[2], "the stop is the entry of the new timetable")
	assert(#notifications == 0 and #routes == 1, "nothing reported, and the route is not set again")
end)

T.test("a timetable issued again with other stops here gets a new plan right away", function()
	reset()
	local old = timetable("R4", true)
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R4"
	dispatcher:tick()
	-- The train passes X now, without a stop.
	local new = timetable("R4", false)
	assert(new ~= old)
	dispatcher:tick()
	assert(dispatcher.trains.R4 and dispatcher.trains.R4.timetable == new, "planned again with the new timetable")
	assert(#notifications == 1 and notifications[1]:find("S_exitW", 1, true), "the route set for the old plan is reported")
end)

T.test("a train whose timetable does not exist is removed", function()
	reset()
	timetable("R7", true)
	_CurrentTime = Time.hm(10, 10)
	approaching.W = "R7"
	dispatcher:tick()
	timetables.R7 = nil
	local reason, early = dispatcher.trains.R7:getRemovalReason()
	assert(tostring(reason) == "its timetable does not exist" and early == true, tostring(reason))
	dispatcher:tick()
	assert(dispatcher.trains.R7 == nil and #notifications == 1)
end)

T.test("a train coming back after leaving is planned again", function()
	reset()
	timetable("R5", false)
	local v = {timetable = "R5"}
	approaching.W = "R5"
	dispatcher:tick()
	approaching.W = nil
	place("exitW", v)
	dispatcher:tick()
	place("exitW")
	dispatcher:tick()
	assert(dispatcher.trains.R5 == nil)
	approaching.E = "R5"
	dispatcher:tick()
	assert(dispatcher.trains.R5 and dispatcher.trains.R5.approachExit == "E")
end)

T.test("a finished timetable removes the train", function()
	reset()
	local t = timetable("R6", true)
	local v = {timetable = "R6"}
	place("st1", v)
	_CurrentTime = Time.hm(10, 0)
	dispatcher:tick()
	assert(dispatcher.trains.R6 and dispatcher.trains.R6.entered == false)
	t.stations[3].arrivalAct = Time.hm(10, 40)
	dispatcher:tick()
	assert(dispatcher.trains.R6 == nil and #notifications == 0)
end)

T.finish()
