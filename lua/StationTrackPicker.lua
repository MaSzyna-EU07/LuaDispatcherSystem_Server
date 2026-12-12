local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")

---Picks a track tile for each station a train stops at on a schematic, so that the train can physically go through all of them in order,
---starting from the given tile and ending on the exit tile.
---Track occupancy is ignored, as this is a plan and not dispatching.
---
---The track specified in the timetable is preferred. If it is missing or cannot be reached, another track of that station is picked instead.
---The tracks the train fits on (see `:setFits()`) come before the ones it does not, which are taken only if no other one can be.
---If no track of a station fits, that station is skipped.
---If even the exit cannot be reached, the tracks are picked as if there was no exit, and `exitReachable` is set to `false`.
---If the direction of the train is known, the first move from the start tile must respect it (see `:setStartDirection()`).
---@class StationTrackPicker : Class
---@overload fun(schematic: Schematic, startTile: Tile, entries: TimetableEntry[], exitTile: Tile?, random: Random): StationTrackPicker
local StationTrackPicker = Class:derive("StationTrackPicker")

---Creates a new Station Track Picker.
---@param schematic Schematic The schematic the stations are on.
---@param startTile Tile The tile the train is coming from (or currently at).
---@param entries TimetableEntry[] The timetable entries for the stations on this schematic, in order.
---@param exitTile Tile? The exit tile the train should leave the schematic through, or `nil` if it ends there.
---@param random Random The generator the other tracks of each station are ordered with, derived for the train and the schematic.
function StationTrackPicker:new(schematic, startTile, entries, exitTile, random)
    self.schematic = schematic
    self.startTile = startTile
    self.entries = entries
    self.exitTile = exitTile
    self.random = random

    ---Results of the reachability checks between pairs of tiles.
    ---@type table<Tile, table<Tile, boolean>>
    self.reachableCache = {}
    ---The (entry index, previous tile) combinations which cannot lead to a full route, so that they are not checked twice.
    ---@type table<integer, table<Tile, true>>
    self.deadEnds = {}
    ---The picked tiles, keyed by the entry index. Skipped stations have no tile.
    ---@type table<integer, Tile>
    self.picked = {}
    ---Whether the exit can be reached after the picked tracks. Set by `:pick()`.
    self.exitReachable = true
    ---Where the front of the train is, and whether it can go backwards from the start tile.
    ---@type TrainHead?
    self.startHead = nil
    self.startAllowReverse = false
    ---Whether the train fits on the track of a tile, see `:setFits()`.
    ---@type fun(tile: Tile): boolean
    self.fits = function() return true end
    ---Whether the train goes only over electrified tracks, see `:setElectrified()`.
    self.electrified = false
end

---Sets how to tell whether the train fits on the track of a tile, see `DispatcherTrain:fitsOn()`. Must be called before `:pick()`.
---@param fits fun(tile: Tile): boolean Whether the train fits on the track of the given tile.
function StationTrackPicker:setFits(fits)
    self.fits = fits
end

---Sets whether the train takes its power from the overhead line, so that the tracks are picked only where its routes can go
---(see `DispatcherTrain:isElectric()`). Must be called before `:pick()`.
---@param electrified boolean Whether the train goes only over electrified tracks.
function StationTrackPicker:setElectrified(electrified)
    self.electrified = electrified
end

---Sets the direction of the train on the start tile, so that the first move respects it like the dispatching will.
---Must be called before `:pick()`.
---@param head TrainHead? Where the front of the train is.
---@param allowReverse boolean Whether the train can go backwards from the start tile.
function StationTrackPicker:setStartDirection(head, allowReverse)
    self.startHead = head
    self.startAllowReverse = allowReverse
end

---Picks the station tiles and returns them, keyed by the timetable entry index.
---Skipped stations have no tile in the result.
---@return table<integer, Tile>
function StationTrackPicker:pick()
    self.picked = {}
    self.deadEnds = {}
    self.exitReachable = self:pickFrom(1, self.startTile, self.exitTile)
    if not self.exitReachable then
        _Log.write(string.format("Exit %s cannot be reached from %s, picking station tracks without it", self.exitTile and self.exitTile:getLocation() or "none", self.startTile:getLocation()), Severity.ERROR)
        -- The reachability cache stays valid, as it does not depend on the target.
        self.picked = {}
        self.deadEnds = {}
        self:pickFrom(1, self.startTile, nil)
    end
    return self.picked
end

---Picks the tiles for the entries from the `i`-th one onwards, coming from `prevTile`.
---Returns `true` if all of these entries have been handled (picked or skipped) and the target can be reached afterwards.
---@private
---@param i integer The index of the first entry to pick the tile for.
---@param prevTile Tile The tile the train is coming from.
---@param target Tile? The tile which must be reachable after the last entry, or `nil` if there is no such requirement.
---@return boolean
function StationTrackPicker:pickFrom(i, prevTile, target)
    if i > #self.entries then
        return not target or self:isReachable(prevTile, target)
    end
    self.deadEnds[i] = self.deadEnds[i] or {}
    if self.deadEnds[i][prevTile] then
        return false
    end
    for j, candidate in ipairs(self:getCandidates(self.entries[i], prevTile)) do
        if self:isReachable(prevTile, candidate) and self:pickFrom(i + 1, candidate, target) then
            self.picked[i] = candidate
            return true
        end
    end
    -- None of this station's tracks fit. Skip the station rather than not going anywhere at all.
    if self:pickFrom(i + 1, prevTile, target) then
        self.picked[i] = nil
        return true
    end
    self.deadEnds[i][prevTile] = true
    return false
end

---Returns `true` if a train path exists between the two given tiles, ignoring the track occupancy.
---The results are cached.
---@private
---@param tile1 Tile The tile to start from.
---@param tile2 Tile The tile to get to.
---@return boolean
function StationTrackPicker:isReachable(tile1, tile2)
    if _IsSameTrack(tile1, tile2) then
        return true
    end
    self.reachableCache[tile1] = self.reachableCache[tile1] or {}
    if self.reachableCache[tile1][tile2] == nil then
        local head = tile1 == self.startTile and self.startHead or nil
        self.reachableCache[tile1][tile2] = self.schematic:doesPathExist({tile1, tile2}, PathMode.TRAIN, head, self.startAllowReverse, self.electrified)
    end
    return self.reachableCache[tile1][tile2]
end

---Returns the track tiles of the given timetable entry's station that the train can stop on, in the order they should be tried.
---The track specified in the timetable comes first, then the track the train is already standing on (if it belongs to this station),
---and then all other tracks of that station in random order, the same for this station each time.
---The train is standing on a station track if the previous tile is on that track, not necessarily the same tile.
---@private
---@param entry TimetableEntry The timetable entry.
---@param prevTile Tile The tile the train is coming from (or is at right now).
---@return Tile[]
function StationTrackPicker:getCandidates(entry, prevTile)
    local station = self.schematic.index.stations[entry.name]
    if not station then
        return {}
    end
    -- Get preferred (in the timetable entry), current (where the train is at right now), and shuffled other station tiles.
    local preferred = entry.track and station.tracks[entry.track]
    local current = nil
    local others = {}
    for i, trackName in ipairs(_Utils.tableGetSortedKeys(station.tracks)) do
        local stationTile = station.tracks[trackName]
        if _IsSameTrack(stationTile, prevTile) then
            current = stationTile
        elseif stationTile ~= preferred then
            table.insert(others, stationTile)
        end
    end
    self.random:derive(entry.name):shuffle(others)
    -- Aggregate the results.
    local candidates = {}
    if preferred then
        table.insert(candidates, preferred)
    end
    if current and current ~= preferred then
        table.insert(candidates, current)
    end
    for i, stationTile in ipairs(others) do
        table.insert(candidates, stationTile)
    end
    -- The tracks the train does not fit on go last, in the same order.
    local fitting, tooShort = {}, {}
    for i, stationTile in ipairs(candidates) do
        table.insert(self.fits(stationTile) and fitting or tooShort, stationTile)
    end
    for i, stationTile in ipairs(tooShort) do
        table.insert(fitting, stationTile)
    end
    return fitting
end

return StationTrackPicker
