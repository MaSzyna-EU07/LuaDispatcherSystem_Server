local Class = require("lua.core.class")

---Represents an index of the entire map. Indexes relations between schematics.
---Indexing is done once per reload and allows various elements to directly fetch data about certain states
---without having to recalculate it each time.
---@class MapIndex : Class
---@overload fun(): MapIndex
local MapIndex = Class:derive("MapIndex")

---Creates a new Map Index.
function MapIndex:new()
    -- TODO: Do actual indexing
end

---Returns the schematic which owns the specified station by name.
---If no schematic contains this station, returns `nil`.
---@param station string The station name:
---@return Schematic?
function MapIndex:getSchematicForStation(station)
    -- TODO: Include this in indexing rather than calculating this on the fly.
    for i, shortcut in ipairs(_Obj:getSchematicList()) do
        local schematic = _Obj:assertGetSchematic(shortcut)
        if schematic.index.stations[station] then
            return schematic
        end
    end
end

---Returns the schematic where the specified track has a shunting target, i.e. where shunting moves to and from it are dispatched.
---A track can be on more than one schematic (e.g. where a station meets a line), and it can have a shunting target only on one of them.
---If there is no such schematic, returns `nil`.
---@param trackID string The track ID.
---@return Schematic?
function MapIndex:getShuntingSchematicForTrack(trackID)
    -- TODO: Include this in indexing rather than calculating this on the fly.
    for i, shortcut in ipairs(_Obj:getSchematicList()) do
        local schematic = _Obj:assertGetSchematic(shortcut)
        local trackData = schematic.index and schematic.index:getTrack(trackID)
        if trackData and trackData.shuntTarget then
            return schematic
        end
    end
end

---Returns the name of the station which the specified track belongs to, or `nil` if it belongs to none.
---A track can be on more than one schematic (e.g. where a station meets a line), and it can belong to a station only on one of them,
---so the first schematic where it does is used.
---@param trackID string The track ID.
---@return string?
function MapIndex:getStationForTrack(trackID)
    -- TODO: Include this in indexing rather than calculating this on the fly.
    for i, shortcut in ipairs(_Obj:getSchematicList()) do
        local schematic = _Obj:assertGetSchematic(shortcut)
        local trackData = schematic.index:getTrack(trackID)
        if trackData and trackData.stationID then
            return trackData.stationID
        end
    end
end

return MapIndex