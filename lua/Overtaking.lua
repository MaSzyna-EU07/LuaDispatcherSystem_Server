local TrainWays = require("lua.TrainWays")
local SchematicIndex = require("lua.SchematicIndex")
local Severity = require("lua.core.Utils.LogSeverity")

---Decides whether a slow train should wait on a side track of a station, so that a faster train behind it can pass it.
---
---The ways are measured in kilometers, see `TrainWays`.
---A slow train A waits at the station S for a train B behind it if B would catch up with A before the place N where A could let it pass
---next: the next station with more than one track on their common way, the place where their ways part, or the end of A's way.
---B is held up already when it comes `HEADWAY_SEMAPHORES` block sections (of `KM_PER_SEMAPHORE` each) behind A, as the signals show it a caution then, so A has to be
---ahead of B at N by at least the time it needs to go that far. B's advantage is the difference of the times A and B need to get to N,
---with that time added. If it is at least `MARGIN` seconds for any train behind A,
---A waits for it. If no train has an advantage over `-MARGIN`, A goes on. Otherwise, the decision is random, as different dispatchers
---could decide either way: the bigger the advantage, the more likely A waits.
---B is a more important train than A, or, with a chance, one which is much faster, see `Overtaking.isCandidate()`.
---It is decided once, when A is near S and its route into S is to be set (see `DispatcherTrain:decideOvertaking()`), and A waits
---on a track the trains going through S do not use, or on one of those only if no other train needs it soon (see `DispatcherTrain:getSideTrackTile()`).
local Overtaking = {}

---How long the line is on average for each semaphore on it, in kilometers.
Overtaking.KM_PER_SEMAPHORE = SchematicIndex.KM_PER_SEMAPHORE
---The advantage, in seconds, above which a train behind certainly is let through, and below the negative of which it certainly is not.
Overtaking.MARGIN = 60
---How many block sections behind a slow train a fast train is held up already, by the signals showing it a caution.
Overtaking.HEADWAY_SEMAPHORES = 2
---How long a train waits for a train which is late, in seconds after the time that train was expected at the station.
Overtaking.WAIT_LIMIT = 900
---How much faster than the slow train (by their maximum speeds, `0.15` for 15%) a train which is not more important has to be
---to be let through at all, see `Overtaking.getCandidateChance()`.
Overtaking.MIN_SPEED_GAIN = 0.15
---How much faster than the slow train a train of the same importance has to be to be let through for sure.
Overtaking.FULL_SPEED_GAIN = 0.25
---The chance that a less important train, faster by at least `FULL_SPEED_GAIN`, is let through, e.g. a fast freight train behind a regional one.
Overtaking.LESS_IMPORTANT_CHANCE = 0.2

---Returns the chance that the second given train is considered for being let through by the first one at all, before its advantage
---is counted (see `Overtaking.getCandidates()`). A more important train always is. One of the same importance is if it is faster
---by at least `FULL_SPEED_GAIN`, never if by less than `MIN_SPEED_GAIN`, and with a chance growing evenly in between, as different
---dispatchers would decide either way. A less important one is with `LESS_IMPORTANT_CHANCE` of that chance.
---@param timetable Timetable The timetable of the slow train.
---@param other Timetable The timetable of the train behind it.
---@return number
function Overtaking.getCandidateChance(timetable, other)
    local priority, otherPriority = timetable:getPriority(), other:getPriority()
    if otherPriority > priority then
        return 1
    end
    local gain = other:getMaxSpeed() / timetable:getMaxSpeed() - 1
    local chance = math.max(0, math.min(1, (gain - Overtaking.MIN_SPEED_GAIN) / (Overtaking.FULL_SPEED_GAIN - Overtaking.MIN_SPEED_GAIN)))
    if otherPriority < priority then
        chance = chance * Overtaking.LESS_IMPORTANT_CHANCE
    end
    return chance
end

---Returns whether the second given train is considered for being let through by the first one at the given station, by the chance
---of `Overtaking.getCandidateChance()`. The draw is the same each time for the same trains at the same station.
---@param timetable Timetable The timetable of the slow train.
---@param other Timetable The timetable of the train behind it.
---@param schematic Schematic The schematic of the station.
---@return boolean
function Overtaking.isCandidate(timetable, other, schematic)
    local chance = Overtaking.getCandidateChance(timetable, other)
    if chance >= 1 or chance <= 0 then
        return chance >= 1
    end
    return _Random:derive("overtaking_candidate", timetable.id, schematic.shortcut, other.id):float() < chance
end

---Returns how many seconds the given train needs to go the given number of kilometers.
---@param timetable Timetable The timetable of the train.
---@param km number The length of the way, in kilometers.
---@return number
function Overtaking.getRunningTime(timetable, km)
    return timetable:getRunningTime(km)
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
        if _Utils.tableCountKeys(station.tracks) > 1 then
            return true
        end
    end
    return false
end

---Returns how many kilometers two trains go together after a station, up to the place where the first one could let the second one pass next,
---and the schematics on that common way, without that place.
---That place is the next station with a side track, the place where their ways part, or the end of the first train's way.
---@param after1 MapPath The way of the first train after the station.
---@param after2 MapPath The way of the second train after the station.
---@return number, Schematic[]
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
        local km = TrainWays.getNodeLength(node)
        if not km then
            break
        end
        distance = distance + km
        table.insert(schematics, node.schematic)
    end
    return distance, schematics
end

---@class OvertakingCandidate
---@field timetable Timetable The timetable of the train behind.
---@field advantage number How many seconds sooner it would get to the place where it could pass next.
---@field expected integer When it is expected to leave the station, as `Time:getInt()`.
---@field way TrainWay Its way through the station, see `TrainWays.getWayThrough()` and `DispatcherTrain:getWayOut()`.

---Returns the trains which could pass the given train at the given station, each one with its advantage.
---The train must be about to leave the station through `exitOut`, `distance` kilometers away from leaving it.
---Only a train which may be let through counts, see `Overtaking.isCandidate()`.
---A train coming to the station through any exit counts, if it leaves it through that exit too: e.g. a faster train coming
---from another line, which joins the way of the slow train at the station, as at a junction. So does a train standing on the station,
---which leaves it through that exit (see `DispatcherTrain:getWayOut()`): it is let through if it leaves soon enough, e.g. a train
---waiting for its departure time, which would go right after the slow one.
---@param timetable Timetable The timetable of the slow train.
---@param schematic Schematic The schematic of the station.
---@param exitOut string The exit the slow train leaves the station through.
---@param distance number How many kilometers the slow train has to go to leave the station.
---@param exclude table<string, true>? The trains not to be considered, keyed by their timetable IDs.
---@return OvertakingCandidate[]
function Overtaking.getCandidates(timetable, schematic, exitOut, distance, exclude)
    local exitTile = schematic.index:getExit(exitOut)
    local destination = exitTile and exitTile:getWarpDestination()
    local after = destination and TrainWays.getMapPath(timetable, destination.schematic, destination.warpID)
    if not after then
        return {}
    end
    local candidates = {}
    for i, id in ipairs(_Obj:getTimetableList()) do
        local other = _Obj:assertGetTimetable(id)
        if id ~= timetable.id and not (exclude and exclude[id]) and Overtaking.isCandidate(timetable, other, schematic) then
            local way = TrainWays.getWayThrough(other, schematic, nil, exitOut)
            if not way then
                local train = schematic.dispatcher.trains[id]
                way = train and train:getWayOut(exitOut)
            end
            if way then
                local common, commonSchematics = Overtaking.getCommonWay(after, way.after)
                local slowTime = Overtaking.getRunningTime(timetable, distance + common)
                    + Overtaking.getStoppingTime(timetable, _Utils.tableAdd({schematic}, commonSchematics))
                local fastToStation = Overtaking.getRunningTime(other, way.km) + Overtaking.getStoppingTime(other, way.schematics)
                local fastTime = fastToStation + Overtaking.getRunningTime(other, common) + Overtaking.getStoppingTime(other, commonSchematics)
                local headway = Overtaking.getRunningTime(timetable, Overtaking.HEADWAY_SEMAPHORES * Overtaking.KM_PER_SEMAPHORE)
                table.insert(candidates, {timetable = other, advantage = slowTime + headway - fastTime, expected = _CurrentTime:getInt() + fastToStation, way = way})
            end
        end
    end
    return candidates
end

---Returns whether the given train may wait at the given station to let a train behind it pass: whether a train behind it has an advantage
---over `-MARGIN` seconds, so that `Overtaking.decide()` would make it wait at once or at random. See `Overtaking.getCandidates()` for the parameters.
---@param timetable Timetable The timetable of the slow train.
---@param schematic Schematic The schematic of the station.
---@param exitOut string The exit the slow train leaves the station through.
---@param distance number How many kilometers the slow train has to go to leave the station.
---@return boolean
function Overtaking.mayWait(timetable, schematic, exitOut, distance)
    for i, candidate in ipairs(Overtaking.getCandidates(timetable, schematic, exitOut, distance)) do
        if candidate.advantage > -Overtaking.MARGIN then
            return true
        end
    end
    return false
end

---@class OvertakingDecision
---@field by Timetable? The train to be let through, or `nil` if the slow train goes on.
---@field expected integer? When that train is expected to leave the station, as `Time:getInt()`.
---@field way TrainWay? The way of that train through the station.

---Decides whether the given train waits at the given station to let a train behind it pass, and which one.
---The train with the biggest advantage is taken. See `Overtaking` for how the decision is made.
---@param timetable Timetable The timetable of the slow train.
---@param schematic Schematic The schematic of the station.
---@param exitOut string The exit the slow train leaves the station through.
---@param distance number How many kilometers the slow train has to go to leave the station.
---@param exclude table<string, true>? The trains not to be considered, keyed by their timetable IDs.
---@return OvertakingDecision
function Overtaking.decide(timetable, schematic, exitOut, distance, exclude)
    local best = nil
    for i, candidate in ipairs(Overtaking.getCandidates(timetable, schematic, exitOut, distance, exclude)) do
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
        local random = _Random:derive("overtaking", timetable.id, schematic.shortcut, best.timetable.id)
        wait = random:float() < (best.advantage + margin) / (2 * margin)
    end
    _Log.write(string.format("Overtaking at %s: %s has an advantage of %d s over %s, which %s", schematic.shortcut, best.timetable.id, best.advantage, timetable.id, wait and "waits" or "goes on"), Severity.INFO)
    if not wait then
        return {}
    end
    return {by = best.timetable, expected = best.expected, way = best.way}
end

return Overtaking
