local Class = require("lua.core.class")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local DispatcherTrain = require("lua.DispatcherTrain")
local TrainWays = require("lua.TrainWays")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---Dispatches the trains through a schematic: decides which trains are handled here and when.
---How a single train is dispatched is up to `DispatcherTrain`.
---@class Dispatcher : Class
---@overload fun(schematic: Schematic): Dispatcher
local Dispatcher = Class:derive("Dispatcher")

---Creates a Dispatcher, which dispatches routes on a schematic during the simulation.
---@param schematic Schematic The schematic which owns this dispatcher.
function Dispatcher:new(schematic)
    self.schematic = schematic
    ---The trains handled by this dispatcher, keyed by their timetable IDs.
    ---A train disappears off the list when it has left the schematic or is gone otherwise, see `DispatcherTrain:getRemovalReason()`.
    ---@type table<string, DispatcherTrain>
    self.trains = {}
    ---The statuses of the trains the client has been told last, keyed by their timetable IDs, as text, see `:sendStatuses()`.
    ---@type table<string, string>
    self.sentStatuses = {}

	-- Initialize a station dispatch callback, which will be called once every 5-30 seconds.
	_CreateLoopEvent("s_" .. schematic.shortcut, function() _DoCallback("station_" .. schematic.shortcut, self) end, 5, 25)
    _CreateCallback("station_" .. schematic.shortcut, function() self:tick() end)
end

---Removes the train with the specified timetable ID from the dispatcher.
---@param timetableID string The timetable ID.
function Dispatcher:removeTrain(timetableID)
    self.trains[timetableID] = nil
    _Obj.setRoutes:forgetTrain(self.schematic, timetableID)
end

---Given an exit tile, attempts to find an approaching train and returns its timetable ID.
---The trains going away from the exit are skipped, and the scan goes on behind them.
---Returns `nil` if no train is found.
---If the train does not have any timetable, returns `"none"`.
---@param tile Tile The exit tile to be checked for.
---@return string?
function Dispatcher:getApproachingTrainTimetableForExit(tile)
    -- Check some preconditions.
    if tile:isSceneryEnd() then
        -- Nothing is seen behind an end of the scenery, the track behind it ends with a portal: a train coming in is seen on its track,
        -- e.g. one put on the tracks by the server (see `EntrySchedule`). A train going out there is not taken, see `:isComingThrough()`.
        local track = tile.sceneryEndIn and tile:getTrack()
        return track and track:getTimetable() or nil
    end
    if not tile:getWarpDestination() then
        _Log.write(string.format("WARNING: Exit `%s` not checked - no destination set", tile.warpID or "nil"))
        return
    end
    local dir = tile:getWarpExitDirection()
    if not dir then
        -- Reported once when the schematic is loaded, see `SchematicIndex:checkExits()`.
        return
    end
    -- Set up an expedition for the train.
    -- The scan stops at the first unreserved switch, as that's the switch the train may go a different direction in
    -- (we're basically not guaranteed the train will go towards our schematic specifically).
    local follower = TrackFollower(tile, _Dir.invertDir(dir))
    -- Abort the scan if the switch is switched the other way, so we don't "slide" into another path.
    follower:setSwitchForceStop(true)
    -- Remember the track passed before the one the scan stops on, to tell whether the train found there is coming or leaving.
    local prevTrackID, curTrackID = nil, tile.trackID
    -- The tracks outside this schematic the scan has gone through, between the exit and the track it stops on.
    -- A train whose front is on a track of this schematic, e.g. the track of the exit, has come in already.
    ---@type table<string, true>
    local scanned = {}
    -- The tracks with only the trains which are not approaching the exit. The scan goes on past them,
    -- as such a train, e.g. one which has just come in through the exit, may hide the train coming behind it.
    ---@type table<string, true>
    local passed = {}
    while true do
        follower:stepUntil(function(scanTile)
            if scanTile.trackID and scanTile.trackID ~= curTrackID then
                prevTrackID, curTrackID = curTrackID, scanTile.trackID
            end
            if scanTile.trackID and not self.schematic.index:getTrack(scanTile.trackID) then
                scanned[scanTile.trackID] = true
            end
            return (scanTile:isTrackOccupied() and not passed[scanTile.trackID]) or (scanTile:isSwitch() and not scanTile:isTrackReserved())
        end)
        -- The track the scan has stopped on, with the train approaching the exit, if any.
        local foundTile = follower:getTile()
        local track = foundTile:getTrack()
        if not track or not track.occupied or passed[track.id] then
            -- A free switch, the end of the tracks, or a switch on a track which has been passed already.
            return nil
        end
        if Dispatcher.meetsSwitchSetOtherWay(foundTile, follower.direction) then
            -- The track has a switch set the other way, e.g. for the route of a train going out through another exit, which stands on it:
            -- no train comes from there through this exit. The follower stops at such a switch only when it leaves it, so the train on it
            -- would be taken for one approaching.
            return nil
        end
        local timetableIDs = _Obj.trainTracker:getTrainsOnTrack(track)
        if #timetableIDs == 0 then
            -- Only vehicles without a timetable (`"none"`), and no train they could belong to.
            return track:getTimetable()
        end
        -- More than one train can be on the track, e.g. two trains on one block section.
        -- A train known to be coming through the track goes first, then a train whose front is not known.
        -- The trains leaving through the exit are not approaching it.
        -- Of the trains coming, the one in front goes first: its front is on a track the scan has gone through, nearer the exit,
        -- or it has entered the found track first (see `TrainTracker:getFrontEnteredChange()`), as the train behind it would take its route.
        local unknown, first, firstNear, firstEntered = nil, nil, false, 0
        for i, timetableID in ipairs(timetableIDs) do
            local head = _Obj.trainTracker:getHead(timetableID)
            if head and not self:isTrainLeavingThrough(timetableID, track.id, prevTrackID, scanned) then
                local near = head.track ~= track.id
                -- A train whose front has not entered the track as followed, e.g. one put there, has been there before the others.
                local entered = near and 0 or _Obj.trainTracker:getFrontEnteredChange(timetableID, track.id) or 0
                if not first or near and not firstNear or near == firstNear and entered < firstEntered then
                    first, firstNear, firstEntered = timetableID, near, entered
                end
            elseif not head then
                unknown = unknown or timetableID
            end
        end
        if first then
            return first
        end
        if unknown then
            return unknown
        end
        passed[track.id] = true
    end
end

---Returns whether the scan of an exit, which has come onto the track of the given tile going the given way, meets a switch of that track
---set the other way, going on along it: one which leads it off to another track than the one it has come from.
---@param tile Tile The tile the scan has come onto.
---@param direction integer The way the scan goes, see `DirUtils.DIRS`.
---@return boolean
function Dispatcher.meetsSwitchSetOtherWay(tile, direction)
    local follower = TrackFollower(tile, direction)
    for i = 1, 1000 do
        local current = follower:getTile()
        if current.trackID ~= tile.trackID then
            return false
        end
        if current:isSwitch() and not current:hasTraversibleTrackInDirection(_Dir.invertDir(follower.direction)) then
            return true
        end
        if not follower:step() then
            return false
        end
    end
    return false
end

---Returns `true` if the given train, found by the scan of an exit, is leaving through that exit instead of approaching it.
---The front of an approaching train is the part of it closest to the exit, so it must be on the found track and have come there from the outside,
---or on a track the scan has gone through: the simulator reports a track as occupied a moment after the front has entered it,
---so the scan may find the rear of an approaching train behind its front.
---The train is leaving if its front is on another track (the scan has found the rear of a train already further away),
---or if it has come to the found track from the side of this schematic.
---If the front of the train is not known, returns `false`, and so it does while its driver changes the cab (see `TrainTracker:getCabChangeLeft()`),
---as the train is about to go the other way: e.g. a train standing on the line the wrong way, which will come through the exit, and whose way
---must not be given to the train behind it.
---@param timetableID string The timetable ID of the train.
---@param trackID string The track the train has been found on.
---@param prevTrackID string? The track next to it, on the side of this schematic.
---@param scanned table<string, true> The tracks outside this schematic the scan has gone through before it, between it and the exit.
---@return boolean
function Dispatcher:isTrainLeavingThrough(timetableID, trackID, prevTrackID, scanned)
    local changingCab = _Obj.trainTracker:getCabChangeLeft(timetableID) ~= nil
    local head = _Obj.trainTracker:getHead(timetableID)
    if not head or changingCab then
        return false
    end
    if head.track ~= trackID then
        return not scanned[head.track]
    end
    return prevTrackID ~= nil and head.from == prevTrackID
end

---Returns whether the way of the given train leads into this schematic through the given exit, to its final station.
---A train which has not moved yet may go either way, so the scan of an exit takes it for an approaching one,
---also when it goes away from the schematic. Such a train cannot get to its final station from that exit.
---@param timetable Timetable The timetable of the train.
---@param exitID string The exit the train has been seen at.
---@return boolean
function Dispatcher:isComingThrough(timetable, exitID)
    if not timetable:hasStations() or TrainWays.endsOn(timetable, self.schematic) then
        return true
    end
    return TrainWays.getMapPath(timetable, self.schematic, exitID) ~= nil
end

---Tells the trains that the route from the given semaphore has been cut, see `DispatcherTrain:onRouteCut()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The track entered.
function Dispatcher:onRouteCut(semaphoreID, trackID)
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        self.trains[timetableID]:onRouteCut(semaphoreID, trackID)
    end
end

---Tells the trains that a train has passed the given semaphore along the route from it, see `DispatcherTrain:onSemaphorePassed()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The first track of the route.
function Dispatcher:onSemaphorePassed(semaphoreID, trackID)
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        self.trains[timetableID]:onSemaphorePassed(semaphoreID, trackID)
    end
end

---Tells the trains that the substitute signal (Sz) of the given semaphore has gone out, see `DispatcherTrain:onSubstituteSignalGone()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackIDs string[] The tracks of the route which it has led to, now unreserved.
function Dispatcher:onSubstituteSignalGone(semaphoreID, trackIDs)
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        self.trains[timetableID]:onSubstituteSignalGone(semaphoreID, trackIDs)
    end
end

---Forgets the plans of all trains, as they point at the tiles of the schematic from before it has been loaded again.
---The trains are registered again on the next tick from where they are, coming through an exit or standing on a station track,
---and get new plans, e.g. a train which could not go on can go on once the project is fixed. The routes set for them stay.
function Dispatcher:forgetTrains()
    local count = _Utils.tableCountKeys(self.trains)
    if count > 0 then
        _Log.write(string.format("%s: the plans of %d trains are made again", self.schematic.shortcut, count), Severity.INFO)
    end
    self.trains = {}
    _Obj.setRoutes:forgetTrain(self.schematic)
end

---Registers the given train and makes its plan, unless it is registered already or its timetable is finished.
---@param tile Tile The tile the train is coming from (an exit) or standing on.
---@param timetable Timetable The timetable of the train.
---@param standing boolean? Whether the train is standing on the given tile. Its plan then starts from the front of the train, if known.
function Dispatcher:registerTrain(tile, timetable, standing)
    if self.trains[timetable.id] or timetable:isFinished() then
        return
    end
    local train = DispatcherTrain(self.schematic, timetable)
    train:plan(standing and train:getFrontTile(tile) or tile)
    self.trains[timetable.id] = train
end

---Returns the timetable IDs of the trains to be dispatched, the ones which should be dispatched first coming first: the trains on this schematic
---before the ones still coming, as they need their ways now, e.g. a train which waits for the way out it shares with another one, of them
---the more important ones first (see `Timetable:getPriority()`), e.g. a fast train stopped in front of the exit semaphore by a train in front,
---which would wait behind a slower one otherwise; and the ones which depart earlier first (see `DispatcherTrain:getPriorityTime()`).
---@return string[]
function Dispatcher:getTrainOrder()
    local ids = _Utils.tableGetSortedKeys(self.trains)
    local here, priorities, times = {}, {}, {}
    for i, id in ipairs(ids) do
        local train = self.trains[id]
        here[id] = train.entered and 1 or 0
        priorities[id] = train.entered and train.timetable:getPriority() or 0
        times[id] = train:getPriorityTime()
    end
    -- The sort is not stable, so the IDs break the ties.
    table.sort(ids, function(a, b)
        if here[a] ~= here[b] then
            return here[a] > here[b]
        end
        if priorities[a] ~= priorities[b] then
            return priorities[a] > priorities[b]
        end
        if times[a] ~= times[b] then
            return times[a] < times[b]
        end
        return a < b
    end)
    return ids
end

---Removes the trains which are gone or no longer need dispatching here: see `DispatcherTrain:getRemovalReason()`.
---A train whose timetable has been issued again keeps its plan if it fits the new timetable, see `DispatcherTrain:adoptTimetable()`.
---The routes already set for a train removed early are not cancelled, as the train may still be using them.
---Instead, the semaphores which still display a signal for them are reported.
---@param approaching table<string, string> The timetable IDs of the trains approaching each exit, keyed by the exit ID.
function Dispatcher:removeGoneTrains(approaching)
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        local train = self.trains[timetableID]
        train:updatePresence(train.approachExit and approaching[train.approachExit])
        local timetable = _Obj:getTimetable(timetableID)
        if timetable and timetable ~= train.timetable then
            -- If the train cannot keep its plan, it is removed now and planned again with the new timetable.
            train:adoptTimetable(timetable)
        end
        local reason, early = train:getRemovalReason()
        if reason then
            -- Before the dispatcher forgets the routes set for the train.
            local leftSet = early and train:getSemaphoresStillSet() or {}
            local leftScenery = train:hasLeftScenery()
            self:removeTrain(timetableID)
            _Log.write(string.format("Train %s removed from schematic %s: %s", timetableID, self.schematic.shortcut, reason), early and Severity.ERROR or Severity.INFO)
            if leftScenery then
                -- Its vehicles have gone out of the simulation: nothing is known about where it is any longer.
                _Obj.trainTracker:forgetTrain(timetableID)
                _Obj.trainLights:forget(timetableID)
            end
            if early then
                if #leftSet > 0 then
                    local message = Message("train.removedRoutesLeft", {train = timetableID, reason = reason, semaphores = table.concat(leftSet, ", ")})
                    _Log.write(tostring(message), Severity.ERROR)
                    _Com:notify(message, NotificationColor.ORANGE)
                end
            end
        end
    end
end

---Ticks the dispatcher logic.
function Dispatcher:tick()
    _Log.write("   Ticked schematic: " .. self.schematic.name)
    if not self.schematic.index.hasControllableSemaphores then
        -- Nothing can be dispatched here (e.g. on a line), so the trains are not followed either.
        -- The list is empty anyway, as a reload forgets the trains (see `:forgetTrains()`), and is kept so.
        self.trains = {}
        return
    end
    -- Find out the trains that are coming or on the station and need generating a plan (step list).
    -- Coming trains:
    ---@type table<string, string>
    local approaching = {}
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.exits)) do
        approaching[exitID] = self:getApproachingTrainTimetableForExit(self.schematic.index:assertGetExit(exitID))
    end
    -- Remove the trains which are gone first, so that a train with a timetable issued again gets a new plan right away.
    self:removeGoneTrains(approaching)
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.exits)) do
        local timetable = approaching[exitID] and _Obj:getTimetable(approaching[exitID])
        if timetable and not self.trains[timetable.id] and self:isComingThrough(timetable, exitID) then
            self:registerTrain(self.schematic.index:assertGetExit(exitID), timetable)
        end
    end
    -- Trains already here: they have not come through an exit, e.g. when the scenery starts or a train is spawned on a station track.
    for i, station in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.stations)) do
        for j, stationTrack in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.stations[station].tracks)) do
            local tile = self.schematic.index.stations[station].tracks[stationTrack]
            local track = tile:getTrack()
            if track then
                local timetableID = track:getTimetable()
                if timetableID then
                    local timetable = _Obj:getTimetable(timetableID)
                    if timetable then
                        self:registerTrain(tile, timetable, true)
                    end
                end
            end
        end
    end
    -- Dispatch trains for which we've got a plan (step list).
    -- The trains which depart earlier go first, so that they get the routes they share with the other trains.
    for i, timetableID in ipairs(self:getTrainOrder()) do
        self.trains[timetableID]:dispatch()
    end
    self:sendStatuses()
end

---Tells the client the statuses of the trains of this dispatcher which have changed since it has been told last (see `DispatcherTrain:setStatus()`),
---and that the trains no longer handled here are gone.
function Dispatcher:sendStatuses()
    local ids = {}
    for id, _ in pairs(self.trains) do ids[id] = true end
    for id, _ in pairs(self.sentStatuses) do ids[id] = true end
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(ids)) do
        local train = self.trains[timetableID]
        local status = train and train.status
        local text = status and string.format("%s|%d|%s|%s|%d", tostring(train.entered), status.reason, status.by or "", status.time and status.time:getInt() or "", status.since) or nil
        if text ~= self.sentStatuses[timetableID] then
            _Com:setTrainStatus(timetableID, self.schematic.shortcut, train ~= nil and train.entered, status)
            self.sentStatuses[timetableID] = text
        end
    end
end

---Prints the Dispatcher's internal data to the log.
function Dispatcher:examine()
    _Log.write("======================================================================")
    _Log.write("   Data for schematic: " .. self.schematic.name)
    _Log.write("======================================================================")
    _Log.write("Stations:")
    for i, station in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.stations)) do
        _Log.write("- " .. station)
    end
    _Log.write("Exits:")
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.exits)) do
        local tile = self.schematic.index:assertGetExit(exitID)
        local timetableID = self:getApproachingTrainTimetableForExit(tile)
        if timetableID then
            local timetable = _Obj:getTimetable(timetableID)
            if timetable then
                _Log.write(string.format("- %s: %s -> %s", exitID, timetableID, timetable:getFinalStationName()))
            else
                _Log.write(string.format("- %s: %s (Could not get timetable data!)", exitID, timetableID))
            end
        else
            _Log.write(string.format("- %s: ---", exitID))
        end
    end
    _Log.write("Trains:")
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        _Log.write(string.format("- %s:", timetableID))
        _Log.write(string.format("  - Steps:"))
        self.trains[timetableID]:examineSteps()
    end
    _Log.write("======================================================================")
end

return Dispatcher
