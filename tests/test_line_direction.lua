-- The direction of a blockade, set for the trains let onto it: a train going the other way than the blockade is set turns it only if it
-- is free and no route has been set onto it from its other end, and a blockade which leads one way only is never turned.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
-- `main.lua` sets up the real logger when loaded; keep the test output quiet.
local realPrint = print
print = function() end
require("lua.main")
print = realPrint
_Log = {write = function() end}
_Com = T.noop()
local notifications = {}
---@diagnostic disable-next-line: duplicate-set-field
_Com.notify = function(text) table.insert(notifications, text) end
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
local Objects = require("lua.Objects")
local MapIndex = require("lua.MapIndex")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

-- Station ST1 with the generator of the blockade B, the line LN, and station ST2 with the entrance semaphore S2_A, which ends the blockade.
-- The blockade has the block sections A1 and L2, with the block semaphore L_1 going forward, and N1 going backward if it leads both ways:
-- ST1: S1 | gen A1 | exit E  ->  LN: A1 (N1) L_1 L2 exit W2  ->  ST2: exit E (L2) | S2_A X2 | S2
local function project(bidirectional)
	return {version = 6, stations = {
		ST1 = {name = "One", shortcut = "ST1", w = 3, h = 1, tiles = {
			["1,1"] = {id = "track-", trackID = "S1", stationName = "One", stationTrack = "1", trainTarget = true},
			["2,1"] = {id = "blockade3", trackID = "A1", blockadeID = "B"},
			["3,1"] = {id = "arrow3", trackID = "A1", warpID = "E", warp = "LN", warpTargetID = "W"},
		}},
		LN = {name = "Line", shortcut = "LN", w = 5, h = 1, tiles = {
			["1,1"] = {id = "arrow7", trackID = "A1", warpID = "W", warp = "ST1", warpTargetID = "E"},
			["2,1"] = bidirectional and {id = "semaphore7", trackID = "A1", semaphoreID = "N1"} or {id = "track-", trackID = "A1"},
			["3,1"] = {id = "semaphore3", trackID = "L2", semaphoreID = "L_1"},
			["4,1"] = {id = "track-", trackID = "L2"},
			["5,1"] = {id = "arrow3", trackID = "L2", warpID = "W2", warp = "ST2", warpTargetID = "E"},
		}},
		ST2 = {name = "Two", shortcut = "ST2", w = 3, h = 1, tiles = {
			["1,1"] = {id = "arrow7", trackID = "L2", warpID = "E", warp = "LN", warpTargetID = "W2"},
			["2,1"] = {id = "semaphore3", trackID = "X2", semaphoreID = "S2_A", semaphoreAllowTrain = true},
			["3,1"] = {id = "track-", trackID = "S2", stationName = "Two", stationTrack = "1", trainTarget = true},
		}},
	}}
end

local current
_Filename = "test.lua"
_Utils.loadFile = function() return json.encode(current) end
---Loads a new project, with the blockade leading both ways or one way only, and returns the blockade.
---@param bidirectional boolean
---@return Blockade
local function load(bidirectional)
	_Obj = Objects()
	_MapIndex = MapIndex()
	current = project(bidirectional)
	_LoadSchematics()
	return assert(_Obj:getBlockade("B"))
end

T.test("the tracks at the ends of a blockade tell the blockade a train enters and the way it goes on it", function()
	local blockade = load(true)
	local entered, direction = _MapIndex:getBlockadeEntry("A1")
	assert(entered == blockade and direction == BlockadeDirection.FORWARD)
	entered, direction = _MapIndex:getBlockadeEntry("L2")
	assert(entered == blockade and direction == BlockadeDirection.BACKWARD)
	assert(_MapIndex:getBlockadeEntry("S1") == nil and _MapIndex:getBlockadeEntry(nil) == nil)
end)

T.test("a train going the way the blockade is set is let in, also behind another train", function()
	local blockade = load(true)
	_Obj:assertGetTrack("L2"):busy()
	assert(blockade:letIn(BlockadeDirection.FORWARD) == true)
	assert(blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a train going the other way waits while a train is on the blockade, and turns it once it is free", function()
	local blockade = load(true)
	_Obj:assertGetTrack("A1"):busy()
	local letIn, reason = blockade:letIn(BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("goes the other way", 1, true), tostring(reason))
	assert(blockade.direction == BlockadeDirection.FORWARD)
	_Obj:assertGetTrack("A1"):free()
	assert(blockade:letIn(BlockadeDirection.BACKWARD) == true)
	assert(blockade.direction == BlockadeDirection.BACKWARD)
	-- A train going forward again, e.g. on its own track after the other one, turns it back.
	assert(blockade:letIn(BlockadeDirection.FORWARD) == true and blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a train going the other way waits while a route has been set onto the free blockade from its other end", function()
	local blockade = load(true)
	_Obj:assertGetTrack("A1"):reserve()
	local letIn, reason = blockade:letIn(BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("has a route onto", 1, true), tostring(reason))
	_Obj:assertGetTrack("A1"):unreserve()
	assert(blockade:letIn(BlockadeDirection.BACKWARD) == true)
end)

T.test("a blockade set off by hand is turned for the train", function()
	local blockade = load(true)
	blockade:setDirection(BlockadeDirection.OFF)
	assert(blockade:letIn(BlockadeDirection.BACKWARD) == true and blockade.direction == BlockadeDirection.BACKWARD)
end)

T.test("a blockade which leads one way only is not turned", function()
	local blockade = load(false)
	local letIn, reason = blockade:letIn(BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("leads only the other way", 1, true), tostring(reason))
	assert(blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a track with a train on it, or with a route set onto it from either end, is not closed, and the client is told why", function()
	local blockade = load(true)
	_Obj:assertGetTrack("L2"):busy()
	_Obj:setBlockadeClosed(blockade, true)
	assert(blockade.closed == false)
	assert(notifications[#notifications]:find("a train is on it", 1, true), notifications[#notifications])
	_Obj:assertGetTrack("L2"):free()
	for i, trackID in ipairs({"A1", "L2"}) do
		_Obj:assertGetTrack(trackID):reserve()
		_Obj:setBlockadeClosed(blockade, true)
		assert(blockade.closed == false, trackID)
		assert(notifications[#notifications]:find("a route has been set onto it, to " .. trackID, 1, true), notifications[#notifications])
		_Obj:assertGetTrack(trackID):unreserve()
	end
end)

T.test("no train is let onto a closed track, and the dispatchers make the plans of the trains again when it is closed and opened", function()
	local blockade = load(true)
	local dispatcher = _Obj:assertGetSchematic("ST1").dispatcher
	dispatcher.trains["R1"] = {}
	_Obj:setBlockadeClosed(blockade, true)
	assert(blockade.closed == true and next(dispatcher.trains) == nil, "closed, and the plans forgotten")
	local letIn, reason = blockade:letIn(BlockadeDirection.FORWARD)
	assert(letIn == false and tostring(reason):find("is closed", 1, true), tostring(reason))
	dispatcher.trains["R1"] = {}
	_Obj:setBlockadeClosed(blockade, false)
	assert(blockade.closed == false and next(dispatcher.trains) == nil, "opened, and the plans forgotten")
	assert(blockade:letIn(BlockadeDirection.FORWARD) == true)
end)

T.test("a closed track stays closed when its blockade is generated again", function()
	local blockade = load(true)
	_Obj:setBlockadeClosed(blockade, true)
	_LoadSchematics("LN")
	local generated = assert(_Obj:getBlockade("B"))
	assert(generated ~= blockade and generated.closed == true)
end)

T.finish()
