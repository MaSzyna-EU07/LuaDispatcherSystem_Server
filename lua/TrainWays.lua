local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")

---Finds where trains are and measures their ways through the schematics.
---The ways are measured in semaphores (see `RoutingInfo.semaphores`).
---It is assumed that a semaphore stands every 1.3 km. Better ways of measurement may be added in the future.
local TrainWays = {}

---@class TrainPosition
---@field tile Tile A tile of the track the front of the train is on.
---@field dir integer The direction the train goes on that tile.

---@class TrainWay
---@field distance integer The number of semaphores from the front of the train to the exit of the schematic it leaves it through.
---@field schematics Schematic[] The schematics the train goes through on that way, including that schematic.
---@field after MapPath The rest of its way after that schematic, through the schematics as a whole.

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
        for key, track in pairs(_Obj.tracks) do
            for i, id in ipairs(track:getTimetables()) do
                if id == timetable.id then
                    table.insert(trackIDs, track.id)
                end
            end
        end
        table.sort(trackIDs)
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

---Returns the way of the given train from the given exit to its final station, through the schematics as a whole.
---Returns `nil` if there is no such way.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic the train enters.
---@param exitIn string The exit it enters that schematic through.
---@return MapPath?
function TrainWays.getMapPath(timetable, schematic, exitIn)
    local target = _MapIndex:getSchematicForStation(timetable:getFinalStationName())
    if not target then
        return nil
    end
    local pathfinder = MapPathfinder(schematic, target)
    pathfinder:setInboundExit(exitIn)
    return pathfinder:findPath()
end

---Returns the number of semaphores on the way through the given node of a map path, or `nil` if it is not known.
---@param node MapPathNode The node.
---@return integer?
function TrainWays.getNodeSemaphores(node)
    local info = node.exitIn and node.exitOut and node.schematic.index:getRoutingInfo(node.exitIn, node.exitOut)
    return info and info.semaphores
end

---Follows the way of the given train from the given position up to the given schematic.
---Returns the number of semaphores up to the exit through which the train leaves the schematic before it, the way of the train
---through the schematics as a whole, the index of the node of the given schematic on it, and the schematics the train goes through before it.
---Returns `nil` if the train is on that schematic or its way does not lead there.
---@param timetable Timetable The timetable of the train.
---@param position TrainPosition Where the front of the train is and which way it goes.
---@param schematic Schematic The schematic.
---@return integer?, MapPath?, integer?, Schematic[]?
local function followTo(timetable, position, schematic)
    local start = position.tile.schematic
    if start == schematic then
        return nil
    end
    local distance, exit = start.index:countSemaphoresToExit(position.tile, position.dir)
    local exitTile = exit and start.index:getExit(exit)
    local destination = exitTile and exitTile:getWarpDestination()
    if not destination then
        return nil
    end
    local path = TrainWays.getMapPath(timetable, destination.schematic, destination.warpID)
    if not path then
        return nil
    end
    local schematics = {start}
    for i, node in ipairs(path) do
        if node.schematic == schematic then
            return distance, path, i, schematics
        end
        table.insert(schematics, node.schematic)
        local semaphores = TrainWays.getNodeSemaphores(node)
        if not semaphores then
            return nil
        end
        distance = distance + semaphores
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
    if timetable:isFinished() then
        return nil
    end
    for i, position in ipairs(TrainWays.getPositions(timetable)) do
        local distance, path, index, schematics = followTo(timetable, position, schematic)
        local node = path and path[index]
        local semaphores = node and node.exitOut == exitOut and (not exitIn or node.exitIn == exitIn) and TrainWays.getNodeSemaphores(node)
        if semaphores then
            ---@cast path MapPath
            ---@cast schematics Schematic[]
            table.insert(schematics, schematic)
            local after = {}
            for j = index + 1, #path do
                table.insert(after, path[j])
            end
            return {distance = distance + semaphores, schematics = schematics, after = after}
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
    if timetable:isFinished() or not before then
        return nil
    end
    for i, position in ipairs(TrainWays.getPositions(timetable)) do
        local distance, path, index = followTo(timetable, position, schematic)
        if path and path[index].exitIn == exitIn then
            return distance + before
        end
    end
    return nil
end

return TrainWays
