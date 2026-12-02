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
    ---The IDs of all tracks which meet another track, in alphabetical order.
    ---@type string[]
    self.trackIDs = {}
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
    self.trackIDs = _Utils.tableGetSortedKeys(self.trackNeighbors)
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

---Returns the IDs of the tracks the given track meets, on any schematic or through an exit, in alphabetical order.
---@param trackID string The track ID.
---@return string[]
function MapIndex:getTrackNeighbors(trackID)
    return _Utils.tableGetSortedKeys(self.trackNeighbors[trackID] or {})
end

---Returns the IDs of all tracks which meet another track, in alphabetical order.
---@return string[]
function MapIndex:getTrackIDs()
    return self.trackIDs
end

return MapIndex
