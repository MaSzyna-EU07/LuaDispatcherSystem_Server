-- Dispatching: picking station tracks, reachability checks and path starts.
local T = dofile("tests/helper.lua")
_TileDB = require("lua.core.TileDatabase")()
require("lua.main_utils")
local Tile = require("lua.core.Tile")
local StationTrackPicker = require("lua.Dispatcher.StationTrackPicker")
local Schematic = require("lua.Schematic")
local PathMode = require("lua.core.Enums.PathMode")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")

-------------------------------------------------- StationTrackPicker
local function tile(name, stationTrack)
	return {name = name, stationTrack = stationTrack, getLocation = function(self) return self.name end}
end

---Builds a picker over a fake schematic. `stations`: name -> {trackName -> tile}, `edges`: reachable {from, to} pairs.
---`runAround`, if given, is `{index, possible}` for `StationTrackPicker:setRunAround()`.
local function picker(stations, edges, startTile, entries, exitTile, seed, runAround, platforms)
	local reachable = {}
	for _, e in ipairs(edges) do
		reachable[e[1]] = reachable[e[1]] or {}
		reachable[e[1]][e[2]] = true
	end
	local indexed = {}
	for name, tracks in pairs(stations) do
		indexed[name] = {tracks = tracks, platforms = platforms and platforms[name] or {}}
	end
	local index = T.index({stations = indexed})
	local schematic = {
		shortcut = "TEST", index = index,
		doesPathExist = function(_, tiles) return reachable[tiles[1]] ~= nil and reachable[tiles[1]][tiles[2]] == true end,
	}
	local p = StationTrackPicker(schematic, startTile, entries, exitTile, require("lua.core.Random")(seed or 1))
	if runAround then
		p:setRunAround(runAround[1], runAround[2])
	end
	if platforms then
		p:setPlatformsFirst(true)
	end
	return p:pick()
end

local start, exit = tile("start"), tile("exit")

T.test("specified reachable track is picked", function()
	local A, B = tile("A", "1"), tile("B", "2")
	for _ = 1, 20 do
		assert(picker({X = {["1"] = A, ["2"] = B}}, {{start, A}, {A, exit}, {start, B}, {B, exit}}, start, {{name = "X", track = "2"}}, exit)[1] == B)
	end
end)

T.test("random pick never lands on a track without a way out", function()
	local A, B, C = tile("A", "1"), tile("B", "2"), tile("C", "3")
	for _ = 1, 50 do
		assert(picker({X = {["1"] = A, ["2"] = B, ["3"] = C}}, {{start, A}, {start, B}, {B, exit}, {C, exit}}, start, {{name = "X"}}, exit)[1] == B)
	end
end)

T.test("a passenger train with no track given takes a track with a platform, if one can be reached, whatever the random order", function()
	local A, B, C = tile("A", "1"), tile("B", "2"), tile("C", "10")
	local stations = {X = {["1"] = A, ["2"] = B, ["10"] = C}}
	local edges = {{start, A}, {A, exit}, {start, B}, {B, exit}, {start, C}, {C, exit}}
	local seen = {}
	for seed = 1, 50 do
		local picked = picker(stations, edges, start, {{name = "X"}}, exit, seed, nil, {X = {["1"] = "1", ["2"] = "1"}})[1]
		assert(picked == A or picked == B, picked:getLocation())
		seen[picked] = true
	end
	assert(seen[A] and seen[B], "still at random among them")
	-- No track with a platform reached: another one.
	local noWay = {{start, C}, {C, exit}}
	assert(picker(stations, noWay, start, {{name = "X"}}, exit, 1, nil, {X = {["1"] = "1", ["2"] = "1"}})[1] == C)
end)

T.test("random pick still varies among good tracks", function()
	local A, B = tile("A", "1"), tile("B", "2")
	local seen = {}
	for seed = 1, 100 do
		local picked = picker({X = {["1"] = A, ["2"] = B}}, {{start, A}, {A, exit}, {start, B}, {B, exit}}, start, {{name = "X"}}, exit, seed)[1]
		assert(picked == picker({X = {["1"] = A, ["2"] = B}}, {{start, A}, {A, exit}, {start, B}, {B, exit}}, start, {{name = "X"}}, exit, seed)[1], "the same seed, but another track")
		seen[picked] = true
	end
	assert(seen[A] and seen[B])
end)

T.test("unreachable or missing specified track falls back to another one", function()
	local A, B = tile("A", "1"), tile("B", "2")
	assert(picker({X = {["1"] = A, ["2"] = B}}, {{start, B}, {B, exit}}, start, {{name = "X", track = "1"}}, exit)[1] == B)
	assert(picker({X = {["1"] = A}}, {{start, A}, {A, exit}}, start, {{name = "X", track = "7"}}, exit)[1] == A)
end)

T.test("choice at the first station depends on the second one", function()
	local A1, B1, A2, B2 = tile("A1", "1"), tile("B1", "2"), tile("A2", "1"), tile("B2", "2")
	for _ = 1, 20 do
		local picked = picker({X = {["1"] = A1, ["2"] = B1}, Y = {["1"] = A2, ["2"] = B2}},
			{{start, A1}, {start, B1}, {A1, A2}, {B1, B2}, {B2, exit}}, start, {{name = "X"}, {name = "Y"}}, exit)
		assert(picked[1] == B1 and picked[2] == B2)
	end
end)

T.test("station without a usable track is skipped, a train standing on a track stays there", function()
	local A, B = tile("A", "1"), tile("B", "1")
	local picked = picker({X = {["1"] = A}, Y = {["1"] = B}}, {{start, B}, {B, exit}}, start, {{name = "X"}, {name = "Y"}}, exit)
	assert(picked[1] == nil and picked[2] == B)
	local C, D = tile("C", "1"), tile("D", "2")
	for _ = 1, 20 do
		assert(picker({X = {["1"] = C, ["2"] = D}}, {{C, D}, {C, exit}, {D, exit}}, C, {{name = "X"}}, exit)[1] == C)
	end
end)

T.test("unreachable exit and final station", function()
	local A, B = tile("A", "1"), tile("B", "2")
	assert(picker({X = {["1"] = A}}, {{start, A}}, start, {{name = "X"}}, exit)[1] == A)
	assert(picker({X = {["1"] = A, ["2"] = B}}, {{start, B}}, start, {{name = "X"}}, nil)[1] == B)
end)

T.test("the tracks where the locomotive cannot be run around the train come last at its station, also the one of the timetable", function()
	local A, B, C = tile("A", "1"), tile("B", "2"), tile("C", "3")
	local stations = {X = {["1"] = A, ["2"] = B, ["3"] = C}}
	local edges = {{start, A}, {A, exit}, {start, B}, {B, exit}, {start, C}, {C, exit}}
	local asked = {}
	local function possible(prevTile, stationTile)
		table.insert(asked, prevTile.name .. ">" .. stationTile.name)
		return stationTile == B
	end
	for seed = 1, 20 do
		assert(picker(stations, edges, start, {{name = "X", track = "1"}}, exit, seed, {1, possible})[1] == B)
	end
	assert(asked[1] == "start>A", table.concat(asked, ","))
	-- Not at another station, and a run-around which cannot be told counts as a possible one.
	assert(picker(stations, edges, start, {{name = "X", track = "1"}}, exit, 1, {2, possible})[1] == A)
	assert(picker(stations, edges, start, {{name = "X", track = "1"}}, exit, 1, {1, function() return nil end})[1] == A)
	-- Without a track it is possible on, the one of the timetable is taken.
	assert(picker(stations, edges, start, {{name = "X", track = "1"}}, exit, 1, {1, function() return false end})[1] == A)
end)

-------------------------------------------------- Schematic with real tiles
local layout = {
	["1,6"] = "semaphore3", ["2,6"] = "track-", ["3,6"] = "track+", ["4,6"] = "track-", ["5,6"] = "curve2",
	["6,5"] = "curve1", ["6,4"] = "track|", ["6,3"] = "track|", ["6,2"] = "curve8", ["5,1"] = "curve7",
	["4,1"] = "curve6", ["3,2"] = "curve5", ["3,3"] = "track|", ["3,4"] = "track|", ["3,5"] = "track|",
	["3,7"] = "track|", ["3,8"] = "track|",
}
local function buildSchematic(semaphoreType)
	local schematic = setmetatable({shortcut = "TEST", tiles = {}}, {__index = Schematic})
	for x = 1, 7 do
		schematic.tiles[x] = {}
		for y = 1, 8 do
			local t = Tile(schematic, x, y)
			t.id = layout[x .. "," .. y] or ""
			schematic.tiles[x][y] = t
		end
	end
	local sem = schematic:assertGetTile(1, 6)
	sem.semaphoreID, sem.semaphoreType, sem.semaphoreAllowTrain, sem.semaphoreAllowShunt = "S1", semaphoreType, true, true
	local target = schematic:assertGetTile(3, 8)
	schematic.index = {
		getTrack = function(_, id)
			if id == "t1" then return {semaphoreIDs = {"S1"}} end
			if id == "t2" then return {semaphoreIDs = {}, trainTarget = target, shuntTarget = target} end
		end,
		getSemaphore = function(_, id) return id == "S1" and sem or nil end,
	}
	return schematic
end

T.test("canReach: path exists; unknown and nil tracks", function()
	local s = buildSchematic(SemaphoreType.SEM)
	assert(s:canReach("t1", "t2", PathMode.TRAIN, true) == true)
	assert(s:canReach("t1", "nope", PathMode.TRAIN) == false)
	assert(s:canReach(nil, "t2", PathMode.TRAIN) == false)
end)

T.test("shunting semaphore cannot start a train path, but can start a shunting one", function()
	local s = buildSchematic(SemaphoreType.TM)
	assert(s:canReach("t1", "t2", PathMode.TRAIN) == false)
	assert(s:canReach("t1", "t2", PathMode.SHUNT) == true)
	assert(s:pathfind("t1", "t2", PathMode.TRAIN) == nil)
	assert(s:pathfindTiles(s:assertGetTile(1, 6), s:assertGetTile(3, 8), PathMode.TRAIN) == nil, "pm from Tm in train mode")
	assert(s:pathfindTiles(s:assertGetTile(1, 6), s:assertGetTile(3, 8), PathMode.SHUNT) ~= nil, "pm from Tm in shunting mode")
end)

T.test("routes are built and doesPathExist uses canReach", function()
	local s = buildSchematic(SemaphoreType.SEM)
	local route = assert(s:pathfind("t1", "t2", PathMode.TRAIN))
	assert(route:count() == 1 and route:getStartSemaphore() == "S1")
	local a = {trackID = "t1", getLocation = function() return "a" end}
	local b = {trackID = "t2", getLocation = function() return "b" end}
	assert(s:doesPathExist({a, b}, PathMode.TRAIN) == true)
end)

T.finish()
