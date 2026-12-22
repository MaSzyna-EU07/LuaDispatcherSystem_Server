-- A train which is to wait at the next station for its way out of it, as it cannot go onto the line behind it now, e.g. as a train comes
-- the other way on a single track: it does not leave this station while the next one has no place for it to wait on.
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
_Log = {write = function() end}
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local TrainWays = require("lua.core.TrainWays")
local LineWaitReason = require("lua.core.Enums.LineWaitReason")

-- Station Y on the schematic NEXT, entered through its exit W, left through its exit E onto the blockade L: track 1 at a platform, track 2
-- without one. Each track is clear, or taken by the given trains.
local occupants = {}
local function stationTrack(name)
	return {trackID = "y" .. name, stationTrack = name, getTrack = function()
		return {isClear = function() return occupants[name] == nil end, reserved = false, getTimetables = function() return occupants[name] or {} end}
	end}
end
local entrance, wayOut = {warpID = "W", trackID = "inW"}, {warpID = "E", trackID = "outE", isSceneryEnd = function() return false end}
local nextSchematic = {
	shortcut = "NEXT",
	index = T.index({
		hasControllableSemaphores = true,
		stations = {Y = {tracks = {["1"] = stationTrack("1"), ["2"] = stationTrack("2")}, platforms = {["1"] = "1"}}},
		getExit = function(_, id) return ({W = entrance, E = wayOut})[id] end,
	}),
	doesPathExist = function() return true end,
	dispatcher = {trains = {}},
}
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getMapPath = function() return {{schematic = nextSchematic, exitIn = "W", exitOut = "E"}} end

-- Whether a train can go onto L now, and what has been noted for it.
local canEnter, noted = false, nil
local blockadeL = {id = "L", getEntryTrack = function() return {id = "outE"} end}
_MapIndex = {getBlockadeEntry = function(_, trackID) if trackID == "outE" then return blockadeL, 0 end end}
-- The more important trains which will need the tracks of Y soon.
local needed = {}
local timetables = {IC1 = {getPriority = function() return 3 end}}
_Obj = {
	isOnRoute = function(_, track) return track.reserved == true end,
	lineTraffic = {
		canEnter = function() return canEnter end,
		noteRequest = function(_, blockade, id, direction, priority, ready, speed, reason, by) noted = {blockade.id, id, ready, reason, by} end,
	},
	trainTracker = {getLength = function() return nil end, isElectric = function() return nil end},
	getTimetable = function(_, id) return timetables[id] end,
	getTrack = function() return nil end,
}

-- The exit X of this station, towards Y, with no blockade behind it.
local exitX = {warpID = "X", trackID = "outX", isSceneryEnd = function() return false end,
	getWarpDestination = function() return {schematic = nextSchematic, warpID = "W"} end}

---Returns train T1 of the given priority, which stops at Y if so given, at a platform, leaving this station through the exit X.
local function train(priority, stopsAtY)
	occupants, needed, noted, canEnter = {}, {}, nil, false
	nextSchematic.dispatcher.trains = {}
	local y = stopsAtY and {name = "Y", track = "1", arrival = Time.hm(10, 10), departure = Time.hm(10, 11)} or {name = "Y"}
	local t = DispatcherTrain({shortcut = "THIS", name = "This", index = T.index({stations = {}}), dispatcher = {trains = {}}},
		{id = "T1", getPriority = function() return priority end, getMaxSpeed = function() return 80 end,
		stations = {{name = "X", departure = Time.hm(10, 0)}, y, {name = "Z", arrival = Time.hm(10, 30)}}})
	---@diagnostic disable-next-line: duplicate-set-field
	t.getTrainNeedingTrack = function(_, trackID) return needed[trackID] end
	return t
end

T.test("a train which can go on from the next station does not look for a place to wait there", function()
	local t = train(1, false)
	occupants = {["1"] = {"A1"}, ["2"] = {"A2"}}
	canEnter = true
	assert(t:findWaitingRoomAhead(exitX) == nil and noted == nil)
end)

T.test("a freight train waits here if the next station has only a platform to wait on, and is noted as waiting for the blockade behind it, but not ready", function()
	local t = train(1, false)
	assert(t:findWaitingRoomAhead(exitX) == nil and noted == nil, "track 2 without a platform: not noted")
	occupants = {["2"] = {"A2"}}
	local problem, station, blockade = t:findWaitingRoomAhead(exitX)
	assert(problem == "station Y has no track to wait on for blockade L (0 free, 0 trains on their way there)", tostring(problem))
	assert(station == "Y" and blockade and blockade.id == "L" and noted == nil, "only found, not noted")
	assert(t:waitForLine(exitX) == problem)
	assert(noted and noted[1] == "L" and noted[2] == "T1" and noted[3] == false and noted[4] == LineWaitReason.NO_ROOM_AHEAD and noted[5] == "Y")
	-- The way out of this station is not set.
	local letIn, reason, lineID = t:letOntoLine(exitX)
	assert(letIn == false and reason == problem and lineID == "L", tostring(reason))
end)

T.test("a passenger train may wait at a platform, a train stopping there only at a platform, and no train on a track a more important one needs", function()
	local t = train(2, false)
	occupants = {["2"] = {"A2"}}
	assert(t:findWaitingRoomAhead(exitX) == nil, "at the platform of track 1")
	needed = {y1 = "IC1"}
	assert(t:findWaitingRoomAhead(exitX) ~= nil, "IC1 needs it")
	t = train(2, true)
	occupants = {["1"] = {"A1"}}
	assert(t:findWaitingRoomAhead(exitX) ~= nil, "it stops at a platform: not on track 2")
	occupants = {["2"] = {"A2"}}
	needed = {y1 = "IC1"}
	assert(t:findWaitingRoomAhead(exitX) == nil, "it stops on track 1, whatever train needs it")
end)

T.test("each train coming to the next station which leaves it the same way takes a place there", function()
	local t = train(1, false)
	nextSchematic.dispatcher.trains.A3 = {entered = false, steps = {{tile = entrance}, {tile = wayOut}}}
	assert(t:findWaitingRoomAhead(exitX) ~= nil, "A3 takes track 2")
	nextSchematic.dispatcher.trains.A3.entered = true
	assert(t:findWaitingRoomAhead(exitX) == nil, "A3 is there already: it stands on a track, or has gone")
	nextSchematic.dispatcher.trains.A3 = {entered = false, steps = {{tile = entrance}, {tile = {warpID = "W"}}}}
	assert(t:findWaitingRoomAhead(exitX) == nil, "A3 leaves another way")
end)

T.finish()
