local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

---Represents an index of the entire map. Indexes relations between schematics.
---Indexing is done once per reload and allows various elements to directly fetch data about certain states
---without having to recalculate it each time.
---@class MapIndex : Class
---@overload fun(): MapIndex
local MapIndex = Class:derive("MapIndex")

---Creates a new, empty Map Index. Call `:generate()` to fill it.
function MapIndex:new()
    self:clear()
end

---Empties this index.
---@private
function MapIndex:clear()
    ---The schematic which owns each station, keyed by the station name.
    ---@type table<string, Schematic>
    self.stationSchematics = {}
    ---The schematic where each track has a shunting target, keyed by the track ID.
    ---@type table<string, Schematic>
    self.shuntingSchematics = {}
    ---The station each track belongs to, keyed by the track ID.
    ---@type table<string, string>
    self.trackStations = {}
    ---The tracks each track meets, on any schematic or through an exit, keyed by the track IDs.
    ---@type table<string, table<string, true>>
    self.trackNeighbors = {}
    ---The IDs of all tracks which meet another track, in alphabetical order.
    ---@type string[]
    self.trackIDs = {}
    ---The blockade a train enters from each track at an end of it, and the way it goes on it then, keyed by the track ID in lowercase,
    ---see `:getBlockadeEntry()`.
    ---@type table<string, {blockadeID: string, direction: BlockadeDirection}>
    self.blockadeEntries = {}
    ---The usable length of each track given in the editor, in metres, keyed by the track ID, see `:getTrackLength()`.
    ---@type table<string, number>
    self.trackLengths = {}
    ---The length of each track the simulator has given, `false` for none, keyed by the track ID, see `:getTrackLength()`.
    ---@type table<string, number|false>
    self.simTrackLengths = {}
    ---The ends of the scenery the trains may leave through towards each station behind them, keyed by the station name,
    ---see `:getSceneryEnd()`.
    ---@type table<string, Tile[]>
    self.sceneryEnds = {}
    ---For each station behind an end of the scenery the trains may come in through, all the stations behind that end (the first one
    ---in the order of the schematics and the exit IDs, if there are more), keyed by the station name, see `:getSceneryEnd()`.
    ---@type table<string, table<string, true>>
    self.sceneryEntryStations = {}
end

---Generates this index from the schematics which are loaded now.
---Must be called again whenever any schematic has been (re)loaded, as the index refers to its tiles.
---Where something is on more than one schematic, the first schematic in the order of `Objects:getSchematicList()` is used.
function MapIndex:generate()
    self:clear()
    for i, shortcut in ipairs(_Obj:getSchematicList()) do
        local schematic = _Obj:assertGetSchematic(shortcut)
        local index = schematic.index
        if index then
            for station, _ in pairs(index.stations) do
                self.stationSchematics[station] = self.stationSchematics[station] or schematic
            end
            for trackID, trackData in pairs(index.tracks) do
                -- A track can be on more than one schematic (e.g. where a station meets a line), and it can have a shunting target
                -- or belong to a station only on one of them.
                if trackData.shuntTarget then
                    self.shuntingSchematics[trackID] = self.shuntingSchematics[trackID] or schematic
                end
                if trackData.stationID then
                    self.trackStations[trackID] = self.trackStations[trackID] or trackData.stationID
                end
                self.trackLengths[trackID] = self.trackLengths[trackID] or trackData.length
            end
            for trackID, boundaries in pairs(index.boundaries) do
                for neighborID, _ in pairs(boundaries) do
                    self:addTrackNeighbors(trackID, neighborID)
                end
            end
            for exitID, tile in pairs(index.exits) do
                local destination = tile.trackID and tile.warp and tile.warpTargetID and tile:getWarpDestination()
                if destination and destination.trackID and destination.trackID ~= tile.trackID then
                    self:addTrackNeighbors(tile.trackID, destination.trackID)
                end
            end
            -- In the order of the exit IDs, so that the ends are tried in the same order each time.
            for j, exitID in ipairs(_Utils.tableGetSortedKeys(index.exits)) do
                local tile = index.exits[exitID]
                if tile:isSceneryEnd() and tile.sceneryEndOut then
                    for k, station in ipairs(tile.sceneryEndStations or {}) do
                        self.sceneryEnds[station] = self.sceneryEnds[station] or {}
                        table.insert(self.sceneryEnds[station], tile)
                    end
                end
                if tile:isSceneryEnd() and tile.sceneryEndIn then
                    local behind = {}
                    for k, station in ipairs(tile.sceneryEndStations or {}) do
                        behind[station] = true
                    end
                    for k, station in ipairs(tile.sceneryEndStations or {}) do
                        self.sceneryEntryStations[station] = self.sceneryEntryStations[station] or behind
                    end
                end
            end
        end
    end
    for i, station in ipairs(_Utils.tableGetSortedKeys(self.sceneryEnds)) do
        local tiles = self.sceneryEnds[station]
        for j = 2, #tiles do
            if tiles[j].schematic ~= tiles[1].schematic then
                _Log.write(string.format("Station %s is behind the ends of the scenery on schematics %s and %s: the trains towards it leave through the ones on %s", station, tiles[1].schematic.shortcut, tiles[j].schematic.shortcut, tiles[1].schematic.shortcut), Severity.ERROR)
                break
            end
        end
        if self.stationSchematics[station] then
            _Log.write(string.format("Station %s is behind an end of the scenery on schematic %s, but it is on schematic %s too: the trains go to the one on the map", station, tiles[1].schematic.shortcut, self.stationSchematics[station].shortcut), Severity.ERROR)
        end
    end
    self.trackIDs = _Utils.tableGetSortedKeys(self.trackNeighbors)
    _Log.write("Map index generated", Severity.SUCCESS)
end

---Indexes the tracks at the ends of the blockades (see `Blockade:getEntryTrack()`). Must be called again whenever the blockades have been
---generated, see `_GenerateSchematicLinks()`. A blockade of one block section is left out, as the way a train goes on it cannot be told
---by its track. Where a track is at the end of more than one blockade, the first one in the order of `Objects:getBlockadeList()` is used.
function MapIndex:generateBlockadeEntries()
    self.blockadeEntries = {}
    for i, id in ipairs(_Obj:getBlockadeList()) do
        local blockade = _Obj:assertGetBlockade(id)
        if #blockade.blocks >= 2 then
            for j, direction in ipairs({BlockadeDirection.FORWARD, BlockadeDirection.BACKWARD}) do
                local key = string.lower(blockade:getEntryTrack(direction).id)
                self.blockadeEntries[key] = self.blockadeEntries[key] or {blockadeID = id, direction = direction}
            end
        end
    end
end

---Marks the two given tracks as meeting each other.
---@private
---@param track1 string The first track ID.
---@param track2 string The second track ID.
function MapIndex:addTrackNeighbors(track1, track2)
    self.trackNeighbors[track1] = self.trackNeighbors[track1] or {}
    self.trackNeighbors[track1][track2] = true
    self.trackNeighbors[track2] = self.trackNeighbors[track2] or {}
    self.trackNeighbors[track2][track1] = true
end

---Returns the schematic which owns the specified station by name.
---If no schematic contains this station, returns `nil`.
---@param station string The station name:
---@return Schematic?
function MapIndex:getSchematicForStation(station)
    return self.stationSchematics[station]
end

---Returns the end of the scenery the given train leaves through, as its final station is not on the map: the schematic of that end
---and the IDs of the exits of that end the train may leave through (see `Tile.sceneryEndStations`, `Tile.sceneryEndOut`), e.g. both tracks
---of a double-track line, the way through which is picked as any other (see `MapPathfinder:setTargetExits()`). The end is the one behind
---which the first station of its timetable after its last station on the map lies, or else the next one which is behind an end.
---A train with no station on the map, going through the scenery, has come in through an end: the one behind which the first station
---of its timetable lies, of the ends the trains may come in through. The stations behind that end are passed over then, so that it does not
---go back out through the end it has come in through.
---Returns `nil` if its final station is on the map, or no station of its timetable after its last station on the map is behind an end.
---@param timetable Timetable The timetable of the train.
---@return Schematic?, string[]?
function MapIndex:getSceneryEnd(timetable)
    local stations = timetable.stations
    if #stations == 0 or self.stationSchematics[stations[#stations].name] then
        return nil
    end
    local last = 0
    for i, entry in ipairs(stations) do
        if self.stationSchematics[entry.name] then
            last = i
        end
    end
    if last == 0 then
        local behind = nil
        for i, entry in ipairs(stations) do
            behind = behind or self.sceneryEntryStations[entry.name]
            if behind and behind[entry.name] then
                last = i
            end
        end
    end
    for i = last + 1, #stations do
        local tiles = self.sceneryEnds[stations[i].name]
        if tiles then
            local schematic = tiles[1].schematic
            local exits = {}
            for j, tile in ipairs(tiles) do
                if tile.schematic == schematic then
                    table.insert(exits, assert(tile.warpID))
                end
            end
            return schematic, exits
        end
    end
    return nil
end

---Returns the schematic where the specified track has a shunting target, i.e. where shunting moves to and from it are dispatched.
---A track can be on more than one schematic (e.g. where a station meets a line), and it can have a shunting target only on one of them.
---If there is no such schematic, returns `nil`.
---@param trackID string The track ID.
---@return Schematic?
function MapIndex:getShuntingSchematicForTrack(trackID)
    return self.shuntingSchematics[trackID]
end

---Returns the name of the station which the specified track belongs to, or `nil` if it belongs to none.
---A track can be on more than one schematic (e.g. where a station meets a line), and it can belong to a station only on one of them,
---so the first schematic where it does is used.
---@param trackID string The track ID.
---@return string?
function MapIndex:getStationForTrack(trackID)
    return self.trackStations[trackID]
end

---Returns the length of the given track in metres, to tell whether a train fits on it: its usable length given in the editor
---(`Tile.trackLength`), or else the length of its isolated circuit, if the simulator tells it (see `API:isolatedGetLength()`),
---which may be longer, as it reaches up to the switches. Returns `nil` if it is not known.
---@param trackID string The track ID.
---@return number?
function MapIndex:getTrackLength(trackID)
    local length = self.trackLengths[trackID]
    if length then
        return length
    end
    if not self:hasSimCircuit(trackID) then
        return nil
    end
    return self.simTrackLengths[trackID] or nil
end

---Returns whether the simulator has an isolated circuit of the given track, i.e. one with a track of the scenery in it, so that it tells
---when a train is on it. Returns `nil` if the simulator cannot tell it (see `API:canReadTrackLength()`).
---@param trackID string The track ID.
---@return boolean?
function MapIndex:hasSimCircuit(trackID)
    if not _API:canReadTrackLength() then
        return nil
    end
    if self.simTrackLengths[trackID] == nil then
        -- The simulator keeps the names of the isolated circuits in lowercase, as it reads the scenery so.
        self.simTrackLengths[trackID] = _API:isolatedGetLength(string.lower(trackID)) or false
    end
    return self.simTrackLengths[trackID] ~= false
end

---Returns the IDs of the tracks of the given schematic which have no isolated circuit in the simulator (see `:hasSimCircuit()`),
---in alphabetical order: no train is ever seen on them, so that the routes through them are never released. Returns an empty list
---if the simulator cannot tell it.
---@param schematicID string The shortcut of the schematic.
---@return string[]
function MapIndex:findTracksWithoutSimCircuit(schematicID)
    local missing = {}
    local schematic = _Obj:getSchematic(schematicID)
    if not schematic then
        return missing
    end
    for i, trackID in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
        if self:hasSimCircuit(trackID) == false then
            table.insert(missing, trackID)
        end
    end
    return missing
end

---Returns the IDs of the tracks the given track meets, on any schematic or through an exit, in alphabetical order.
---@param trackID string The track ID.
---@return string[]
function MapIndex:getTrackNeighbors(trackID)
    return _Utils.tableGetSortedKeys(self.trackNeighbors[trackID] or {})
end

---Returns the blockade which a train enters from the given track, at one of its ends, and the way the train goes on it then
---(see `Blockade:getEntryTrack()`), or `nil` if the track is not at an end of a blockade, e.g. the track of an exit to a line
---without a blockade.
---@param trackID string? The track ID, e.g. of the exit tile through which a train leaves a station.
---@return Blockade?, BlockadeDirection?
function MapIndex:getBlockadeEntry(trackID)
    local entry = trackID and self.blockadeEntries[string.lower(trackID)]
    local blockade = entry and _Obj:getBlockade(entry.blockadeID)
    if not entry or not blockade then
        return nil
    end
    return blockade, entry.direction
end

---Returns the IDs of all tracks which meet another track, in alphabetical order.
---@return string[]
function MapIndex:getTrackIDs()
    return self.trackIDs
end

return MapIndex
