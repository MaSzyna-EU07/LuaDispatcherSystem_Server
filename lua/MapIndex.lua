local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")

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
        end
    end
    _Log.write("Map index generated", Severity.SUCCESS)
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

---Returns the timetable IDs of the trains on the given track, in alphabetical order.
---Only a vehicle with a driver tells which train it belongs to (see `API:trainGetName()`). If there is none on an occupied track,
---e.g. when only the rear of a train is still there, the trains are looked for on the occupied tracks connected to it,
---as the vehicles of a train take an unbroken line of tracks. That line may go through the exits of the schematics.
---A train whose front is on the next of these tracks counts only if it has come there from the side of the given track,
---as otherwise the vehicles are in front of it, not behind it.
---Returns an empty list if no train is found, e.g. for wagons standing alone.
---@param track Track The occupied track.
---@return string[]
function MapIndex:getTrainsOnTrack(track)
    local names = track:getTimetables()
    if #names > 0 or not track.occupied then
        return names
    end
    local found = {}
    local visited = {[track.id] = true}
    local queue = {track.id}
    local i = 1
    while queue[i] do
        local fromID = queue[i]
        local neighbors = self.trackNeighbors[fromID] or {}
        for j, trackID in ipairs(_Utils.tableGetSortedKeys(neighbors)) do
            local neighbor = _Obj:getTrack(trackID)
            if not visited[trackID] and neighbor and neighbor.occupied then
                visited[trackID] = true
                local neighborNames = neighbor:getTimetables()
                for k, name in ipairs(neighborNames) do
                    local head = _Obj.trainTracker:getHead(name)
                    if not head or head.track ~= trackID or head.from == fromID then
                        found[name] = true
                    end
                end
                if #neighborNames == 0 then
                    table.insert(queue, trackID)
                end
            end
        end
        i = i + 1
    end
    return _Utils.tableGetSortedKeys(found)
end

return MapIndex
