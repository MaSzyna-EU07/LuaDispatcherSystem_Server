local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local SchematicIndex = require("lua.SchematicIndex")

-- The cost of a way is the time the train needs to go it, in seconds: the fastest way is taken, see `MapPathfinder:getPassingTime()`.
---The extra cost of a way on which the train changes its direction, in seconds.
local DIRECTION_CHANGE_COST = 5 * 60
---The extra cost of a direction change of a train which is not bidirectional, e.g. when the locomotive has to run around its train, in seconds.
local DIRECTION_CHANGE_COST_ONE_WAY = 20 * 60
---The extra cost of going on the track of the opposite direction (W24), in seconds.
local OPPOSITE_TRACK_COST = 5 * 60
---How many times longer a way through a schematic counts for a train on the tracks of the other kind: a regional train
---on long-distance tracks, or another train on suburban ones (see `Tile.warpSuburban`). A factor rather than a fixed cost,
---so that where there are no tracks of the train's kind, all the ways count the same and the fastest one is still taken.
local OTHER_TRACKS_FACTOR = 3

---Returns whether a way can lead through the given exit of the given schematic: an exit of a schematic where routes are set needs a track,
---as the routes lead to it and the plans of the trains coming through it start from it (see `SchematicIndex:checkExits()`).
---A way through an exit without one would end there, the train stopping in front of it.
---@param tile Tile The exit tile.
---@param schematic Schematic The schematic of that tile.
---@return boolean
local function isExitUsable(tile, schematic)
    return tile.trackID ~= nil or not schematic.index.hasControllableSemaphores
end

---Returns whether the given train may leave through the given exit onto the line behind it: not onto a closed track
---(see `Blockade:setClosed()`), unless it is admitted onto it (see `LineTraffic:isAdmitted()`), nor onto a blockade which leads only
---the other way (see `MapIndex:getBlockadeEntry()`), as the train would never be let onto it (see `DispatcherTrain:letOntoLine()`).
---@param tile Tile The exit tile the train leaves through.
---@param timetableID string? The timetable ID of the train, if it is known.
---@return boolean
local function canLeaveOntoLine(tile, timetableID)
    local blockade, direction = _MapIndex:getBlockadeEntry(tile.trackID)
    if not blockade then
        return true
    end
    if blockade.closed and not (timetableID and _Obj.lineTraffic:isAdmitted(blockade, timetableID)) then
        return false
    end
    return blockade.bidirectional or blockade.direction == direction
end

---@class MapPathfinder : Class
---@overload fun(start: Schematic, target: Schematic): MapPathfinder
local MapPathfinder = Class:derive("MapPathfinder")

---@alias MapPathNode {schematic: Schematic, exitIn: string?, exitOut: string?}
---@alias MapPath MapPathNode[]

---Creates a new Map Pathfinder.
---Unlike the regular Pathfinder, this one pathfinds between schematics.
---@param start Schematic The starting schematic.
---@param target Schematic The target schematic.
function MapPathfinder:new(start, target)
    self.start = start
    self.startInboundExit = nil
    self.startTile = nil -- The tile the train is on, used to check which exits it can reach if it does not come from any of them.
    ---@type TrainHead?
    self.startHead = nil -- Where the front of the train is, so that the check respects its direction.
    self.startAllowReverse = false
    self.target = target
    self.targetTile = nil -- More precise information for the pathfinder
    ---The exits of the target schematic the train is to leave it through, if it goes out of the scenery there, see `:setTargetExits()`.
    ---@type string[]?
    self.targetExits = nil
    ---The exit of the target schematic the found way leaves it through, if the train goes out of the scenery there.
    ---@type string?
    self.targetExitOut = nil
    ---The maximum speed of the train, in km/h, see `:setSpeed()`.
    self.speed = 160
    ---Whether the train takes the suburban tracks, see `:setSuburban()`.
    self.suburban = false
    self.mode = PathMode.TRAIN
    self.electrified = false
    self.bidirectional = true
    ---The timetable ID of the train, if it is known, for the closed tracks it is admitted onto, see `:setTrain()`.
    ---@type string?
    self.timetableID = nil

    -- Each entry in this table is an exploration possibility.
    --
    -- The entries are keyed per schematic AND THEN per that schematic's inbound exit, because a route can incorporate going through a single schematic
    -- multiple times from different directions (for example, if we are turning around at the next station and have to backtrack a bit).
    --
    -- `prev` determines the previous entry in the table, used for tracing the route back at the end.
    --
    -- `order` is the number of the entry in the order the entries have been set. Of the entries with the same cost, the one set first
    -- is explored first, so that the search does not depend on the order in which `pairs()` goes through the schematics, which changes from run to run.
    ---@alias MapPathfinderEntry {cost: {base: number, total: number}, explored: boolean, prev: {schematic: Schematic, exit: string, exitOut: string}?, order: integer?}
    ---@type table<Schematic, table<string, MapPathfinderEntry>>
    self.schematics = {}
    self.targetInboundExit = nil -- Stores the inbound exit of the target schematic after pathfinding is complete.
    ---The number of entries set so far, see `MapPathfinderEntry.order`.
    self.entryCount = 0
end

---Returns a pathfinder entry for the specified combination of schematic and its inbound exit, or `nil` if it is not there.
---@private
---@param schematic Schematic The schematic to be searched for.
---@param exit string? The inbound exit to be searched for.
---@return MapPathfinderEntry?
function MapPathfinder:getEntry(schematic, exit)
    return self.schematics[schematic] and self.schematics[schematic][exit or ""]
end

---Sets a pathfinder entry for the specified combination of schematic and its inbound exit.
---@private
---@param schematic Schematic The schematic to be used.
---@param exit string? The schematic's inbound exit to be saved into.
---@param entry MapPathfinderEntry The pathfinder entry to be saved.
function MapPathfinder:setEntry(schematic, exit, entry)
    self.entryCount = self.entryCount + 1
    entry.order = self.entryCount
    self.schematics[schematic] = self.schematics[schematic] or {}
    self.schematics[schematic][exit or ""] = entry
end

---Returns whether the first entry goes before the second one: it costs less, or the same and has been set earlier.
---@param a MapPathfinderEntry The first entry.
---@param b MapPathfinderEntry The second entry.
---@return boolean
local function isBefore(a, b)
    if a.cost.total ~= b.cost.total then
        return a.cost.total < b.cost.total
    end
    return a.order < b.order
end

---Sets the starting inbound exit for the starting schematic for this Map Pathfinder.
---@param exitIn string? The exit to be considered as the entrance for this Pathfinder.
function MapPathfinder:setInboundExit(exitIn)
    self.startInboundExit = exitIn
end

---Sets the tile the train is on in the starting schematic.
---If the train does not come from any exit (no inbound exit is set), only the exits it can reach from this tile are considered.
---@param tile Tile? The tile the train is on.
---@param head TrainHead? Where the front of the train is. If it is on the tile's track, the train must reach the exit going forward, unless `allowReverse` is set.
---@param allowReverse boolean? Whether the train can go backwards from the tile.
function MapPathfinder:setStartTile(tile, head, allowReverse)
    self.startTile = tile
    self.startHead = head
    self.startAllowReverse = allowReverse == true
end

---Sets the target tile to target in the target schematic.
---@param tile Tile? The target tile.
function MapPathfinder:setTargetTile(tile)
    self.targetTile = tile
end

---Sets the exits of the target schematic, ends of the scenery (see `Tile:isSceneryEnd()`), the train is to leave it through, instead of
---a tile on it to get to: the way leads out through the one of them which it can get to from where it enters that schematic, or from
---where it stands there. Of more of them, the one with the lowest cost is taken, see `:getTargetExitCost()`.
---@param exits string[] The IDs of the exits.
function MapPathfinder:setTargetExits(exits)
    self.targetExits = exits
end

---Sets the maximum speed of the train, in km/h. The way the train needs the least time for is taken, see `:getPassingTime()`.
---@param speed number The speed.
function MapPathfinder:setSpeed(speed)
    self.speed = speed
end

---Sets whether the train takes the suburban tracks (see `Tile.warpSuburban`), as a regional train does, or the long-distance ones.
---A way on the tracks of the other kind is taken only if it is faster even though it counts `OTHER_TRACKS_FACTOR` times longer.
---@param suburban boolean Whether the train takes the suburban tracks.
function MapPathfinder:setSuburban(suburban)
    self.suburban = suburban
end

---Sets the speed and the kind of tracks of the given train, see `:setSpeed()` and `:setSuburban()`.
---@param timetable Timetable The timetable of the train.
function MapPathfinder:setTrain(timetable)
    self:setSpeed(timetable:getMaxSpeed())
    self:setSuburban(timetable:isRegional())
    self.timetableID = timetable.id
end

---Sets the dispatching mode for this MapPathfinder. This affects the possible paths and the displayed signal.
---@param mode PathMode The mode to be set.
function MapPathfinder:setMode(mode)
    self.mode = mode
end

---Sets whether this MapPathfinder is for an electric train. If so, it will not pathfind through non-electrified tiles.
---TODO: Not used yet. The electrification of the tiles is not checked, and whether a train uses the overhead line cannot be detected yet.
---@param electrified boolean The electrification mode to be set.
function MapPathfinder:setElectrified(electrified)
    self.electrified = electrified
end

---Sets whether this MapPathfinder is for a bidirectional train (loco only, EMU/DMU, push-pull...). If so, the direction change will be more permissible and less penalized.
---@param bidirectional boolean The bidirectionality mode to be set.
function MapPathfinder:setBidirectional(bidirectional)
    self.bidirectional = bidirectional
end

---Creates the initial possibility starting from this MapPathfinder's first tile.
---@private
function MapPathfinder:createInitialPossibility()
    assert(_Utils.tableIsEmpty(self.schematics), "Attempted to create initial possibilities for a non-empty pathfinder!")
    self:setEntry(self.start, self.startInboundExit, {cost = {base = 0, total = 0}, explored = false})
end

---Does a single step of the pathfinding procedure.
---Returns `true` if we've found the target schematic (this also sets the `targetInboundExit` field), `false` if there are no tiles left to explore, and `nil` if the pathfinder should keep going.
---@return boolean?
function MapPathfinder:findPathStep()
    -- Create the initial possibility if we don't have anything yet.
    if _Utils.tableIsEmpty(self.schematics) then
        self:createInitialPossibility()
    end
    -- Find the unexplored schematic with the lowest cost and explore it.
    -- TODO: Separate the queue?
    local schematic, exitIn = self:getNextUnexploredSchematic()
    if not schematic then
        return false
    end
    if schematic == self.target and self.targetExits then
        -- The train goes out of the scenery there, also if it starts on that schematic.
        local exitOut = self:pickTargetExit(schematic, exitIn)
        if exitOut then
            self.targetInboundExit = exitIn
            self.targetExitOut = exitOut
            return true
        end
    elseif schematic == self.target and exitIn and (not self.targetTile or schematic:doesPathExist({schematic.index:getExit(exitIn), self.targetTile}, self.mode)) then
        -- We've taken a winner!
        self.targetInboundExit = exitIn
        return true
    end
    self:exploreSchematic(schematic, exitIn)
end

---Finds the best path considering the constraints.
---Returns the path if it has been found, `nil` otherwise.
---Throws an error after 100,000 iterations, which means there's a very possible infinite loop.
---@return MapPath?
function MapPathfinder:findPath()
    local n = 0
    while true do
        local result = self:findPathStep()
        if result == false then
            _Log.write("Path not found!", Severity.FAIL)
            return
        elseif result == true then
            _Log.write("Path found!", Severity.SUCCESS)
            break
        end
        -- Infinite loop check
        n = n + 1
        assert(n < 100000, "MapPathfinder took too long!!!")
    end

    -- If we've got here, we've found the path !!
    local path = assert(self:getPath(self.target, self.targetInboundExit), "Could not trace the found path back to the starting schematic!")
    _Log.write("Path found:", Severity.SUCCESS)
    for i, node in ipairs(path) do
        _Log.write(string.format("  - %s%s%s", node.exitIn and ("[" .. node.exitIn .. "] => ") or "", node.schematic.shortcut, node.exitOut and (" => [" .. node.exitOut .. "]") or ""), Severity.SUCCESS)
    end
    return path
end

---Explores the specified entry and registers new entries if anything new is found.
---@param schematic Schematic The schematic to be explored.
---@param exitIn string? The schematic's inbound exit ID. `nil` means we are starting at that schematic.
function MapPathfinder:exploreSchematic(schematic, exitIn)
    local entry = self:getEntry(schematic, exitIn)
    if not entry then
        return
    end
    -- Get all directions we can go towards
    -- The exits are taken in the order of their IDs, so that of the ways with the same cost, the same one is kept each time.
    local exits = schematic.index:getExits()
    for i, exit in ipairs(_Utils.tableGetSortedKeys(exits)) do
        local tile = exits[exit]
        local nextTile = tile:getWarpDestination()
        local nextSchematic = nextTile and nextTile.schematic
        local nextExit = nextTile and nextTile.warpID -- Inbound exit on the next schematic
        -- TODO: Fetch the list of tiles to be traversed on that schematic. It can be more than just the exits.
        local passable, reverses = false, false
        if nextTile and nextSchematic and nextExit and isExitUsable(tile, schematic) and isExitUsable(nextTile, nextSchematic)
            and canLeaveOntoLine(tile, self.timetableID) then
            passable, reverses = self:canPassSchematic(schematic, exitIn, exit)
        end
        if passable and nextTile and nextSchematic and nextExit then -- TODO: Add `:canEnter...()` for checking whether we can go there at all or anything extra is needed
            -- For each neighbor schematic that exists, make a new entry to fill stuff into.
            local nextEntry = {
                cost = {base = entry.cost.base, total = nil},
                explored = false,
                prev = {schematic = schematic, exit = exitIn, exitOut = exit}
            }
            -- Add the time needed to go through this schematic. The exit leads to suburban tracks if either of its arrows says so.
            local time = self:getPassingTime(schematic, exitIn, exit)
            if (tile.warpSuburban or nextTile.warpSuburban) ~= self.suburban then
                time = time * OTHER_TRACKS_FACTOR
            end
            nextEntry.cost.base = nextEntry.cost.base + time
            -- Penalize for going in the opposite direction (W24)
            if tile.targetW24 then
                nextEntry.cost.base = nextEntry.cost.base + OPPOSITE_TRACK_COST
            end
            -- Penalize for changing the direction. Only the train starting here can do it: on the other schematics,
            -- the routing information covers going forward only.
            if reverses then
                nextEntry.cost.base = nextEntry.cost.base + (self.bidirectional and DIRECTION_CHANGE_COST or DIRECTION_CHANGE_COST_ONE_WAY)
            end
            -- Calculate the total cost.
            nextEntry.cost.total = nextEntry.cost.base
            -- Save this possibility unless a better one already exists.
            local rivalEntry = self:getEntry(nextSchematic, nextExit)
            if not rivalEntry or nextEntry.cost.total < rivalEntry.cost.total then
                self:setEntry(nextSchematic, nextExit, nextEntry)
            end
        end
    end
    -- This entry has been explored. That's it.
    entry.explored = true
end

---Returns the exit of the target schematic out of the scenery (see `:setTargetExits()`) the train can leave through, having entered
---that schematic through the given exit, or starting there: the one with the lowest cost of them (see `:getTargetExitCost()`), the first
---one given of equal ones. Returns `nil` if it can leave through none of them.
---@private
---@param schematic Schematic The target schematic.
---@param exitIn string? The exit the train enters it through, or `nil` if it starts there.
---@return string?
function MapPathfinder:pickTargetExit(schematic, exitIn)
    local best, bestCost = nil, math.huge
    for i, exitOut in ipairs(self.targetExits or {}) do
        local tile = schematic.index:getExit(exitOut)
        if tile and exitOut ~= exitIn and isExitUsable(tile, schematic) and self:canPassSchematic(schematic, exitIn, exitOut) then
            local cost = self:getTargetExitCost(schematic, exitIn, exitOut)
            if cost < bestCost then
                best, bestCost = exitOut, cost
            end
        end
    end
    return best
end

---Returns the cost of leaving the target schematic through the given exit out of the scenery, having entered it through the given one:
---the time the train needs to go through the schematic (see `:getPassingTime()`), longer on the tracks of the other kind, with the extra
---cost of going on the track of the opposite direction, as for the way to any other exit (see `:exploreSchematic()`).
---@private
---@param schematic Schematic The target schematic.
---@param exitIn string? The exit the train enters it through, or `nil` if it starts there.
---@param exitOut string The exit out of the scenery.
---@return number
function MapPathfinder:getTargetExitCost(schematic, exitIn, exitOut)
    local tile = assert(schematic.index:getExit(exitOut))
    local time = self:getPassingTime(schematic, exitIn, exitOut)
    if tile.warpSuburban ~= self.suburban then
        time = time * OTHER_TRACKS_FACTOR
    end
    if tile.targetW24 then
        time = time + OPPOSITE_TRACK_COST
    end
    return time
end

---Returns the next unexplored pair (schematic, its inbound exit) with the lowest cost, the one set first of equal ones.
---If there are no entries left to explore, returns `nil, nil`.
---@private
---@return Schematic?, string?
function MapPathfinder:getNextUnexploredSchematic()
    local lowestSchematic, lowestExit, lowestEntry = nil, nil, nil
    for schematic, entries in pairs(self.schematics) do
        for exit, entry in pairs(entries) do
            if not entry.explored and (not lowestEntry or isBefore(entry, lowestEntry)) then
                lowestSchematic, lowestExit, lowestEntry = schematic, exit ~= "" and exit or nil, entry
            end
        end
    end
    return lowestSchematic, lowestExit
end

---Returns how many seconds the train needs to go through the given schematic between the given exits: each section of the way
---(see `RoutingInfo.speeds`) is as long as `SchematicIndex.getSectionLength()` says, and the train goes it at the speed limit of the section,
---or at its own maximum speed if that is lower. A way without such sections, e.g. on a line without block signals, counts as one
---section without a limit, so that no schematic is passed for free. The schematic the train starts on is passed for free,
---as its way there is not known, and so is the schematic it goes to.
---@private
---@param schematic Schematic The schematic.
---@param exitIn string? The exit the train enters the schematic through, or `nil` if it starts there.
---@param exitOut string The exit it leaves the schematic through.
---@return number
function MapPathfinder:getPassingTime(schematic, exitIn, exitOut)
    if not exitIn then
        return 0
    end
    local speeds = schematic.index:assertGetRoutingInfo(exitIn, exitOut).speeds or {}
    local km = SchematicIndex.getSectionLength(schematic.length, #speeds)
    local hours = 0
    for i, speed in ipairs(speeds) do
        hours = hours + km / math.min(speed, self.speed)
    end
    if #speeds == 0 then
        hours = km / self.speed
    end
    return hours * 3600
end

---Returns whether this MapPathfinder can pass through the specified schematic,
---and whether the train has to change its direction there to do so.
---@private
---@param schematic Schematic The schematic to pathfind through.
---@param exitIn string? The inbound exit of the schematic.
---@param exitOut string The outbound exit of the schematic.
---@return boolean, boolean
function MapPathfinder:canPassSchematic(schematic, exitIn, exitOut)
    if not exitIn then
        -- The train is starting here. If we know where it stands, it must be able to get to that exit.
        if schematic == self.start and self.startTile then
            local tileOut = schematic.index:getExit(exitOut)
            if not tileOut then
                return false, false
            end
            if schematic:doesPathExist({self.startTile, tileOut}, self.mode, self.startHead, false) then
                return true, false
            end
            -- If the direction of the train is known, the semaphores behind it are tried only now, and using them is a direction change.
            if self.startAllowReverse and schematic:doesPathExist({self.startTile, tileOut}, self.mode, self.startHead, true) then
                return true, self.startHead ~= nil
            end
            return false, false
        end
        return true, false
    end
    local tileIn = schematic.index:getExit(exitIn)
    local tileOut = schematic.index:getExit(exitOut)
    if not tileIn or not tileOut then
        -- Both tiles should exist. If they don't, abort.
        return false, false
    end
    local info = schematic.index:assertGetRoutingInfo(exitIn, exitOut)
    if not info.traversable then
        -- There is no physical track between the two exits.
        return false, false
    end
    return true, false
end

---Returns the already calculated path from the following tile.
---Returns `nil` if the specified tile hasn't been explored and as such found a way to,
---or if the path cannot be traced back to the starting schematic (a broken or cyclic chain of entries).
---@param schematic Schematic The schematic to start from.
---@param exit string The schematic's inbound exit ID.
---@return MapPath?
function MapPathfinder:getPath(schematic, exit)
    local entry = self:getEntry(schematic, exit)
    if not entry then
        return
    end
    -- Work our way backwards.
    ---@type {entry: MapPathfinderEntry, schematic: Schematic, exitIn: string}[]
    local entries = {}
    ---@type table<MapPathfinderEntry, true>
    local visited = {}
    local curSchematic = schematic
    local curExit = exit
    while true do
        local curEntry = self:getEntry(curSchematic, curExit)
        if not curEntry then
            _Log.write(string.format("Path tracing failed: %s(%s) has not been reached by the map pathfinder!", curSchematic.shortcut, tostring(curExit)), Severity.ERROR)
            return
        end
        -- Never loop forever, even if the entry chain is broken.
        if visited[curEntry] then
            _Log.write(string.format("Path tracing failed: %s(%s) visited twice!", curSchematic.shortcut, tostring(curExit)), Severity.ERROR)
            return
        end
        visited[curEntry] = true
        table.insert(entries, 1, {entry = curEntry, schematic = curSchematic, exitIn = curExit})
        if not curEntry.prev then
            break
        end
        curSchematic, curExit = curEntry.prev.schematic, curEntry.prev.exit
    end
    ---@type MapPath
    local path = {}
    for i, curEntry in ipairs(entries) do
        table.insert(path, {schematic = curEntry.schematic, exitIn = curEntry.exitIn, exitOut = entries[i + 1] and entries[i + 1].entry.prev.exitOut})
    end
    -- A way out of the scenery leaves the target schematic through the exit picked, see `:pickTargetExit()`.
    if schematic == self.target and self.targetExitOut then
        path[#path].exitOut = self.targetExitOut
    end
    return path
end

---Prints internal state of this Map Pathfinder for debugging purposes.
function MapPathfinder:examine()
    _Log.write(string.format("State of MapPathfinder from %s to %s:", self.start.shortcut, self.target.shortcut))
    _Log.write("- Schematics:")
    -- In the order the entries have been set, so that the log is the same each time.
    local list = {}
    for schematic, entries in pairs(self.schematics) do
        for exitIn, entry in pairs(entries) do
            table.insert(list, {schematic = schematic, exitIn = exitIn, entry = entry})
        end
    end
    table.sort(list, function(a, b) return a.entry.order < b.entry.order end)
    for i, item in ipairs(list) do
        local entry = item.entry
        local prevText = entry.prev and string.format("%s(%s)", entry.prev.schematic.shortcut, entry.prev.exit) or "none"
        _Log.write(string.format("  - %s(%s) -> cost: %s, explored: %s, prev: %s", item.schematic.shortcut, item.exitIn, entry.cost.total, entry.explored, prevText))
    end
end

return MapPathfinder