-- A train whose timetable is issued again keeps its plan, a train which has come onto another track of its station departs from there,
-- and no route is set behind a train which has passed the semaphore it starts from.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
-- Whether the next station has a place to wait on is tested in `test_waiting_room_ahead.lua`.
---@diagnostic disable-next-line: duplicate-set-field, invisible
DispatcherTrain.findWaitingRoomAhead = function() return nil end

-- Station X with tracks 1-3 (st1-st3), entered from exitW through the track inW behind its entrance semaphore, and left through exitE.
-- `occupant`: track ID -> timetable on it, `entered`: track ID -> the change when the front of the train has entered it,
-- `via`: track ID -> another track the best routes to it go over, `noWayOn`: track ID -> true if the next step cannot be reached from it.
local occupant, entered, via, noWayOn, routes, notifications, head
local function tile(trackID, stationTrack)
	return {
		trackID = trackID, stationTrack = stationTrack,
		getLocation = function() return trackID end,
		isSceneryEnd = function() return false end,
		getTrack = function()
			return {occupied = occupant[trackID] ~= nil, reserved = false, getTimetable = function() return occupant[trackID] end}
		end,
	}
end
local exitW, exitE = tile("exitW"), tile("exitE")
exitE.warpID = "E"
local st1, st2, st3 = tile("st1", "1"), tile("st2", "2"), tile("st3", "3")
local station = {tracks = {["1"] = st1, ["2"] = st2, ["3"] = st3}, platforms = {}}
local schematic = {
	shortcut = "TEST",
	index = T.index({
		stations = {X = station},
		getTrack = function(_, id) return {stationID = id:sub(1, 2) == "st" and "X" or nil} end,
		semaphoresBeforeEntrance = {},
	}),
	pathfind = function(_, from, to)
		local trackList = from == "exitW" and {"inW", to} or {to}
		local tracks = {}
		for _, id in ipairs(trackList) do tracks[id] = true end
		if via[to] then tracks[via[to]] = true end
		return {{semaphore = "S_" .. from, route = from .. "->" .. to, speed = 100, trackList = trackList, tracks = tracks}}
	end,
	setRoute = function(_, route)
		local itineraries = route.itineraries
		for _, it in ipairs(itineraries) do table.insert(routes, it.route) end
		return true, #itineraries
	end,
	doesPathExist = function(_, tiles) return not noWayOn[tiles[2].trackID] end,
}
T.routeSchematic(schematic)
local tracker = {
	getHead = function() return head end,
	isOnTrack = function(_, id, track) return track:getTimetable() == id end,
	getChange = function() return 0 end,
	hasFrontEnteredSince = function(_, _, trackID, change) return entered[trackID] ~= nil and entered[trackID] > change end,
	isElectric = function() return nil end,
	canReverse = function() return nil end,
	getCabChangeLeft = function() return nil end,
}
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end}
_Obj = {trainTracker = tracker, getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end, getTrackHold = function() return nil end, setRoutes = require("lua.Dispatcher.SetRoutes")(), getSemaphore = function() return nil end}
-- The way out of the schematic is found by the final station: exitE for B, none for another one. It is tested in `test_registration.lua`.
DispatcherTrain.getExitTile = function(self) return self.timetable.stations[#self.timetable.stations].name == "B" and exitE or nil end
_Com = {notify = function(_, text) table.insert(notifications, tostring(text)) end}

---Returns a timetable of train R1 from A through station X (track `track`, a stop from 10:10 to 10:15) to B.
local function timetable(track)
	return {id = "R1", stations = {
		{name = "A", departure = Time.hm(9, 50)},
		{name = "X", track = track, arrival = Time.hm(10, 10), departure = Time.hm(10, 15)},
		{name = "B", track = "1", arrival = Time.hm(10, 40)},
	}}
end

---Returns train R1 coming from exitW, planned to stop on track 1 of station X and to leave through exitE, at the given step.
local function newTrain(step)
	occupant, entered, via, noWayOn, routes, notifications, head = {}, {}, {}, {}, {}, {}, nil
	_CurrentTime = Time.hm(10, 0)
	local t = timetable("1")
	local train = DispatcherTrain(schematic, t)
	train.steps = {{tile = exitW}, {tile = st1, entry = t.stations[2]}, {tile = exitE}}
	train.step = step
	-- Overtaking is tested in `test_overtaking.lua`.
	train.overtakingDecided = true
	return train
end

T.test("a timetable issued again moves the stops whose route is not set yet to its tracks", function()
	local train = newTrain(1)
	local new = timetable("2")
	assert(train:adoptTimetable(new) == true)
	assert(train.timetable == new and train.steps[2].entry == new.stations[2])
	assert(train.steps[2].tile == st2, "the route into the stop is not set yet: " .. train.steps[2].tile.trackID)
	-- The route into the stop is set: the train goes where it leads.
	train = newTrain(2)
	assert(train:adoptTimetable(timetable("2")) == true and train.steps[2].tile == st1)
	-- The route into the stop is set in part.
	train = newTrain(1)
	train.steps[1].resumeSemaphore = "S_inW"
	assert(train:adoptTimetable(timetable("2")) == true and train.steps[2].tile == st1)
	-- The new track does not lead on, or is not there.
	train = newTrain(1)
	noWayOn.st2 = true
	assert(train:adoptTimetable(timetable("2")) == true and train.steps[2].tile == st1)
	train = newTrain(1)
	assert(train:adoptTimetable(timetable("9")) == true and train.steps[2].tile == st1)
end)

T.test("a timetable issued again with other stops here or another way out is not taken in", function()
	local train = newTrain(2)
	local old = train.timetable
	local passing = timetable("1")
	passing.stations[2].arrival = nil
	assert(train:adoptTimetable(passing) == false and train.timetable == old)
	local other = timetable("1")
	other.stations[3].name = "C"
	assert(train:adoptTimetable(other) == false and train.timetable == old, "the way out leads elsewhere")
	-- Another track of the final station does not matter if the way out stays.
	other = timetable("1")
	other.stations[3].track = "2"
	assert(train:adoptTimetable(other) == true and train.timetable == other)
	train = newTrain(2)
	old = train.timetable
	local more = timetable("1")
	table.insert(more.stations, 3, {name = "X", track = "1", arrival = Time.hm(10, 30), departure = Time.hm(10, 32)})
	assert(train:adoptTimetable(more) == false and train.timetable == old)
end)

T.test("a train which has come onto another track of its station departs from there", function()
	local train = newTrain(2)
	head, occupant.st2 = {track = "st2"}, "R1"
	_CurrentTime = Time.hm(10, 15)
	train:dispatch()
	assert(train.steps[2].tile == st2 and routes[1] == "st2->exitE", tostring(routes[1]))
	assert(#notifications == 1 and notifications[1]:find("track 2 of station X instead of track 1", 1, true), notifications[1])
end)

T.test("a train going over another track of its station on its way, or standing on its own track too, is not moved", function()
	local train = newTrain(2)
	head, occupant.st2, via.st1 = {track = "st2"}, "R1", "st2"
	_CurrentTime = Time.hm(10, 15)
	train:dispatch()
	assert(train.steps[2].tile == st1 and #routes == 0 and #notifications == 0, table.concat(routes, ","))
	train = newTrain(2)
	head, occupant.st2, occupant.st1 = {track = "st2"}, "R1", "R1"
	train:dispatch()
	assert(train.steps[2].tile == st1 and #notifications == 0)
end)

T.test("no route is set behind a train which has passed the semaphore it starts from since its plan has been made", function()
	local train = newTrain(1)
	entered.inW = 5
	train:dispatch()
	assert(#routes == 0 and train.step == 2, table.concat(routes, ","))
	assert(#notifications == 1 and notifications[1]:find("passed semaphore S_exitW", 1, true), notifications[1])
	-- It is followed onto the track where it stops.
	head, occupant.st3 = {track = "st3"}, "R1"
	_CurrentTime = Time.hm(10, 15)
	train:dispatch()
	assert(train.steps[2].tile == st3 and routes[1] == "st3->exitE", tostring(routes[1]))
	-- A track entered before the plan has been made does not count.
	train = newTrain(1)
	entered.inW = 5
	train.plannedChange = 5
	train:dispatch()
	assert(routes[1] == "exitW->st1" and train.step == 2, tostring(routes[1]))
end)

T.test("a train which has come into the station by a route set before its plan is not held on its first step", function()
	-- E.g. the plans have been made again when a track has been closed, while the train was on its way on the route set for its plan before.
	local train = newTrain(1)
	train.approachExit, train.entered = "W", true
	entered.inW, head, occupant.st1 = 5, {track = "st1"}, "R1"
	train:dispatch()
	assert(train.step == 2 and #routes == 0, table.concat(routes, ","))
	assert(#notifications == 1 and notifications[1]:find("passed semaphore S_exitW", 1, true), notifications[1])
	-- It departs from there. No other train leaves first, see `test_leaving_first.lua`.
	---@diagnostic disable-next-line: invisible
	train.getTrainLeavingFirst = function() return nil end
	_CurrentTime = Time.hm(10, 15)
	train:dispatch()
	assert(routes[1] == "st1->exitE", tostring(routes[1]))
end)

T.finish()
