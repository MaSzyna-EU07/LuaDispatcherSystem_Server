-- A partially dispatched step: the rest of the route is set later, starting from the semaphore where the dispatched part ends.
local T = dofile("tests/helper.lua")
_TileDB = require("lua.core.TileDatabase")()
require("lua.main_utils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
local Tile = require("lua.core.Tile")
local Schematic = require("lua.Schematic")
local SchematicIndex = require("lua.core.SchematicIndex")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")

-- A straight line from left to right, x = 1..12. The train stands on A and goes to D.
--   A    A   >S1  B    B   >S2  C    C    D    D   >S3  E
-- Itinerary 1: S1 -> S2 over B, itinerary 2: S2 -> S3 over C and D.
local layout = {"track-", "track-", "semaphore3", "track-", "track-", "semaphore3", "track-", "track-", "track-", "track-", "semaphore3", "track-"}
local trackIDs = {"A", "A", "B", "B", "B", "C", "C", "C", "D", "D", "E", "E"}
local schematic = setmetatable({shortcut = "TEST", tiles = {}, w = 12, h = 1, dispatcher = T.noop()}, {__index = Schematic})
schematic.say = function() end
for x = 1, 12 do
	local t = Tile(schematic, x, 1)
	t.id, t.trackID = layout[x], trackIDs[x]
	schematic.tiles[x] = {t}
end
local semaphoreTiles = {S1 = schematic:assertGetTile(3, 1), S2 = schematic:assertGetTile(6, 1), S3 = schematic:assertGetTile(11, 1)}
for id, t in pairs(semaphoreTiles) do
	t.semaphoreID, t.semaphoreAllowTrain = id, true
end
local index = SchematicIndex(schematic)
index.tracks = {
	A = {semaphoreIDs = {"S1"}},
	D = {semaphoreIDs = {}, trainTarget = schematic:assertGetTile(9, 1)},
}
index.semaphores = {S1 = semaphoreTiles.S1, S2 = semaphoreTiles.S2, S3 = semaphoreTiles.S3}
schematic.index = index

local tracks, semaphores = {}, {}
local function reset()
	for _, id in ipairs({"A", "B", "C", "D", "E"}) do
		tracks[id] = {
			id = id, occupied = false, reserved = false,
			isClear = function(self) return not (self.occupied or self.reserved) end,
			reserve = function(self) self.reserved = true end,
			getTimetable = function() return nil end,
		}
	end
	for _, id in ipairs({"S1", "S2", "S3"}) do
		semaphores[id] = {
			id = id, stop = true, cleared = 0,
			isStop = function(self) return self.stop end,
			onlySubstitute = false,
			showsOnlySubstitute = function(self) return self.onlySubstitute end,
			getReservedTracks = function() return {} end,
			unreserveAllTracks = function() end,
			setW24 = function() end,
			setW26 = function() end,
			setSpeed = function(self) self.stop = false; self.cleared = self.cleared + 1 end,
		}
	end
end
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end}
_Obj = {
	setRoutes = require("lua.Dispatcher.SetRoutes")(),
	trainLights = require("lua.Dispatcher.TrainLights")(),
	getTrack = function(_, id) return tracks[id] end,
	assertGetTrack = function(_, id) return assert(tracks[id]) end,
	getSwitch = function() return nil end,
	getSemaphore = function(_, id) return semaphores[id] end,
	assertGetSemaphore = function(_, id) return assert(semaphores[id]) end,
	trainTracker = {getHead = function() return nil end, hasFrontEnteredSince = function() return false end, isElectric = function() return nil end, canReverse = function() return nil end,
	getCabChangeLeft = function() return nil end, isOnTrack = function() return false end},
}
local notifications = {}
_Com = {notify = function(_, text) table.insert(notifications, tostring(text)) end}

local timetable = {id = "R1", stations = {}}
local function newTrain()
	local train = DispatcherTrain(schematic, timetable)
	train.steps = {{tile = schematic:assertGetTile(1, 1)}, {tile = schematic:assertGetTile(9, 1)}}
	return train
end

T.test("the dispatched part is kept and the rest is set from its end semaphore", function()
	reset()
	local train = newTrain()
	-- S2 cannot start a route now (it is not showing a stop signal), so only the first itinerary goes through.
	semaphores.S2.stop = false
	assert(train:dispatchStep() == false)
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S2", tostring(train.steps[1].resumeSemaphore))
	assert(semaphores.S1.cleared == 1 and tracks.B.reserved and not tracks.C.reserved)
	-- Still blocked: nothing changes, and S1 is not set again.
	assert(train:dispatchStep() == false)
	assert(train.steps[1].resumeSemaphore == "S2" and semaphores.S1.cleared == 1)
	-- The train runs over B and stops at S2. A route from A would now be blocked by the train itself.
	tracks.B.reserved, tracks.B.occupied = false, true
	semaphores.S1.stop = true
	semaphores.S2.stop = true
	assert(train:dispatchStep() == true)
	assert(train.step == 2 and train.steps[1].resumeSemaphore == nil)
	assert(semaphores.S2.cleared == 1 and semaphores.S1.cleared == 1 and tracks.C.reserved and tracks.D.reserved)
end)

T.test("continuing the route does not wait for the departure again", function()
	reset()
	local train = newTrain()
	semaphores.S2.stop = false
	train:dispatchStep()
	-- The step now waits for a departure far away, and the train is no longer on its track.
	train.steps[1].entry = {name = "X", arrival = Time.hm(10, 0), departure = Time.hm(23, 0)}
	_CurrentTime = Time.hm(10, 0)
	semaphores.S2.stop = true
	assert(train:dispatchStep() == true and train.step == 2)
end)

T.test("a missing resume semaphore starts the step over", function()
	reset()
	local train = newTrain()
	train.steps[1].resumeSemaphore = "GONE"
	assert(train:dispatchStep() == true)
	assert(train.step == 2 and semaphores.S1.cleared == 1 and semaphores.S2.cleared == 1)
end)

T.test("a train taken back to a semaphore with only the substitute signal gets it once its front is right in front of it, not on another track", function()
	local getHead = _Obj.trainTracker.getHead
	local front = "A"
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getHead = function() return {track = front, dir = 1} end
	-- The route has been set whole, or in part and then to its end, before it is cut at S2.
	for _, inPart in ipairs({false, true}) do
		reset()
		front = "A"
		local train = newTrain()
		semaphores.S2.stop = not inPart
		assert(train:dispatchStep() == not inPart)
		semaphores.S2.stop = true
		assert(not inPart or train:dispatchStep() == true)
		assert(train.step == 2 and semaphores.S2.cleared == 1)
		tracks.C.reserved, tracks.D.reserved = false, false
		semaphores.S2.stop, semaphores.S2.onlySubstitute = true, true
		train:onRouteCut("S2", "C")
		assert(train.step == 1 and train.steps[1].resumeSemaphore == "S2" and train.steps[1].resumeFrom == "B", tostring(train.steps[1].resumeFrom))
		assert(train:dispatchStep() == false and semaphores.S2.cleared == 1, "lit with the train still in front of S1")
		front = "B"
		assert(train:dispatchStep() == true and train.step == 2 and semaphores.S2.cleared == 2, "not lit with the train in front of S2")
	end
	_Obj.trainTracker.getHead = getHead
end)

T.test("setRoute reports how many itineraries have been dispatched", function()
	reset()
	local route = assert(schematic:pathfind("A", "D", require("lua.core.Enums.PathMode").TRAIN))
	assert(route:count() == 2 and route.itineraries[1].semaphore == "S1" and route.itineraries[2].semaphore == "S2")
	semaphores.S1.stop = false
	local success, count = schematic:setRoute(route)
	assert(success == false and count == 0)
	semaphores.S1.stop = true
	success, count = schematic:setRoute(route)
	assert(success == true and count == 2)
end)

T.finish()
