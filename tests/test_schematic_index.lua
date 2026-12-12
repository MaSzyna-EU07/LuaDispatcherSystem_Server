-- Schematic Index: data about the tracks drawn on a schematic.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
_Com = T.noop()
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")

-- Three station tracks: S1 in row 1 (x 1-4), S2 in row 2 (x 1-2) and S3 in row 4 (x 4-5).
local data = {name = "Station", shortcut = "ST", w = 5, h = 4, tiles = {}}
local function track(x, y, trackID)
	data.tiles[x .. "," .. y] = {id = "track-", trackID = trackID}
end
for x = 1, 4 do track(x, 1, "S1") end
for x = 1, 2 do track(x, 2, "S2") end
for x = 4, 5 do track(x, 4, "S3") end

T.test("the distance between two tracks is the shortest one between their tiles", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("ST")
	schematic:reload(data)
	local index = schematic.index
	assert(index:getTrackDistance("S1", "S2") == 1)
	assert(index:getTrackDistance("S2", "S1") == 1)
	assert(index:getTrackDistance("S1", "S3") == 3)
	assert(math.abs(index:getTrackDistance("S2", "S3") - math.sqrt(2 ^ 2 + 2 ^ 2)) < 1e-9)
	assert(index:getTrackDistance("S1", "S1") == 0)
	assert(index:getTrackDistance("S1", "nope") == math.huge)
end)

-- A station between the exits W and E, with the semaphores which count and do not count when measuring a way:
--   x:  1    2      3    4       5      6      7     8      9
--      [W]  B1>   A    S_A>    Tm>    M>     <N    S_B>   [E]
-- B1 is a block semaphore before the entrance semaphore S_A, Tm a shunting signal, M a mirror, N a semaphore of the other direction.
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local station = {name = "Counting", shortcut = "CNT", w = 9, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "A", warpID = "W"},
	["2,1"] = {id = "semaphore3", trackID = "A", semaphoreID = "B1"},
	["3,1"] = {id = "track-", trackID = "A"},
	["4,1"] = {id = "semaphore3", trackID = "B", semaphoreID = "S_A", semaphoreAllowTrain = true},
	["5,1"] = {id = "semaphore3", trackID = "B", semaphoreID = "Tm", semaphoreType = SemaphoreType.TM},
	["6,1"] = {id = "semaphore3", trackID = "B", semaphoreID = "M", semaphoreFake = true},
	["7,1"] = {id = "semaphore7", trackID = "B", semaphoreID = "N", semaphoreAllowTrain = true},
	["8,1"] = {id = "semaphore3", trackID = "C", semaphoreID = "S_B", semaphoreAllowTrain = true},
	["9,1"] = {id = "arrow3", trackID = "C", warpID = "E"},
}}

T.test("the length of a way between two exits is the number of semaphores facing the direction of travel", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("CNT")
	schematic:reload(station)
	local index = schematic.index
	assert(index:getExit("W") and index:getExit("E"), "exits")
	local eastwards = assert(index:getRoutingInfo("W", "E"))
	assert(eastwards.traversable and eastwards.semaphores == 3, "B1, S_A and S_B: " .. tostring(eastwards.semaphores))
	local westwards = assert(index:getRoutingInfo("E", "W"))
	assert(westwards.traversable and westwards.semaphores == 1, "only N: " .. tostring(westwards.semaphores))
end)

T.test("each section of a way between two exits has the lowest speed on its tiles, and the ones before the entrance semaphore have none", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("CNT")
	local limited = _Utils.copyTable(station)
	limited.tiles = {}
	for key, tile in pairs(station.tiles) do
		limited.tiles[key] = _Utils.copyTable(tile)
	end
	limited.tiles["3,1"].maxSpeed = 30
	limited.tiles["5,1"].maxSpeed = 60
	limited.tiles["8,1"].maxSpeed = 100
	schematic:reload(limited)
	local speeds = assert(schematic.index:getRoutingInfo("W", "E").speeds)
	-- B1 before the entrance semaphore S_A, whose section goes up to S_B, and S_B, whose section goes up to the exit.
	assert(#speeds == 3 and speeds[1] == math.huge and speeds[2] == 60 and speeds[3] == 100, table.concat(speeds, ", "))
	assert(#schematic.index:getRoutingInfo("E", "W").speeds == 1, "only N")
end)

T.test("an electric train can go between two exits only if the tracks up to the entrance semaphore and of a way from it on are electrified", function()
	---@param unelectrified string[] The tiles without the overhead line.
	local function electrified(unelectrified)
		_Obj = Objects()
		local schematic = _Obj:addSchematic("CNT")
		local copy = _Utils.copyTable(station)
		copy.tiles = {}
		for key, tile in pairs(station.tiles) do
			copy.tiles[key] = _Utils.copyTable(tile)
		end
		for i, key in ipairs(unelectrified) do
			copy.tiles[key].electrified = false
		end
		schematic:reload(copy)
		local index = schematic.index
		return index:getRoutingInfo("W", "E").electrified, index:getRoutingInfo("E", "W").electrified
	end
	local east, west = electrified({})
	assert(east == true and west == true, "all electrified")
	east, west = electrified({"3,1"})
	assert(east == false and west == false, "between W and S_A, and on the way from N")
	east, west = electrified({"9,1"})
	assert(east == false and west == false, "the exit E")
	east, west = electrified({"2,1"})
	assert(east == false and west == false, "B1, before the entrance semaphore S_A")
end)

T.test("a way is as long as the schematic if its length is given, and its sections share it, otherwise 1.3 km for each semaphore", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("CNT")
	schematic:reload(station)
	local index = schematic.index
	local km = index.KM_PER_SEMAPHORE
	assert(math.abs(index:getRoutingInfo("W", "E").km - 3 * km) < 1e-9 and index:getExitSectionLength("E") == km, "no length")
	local long = _Utils.copyTable(station)
	long.length = 6
	schematic:reload(long)
	index = schematic.index
	assert(index:getRoutingInfo("W", "E").km == 6 and index:getRoutingInfo("E", "W").km == 6, "the length of the schematic both ways")
	assert(index:getExitSectionLength("E") == 2, "B1, S_A and S_B share 6 km: " .. index:getExitSectionLength("E"))
	assert(index:getExitSectionLength("W") == 6, "only N")
	assert(index.getSectionLength(nil, 3) == km and index.getSectionLength(6, 3) == 2 and index.getSectionLength(6, 0) == 6)
	-- A way with no semaphore counts as one section, as when the time to pass it is found.
	local plain = {name = "Plain", shortcut = "PL", w = 3, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "P1", warpID = "W"},
		["2,1"] = {id = "track-", trackID = "P1"},
		["3,1"] = {id = "arrow3", trackID = "P1", warpID = "E"},
	}}
	schematic:reload(plain)
	local through = assert(schematic.index:getRoutingInfo("W", "E"))
	assert(through.traversable and through.semaphores == 0 and math.abs(through.km - km) < 1e-9, tostring(through.km))
end)

T.test("the semaphores from a train to the exit it heads to", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("CNT")
	schematic:reload(station)
	local index = schematic.index
	local count, exit = index:countSemaphoresToExit(schematic:assertGetTile(3, 1), 3)
	assert(count == 2 and exit == "E", "S_A and S_B: " .. tostring(count) .. " " .. tostring(exit))
	count, exit = index:countSemaphoresToExit(schematic:assertGetTile(4, 1), 3)
	assert(count == 1 and exit == "E", "the train has passed S_A: " .. tostring(count))
	count, exit = index:countSemaphoresToExit(schematic:assertGetTile(5, 1), 7)
	assert(count == 0 and exit == "W", "no semaphore faces the train going west from Tm: " .. tostring(count) .. " " .. tostring(exit))
	count, exit = index:countSemaphoresToExit(schematic:assertGetTile(9, 1), 3)
	assert(count == 0 and exit == "E", "already at the exit")
end)

T.finish()
