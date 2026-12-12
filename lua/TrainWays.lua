local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")
local Severity = require("lua.core.Utils.LogSeverity")

---Finds where trains are and measures their ways through the schematics, in kilometers (see `RoutingInfo.km`):
---by the lengths of the schematics where they are given, otherwise by the semaphores on the way, one every `SchematicIndex.KM_PER_SEMAPHORE` kilometers.
---How far a train is from the entrance semaphore of a schematic is counted in semaphores, as it tells which signals the train sees.
local TrainWays = {}

---@class TrainPosition
---@field tile Tile A tile of the track the front of the train is on.
---@field dir integer The direction the train goes on that tile.

---@class TrainTarget
---@field schematic Schematic The schematic of the final station of the train, or of the end of the scenery it leaves through.
---@field exits string[]? The exits of that end the train may leave through, if its final station is not on the map, see `MapIndex:getSceneryEnd()`.

---@class TrainWay
---@field km number How many kilometers there are from the front of the train to the exit of the schematic it leaves it through.
---@field schematics Schematic[] The schematics the train goes through on that way, including that schematic.
---@field after MapPath The rest of its way after that schematic, through the schematics as a whole.
---@field exitIn string? The exit the train enters that schematic through, or `nil` if it is on that schematic already.
---@field exitOut string? The exit the train leaves that schematic through, if it is known from its way through the schematics.
---@field tracks table<string, true>? The tracks of its way through that schematic, known for a train on that schematic only (see `DispatcherTrain:getWayOut()`).

---Returns where the front of the given train may be and which way it may be going.
---If its front and direction are known, that is the only position. Otherwise, e.g. when the train has not moved since it got its timetable,
---each tile of a track it is on is taken in both directions of that track, as one of them is the way it will go.
---Returns an empty list if the train is nowhere to be found.
---@param timetable Timetable The timetable of the train.
---@return TrainPosition[]
function TrainWays.getPositions(timetable)
    local head = _Obj.trainTracker:getHead(timetable.id)
    if head and head.tile and head.dir then
        return {{tile = head.tile, dir = head.dir}}
    end
    -- The direction is not known. Count the tracks.
    local trackIDs = {}
    if head then
        table.insert(trackIDs, head.track)
    else
        -- The simulator is asked about the vehicles of the tracks in the same order each time, so that a session can be replayed:
        -- the tracks with any vehicle are found in no order first, without asking it, and sorted, which is quicker than sorting all tracks.
        local occupied = {}
        for key, track in pairs(_Obj.tracks:getItems()) do
            if not _Utils.tableIsEmpty(track.vehicles) then
                table.insert(occupied, track)
            end
        end
        table.sort(occupied, function(a, b) return a.id < b.id end)
        for i, track in ipairs(occupied) do
            for j, id in ipairs(track:getTimetables()) do
                if id == timetable.id then
                    table.insert(trackIDs, track.id)
                end
            end
        end
    end
    local positions = {}
    for i, trackID in ipairs(trackIDs) do
        for j, name in ipairs(_Obj:getSchematicList()) do
            local trackData = _Obj:getSchematic(name).index:getTrack(trackID)
            local tile = trackData and trackData.tiles[1]
            if tile then
                for k, dir in ipairs(tile:getTrackDirections()) do
                    table.insert(positions, {tile = tile, dir = dir})
                end
            end
        end
    end
    return positions
end

---Returns where the way of the given train through the schematics ends: on the schematic of its final station, or, if that station is not
---on the map, at the end of the scenery it leaves through (see `MapIndex:getSceneryEnd()`). Returns `nil` if neither is known.
---@param timetable Timetable The timetable of the train.
---@return TrainTarget?
function TrainWays.getTarget(timetable)
    if not timetable:hasStations() then
        return nil
    end
    local schematic = _MapIndex:getSchematicForStation(timetable:getFinalStationName())
    if schematic then
        return {schematic = schematic}
    end
    local endSchematic, exits = _MapIndex:getSceneryEnd(timetable)
    if endSchematic then
        return {schematic = endSchematic, exits = exits}
    end
    return nil
end

---Returns whether the final station of the given train is on the given schematic, so that its dispatcher leads the train there.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@return boolean
function TrainWays.endsOn(timetable, schematic)
    return timetable:hasStations() and _MapIndex:getSchematicForStation(timetable:getFinalStationName()) == schematic
end

---Returns the tiles of the tracks of the final station of the given train on the given schematic, in the order they are tried as the end of its way:
---the track from its timetable first, then the other tracks of that station in the order of their names.
---Returns the track from the timetable as the second value, or `nil` if it has none or it is not on that station.
---@param timetable Timetable The timetable of the train.
---@param targetSchematic Schematic The schematic of the final station.
---@return Tile[], Tile?
function TrainWays.getFinalTileCandidates(timetable, targetSchematic)
    local finalEntry = timetable.stations[#timetable.stations]
    local station = targetSchematic.index.stations[finalEntry.name]
    if not station then
        return {}, nil
    end
    local preferred = finalEntry.track and station.tracks[finalEntry.track]
    local candidates = {preferred}
    for i, trackName in ipairs(_Utils.tableGetSortedKeys(station.tracks)) do
        local stationTile = station.tracks[trackName]
        if stationTile ~= preferred then
            table.insert(candidates, stationTile)
        end
    end
    return candidates, preferred
end

---Where a train standing on a schematic starts its way from, see `MapPathfinder:setStartTile()`: the tile, where its front is,
---and whether it may change its direction there.
---@alias MapPathStart {tile: Tile, head: TrainHead?, canReverse: boolean}

---Returns the way of the given train from the given exit, or from the given tile, to its final station, through the schematics as a whole.
---Like the plan of a dispatcher (see `DispatcherTrain:getExitTile()`), the way leads to the track of the final station from the timetable,
---or to another track of that station if that one cannot be reached, or only to the schematic of that station if none can,
---as the way to a track may differ from the shortest way to its schematic. Returns `nil` if there is no way at all.
---Returns as the second value the track of the final station the way leads to, if it leads to one, and as the third one the track
---from the timetable, if it is on that station, so that the caller can tell that another one is taken.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic the train enters.
---@param exitIn string? The exit it enters that schematic through, or `nil` if it starts there, e.g. a train which turns around there.
---@param start MapPathStart? Where the train standing on that schematic starts from, if it is known.
---@param log boolean? Whether to write the work of the pathfinder to the log, see `MapPathfinder:examine()`.
---@return MapPath?, Tile?, Tile?
function TrainWays.getMapPath(timetable, schematic, exitIn, start, log)
    local trainTarget = TrainWays.getTarget(timetable)
    if not trainTarget then
        return nil
    end
    local target = trainTarget.schematic
    ---@param targetTile Tile?
    ---@return MapPath?
    local function find(targetTile)
        local pathfinder = MapPathfinder(schematic, target)
        pathfinder:setTrain(timetable)
        pathfinder:setInboundExit(exitIn)
        if start then
            pathfinder:setStartTile(start.tile, start.head, start.canReverse)
        end
        if trainTarget.exits then
            pathfinder:setTargetExits(trainTarget.exits)
        end
        pathfinder:setTargetTile(targetTile)
        local path = pathfinder:findPath()
        if log then
            _Log.write(string.format("Target tile for the Map Pathfinder is: %s", targetTile and targetTile:getLocation() or "none"), Severity.DEBUG)
            pathfinder:examine()
        end
        return path
    end
    if trainTarget.exits then
        return find(nil)
    end
    local candidates, preferred = TrainWays.getFinalTileCandidates(timetable, target)
    for i, candidate in ipairs(candidates) do
        local path = find(candidate)
        if path then
            return path, candidate, preferred
        end
    end
    return find(nil), nil, preferred
end

---Returns whether the way of the given train to its final station leads on from the given position the way it goes: out of the schematic
---of that position through the exit it goes to (see `SchematicIndex:countSemaphoresToExit()`), and on from there to the final station
---(see `TrainWays.getMapPath()`). Returns `true` if the final station is on the schematic of that position, as its dispatcher leads the train there.
---@param timetable Timetable The timetable of the train.
---@param position TrainPosition Where the front of the train is and which way it goes.
---@return boolean
function TrainWays.leadsOnFrom(timetable, position)
    local schematic = position.tile.schematic
    if TrainWays.endsOn(timetable, schematic) then
        return true
    end
    local _, exit = schematic.index:countSemaphoresToExit(position.tile, position.dir)
    local exitTile = exit and schematic.index:getExit(exit)
    if exitTile and exitTile:isSceneryEnd() then
        -- The way leads out of the scenery there only for a train which leaves it through that end.
        local target = TrainWays.getTarget(timetable)
        return target ~= nil and target.schematic == schematic and _Utils.iTableGetValueIndex(target.exits or {}, exit) ~= nil
    end
    local destination = exitTile and exitTile:getWarpDestination()
    return destination ~= nil and TrainWays.getMapPath(timetable, destination.schematic, destination.warpID) ~= nil
end

---Returns the number of semaphores on the way through the given node of a map path, or `nil` if it is not known.
---@param node MapPathNode The node.
---@return integer?
function TrainWays.getNodeSemaphores(node)
    local info = node.exitIn and node.exitOut and node.schematic.index:getRoutingInfo(node.exitIn, node.exitOut)
    return info and info.semaphores
end

---Returns how many kilometers the way through the given node of a map path is long, or `nil` if it is not known, see `RoutingInfo.km`.
---@param node MapPathNode The node.
---@return number?
function TrainWays.getNodeLength(node)
    local info = node.exitIn and node.exitOut and node.schematic.index:getRoutingInfo(node.exitIn, node.exitOut)
    return info and info.km
end

---Follows the way of the given train from the given position up to the given schematic.
---Returns the number of semaphores and the kilometers up to the exit through which the train leaves the schematic before it, the way of the train
---through the schematics as a whole, the index of the node of the given schematic on it, and the schematics the train goes through before it.
---Returns `nil` if the train is on that schematic or its way does not lead there.
---@param timetable Timetable The timetable of the train.
---@param position TrainPosition Where the front of the train is and which way it goes.
---@param schematic Schematic The schematic.
---@return integer?, number?, MapPath?, integer?, Schematic[]?
local function followTo(timetable, position, schematic)
    local start = position.tile.schematic
    if start == schematic then
        return nil
    end
    local semaphores, exit = start.index:countSemaphoresToExit(position.tile, position.dir)
    local exitTile = exit and start.index:getExit(exit)
    local destination = exitTile and exitTile:getWarpDestination()
    if not semaphores or not destination then
        return nil
    end
    local km = semaphores * start.index:getExitSectionLength(assert(exit))
    local path = TrainWays.getMapPath(timetable, destination.schematic, destination.warpID)
    if not path then
        return nil
    end
    local schematics = {start}
    for i, node in ipairs(path) do
        if node.schematic == schematic then
            return semaphores, km, path, i, schematics
        end
        table.insert(schematics, node.schematic)
        local nodeSemaphores, nodeKm = TrainWays.getNodeSemaphores(node), TrainWays.getNodeLength(node)
        if not nodeSemaphores or not nodeKm then
            return nil
        end
        semaphores, km = semaphores + nodeSemaphores, km + nodeKm
    end
    return nil
end

---Returns the way of the given train through the given schematic, if it goes through it from the given exit to the other given one.
---The train must be on its way to the schematic. If its direction is not known, the direction in which its way leads through the schematic is taken.
---Returns `nil` otherwise, e.g. if it is on the schematic already, has passed it, or goes another way.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@param exitIn string? The exit the train must enter the schematic through, or `nil` if any one will do.
---@param exitOut string The exit the train must leave the schematic through.
---@return TrainWay?
function TrainWays.getWayThrough(timetable, schematic, exitIn, exitOut)
    for i, way in ipairs(TrainWays.getWaysThrough(timetable, schematic)) do
        if way.exitOut == exitOut and (not exitIn or way.exitIn == exitIn) then
            return way
        end
    end
    return nil
end

---Returns the ways of the given train through the given schematic, whichever exits they go through: one for each position the train may be in
---(see `TrainWays.getPositions()`) from which its way leads through that schematic, in their order, see `TrainWays.getWayThrough()`.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@return TrainWay[]
function TrainWays.getWaysThrough(timetable, schematic)
    local ways = {}
    if timetable:isFinished() then
        return ways
    end
    for i, position in ipairs(TrainWays.getPositions(timetable)) do
        local _, km, path, index, schematics = followTo(timetable, position, schematic)
        local node = path and path[index]
        local nodeKm = km and node and node.exitOut and TrainWays.getNodeLength(node)
        if nodeKm then
            assert(path)
            assert(schematics)
            assert(node)
            table.insert(schematics, schematic)
            local after = {}
            for j = index + 1, #path do
                table.insert(after, path[j])
            end
            table.insert(ways, {km = km + nodeKm, schematics = schematics, after = after, exitIn = node.exitIn, exitOut = node.exitOut})
        end
    end
    return ways
end

---Returns the number of semaphores the given train has to pass before it gets to the given exit of the given schematic,
---through which it enters that schematic. Returns `nil` if the train is on that schematic already, its timetable is finished,
---or its way does not lead there through that exit, e.g. also when the switches of the station it is on do not lead its way yet.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@param exitIn string The exit the train enters the schematic through.
---@return integer?
local function getDistanceToExit(timetable, schematic, exitIn)
    if timetable:isFinished() then
        return nil
    end
    for i, position in ipairs(TrainWays.getPositions(timetable)) do
        local semaphores, _, path, index = followTo(timetable, position, schematic)
        if path and path[index].exitIn == exitIn then
            return semaphores
        end
    end
    return nil
end

---Returns the number of semaphores the given train has to pass before it gets to the entrance semaphore of the given schematic,
---which it enters through the given exit (see `SchematicIndex.exitsToEntranceSemaphores`). The entrance semaphore itself is not counted.
---Returns `nil` if the train is on that schematic already, its way does not lead there through that exit, or that exit has no entrance semaphore.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@param exitIn string The exit the train enters the schematic through.
---@return integer?
function TrainWays.getDistanceToEntrance(timetable, schematic, exitIn)
    local before = schematic.index.semaphoresBeforeEntrance[exitIn]
    local distance = before and getDistanceToExit(timetable, schematic, exitIn)
    return distance and distance + before
end

---Returns whether the way of the given train, from where its front is now, leads into the given schematic through the given exit.
---Returns `false` also when that is not known, e.g. when the switches of the station the train is on do not lead its way yet.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic.
---@param exitIn string The exit.
---@return boolean
function TrainWays.leadsInThrough(timetable, schematic, exitIn)
    return getDistanceToExit(timetable, schematic, exitIn) ~= nil
end

return TrainWays
