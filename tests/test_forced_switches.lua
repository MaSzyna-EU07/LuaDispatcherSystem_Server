-- Forced switches ("rozprucie"): they keep their position, and no route or signal may lead over them until they are unforced.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Tile = require("lua.core.Tile")
local Itinerary = require("lua.core.Pathfinder.Itinerary")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local PathMode = require("lua.core.Enums.PathMode")

local dispatched, sent = {}, {}
_API = {
	eventCreate = function() end,
	eventDispatch = function(_, name) table.insert(dispatched, name) end,
}
_Com = {initSwitch = function() end, setSwitch = function(_, id, state, forced) table.insert(sent, {id, state, forced}) end}
local Switch = require("lua.Devices.Switch")

-------------------------------------------------- Switch
T.test("a forced switch keeps its position until it is unforced", function()
	local switch = Switch("J1")
	switch:forceState(true)
	dispatched = {}
	assert(switch:setState(false) == false)
	assert(switch.state == true and #dispatched == 0, "the state must not change and nothing must be sent to the simulator")
	-- Unforcing sets the switch in the simulator to the position it has been forced into.
	switch:setForced(false)
	assert(dispatched[1] == "j1+", tostring(dispatched[1]))
	assert(switch:setState(false) == true and switch.state == false and dispatched[2] == "j1-")
end)

T.test("the `j` command reports a forced switch", function()
	local com = require("lua.Communication.Communication")()
	local switch = Switch("J2")
	_Obj = {assertGetSwitch = function() return switch end, entrySchedule = require("lua.Traffic.EntrySchedule")(), substituteWays = {getSwitchLock = function() return nil end}}
	_MapIndex = {getSwitchTrack = function() return nil end}
	local notified
	local notify = com.notify
	-- Catches the notification, and is put back below.
	---@diagnostic disable-next-line: duplicate-set-field
	com.notify = function(_, message) notified = tostring(message) end
	com:doCommand("j J2 +")
	assert(notified == nil and switch.state == true, "a switch which is not forced is set silently")
	switch:forceState(true)
	com:doCommand("j J2 -")
	com.notify = notify
	assert(switch.state == true and notified and notified:find("ju J2", 1, true), tostring(notified))
end)

-------------------------------------------------- Switch locks
T.test("the `j` command does not throw a switch whose track is reserved, occupied or held for a move, but held by hand", function()
	local com = require("lua.Communication.Communication")()
	local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
	local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
	local switch = Switch("J3")
	-- J3 lies on T3.
	_MapIndex = {getSwitchTrack = function(_, id) return id == "J3" and "T3" or nil end}
	local track = {id = "T3", reserved = false, occupied = false, semaphore = nil}
	local hold, train, szLock = nil, nil, nil
	_Obj = {
		assertGetSwitch = function() return switch end,
		entrySchedule = require("lua.Traffic.EntrySchedule")(),
		substituteWays = {getSwitchLock = function() return szLock end},
		getTrack = function(_, id) return id == "T3" and track or nil end,
		getTrackHold = function() return hold end,
		getTrackTrain = function() return train end,
	}
	---@type string?
	local notified = nil
	local notify = com.notify
	local function told(text) return notified ~= nil and notified:find(text, 1, true) ~= nil end
	rawset(com, "notify", function(_, message) notified = tostring(message) end)
	local function throw(state)
		notified = nil
		com:doCommand("j J3 " .. (state and "+" or "-"))
		return switch.state == state
	end
	assert(throw(false) and notified == nil, "a free switch is thrown")
	track.reserved, track.semaphore = true, {id = "A"}
	assert(not throw(true) and told("A") and told("su A"), "the route of A: " .. tostring(notified))
	track.semaphore = nil
	assert(not throw(true) and told("T3"), "reserved without a semaphore: " .. tostring(notified))
	track.reserved, track.occupied = false, true
	assert(not throw(true) and told("T3"), "occupied: " .. tostring(notified))
	train = "R1"
	assert(not throw(true) and told("R1"), "occupied by a train: " .. tostring(notified))
	track.occupied = false
	hold = {holder = TrackHoldHolder.SHUNTING, id = "SM42", reason = TrackHoldReason.SHUNTING_HEAD}
	assert(not throw(true) and told("SM42"), "held for a shunting: " .. tostring(notified))
	hold = {holder = TrackHoldHolder.DISPATCHER, id = "dispatcher", reason = TrackHoldReason.DISPATCHER}
	assert(throw(true) and notified == nil, "a track held by hand does not lock its switches: " .. tostring(notified))
	szLock = "B"
	assert(not throw(false) and told("su B"), "the way past Sz: " .. tostring(notified))
	-- Setting a locked switch to the position it is in tells nothing.
	assert(throw(true) and notified == nil)
	rawset(com, "notify", notify)
end)

-------------------------------------------------- Itinerary
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end}
-- Tracks, switches and semaphores for the itinerary and pathfinder tests.
local tracks, switches = {}, {}
local function newTrack(id) tracks[id] = {id = id, occupied = false, reserved = false, isClear = function(self) return not (self.occupied or self.reserved) end} end
newTrack("T1"); newTrack("T2")
switches.J1 = {id = "J1", state = true, forced = false}
_Obj = {
	getTrack = function(_, id) return tracks[id] end,
	assertGetTrack = function(_, id) return assert(tracks[id]) end,
	getSwitch = function(_, id) return switches[id] end,
	assertGetSwitch = function(_, id) return assert(switches[id]) end,
	assertGetSemaphore = function() return {isStop = function() return true end} end,
	substituteWays = {getSwitchLock = function() return nil end},
}

T.test("no itinerary is dispatched over a forced switch", function()
	local itinerary = Itinerary()
	itinerary:setSemaphore("S1")
	itinerary:setSpeed(40)
	itinerary:addTrack("T2")
	itinerary:addSwitch("J1", true, "T2")
	assert(itinerary:canBeDispatched() == true)
	switches.J1.forced = true
	assert(itinerary:canBeDispatched() == false)
	switches.J1.forced = false
end)

T.test("no itinerary is dispatched over a forced switch drawn without a track ID, whose track cannot be checked", function()
	switches.J2 = {id = "J2", state = true, forced = false}
	local itinerary = Itinerary()
	itinerary:setSemaphore("S1")
	itinerary:setSpeed(40)
	itinerary:addTrack("T2")
	itinerary:addSwitch("J2", false, nil)
	assert(itinerary:canBeDispatched() == true, "a switch without a track is set like the other ones")
	switches.J2.forced = true
	assert(itinerary:canBeDispatched() == false)
	assert(pcall(itinerary.examine, itinerary), "the switch without a track is not written")
	switches.J2 = nil
end)

-------------------------------------------------- Pathfinder
-- A straight line from right to left: the start semaphore S1 on x = 5, the switch J1 on x = 3 (its branch goes down-left), the target on x = 1.
--   T1   T1  [J1]  T2  <S1
local layout = {"track-", "track-", "switchL3", "track-", "semaphore7"}
local trackIDs = {"T1", "T1", "T2", "T2", "T2"}
local schematic = {shortcut = "TEST", tiles = {}}
function schematic:getTile(x, y) return self.tiles[x] and self.tiles[x][y] end
for x = 1, 5 do
	schematic.tiles[x] = {}
	for y = 1, 2 do
		local t = Tile(schematic, x, y)
		if y == 1 then
			t.id, t.trackID = layout[x], trackIDs[x]
		end
		schematic.tiles[x][y] = t
	end
end
schematic:getTile(3, 1).switchID = "J1"
local start = schematic:getTile(5, 1)
start.semaphoreID, start.semaphoreAllowTrain = "S1", true
local target = schematic:getTile(1, 1)

local function findPath(ignoreOccupied)
	local pathfinder = Pathfinder(start, target)
	pathfinder:setMode(PathMode.TRAIN)
	pathfinder:setIgnoreOccupied(ignoreOccupied)
	return pathfinder:findPath()
end

T.test("dispatching does not find a path over a forced switch, planning does", function()
	assert(findPath(false) ~= nil, "a path over a switch which is not forced")
	switches.J1.forced = true
	assert(findPath(false) == nil, "a forced switch must not be passed when dispatching")
	assert(findPath(true) ~= nil, "planning and indexing ignore the forced switch, like the occupancy")
	switches.J1.forced = false
end)

T.finish()
