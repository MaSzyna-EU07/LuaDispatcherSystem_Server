local Class = require("lua.core.class")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local TrackFollowerSwitchPolicy = require("lua.core.Pathfinder.TrackFollowerSwitchPolicy")
local Severity = require("lua.core.Utils.LogSeverity")
local Speed = require("lua.core.Enums.Speed")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")

---Represents an index of a station schematic. Indexes a schematic, registers objects
---and stores a map of object names to tiles for pathfinding convenience.
---@class SchematicIndex : Class
---@overload fun(schematic): SchematicIndex
local SchematicIndex = Class:derive("SchematicIndex")

---How long the line is on average for each semaphore on it, in kilometers, see `RoutingInfo.semaphores`.
SchematicIndex.KM_PER_SEMAPHORE = 1.3

---Returns how long each section of a way through a schematic is, in kilometers: the length of the line drawn on the schematic
---(`TileGrid.length`) shared by the sections of the way, or `KM_PER_SEMAPHORE` if the schematic has no length.
---A way without sections counts as one.
---@param length number? The length of the schematic, in kilometers.
---@param sections integer The number of sections of the way, see `RoutingInfo.speeds`.
---@return number
function SchematicIndex.getSectionLength(length, sections)
    if length then
        return length / math.max(sections, 1)
    end
    return SchematicIndex.KM_PER_SEMAPHORE
end

---Creates a new Schematic Index.
---@param schematic Schematic The station schematic this Index is of.
function SchematicIndex:new(schematic)
    self.schematic = schematic
    ---The parking track flag and its carrier come from any tile of the track (see `Tile.parkingTrack`).
    ---@alias TrackIndexData {trainTarget: Tile?, shuntTarget: Tile?, semaphores: Semaphore[], stationID: string?, tiles: Tile[], length: number?, parking: boolean?, carrier: string?}
    ---@type table<string, TrackIndexData>
    self.tracks = {}
    ---@type table<string, Tile>
    self.switches = {}
    ---@type table<string, Tile>
    self.semaphores = {}
    ---@type table<string, Tile>
    self.exits = {}
    ---The ends of the scenery without an ID, which are not indexed, so that they are reported (see `:checkExits()`). The other exit points
    ---without one are not, as they may only take the user to another schematic when clicked.
    ---@type Tile[]
    self.endsWithoutID = {}
    ---@alias BlockadeIndexData {tracks: Track[], semaphores: Semaphore[], semaphoresN: Semaphore[]}
    ---@type table<string, BlockadeIndexData>
    self.blockades = {}
    ---@alias StationIndexData {tracks: table<string, Tile>, platforms: table<string, string>}
    ---@type table<string, StationIndexData>
    self.stations = {}
    ---@alias NeighborSchematicIndexData {exits: string[]}
    ---@type table<string, NeighborSchematicIndexData>
    self.neighborSchematics = {}
    ---@type table<string, string>
    self.exitsToEntranceSemaphores = {} -- Maps exits to the first CONTROLLED semaphore on the way that is not behind a switch.
    ---The number of counted semaphores between each exit and its entrance semaphore, see `RoutingInfo.semaphores`.
    ---@type table<string, integer>
    self.semaphoresBeforeEntrance = {}
    ---`semaphores` is the number of semaphores met on the way between the two exits, if it is traversable.
    ---Only the semaphores facing the direction of travel count, without mirrors and shunting signals.
    ---It measures the length of the way: on average, a semaphore stands every `KM_PER_SEMAPHORE` kilometers.
    ---`speeds` has the speed limit of each section of the way, which starts at one of those semaphores and ends at the next one,
    ---so it has as many items as `semaphores`: the lowest speed on the tiles of the section, e.g. 40 km/h on a switch taken
    ---to the side, as the signal of the semaphore limits the speed up to the next one. The sections up to the entrance semaphore
    ---have no limit (`math.huge`), as the way is found from that semaphore on.
    ---`km` is the length of the way in kilometers: the length of the schematic if it is given (`TileGrid.length`),
    ---otherwise `KM_PER_SEMAPHORE` for each of those semaphores, and for one if there is none, as `getSectionLength()` counts the way.
    ---`tracks` lists the IDs of the tracks of that way, which is the best direct one between the two exits.
    ---@alias RoutingInfo {traversable: boolean, semaphores: integer?, speeds: number[]?, km: number?, tracks: table<string, true>?}
    ---@type table<string, table<string, RoutingInfo>>
    self.routingInfo = {}
    ---The places where one track meets another, used to tell the direction of trains moving between them.
    ---Example index: `self.boundaries.sta1_iz1.sta1_iz2`.
    ---@alias TrackBoundary {tile: Tile, dir: integer} `tile` is the first tile of the second track, entered by moving in the direction `dir`.
    ---@type table<string, table<string, TrackBoundary>>
    self.boundaries = {}
    ---Whether this schematic has any semaphore a route can be set from. If not (e.g. on lines), there is nothing to dispatch here.
    self.hasControllableSemaphores = false
end

---Registers a switch into this index and also attempts to add it to the device list.
---@private
---@param id string The switch ID.
---@param tile Tile The tile associated with this switch.
function SchematicIndex:registerSwitch(id, tile)
    self.switches[id] = tile
    if not _Obj:getSwitch(id) then
        _Obj:addSwitch(id)
    end
end

---Returns the data of the given track in this index, adding it if it is not there yet.
---@private
---@param trackID string The track ID.
---@return TrackIndexData
function SchematicIndex:getTrackData(trackID)
    local trackData = self.tracks[trackID] or {semaphores = {}, tiles = {}}
    self.tracks[trackID] = trackData
    return trackData
end

---Indexes the schematic and registers any found objects, if the simulator still accepts that.
function SchematicIndex:generateIndex()
    self.schematic:forEachTile(function(tile)
        self:indexTrack(tile)
        self:indexSwitch(tile)
        self:indexSemaphore(tile)
        self:indexExit(tile)
        self:indexStation(tile)
    end)
    self:generateBoundaries()
    self:checkExits()
    -- Also, generate routing information.
    self:scanEntranceSemaphores()
    self:generateRoutingInfo()
end

---Adds the given tile to the data of its track, if it has one, and registers the track.
---@private
---@param tile Tile The tile.
function SchematicIndex:indexTrack(tile)
    if not tile.trackID then
        return
    end
    local trackData = self:getTrackData(tile.trackID)
    table.insert(trackData.tiles, tile)
    -- The usable length given in the editor, on any tile of the track.
    trackData.length = trackData.length or tile.trackLength
    trackData.trainTarget = tile.trainTarget and tile or trackData.trainTarget
    trackData.shuntTarget = tile.shuntTarget and tile or trackData.shuntTarget
    trackData.parking = tile.parkingTrack or trackData.parking
    trackData.carrier = tile.parkingCarrier or trackData.carrier
    trackData.stationID = tile.stationName or trackData.stationID
    if not _Obj:getTrack(tile.trackID) then
        _Obj:addTrack(tile.trackID)
    end
end

---Registers the switch of the given tile, if it has one. A double switch consists of the `ab` and `cd` switches.
---@private
---@param tile Tile The tile.
function SchematicIndex:indexSwitch(tile)
    if not tile.switchID then
        return
    end
    if tile:isDoubleSwitch() then
        self:registerSwitch(tile.switchID .. "ab", tile)
        self:registerSwitch(tile.switchID .. "cd", tile)
    else
        self:registerSwitch(tile.switchID, tile)
    end
end

---Registers the semaphore of the given tile, if it has one, and adds it to the track behind it.
---A mirror of a semaphore (e.g. a station entrance semaphore shown on a line) is not registered:
---no route can be set from it, and the semaphore itself belongs to the schematic with its real tile.
---@private
---@param tile Tile The tile.
function SchematicIndex:indexSemaphore(tile)
    if not (tile.semaphoreID and tile:isSemaphore() and not tile.semaphoreFake) then
        return
    end
    self.hasControllableSemaphores = self.hasControllableSemaphores or tile:isSemaphoreControllable()
    self.semaphores[tile.semaphoreID] = tile
    local data = {
        shape = tile.semaphoreShape,
        type = tile.semaphoreType,
        next = tile.semaphoreNext,
        fourPhase = tile.semaphoreFourPhase,
        shortSpeed = tile.semaphoreShortSpeed,
        repeaters = tile.semaphoreRepeaters,
    }
    local semaphore = _Obj:getSemaphore(tile.semaphoreID)
    if semaphore then
        semaphore:setData(data)
    else
        semaphore = _Obj:addSemaphore(tile.semaphoreID, data)
    end
    -- Check if the tile behind exists and assign the semaphore to its track.
    local prevTrackID = tile:getSemaphorePrevTrackID()
    if prevTrackID then
        table.insert(self:getTrackData(prevTrackID).semaphores, semaphore)
    end
end

---Registers the exit of the given tile, if it is one, and the schematic it leads to.
---@private
---@param tile Tile The tile.
function SchematicIndex:indexExit(tile)
    if not tile:isExitPoint() then
        return
    end
    if not tile.warpID then
        if tile:isSceneryEnd() then
            table.insert(self.endsWithoutID, tile)
        end
        return
    end
    self.exits[tile.warpID] = tile
    if tile.warp then
        ---@type NeighborSchematicIndexData
        local neighborSchematicData = self.neighborSchematics[tile.warp] or {exits = {}}
        table.insert(neighborSchematicData.exits, tile.warpID)
        self.neighborSchematics[tile.warp] = neighborSchematicData
    end
end

---Registers the station of the given tile, if it has one, and the station track and platform the tile is.
---@private
---@param tile Tile The tile.
function SchematicIndex:indexStation(tile)
    if not tile.stationName then
        return
    end
    ---@type StationIndexData
    local stationData = self.stations[tile.stationName] or {tracks = {}, platforms = {}}
    if tile.stationTrack and not tile.trackID then
        -- No route can be set to a tile without a track, so the track is left out and another one is picked for the trains.
        _Log.write(string.format("Track %s of station %s at %s has no track ID, trains will not be dispatched through it", tile.stationTrack, tile.stationName, tile:getLocation()), Severity.ERROR)
    elseif tile.stationTrack then
        stationData.tracks[tile.stationTrack] = tile
        if tile.stationPlatform then
            stationData.platforms[tile.stationTrack] = tile.stationPlatform
        end
    end
    self.stations[tile.stationName] = stationData
end

---Reports the exits whose arrow does not continue the track they are on, as the trains coming through them are not seen and cannot be followed
---across them, and a schematic without semaphores to set routes from, whose dispatcher is inactive, and otherwise the exits without a track,
---as trains are dispatched from and to the tracks of the exits.
---@private
function SchematicIndex:checkExits()
    table.sort(self.endsWithoutID, function(a, b) return a.y < b.y or (a.y == b.y and a.x < b.x) end)
    for i, tile in ipairs(self.endsWithoutID) do
        _Log.write(string.format("End of the scenery at %s has no ID: it is not used, so no train leaves the scenery through it", tile:getLocation()), Severity.ERROR)
    end
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        local tile = self.exits[exitID]
        if not tile:getWarpExitDirection() then
            _Log.write(string.format("Exit %s at %s does not continue the track it is on (e.g. a horizontal arrow at the end of a vertical track): the trains coming through it are not seen, and are not followed across it", exitID, tile:getLocation()), Severity.ERROR)
        end
        if tile:isSceneryEnd() then
            if tile.warp then
                _Log.write(string.format("Exit %s at %s is an end of the scenery, but it is linked to schematic %s too: the link is not used", exitID, tile:getLocation(), tile.warp), Severity.ERROR)
            end
            if not tile.sceneryEndOut and not tile.sceneryEndIn then
                _Log.write(string.format("End of the scenery %s at %s lets no train out nor in", exitID, tile:getLocation()), Severity.ERROR)
            elseif tile.sceneryEndOut and not tile.sceneryEndStations then
                _Log.write(string.format("End of the scenery %s at %s has no stations behind it: no train leaves through it", exitID, tile:getLocation()), Severity.ERROR)
            end
        elseif not tile.warp then
            _Log.write(string.format("Exit %s at %s leads to no schematic: link it to an exit of another schematic, or mark it as an end of the scenery", exitID, tile:getLocation()), Severity.ERROR)
        end
    end
    if not self.hasControllableSemaphores then
        _Log.write(string.format("Schematic %s has no semaphores to set routes from, its dispatcher is inactive", self.schematic.shortcut), Severity.INFO)
        return
    end
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        local tile = self.exits[exitID]
        if not tile.trackID then
            _Log.write(string.format("Exit %s at %s has no track ID, trains will not be dispatched through it, and their ways do not lead through it", exitID, tile:getLocation()), Severity.ERROR)
        end
    end
end

---Scans for an entrance semaphore for all exits in this index.
function SchematicIndex:scanEntranceSemaphores()
    _Log.write("Scanning entrance semaphores...", Severity.DEBUG)
    for i, exitIn in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        local tileIn = assert(self.exits[exitIn], "Could not find tile for exit " .. tostring(exitIn))
        local exitDir = tileIn:getWarpExitDirection()
        if exitDir then
            _Log.write(string.format("Starting from tile %s", tileIn:getLocation()), Severity.DEBUG)
            local follower = TrackFollower(tileIn, exitDir)
            follower:setSwitchPolicy(TrackFollowerSwitchPolicy.STOP)
            follower:setSwitchForceStop(true)
            -- The semaphores passed on the way to the entrance semaphore count to the length of the ways from this exit.
            local before = 0
            follower:stepUntil(function(tile)
                -- Mirrors of semaphores are not entrance semaphores, as no route can be set from them.
                local entrance = tile:isSemaphore() and tile:getSemaphoreDirection() == follower.direction and tile:isSemaphoreControllable() and not tile.semaphoreFake
                if not entrance and SchematicIndex.isCountedSemaphore(tile, follower.direction) then
                    before = before + 1
                end
                return entrance
            end)
            if follower.tile.schematic == self.schematic then
                -- Entrance semaphores on other schematics are not interesting us.
                _Log.write(string.format("Found entrance semaphore %s at %s", follower.tile.semaphoreID, follower.tile:getLocation()), Severity.DEBUG)
                self.exitsToEntranceSemaphores[exitIn] = follower.tile.semaphoreID
                self.semaphoresBeforeEntrance[exitIn] = before
            end
        end
    end
end

---Checks paths from all exits to all exits (including themselves) and saves details about each pass for use by dispatchers.
function SchematicIndex:generateRoutingInfo()
    _Log.write("Generating routing information...", Severity.DEBUG)
    for i, exitIn in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        self.routingInfo[exitIn] = {}
        for j, exitOut in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
            local routingInfoData = {traversable = false}
            _Log.write(string.format("Getting route info from %s to %s", exitIn, exitOut), Severity.DEBUG)
            local tileIn = self.exits[exitIn]
            local tileOut = self.exits[exitOut]
            _Log.write(string.format("Tiles: %s -> %s, %s -> %s", exitIn, tileIn:getLocation(), exitOut, tileOut:getLocation()), Severity.DEBUG)
            -- The path starts at the entrance semaphore, after the semaphores before it.
            -- If there is no entrance semaphore, check if there is a direct path between two exits.
            local start, before = nil, 0
            local entrySemaphore = self.exitsToEntranceSemaphores[exitIn]
            if entrySemaphore then
                start, before = self:assertGetSemaphore(entrySemaphore), self.semaphoresBeforeEntrance[exitIn]
            elseif tileIn ~= tileOut and tileIn:getWarpExitDirection() then
                start = tileIn
            end
            if start then
                local pathfinder = Pathfinder(start, tileOut)
                -- This is important when reloading the schematic with occupied tracks.
                pathfinder:setIgnoreOccupied(true)
                local path = pathfinder:findPath()
                routingInfoData.traversable = path ~= nil
                routingInfoData.semaphores = path and before + self:countPathSemaphores(path)
                if path then
                    local speeds = {}
                    for k = 1, before do
                        speeds[k] = math.huge
                    end
                    routingInfoData.speeds = _Utils.tableAdd(speeds, self:getPathSectionSpeeds(path))
                    -- As long as the sections are taken to be when the time to pass the way is found (see `MapPathfinder:getPassingTime()`).
                    local sections = routingInfoData.semaphores
                    routingInfoData.km = SchematicIndex.getSectionLength(self.schematic.length, sections) * math.max(sections, 1)
                end
                routingInfoData.tracks = path and self:getPathTracks(path)
            end
            self.routingInfo[exitIn][exitOut] = routingInfoData
        end
    end
end

---Returns whether the given tile has a semaphore which counts when measuring a way: one facing the direction of travel,
---which is neither a mirror nor a shunting signal. See `RoutingInfo.semaphores`.
---@param tile Tile The tile.
---@param dir integer? The direction of travel on that tile.
---@return boolean
function SchematicIndex.isCountedSemaphore(tile, dir)
    return dir ~= nil and tile:isSemaphore() and not tile.semaphoreFake and tile.semaphoreType ~= SemaphoreType.TM and tile:getSemaphoreDirection() == dir
end

---Returns the number of semaphores met on the given path, see `RoutingInfo.semaphores`.
---@private
---@param path Path The path found by a Pathfinder.
---@return integer
function SchematicIndex:countPathSemaphores(path)
    local count = 0
    for i, node in ipairs(path) do
        if SchematicIndex.isCountedSemaphore(node.tile, node.dir2) then
            count = count + 1
        end
    end
    return count
end

---Returns the speed limit of each section of the given path, which starts at a semaphore counted by `:countPathSemaphores()`,
---see `RoutingInfo.speeds`. The tiles before the first such semaphore are in no section.
---@private
---@param path Path The path found by a Pathfinder.
---@return number[]
function SchematicIndex:getPathSectionSpeeds(path)
    local speeds = {}
    for i, node in ipairs(path) do
        if SchematicIndex.isCountedSemaphore(node.tile, node.dir2) then
            table.insert(speeds, math.huge)
        end
        if #speeds > 0 then
            speeds[#speeds] = math.min(speeds[#speeds], node.tile:getSpeedForDirections(node.dir1, node.dir2) or math.huge)
        end
    end
    return speeds
end

---Returns the IDs of the tracks on the given path.
---@private
---@param path Path The path found by a Pathfinder.
---@return table<string, true>
function SchematicIndex:getPathTracks(path)
    local tracks = {}
    for i, node in ipairs(path) do
        if node.tile.trackID then
            tracks[node.tile.trackID] = true
        end
    end
    return tracks
end

---Returns the IDs of the tracks on the best direct ways between any two different exits of this schematic, see `RoutingInfo.tracks`.
---These are the tracks the trains going through the schematic use, e.g. the through tracks of a station in both directions.
---@return table<string, true>
function SchematicIndex:getThroughTracks()
    local tracks = {}
    for exitIn, infos in pairs(self.routingInfo) do
        for exitOut, info in pairs(infos) do
            if exitIn ~= exitOut and info.tracks then
                for trackID, _ in pairs(info.tracks) do
                    tracks[trackID] = true
                end
            end
        end
    end
    return tracks
end

---Returns how long each section is, in kilometers, on the ways leaving this schematic through the given exit: the length of the schematic
---shared by the sections of the longest of those ways, or `KM_PER_SEMAPHORE` if the schematic has no length (see `getSectionLength()`).
---It measures the part of a way from a train on this schematic, counted by `:countSemaphoresToExit()`.
---@param exitOut string The exit.
---@return number
function SchematicIndex:getExitSectionLength(exitOut)
    local sections = 0
    for exitIn, infos in pairs(self.routingInfo) do
        local info = infos[exitOut]
        if exitIn ~= exitOut and info and info.semaphores then
            sections = math.max(sections, info.semaphores)
        end
    end
    return SchematicIndex.getSectionLength(self.schematic.length, sections)
end

---Counts the semaphores a train meets from the given tile to the exit of this schematic the track leads to, with the switches as they are now.
---Only the semaphores which count when measuring a way are counted, see `RoutingInfo.semaphores`.
---The semaphore on the given tile is not counted, as a train whose front has entered that tile has passed it (see `TrainHead`).
---Returns the number of semaphores and the ID of the exit, or `nil` if the track does not lead to an exit of this schematic (e.g. to a buffer).
---@param tile Tile The tile to start from, on this schematic.
---@param dir integer The direction of travel on that tile.
---@return integer?, string?
function SchematicIndex:countSemaphoresToExit(tile, dir)
    local follower = TrackFollower(tile, dir)
    local count = 0
    for i = 1, 10000 do
        local current = follower:getTile()
        if current.schematic ~= self.schematic then
            return nil
        end
        if current:isExitPoint() and current.warpID and current:getWarpExitDirection() ~= follower.direction then
            -- Heading out of the schematic through this exit.
            return count, current.warpID
        end
        if not follower:step() then
            return nil
        end
        if SchematicIndex.isCountedSemaphore(follower:getTile(), follower.direction) then
            count = count + 1
        end
    end
end

---Goes through all indexed uncontrollable semaphores, and if they have no next default semaphore/speed in their data,
---attempts to fill this in with the semaphore physically behind.
---The scan can go through other schematics, so the semaphores filled in before are scanned again, e.g. after another schematic has been reloaded.
---
---This works only if the given semaphore is guaranteed to have the same next semaphore, no matter the route.
---If there's a diverging route between the two semaphores, the next semaphore is ambiguous and the next default semaphore field will stay empty.
---
---Typically, this only affects blockade semaphores.
---The reason why we're not doing this in the blockade itself is that the station entrance semaphores are not considered part of the blockade.
function SchematicIndex:generateSemaphoreNextDefaults()
    _Log.write("Generating next semaphore defaults...", Severity.DEBUG)
    -- In the order of the IDs, so that the log is the same each time.
    for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.semaphores)) do
        local tile = self.semaphores[semaphoreID]
        local semaphore = _Obj:assertGetSemaphore(semaphoreID)
        if not tile:isSemaphoreControllable() and semaphore.nextFromData == nil then
            _Log.write(string.format("Looking for an automatically assigned next semaphore for semaphore `%s`", semaphoreID), Severity.INFO)
            -- Scan for the next semaphore. The switches are passed in their "+" (normal) position: on lines, these are the switches
            -- of sidings within the block sections, locked in the position leading along the line.
            local follower = TrackFollower(tile, assert(tile:getSemaphoreDirection()))
            follower:setSwitchPolicy(TrackFollowerSwitchPolicy.PLUS)
            follower:stepUntil(function(stepTile) return stepTile:isSemaphore() and stepTile:getSemaphoreDirection() == follower.direction end)
            local found = follower:getTile()
            if found ~= tile and found.semaphoreID and found:isSemaphore() and found:getSemaphoreDirection() == follower.direction then
                _Log.write(string.format("Found next semaphore for `%s` -> `%s`", semaphoreID, found.semaphoreID), Severity.INFO)
                semaphore:setNextDefault(found.semaphoreID)
            elseif found:isBuffer() then
                _Log.write(string.format("Semaphore `%s` leads to a buffer at %s, its next speed is stop", semaphoreID, found:getLocation()), Severity.INFO)
                semaphore:setNextDefault(Speed.STOP)
            else
                -- The next semaphore is not known, so the safe assumption is that it displays a stop signal.
                _Log.write(string.format("No next semaphore found for `%s`: the scan stopped at %s. It will assume the next one displays a stop signal. Set its next semaphore in the editor if needed.", semaphoreID, found:getLocation()), Severity.ERROR)
                semaphore:setNextDefault(Speed.STOP)
            end
        end
    end
end

---Generates blockades which start on this schematic.
function SchematicIndex:generateBlockades()
    _Log.write("Generating blockades...", Severity.DEBUG)
    self.schematic:forEachTile(function(tile)
        if tile.blockadeID and tile:isBlockadeGenerator() then
            _Log.write(string.format("Blockade start found: %s (%s)", tile.blockadeID, self.schematic.name), Severity.INFO)
            local blockadeData = self:scanBlockade(tile)
            local problem = SchematicIndex.getBlockadeProblem(blockadeData)
            if problem then
                _Log.write(string.format("Blockade `%s` invalid: %s", tile.blockadeID, problem), Severity.FAIL)
            else
                self:createBlockade(tile.blockadeID, blockadeData)
            end
        end
    end)
end

---Goes along the track from the given blockade generator up to the first controlled semaphore,
---and returns the tracks and the semaphores of both directions on the way.
---@private
---@param tile Tile The blockade generator.
---@return BlockadeIndexData
function SchematicIndex:scanBlockade(tile)
    ---@type BlockadeIndexData
    local blockadeData = {tracks = {}, semaphores = {}, semaphoresN = {}}
    local follower = TrackFollower(tile, assert(tile:getBlockadeDirection()))
    local n = 0
    while not (follower.tile:isSemaphore() and follower.tile:isSemaphoreControllable()) do
        local scanTile = follower.tile
        _Log.write(string.format("Traversing: %s", scanTile:getLocation()), Severity.INFO)
        if scanTile.trackID then
            table.insert(blockadeData.tracks, _Obj:assertGetTrack(scanTile.trackID))
        end
        if scanTile.semaphoreID then
            if scanTile:getSemaphoreDirection() == follower.direction then
                table.insert(blockadeData.semaphores, _Obj:assertGetSemaphore(scanTile.semaphoreID))
            else
                table.insert(blockadeData.semaphoresN, _Obj:assertGetSemaphore(scanTile.semaphoreID))
            end
        end
        if not follower:step() then
            break
        end
        n = n + 1
        assert(n < 10000, "Infinite loop")
    end
    _Utils.tableRemoveDuplicatesInplace(blockadeData.tracks)
    _Utils.tableRemoveDuplicatesInplace(blockadeData.semaphores)
    _Utils.tableRemoveDuplicatesInplace(blockadeData.semaphoresN)
    return blockadeData
end

---Returns why a blockade with the given tracks and semaphores cannot be created, or `nil` if it can.
---Each block section is a track, and there is a block semaphore between each two of them, in one or both directions.
---@param blockadeData BlockadeIndexData The tracks and the semaphores found by `:scanBlockade()`.
---@return string?
function SchematicIndex.getBlockadeProblem(blockadeData)
    if #blockadeData.tracks == 0 then
        return "No tracks found!"
    elseif #blockadeData.semaphores ~= #blockadeData.tracks - 1 then
        return string.format("Number of semaphores (%s) does not match number of tracks (%s) minus 1!", #blockadeData.semaphores, #blockadeData.tracks)
    elseif #blockadeData.semaphoresN > 0 and #blockadeData.semaphoresN ~= #blockadeData.tracks - 1 then
        return string.format("Number of semaphores-N (%s) does neither equal 0 nor match number of tracks (%s) minus 1!", #blockadeData.semaphoresN, #blockadeData.tracks)
    end
end

---Creates the blockade with the given ID from the given tracks and semaphores, and adds it to this index.
---@private
---@param id string The blockade ID.
---@param blockadeData BlockadeIndexData The tracks and the semaphores found by `:scanBlockade()`.
function SchematicIndex:createBlockade(id, blockadeData)
    self.blockades[id] = blockadeData
    ---@type BlockadeData
    local finalBlockadeData = {type = "sbl", bidirectional = #blockadeData.semaphoresN > 0, blocks = {}}
    for i, track in ipairs(blockadeData.tracks) do
        table.insert(finalBlockadeData.blocks, {track = track, semaphore = blockadeData.semaphores[i - 1], semaphoreN = blockadeData.semaphoresN[i]})
    end
    _Obj:addBlockade(id, finalBlockadeData)
    _Obj:getBlockade(id):init()
end

---Finds the places where two different tracks meet: neighboring tiles connected by a track, with different track IDs.
---Tracks connected through tiles without a track ID are not registered.
---Tracks meeting at the exits to other schematics are found by `:getBoundary()` when asked, as the other schematic may not be loaded yet.
---If two tracks meet in more than one place, only the first one found is kept.
---@private
function SchematicIndex:generateBoundaries()
    self.schematic:forEachTile(function(tile)
        if not tile.trackID then
            return
        end
        for dir = 1, 8 do
            local neighbor = tile:hasTrackInDirection(dir) and tile:getNeighbor(dir)
            if neighbor and neighbor.trackID and neighbor.trackID ~= tile.trackID and neighbor:hasTrackInDirection(_Dir.invertDir(dir)) then
                local boundaries = self.boundaries[tile.trackID] or {}
                boundaries[neighbor.trackID] = boundaries[neighbor.trackID] or {tile = neighbor, dir = dir}
                self.boundaries[tile.trackID] = boundaries
            end
        end
    end)
end

---Returns the place where a train moving from the first track enters the second one, or `nil` if these tracks do not meet.
---The first track must be on this schematic. The second one may be on another schematic, behind an exit of this one.
---@param track1 string The track the train is leaving.
---@param track2 string The track the train is entering.
---@return TrackBoundary?
function SchematicIndex:getBoundary(track1, track2)
    local boundary = self.boundaries[track1] and self.boundaries[track1][track2]
    if boundary then
        return boundary
    end
    -- Look for exit boundaries at runtime.
    for i, exitID in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        local tile = self.exits[exitID]
        local destination = tile.trackID == track1 and tile.warp and tile.warpTargetID and tile:getWarpDestination()
        if destination and destination.trackID == track2 then
            -- The exit direction of the destination tile leads into its schematic.
            local dir = destination:getWarpExitDirection()
            return dir and {tile = destination, dir = dir}
        end
    end
end

---Returns data about the given track. If the track does not exist in the index, returns `nil`.
---@param name string The track name.
---@return TrackIndexData?
function SchematicIndex:getTrack(name)
    return self.tracks[name]
end

---Returns how far apart two tracks are drawn on this schematic: the shortest distance between their tiles, in tiles.
---Returns `math.huge` if any of them has no tiles on this schematic.
---@param track1 string The first track ID.
---@param track2 string The second track ID.
---@return number
function SchematicIndex:getTrackDistance(track1, track2)
    local tiles1 = self.tracks[track1] and self.tracks[track1].tiles or {}
    local tiles2 = self.tracks[track2] and self.tracks[track2].tiles or {}
    local distance = math.huge
    for i, tile1 in ipairs(tiles1) do
        for j, tile2 in ipairs(tiles2) do
            distance = math.min(distance, math.sqrt((tile1.x - tile2.x) ^ 2 + (tile1.y - tile2.y) ^ 2))
        end
    end
    return distance
end

---Returns the tile on which the provided switch is on. If the switch doesn't exist in the index, returns `nil`.
---@param name string The switch name.
---@return Tile?
function SchematicIndex:getSwitch(name)
    return self.switches[name]
end

---Returns the tile on which the provided semaphore is on. If the semaphore doesn't exist in the index, returns `nil`.
---@param name string The semaphore name.
---@return Tile?
function SchematicIndex:getSemaphore(name)
    return self.semaphores[name]
end

---Returns the tile on which the provided semaphore is on. If the semaphore doesn't exist in the index, throws an error.
---@param name string The semaphore name.
---@return Tile
function SchematicIndex:assertGetSemaphore(name)
    local semaphore = assert(self.semaphores[name], "Could not find tile for semaphore " .. tostring(name))
    return semaphore
end

---Returns the tile on which the provided exit is on. If the exit doesn't exist in the index, returns `nil`.
---@param name string The exit name.
---@return Tile?
function SchematicIndex:getExit(name)
    return self.exits[name]
end

---Returns the tile on which the provided exit is on. If the exit doesn't exist in the index, throws an error.
---@param name string The exit name.
---@return Tile
function SchematicIndex:assertGetExit(name)
    local exit = assert(self.exits[name], "Could not find tile for exit " .. tostring(name))
    return exit
end

---Returns the list of exits on this schematic - the exit name is the key, and the tile it corresponds to is the value.
---@return table<string, Tile>
function SchematicIndex:getExits()
    return self.exits
end

---Returns routing information for this schematic between two exits.
---If one or both of these exits do not exist, returns `nil`.
---@param exitIn string The inbound exit to check its route from.
---@param exitOut string The outbound exit to check its route towards.
---@return RoutingInfo?
function SchematicIndex:getRoutingInfo(exitIn, exitOut)
    return self.routingInfo[exitIn] and self.routingInfo[exitIn][exitOut]
end

---Returns routing information for this schematic between two exits.
---If one or both of these exits do not exist, throws an error.
---@param exitIn string The inbound exit to check its route from.
---@param exitOut string The outbound exit to check its route towards.
---@return RoutingInfo
function SchematicIndex:assertGetRoutingInfo(exitIn, exitOut)
	local routingInfo = assert(self:getRoutingInfo(exitIn, exitOut), string.format("Attempted to get routing info for an invalid pair of exits: %s -> %s", tostring(exitIn), tostring(exitOut)))
    return routingInfo
end

---Returns the tile location or `"none"` when the tile doesn't exist.
---@private
---@param tile Tile? The tile to return the location of.
---@return string
function SchematicIndex:getTileLocation(tile)
    return tile and tile:getLocation() or "none"
end

---Prints the index contents to the log.
function SchematicIndex:print()
    _Log.write(string.format("Schematic index for station %s:", self.schematic.name), Severity.INFO)
    _Log.write("- Tracks:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.tracks)) do
        local data = self.tracks[id]
        local trainLocation = self:getTileLocation(data.trainTarget)
        local shuntLocation = self:getTileLocation(data.shuntTarget)
        local semaphoreList = _StrSemaphoreList(data.semaphores)
        local stationID = data.stationID
        _Log.write(string.format("  - %s: P -> %s, M -> %s, semaphores: %s, station: %s", id, trainLocation, shuntLocation, semaphoreList, stationID), Severity.INFO)
    end
    _Log.write("- Switches:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.switches)) do
        _Log.write(string.format("  - %s: %s", id, self:getTileLocation(self.switches[id])), Severity.INFO)
    end
    _Log.write("- Semaphores:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.semaphores)) do
        _Log.write(string.format("  - %s: %s", id, self:getTileLocation(self.semaphores[id])), Severity.INFO)
    end
    _Log.write("- Exits:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.exits)) do
        _Log.write(string.format("  - %s: %s", id, self:getTileLocation(self.exits[id])), Severity.INFO)
    end
    _Log.write("- Blockades:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.blockades)) do
        local data = self.blockades[id]
        _Log.write(string.format("  - %s:", id), Severity.INFO)
        _Log.write(string.format("    - tracks: %s", _StrTrackList(data.tracks)), Severity.INFO)
        _Log.write(string.format("    - semaphores: %s", _StrSemaphoreList(data.semaphores)), Severity.INFO)
        _Log.write(string.format("    - semaphores-N: %s", _StrSemaphoreList(data.semaphoresN)), Severity.INFO)
    end
    _Log.write("- Stations:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.stations)) do
        local data = self.stations[id]
        _Log.write(string.format("  - %s:", id), Severity.INFO)
        _Log.write(string.format("    - tracks:"), Severity.DEBUG)
        for j, track in ipairs(_Utils.tableGetSortedKeys(data.tracks)) do
            _Log.write(string.format("      - %s: %s", track, self:getTileLocation(data.tracks[track])), Severity.DEBUG)
        end
        _Log.write(string.format("    - platforms:"), Severity.DEBUG)
        for j, track in ipairs(_Utils.tableGetSortedKeys(data.platforms)) do
            _Log.write(string.format("      - %s: %s", track, data.platforms[track]), Severity.DEBUG)
        end
    end
    _Log.write("- Neighbor schematics:", Severity.INFO)
    for i, id in ipairs(_Utils.tableGetSortedKeys(self.neighborSchematics)) do
        _Log.write(string.format("  - %s: %s", id, table.concat(self.neighborSchematics[id].exits, ", ")), Severity.INFO)
    end
    _Log.write("- Entrance semaphores:", Severity.INFO)
    for i, exit in ipairs(_Utils.tableGetSortedKeys(self.exitsToEntranceSemaphores)) do
        _Log.write(string.format("  - %s: %s", exit, self.exitsToEntranceSemaphores[exit]), Severity.DEBUG)
    end
    _Log.write("- Routing information:", Severity.INFO)
    for i, exitIn in ipairs(_Utils.tableGetSortedKeys(self.routingInfo)) do
        for j, exitOut in ipairs(_Utils.tableGetSortedKeys(self.routingInfo[exitIn])) do
            local data = self.routingInfo[exitIn][exitOut]
            _Log.write(string.format("  - %s->%s: %s", exitIn, exitOut, data.traversable and string.format("traversable, %s semaphores", data.semaphores) or "non-traversable"), Severity.INFO)
        end
    end
end

return SchematicIndex