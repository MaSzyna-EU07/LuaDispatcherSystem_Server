local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---The methods of `DispatcherTrain` executed when something happens to a route set for a train (see `SetRoutes`): the route is cut,
---or taken by another train, and the train goes back in its plan. A substitute signal which goes out before the train has passed it
---is lit again without that, see `SubstituteWays`. A substitute signal lit by hand for the train is taken as its route.
---Kept in a file of their own, and added to `DispatcherTrain` when it is loaded.
---@class DispatcherTrain
local DispatcherTrain = {}

---Returns the step out of which the route from the given semaphore has been set for this train (see `SetRoutes`), if it has been,
---and this train has not gone on past that step yet: out of an earlier step, or out of the current one in part, the rest to be set from
---a semaphore further on. Returns `nil` otherwise, e.g. for a route set for another train, or one this train has passed.
---@private
---@param semaphoreID string The ID of the semaphore.
---@return integer?
function DispatcherTrain:getStepOfOwnRoute(semaphoreID)
	local stepIndex = _Obj.setRoutes:getStep(semaphoreID, self.timetable.id, self.schematic)
	if not stepIndex or stepIndex > self.step or (stepIndex == self.step and not self.steps[stepIndex].resumeSemaphore) then
		return nil
	end
	return stepIndex
end

---Takes this train back in its plan to the given semaphore, the route from it having been set out of the given step, so that the route
---is set again from there: if the route has been set out of the last step dispatched, or only partially out of the current one,
---the train goes back in its plan to that step, and the rest of the route is set again from that semaphore on the next tick.
---If routes out of later steps have been set already, e.g. as the next stop is passed without a wait, only that route is set again,
---see `:setPendingRoutes()`, as going back in the plan would set the later routes again.
---A train already taken back to an earlier semaphore of the same step stays there, as the route set again from that one goes
---through the given one too (see `:comesAfterResume()`): e.g. a train in front which has taken a route through the station passes
---each of its semaphores in turn.
---@private
---@param semaphoreID string The ID of the semaphore.
---@param stepIndex integer The step the route from it leads out of.
function DispatcherTrain:takeBackTo(semaphoreID, stepIndex)
	if stepIndex == self.step and self:comesAfterResume(semaphoreID) then
		return
	end
	if stepIndex >= self.step - 1 then
		self.step = stepIndex
		local step = self.steps[stepIndex]
		local tile = self.schematic.index:getSemaphore(semaphoreID)
		step.resumeSemaphore, step.resumeFrom = semaphoreID, tile and tile:getSemaphorePrevTrackID()
	else
		self.pendingRoutes[semaphoreID] = stepIndex
	end
end

---Returns whether the given semaphore comes after the semaphore this train goes on from on its current step (see `TrainStep.resumeSemaphore`),
---on the best route from that one to the next step (see `:findRoute()`), so that the route set from that one goes through the given one.
---@private
---@param semaphoreID string The ID of the semaphore.
---@return boolean
function DispatcherTrain:comesAfterResume(semaphoreID)
	local step, nextStep = self.steps[self.step], self.steps[self.step + 1]
	local resumeTile = step.resumeSemaphore and self.schematic.index:getSemaphore(step.resumeSemaphore)
	local route = resumeTile and nextStep and self:findRoute(resumeTile, nextStep.tile, true)
	if route then
		for i, itinerary in ipairs(route.itineraries) do
			if i > 1 and itinerary.semaphore == semaphoreID then
				return true
			end
		end
	end
	return false
end

---Sets the route from the given semaphore again, if it has been set for this train (see `:getStepOfOwnRoute()`) and cut before the train
---has passed the semaphore, as another train has entered a track of it, e.g. a train rolling back onto the track this train was to stop on:
---the semaphore has shown its stop signal then (see `Track:busy()`). The rest of the route, still reserved, is unreserved, and the train
---goes back in its plan to that semaphore (see `:takeBackTo()`): the route is set again once its way is free, maybe to another track.
---Nothing is done if any vehicle of this train is on a track of that route, or on the track entered, as it is this train which has entered it.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The track entered by the other train.
function DispatcherTrain:onRouteCut(semaphoreID, trackID)
	local stepIndex = self:getStepOfOwnRoute(semaphoreID)
	if not stepIndex then
		return
	end
	local semaphore = _Obj:getSemaphore(semaphoreID)
	local tracks = semaphore and semaphore:getReservedTracks() or {}
	-- This train itself may have come onto the track another way, e.g. by a route set by hand.
	table.insert(tracks, _Obj:getTrack(trackID))
	for i, track in ipairs(tracks) do
		if self:isOnTrack(track) then
			return
		end
	end
	if semaphore then
		semaphore:unreserveAllTracks()
	end
	self:takeBackTo(semaphoreID, stepIndex)
	local message = Message("route.cut", {train = self.timetable.id, semaphore = semaphoreID, track = trackID})
	_Com:notify(message, NotificationColor.ORANGE)
end

---Notes that a train has passed the given semaphore along the route from it, entering its first track, if the route has been set for this
---train (see `:getStepOfOwnRoute()`). If it is this train, the route is forgotten, as it has been passed. If it is another train, known
---for sure to be on that track (see `TrainTracker:getKnownTrainsOnTrack()`), e.g. a train turned around in front of this one on the line,
---which has taken the route set into the station for this one, this train goes back in its plan to that semaphore (see `:takeBackTo()`):
---the route stays reserved for the train on it, and is set for this one again once its way is free. Nothing is done if no train is known
---for sure to be on the track, as the vehicles at the front of this train, e.g. the wagons it pushes, may not tell their train.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The first track of the route.
function DispatcherTrain:onSemaphorePassed(semaphoreID, trackID)
	local id = self.timetable.id
	local stepIndex = self:getStepOfOwnRoute(semaphoreID)
	local track = _Obj:getTrack(trackID)
	if not stepIndex or not track then
		return
	end
	local known = _Obj.trainTracker:getKnownTrainsOnTrack(track)
	local other = nil
	for i, name in ipairs(known) do
		if name ~= id then
			other = other or name
		end
	end
	if self:isOnTrack(track) or (#known > 0 and not other) then
		_Obj.setRoutes:forget(semaphoreID)
		return
	end
	if not other then
		return
	end
	self:takeBackTo(semaphoreID, stepIndex)
	local message = Message("route.taken", {other = other, semaphore = semaphoreID, train = id})
	_Com:notify(message, NotificationColor.ORANGE)
end

---Sets again the routes cut or taken by another train before this train has passed them, when routes out of later steps have been set
---already (see `:takeBackTo()`): each one up to the track of the step after the one
---it leads out of. Only the part of the way which is free is set, starting with the route from that semaphore, as the rest has stayed set.
---What cannot be set yet is tried again on the next tick.
---@private
function DispatcherTrain:setPendingRoutes()
	for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.pendingRoutes)) do
		local nextStep = self.steps[self.pendingRoutes[semaphoreID] + 1]
		local tile = self.schematic.index:getSemaphore(semaphoreID)
		local target = tile and nextStep and nextStep.tile.trackID and self.schematic:getPathTarget(nextStep.tile.trackID, PathMode.TRAIN)
		local route = tile and target and self.schematic:pathfindTiles(tile, target, PathMode.TRAIN, true, self:isElectric(), self:getHolderKey())
		if not target then
			_Log.write(string.format("The route from %s cannot be set again for train %s: its route is gone", semaphoreID, self.timetable.id), Severity.ERROR)
			self.pendingRoutes[semaphoreID] = nil
		elseif route then
			local _, dispatched = self.schematic:setRoute(route)
			for j = 1, dispatched do
				_Obj.setRoutes:note(route.itineraries[j].semaphore, self.timetable.id, self.schematic, self.pendingRoutes[semaphoreID])
			end
			if dispatched > 0 then
				self.pendingRoutes[semaphoreID] = nil
			end
		end
	end
end

---Returns how the given route for the substitute signal (Sz) lit by hand on the semaphore in front of this train (see
---`Schematic:lightSubstituteByHand()`) to the given track fits the plan of this train: `true` if that is the track of the next step,
---the semaphore from which the route goes on if it is the track in front of a semaphore of the best route from that semaphore to the next step
---(see `:findRoute()`), or `nil` if it does not fit, e.g. as it leads elsewhere. The route itself may go on past that track, as any route
---goes up to the next semaphore or exit (see `Pathfinder:extendPath()`).
---@param route Route The route.
---@param trackID string? The track asked for.
---@return true|string?
function DispatcherTrain:fitSubstituteRoute(route, trackID)
	local nextStep = self.steps[self.step + 1]
	local start = route:getStartSemaphore()
	if not nextStep or not start or not trackID then
		return nil
	end
	if trackID == nextStep.tile.trackID then
		return true
	end
	local tile = self.schematic.index:getSemaphore(start)
	local best = tile and self:findRoute(tile, nextStep.tile, true)
	if not best then
		return nil
	end
	for i = 2, best:count() do
		if best:getLastTrackOf(i - 1) == trackID then
			return best.itineraries[i].semaphore
		end
	end
	return nil
end

---Takes the given route for the substitute signal lit by hand, which fits the plan of this train as told (see `:fitSubstituteRoute()`),
---as its own once the given number of its itineraries have been set: as if this train had set it (see `:dispatchRoute()`), it goes on
---to the next step, or from the semaphore where the part set ends. The client is told.
---@param route Route The route.
---@param dispatched integer How many of its itineraries have been set.
---@param fit true|string How it fits the plan.
function DispatcherTrain:takeSubstituteRoute(route, dispatched, fit)
	local id = self.timetable.id
	local step = self.steps[self.step]
	for i = 1, dispatched do
		self.routesSet = true
		_Obj.setRoutes:note(route.itineraries[i].semaphore, id, self.schematic, self.step)
	end
	local start = assert(route:getStartSemaphore())
	_Com:notify(Message("route.substituteForTrain", {semaphore = start, train = id}), NotificationColor.GREEN)
	if dispatched == route:count() and fit == true then
		step.resumeSemaphore, step.resumeFrom = nil, nil
		self.step = self.step + 1
		_Log.write(string.format("Train %s takes the substitute signal of %s lit by hand as its route to its next step", id, start), Severity.INFO)
		return
	end
	step.resumeSemaphore = dispatched == route:count() and fit --[[@as string]] or route.itineraries[dispatched + 1].semaphore
	step.resumeFrom = route:getLastTrackOf(dispatched)
	_Log.write(string.format("Train %s takes the substitute signal of %s lit by hand as its route up to %s", id, start, step.resumeSemaphore), Severity.INFO)
end

return DispatcherTrain
