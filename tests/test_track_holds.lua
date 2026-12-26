-- The tracks the dispatcher holds without a route (`TrackHolds`): one holder at a time, released by it or by hand, and the client told each change.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local TrackHolds = require("lua.Dispatcher.TrackHolds")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHold = require("lua.core.TrackHold")

local sent, available = {}, {}
_Obj = {onTrackAvailable = function(_, trackID) table.insert(available, trackID) end}
_Com = setmetatable({setTrackHold = function(_, trackID, hold) table.insert(sent, trackID .. "=" .. (hold and TrackHold.getKey(hold.holder, hold.id) or "-")) end}, {__index = function() return function() end end})

T.test("a track is held for one holder at a time, released by it or by hand, and the client is told each change", function()
	sent = {}
	local holds = TrackHolds()
	assert(holds:hold("A", TrackHoldHolder.SHUNTING, "SM42", TrackHoldReason.SHUNTING_TARGET))
	assert(holds:hold("A", TrackHoldHolder.SHUNTING, "SM42", TrackHoldReason.SHUNTING_TARGET) and #sent == 1, "again: nothing changes")
	local held, other = holds:hold("A", TrackHoldHolder.PARKING, "R1", TrackHoldReason.PARKING)
	assert(not held and other and other.id == "SM42")
	assert(holds:getOthers("A", TrackHoldHolder.TRAIN, "R1") and not holds:getOthers("A", TrackHoldHolder.SHUNTING, "SM42") and not holds:getOthers("B", TrackHoldHolder.TRAIN, "R1"))
	assert(not holds:release("A", TrackHoldHolder.PARKING, "R1") and holds:get("A"), "not by another")
	assert(holds:hold("B", TrackHoldHolder.SHUNTING, "SM42", TrackHoldReason.SHUNTING_TARGET))
	assert(table.concat(holds:getHeldFor(TrackHoldHolder.SHUNTING, "SM42"), ",") == "A,B")
	holds:releaseAll(TrackHoldHolder.SHUNTING, "SM42")
	assert(not holds:get("A") and not holds:get("B"))
	assert(holds:hold("C", TrackHoldHolder.DISPATCHER, TrackHolds.DISPATCHER_ID, TrackHoldReason.DISPATCHER))
	assert(holds:releaseByHand("C").holder == TrackHoldHolder.DISPATCHER and holds:releaseByHand("C") == nil)
	assert(table.concat(sent, ",") == "A=1:SM42,B=1:SM42,A=-,B=-,C=3:dyspozytor,C=-", table.concat(sent, ","))
	assert(table.concat(available, ",") == "A,B,C", "the dispatchers are told of each track released: " .. table.concat(available, ","))
	assert(tostring(TrackHold.describe({holder = TrackHoldHolder.SHUNTING, id = "SM42", reason = 0})):find("SM42", 1, true))
	local holder, id = TrackHold.parseKey(TrackHold.getKey(TrackHoldHolder.TRAIN, "ROJ:1"))
	assert(holder == TrackHoldHolder.TRAIN and id == "ROJ:1", "the key is read back")
end)

T.finish()
