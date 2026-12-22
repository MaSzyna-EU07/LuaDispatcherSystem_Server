-- Another track of the station: a train is sent there when the planned track is taken.
local T = dofile("tests/helper.lua")
-- The trains on a track are the ones the track mock gives; finding a train by its wagons is tested in `test_wagons.lua`.
require("lua.main_utils")
local Time = require("lua.core.Time")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")

-- Station X with tracks 1-3 (st1-st3), entered from exitW and left through exitE. The tracks are drawn in rows `rows`.
-- `taken`: track ID -> "occupied" or "reserved", `occupant`: track ID -> timetable on it,
-- `blocked`: track ID -> true if no route can be set to it now, `noWayOn`: track ID -> true if exitE cannot be reached from it.
local taken, occupant, blocked, noWayOn, routes, notifications, rows
local function tile(trackID, stationTrack)
	return {
		trackID = trackID, stationTrack = stationTrack,
		getLocation = function() return trackID end,
		getTrack = function()
			return {
				occupied = taken[trackID] == "occupied", reserved = taken[trackID] == "reserved",
				getTimetable = function() return occupant[trackID] end,
			}
		end,
	}
end
local exitW, exitE = tile("exitW"), tile("exitE")
local st1, st2, st3 = tile("st1", "1"), tile("st2", "2"), tile("st3", "3")
local station = {tracks = {["1"] = st1, ["2"] = st2, ["3"] = st3}, platforms = {}}
local schematic = {
	shortcut = "TEST",
	index = T.index({
		stations = {X = station},
		getTrack = function(_, id) return {trainTarget = {target = id}, stationID = id:sub(1, 2) == "st" and "X" or nil} end,
		getSemaphore = function(_, id) return {semaphore = id} end,
		getTrackDistance = function(_, id1, id2) return math.abs(rows[id1] - rows[id2]) end,
		semaphoresBeforeEntrance = {},
		-- No exits: no train comes through the station, see `DispatcherTrain:getTrainNeedingTrack()`.
		exits = {},
	}),
	-- No other train is planned here.
	dispatcher = {trains = {}},
	getPathTarget = function(self, id) return self.index:getTrack(id).trainTarget end,
	pathfind = function(_, from, to) return not blocked[to] and {{semaphore = "S_" .. from, route = from .. "->" .. to, speed = 100, trackList = {}}} or nil end,
	pathfindTiles = function(_, from, target) return not blocked[target.target] and {{semaphore = from.semaphore, route = from.semaphore .. "->" .. target.target, speed = 100, trackList = {}}} or nil end,
	setRoute = function(_, route)
		local itineraries = route.itineraries
		for _, it in ipairs(itineraries) do table.insert(routes, it.route) end
		return true, #itineraries
	end,
	doesPathExist = function(_, tiles) return not noWayOn[tiles[1].trackID] end,
}
T.routeSchematic(schematic)
---The tracks held by the dispatcher, see `Objects:getTrackHold()`.
---@type table<string, TrackHold>
local holds = {}
_Obj = {trainTracker = T.simpleTrainTracker(), getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end, getTrackHold = function(_, trackID) return holds[trackID] end, setRoutes = require("lua.Dispatcher.SetRoutes")(), getSemaphore = function() return nil end}
_Com = {notify = function(_, text) table.insert(notifications, tostring(text)) end}
_CurrentTime = Time.hm(10, 0)

---Gives the given tracks of the station their platforms.
local function setPlatforms(platforms)
	station.platforms = platforms
	schematic.index:indexStationTracks()
end

---Returns a train coming from exitW, planned to stop on track 1 of station X and to leave through exitE.
local function newTrain()
	taken, occupant, blocked, noWayOn, routes, notifications = {}, {}, {}, {}, {}, {}
	setPlatforms({})
	rows = {st1 = 1, st2 = 2, st3 = 3}
	local entry = {name = "X", track = "1", arrival = Time.hm(10, 10), departure = Time.hm(10, 15)}
	local train = DispatcherTrain(schematic, {id = "R1", stations = {entry}})
	train.steps = {{tile = exitW}, {tile = st1, entry = entry}, {tile = exitE}}
	return train
end

T.test("a train goes to another free track if its track is occupied", function()
	local train = newTrain()
	taken.st1, occupant.st1 = "occupied", "R2"
	taken.st2 = "reserved"
	train:dispatch()
	assert(train.steps[2].tile == st3 and routes[1] == "exitW->st3", tostring(routes[1]))
	assert(#notifications == 1 and notifications[1]:find("track 3"), notifications[1])
end)

T.test("a track held by the dispatcher for another move is taken, but not one held for this train", function()
	local train = newTrain()
	holds.st1, holds.st2 = {holder = 1, id = "SM42-550", reason = 0}, {holder = 0, id = "R1", reason = 0}
	train:dispatch()
	holds.st1, holds.st2 = nil, nil
	assert(train.steps[2].tile == st2 and routes[1] == "exitW->st2", tostring(routes[1]))
end)

T.test("a free track another train will go over soon is tried after the other ones", function()
	local train = newTrain()
	rows = {st1 = 1, st2 = 2, st3 = 3}
	taken.st1, occupant.st1 = "occupied", "R2"
	-- R3 is planned here over track 2, the nearest one.
	schematic.dispatcher.trains.R3 = {willGoOver = function(_, trackID) return trackID == "st2" end}
	train:dispatch()
	schematic.dispatcher.trains.R3 = nil
	assert(train.steps[2].tile == st3, "got track " .. train.steps[2].tile.stationTrack)
end)

T.test("the free track drawn nearest to the planned one is tried first, the ones as near as each other in random order", function()
	for _ = 1, 20 do
		local train = newTrain()
		rows = {st1 = 1, st2 = 3, st3 = 2}
		taken.st1, occupant.st1 = "occupied", "R2"
		train:dispatch()
		assert(train.steps[2].tile == st3, "got track " .. train.steps[2].tile.stationTrack)
	end
	-- The order of the tracks as near as each other is the same for the train and the station each time, and it changes with the seed.
	local Random = require("lua.core.Random")
	local seen = {}
	for seed = 1, 50 do
		local picked = {}
		for _ = 1, 2 do
			_Random = Random(seed)
			local train = newTrain()
			rows = {st1 = 2, st2 = 1, st3 = 3}
			taken.st1, occupant.st1 = "occupied", "R2"
			train:dispatch()
			table.insert(picked, train.steps[2].tile)
		end
		assert(picked[1] == picked[2], "the same seed, but another track")
		seen[picked[1]] = true
	end
	_Random = Random(1)
	assert(seen[st2] and seen[st3])
	-- A nearer track which is taken is skipped.
	local train = newTrain()
	rows = {st1 = 1, st2 = 2, st3 = 3}
	taken.st1, occupant.st1 = "occupied", "R2"
	taken.st2 = "reserved"
	train:dispatch()
	assert(train.steps[2].tile == st3)
end)

T.test("a train waits if the free track does not lead on, or the planned track is taken by nothing else than itself", function()
	local train = newTrain()
	taken.st1, occupant.st1 = "occupied", "R2"
	taken.st2 = "occupied"
	noWayOn.st3 = true
	train:dispatch()
	assert(train.steps[2].tile == st1 and #routes == 0, table.concat(routes, ","))
	-- Its own vehicles on the track do not make it taken.
	train = newTrain()
	taken.st1, occupant.st1 = "occupied", "R1"
	train:dispatch()
	assert(train.steps[2].tile == st1 and routes[1] == "exitW->st1", tostring(routes[1]))
end)

T.test("a free planned track is kept even if the route to it cannot be set now", function()
	local train = newTrain()
	blocked.st1 = true
	train:dispatch()
	assert(train.steps[2].tile == st1 and #routes == 0 and #notifications == 0)
end)

T.test("a track with a platform is replaced only by another track with a platform", function()
	local train = newTrain()
	setPlatforms({["1"] = "1", ["3"] = "2"})
	taken.st1, occupant.st1 = "occupied", "R2"
	train:dispatch()
	assert(train.steps[2].tile == st3, "track 2 has no platform")
	train = newTrain()
	setPlatforms({["1"] = "1"})
	taken.st1, occupant.st1 = "occupied", "R2"
	train:dispatch()
	assert(train.steps[2].tile == st1 and #routes == 0, "no other track has a platform")
end)

T.test("the rest of a partially set route leads to another track if the planned one is taken", function()
	local train = newTrain()
	train.steps[1].resumeSemaphore = "S_mid"
	taken.st1, occupant.st1 = "occupied", "R2"
	taken.st3 = "occupied"
	train:dispatch()
	assert(train.steps[2].tile == st2 and routes[1] == "S_mid->st2", tostring(routes[1]))
end)

T.finish()
