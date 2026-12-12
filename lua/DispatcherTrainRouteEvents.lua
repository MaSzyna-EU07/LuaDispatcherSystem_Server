local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---The methods of `DispatcherTrain` executed when something happens to a route set for a train (see `SetRoutes`): the route is cut,
---taken by another train, or its substitute signal goes out before the train has passed it, and the train goes back in its plan.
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
---see `:relightPending()`, as going back in the plan would set the later routes again.
---A train already taken back to an earlier semaphore of the same step stays there, as the route set again from that one goes
---through the given one too (see `:comesAfterResume()`): e.g. a train in front which has taken a route through the station passes
---each of its semaphores in turn.
---@private
---@param semaphoreID string The ID of the semaphore.
---@param stepIndex integer The step the route from it leads out of.
---@param relight boolean Whether the semaphore is to show its substitute signal again at once, see `TrainStep.relight`.
function DispatcherTrain:takeBackTo(semaphoreID, stepIndex, relight)
    if stepIndex == self.step and self:comesAfterResume(semaphoreID) then
        return
    end
    if stepIndex >= self.step - 1 then
        self.step = stepIndex
        local step = self.steps[stepIndex]
        step.resumeSemaphore, step.relight = semaphoreID, relight and semaphoreID or nil
    else
        self.pendingRelights[semaphoreID] = stepIndex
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
    for i, itinerary in ipairs(route and route.itineraries or {}) do
        if i > 1 and itinerary.semaphore == semaphoreID then
            return true
        end
    end
    return false
end

---Lights the substitute signal of the given semaphore again, if it has gone out before this train has passed that semaphore,
---as the route from it has been unreserved: only for a route set for this train (see `:getStepOfOwnRoute()`). Nothing is done
---if any vehicle of this train is on any track of that route, as it has passed the semaphore then, and the route is forgotten.
---The train goes back in its plan to that semaphore, see `:takeBackTo()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackIDs string[] The tracks of the route from it, now unreserved.
function DispatcherTrain:onSubstituteSignalGone(semaphoreID, trackIDs)
    local stepIndex = self:getStepOfOwnRoute(semaphoreID)
    if not stepIndex then
        return
    end
    for i, trackID in ipairs(trackIDs) do
        local track = _Obj:getTrack(trackID)
        if track and self:isOnTrack(track) then
            _Obj.setRoutes:forget(semaphoreID)
            return
        end
    end
    self:takeBackTo(semaphoreID, stepIndex, true)
    local message = Message("route.substituteRelit", {semaphore = semaphoreID, train = self.timetable.id})
    _Com:notify(message, NotificationColor.ORANGE)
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
    self:takeBackTo(semaphoreID, stepIndex, false)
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
    self:takeBackTo(semaphoreID, stepIndex, false)
    local message = Message("route.taken", {other = other, semaphore = semaphoreID, train = id})
    _Com:notify(message, NotificationColor.ORANGE)
end

---Sets again the routes from the semaphores whose substitute signal has gone out before this train has passed them, when routes
---out of later steps have been set already (see `:onSubstituteSignalGone()`): each one up to the track of the step after the one
---it leads out of. Only the part of the way which is free is set, starting with the route from that semaphore, as the rest has stayed set.
---What cannot be set yet is tried again on the next tick.
---@private
function DispatcherTrain:relightPending()
    for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.pendingRelights)) do
        local nextStep = self.steps[self.pendingRelights[semaphoreID] + 1]
        local tile = self.schematic.index:getSemaphore(semaphoreID)
        local target = tile and nextStep and nextStep.tile.trackID and self.schematic:getPathTarget(nextStep.tile.trackID, PathMode.TRAIN)
        local route = tile and target and self.schematic:pathfindTiles(tile, target, PathMode.TRAIN, true)
        if not target then
            _Log.write(string.format("The substitute signal of %s cannot be lit again for train %s: its route is gone", semaphoreID, self.timetable.id), Severity.ERROR)
            self.pendingRelights[semaphoreID] = nil
        elseif route then
            local _, dispatched = self.schematic:setRoute(route)
            for j = 1, dispatched do
                _Obj.setRoutes:note(route.itineraries[j].semaphore, self.timetable.id, self.schematic, self.pendingRelights[semaphoreID])
            end
            if dispatched > 0 then
                self.pendingRelights[semaphoreID] = nil
            end
        end
    end
end

return DispatcherTrain
