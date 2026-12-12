local ShuntingJob = require("lua.ShuntingJob")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---Runs the locomotive of a train around its train, so that it can leave the other way ("oblot").
---
---The train stands on a track with its locomotive in front. The locomotive is uncoupled, and then makes three shunting moves:
---forward to a track X behind the switches, back through another track to a track Y behind the switches on the other end,
---and back to the train, where it couples to the other end of the train. The routes are planned before starting,
---so that the locomotive does not get stuck halfway, but each one is set only right before its move.
---Moving the locomotive needs only a shunting signal (Ms2), as the driver is shunting by then.
---
---The station must be marked with `@` in the timetable of the train (`ServerTimetable:hasRunAroundAt()`): an AI driver standing at the W4
---of a station from its timetable turns any shunting order back into driving as a train, unless the station has that mark.
---With it, the driver uncouples the locomotive on their own after stopping (with the cars behind it), goes on shunting and no longer
---looks at that W4. That is why no command is sent to uncouple: sent to an uncoupled locomotive, `Shunt 0 0` would hold it in place.
---At a station which is not in the timetable of the train, the driver has no W4 of its own station, so no mark is needed there,
---and the locomotive is uncoupled with `Shunt 0 0` instead (`uncouple`), as it is for a train given the timetable with the mark while it has been
---standing at the station, e.g. the next one of its circulation (see `ReturnTimetables:issue()`): its driver has stopped without the mark,
---and does not uncouple on their own. Either way, the driver drives as a train again once it has coupled
---to the other end of the train (`Shunt -3 <couplers>`, see `RunAround:getCouplers()`).
---@class RunAround : ShuntingJob
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, uncouple: boolean?): RunAround
local RunAround = ShuntingJob:derive("RunAround")

---The couplers (a sum of the coupler bits) the locomotive couples to freight cars with.
local FREIGHT_COUPLERS = 3
---The couplers the locomotive couples to passenger cars with, also the air pipe and the heating.
---The passenger cars are coupled to each other with 115, but the locomotive is coupled only to the car next to it.
local PASSENGER_COUPLERS = 99

---How many seconds to wait after the locomotive has cleared the route of its move before changing its direction:
---the track circuits overlap, so the tracks behind it are freed before it has passed the semaphore it goes back from, and while it is still moving.
---Changing the direction of a moving locomotive stops it.
local STOP_DELAY = 10

---Where the run-around of a train starts: the timetable ID of the train, the schematic the run-around is planned on, and whether the station
---is not in the timetable of the train, so that the locomotive is uncoupled by a command (see `RunAround:new()`).
---@alias RunAroundStart {timetableID: string, schematic: Schematic, offTimetable: boolean}

---Returns where the run-around of the train standing on the given track starts, or `nil` and why it cannot be started: no train or more than
---one stands there, its run-around is in progress already, its locomotive cannot be shunted on any schematic of the track, or its timetable
---has no run-around or no stop at its station.
---@param track Track The track the train is standing on.
---@param inProgress table<string, RunAround> The run-arounds in progress, keyed by the timetable IDs of their trains.
---@return RunAroundStart?, Message?
function RunAround.check(track, inProgress)
    local timetableID = track:getTimetable()
    local timetableIDs = track:getTimetables()
    if not timetableID or _IsNoTimetableName(timetableID) then
        return nil, Message("runAround.noTrain")
    elseif #timetableIDs > 1 then
        -- The run-around would be done for the first of them, which may not be the one meant.
        return nil, Message("runAround.manyTrains", {count = #timetableIDs, trains = table.concat(timetableIDs, ", ")})
    elseif inProgress[timetableID] then
        return nil, Message("runAround.inProgress")
    end
    -- The track may be on more than one schematic: the run-around is planned where the locomotive can be shunted to and from it.
    local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
    if not schematic then
        return nil, Message("runAround.noShuntTarget")
    end
    -- See `RunAround` for why the timetable must say so. At a station which is not in its timetable, e.g. where the train waits
    -- as it cannot go on, the driver has no W4 of its own station there: the locomotive is uncoupled by a command instead.
    local timetable = _Obj:getTimetable(timetableID)
    local station = _MapIndex:getStationForTrack(track.id)
    local offTimetable = timetable ~= nil and station ~= nil and not timetable:hasStation(station)
    if not offTimetable and not (timetable and timetable:hasRunAroundAt(timetable.currentStation)) then
        return nil, Message("runAround.notInTimetable")
    elseif not offTimetable and timetable and not timetable:hasStopAt(timetable.currentStation) then
        -- Without a stop, the route out of the station would be set right after the run-around, without waiting for the departure time.
        return nil, Message("runAround.noStop")
    end
    return {timetableID = timetableID, schematic = schematic, offTimetable = offTimetable}
end

---Creates a run-around for the train standing on the given track. Call `:plan()` and then `:start()`.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train is standing on.
---@param timetableID string The timetable of the train.
---@param uncouple boolean? Whether the locomotive is uncoupled by a command, at a station which is not in the timetable of the train.
function RunAround:new(schematic, trackID, timetableID, uncouple)
    ShuntingJob.new(self, schematic, trackID, timetableID)
    self.uncouple = uncouple == true
    ---The three moves of the locomotive.
    ---@type ShuntingMove[]
    self.moves = {}
    ---@type "planned"|"moving"|"done"
    self.state = "planned"
    ---The number of the current move, see `ShuntingJob.current`.
    self.move = 0
    ---When the direction of the locomotive can be changed after its move, as `_Ticks`.
    ---@type integer?
    self.directionChangeAt = nil
    ---The track next to the track of the train at the end the locomotive leaves from in its first move.
    ---The front of the train is set to come from there when the run-around is done, as the train will then leave the other way.
    ---@type string?
    self.farEnd = nil
end

---Returns the first track of the given path other than the track of the train, or `nil` if there is none.
---@private
---@param path Path The path.
---@return string?
function RunAround:getFirstTrackOff(path)
    for i, node in ipairs(path) do
        if node.tile.trackID and node.tile.trackID ~= self.trackID then
            return node.tile.trackID
        end
    end
end

---Returns the IDs of the tracks of this schematic which have a shunting target, except the given ones, sorted.
---@private
---@param except table<string, true> The tracks to be skipped.
---@return string[]
function RunAround:getShuntingTracks(except)
    local tracks = {}
    for i, trackID in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.tracks)) do
        if not except[trackID] and self.schematic.index:getTrack(trackID).shuntTarget then
            table.insert(tracks, trackID)
        end
    end
    return tracks
end

---Returns the shunting path of the locomotive from the given semaphore to the given track, with the track occupancy taken into account,
---and where the locomotive arrives on that track. Returns `nil` if there is no such path.
---@private
---@param start Tile The semaphore tile to start from.
---@param trackID string The track to go to.
---@return Path?, TrainHead?
function RunAround:findMove(start, trackID)
    local target = self.schematic:getPathTarget(trackID, PathMode.SHUNT)
    local path = target and ShuntingJob.findPath(start, target)
    local arrival = path and ShuntingJob.getArrival(path, trackID)
    if arrival then
        return path, arrival
    end
end

---Returns the message about this run-around which tells the given one.
---@protected
---@param text Message The message.
---@return Message
function RunAround:getMessage(text)
    return Message("runAround.message", {train = self.timetableID, track = self.trackID, text = text})
end

---Returns the semaphore behind the locomotive arriving on the given track as given, from which it can go back to the train
---and come to the end of the train it has not been on, i.e. from the side the train has arrived from. Returns `nil` if there is none.
---@private
---@param trackID string The track the locomotive is on.
---@param arrival TrainHead Where the locomotive has arrived on that track.
---@param from string The track the train has arrived from.
---@return Tile?
function RunAround:findReturn(trackID, arrival, from)
    return ShuntingJob.findReturn(self.schematic, trackID, arrival, self.trackID, from)
end

---Returns the second and the third move of the locomotive arriving on the track X as given: the semaphore behind it on X,
---the track Y it goes to from there, and the semaphore behind it on Y, from which it goes back to the train (see `:findReturn()`).
---Returns `nil` if there are no such moves.
---@private
---@param x string The track X.
---@param arrivalX TrainHead Where the locomotive has arrived on X.
---@param from string The track the train has arrived from.
---@return Tile?, string?, Tile?
function RunAround:findWayBack(x, arrivalX, from)
    for i, y in ipairs(self:getShuntingTracks({[self.trackID] = true, [x] = true})) do
        for j, start2 in ipairs(ShuntingJob.getSemaphoresBehind(self.schematic, x, arrivalX)) do
            local _, arrivalY = self:findMove(start2, y)
            local start3 = arrivalY and self:findReturn(y, arrivalY, from)
            if start3 then
                return start2, y, start3
            end
        end
    end
end

---Plans the three moves of the locomotive. Returns `false` and the reason if the run-around is not possible right now.
---All three moves must be possible on the tracks free right now, and the last one must come to the train from the side it has arrived from.
---@return boolean, Message?
function RunAround:plan()
    local head = _Obj.trainTracker:getHead(self.timetableID)
    if not head or head.track ~= self.trackID or not head.tile or not head.from then
        return false, Message("runAround.directionUnknown")
    end
    local trackInfo = self.schematic.index:getTrack(self.trackID)
    if not trackInfo or not trackInfo.shuntTarget then
        return false, Message("runAround.noTarget")
    end
    local start1 = self.schematic:getSemaphoreTileAhead(trackInfo, head)
    if not start1 then
        return false, Message("runAround.noSemaphore")
    end
    for i, x in ipairs(self:getShuntingTracks({[self.trackID] = true})) do
        local path1, arrivalX = self:findMove(start1, x)
        local start2, y, start3 = nil, nil, nil
        if arrivalX then
            start2, y, start3 = self:findWayBack(x, arrivalX, head.from)
        end
        if start2 then
            assert(path1, "The path of the first move must exist")
            assert(y, "The track of the second move must exist")
            assert(start3, "The semaphore of the third move must exist")
            local newMove = ShuntingJob.newMove
            self.moves = {newMove(start1.semaphoreID, x), newMove(start2.semaphoreID, y), newMove(start3.semaphoreID, self.trackID)}
            self.farEnd = self:getFirstTrackOff(path1)
            self:say(Message("runAround.planned", {first = x, second = y}))
            return true
        end
    end
    return false, Message("runAround.noWay")
end

---Starts the run-around. The driver uncouples the locomotive on their own, or is told to, see the class description.
function RunAround:start()
    assert(#self.moves == 3, "Plan the run-around first")
    self.state = "moving"
    self.move = 1
    self.current = self.moves[1]
    if self.uncouple then
        local sent = self:sendCommand(self.trackID, "Shunt", 0, 0)
        if not sent then
            return
        end
    end
    self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
    self:say(Message("runAround.started", {first = self.moves[1].target, second = self.moves[2].target}), NotificationColor.GREEN)
end

---Advances the run-around. Called every second.
function RunAround:update()
    if self.state ~= "moving" then
        return
    end
    local move = self.moves[self.move]
    if not move.routeSet then
        if _Ticks >= self.routeAllowedAt then
            self:setRoute(move)
        end
        return
    end
    if not move.done then
        move.done = self:isMoveDone(move)
        if not move.done then
            return
        end
        self:stopWatching(move)
        if self.move == #self.moves then
            self.state = "done"
            -- The train tracker has seen the locomotive coming back to its cars, i.e. going the other way than the train will leave.
            -- The train will leave from here through the end the locomotive is at now.
            _Obj.trainTracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), self.farEnd)
            self:say(Message("runAround.done"), NotificationColor.GREEN)
            return
        end
        self.directionChangeAt = _Ticks + STOP_DELAY
        return
    end
    if _Ticks >= self.directionChangeAt then
        -- The locomotive stands behind the switches: it goes back from here.
        local sent = self:sendCommand(move.target, "Change_direction", 0, 0)
        if not sent then
            return
        end
        self.move = self.move + 1
        self.current = self.moves[self.move]
        self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
    end
end

---Executed once the whole route of the given move has been set: on the last move, the locomotive is told to couple to the cars.
---@protected
---@param move ShuntingMove The move.
function RunAround:onRouteSet(move)
    if self.move == #self.moves then
        -- Couple to the cars at the end of the route, and then wait as a train: the driver looks at the W4 of the station again,
        -- stops there and leaves at the departure time.
        -- The locomotive is where the previous move has taken it.
        local sent = self:sendCommand(self.moves[self.move - 1].target, "Shunt", -3, self:getCouplers())
        if not sent then
            return
        end
    end
    self:say(Message("runAround.move", {move = self.move, moves = #self.moves, target = move.target}))
end

---Returns the couplers the locomotive couples to the cars of its train with: the ones it has been coupled to them with before, if the simulator
---has told them (see `TrainTracker:getDriverCouplings()`). Otherwise the kind of the train tells them: the ones of the passenger cars
---for a passenger train, a regional or a long-distance one (see `Timetable:getPriority()`), and the ones of the freight cars for the others.
---@private
---@return integer
function RunAround:getCouplers()
    local seen = _Obj.trainTracker:getDriverCouplings(self.timetableID)
    if seen then
        return seen
    end
    local timetable = _Obj:getTimetable(self.timetableID)
    if timetable and timetable:getPriority() >= 2 then
        return PASSENGER_COUPLERS
    end
    return FREIGHT_COUPLERS
end

return RunAround
