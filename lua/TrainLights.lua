local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")

---The head lights of Pc2 (the left red marker, the right and the upper headlights), and the ones the AI chooses itself (Pc1), for the command
---`SetLights` of the drivers. The tail lights are always the ones the AI chooses itself (Pc5).
local PC2_LIGHTS = 2 + 16 + 4
local OWN_LIGHTS = -1
---The longest delay of a change of the head lights, in seconds, as the driver does not switch them at once.
local MAX_DELAY = 30

---The Pc2 signal at the head of the trains going on the track of the opposite direction of a double-track line: a train shows it once it has
---passed a semaphore whose route leads onto such a track (see `Itinerary.pc2`), and shows Pc1 again once it has passed the entrance semaphore
---of a station (see `SchematicIndex.exitsToEntranceSemaphores`). This holds for the routes set by hand too. The driver switches the lights
---after a random delay of up to `MAX_DELAY` seconds, told by the command `SetLights`.
---@class TrainLights : Class
---@overload fun(): TrainLights
local TrainLights = Class:derive("TrainLights")

TrainLights.MAX_DELAY = MAX_DELAY

---A change of the head lights of a train which waits for its delay: whether it shows Pc2 then, and how many seconds are left.
---@alias TrainLightsChange {pc2: boolean, left: integer}

---Creates the register, with no train showing Pc2.
function TrainLights:new()
    ---Whether the route set now from each semaphore leads onto the track of the opposite direction, keyed by the semaphore ID.
    ---@type table<string, boolean>
    self.routes = {}
    ---The trains showing Pc2, keyed by their timetable IDs.
    ---@type table<string, true>
    self.lit = {}
    ---The changes of the head lights waiting for their delay, keyed by the timetable IDs.
    ---@type table<string, TrainLightsChange>
    self.changes = {}
    ---How many changes of its head lights have been asked for each train, keyed by the timetable IDs, so that each one gets its own delay.
    ---@type table<string, integer>
    self.counts = {}
end

---Notes the route set now from the given semaphore, see `Schematic:setRoute()`.
---@param semaphoreID string The ID of the semaphore.
---@param pc2 boolean Whether it leads onto the track of the opposite direction, see `Itinerary.pc2`.
function TrainLights:onRouteSet(semaphoreID, pc2)
    self.routes[semaphoreID] = pc2
end

---Notes that a train has passed the given semaphore along the route from it, entering its first track: the trains known to be on that track
---(see `TrainTracker:getKnownTrainsOnTrack()`) show Pc2 if the route leads onto the track of the opposite direction, and Pc1 again if the
---semaphore is the entrance semaphore of a station.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The first track of its route.
---@param entrance boolean Whether it is the entrance semaphore of a station.
function TrainLights:onSemaphorePassed(semaphoreID, trackID, entrance)
    local track = _Obj:getTrack(trackID)
    if not track or not (self.routes[semaphoreID] or entrance) then
        return
    end
    for i, id in ipairs(_Obj.trainTracker:getKnownTrainsOnTrack(track)) do
        self:request(id, self.routes[semaphoreID] == true)
    end
end

---Returns whether the given train shows Pc2, or will once the change waiting for its delay is made.
---@param timetableID string The timetable ID of the train.
---@return boolean
function TrainLights:willShowPc2(timetableID)
    local change = self.changes[timetableID]
    if change then
        return change.pc2
    end
    return self.lit[timetableID] == true
end

---Asks the driver of the given train to show Pc2 or Pc1 at its head, after a random delay (see `MAX_DELAY`). A change waiting for its delay
---is replaced, or dropped if the train shows the lights asked for already.
---@private
---@param timetableID string The timetable ID of the train.
---@param pc2 boolean Whether it is to show Pc2.
function TrainLights:request(timetableID, pc2)
    if self:willShowPc2(timetableID) == pc2 then
        return
    end
    if (self.lit[timetableID] == true) == pc2 then
        -- The change waiting is the opposite one: the train keeps what it shows.
        self.changes[timetableID] = nil
        return
    end
    self.counts[timetableID] = (self.counts[timetableID] or 0) + 1
    local delay = _Random:derive("pc2", timetableID, self.counts[timetableID]):int(0, MAX_DELAY)
    self.changes[timetableID] = {pc2 = pc2, left = delay}
    _Log.write(string.format("Train %s shows %s in %d s", timetableID, pc2 and "Pc2" or "Pc1", delay), Severity.INFO)
end

---Makes the changes of the head lights whose delay has passed: their drivers are told with the command `SetLights`. A train whose driver
---cannot be found keeps what it shows, and that is logged. Called every second.
function TrainLights:update()
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.changes)) do
        local change = self.changes[id]
        if change.left > 0 then
            change.left = change.left - 1
        else
            self.changes[id] = nil
            local vehicle = _Obj.trainTracker:findDriverVehicle(id)
            if vehicle then
                _API:dynobjCommand(vehicle, {str = "SetLights", num1 = change.pc2 and PC2_LIGHTS or OWN_LIGHTS, num2 = OWN_LIGHTS})
                self.lit[id] = change.pc2 or nil
                _Log.write(string.format("Train %s shows %s now", id, change.pc2 and "Pc2" or "Pc1"), Severity.INFO)
            else
                _Log.write(string.format("Train %s does not show %s: its driver is not found", id, change.pc2 and "Pc2" or "Pc1"), Severity.ERROR)
            end
        end
    end
end

---Forgets the given train, e.g. as it has left the scenery.
---@param timetableID string The timetable ID of the train.
function TrainLights:forget(timetableID)
    self.lit[timetableID] = nil
    self.changes[timetableID] = nil
end

return TrainLights
