local Message = require("lua.core.Message")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")

---The locking of the switches against being thrown by hand (`j`), as an interlocking locks them ("utwierdzenie zwrotnic"): a switch stays
---as it is while its track is reserved for a route, occupied by a vehicle, or held for a move which sets no route (see `TrackHolds`):
---a shunting, the parking of a train, a run-around, or the way past a substitute signal (see `SubstituteWays:getSwitchLock()`).
---A track held by hand (`tz`), e.g. for track works, does not lock its switches, so that the dispatcher can set them.
---The routes and the moves set the switches of their own ways as before, as they check the tracks themselves (see `Itinerary:getProblems()`,
---`ShuntingJob:setSwitches()`). A switch drawn without a track is locked only on the way past a substitute signal, as its track is not known.
local SwitchLocks = {}

---Returns why the given switch cannot be thrown by hand now, or `nil` if it can, see `SwitchLocks`. Its track is found by the map
---(see `MapIndex:getSwitchTrack()`).
---@param switchID string The switch.
---@return Message?
function SwitchLocks.getLock(switchID)
	local semaphoreID = _Obj.substituteWays:getSwitchLock(switchID)
	if semaphoreID then
		return Message("command.switchLocked", {switch = switchID, semaphore = semaphoreID})
	end
	local trackID = _MapIndex:getSwitchTrack(switchID)
	local track = trackID and _Obj:getTrack(trackID)
	if not track then
		return nil
	end
	local hold = _Obj:getTrackHold(track.id)
	if track.reserved and track.semaphore then
		return Message("command.switchRouteLocked", {switch = switchID, track = track.id, semaphore = track.semaphore.id})
	elseif track.reserved then
		return Message("command.switchReservedLocked", {switch = switchID, track = track.id})
	elseif track.occupied then
		local train = _Obj:getTrackTrain(track)
		if train then
			return Message("command.switchOccupiedBy", {switch = switchID, track = track.id, train = train})
		end
		return Message("command.switchOccupied", {switch = switchID, track = track.id})
	elseif hold and hold.holder ~= TrackHoldHolder.DISPATCHER then
		return Message("command.switchHeld", {switch = switchID, track = track.id, holder = TrackHold.describe(hold)})
	end
	return nil
end

return SwitchLocks
