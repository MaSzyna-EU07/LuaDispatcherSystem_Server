local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")

---The register of the tracks the dispatcher holds without a route (see `TrackHold`): e.g. the track a shunting locomotive takes the cars to,
---or the parking track of a train. A held track is taken for every other move, which neither goes over it nor stops on it: the pathfinder
---of the routes keeps off it (see `Pathfinder:setHolder()`), and the trains do not take it for their station track. One track is held for one
---holder at a time. The client is told each change (`SET_TRACK_HOLD`), and the dispatcher may hold a track by hand, or release any hold,
---which stops its holder (see `Objects:releaseTrackByHand()`).
---@class TrackHolds : Class
---@overload fun(): TrackHolds
local TrackHolds = Class:derive("TrackHolds")

---A track held for someone else, which a move waits for (see `ShuntingWaitReason.TRACK_HELD`), and its hold.
---A track a move waits for: held for someone else (see `TrackHolds:findOthers()`), or taken by a train (see `Objects:findTrainWait()`),
---with its route set over it (`route`), or standing on it.
---@alias TrackHoldWait {track: string, hold: {holder: TrackHoldHolder, id: string}, route: boolean?}

---How many seconds a move waits for a track held for another one before the client is told, e.g. a shunting (see `ShuntingProgram`).
TrackHolds.WAIT_LIMIT = 10 * 60

---The ID of the holder of the holds made by hand.
TrackHolds.DISPATCHER_ID = "dyspozytor"

function TrackHolds:new()
	---The holds, by the IDs of their tracks.
	---@type table<string, TrackHold>
	self.holds = {}
end

---Returns the text of what the given wait waits for, as the client is told it (`ShuntingWaitReason.TRACK_HELD`), e.g. `"T1 (manewry SM42-550)"`.
---@param wait TrackHoldWait The wait.
---@return string
function TrackHolds.getWaitText(wait)
	return string.format("%s (%s)", wait.track, Message.toText(TrackHolds.describeWait(wait), "pl"))
end

---Returns the message telling who the given wait waits for, e.g. "manewry SM42-550", or "przebieg pociągu R1" for a route set over the track.
---@param wait TrackHoldWait The wait.
---@return Message
function TrackHolds.describeWait(wait)
	if wait.route then
		return Message("trackHold.route", {id = wait.hold.id})
	end
	return TrackHold.describe(wait.hold)
end

---Returns the first of the given tracks held for someone else than the given holder, and its hold, or `nil` if none is.
---@param trackIDs string[] The tracks.
---@param holder TrackHoldHolder Who asks.
---@param id string The ID of the one who asks.
---@return TrackHoldWait?
function TrackHolds:findOthers(trackIDs, holder, id)
	for i, trackID in ipairs(trackIDs) do
		local hold = self:getOthers(trackID, holder, id)
		if hold then
			return {track = trackID, hold = hold}
		end
	end
	return nil
end

---Returns the hold of the given track, if it is held.
---@param trackID string The track.
---@return TrackHold?
function TrackHolds:get(trackID)
	return self.holds[trackID]
end

---Returns the hold of the given track if it is held for someone else than the given holder, so that the track is taken for that one.
---@param trackID string The track.
---@param holder TrackHoldHolder Who asks.
---@param id string The ID of the one who asks.
---@return TrackHold?
function TrackHolds:getOthers(trackID, holder, id)
	local hold = self.holds[trackID]
	if TrackHold.isOthers(hold, TrackHold.getKey(holder, id)) then
		return hold
	end
	return nil
end

---Holds the given track for the given holder, unless it is held for someone else: then returns `false` and that hold.
---Holding it again for the same holder changes the reason.
---@param trackID string The track.
---@param holder TrackHoldHolder Who for.
---@param id string The ID of the one it is held for.
---@param reason TrackHoldReason Why.
---@return boolean, TrackHold?
function TrackHolds:hold(trackID, holder, id, reason)
	local other = self:getOthers(trackID, holder, id)
	if other then
		return false, other
	end
	local hold = self.holds[trackID]
	if hold and hold.reason == reason then
		return true
	end
	self.holds[trackID] = {holder = holder, id = id, reason = reason}
	_Log.write(string.format("Track %s held for %s", trackID, tostring(TrackHold.describe(self.holds[trackID]))), Severity.INFO)
	_Com:setTrackHold(trackID, self.holds[trackID])
	return true
end

---Releases the given track, whoever it is held for. Returns the hold released, if it has been held.
---@private
---@param trackID string The track.
---@return TrackHold?
function TrackHolds:remove(trackID)
	local hold = self.holds[trackID]
	if not hold then
		return nil
	end
	self.holds[trackID] = nil
	_Log.write(string.format("Track %s released, held for %s", trackID, tostring(TrackHold.describe(hold))), Severity.INFO)
	_Com:setTrackHold(trackID, nil)
	return hold
end

---Releases the given track if it is held for the given holder. Returns whether it has been.
---@param trackID string The track.
---@param holder TrackHoldHolder Who for.
---@param id string The ID of the one it is held for.
---@return boolean
function TrackHolds:release(trackID, holder, id)
	local hold = self.holds[trackID]
	if not hold or TrackHold.isOthers(hold, TrackHold.getKey(holder, id)) then
		return false
	end
	self:remove(trackID)
	return true
end

---Releases all the tracks held for the given holder, e.g. once its moves have finished.
---@param holder TrackHoldHolder Who for.
---@param id string The ID of the one they are held for.
function TrackHolds:releaseAll(holder, id)
	for i, trackID in ipairs(self:getHeldFor(holder, id)) do
		self:remove(trackID)
	end
end

---Returns the IDs of the tracks held for the given holder, sorted.
---@param holder TrackHoldHolder Who for.
---@param id string The ID of the one they are held for.
---@return string[]
function TrackHolds:getHeldFor(holder, id)
	local key = TrackHold.getKey(holder, id)
	local trackIDs = {}
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(self.holds)) do
		if not TrackHold.isOthers(self.holds[trackID], key) then
			table.insert(trackIDs, trackID)
		end
	end
	return trackIDs
end

---Releases the given track by hand, whoever it is held for, see `Objects:releaseTrackByHand()`. Returns the hold released, if it has been held.
---@param trackID string The track.
---@return TrackHold?
function TrackHolds:releaseByHand(trackID)
	return self:remove(trackID)
end

return TrackHolds
