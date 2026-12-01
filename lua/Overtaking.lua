local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")
local Severity = require("lua.core.Utils.LogSeverity")

---Decides whether a slow train should wait on a side track of a station, so that a faster train behind it can pass it.
---
---The ways are measured in semaphores (see `RoutingInfo.semaphores`), each one standing for `KM_PER_SEMAPHORE` of the line.
---A slow train A waits at the station S for a train B behind it if B would catch up with A before the place N where A could let it pass
---next: the next station with more than one track on their common way, the place where their ways part, or the end of A's way.
---The difference of the times A and B need to get to N is B's advantage. If it is at least `MARGIN` seconds for any train behind A,
---A waits for it. If no train has an advantage over `-MARGIN`, A goes on. Otherwise, the decision is random, as different dispatchers
---could decide either way: the bigger the advantage, the more likely A waits.
local Overtaking = {}

---How long the line is on average for each semaphore on it, in kilometers.
Overtaking.KM_PER_SEMAPHORE = 1.3
---The advantage, in seconds, above which a train behind certainly is let through, and below the negative of which it certainly is not.
Overtaking.MARGIN = 180
---How long a train waits for a train which is late, in seconds after the time that train was expected at the station.
Overtaking.WAIT_LIMIT = 900
-- TODO: Replace with a central source of randomness, which other features will need too (e.g. seeded, so that a session can be repeated).
---Returns a random number between 0 and 1. Replaced in the tests.
Overtaking.random = math.random

---Returns how many seconds the given train needs to go the given number of semaphores.
---@param timetable Timetable The timetable of the train.
---@param semaphores integer The length of the way, in semaphores.
---@return number
function Overtaking.getRunningTime(timetable, semaphores)
    return timetable:getRunningTime(semaphores * Overtaking.KM_PER_SEMAPHORE)
end

---Returns how many seconds the given train will stand at the stations on the given schematics, see `Timetable:getStoppingTime()`.
---@param timetable Timetable The timetable of the train.
---@param schematics Schematic[] The schematics on its way.
---@return number
function Overtaking.getStoppingTime(timetable, schematics)
    local names = {}
    for i, schematic in ipairs(schematics) do
        for name, _ in pairs(schematic.index.stations) do
            names[name] = true
        end
    end
    return timetable:getStoppingTime(names, _CurrentTime)
end

---Returns whether a train can wait on a side track of the given schematic: it has a station with more than one track.
---@param schematic Schematic The schematic.
---@return boolean
function Overtaking.hasSideTrack(schematic)
    for name, station in pairs(schematic.index.stations) do
        if #_Utils.tableGetSortedKeys(station.tracks) > 1 then
            return true
        end
    end
    return false
end

---Returns the way of the given train from the given exit to its final station, through the schematics as a whole.
---Returns `nil` if there is no such way.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic the train enters.
---@param exitIn string The exit it enters that schematic through.
---@return MapPath?
function Overtaking.getMapPath(timetable, schematic, exitIn)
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
local function getNodeSemaphores(node)
    local info = node.exitIn and node.exitOut and node.schematic.index:getRoutingInfo(node.exitIn, node.exitOut)
    return info and info.semaphores
end

---@class OvertakingWay
---@field distance integer The number of semaphores from the front of the train to the exit of the station it leaves it through.
---@field schematics Schematic[] The schematics the train goes through on that way, including the station.
---@field after MapPath The rest of its way after the station, through the schematics as a whole.

---@class OvertakingPosition
---@field tile Tile A tile of the track the front of the train is on.
---@field dir integer The direction the train goes on that tile.

---Returns where the front of the given train may be and which way it may be going.
---If its front and direction are known, that is the only position. Otherwise, e.g. when the train has not moved since it got its timetable,
---each tile of a track it is on is taken in both directions of that track, as one of them is the way it will go.
---Returns an empty list if the train is nowhere to be found.
---@param timetable Timetable The timetable of the train.
---@return OvertakingPosition[]
function Overtaking.getPositions(timetable)
    local head = _Obj.trainTracker:getHead(timetable.id)
    if head and head.tile and head.dir then
        return {{tile = head.tile, dir = head.dir}}
    end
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

---Returns the way of the given train through the given station, if it goes through it from the given exit to the other given one.
---The train must be on its way to the station. If its direction is not known, the direction in which its way leads through the station is taken.
---Returns `nil` otherwise, e.g. if it is on the station already, has passed it, or goes another way.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic of the station.
---@param exitIn string? The exit the train must enter the station through, or `nil` if any one will do.
---@param exitOut string The exit the train must leave the station through.
---@return OvertakingWay?
function Overtaking.getWayThrough(timetable, schematic, exitIn, exitOut)
    if timetable:isFinished() then
        return nil
    end
    for i, position in ipairs(Overtaking.getPositions(timetable)) do
        local way = Overtaking.getWayFrom(timetable, position, schematic, exitIn, exitOut)
        if way then
            return way
        end
    end
    return nil
end

---Returns the way of the given train from the given position through the given station, see `Overtaking.getWayThrough()`.
---@private
---@param timetable Timetable The timetable of the train.
---@param position OvertakingPosition Where the front of the train is and which way it goes.
---@param schematic Schematic The schematic of the station.
---@param exitIn string? The exit the train must enter the station through, or `nil` if any one will do.
---@param exitOut string The exit the train must leave the station through.
---@return OvertakingWay?
function Overtaking.getWayFrom(timetable, position, schematic, exitIn, exitOut)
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
    local path = Overtaking.getMapPath(timetable, destination.schematic, destination.warpID)
    if not path then
        return nil
    end
    local schematics = {start}
    for i, node in ipairs(path) do
        table.insert(schematics, node.schematic)
        if node.schematic == schematic then
            if (exitIn and node.exitIn ~= exitIn) or node.exitOut ~= exitOut then
                return nil
            end
            local semaphores = getNodeSemaphores(node)
            if not semaphores then
                return nil
            end
            local after = {}
            for j = i + 1, #path do
                table.insert(after, path[j])
            end
            return {distance = distance + semaphores, schematics = schematics, after = after}
        end
        local semaphores = getNodeSemaphores(node)
        if not semaphores then
            return nil
        end
        distance = distance + semaphores
    end
    return nil
end

---Returns how many semaphores two trains go together after a station, up to the place where the first one could let the second one pass next,
---and the schematics on that common way, without that place.
---That place is the next station with a side track, the place where their ways part, or the end of the first train's way.
---@param after1 MapPath The way of the first train after the station.
---@param after2 MapPath The way of the second train after the station.
---@return integer, Schematic[]
function Overtaking.getCommonWay(after1, after2)
    local distance = 0
    local schematics = {}
    for i, node in ipairs(after1) do
        local other = after2[i]
        if not other or other.schematic ~= node.schematic or other.exitIn ~= node.exitIn or other.exitOut ~= node.exitOut then
            break
        end
        if Overtaking.hasSideTrack(node.schematic) then
            break
        end
        local semaphores = getNodeSemaphores(node)
        if not semaphores then
            break
        end
        distance = distance + semaphores
        table.insert(schematics, node.schematic)
    end
    return distance, schematics
end

---Joins two lists of schematics.
---@param a Schematic[]
---@param b Schematic[]
---@return Schematic[]
local function join(a, b)
    local result = {}
    for i, schematic in ipairs(a) do
        table.insert(result, schematic)
    end
    for i, schematic in ipairs(b) do
        table.insert(result, schematic)
    end
    return result
end

---@class OvertakingCandidate
---@field timetable Timetable The timetable of the train behind.
---@field advantage number How many seconds sooner it would get to the place where it could pass next.
---@field expected number When it is expected to leave the station, as `Time:getInt()`.

---Returns the trains which could pass the given train at the given station, each one with its advantage.
---The train must be about to go through the station from `exitIn` to `exitOut`, `distance` semaphores away from leaving it.
---@param timetable Timetable The timetable of the slow train.
---@param schematic Schematic The schematic of the station.
---@param exitIn string? The exit the slow train enters the station through, or `nil` if it is on the station already.
---@param exitOut string The exit the slow train leaves the station through.
---@param distance integer The number of semaphores the slow train has to go to leave the station.
---@param exclude table<string, true>? The trains not to be considered, keyed by their timetable IDs.
---@return OvertakingCandidate[]
function Overtaking.getCandidates(timetable, schematic, exitIn, exitOut, distance, exclude)
    local exitTile = schematic.index:getExit(exitOut)
    local destination = exitTile and exitTile:getWarpDestination()
    local after = destination and Overtaking.getMapPath(timetable, destination.schematic, destination.warpID)
    if not after then
        return {}
    end
    local priority = timetable:getPriority()
    local candidates = {}
    for i, id in ipairs(_Obj:getTimetableList()) do
        local other = _Obj:assertGetTimetable(id)
        if id ~= timetable.id and not (exclude and exclude[id]) and other:getPriority() > priority then
            local way = Overtaking.getWayThrough(other, schematic, exitIn, exitOut)
            if way then
                local common, commonSchematics = Overtaking.getCommonWay(after, way.after)
                local slowTime = Overtaking.getRunningTime(timetable, distance + common)
                    + Overtaking.getStoppingTime(timetable, join({schematic}, commonSchematics))
                local fastToStation = Overtaking.getRunningTime(other, way.distance) + Overtaking.getStoppingTime(other, way.schematics)
                local fastTime = fastToStation + Overtaking.getRunningTime(other, common) + Overtaking.getStoppingTime(other, commonSchematics)
                table.insert(candidates, {timetable = other, advantage = slowTime - fastTime, expected = _CurrentTime:getInt() + fastToStation})
            end
        end
    end
    return candidates
end

---@class OvertakingDecision
---@field by Timetable? The train to be let through, or `nil` if the slow train goes on.
---@field expected number? When that train is expected to leave the station, as `Time:getInt()`.

---Decides whether the given train waits at the given station to let a train behind it pass, and which one.
---The train with the biggest advantage is taken. See `Overtaking` for how the decision is made.
---@param timetable Timetable The timetable of the slow train.
---@param schematic Schematic The schematic of the station.
---@param exitIn string? The exit the slow train enters the station through, or `nil` if it is on the station already.
---@param exitOut string The exit the slow train leaves the station through.
---@param distance integer The number of semaphores the slow train has to go to leave the station.
---@param exclude table<string, true>? The trains not to be considered, keyed by their timetable IDs.
---@return OvertakingDecision
function Overtaking.decide(timetable, schematic, exitIn, exitOut, distance, exclude)
    local best = nil
    for i, candidate in ipairs(Overtaking.getCandidates(timetable, schematic, exitIn, exitOut, distance, exclude)) do
        if not best or candidate.advantage > best.advantage then
            best = candidate
        end
    end
    if not best then
        return {}
    end
    local margin = Overtaking.MARGIN
    local wait
    if best.advantage >= margin then
        wait = true
    elseif best.advantage <= -margin then
        wait = false
    else
        -- Uncertain: the bigger the advantage, the more likely the train waits.
        wait = Overtaking.random() < (best.advantage + margin) / (2 * margin)
    end
    _Log.write(string.format("Overtaking at %s: %s has an advantage of %d s over %s, which %s", schematic.shortcut, best.timetable.id, best.advantage, timetable.id, wait and "waits" or "goes on"), Severity.INFO)
    if not wait then
        return {}
    end
    return {by = best.timetable, expected = best.expected}
end

return Overtaking
