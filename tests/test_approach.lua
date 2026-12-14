-- Approaching trains: track boundaries through exits, and trains leaving through an exit not taken for approaching ones.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly (SchematicIndex:generateBoundaries()).
---@diagnostic disable: invisible
_TileDB = require("lua.core.TileDatabase")()
require("lua.main_utils")
local Tile = require("lua.core.Tile")
local Schematic = require("lua.Schematic")
local SchematicIndex = require("lua.core.SchematicIndex")
local Dispatcher = require("lua.Dispatcher.Dispatcher")
local TrainTracker = require("lua.TrainTracker")
local Track = require("lua.Devices.Track")
_Utils = require("lua.core.utils")

-- Station schematic ST: station track S (x = 1, 2), exit track X (x = 3, 4) with the exit E on x = 4.
-- Line schematic LN: the exit W on x = 1 (track L1), L1 on x = 1..3, L2 on x = 4..6.
--   ST:  S   S   X  [E] ==warp==  LN: [W]  L1  L1  L2  L2  L2
local function build(shortcut, ids, trackIDs)
	local schematic = setmetatable({shortcut = shortcut, tiles = {}, w = #ids, h = 1}, {__index = Schematic})
	schematic.say = function() end
	for x = 1, #ids do
		local t = Tile(schematic, x, 1)
		t.id, t.trackID = ids[x], trackIDs[x]
		schematic.tiles[x] = {t}
	end
	schematic.index = SchematicIndex(schematic)
	schematic.index:generateBoundaries()
	return schematic
end
local ST = build("ST", {"track-", "track-", "track-", "arrow3"}, {"S", "S", "X", "X"})
local LN = build("LN", {"arrow7", "track-", "track-", "track-", "track-", "track-"}, {"L1", "L1", "L1", "L2", "L2", "L2"})
local exitE, exitW = ST:assertGetTile(4, 1), LN:assertGetTile(1, 1)
exitE.warpID, exitE.warp, exitE.warpTargetID = "E", "LN", "W"
exitW.warpID, exitW.warp, exitW.warpTargetID = "W", "ST", "E"
ST.index.exits = {E = exitE}
LN.index.exits = {W = exitW}

local schematics = {ST = ST, LN = LN}
local tracks = {}
for _, id in ipairs({"S", "X", "L1", "L2"}) do
	tracks[id] = {id = id, occupied = false, reserved = false, vehicles = {}, getTimetable = Track.getTimetable, getTimetables = Track.getTimetables, getVehicles = Track.getVehicles}
end
_Obj = {
	getSchematicList = function() return {"LN", "ST"} end,
	getSchematics = function() return {LN, ST} end,
	getSchematic = function(_, id) return schematics[id] end,
	assertGetSchematic = function(_, id) return assert(schematics[id]) end,
	getTrack = function(_, id) return tracks[id] end,
	getSwitch = function() return nil end,
	trainTracker = TrainTracker(),
}
_API = {trainGetName = function(_, vehicle) return vehicle.timetable end, canReadConsists = function() return false end, canReadCabs = function() return false end}
_Log = {write = function() end}
_MapIndex = require("lua.core.MapIndex")()
_MapIndex:generate(_Obj:getSchematics())

T.test("boundaries through exits, in both directions", function()
	local out = assert(ST.index:getBoundary("X", "L1"), "X -> L1")
	assert(out.tile == exitW and out.dir == 3, tostring(out.dir))
	local back = assert(LN.index:getBoundary("L1", "X"), "L1 -> X")
	assert(back.tile == exitE and back.dir == 7, tostring(back.dir))
	assert(ST.index:getBoundary("X", "L2") == nil and ST.index:getBoundary("S", "X").dir == 3)
end)

---A vehicle enters a track, as in `Track:addVehicle()`.
local function enter(trackID, vehicle)
	_Obj.trainTracker:onVehicleEnter(tracks[trackID], vehicle)
	tracks[trackID].vehicles[vehicle] = (tracks[trackID].vehicles[vehicle] or 0) + 1
	tracks[trackID].occupied = true
end
local function leave(trackID)
	tracks[trackID].vehicles, tracks[trackID].occupied = {}, false
end
local dispatcher = setmetatable({schematic = ST}, {__index = Dispatcher})

T.test("a train leaving through the exit is not approaching it", function()
	_Ticks = 0
	local v = {timetable = "OUT"}
	enter("X", v)
	_Ticks = 1
	enter("L1", v)
	leave("X")
	local head = assert(_Obj.trainTracker:getHead("OUT"), "no front of " .. "OUT")
	assert(head.track == "L1" and head.from == "X" and head.tile == exitW and head.dir == 3, "the direction is known across the exit")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == nil)
	leave("L1")
end)

T.test("a fast train whose front is already further away is not approaching", function()
	_Ticks = 30
	local v = {timetable = "FAST"}
	enter("X", v)
	_Ticks = 31
	enter("L1", v)
	_Ticks = 32
	enter("L2", v)
	leave("X")
	-- The scan stops on L1, where the rear of the train still is.
	local head = assert(_Obj.trainTracker:getHead("FAST"), "no front of " .. "FAST")
	assert(head.track == "L2")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == nil)
	leave("L1"); leave("L2")
end)

T.test("a train coming towards the exit is approaching it", function()
	_Ticks = 10
	local v = {timetable = "IN"}
	enter("L2", v)
	_Ticks = 11
	enter("L1", v)
	leave("L2")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "IN")
	leave("L1")
end)

T.test("a train of unknown direction is taken as approaching, as before", function()
	tracks.L1.vehicles, tracks.L1.occupied = {[{timetable = "UNKNOWN"}] = 1}, true
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "UNKNOWN")
	leave("L1")
end)

T.test("the rear of a train which has come in does not hide the train approaching on the same track", function()
	-- A_GONE has come in through L2 and L1, and its rear is still on L1.
	local gone, coming = {timetable = "A_GONE"}, {timetable = "B_COMING"}
	_Ticks = 70
	enter("L2", gone)
	_Ticks = 71
	enter("L1", gone)
	_Ticks = 72
	enter("X", gone)
	leave("L2")
	_Ticks = 73
	enter("L2", coming)
	_Ticks = 74
	enter("L1", coming)
	assert(_Obj.trainTracker:getHead("A_GONE").track == "X")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "B_COMING")
	leave("L1"); leave("L2"); leave("X")
end)

T.test("a train known to be approaching goes before a train whose front is not known", function()
	local coming = {timetable = "B_COMING2"}
	_Ticks = 80
	enter("L2", coming)
	_Ticks = 81
	enter("L1", coming)
	tracks.L1.vehicles[{timetable = "A_UNKNOWN"}] = 1
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "B_COMING2")
	leave("L1"); leave("L2")
	-- Without the approaching train, the one of unknown direction is taken, as before.
	tracks.L1.vehicles, tracks.L1.occupied = {[{timetable = "A_UNKNOWN"}] = 1}, true
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "A_UNKNOWN")
	leave("L1")
end)

T.test("of two trains coming on one track, the one which has entered it first is approaching, whatever their numbers", function()
	-- Z_FIRST has entered L1 before A_SECOND, which has come onto the same block section behind it.
	local first, second = {timetable = "Z_FIRST"}, {timetable = "A_SECOND"}
	_Ticks = 100
	enter("L2", first)
	_Ticks = 101
	enter("L1", first)
	leave("L2")
	_Ticks = 102
	enter("L2", second)
	_Ticks = 103
	enter("L1", second)
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "Z_FIRST", tostring(dispatcher:getApproachingTrainTimetableForExit(exitE)))
	-- Z_FIRST has come in: A_SECOND is approaching now.
	_Ticks = 104
	enter("X", first)
	tracks.L1.vehicles[first] = nil
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "A_SECOND")
	leave("L1"); leave("L2"); leave("X")
end)

T.test("a train which has come in through the exit does not hide the train coming behind it", function()
	-- The locomotive of IN_DONE has come in through L1 to X, and only its wagons, which do not tell their train, are still on L1.
	local loco, coming = {timetable = "IN_DONE"}, {timetable = "COMING"}
	_Ticks = 90
	enter("L1", loco)
	_Ticks = 91
	enter("X", loco)
	tracks.L1.vehicles = {[{}] = 1}
	_Ticks = 92
	enter("L2", coming)
	assert(_Obj.trainTracker:getHead("IN_DONE").track == "X")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "COMING")
	leave("L2")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == nil, "only the rear of IN_DONE")
	leave("L1"); leave("X")
	-- Wagons standing alone hide what is behind them, as before.
	tracks.L1.vehicles, tracks.L1.occupied = {[{}] = 1}, true
	enter("L2", coming)
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "none")
	leave("L1"); leave("L2")
end)

T.test("a train whose front is on a track not reported as occupied yet is approaching, not leaving", function()
	-- The front of COMING2 has entered L1 from L2, but the simulator has not reported L1 as occupied yet,
	-- so the scan goes through L1 and finds the rear of the train on L2.
	local coming = {timetable = "COMING2"}
	_Ticks = 100
	enter("L2", coming)
	_Ticks = 101
	enter("L1", coming)
	tracks.L1.occupied = false
	assert(_Obj.trainTracker:getHead("COMING2").track == "L1")
	assert(dispatcher:getApproachingTrainTimetableForExit(exitE) == "COMING2")
	leave("L1"); leave("L2")
end)

T.test("an axle moving between the parts of a track the vehicle has left does not move the front back", function()
	_Ticks = 20
	local v = {timetable = "FLICKER"}
	enter("L2", v)
	_Ticks = 21
	enter("L1", v)
	-- The rear axles of the vehicle are still on L2, and one of them moves to another part of it.
	enter("L2", v)
	local head = assert(_Obj.trainTracker:getHead("FLICKER"), "no front of " .. "FLICKER")
	assert(head.track == "L1" and head.from == "L2", head.track .. " from " .. tostring(head.from))
end)

T.finish()
