local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")

---Picks a track tile for each station a train stops at on a schematic, so that the train can physically go through all of them in order,
---starting from the given tile and ending on the exit tile.
---Track occupancy is ignored, as this is a plan and not dispatching.
---
---The track specified in the timetable is preferred. If it is missing or cannot be reached, another track of that station is picked instead:
---for a passenger train, one with a platform first (see `:setPlatformsFirst()`), e.g. on a mirrored timetable, which has no tracks
---of the stations between (see `TimetableFile.mirror()`).
---The tracks the train fits on (see `:setFits()`) come before the ones it does not, which are taken only if no other one can be.
---Of the tracks the train fits on, the ones where its locomotive cannot be run around it come last at the station where it is to be
---(see `:setRunAround()`), even the track specified in the timetable.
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
	---Whether the tracks with a platform are tried before the other ones, see `:setPlatformsFirst()`.
	self.platformsFirst = false
	---The index of the entry at whose station the locomotive of the train is to be run around it, and whether it can be run around
	---on the track of a tile, coming from another tile, see `:setRunAround()`.
	---@type integer?
	self.runAroundIndex = nil
	---@type (fun(prevTile: Tile, tile: Tile): boolean?)?
	self.runAroundPossible = nil
	---The results of `runAroundPossible`, keyed by the tile the train comes from and the station tile.
	---@type table<Tile, table<Tile, boolean>>
	self.runAroundCache = {}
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

---Sets whether the tracks with a platform are tried before the other ones not specified in the timetable, as the train carries passengers
---and stops at the stations to serve them. Must be called before `:pick()`.
---@param platformsFirst boolean Whether the tracks with a platform come first.
function StationTrackPicker:setPlatformsFirst(platformsFirst)
	self.platformsFirst = platformsFirst
end

---Sets the entry at whose station the locomotive of the train is to be run around it, e.g. as the train goes back from there
---(see `DispatcherTrain.runAroundOn`), and how to tell whether that is possible on the track of a station tile, for the train coming from
---another tile (see `RunAround.isPossibleOn()`): `false` if it is not, `nil` if it cannot be told. Must be called before `:pick()`.
---@param index integer The index of the entry.
---@param possible fun(prevTile: Tile, tile: Tile): boolean? Whether the run-around is possible.
function StationTrackPicker:setRunAround(index, possible)
	self.runAroundIndex = index
	self.runAroundPossible = possible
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
	for j, candidate in ipairs(self:getCandidates(i, prevTile)) do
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
---and then all other tracks of that station in random order, the same for this station each time: for a passenger train, the ones with
---a platform first (see `:setPlatformsFirst()`).
---The train is standing on a station track if the previous tile is on that track, not necessarily the same tile.
---The tracks the train does not fit on go last, and before them the ones where its locomotive cannot be run around it, if it is to be there.
---@private
---@param i integer The index of the timetable entry.
---@param prevTile Tile The tile the train is coming from (or is at right now).
---@return Tile[]
function StationTrackPicker:getCandidates(i, prevTile)
	local entry = self.entries[i]
	local index = self.schematic.index
	-- Get preferred (in the timetable entry), current (where the train is at right now), and shuffled other station tiles.
	local preferred = index:getStationTile(entry.name, entry.track)
	local current = nil
	local others = {}
	-- Whether the track of each tile has a platform.
	local platforms = {}
	for j, track in ipairs(index:getStationTracks(entry.name)) do
		local stationTile = track.tile
		platforms[stationTile] = track.platform ~= nil
		if _IsSameTrack(stationTile, prevTile) then
			current = stationTile
		elseif stationTile ~= preferred then
			table.insert(others, stationTile)
		end
	end
	self.random:derive(entry.name):shuffle(others)
	if self.platformsFirst then
		local withPlatform, without = {}, {}
		for j, stationTile in ipairs(others) do
			table.insert(platforms[stationTile] and withPlatform or without, stationTile)
		end
		for j, stationTile in ipairs(without) do
			table.insert(withPlatform, stationTile)
		end
		others = withPlatform
	end
	-- Aggregate the results.
	local candidates = {}
	if preferred then
		table.insert(candidates, preferred)
	end
	if current and current ~= preferred then
		table.insert(candidates, current)
	end
	for j, stationTile in ipairs(others) do
		table.insert(candidates, stationTile)
	end
	-- The tracks the train does not fit on go last, and before them the ones it cannot be run around on, in the same order.
	local fitting, noRunAround, tooShort = {}, {}, {}
	for j, stationTile in ipairs(candidates) do
		if not self.fits(stationTile) then
			table.insert(tooShort, stationTile)
		elseif i == self.runAroundIndex and not self:isRunAroundPossible(prevTile, stationTile) then
			table.insert(noRunAround, stationTile)
		else
			table.insert(fitting, stationTile)
		end
	end
	if preferred and noRunAround[1] == preferred and #fitting > 0 then
		_Log.write(string.format("Track %s of station %s does not allow running the locomotive around the train, the other tracks are tried first", entry.track, entry.name), Severity.INFO)
	end
	for j, stationTile in ipairs(noRunAround) do
		table.insert(fitting, stationTile)
	end
	for j, stationTile in ipairs(tooShort) do
		table.insert(fitting, stationTile)
	end
	return fitting
end

---Returns whether the locomotive of the train coming from the given tile can be run around it on the track of the given station tile,
---see `:setRunAround()`. A run-around which cannot be told is taken for a possible one. The results are cached.
---@private
---@param prevTile Tile The tile the train is coming from.
---@param stationTile Tile The station tile.
---@return boolean
function StationTrackPicker:isRunAroundPossible(prevTile, stationTile)
	local possible = assert(self.runAroundPossible, "Set the run-around first")
	self.runAroundCache[prevTile] = self.runAroundCache[prevTile] or {}
	if self.runAroundCache[prevTile][stationTile] == nil then
		self.runAroundCache[prevTile][stationTile] = possible(prevTile, stationTile) ~= false
	end
	return self.runAroundCache[prevTile][stationTile]
end

return StationTrackPicker
