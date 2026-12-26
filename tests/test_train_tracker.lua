-- Train direction: track boundaries, the front of a train from the order of entered tracks, and picking the semaphore in front of it.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly (the boundaries of the index and the start tiles of a path).
---@diagnostic disable: invisible
_TileDB = require("lua.core.TileDatabase")()
require("lua.main_utils")
local Tile = require("lua.core.Tile")
local Schematic = require("lua.Schematic")
local SchematicIndex = require("lua.core.SchematicIndex")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local TrainTracker = require("lua.TrainTracker")
local PathMode = require("lua.core.Enums.PathMode")

-- A straight line from left to right, x = 1..9: track A (1-3), B (4-6), C (7-9).
-- S_W on (3, 1) faces left and guards B; S_E on (7, 1) faces right and guards B.
--   A    A   S_W<  B    B    B  >S_E  C    C
local layout = {"track-", "track-", "semaphore7", "track-", "track-", "track-", "semaphore3", "track-", "track-"}
local tracks = {"A", "A", "A", "B", "B", "B", "C", "C", "C"}
local schematic = setmetatable({shortcut = "TEST", tiles = {}, w = 9, h = 1}, {__index = Schematic})
schematic.say = function() end
for x = 1, 9 do
	local t = Tile(schematic, x, 1)
	t.id, t.trackID = layout[x], tracks[x]
	schematic.tiles[x] = {t}
end
local sW, sE = schematic:assertGetTile(3, 1), schematic:assertGetTile(7, 1)
sW.semaphoreID, sW.semaphoreAllowTrain = "S_W", true
sE.semaphoreID, sE.semaphoreAllowTrain = "S_E", true
local index = SchematicIndex(schematic)
index:generateBoundaries()
index.tracks = {
	A = {semaphoreIDs = {}, trainTarget = schematic:assertGetTile(1, 1), stationID = "X"},
	B = {semaphoreIDs = {"S_W", "S_E"}, stationID = "X"},
	C = {semaphoreIDs = {}, trainTarget = schematic:assertGetTile(9, 1)},
}
index.semaphores = {S_W = sW, S_E = sE}
schematic.index = index

local clearTrack = {occupied = false, reserved = false, isClear = function() return true end}
_Obj = {
	getSchematics = function() return {schematic} end,
	getDispatchers = function() return {} end,
	getSchematic = function() return schematic end,
	getTrack = function() return clearTrack end,
	getSwitch = function() return nil end,
	getSemaphore = function() return nil end,
	getTimetable = function() return nil end,
}
_API = {trainGetName = function(_, vehicle) return vehicle.timetable end, vehicleGetSceneryName = function() return nil end, canReadConsists = function() return false end, canReadCabs = function() return false end}
-- The client is told nothing here: e.g. the consists a train forgets (see `TrainTracker:forgetTrain()`).
_Com = setmetatable({}, {__index = function() return function() end end})

-------------------------------------------------- Boundaries
T.test("boundaries between neighboring tracks, both ways", function()
	local ab, ba = assert(index:getBoundary("A", "B")), assert(index:getBoundary("B", "A"))
	assert(ab.tile == schematic:assertGetTile(4, 1) and ab.dir == 3)
	assert(ba.tile == schematic:assertGetTile(3, 1) and ba.dir == 7)
	assert(index:getBoundary("B", "C").tile == sE and index:getBoundary("C", "B").dir == 7)
	assert(index:getBoundary("A", "C") == nil and index:getBoundary("A", "A") == nil)
end)

-------------------------------------------------- Train tracker
---Returns a stand-in for a track, which gives its vehicles in the same order as a track does.
local function trackStandIn(id)
	return {id = id, vehicles = {}, getVehicles = require("lua.Devices.Track").getVehicles}
end
local trackObjects = {A = trackStandIn("A"), B = trackStandIn("B"), C = trackStandIn("C")}
local tracker
---A vehicle axle enters a track, as in `Track:addVehicle()`.
local function enter(trackID, vehicle)
	local track = trackObjects[trackID]
	tracker:onVehicleEnter(track, vehicle)
	track.vehicles[vehicle] = (track.vehicles[vehicle] or 0) + 1
end
---A track gets free, as in `Track:free()`.
local function free(trackID)
	trackObjects[trackID].vehicles = {}
end
local function reset()
	tracker = TrainTracker()
	_Obj.trainTracker = tracker
	for _, track in pairs(trackObjects) do track.vehicles = {} end
	_Ticks = 0
end
local function head(id)
	local h = tracker:getHead(id)
	return h and string.format("%s %s %s", h.track, h.tile and h.tile.x or "-", h.dir or "-") or "none"
end

T.test("a train moving right: the front is the last newly entered track", function()
	reset()
	local v1, v2, v3 = {timetable = "R1"}, {timetable = "R1"}, {timetable = "R1"}
	enter("A", v1); enter("A", v2); enter("A", v3)
	assert(head("R1") == "A - -", head("R1"))
	_Ticks = 5
	enter("B", v1); enter("B", v1)
	assert(head("R1") == "B 4 3", head("R1"))
	_Ticks = 6
	enter("B", v2)
	assert(head("R1") == "B 4 3", "a vehicle behind the front must not move it")
	_Ticks = 9
	enter("C", v1)
	assert(head("R1") == "C 7 3", head("R1"))
end)

T.test("a vehicle placed across two tracks does not give a direction", function()
	reset()
	local v1 = {timetable = "R2"}
	enter("A", v1); enter("B", v1)
	assert(head("R2") == "B - -", head("R2"))
	_Ticks = 3
	enter("C", v1)
	assert(head("R2") == "C 7 3", head("R2"))
end)

T.test("a moving train quickly crossing a short track keeps its direction", function()
	reset()
	local v1 = {timetable = "R3"}
	enter("A", v1)
	_Ticks = 2
	enter("B", v1)
	enter("C", v1)
	assert(head("R3") == "C 7 3", head("R3"))
end)

T.test("the direction found again by the cab replaces the one known, which stays if the cab does not tell it", function()
	reset()
	local front, rear = {timetable = "R5"}, {timetable = "R5"}
	enter("A", front); enter("A", rear)
	_Ticks = 2
	enter("B", front); enter("B", rear)
	free("A")
	assert(head("R5") == "B 4 3", head("R5"))
	-- The cab tells the train goes to the left now.
	local looked = 0
	---@diagnostic disable-next-line: duplicate-set-field
	tracker.inferDirection = function(self, id)
		looked = looked + 1
		assert(self.heads[id] == nil, "the direction known is forgotten first")
		self:setHead(id, trackObjects.B, "C")
	end
	assert(tracker:findDirectionByCab("R5") and looked == 1 and head("R5") == "B 6 7", head("R5"))
	-- The cab does not tell it.
	tracker.inferDirection = function() end
	assert(not tracker:findDirectionByCab("R5") and head("R5") == "B 6 7", head("R5"))
end)

T.test("a vehicle alone within one track is told its direction by its cab and the isolated circuits, but not on two tracks", function()
	reset()
	local loco = {timetable = "SM42"}
	enter("B", loco)
	local api, getTrack, mapIndex = _API, _Obj.getTrack, _MapIndex
	-- The driver sits in the front cab, and the circuit past the rear end is A: the locomotive goes to the right.
	_API = setmetatable({
		canReadCabs = function() return true end,
		canReadConsists = function() return true end,
		canReadIsolated = function() return true end,
		vehicleGetCoupler = function() return nil end,
		vehicleGetData = function() return nil end,
		vehicleGetCabs = function() return true, true, 0 end,
		vehicleGetNextIsolated = function(_, _, vehicleEnd) return vehicleEnd == 1 and "A" or "C" end,
	}, {__index = api})
	_Obj.getTrack = function(_, id) return trackObjects[id] end
	_MapIndex = {getTrackIDs = function() return {"A", "B", "C"} end, getTrackNeighbors = function() return {} end}
	assert(head("SM42") == "B 4 3", head("SM42"))
	reset()
	enter("A", loco)
	enter("B", loco)
	assert(head("SM42") == "B - -", head("SM42"))
	-- On C, with the circuit past the rear end on A: B between has no isolated circuit in the scenery, so it is the track it has come from.
	reset()
	enter("C", loco)
	_MapIndex.getTrackNeighbors = function(_, id) return ({A = {"B"}, B = {"A", "C"}, C = {"B"}})[id] end
	assert(head("SM42") == "C 7 3", head("SM42"))
	_API, _Obj.getTrack, _MapIndex = api, getTrack, mapIndex
	for _, track in pairs(trackObjects) do track.vehicles = {} end
end)

T.test("a train changing direction: the front moves to the other end", function()
	reset()
	local front, rear = {timetable = "R4"}, {timetable = "R4"}
	enter("A", front); enter("A", rear)
	_Ticks = 2
	enter("B", front)
	_Ticks = 3
	enter("B", rear)
	free("A")
	assert(head("R4") == "B 4 3")
	-- Going back to the left: the rear vehicle enters A first.
	_Ticks = 20
	enter("A", rear)
	assert(head("R4") == "A 3 7", head("R4"))
end)

T.test("trains next to each other do not mix", function()
	reset()
	local x, y = {timetable = "X1"}, {timetable = "Y1"}
	enter("A", x)
	enter("C", y)
	_Ticks = 4
	enter("B", y)
	assert(head("Y1") == "B 6 7" and head("X1") == "A - -", head("Y1") .. " / " .. head("X1"))
end)

T.test("vehicles without a timetable are tracked but have no front, a reissued timetable forgets the front", function()
	reset()
	local v = {timetable = "none"}
	enter("A", v)
	_Ticks = 1
	enter("B", v)
	assert(next(tracker.heads) == nil)
	local w = {timetable = "R5"}
	enter("A", w)
	_Ticks = 2
	enter("B", w)
	assert(head("R5") == "B 4 3")
	tracker:forgetTrain("R5")
	assert(head("R5") == "none")
end)

T.test("Track:addVehicle feeds the tracker before counting the vehicle", function()
	reset()
	_Com = setmetatable({}, {__index = function() return function() end end})
	-- No events are created for the tracks of this test.
	---@diagnostic disable-next-line: duplicate-set-field
	_API.eventCreate = function() end
	local Track = require("lua.Devices.Track")
	local t1, t2 = Track("A"), Track("B")
	trackObjects.A, trackObjects.B = t1, t2
	local v = {timetable = "R6"}
	t1:addVehicle(v)
	_Ticks = 1
	t2:addVehicle(v)
	t2:addVehicle(v)
	assert(head("R6") == "B 4 3" and t2.vehicles[v] == 2, head("R6"))
	trackObjects.A, trackObjects.B = trackStandIn("A"), trackStandIn("B")
end)

T.test("the timetable is told when the front of its train enters a track, also one occupied already, and so is each train on a track", function()
	reset()
	_Com = setmetatable({}, {__index = function() return function() end end})
	---@diagnostic disable-next-line: duplicate-set-field
	_API.eventCreate = function() end
	local Track = require("lua.Devices.Track")
	local entered = {}
	local getTimetable = _Obj.getTimetable
	_Obj.getTimetable = function(_, id) return {onFrontEntered = function(_, trackID) table.insert(entered, id .. ":" .. trackID) end} end
	local t1, t2 = Track("A"), Track("B")
	trackObjects.A, trackObjects.B = t1, t2
	-- Cars without a driver stand on track B, which is occupied already.
	t2:addVehicle({})
	t2.occupied = true
	local loco, other = {timetable = "R7"}, {timetable = "R8"}
	t1:addVehicle(loco)
	_Ticks = 1
	t2:addVehicle(loco)
	t2:addVehicle(loco)
	-- Another train comes to the same track.
	t1:addVehicle(other)
	_Ticks = 2
	t2:addVehicle(other)
	_Obj.getTimetable = getTimetable
	trackObjects.A, trackObjects.B = trackStandIn("A"), trackStandIn("B")
	assert(table.concat(entered, ",") == "R7:A,R7:B,R8:A,R8:B", table.concat(entered, ","))
end)

T.test("the simulator is asked about the vehicles of a track in the same order each time, whatever order they have entered it in", function()
	---Returns a stand-in for a vehicle, named as the simulator names it, e.g. `"userdata: 0x2"`.
	local function vehicle(name)
		return setmetatable({}, {__tostring = function() return name end})
	end
	local v1, v2, v3 = vehicle("userdata: 0x1"), vehicle("userdata: 0x2"), vehicle("userdata: 0x3")
	local trainGetName = _API.trainGetName
	local asked = {}
	_API.trainGetName = function(_, v) table.insert(asked, tostring(v)) return nil end
	for _, order in ipairs({{v3, v1, v2}, {v2, v3, v1}}) do
		local track = trackStandIn("A")
		for _, v in ipairs(order) do
			track.vehicles[v] = 1
		end
		asked = {}
		TrainTracker():isTrainOnTrack("R1", track)
		assert(table.concat(asked, ",") == "userdata: 0x1,userdata: 0x2,userdata: 0x3", table.concat(asked, ","))
		asked = {}
		require("lua.Devices.Track").getTimetables(track)
		assert(table.concat(asked, ",") == "userdata: 0x1,userdata: 0x2,userdata: 0x3", table.concat(asked, ","))
	end
	_API.trainGetName = trainGetName
end)

-------------------------------------------------- Picking the start semaphore
local function startIDs(head, allowReverse)
	local ids = {}
	for _, tile in ipairs(schematic:getPathStartTilesForTrain("B", index.tracks.B, PathMode.TRAIN, head, allowReverse)) do
		table.insert(ids, tile.semaphoreID)
	end
	return table.concat(ids, ",")
end
local movingRight = {track = "B", tile = schematic:assertGetTile(4, 1), dir = 3}
local movingLeft = {track = "B", tile = schematic:assertGetTile(6, 1), dir = 7}

T.test("unknown direction: all semaphores in the index order", function()
	assert(startIDs(nil, false) == "S_W,S_E")
	assert(startIDs({track = "B"}, false) == "S_W,S_E")
	assert(startIDs({track = "A", tile = schematic:assertGetTile(3, 1), dir = 7}, false) == "S_W,S_E", "front on another track")
end)

T.test("known direction: the semaphore in front first, the ones behind only if reversing is allowed", function()
	assert(startIDs(movingRight, false) == "S_E", startIDs(movingRight, false))
	assert(startIDs(movingRight, true) == "S_E,S_W", startIDs(movingRight, true))
	assert(startIDs(movingLeft, false) == "S_W", startIDs(movingLeft, false))
	assert(startIDs(movingLeft, true) == "S_W,S_E")
end)

T.test("pathfind does not send a train backwards unless it can reverse there", function()
	assert(schematic:pathfind("B", "A", PathMode.TRAIN, true, movingRight, false) == nil)
	local route = assert(schematic:pathfind("B", "A", PathMode.TRAIN, true, movingRight, true))
	assert(route:getStartSemaphore() == "S_W")
	assert(assert(schematic:pathfind("B", "C", PathMode.TRAIN, true, movingRight, false)):getStartSemaphore() == "S_E")
end)

T.test("reachability checks for planning respect the direction of a standing train", function()
	assert(schematic:canReach("B", "A", PathMode.TRAIN, true) == true, "unknown direction")
	assert(schematic:canReach("B", "A", PathMode.TRAIN, true, movingRight, false) == false)
	assert(schematic:canReach("B", "A", PathMode.TRAIN, true, movingRight, true) == true)
	assert(schematic:canReach("B", "C", PathMode.TRAIN, true, movingRight, false) == true)
	local onB, onA = schematic:assertGetTile(5, 1), schematic:assertGetTile(1, 1)
	assert(schematic:doesPathExist({onB, onA}, PathMode.TRAIN, movingRight, false) == false)
	assert(schematic:doesPathExist({onB, onA}, PathMode.TRAIN, movingRight, true) == true)
end)

T.test("station tracks are picked in the direction of a standing train", function()
	local StationTrackPicker = require("lua.Dispatcher.StationTrackPicker")
	local onB, onA = schematic:assertGetTile(5, 1), schematic:assertGetTile(1, 1)
	T.setStations(index, {W = {tracks = {["1"] = onA}, platforms = {}, boards = {}, tiles = {onA}, hasStationTrack = true}})
	local function pick(head, allowReverse)
		local picker = StationTrackPicker(schematic, onB, {{name = "W"}}, nil, _Random)
		picker:setStartDirection(head, allowReverse)
		return picker:pick()[1]
	end
	assert(pick(movingRight, false) == nil, "the station behind the train must be skipped")
	assert(pick(movingRight, true) == onA)
	assert(pick(movingLeft, false) == onA)
	T.setStations(index, {})
end)

-------------------------------------------------- Dispatcher trains

T.test("a train can reverse only on a station track where it stops", function()
	local timetable = {id = "R7", stations = {{name = "X", arrival = 1, departure = 2}, {name = "Y", arrival = 3}}}
	assert(DispatcherTrain(schematic, timetable):canReverseOn("B") == true)
	assert(DispatcherTrain(schematic, timetable):canReverseOn("C") == false, "not a station track")
	timetable.stations[1].arrival = nil
	assert(DispatcherTrain(schematic, timetable):canReverseOn("B") == false, "passing through")
	timetable.stations[1].arrival, timetable.stations[1].departureAct = 1, 2
	assert(DispatcherTrain(schematic, timetable):canReverseOn("B") == false, "already departed")
end)

T.test("dispatching starts from the front of the train when its direction is known", function()
	reset()
	local stationTile = schematic:assertGetTile(5, 1)
	local v = {timetable = "R8"}
	assert(DispatcherTrain(schematic, {id = "R8"}):getFrontTile(stationTile) == stationTile)
	enter("A", v)
	_Ticks = 1
	enter("B", v)
	assert(DispatcherTrain(schematic, {id = "R8"}):getFrontTile(stationTile) == schematic:assertGetTile(4, 1))
	assert(_IsSameTrack(stationTile, schematic:assertGetTile(4, 1)) and not _IsSameTrack(stationTile, sE))
end)

T.finish()
