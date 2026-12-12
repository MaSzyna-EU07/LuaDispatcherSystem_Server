-- The blockades and the traffic on them (`LineTraffic`): a train going the other way than the blockade is set turns it only if it is free
-- and no route has been set onto it from its other end, a blockade which leads one way only is never turned, the trains at both ends take
-- turns in batches, and a track is closed only when it is empty.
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
_Com.notify = function(_, text) table.insert(notifications, tostring(text)) end
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

-- Station ST1 with the generator of the blockade B, the line LN, and station ST2 with the entrance semaphore S2_A, which ends the blockade.
-- The blockade has the block sections A1 and L2, with the block semaphore L_1 going forward, and N1 going backward if it leads both ways:
-- The exit semaphore S1_E of ST1 leads onto A1.
-- ST1: S1 | S1_E A1 | gen A1 | exit E  ->  LN: A1 (N1) L_1 L2 exit W2  ->  ST2: exit E (L2) | S2_A X2 | S2
local function project(bidirectional)
	return {version = 6, stations = {
		ST1 = {name = "One", shortcut = "ST1", w = 4, h = 1, tiles = {
			["1,1"] = {id = "track-", trackID = "S1", stationName = "One", stationTrack = "1", trainTarget = true},
			["2,1"] = {id = "semaphore3", trackID = "A1", semaphoreID = "S1_E", semaphoreAllowTrain = true},
			["3,1"] = {id = "blockade3", trackID = "A1", blockadeID = "B"},
			["4,1"] = {id = "arrow3", trackID = "A1", warpID = "E", warp = "LN", warpTargetID = "W"},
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
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD) == true)
	assert(blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a train going the other way waits while a train is on the blockade, and turns it once it is free", function()
	local blockade = load(true)
	_Obj:assertGetTrack("A1"):busy()
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("goes the other way", 1, true), tostring(reason))
	assert(blockade.direction == BlockadeDirection.FORWARD)
	_Obj:assertGetTrack("A1"):free()
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD) == true)
	assert(blockade.direction == BlockadeDirection.BACKWARD)
	-- A train going forward again, e.g. on its own track after the other one, turns it back.
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD) == true and blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a train going the other way waits while a route has been set onto the free blockade from its other end", function()
	local blockade = load(true)
	_Obj:assertGetTrack("A1"):reserve()
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("has a route onto", 1, true), tostring(reason))
	_Obj:assertGetTrack("A1"):unreserve()
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD) == true)
end)

T.test("a blockade set off by hand is turned for the train", function()
	local blockade = load(true)
	blockade:setDirection(BlockadeDirection.OFF)
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD) == true and blockade.direction == BlockadeDirection.BACKWARD)
end)

T.test("a blockade which leads one way only is not turned", function()
	local blockade = load(false)
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, BlockadeDirection.BACKWARD)
	assert(letIn == false and tostring(reason):find("leads only the other way", 1, true), tostring(reason))
	assert(blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a track with a train on it, or with a route set onto it from either end, is not closed, and the client is told why", function()
	local blockade = load(true)
	_Obj:assertGetTrack("L2"):busy()
	_Obj:setBlockadeClosed(blockade, true)
	assert(_Obj.lineTraffic:isClosed(blockade) == false)
	assert(notifications[#notifications]:find("a train is on it", 1, true), notifications[#notifications])
	_Obj:assertGetTrack("L2"):free()
	for i, trackID in ipairs({"A1", "L2"}) do
		_Obj:assertGetTrack(trackID):reserve()
		_Obj:setBlockadeClosed(blockade, true)
		assert(_Obj.lineTraffic:isClosed(blockade) == false, trackID)
		assert(notifications[#notifications]:find("a route has been set onto it, to " .. trackID, 1, true), notifications[#notifications])
		_Obj:assertGetTrack(trackID):unreserve()
	end
end)

T.test("no train is let onto a closed track, and the dispatchers make the plans of the trains again when it is closed and opened", function()
	local blockade = load(true)
	local dispatcher = _Obj:assertGetSchematic("ST1").dispatcher
	dispatcher.trains["R1"] = {}
	_Obj:setBlockadeClosed(blockade, true)
	assert(_Obj.lineTraffic:isClosed(blockade) == true and next(dispatcher.trains) == nil, "closed, and the plans forgotten")
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD)
	assert(letIn == false and tostring(reason):find("is closed", 1, true), tostring(reason))
	dispatcher.trains["R1"] = {}
	_Obj:setBlockadeClosed(blockade, false)
	assert(_Obj.lineTraffic:isClosed(blockade) == false and next(dispatcher.trains) == nil, "opened, and the plans forgotten")
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD) == true)
end)

T.test("a closed track stays closed when its blockade is generated again", function()
	local blockade = load(true)
	_Obj:setBlockadeClosed(blockade, true)
	_LoadSchematics("LN")
	local generated = assert(_Obj:getBlockade("B"))
	assert(generated ~= blockade and _Obj.lineTraffic:isClosed(generated))
end)

T.test("a route by hand onto the line is set only onto a blockade set the way of the train or set off, and not onto a closed track", function()
	local blockade = load(true)
	local schematic = _Obj:assertGetSchematic("ST1")
	local PathMode = require("lua.core.Enums.PathMode")
	---Asks for the route from S1_E to the exit, as by hand, and cancels it after.
	local function setRoute()
		local route = assert(schematic:pathfindTiles(assert(schematic.index:getSemaphore("S1_E")), assert(schematic.index:getExit("E")), PathMode.TRAIN))
		local success = schematic:setRoute(route, "E")
		_Obj:assertGetSemaphore("S1_E"):stop()
		_Obj:assertGetTrack("A1"):unreserve()
		return success
	end
	assert(setRoute() == true, "set forward, the way of the train")
	blockade:setDirection(BlockadeDirection.BACKWARD)
	assert(setRoute() == false, "set the other way")
	assert(notifications[#notifications]:find("blockade B is set the other way", 1, true), notifications[#notifications])
	blockade:setDirection(BlockadeDirection.OFF)
	assert(setRoute() == true, "set off")
	_Obj.lineTraffic:setClosed(blockade, true)
	assert(setRoute() == false, "closed")
	assert(notifications[#notifications]:find("the track of blockade B is closed", 1, true), notifications[#notifications])
end)

T.test("a closed track has its blockade set off", function()
	local blockade = load(true)
	_Obj:setBlockadeClosed(blockade, true)
	assert(blockade.direction == BlockadeDirection.OFF)
end)

T.test("a train is admitted only onto a closed track, and is let onto it, while the other trains are not", function()
	local blockade = load(true)
	_Obj:setBlockadeAdmitted(blockade, "WRK1", true)
	assert(not _Obj.lineTraffic:isAdmitted(blockade, "WRK1"), "the track is open")
	assert(notifications[#notifications]:find("the track is not closed", 1, true), notifications[#notifications])
	_Obj:setBlockadeClosed(blockade, true)
	_Obj:setBlockadeAdmitted(blockade, "WRK1", true)
	assert(_Obj.lineTraffic:isAdmitted(blockade, "WRK1"))
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD, "IC1", 3) == false, "not admitted")
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD, "WRK1", 1) == true and blockade.direction == BlockadeDirection.FORWARD)
end)

T.test("a closed track is closed for the trains not admitted onto it, and for any train only while no train is admitted", function()
	local blockade = load(true)
	assert(not _Obj:isLineClosedFor(blockade, "IC1") and not _Obj:isLineClosedFor(blockade), "open")
	_Obj:setBlockadeClosed(blockade, true)
	assert(_Obj:isLineClosedFor(blockade, "WRK1") and _Obj:isLineClosedFor(blockade), "closed, nobody admitted")
	_Obj:setBlockadeAdmitted(blockade, "WRK1", true)
	assert(not _Obj:isLineClosedFor(blockade, "WRK1"), "admitted")
	assert(_Obj:isLineClosedFor(blockade, "IC1"), "not admitted")
	assert(not _Obj:isLineClosedFor(blockade), "a route for any train may be for WRK1")
end)

T.test("a route by hand may lead onto a closed track while a train is admitted onto it", function()
	local blockade = load(true)
	local schematic = _Obj:assertGetSchematic("ST1")
	local PathMode = require("lua.core.Enums.PathMode")
	_Obj:setBlockadeClosed(blockade, true)
	local function setRoute()
		local route = assert(schematic:pathfindTiles(assert(schematic.index:getSemaphore("S1_E")), assert(schematic.index:getExit("E")), PathMode.TRAIN))
		return schematic:setRoute(route, "E")
	end
	assert(setRoute() == false, "nobody admitted")
	_Obj:setBlockadeAdmitted(blockade, "WRK1", true)
	assert(setRoute() == true, "WRK1 admitted")
end)

T.test("the admission ends when the train has left the closed track, or when the track is opened", function()
	local blockade = load(true)
	_Obj:setBlockadeClosed(blockade, true)
	_Obj:setBlockadeAdmitted(blockade, "WRK1", true)
	_Obj.lineTraffic:update()
	assert(_Obj.lineTraffic:isAdmitted(blockade, "WRK1"), "not let in yet")
	assert(_Obj.lineTraffic:letIn(blockade, BlockadeDirection.FORWARD, "WRK1", 1) == true)
	_Obj.lineTraffic:update()
	assert(_Obj.lineTraffic:isAdmitted(blockade, "WRK1"), "let in, not on the track yet")
	_Obj:assertGetTrack("A1"):busy()
	_Obj.lineTraffic:update()
	_Obj:assertGetTrack("A1"):free()
	_Obj.lineTraffic:update()
	assert(not _Obj.lineTraffic:isAdmitted(blockade, "WRK1"), "has left the track")
	assert(notifications[#notifications]:find("has left the closed track of blockade B", 1, true), notifications[#notifications])
	assert(_Obj.lineTraffic:isClosed(blockade), "still closed for the other trains")
	_Obj:setBlockadeAdmitted(blockade, "WRK2", true)
	_Obj:setBlockadeClosed(blockade, false)
	assert(not _Obj.lineTraffic:isAdmitted(blockade, "WRK2"), "opened")
end)

local Time = require("lua.core.Time")
local FORWARD, BACKWARD = BlockadeDirection.FORWARD, BlockadeDirection.BACKWARD
---Sets the time to the given number of minutes after 10:00.
local function at(minutes)
	_CurrentTime = Time.hm(10, 0) + minutes * 60
end
---Has the given train ask to go onto the blockade every half a minute from the current time up to the given minute, as its dispatcher does,
---so that it is still taken for waiting (see `LineTraffic:noteRequest()`).
local function keepAsking(blockade, id, direction, priority, untilMinute)
	local minute = (_CurrentTime:getInt() - Time.hm(10, 0):getInt()) / 60
	while minute <= untilMinute do
		at(minute)
		_Obj.lineTraffic:noteRequest(blockade, id, direction, priority, true)
		minute = minute + 0.5
	end
	at(untilMinute)
end

T.test("the trains going the way of the blockade go on while the train from the other end has not waited longer than it may", function()
	local blockade = load(true)
	at(0)
	_Obj:assertGetTrack("L2"):busy()
	-- O waits at the far end, while F1 is on the blockade.
	assert(_Obj.lineTraffic:letIn(blockade, BACKWARD, "O", 2) == false)
	keepAsking(blockade, "O", BACKWARD, 2, 5)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F2", 2) == true, "O has waited 5 minutes")
	keepAsking(blockade, "O", BACKWARD, 2, 10.5)
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, FORWARD, "F3", 2)
	assert(letIn == false and tostring(reason):find("O waits at the other end", 1, true), tostring(reason))
	_Obj:assertGetTrack("L2"):free()
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F3", 2) == false, "the blockade is free, but O goes first")
	assert(_Obj.lineTraffic:letIn(blockade, BACKWARD, "O", 2) == true and blockade.direction == BACKWARD)
	assert(_Obj.lineTraffic.requests["B"]["O"] == nil, "let in, and no longer waiting")
end)

T.test("a more important train from the other end always goes first, and a less important one waits however long", function()
	local blockade = load(true)
	at(0)
	keepAsking(blockade, "O", BACKWARD, 3, 0.5)
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, FORWARD, "F", 2)
	assert(letIn == false and tostring(reason):find("O waits at the other end of blockade B, more important", 1, true), tostring(reason))
	blockade = load(true)
	at(0)
	keepAsking(blockade, "O", BACKWARD, 1, 60)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F", 2) == true, "a less important train has waited an hour")
end)

T.test("a less important train follows a more important one while a more important train waits at the other end, if it is at least as fast", function()
	local blockade = load(true)
	at(0)
	-- The express E1 (120 km/h) goes onto the blockade, and the express O waits at the other end.
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "E1", 3, 120) == true)
	_Obj:assertGetTrack("A1"):busy()
	keepAsking(blockade, "O", BACKWARD, 3, 1)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "R1", 2, 100) == false, "slower than E1")
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "R2", 2, 120) == true, "as fast as E1")
	-- R3 would follow R2, which is not more important than itself.
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "R3", 2, 160) == false, "follows R2")
	-- With E1 gone from the blockade, nobody is followed.
	blockade = load(true)
	at(0)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "E1", 3, 120) == true)
	keepAsking(blockade, "O", BACKWARD, 3, 1)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "R2", 2, 120) == false, "E1 has gone")
end)

T.test("a free blockade is turned for a train from the other end of the same importance only once it has waited longer than it may, or no train goes the way it is set", function()
	local blockade = load(true)
	at(0)
	_Obj.lineTraffic:noteRequest(blockade, "F", FORWARD, 2, true)
	local letIn, reason = _Obj.lineTraffic:letIn(blockade, BACKWARD, "O", 2)
	assert(letIn == false and tostring(reason):find("F goes onto blockade B from the other end first", 1, true), tostring(reason))
	at(1)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F", 2) == true and blockade.direction == FORWARD)
	-- With no train waiting the way the blockade is set, the train from the other end turns it at once.
	assert(_Obj.lineTraffic:letIn(blockade, BACKWARD, "O", 2) == true and blockade.direction == BACKWARD)
end)

T.test("a train which has not asked for a while, or could not go anyway, keeps no train waiting", function()
	local blockade = load(true)
	at(0)
	_Obj.lineTraffic:noteRequest(blockade, "O", BACKWARD, 2, true)
	at(20)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F", 2) == true, "O has not asked for 20 minutes")
	assert(_Obj.lineTraffic.requests["B"]["O"] == nil, "forgotten")
	at(0)
	for minute = 0, 11, 0.5 do
		at(minute)
		_Obj.lineTraffic:noteRequest(blockade, "O", BACKWARD, 2, false)
	end
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F2", 2) == true, "O has no track at this end")
end)

T.test("a blockade set off is turned for the most important train, of the same importance for the one which has waited the longest", function()
	local blockade = load(true)
	blockade:setDirection(BlockadeDirection.OFF)
	at(0)
	_Obj.lineTraffic:noteRequest(blockade, "F", FORWARD, 2, true)
	at(1)
	assert(_Obj.lineTraffic:letIn(blockade, BACKWARD, "O", 2) == false, "F has waited longer")
	assert(_Obj.lineTraffic:letIn(blockade, BACKWARD, "E", 3) == true and blockade.direction == BACKWARD, "more important")
end)

T.test("a blockade is used both ways while it is set backward, and for half an hour after a train has gone or waited to go backward", function()
	local blockade = load(true)
	at(0)
	assert(_Obj.lineTraffic:isUsedBothWays(blockade) == false)
	_Obj.lineTraffic:noteRequest(blockade, "O", BACKWARD, 2, false)
	assert(_Obj.lineTraffic:isUsedBothWays(blockade) == true)
	at(31)
	assert(_Obj.lineTraffic:isUsedBothWays(blockade) == false)
	blockade:setDirection(BACKWARD)
	at(100)
	assert(_Obj.lineTraffic:isUsedBothWays(blockade) == true, "set backward")
	blockade:setDirection(FORWARD)
	assert(_Obj.lineTraffic:isUsedBothWays(blockade) == false, "set backward over half an hour ago")
end)

T.test("the trains on their way along a blockade are counted, and one with a route onto it which has not entered it yet", function()
	local blockade = load(true)
	assert(_Obj.lineTraffic:countTrainsOnWay(blockade, FORWARD) == 0)
	_Obj:assertGetTrack("A1"):reserve()
	assert(_Obj.lineTraffic:countTrainsOnWay(blockade, FORWARD) == 1 and _Obj.lineTraffic:countTrainsOnWay(blockade, BACKWARD) == 0)
	-- A train on the blockade set forward does not go backward, to the station at the other end.
	local getTimetables = blockade.blocks[2].track.getTimetables
	blockade.blocks[2].track.getTimetables = function() return {"F1"} end
	assert(_Obj.lineTraffic:countTrainsOnWay(blockade, FORWARD) == 2 and _Obj.lineTraffic:countTrainsOnWay(blockade, BACKWARD) == 0)
	-- Only the trains for which the condition holds, e.g. the ones ending their run at the other end, are counted.
	assert(_Obj.lineTraffic:countTrainsOnWay(blockade, FORWARD, function(id) return id ~= "F1" end) == 1, "the route only")
	blockade.blocks[2].track.getTimetables = getTimetables
end)

T.test("a train waits from the time it is ready, not from the time it has first asked without a track at the other end", function()
	local blockade = load(true)
	for minute = 0, 20, 0.5 do
		at(minute)
		_Obj.lineTraffic:noteRequest(blockade, "O", BACKWARD, 2, false)
	end
	keepAsking(blockade, "O", BACKWARD, 2, 25)
	assert(_Obj.lineTraffic:letIn(blockade, FORWARD, "F", 2) == true, "O ready for 5 minutes only")
end)

T.finish()
