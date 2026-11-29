local Class = require("lua.core.class")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")
local StationTrackPicker = require("lua.StationTrackPicker")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")

---@class Dispatcher : Class
---@overload fun(schematic: Schematic): Dispatcher
local Dispatcher = Class:derive("Dispatcher")

---A train on the dispatcher's list.
---`timetable` is the timetable the steps have been planned for, `entered` tells whether the train has been on this schematic,
---`approachExit` is the exit it has been seen approaching when it was registered, if any,
---`lastSeenApproaching` is when it has been last seen approaching that exit, and `dispatchedSemaphores` are the semaphores of the routes set for it.
---@alias Train {timetable: Timetable, steps: TrainStep[], step: integer, entered: boolean, approachExit: string?, lastSeenApproaching: Time?, dispatchedSemaphores: string[]}
---A place the train is dispatched through. `entry` is the timetable entry of the station the train stops at on this track, if any.
---`resumeSemaphore` is set when the route out of this step has been set only partially: the rest starts on this semaphore.
---@alias TrainStep {tile: Tile, entry: TimetableEntry?, resumeSemaphore: string?}

---How many seconds before the departure time the route leading out of a station track is set.
---The dispatcher ticks every 5-30 seconds and the simulation time is known with a minute precision, so it should not be shorter.
local DEPARTURE_LEAD = 60
---How many seconds an approaching train may be out of sight before it is considered not coming.
---Trains disappear for a moment between the controlled tracks, e.g. when passing a track without a track circuit.
---The simulation time is known with a minute precision, so the actual time is 1-2 minutes.
local APPROACH_TIMEOUT = 120

---Creates a Dispatcher, which dispatches routes on a schematic during the simulation.
---@param schematic Schematic The schematic which owns this dispatcher.
function Dispatcher:new(schematic)
    self.schematic = schematic
    ---A list of trains to be dispatched, keyed by train name.
    ---Once fully dispatched, it disappears off the list.
    ---`step` - the first step to be done, starts from 1!
    ---@type table<string, Train>
    self.trains = {}

	-- Initialize a station dispatch callback, which will be called once every 5-30 seconds.
	_CreateLoopEvent("s_" .. schematic.shortcut, function() _DoCallback("station_" .. schematic.shortcut, self) end, 5, 25)
    _CreateCallback("station_" .. schematic.shortcut, function() self:tick() end)
end

---Returns the index for this dispatcher's schematic.
---@private
---@return SchematicIndex
function Dispatcher:getSchematicIndex()
    return self.schematic.index
end

---Returns the list of stations this dispatcher should handle.
---@private
---@return Station[]
function Dispatcher:getStationList()
    local stations = {}
    for id, data in pairs(self.schematic.index.stations) do
        table.insert(stations, _Obj:assertGetStation(id))
    end
    return stations
end

---Removes the train with the specified timetable ID from the dispatcher.
---@param timetableID string The timetable ID.
function Dispatcher:removeTrain(timetableID)
    self.trains[timetableID] = nil
end

---Given an exit tile, attempts to find an approaching train and returns its timetable ID.
---Returns `nil` if no train is found.
---If the train does not have any timetable, returns `"none"`.
---@param tile Tile The exit tile to be checked for.
---@return string?
function Dispatcher:getApproachingTrainTimetableForExit(tile)
    -- Check some preconditions.
    if not tile:getWarpDestination() then
        _Log.write(string.format("WARNING: Exit `%s` not checked - no destination set", tile.warpID or "nil"))
        return
    end
    local dir = tile:getWarpExitDirection()
    if not dir then
        _Log.write(string.format("WARNING: Exit `%s` not checked - illegal exit tile placement", tile.warpID or "nil"))
        return
    end
    -- Set up an expedition for the train.
    -- The scan stops at the first unreserved switch, as that's the switch the train may go a different direction in
    -- (we're basically not guaranteed the train will go towards our schematic specifically).
    --_Log.write(string.format("Starting from tile %s", tile:getLocation()))
    local follower = TrackFollower(tile, _Dir.invertDir(dir))
    -- Abort the scan if the switch is switched the other way, so we don't "slide" into another path.
    follower:setSwitchForceStop(true)
    -- Remember the track passed before the one the scan stops on, to tell whether the train found there is coming or leaving.
    local prevTrackID, curTrackID = nil, tile.trackID
    follower:stepUntil(function(scanTile)
        if scanTile.trackID and scanTile.trackID ~= curTrackID then
            prevTrackID, curTrackID = curTrackID, scanTile.trackID
        end
        return scanTile:isTrackOccupied() or (scanTile:isSwitch() and not scanTile:isTrackReserved())
    end)
    -- The moment of truth. Did we catch the rabbit?
    local foundTile = follower:getTile()
    local track = foundTile:getTrack()
    --_Log.write(string.format("Landed on tile %s, track: %s", foundTile:getLocation(), foundTile:getTrack()))
    if not track then
        return nil
    end
    local timetableID = track:getTimetable()
    if timetableID and self:isTrainLeavingThrough(timetableID, track.id, prevTrackID) then
        return nil
    end
    return timetableID
end

---Returns `true` if the given train, found by the scan of an exit, is leaving through that exit instead of approaching it.
---The front of an approaching train is the part of it closest to the exit, so it must be on the found track and have come there from the outside.
---The train is leaving if its front is on another track (the scan has found the rear of a train already further away),
---or if it has come to the found track from the side of this schematic.
---If the front of the train is not known, returns `false`.
---@param timetableID string The timetable ID of the train.
---@param trackID string The track the train has been found on.
---@param prevTrackID string? The track next to it, on the side of this schematic.
---@return boolean
function Dispatcher:isTrainLeavingThrough(timetableID, trackID, prevTrackID)
    local head = _Obj.trainTracker:getHead(timetableID)
    if not head then
        return false
    end
    return head.track ~= trackID or (prevTrackID ~= nil and head.from == prevTrackID)
end

---Returns the tile to start dispatching a train standing on the given tile from.
---This is the first tile of the track at the front of the train, if the direction of the train is known and that track is on this schematic.
---Otherwise, the given tile is returned.
---@param tile Tile A tile the train is standing on.
---@param timetable Timetable The timetable of the train.
---@return Tile
function Dispatcher:getTrainFrontTile(tile, timetable)
    local head = _Obj.trainTracker:getHead(timetable.id)
    if head and head.tile and head.tile.schematic == self.schematic then
        return head.tile
    end
    return tile
end

---Returns whether the given train may change its direction on the given track, i.e. it has a stop on the station this track belongs to.
---@param timetable Timetable The timetable of the train.
---@param trackID string The track ID.
---@return boolean
function Dispatcher:canTrainReverseOn(timetable, trackID)
    local trackInfo = self.schematic.index:getTrack(trackID)
    local station = trackInfo and trackInfo.stationID
    if not station then
        return false
    end
    for i, entry in ipairs(timetable.stations) do
        -- Arrival times are present only where the train stops.
        if entry.name == station and entry.arrival and not entry.departureAct then
            return true
        end
    end
    return false
end

---Returns a list of timetable entries to be dispatched towards for the given timetable, in the order of their servicing.
---Already serviced stations or stations where the train does not stop are omitted.
---@param timetable Timetable The timetable to source the station list from.
---@return TimetableEntry[]
function Dispatcher:getStationListForTimetable(timetable)
    local entries = {}
    for i, entry in ipairs(timetable.stations) do
        if entry.arrival and not entry.departureAct and self.schematic.index.stations[entry.name] then
            table.insert(entries, entry)
        end
    end
    return entries
end

---Generates a list of steps for the train to be successfully dispatched through the station.
---@param tile Tile The tile the train is coming from (or currently at).
---@param timetable Timetable The timetable to source the train data from.
function Dispatcher:generateStepsForTrain(tile, timetable)
    -- Do not generate the step list if it already exists or if the timetable is finished!
    if self.trains[timetable.id] or timetable:isFinished() then
        return
    end
    _Log.write(string.format("Generating step list for train %s at %s", timetable.id, tile:getLocation()), Severity.INFO)
    ---@type Train
    local train = {timetable = timetable, steps = {}, step = 1, entered = false, approachExit = tile.warpID, lastSeenApproaching = tile.warpID and _CurrentTime, dispatchedSemaphores = {}}
    -- The first step is always at the train.
    table.insert(train.steps, {tile = tile})
    -- Find out the correct exit tile first, so that the station tracks can be picked to lead towards it.
    local exitTile = self:getExitTileForTrain(tile, timetable)
    -- Add any stations in between that are there on this schematic.
    -- TODO: What about passing through the schematic multiple times?
    -- TODO: There should be a pool of tiles to pick from in case our track is occupied but the track next to it is free!
    local entries = self:getStationListForTimetable(timetable)
    local picker = StationTrackPicker(self.schematic, tile, entries, exitTile)
    picker:setStartDirection(self:getTrainHeadOnTile(tile, timetable), self:canTrainReverseOn(timetable, tile.trackID))
    local stationTiles = picker:pick()
    if exitTile and not picker.exitReachable then
        -- A step which can never be dispatched would hold the train on its last station forever.
        _Log.write(string.format("Exit %s cannot be reached through the picked station tracks, the train %s will not be dispatched out of this schematic", exitTile:getLocation(), timetable.id), Severity.ERROR)
        exitTile = nil
    end
    for i, entry in ipairs(entries) do
        local stationTile = stationTiles[i]
        if not stationTile then
            _Log.write(string.format("No reachable track for station %s on schematic %s, station skipped", entry.name, self.schematic.shortcut), Severity.ERROR)
        else
            if entry.track and stationTile.stationTrack ~= entry.track then
                _Log.write(string.format("Track %s for station %s is missing or unreachable, picked track %s instead", entry.track, entry.name, tostring(stationTile.stationTrack)), Severity.ERROR)
            end
            if not _IsSameTrack(stationTile, train.steps[#train.steps].tile) then
                table.insert(train.steps, {tile = stationTile, entry = entry})
            else
                -- The train is already standing on that track, so it departs from where it is now.
                train.steps[#train.steps].entry = entry
            end
        end
    end
    if exitTile then
        table.insert(train.steps, {tile = exitTile})
    end
    self.trains[timetable.id] = train
    _Log.write(string.format("Generated step list for train %s at %s:", timetable.id, tile:getLocation()), Severity.INFO)
    for i, step in ipairs(train.steps) do
        _Log.write(string.format("    %s %s%s", train.step == i and ">" or " ", step.tile:getLocation(), step.entry and (" (" .. step.entry.name .. ")") or ""))
    end
end

---Returns whether the route leading out of the current step of the given train can be set now.
---If the train stops on the current step's track, the route is set only when the train is standing there
---and the departure time is less than `DEPARTURE_LEAD` seconds away. Otherwise, it can be set right away.
---Returns the reason as the second value if the route cannot be set yet.
---@param train Train The train.
---@param timetable Timetable The timetable of the train.
---@return boolean, string?
function Dispatcher:isStepReady(train, timetable)
    local step = train.steps[train.step]
    local entry = step.entry
    if not entry or not entry.departure then
        return true
    end
    -- A stop without any stopping time is passed through, unless the train starts there.
    if entry.arrival == entry.departure and entry ~= timetable.stations[1] then
        return true
    end
    local track = step.tile:getTrack()
    if not track or track:getTimetable() ~= timetable.id then
        return false, string.format("waiting for the train to arrive at %s", entry.name)
    end
    if _CurrentTime:getInt() < entry.departure:getInt() - DEPARTURE_LEAD then
        return false, string.format("waiting for the departure from %s at %s", entry.name, entry.departure:str())
    end
    return true
end

---Returns the time by which the given train should be dispatched, as `Time:getInt()`: its next departure, or its next arrival if it is not stopping yet.
---Used to dispatch the trains which depart earlier first. Returns `math.huge` if there is no such time.
---@param train Train The train.
---@return number
function Dispatcher:getTrainPriorityTime(train)
    for i = train.step, #train.steps do
        local entry = train.steps[i].entry
        local time = entry and (entry.departure or entry.arrival)
        if time then
            return time:getInt()
        end
    end
    return math.huge
end

---Returns the timetable IDs of the trains to be dispatched, the ones which should be dispatched first coming first.
---@return string[]
function Dispatcher:getTrainOrder()
    local ids = _Utils.tableGetSortedKeys(self.trains)
    local times = {}
    for i, id in ipairs(ids) do
        times[id] = self:getTrainPriorityTime(self.trains[id])
    end
    -- The sort is not stable, so the IDs break the ties.
    table.sort(ids, function(a, b)
        if times[a] ~= times[b] then
            return times[a] < times[b]
        end
        return a < b
    end)
    return ids
end

---Returns where the front of the given train is, if it is on the track of the given tile. Otherwise, returns `nil`.
---@param tile Tile The tile the train is standing on.
---@param timetable Timetable The timetable of the train.
---@return TrainHead?
function Dispatcher:getTrainHeadOnTile(tile, timetable)
    local head = _Obj.trainTracker:getHead(timetable.id)
    if head and head.track == tile.trackID then
        return head
    end
end

---Returns the exit tile for the specified train to go towards.
---Returns `nil` if the tile cannot be found or this is the last station.
---@param tile Tile The tile the train is coming from (or currently at).
---@param timetable Timetable The timetable to source the train data from.
---@return Tile?
function Dispatcher:getExitTileForTrain(tile, timetable)
    -- Find out the correct exit tile.
    local destination = timetable:getFinalStationName()
    local targetSchematic = _MapIndex:getSchematicForStation(destination)
    if targetSchematic == self.schematic then
        -- This is the final station! We're done!
        return
    end
    if not targetSchematic then
        _Log.write(string.format("Could not find schematic for station %s, aborting", destination))
        return
    end
    local pathfinder = MapPathfinder(self.schematic, targetSchematic)
    -- Make sure to consider only exits that this schematic can physically find the path to.
    -- A train coming from an exit is checked with the routing info, while a train standing on the schematic is checked with its tile.
    pathfinder:setInboundExit(tile.warpID)
    pathfinder:setStartTile(tile, self:getTrainHeadOnTile(tile, timetable), self:canTrainReverseOn(timetable, tile.trackID))
    -- Fetch the target tile on the target schematic.
    -- TODO: Select the penultimate one in case the last one doesn't work?
    -- TODO: Make sure the pathfinder always hits all tiles it should, also on intermediate stations?
    local finalEntry = timetable.stations[#timetable.stations]
    local finalSchematic = _MapIndex:getSchematicForStation(finalEntry.name)
    local finalTile = finalSchematic and finalSchematic.index:getTileForStationAndTrack(finalEntry.name, finalEntry.track)
    if finalTile then
        _Log.write(string.format("Final tile for the Map Pathfinder is: %s", finalTile:getLocation()))
        pathfinder:setTargetTile(finalTile)
    end
    -- TODO: Train properties
    local path = pathfinder:findPath()
    pathfinder:examine()
    if not path then
        _Log.write(string.format("Could not find path from %s to %s, aborting", self.schematic.shortcut, targetSchematic.shortcut))
        return
    end
    local exitOut = assert(path[1].exitOut)
    local exitTile = self.schematic.index:getExit(exitOut)
    if not exitTile then
        _Log.write(string.format("Target tile pertaining to exit %s not found, aborting", exitOut))
        return
    end
    return exitTile
end

---Dispatches the specified train, if it is currently on the list of trains to be dispatched.
---@param timetable Timetable The timetable of the specified train.
function Dispatcher:dispatchTrain(timetable)
    _Log.write(string.format("Dispatching train %s", timetable.id), Severity.INFO)
    local train = self.trains[timetable.id]
    if not train then
        _Log.write(string.format("Train %s is not registered", timetable.id), Severity.ERROR)
        return false
    end
    for i = 1, 10 do
        local result = self:dispatchStep(timetable)
        if not result then
            break
        end
    end
end

---Dispatches the next step for the specified train, if it is currently on the list of trains to be dispatched.
---Returns `true` if the step has been completed, `false` if the train doesn't exist, has been already dispatched, or the step has not been fully completed.
---@param timetable Timetable The timetable of the specified train.
---@return boolean
function Dispatcher:dispatchStep(timetable)
    _Log.write(string.format("Dispatching step for train %s", timetable.id), Severity.INFO)
    local train = self.trains[timetable.id]
    if not train then
        _Log.write(string.format("Train %s is not registered", timetable.id), Severity.ERROR)
        return false
    end
    if train.step == #train.steps then
        -- This is the normal state of a train which has been fully dispatched through this schematic.
        _Log.write(string.format("Train %s has reached its last step", timetable.id), Severity.INFO)
        return false
    end
    -- TODO: Probably we should secure ourselves in case some tracks don't have an ID assigned?
    local step = train.steps[train.step]
    local tile1 = step.tile
    if not tile1.trackID then
        _Log.write(string.format("Tile %s has no track ID", tile1:getLocation()))
        return false
    end
    local tile2 = train.steps[train.step + 1].tile
    if not tile2.trackID then
        _Log.write(string.format("Tile %s has no track ID", tile2:getLocation()))
        return false
    end
    local resumeTile = step.resumeSemaphore and self.schematic.index:getSemaphore(step.resumeSemaphore)
    if step.resumeSemaphore and not resumeTile then
        _Log.write(string.format("Semaphore %s to continue the route of train %s from is gone, starting the step over", step.resumeSemaphore, timetable.id), Severity.ERROR)
        step.resumeSemaphore = nil
    end
    local itineraries
    if resumeTile then
        -- Part of the route has been set already, and the train may be on it. Its tracks are reserved or occupied by the train,
        -- so the rest is found from the semaphore where that part ends. It may take another way than the first attempt.
        -- The departure has been allowed already, so the step is not checked for being ready again.
        local trackInfo = self.schematic.index:getTrack(tile2.trackID)
        local target = trackInfo and trackInfo.trainTarget
        itineraries = target and self.schematic:pathfindTiles(resumeTile, target, PathMode.TRAIN)
    else
        local ready, reason = self:isStepReady(train, timetable)
        if not ready then
            _Log.write(string.format("Train %s not dispatched further: %s", timetable.id, reason), Severity.INFO)
            return false
        end
        -- The path is planned on free tracks only, so that free detours are preferred over waiting for an occupied track.
        -- Prefer the semaphore in front of the train, and go backwards only where the train can change direction.
        local head = _Obj.trainTracker:getHead(timetable.id)
        itineraries = self.schematic:pathfind(tile1.trackID, tile2.trackID, PathMode.TRAIN, nil, head, self:canTrainReverseOn(timetable, tile1.trackID))
    end
    if not itineraries then
        _Log.write("Could not find the path!")
        return false
    end
    local success, dispatched = self.schematic:dispatchItineraries(itineraries)
    for i = 1, dispatched do
        table.insert(train.dispatchedSemaphores, itineraries[i].semaphore)
    end
    if success then
        step.resumeSemaphore = nil
        train.step = train.step + 1
    elseif dispatched > 0 then
        step.resumeSemaphore = itineraries[dispatched + 1].semaphore
        _Log.write(string.format("Route of train %s set up to semaphore %s, the rest will be set from there", timetable.id, step.resumeSemaphore), Severity.INFO)
    end
    return success
end

---Returns whether any vehicle of the given train is on any track of this schematic.
---@param timetableID string The timetable ID of the train.
---@return boolean
function Dispatcher:isTrainOnSchematic(timetableID)
    for trackID, _ in pairs(self.schematic.index.tracks) do
        local track = _Obj:getTrack(trackID)
        if track then
            for vehicle, _ in pairs(track.vehicles) do
                if _API:trainGetName(vehicle) == timetableID then
                    return true
                end
            end
        end
    end
    return false
end

---Returns why the given train should be removed from the dispatcher, or `nil` if it should stay.
---The second value is `true` if the train is removed before it could use all the routes planned for it.
---@param timetableID string The timetable ID of the train.
---@param train Train The train.
---@param approaching table<string, string> The timetable IDs of the trains approaching each exit, keyed by the exit ID.
---@return string?, boolean?
function Dispatcher:getRemovalReason(timetableID, train, approaching)
    local timetable = _Obj:getTimetable(timetableID)
    if not timetable then
        return "its timetable does not exist", true
    end
    if timetable ~= train.timetable then
        return "its timetable has been issued again", true
    end
    if timetable:isFinished() then
        return "its timetable is finished", false
    end
    if train.entered then
        if not self:isTrainOnSchematic(timetableID) then
            -- On schematics where no route can be set (e.g. lines), the steps are never done, and that is not a problem.
            return "it has left the schematic", train.step < #train.steps and #train.dispatchedSemaphores > 0
        end
    elseif train.approachExit and _CurrentTime:getInt() - train.lastSeenApproaching:getInt() >= APPROACH_TIMEOUT then
        -- A train for which a route is still set may still come. It stays until it does or the route is cancelled.
        if #self:getSemaphoresStillSet(train) == 0 then
            return "it is no longer approaching exit " .. train.approachExit, true
        end
    end
end

---Returns the semaphores of the routes set for the given train which still display a signal other than stop.
---@param train Train The train.
---@return string[]
function Dispatcher:getSemaphoresStillSet(train)
    local semaphores = {}
    for i, semaphoreID in ipairs(train.dispatchedSemaphores) do
        local semaphore = _Obj:getSemaphore(semaphoreID)
        if semaphore and not semaphore:isStop() then
            table.insert(semaphores, semaphoreID)
        end
    end
    return semaphores
end

---Removes the trains which are gone or no longer need dispatching here: see `:getRemovalReason()`.
---The routes already set for a train removed early are not cancelled, as the train may still be using them.
---Instead, the semaphores which still display a signal for them are reported.
---@param approaching table<string, string> The timetable IDs of the trains approaching each exit, keyed by the exit ID.
function Dispatcher:removeGoneTrains(approaching)
    for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trains)) do
        local train = self.trains[timetableID]
        train.entered = train.entered or self:isTrainOnSchematic(timetableID)
        if train.approachExit and approaching[train.approachExit] == timetableID then
            train.lastSeenApproaching = _CurrentTime
        end
        local reason, early = self:getRemovalReason(timetableID, train, approaching)
        if reason then
            self:removeTrain(timetableID)
            _Log.write(string.format("Train %s removed from schematic %s: %s", timetableID, self.schematic.shortcut, reason), early and Severity.ERROR or Severity.INFO)
            local leftSet = early and self:getSemaphoresStillSet(train) or {}
            if #leftSet > 0 then
                local text = string.format("Train %s removed (%s), routes may still be set at: %s. Cancel them with `su <semaphore>` if needed.", timetableID, reason, table.concat(leftSet, ", "))
                _Log.write(text, Severity.ERROR)
                _Com.notify(text, NotificationColor.ORANGE)
            end
        end
    end
end

---Ticks the dispatcher logic.
function Dispatcher:tick()
    _Log.write("   Ticked schematic: " .. self.schematic.name)
    if not self.schematic.index.hasControllableSemaphores then
        -- Nothing can be dispatched here (e.g. on a line), so the trains are not followed either.
        -- The list is empty unless the schematic had something to dispatch before it was reloaded: the dispatcher outlives reloads.
        -- Such trains would never be dispatched nor removed, and their plans would point at the tiles from before the reload.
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
        if timetable then
            self:generateStepsForTrain(self.schematic.index:assertGetExit(exitID), timetable)
        end
    end
    -- Trains already here (only when starting the scenery or spawning a train because they don't come from nowhere lol)
    for i, station in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.stations)) do
        for j, stationTrack in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.stations[station].tracks)) do
            local tile = self.schematic.index.stations[station].tracks[stationTrack]
            local track = tile:getTrack()
            if track then
                local timetableID = track:getTimetable()
                if timetableID then
                    local timetable = _Obj:getTimetable(timetableID)
                    if timetable then
                        self:generateStepsForTrain(self:getTrainFrontTile(tile, timetable), timetable)
                    end
                end
            end
        end
    end
    -- Dispatch trains for which we've got a plan (step list).
    -- The trains which depart earlier go first, so that they get the routes they share with the other trains.
    for i, timetableID in ipairs(self:getTrainOrder()) do
        self:dispatchTrain(self.trains[timetableID].timetable)
    end
end

---Prints the Dispatcher's internal data to the log.
function Dispatcher:examine()
    _Log.write("======================================================================")
    _Log.write("   Data for schematic: " .. self.schematic.name)
    _Log.write("======================================================================")
    _Log.write("Stations:")
    for i, station in ipairs(self:getStationList()) do
        _Log.write("- " .. station.id)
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
        local train = self.trains[timetableID]
        _Log.write(string.format("  - Steps:"))
        for j, step in ipairs(train.steps) do
            _Log.write(string.format("    %s %s", train.step == j and ">" or " ", step.tile:getLocation()))
        end
    end
    _Log.write("======================================================================")
end

return Dispatcher