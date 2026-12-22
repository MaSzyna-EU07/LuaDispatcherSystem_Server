-- Pathfinder: per-direction entries, path tracing safety, real tiles.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly (the entries of the pathfinders).
---@diagnostic disable: invisible
_TileDB = require("lua.core.TileDatabase")()
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local MapPathfinder = require("lua.core.Pathfinder.MapPathfinder")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local Tile = require("lua.core.Tile")
---Returns the given fake exit tile with the methods of `Tile` it has not got, e.g. `Tile:leadsToSuburbanTracks()`.
---@param tile table The fake exit tile.
---@return table
local function fakeExit(tile)
	return setmetatable(tile, {__index = Tile})
end
-- No blockades: the map pathfinder lets the trains leave through each exit onto the line behind it.
_MapIndex = {getBlockadeEntry = function() return nil end}

-- Minimal tile mock. `out` = outgoing directions (any entry direction except going back),
-- `routes` = outgoing directions per entry direction, `speed` = speed when leaving this tile.
local function M(name, opts)
	opts = opts or {}
	return {
		name = name, x = opts.x or 0, y = opts.y or 0, nb = {}, out = opts.out or {}, routes = opts.routes,
		speed = opts.speed or math.huge, sem = opts.sem, semaphoreType = SemaphoreType.SEM, electrified = true,
		getLocation = function(self) return self.name end,
		getSemaphoreDirection = function(self) return self.sem end,
		getWarpExitDirection = function() return nil end,
		isSemaphore = function(self) return self.sem ~= nil end,
		isEmpty = function() return false end,
		isTrackClear = function() return true end,
		getTrackHold = function() return nil end,
		isPathModeAllowed = function() return true end,
		isSwitch = function() return false end,
		isDoubleSwitch = function() return false end,
		isSwitchForced = function() return false end,
		getNeighbor = function(self, dir) return self.nb[dir] end,
		getPossibleTrackDirections = function(self, dirFrom)
			if self.routes then
				return self.routes[dirFrom] or {}
			end
			local r = {}
			for _, d in ipairs(self.out) do if d ~= dirFrom then table.insert(r, d) end end
			return r
		end,
		getSpeedForDirections = function(self) return self.speed end,
		isTargetForW24 = Tile.isTargetForW24,
	}
end
local function link(a, dir, b)
	a.nb[dir] = b
	b.nb[_Dir.invertDir(dir)] = a
end
local function names(path)
	local t = {}
	for _, node in ipairs(path) do table.insert(t, node.tile.name or string.format("(%s,%s)", node.tile.x, node.tile.y)) end
	return table.concat(t, " -> ")
end

---Triangle T-D-E where E can re-enter T more cheaply than T was first reached (used to hang path tracing).
local function triangle()
	local S = M("S", {sem = 3, out = {3}, speed = 20})
	local Tt = M("T", {out = {3}})
	local D = M("D", {sem = 3, out = {6}, speed = 160})
	local E = M("E", {out = {1, 7}})
	local X = M("X", {x = 1})
	link(S, 3, Tt); link(Tt, 3, D); link(D, 6, E); link(E, 1, Tt); link(E, 7, X)
	return S, X
end

---Crossing C: entered cheaply from the west it leads to a dead end, entered from the south it leads to the target N.
local function crossing()
	local S = M("S", {sem = 3, routes = {[7] = {3, 5}}})
	local C = M("C", {routes = {[7] = {3}, [5] = {1}}})
	local Dead = M("Dead")
	local A = M("A", {routes = {[1] = {3}}})
	local B = M("B", {routes = {[7] = {1}}})
	local N = M("N", {y = -1})
	link(S, 3, C); link(C, 3, Dead); link(S, 5, A); link(A, 3, B); link(B, 1, C); link(C, 1, N)
	return S, N, C
end

T.test("triangle: path found and acyclic", function()
	local S, X = triangle()
	local path = assert(Pathfinder(S, X):findPath(), "no path")
	local seen = {}
	for _, node in ipairs(path) do
		assert(not seen[node.tile], "tile repeated: " .. node.tile:getLocation())
		seen[node.tile] = true
	end
end)

T.test("costs never decrease along the path", function()
	local S, X = triangle()
	local pf = Pathfinder(S, X)
	local path = assert(pf:findPath())
	for i = 2, #path do
		local prev, cur = pf.tiles[path[i - 1].tile][path[i - 1].dir1], pf.tiles[path[i].tile][path[i].dir1]
		assert(cur.cost.base > prev.cost.base, "cost decreased at " .. path[i].tile:getLocation())
	end
end)

T.test("crossing: target reachable only through a second entry direction", function()
	local S, N, C = crossing()
	local path = assert(Pathfinder(S, N):findPath(), "no path found")
	assert(names(path) == "S -> A -> B -> C -> N", "unexpected path: " .. names(path))
	assert(path[4].tile == C and path[4].dir1 == 5 and path[4].dir2 == 1, "C should be passed south -> north")
end)

T.test("getPath without direction (client step-by-step mode)", function()
	local S, N = crossing()
	local pf = Pathfinder(S, N)
	local path = assert(pf:findPath())
	assert(names(assert(pf:getPath(N))) == names(path))
	-- No tile gives no path.
	---@diagnostic disable-next-line: param-type-mismatch
	assert(pf:getPath(nil) == nil)
end)

T.test("corrupted backpointer cycle returns nil instead of looping", function()
	local a, b, c = M("A", {sem = 3, out = {3}}), M("B"), M("C")
	link(a, 3, b); link(b, 3, c)
	local pf = Pathfinder(a, c)
	pf.tiles[b] = {[3] = {cost = {base = 1, heuristic = 0, total = 1}, explored = true, speed = math.huge, dirFrom = 3, prevDirFrom = 7}}
	pf.tiles[c] = {[7] = {cost = {base = 2, heuristic = 0, total = 2}, explored = true, speed = math.huge, dirFrom = 7, prevDirFrom = 3}}
	assert(pf:getPath(c, 7) == nil)
end)

---The start semaphore S, after which the way splits at A: straight through X, which makes the semaphore show W24, to the target T,
---or around through Y1 and Y2, which is longer. With `semaphore`, a semaphore B of the same direction, which can show W24, stands before X.
---`noDetour` leaves out the way around.
local function w24Setup(startNoW24, semaphore, noDetour)
	local S = M("S", {sem = 3, out = {3}})
	S.semaphoreNoW24 = startNoW24
	local A = M("A", {routes = {[7] = noDetour and {3} or {3, 2}}})
	local X = M("X", {out = {3}})
	X.targetW24 = true
	local Tt = M("T")
	link(S, 3, A)
	if semaphore then
		local B = M("B", {sem = 3, out = {3}})
		link(A, 3, B); link(B, 3, X)
	else
		link(A, 3, X)
	end
	link(X, 3, Tt)
	if not noDetour then
		local Y1 = M("Y1", {routes = {[6] = {3}}})
		local Y2 = M("Y2", {routes = {[7] = {4}}})
		link(A, 2, Y1); link(Y1, 3, Y2); link(Y2, 4, Tt)
	end
	return S, Tt
end

T.test("a route does not go over a tile which needs the W24 sign under the signal of a semaphore which has none", function()
	local function route(...)
		local S, Tt = w24Setup(...)
		local path = Pathfinder(S, Tt):findPath()
		return path and names(path)
	end
	assert(route(false) == "S -> A -> X -> T", "straight, showing W24: " .. tostring(route(false)))
	assert(route(true) == "S -> A -> Y1 -> Y2 -> T", "around, without W24: " .. tostring(route(true)))
	assert(route(true, false, true) == nil, "no route without W24")
	assert(route(true, true, true) == "S -> A -> B -> X -> T", "B shows W24: " .. tostring(route(true, true, true)))
end)

T.test("a shunting move ending in front of the back of a semaphore does not lead to it, but one facing the move does", function()
	local PathMode = require("lua.core.Enums.PathMode")
	local function tile(name, sem, semaphoreID)
		local t = M(name, {sem = sem})
		t.semaphoreID, t.trackID = semaphoreID, name
		t.getSwitchStatesForDirections = function() return {} end
		t.isBuffer = function() return false end
		t.isSceneryEnd = function() return false end
		return t
	end
	-- G4 faces the move going to the left (7); A at the end faces the other way (3), e.g. an entrance semaphore, whose previous one is on the line.
	local G4, I, A = tile("G4", 7, "G4"), tile("I"), tile("A", 3, "A")
	local pathfinder = Pathfinder(G4, I)
	pathfinder:setMode(PathMode.SHUNT)
	local itineraries = pathfinder:getItineraries({{tile = G4, dir2 = 7}, {tile = I, dir1 = 3, dir2 = 7}, {tile = A, dir1 = 3}})
	assert(#itineraries == 1 and itineraries[1].next == 0, tostring(itineraries[1].next))
	-- Facing the move: it leads to it.
	A.sem = 7
	itineraries = pathfinder:getItineraries({{tile = G4, dir2 = 7}, {tile = I, dir1 = 3, dir2 = 7}, {tile = A, dir1 = 3}})
	assert(itineraries[1].next == "A", tostring(itineraries[1].next))
end)

T.test("MapPathfinder: corrupted entry cycle returns nil", function()
	local A, B = {shortcut = "A"}, {shortcut = "B"}
	local mp = MapPathfinder(A, B)
	local b = {cost = {total = 1}, explored = true, reached = 0, exitOut = "x"}
	local a = {cost = {total = 2}, explored = true, reached = 0, exitOut = "y", prev = b}
	b.prev = a
	mp:setEntry(B, "b1", b)
	mp:setEntry(A, "a1", a)
	assert(mp:getPath(b) == nil)
end)

---Two schematics: the start one has exits W and E, both leading to the target one.
---`reachable` tells which exits the train standing on the start schematic can get to.
local function mapSetup(reachable)
	local target = {shortcut = "T", index = T.index({getExits = function() return {} end, stations = {}})}
	local start = {shortcut = "S"}
	local function exitTile(id, warpID)
		return fakeExit{warpSuburban = false, warpID = id, getWarpDestination = function() return fakeExit{warpSuburban = false, schematic = target, warpID = warpID} end}
	end
	local exits = {W = exitTile("W", "T_E"), E = exitTile("E", "T_W")}
	start.index = {getExits = function() return exits end, getExit = function(_, id) return exits[id] end, getTrack = function() return nil end}
	start.doesPathExist = function(_, tiles) return reachable[tiles[2].warpID] == true end
	return start, target, exits
end
local standingTile = {trackID = "st1", getLocation = function() return "S(1, 1)" end}

T.test("MapPathfinder: a train standing on the start schematic leaves only through an exit it can reach", function()
	for _, exit in ipairs({"W", "E"}) do
		local start, target = mapSetup({[exit] = true})
		local mp = MapPathfinder(start, target)
		mp:setStartTile(standingTile)
		local path = assert(mp:findPath(), "no path through " .. exit)
		assert(path[1].exitOut == exit, "left through " .. tostring(path[1].exitOut) .. " instead of " .. exit)
	end
	local start, target = mapSetup({})
	local mp = MapPathfinder(start, target)
	mp:setStartTile(standingTile)
	assert(mp:findPath() == nil, "no exit is reachable")
	mp = MapPathfinder(start, target)
	assert(mp:findPath() ~= nil, "without the start tile, all exits are considered as before")
end)

T.test("MapPathfinder: a train which turns back cannot leave through the exit it came in from, unless planned from where it stands", function()
	-- The target is behind exit W only. A train which has come in through W can leave only through E, which leads nowhere useful.
	local start, target, exits = mapSetup({W = true})
	exits.E.getWarpDestination = function() return nil end
	start.index.assertGetRoutingInfo = function(_, exitIn, exitOut) return {traversable = exitIn ~= exitOut} end
	local mp = MapPathfinder(start, target)
	mp:setInboundExit("W")
	assert(mp:findPath() == nil, "planned for arriving through W: no way back")
	mp = MapPathfinder(start, target)
	mp:setStartTile(standingTile, nil, true)
	local path = assert(mp:findPath(), "planned for standing on the track: back through W")
	assert(path[1].exitOut == "W")
end)

---A train standing on the start schematic: its exit W leads straight to the target, but only going backwards from where the train stands.
---Its exit E leads forward to the target through `middleCount` schematics.
local function reverseSetup(middleCount)
	local target = {shortcut = "T", index = {getExits = function() return {} end}}
	local function exitTile(id, destination)
		return fakeExit{warpSuburban = false, warpID = id, getWarpDestination = function() return destination end}
	end
	local destination = fakeExit{warpSuburban = false, schematic = target, warpID = "T_W"}
	for i = middleCount, 1, -1 do
		local middle = {shortcut = "M" .. i}
		local exits = {out = exitTile("out", destination)}
		middle.index = {
			getExits = function() return exits end,
			getExit = function(_, id) return id == "in" and {warpID = "in"} or exits[id] end,
			assertGetRoutingInfo = function() return {traversable = true} end,
		}
		destination = fakeExit{warpSuburban = false, schematic = middle, warpID = "in"}
	end
	local start = {shortcut = "S"}
	local exits = {W = exitTile("W", fakeExit{warpSuburban = false, schematic = target, warpID = "T_E"}), E = exitTile("E", destination)}
	start.index = {getExits = function() return exits end, getExit = function(_, id) return exits[id] end}
	start.doesPathExist = function(_, tiles, mode, head, allowReverse)
		return tiles[2].warpID == "E" or (allowReverse == true and tiles[2].warpID == "W")
	end
	return start, target
end

---The start schematic S has the exit W straight to the target T, and the exit E leading to T through the schematic M.
---`sTrack` and `tTrack` are the tracks of the exit W and of the exit of T it leads to, and `controllable` tells which schematics set routes.
local function exitTrackSetup(sTrack, tTrack, controllable)
	local target = {shortcut = "T", index = {getExits = function() return {} end, hasControllableSemaphores = controllable.T}}
	local function exitTile(id, trackID, destination)
		return fakeExit{warpSuburban = false, warpID = id, trackID = trackID, getWarpDestination = function() return destination end}
	end
	local middle = {shortcut = "M"}
	local middleExits = {out = exitTile("out", "m_out", fakeExit{warpSuburban = false, schematic = target, warpID = "T_E", trackID = "t_e"})}
	middle.index = {
		getExits = function() return middleExits end,
		getExit = function(_, id) return id == "in" and {warpID = "in", trackID = "m_in"} or middleExits[id] end,
		assertGetRoutingInfo = function() return {traversable = true} end,
	}
	local start = {shortcut = "S"}
	local exits = {
		W = exitTile("W", sTrack, fakeExit{warpSuburban = false, schematic = target, warpID = "T_W", trackID = tTrack}),
		E = exitTile("E", "s_e", fakeExit{warpSuburban = false, schematic = middle, warpID = "in", trackID = "m_in"}),
	}
	start.index = {getExits = function() return exits end, getExit = function(_, id) return exits[id] end, hasControllableSemaphores = controllable.S}
	return start, target
end

T.test("MapPathfinder: a way does not lead through an exit without a track on a schematic where routes are set", function()
	local function exitFor(sTrack, tTrack, controllable)
		local start, target = exitTrackSetup(sTrack, tTrack, controllable)
		return assert(MapPathfinder(start, target):findPath())[1].exitOut
	end
	assert(exitFor("s_w", "t_w", {S = true, T = true}) == "W", "the shorter way")
	assert(exitFor(nil, "t_w", {S = true, T = true}) == "E", "no track on the exit of the start schematic")
	assert(exitFor("s_w", nil, {S = true, T = true}) == "E", "no track on the exit of the target schematic it leads to")
	assert(exitFor(nil, nil, {}) == "W", "no routes are set on either schematic, e.g. lines")
end)

T.test("MapPathfinder: a way does not lead onto a blockade which leads only the other way, nor onto a closed track unless the train is admitted", function()
	local blockade = {bidirectional = false, direction = 0}
	local function exitFor(bidirectional, direction, timetableID)
		blockade.bidirectional, blockade.direction = bidirectional, direction
		local start, target = exitTrackSetup("s_w", "t_w", {S = true, T = true})
		local pathfinder = MapPathfinder(start, target)
		pathfinder.timetableID = timetableID
		return assert(pathfinder:findPath())[1].exitOut
	end
	local obj, closed = _Obj, false
	_Obj = {isLineClosedFor = function(_, _, id) return closed and id ~= "WRK1" end}
	local getBlockadeEntry = _MapIndex.getBlockadeEntry
	-- The train enters the blockade from the track of the exit W going backward (1).
	_MapIndex.getBlockadeEntry = function(_, trackID) if trackID == "s_w" then return blockade, 1 end end
	assert(exitFor(false, 0) == "E", "the blockade leads only forward")
	assert(exitFor(false, 1) == "W", "the blockade leads only backward, the way of the train")
	assert(exitFor(true, 0) == "W", "the blockade can be turned for the train")
	-- The track of the blockade is closed, and the work train WRK1 is admitted onto it.
	closed = true
	assert(exitFor(true, 1) == "E", "the track of the blockade is closed")
	assert(exitFor(true, 1, "WRK1") == "W", "admitted")
	assert(exitFor(true, 1, "IC1") == "E", "not admitted")
	_Obj = obj
	_MapIndex.getBlockadeEntry = getBlockadeEntry
end)

---The start schematic S has the exit W leading to the target T through the schematic M1, whose way has one section limited to 40 km/h,
---and the exit E leading to T through the schematics M2 and M3, whose ways have one section each without a limit.
---The schematics named in `unelectrified` cannot be passed by an electric train, see `RoutingInfo.electrified`.
local function speedSetup(lengths, unelectrified)
	local target = {shortcut = "T", index = {getExits = function() return {} end}}
	local function exitTile(id, destination)
		return fakeExit{warpSuburban = false, warpID = id, trackID = id, getWarpDestination = function() return destination end}
	end
	local function middle(name, speeds, destination)
		local schematic = {shortcut = name, length = lengths and lengths[name]}
		local exits = {out = exitTile("out", destination)}
		schematic.index = {
			getExits = function() return exits end,
			getExit = function(_, id) return id == "in" and {warpID = "in"} or exits[id] end,
			assertGetRoutingInfo = function() return {traversable = true, speeds = speeds, electrified = not (unelectrified and unelectrified[name])} end,
		}
		return fakeExit{warpSuburban = false, schematic = schematic, warpID = "in", trackID = name}
	end
	local m3 = middle("M3", {math.huge}, fakeExit{warpSuburban = false, schematic = target, warpID = "T_E", trackID = "t_e"})
	local m2 = middle("M2", {math.huge}, m3)
	local m1 = middle("M1", {40}, fakeExit{warpSuburban = false, schematic = target, warpID = "T_W", trackID = "t_w"})
	local start = {shortcut = "S"}
	local exits = {W = exitTile("W", m1), E = exitTile("E", m2)}
	start.index = {getExits = function() return exits end, getExit = function(_, id) return exits[id] end}
	return start, target
end

T.test("MapPathfinder: the fastest way is taken, by the speed limits of the sections of the ways and the speed of the train", function()
	local function exitFor(speed)
		local start, target = speedSetup()
		local mp = MapPathfinder(start, target)
		mp:setSpeed(speed)
		return assert(mp:findPath())[1].exitOut
	end
	-- At 160 km/h: about 117 s through M1 at 40 km/h, and 2 x 29 s through M2 and M3.
	assert(exitFor(160) == "E", "through two schematics without a limit")
	-- At 40 km/h: 117 s through M1, and 2 x 117 s through M2 and M3.
	assert(exitFor(40) == "W", "the limit does not slow down a slow train")
	-- M2 is 5 km long: 113 s at 160 km/h, and 29 s through M3, more than 117 s through M1.
	local start, target = speedSetup({M2 = 5})
	local mp = MapPathfinder(start, target)
	mp:setSpeed(160)
	assert(assert(mp:findPath())[1].exitOut == "W", "the length of M2 is taken instead of its section")
end)

T.test("MapPathfinder: an electric train goes only through the schematics it can pass under the overhead line, the other trains also through the rest", function()
	local function exitFor(electric, unelectrified)
		local start, target = speedSetup(nil, unelectrified)
		local mp = MapPathfinder(start, target)
		mp:setSpeed(160)
		mp:setElectrified(electric)
		local path = mp:findPath()
		return path and path[1].exitOut
	end
	assert(exitFor(true, {}) == "E", "the fastest way, all electrified")
	assert(exitFor(true, {M3 = true}) == "W", "the slower way, as M3 has no overhead line")
	assert(exitFor(false, {M3 = true}) == "E", "the fastest way for a train which is not electric")
	assert(exitFor(true, {M1 = true, M3 = true}) == nil and exitFor(false, {M1 = true, M3 = true}) == "E", "no way for the electric train")
end)

---The start schematic S has the exit W leading to the target T through the schematic M1, whose way has 2 sections, on the suburban tracks
---when `markOn` is "M1" (its exit to T says so) or "T" (the exit of T it leads to says so), and the exit E leading to T through
---the schematic M2, whose way has 1 section, on long-distance tracks.
local function suburbanSetup(markOn)
	local target = {shortcut = "T", index = {getExits = function() return {} end}}
	local function exitTile(id, destination, suburban)
		return fakeExit({warpID = id, trackID = id, warpSuburban = suburban == true, getWarpDestination = function() return destination end})
	end
	local function middle(name, sections, destination, suburban)
		local schematic = {shortcut = name}
		local exits = {out = exitTile("out", destination, suburban)}
		local speeds = {}
		for i = 1, sections do speeds[i] = math.huge end
		schematic.index = {
			getExits = function() return exits end,
			getExit = function(_, id) return id == "in" and {warpID = "in"} or exits[id] end,
			assertGetRoutingInfo = function() return {traversable = true, speeds = speeds} end,
		}
		return fakeExit{warpSuburban = false, schematic = schematic, warpID = "in", trackID = name}
	end
	local m1 = middle("M1", 2, {schematic = target, warpID = "T_W", trackID = "t_w", warpSuburban = markOn == "T"}, markOn == "M1")
	local m2 = middle("M2", 1, fakeExit{warpSuburban = false, schematic = target, warpID = "T_E", trackID = "t_e"})
	local start = {shortcut = "S"}
	local exits = {W = exitTile("W", m1), E = exitTile("E", m2)}
	start.index = {getExits = function() return exits end, getExit = function(_, id) return exits[id] end}
	return start, target
end

T.test("MapPathfinder: a regional train takes the suburban tracks, and the other trains the long-distance ones, unless the other way is much faster", function()
	local function exitFor(markOn, regional)
		local start, target = suburbanSetup(markOn)
		local mp = MapPathfinder(start, target)
		_Obj = {isTrainElectric = function() return false end}
		mp:setTrain({id = "R1", getMaxSpeed = function() return 160 end, isRegional = function() return regional end})
		return assert(mp:findPath())[1].exitOut
	end
	-- At 160 km/h: about 58 s through M1 and 29 s through M2, which count 3 times longer on the tracks of the other kind.
	assert(exitFor("M1", true) == "W" and exitFor("T", true) == "W", "the regional train on the suburban tracks, marked on either arrow")
	assert(exitFor("M1", false) == "E", "the other train on the long-distance tracks")
	assert(exitFor(nil, true) == "E" and exitFor(nil, false) == "E", "without suburban tracks, the fastest way for both")
end)

T.test("MapPathfinder: a direction change at the start costs 5 minutes, or 20 for a train which is not bidirectional", function()
	local head = {track = "st1"}
	local function exitFor(middleCount, startHead, bidirectional)
		local start, target = reverseSetup(middleCount)
		local mp = MapPathfinder(start, target)
		mp:setStartTile(standingTile, startHead, true)
		if bidirectional == false then
			mp:setBidirectional(false)
		end
		return assert(mp:findPath())[1].exitOut
	end
	-- Each middle schematic has one section of 1.3 km without a speed limit: about 29 s at 160 km/h.
	assert(exitFor(5, head) == "E", "forward through 5 more schematics, about 2.5 minutes")
	assert(exitFor(15, head) == "W", "changing the direction is shorter than 15 more schematics, about 7.3 minutes")
	assert(exitFor(1, nil) == "W", "without a known direction, going backwards is no direction change")
	assert(exitFor(15, head, false) == "E" and exitFor(40, head, false) == "E" and exitFor(45, head, false) == "W", "not bidirectional")
end)

T.test("DispatcherTrain: the exit for a train standing at its first station is reachable from its track", function()
	local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
	_Obj = {trainTracker = {getHead = function() return nil end}, isTrainElectric = function() return nil end}
	for _, exit in ipairs({"W", "E"}) do
		local start, target, exits = mapSetup({[exit] = true})
		_MapIndex = {getSchematicForStation = function(_, name) return name == "Final" and target or start end, getBlockadeEntry = function() return nil end}
		local timetable = {hasStations = function() return true end, getFinalStationName = function() return "Final" end, getMaxSpeed = function() return 100 end, isRegional = function() return false end, currentStation = 1, stations = {{name = "Here"}, {name = "Final"}}}
		assert(DispatcherTrain(start, timetable):getExitTile(standingTile) == exits[exit])
	end
end)

T.test("DispatcherTrain: the way leads to another track of the final station, or to its schematic, if its track cannot be reached", function()
	local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
	_Obj = {trainTracker = {getHead = function() return nil end}, isTrainElectric = function() return nil end}
	-- The final station has tracks 1 and 2. `reachable` tells which tracks can be reached from which exit of the target schematic.
	local function setup(reachable)
		local start, target, exits = mapSetup({W = true, E = true})
		local function trackTile(name) return {stationTrack = name, getLocation = function() return "T:" .. name end} end
		local tracks = {["1"] = trackTile("1"), ["2"] = trackTile("2")}
		T.setStations(target.index, {Final = {tracks = tracks, platforms = {}}})
		target.index.getExit = function(_, id) return {warpID = id} end
		target.doesPathExist = function(_, tiles) return reachable[tiles[1].warpID .. ":" .. tiles[2].stationTrack] == true end
		_MapIndex = {getSchematicForStation = function(_, name) return name == "Final" and target or start end, getBlockadeEntry = function() return nil end}
		local timetable = {id = "R1", hasStations = function() return true end, getFinalStationName = function() return "Final" end, getMaxSpeed = function() return 100 end, isRegional = function() return false end, currentStation = 1, stations = {{name = "Here"}, {name = "Final", track = "1"}}}
		return DispatcherTrain(start, timetable), exits
	end
	-- Track 1 cannot be reached at all, track 2 only through exit W, which leads to T_E.
	for _ = 1, 10 do
		local train, exits = setup({["T_E:2"] = true})
		assert(train:getExitTile(standingTile) == exits.W)
	end
	-- No track can be reached: the train still leaves towards the final station.
	local train = setup({})
	assert(train:getExitTile(standingTile) ~= nil)
end)

T.test("real tiles: a loop passing the same crossing twice", function()
	local layout = {
		["1,6"] = "semaphore3", ["2,6"] = "track-", ["3,6"] = "track+", ["4,6"] = "track-", ["5,6"] = "curve2",
		["6,5"] = "curve1", ["6,4"] = "track|", ["6,3"] = "track|", ["6,2"] = "curve8", ["5,1"] = "curve7",
		["4,1"] = "curve6", ["3,2"] = "curve5", ["3,3"] = "track|", ["3,4"] = "track|", ["3,5"] = "track|",
		["3,7"] = "track|", ["3,8"] = "track|",
	}
	local schematic = {shortcut = "TEST", tiles = {}}
	function schematic:getTile(x, y) return self.tiles[x] and self.tiles[x][y] end
	for x = 1, 7 do
		schematic.tiles[x] = {}
		for y = 1, 8 do
			local t = Tile(schematic, x, y)
			t.id = layout[x .. "," .. y] or ""
			schematic.tiles[x][y] = t
		end
	end
	local path = assert(Pathfinder(schematic:getTile(1, 6), schematic:getTile(3, 8)):findPath(), "no path")
	local crossings = 0
	for _, node in ipairs(path) do if node.tile.x == 3 and node.tile.y == 6 then crossings = crossings + 1 end end
	assert(crossings == 2, "crossing should be passed twice, got " .. crossings)
end)

T.test("of the entries with the same cost, the one set first is explored first, not the one `pairs()` gives", function()
	-- Many tiles, which `pairs()` goes through in an order of their addresses, which changes from run to run.
	local pathfinder = setmetatable({tiles = {}, open = require("lua.core.Pathfinder.SearchQueue")()}, {__index = Pathfinder})
	local tiles = {}
	for i = 1, 50 do
		tiles[i] = {}
		pathfinder:setEntry(tiles[i], 3, {cost = {total = 10}, explored = false})
	end
	-- A cheaper entry set last still goes first.
	local cheap = {}
	pathfinder:setEntry(cheap, 3, {cost = {total = 5}, explored = false})
	local tile = pathfinder:getNextUnexploredTile()
	assert(tile == cheap)
	pathfinder.tiles[cheap][3].explored = true
	for i = 1, 50 do
		tile = pathfinder:getNextUnexploredTile()
		assert(tile == tiles[i], "entry " .. i)
		pathfinder.tiles[tile][3].explored = true
	end
	-- The best direction of a tile is chosen the same way.
	local crossing = {}
	pathfinder:setEntry(crossing, 7, {cost = {total = 10}, explored = false})
	pathfinder:setEntry(crossing, 1, {cost = {total = 10}, explored = false})
	assert(pathfinder:getBestDirFrom(crossing) == 7)
end)

T.test("the map pathfinder explores the schematics with the same cost in the order they have been reached", function()
	local pathfinder = setmetatable({schematics = {}, open = require("lua.core.Pathfinder.SearchQueue")()}, {__index = MapPathfinder})
	local schematics = {}
	for i = 1, 50 do
		schematics[i] = {shortcut = "S" .. i}
		pathfinder:setEntry(schematics[i], "E", {cost = {total = 3}, explored = false, reached = 0})
	end
	for i = 1, 50 do
		local entry = assert(pathfinder:getNextUnexploredEntry())
		assert(entry.schematic == schematics[i] and entry.exitIn == "E", "schematic " .. i)
		entry.explored = true
	end
end)

T.finish()
