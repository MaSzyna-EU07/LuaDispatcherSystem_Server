local TrainWays = require("lua.TrainWays")
local LineTraffic = require("lua.LineTraffic")
local ServerTimetable = require("lua.ServerTimetable")
local PathMode = require("lua.core.Enums.PathMode")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local LineWaitReason = require("lua.core.Enums.LineWaitReason")

---The methods of `DispatcherTrain` which let a train out onto the line behind an exit of its schematic: whether it is let onto the blockade
---there (see `LineTraffic`), and whether the stations at the ends of that line have room for it. Kept in a file of their own,
---and added to `DispatcherTrain` when it is loaded.
---@class DispatcherTrain
local DispatcherTrain = {}

---Returns whether this train may go out through the given exit onto the line behind it now, and why not if it may not.
---The line track behind an exit at an end of a blockade (see `MapIndex:getBlockadeEntry()`) takes the trains going one way at a time:
---the blockade is set in the direction of the train, or turned for it if it is free (see `LineTraffic:letIn()`), e.g. for a train going
---on the track of the other direction (W24), or for a train on its own track after a train has gone the other way on it.
---The train waits its turn among the trains waiting at both ends of the blockade. On a blockade used both ways (see `LineTraffic:isUsedBothWays()`),
---or going the other way than forward on it, it goes only if the station at the other end has a track for it (see `:findRoomBehindLine()`),
---so that the stations at both ends do not fill up with trains waiting for each other. On a track of a double-track line used one way,
---the train may wait in front of the station at the other end, as there is no train to wait for it.
---Through an end of the scenery used both ways (a single track), the train does not go while a train coming in through it is due
---(see `EntrySchedule:getEntryDue()`).
---Returns as the third value the blockade the train waits for, if it may not go: the one behind the exit, or behind the next station
---(see `:findWaitingRoomAhead()`), or the exit itself for an end of the scenery.
---@private
---@param exitTile Tile The exit tile.
---@return boolean, string?, string?
function DispatcherTrain:letOntoLine(exitTile)
    if exitTile:isSceneryEnd() then
        -- On an end used both ways (a single track), a train coming in goes first, see `EntrySchedule:getEntryDue()`.
        local due = exitTile.sceneryEndIn and _Obj.entrySchedule:getEntryDue(exitTile)
        if due then
            return false, string.format("train %s comes in through end of the scenery %s at %s", due.timetableID, tostring(exitTile.warpID), due.time:str()), exitTile.warpID
        end
        return true
    end
    local problem, lineID = self:waitForLine(exitTile)
    if problem then
        return false, problem, lineID
    end
    local blockade, direction = _MapIndex:getBlockadeEntry(exitTile.trackID)
    if not blockade or not direction then
        return true
    end
    local letIn, reason = _Obj.lineTraffic:letIn(blockade, direction, self.timetable.id, self.timetable:getPriority(), self.timetable:getMaxSpeed())
    return letIn, reason, blockade.id
end

---Notes that this train, ready to leave, waits to go out through the given exit onto the line behind it (see `LineTraffic:noteRequest()`),
---also while its way to the exit is taken, e.g. by a train coming the other way along the line, so that it is waited for at the other end.
---Returns why it could not go even if it was let onto the line, or `nil` if it could: on a blockade used both ways
---(see `LineTraffic:isUsedBothWays()`), or going the other way than forward on it, the station at the other end must have a track for it
---(see `:findRoomBehindLine()`), and the next station must have a place for it to wait on if it is to wait there for its way out of it
---(see `:findWaitingRoomAhead()`), also behind an exit without a blockade. A train which could not go does not keep the trains from the other
---end waiting, as one of them leaving may make the room for it. Nothing is noted for an exit without a blockade behind it.
---The client is told why the train waits (see `LineWaitReason`): no room at a station, or, if its way up to the line is taken as given,
---why it could not go onto the line (see `LineTraffic.getEntryProblem()`), or that its way is taken.
---@private
---@param exitTile Tile The exit tile.
---@param wayTaken boolean? Whether the way of the train up to the exit is taken.
---@return string?, string? # Why it could not go, and the blockade it waits for then: the one behind the exit, or behind the next station.
function DispatcherTrain:waitForLine(exitTile, wayTaken)
    local blockade, direction = _MapIndex:getBlockadeEntry(exitTile.trackID)
    local traffic = _Obj.lineTraffic
    local problem, station, reason, lineID = nil, nil, nil, nil
    if blockade and direction and (direction ~= BlockadeDirection.FORWARD or traffic:isUsedBothWays(blockade)) then
        problem, station = self:findRoomBehindLine(exitTile, blockade, direction)
        reason, lineID = problem and LineWaitReason.NO_ROOM_BEHIND or nil, problem and blockade.id or nil
    end
    if not problem then
        local aheadBlockade, aheadDirection
        problem, station, aheadBlockade, aheadDirection = self:findWaitingRoomAhead(exitTile)
        if problem and aheadBlockade and aheadDirection then
            reason, lineID = LineWaitReason.NO_ROOM_AHEAD, aheadBlockade.id
            -- Not ready for that blockade either, so that it does not keep the trains from its other end waiting.
            traffic:noteRequest(aheadBlockade, self.timetable.id, aheadDirection, self.timetable:getPriority(), false, self.timetable:getMaxSpeed(), reason, station)
        end
    end
    if blockade and direction then
        -- A way up to the line taken by a train coming the other way along it is told as that train.
        reason = reason or (wayTaken and (LineTraffic.getEntryProblem(blockade, direction) or LineWaitReason.WAY_TAKEN) or nil)
        traffic:noteRequest(blockade, self.timetable.id, direction, self.timetable:getPriority(), problem == nil, self.timetable:getMaxSpeed(), reason, station)
    end
    return problem, lineID
end

---Returns why the next station on the way of this train behind the given exit, where it does not end its run, has no place for it to wait
---on for its way out of it, as it cannot go onto the blockade behind that way out now (see `LineTraffic:canEnter()`), e.g. as the track
---is closed or a train goes the other way on it. Returns `nil` if it has one, or if the train does not have to wait there. The station is
---the first one on the way of this train behind the exit where routes are set (see `TrainWays.getMapPath()`). The places are the tracks of it
---which can be reached from its entrance and lead to its way out, and which are clear or will be cleared (see `:willBeCleared()`), as in
---`:mayWaitAt()`: for a train which stops there, the tracks of its station (only the ones with a platform if it stops at a platform),
---and for the other ones, the tracks with no reason not to wait long on (see `:getWaitingProblem()`). Each other train coming to that station
---which leaves it through the same way out takes one (see `Dispatcher.trains`). If it has none, the name of the station, the blockade
---behind its way out and the way the train would go onto it are returned too, see `:waitForLine()`.
---@private
---@param exitTile Tile The exit tile.
---@return string?, string?, Blockade?, BlockadeDirection?
function DispatcherTrain:findWaitingRoomAhead(exitTile)
    local node = self:getNextStationNode(exitTile)
    if not node then
        return nil
    end
    local index = node.schematic.index
    local entrance = node.exitIn and index:getExit(node.exitIn)
    local wayOut = node.exitOut and index:getExit(node.exitOut)
    if not entrance or not wayOut or wayOut:isSceneryEnd() or not wayOut.trackID then
        return nil
    end
    local blockade, direction = _MapIndex:getBlockadeEntry(wayOut.trackID)
    local traffic = _Obj.lineTraffic
    if not blockade or not direction or traffic:canEnter(blockade, direction) then
        return nil
    end
    local otherWay = LineTraffic.getOtherWay(direction)
    local tracks, shown = self:getStationTracksFor(node.schematic)
    local free = 0
    for i, place in ipairs(tracks) do
        local tile, track = place.tile, place.track
        if (self:stopsAt(place.station) or not self:getWaitingProblem(tile.trackID, node.schematic))
            and (track:isClear() or self:willBeCleared(track, node.schematic, blockade, otherWay))
            and node.schematic:doesPathExist({entrance, tile, wayOut}, PathMode.TRAIN, nil, nil, self:isElectric()) then
            free = free + 1
        end
    end
    local coming = 0
    for i, id in ipairs(_Utils.tableGetSortedKeys(node.schematic.dispatcher.trains)) do
        local train = node.schematic.dispatcher.trains[id]
        local last = train.steps[#train.steps]
        if id ~= self.timetable.id and not train.entered and last and last.tile.warpID == node.exitOut then
            coming = coming + 1
        end
    end
    if free > coming then
        return nil
    end
    return string.format("station %s has no track to wait on for blockade %s (%d free, %d trains on their way there)", tostring(shown), blockade.id, free, coming), shown, blockade, direction
end

---Returns the first schematic on the way of this train behind the given exit where routes are set (see `TrainWays.getMapPath()`), the station
---it comes to next, with the exits it enters it through and leaves it through. Returns `nil` if its way is not known, or has no such schematic.
---@private
---@param exitTile Tile The exit tile.
---@return MapPathNode?
function DispatcherTrain:getNextStationNode(exitTile)
    local destination = exitTile:getWarpDestination()
    local path = destination and TrainWays.getMapPath(self.timetable, destination.schematic, destination.warpID)
    for i, node in ipairs(path or {}) do
        if node.schematic.index.hasControllableSemaphores then
            return node
        end
    end
    return nil
end

---Returns the tracks of the stations of the given schematic which this train may take there, in the order of the names of the stations
---and of their tracks: the ones it fits on (see `:fitsOn()`), with a platform only if it stops at that station at a platform
---(see `:stopsAtPlatform()`). Returns as the second value the name of the first station, to tell the client, or `nil` if there is none.
---@private
---@param schematic Schematic The schematic.
---@return {station: string, tile: Tile, track: Track}[], string?
function DispatcherTrain:getStationTracksFor(schematic)
    local places, shown = {}, nil
    for i, name in ipairs(_Utils.tableGetSortedKeys(schematic.index.stations)) do
        local station = schematic.index.stations[name]
        local needsPlatform = self:stopsAtPlatform(name, station)
        shown = shown or name
        for j, trackName in ipairs(_Utils.tableGetSortedKeys(station.tracks)) do
            local tile = station.tracks[trackName]
            local track = tile:getTrack()
            if track and (not needsPlatform or station.platforms[trackName]) and self:fitsOn(tile) then
                table.insert(places, {station = name, tile = tile, track = track})
            end
        end
    end
    return places, shown
end

---Returns whether this train stops at the given station, which it has not left yet: for some time, or as its final station.
---@private
---@param name string The station name.
---@return boolean
function DispatcherTrain:stopsAt(name)
    local entry = ServerTimetable.getPendingEntry(self.timetable, name)
    return entry ~= nil and ServerTimetable.isStop(entry)
end

---Returns why the station at the other end of the given blockade, which this train goes onto through the given exit the given way,
---has no track for this train, or `nil` if it has one. The tracks of that station (the first one on the way of this train behind
---the exit where routes are set, see `TrainWays.getMapPath()`) which can be reached from its entrance from the line are counted
---if they are clear, or will be cleared (see `:willBeCleared()`): only the ones with a platform for a train which stops there on a track
---with a platform, as for an alternative track (see `:findRouteToAlternativeTrack()`). Each train on its way along the blockade which ends
---its run there takes one (see `LineTraffic:countTrainsOnWay()`): the other ones leave the station, so this train can wait for them in front
---of it, if it has to.
---A train passing through needs a track too, as its way out of that station may be taken. Nothing is checked if the way of this train
---behind the exit or that station is not known, or if no track of it can be reached at all, e.g. as the schematic of a stop has none.
---The name of the station is returned too if it has no track.
---@private
---@param exitTile Tile The exit tile.
---@param blockade Blockade The blockade behind it.
---@param direction BlockadeDirection The way this train goes onto it.
---@return string?, string?
function DispatcherTrain:findRoomBehindLine(exitTile, blockade, direction)
    local node = self:getNextStationNode(exitTile)
    local entrance = node and node.exitIn and node.schematic.index:getExit(node.exitIn)
    if not node or not entrance then
        return nil
    end
    local tracks, shown = self:getStationTracksFor(node.schematic)
    local free, reachable = 0, 0
    for i, place in ipairs(tracks) do
        if node.schematic:doesPathExist({entrance, place.tile}, PathMode.TRAIN, nil, nil, self:isElectric()) then
            reachable = reachable + 1
            if place.track:isClear() or self:willBeCleared(place.track, node.schematic, blockade, direction) then
                free = free + 1
            end
        end
    end
    -- Only a train which ends its run at that station takes a track there for good; the other ones leave it.
    local onWay = _Obj.lineTraffic:countTrainsOnWay(blockade, direction, function(timetableID)
        local timetable = _Obj:getTimetable(timetableID)
        return not timetable or not timetable:hasStations() or node.schematic.index.stations[timetable:getFinalStationName()] ~= nil
    end)
    if reachable == 0 or free > onWay then
        return nil
    end
    return string.format("station %s behind blockade %s has no track for it (%d free, %d trains on their way there)", shown, blockade.id, free, onWay), shown
end

---Returns whether the given occupied track of the station at the other end of the given blockade will be cleared, so that this train,
---going onto the blockade the given way, may count on it: only trains stand on it which leave that station through another exit than
---onto the blockade, by the plans of its dispatcher. A track with a train which waits for the blockade, ends its run there, has no plan
---(e.g. a train without a timetable), or with a route set onto it, is not.
---@private
---@param track Track The track.
---@param schematic Schematic The schematic of the station.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way this train goes onto the blockade.
---@return boolean
function DispatcherTrain:willBeCleared(track, schematic, blockade, direction)
    local trainIDs = track:getTimetables()
    if track.reserved or #trainIDs == 0 then
        return false
    end
    local otherWay = LineTraffic.getOtherWay(direction)
    local lineTrack = blockade:getEntryTrack(otherWay)
    for i, id in ipairs(trainIDs) do
        local train = schematic.dispatcher.trains[id]
        local last = train and train.steps[#train.steps]
        if not last or not last.tile.warpID or not last.tile.trackID or _Obj:getTrack(last.tile.trackID) == lineTrack then
            return false
        end
    end
    return true
end

---Returns whether this train stops at the given station, which it has not left yet, on a track of it with a platform, as its timetable
---gives that track: for some time, or as its final station.
---@private
---@param name string The station name.
---@param station StationIndexData The station on its schematic.
---@return boolean
function DispatcherTrain:stopsAtPlatform(name, station)
    local entry = ServerTimetable.getPendingEntry(self.timetable, name)
    return entry ~= nil and ServerTimetable.isStop(entry) and entry.track ~= nil and station.platforms[entry.track] ~= nil
end

return DispatcherTrain
