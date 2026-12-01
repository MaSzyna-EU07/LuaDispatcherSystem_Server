local Class = require("lua.core.class")
local Tile = require("lua.core.Tile")
local SchematicIndex = require("lua.SchematicIndex")
local Dispatcher = require("lua.Dispatcher")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")

---Represents a station schematic, comprised of tiles.
---@class Schematic : Class
---@overload fun(shortcut): Schematic
local Schematic = Class:derive("Schematic")

---Creates a new empty schematic.
---To load data from it, call `:reload()` on the created schematic.
---@param shortcut string The schematic shortcut.
function Schematic:new(shortcut)
	_Com.initSchematic(shortcut)
	self.shortcut = shortcut

    self.name = ""
    self.w, self.h = 25, 10
    ---@type Tile[][]
    self.tiles = {}

    self.index = nil
	self.dispatcher = Dispatcher(self)
end

---Reloads this schematic.
---@param data table New schematic data.
function Schematic:reload(data)
	self:say("Reloading schematic...", Severity.INFO)
	self:deserialize(data)
    self.index = SchematicIndex(self)
	self.index:generateIndex()
	self.index:print()
	self:say("Schematic reloaded!", Severity.SUCCESS)
	_Com.notify(self.shortcut .. ": Schematic reloaded!")
end

---Returns a tile from this schematic based on coordinates, or `nil` if no tile lies at that location.
---@param x integer X coordinate of the tile.
---@param y integer Y coordinate of the tile.
---@return Tile?
function Schematic:getTile(x, y)
	return self.tiles[x] and self.tiles[x][y]
end

---Returns a tile from this schematic based on coordinates, or throws an error if no tile lies at that location.
---@param x integer X coordinate of the tile.
---@param y integer Y coordinate of the tile.
---@return Tile
function Schematic:assertGetTile(x, y)
	return assert(self:getTile(x, y), string.format("There is no tile at %s:%s,%s", self.shortcut, x, y))
end

---Returns another schematic of this project, or `nil` if there is none with that shortcut.
---The shared `Tile` code resolves warps through this function.
---@param shortcut string The schematic shortcut.
---@return Schematic?
function Schematic:findSchematic(shortcut)
	return _Obj:getSchematic(shortcut)
end

---Returns the exit point tile with the given ID on this schematic, or `nil` if there is none.
---The shared `Tile` code resolves warps through this function.
---@param exitID string The exit point ID.
---@return Tile?
function Schematic:getExitTile(exitID)
	return self.index:getExit(exitID)
end

---Fills in default next semaphore pointers based on the schematic layout.
---@see SchematicIndex.generateSemaphoreNextDefaults
function Schematic:generateSemaphoreNextDefaults()
	self.index:generateSemaphoreNextDefaults()
end

---Generates blockades originating on this schematic.
function Schematic:generateBlockades()
	self.index:generateBlockades()
end

---Attempts to pathfind between two given tracks on this schematic with the given path mode.
---Returns the list of itineraries on success, `nil` on failure.
---Resulting itineraries can be passed to `:dispatchItineraries()` to dispatch them.
---@param track1 string The ID of the first track to pathfind from. This would usually be a track a train is on.
---@param track2 string The ID of the destination track to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param head TrainHead? Where the front of the train is. If it is on the first track and its direction is known, the semaphore in front of the train is tried first.
---@param allowReverse boolean? If the direction of the train is known, whether the semaphores behind the train can be tried as well, e.g. when the train can change direction there.
---@return Itinerary[]?
function Schematic:pathfind(track1, track2, mode, ignoreOccupied, head, allowReverse)
	self:say(string.format("Finding path from %s to %s...", track1, track2), Severity.INFO)
	local track1Info = self.index:getTrack(track1)
	local track2Info = self.index:getTrack(track2)
	if not track1Info or not track2Info then
		self:say("Failed: Not all tracks exist", Severity.FAIL)
		-- If any of the tracks doesn't exist, we're out.
		return nil
	end
	local target = mode == PathMode.TRAIN and track2Info.trainTarget or track2Info.shuntTarget
	if not target then
		self:say("Failed: Target point not found", Severity.FAIL)
		-- We cannot pathfind there.
		return nil
	end
	-- Attempt to pathfind from any of the semaphores on the starting track.
	for i, tile in ipairs(self:getPathStartTilesForTrain(track1, track1Info, mode, head, allowReverse)) do
		self:say(string.format("Attempting with %s...", tile.semaphoreID), Severity.INFO)
		local itineraries = self:pathfindTiles(tile, target, mode, ignoreOccupied)
		if itineraries then
			-- Hooray! The route has been found!
			return itineraries
		end
	end
	self:say("Failed: Pathfinding failed for all semaphores", Severity.FAIL)
	-- Nothing worked... :(
	return nil
end

---Returns `true` if a path can be found between two given tracks on this schematic with the given path mode.
---Unlike `:pathfind()`, no itineraries are generated, so this check can be used freely for planning.
---@param track1 string? The ID of the first track to pathfind from.
---@param track2 string? The ID of the destination track to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param head TrainHead? Where the front of the train is, if the train is on the first track. Restricts the semaphores like in `:pathfind()`.
---@param allowReverse boolean? If the direction of the train is known, whether the semaphores behind the train can be used as well.
---@return boolean
function Schematic:canReach(track1, track2, mode, ignoreOccupied, head, allowReverse)
	local track1Info = track1 and self.index:getTrack(track1)
	local track2Info = track2 and self.index:getTrack(track2)
	if not track1Info or not track2Info then
		return false
	end
	local target = mode == PathMode.TRAIN and track2Info.trainTarget or track2Info.shuntTarget
	if not target then
		return false
	end
	for i, tile in ipairs(self:getPathStartTilesForTrain(track1, track1Info, mode, head, allowReverse)) do
		local pathfinder = Pathfinder(tile, target)
		pathfinder:setMode(mode)
		pathfinder:setIgnoreOccupied(ignoreOccupied == true)
		if pathfinder:findPath() then
			return true
		end
	end
	return false
end

---Returns the semaphore tiles on the given track which a path in the given mode can start from.
---Shunting semaphores cannot start a train path.
---@private
---@param trackInfo TrackIndexData The track to get the semaphores from.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@return Tile[]
function Schematic:getPathStartTiles(trackInfo, mode)
	local tiles = {}
	for i, semaphore in ipairs(trackInfo.semaphores) do
		local tile = self.index:getSemaphore(semaphore.id)
		if tile and tile:isSemaphore() and (mode == PathMode.SHUNT or tile.semaphoreType ~= SemaphoreType.TM) then
			table.insert(tiles, tile)
		end
	end
	return tiles
end

---Returns the semaphore tiles on the given track which a path in the given mode can start from, the one in front of the train first.
---If the direction of the train is not known, all of them are returned, in the same order as in `:getPathStartTiles()`.
---If it is known, the semaphores behind the train are returned only if `allowReverse` is set.
---@private
---@param trackID string The ID of the track.
---@param trackInfo TrackIndexData The track to get the semaphores from.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param head TrainHead? Where the front of the train is.
---@param allowReverse boolean? Whether the semaphores behind the train should be returned too.
---@return Tile[]
function Schematic:getPathStartTilesForTrain(trackID, trackInfo, mode, head, allowReverse)
	local tiles = self:getPathStartTiles(trackInfo, mode)
	if not head then
		return tiles
	end
	if head.track ~= trackID or not head.tile or head.tile.schematic ~= self then
		self:say(string.format("Direction of the train on %s unknown, trying all semaphores", trackID), Severity.INFO)
		return tiles
	end
	local ahead = self:getSemaphoreTileAhead(trackInfo, head)
	local result = {}
	for i, tile in ipairs(tiles) do
		if tile == ahead then
			table.insert(result, 1, tile)
		elseif allowReverse then
			table.insert(result, tile)
		end
	end
	self:say(string.format("Semaphore in front of the train on %s: %s, other ones %s", trackID, ahead and ahead.semaphoreID or "none", allowReverse and "allowed" or "skipped"), Severity.INFO)
	return result
end

---Returns the tile of the first semaphore guarding the track of the given train front, which the train is heading towards.
---Follows the track from the boundary the train has entered it through, with the switches as they are now.
---Returns `nil` if there is no such semaphore, e.g. when the track ends with a buffer or leads to another track without a semaphore.
---@param trackInfo TrackIndexData The track the front of the train is on.
---@param head TrainHead Where the front of the train is. The `tile` and `dir` fields must be present.
---@return Tile?
function Schematic:getSemaphoreTileAhead(trackInfo, head)
	local guarding = {}
	for i, semaphore in ipairs(trackInfo.semaphores) do
		guarding[semaphore.id] = true
	end
	local tile = assert(head.tile, "The direction of the train must be known")
	local dir = assert(head.dir, "The direction of the train must be known")
	local follower = TrackFollower(tile, dir)
	for i = 1, 1000 do
		-- The semaphore tile itself may already belong to the next track.
		if tile:isSemaphore() and guarding[tile.semaphoreID] and tile:getSemaphoreDirection() == dir then
			return tile
		end
		if tile.trackID and tile.trackID ~= head.track then
			return nil
		end
		local moved = follower:step()
		if not moved then
			return nil
		end
		tile, dir = follower:getTile(), follower.direction
	end
end

---Attempts to pathfind between two given tiles on this schematic with the given path mode.
---Returns the list of itineraries on success, `nil` on failure.
---Resulting itineraries can be passed to `:dispatchItineraries()` to dispatch them.
---@param tile1 Tile The first tile to pathfind from. Must be a semaphore tile.
---@param tile2 Tile The destination tile to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@return Itinerary[]?
function Schematic:pathfindTiles(tile1, tile2, mode, ignoreOccupied)
	if not tile1:isSemaphore() then
		-- The first tile must be a semaphore.
		return nil
	end
	if mode == PathMode.TRAIN and tile1.semaphoreType == SemaphoreType.TM then
		-- Shunting semaphores cannot start a train path. Same rule as in `:getPathStartTiles()`.
		return nil
	end
	-- Summon a pathfinder and let it find the path...
	local pathfinder = Pathfinder(tile1, tile2)
	pathfinder:setMode(mode)
	if ignoreOccupied then
		pathfinder:setIgnoreOccupied(true)
	end
	return pathfinder:findPathAndGetItineraries()
end

---Reserves all tracks, sets all switches and displays a clear signal on the semaphore.
---Returns `true` if all itineraries have been successfully dispatched, `false` otherwise,
---and the number of itineraries which have been dispatched.
---@param itineraries Itinerary[] The list of itineraries to be dispatched.
---@return boolean, integer
function Schematic:dispatchItineraries(itineraries)
    local dispatched = 0
    for i, itinerary in ipairs(itineraries) do
        -- Itineraries are dispatched in order until the first one which cannot be dispatched,
        -- so that the dispatched part always starts where the train is. The rest starts on the semaphore where that part ends.
        if not itinerary:canBeDispatched() then
            if dispatched == 0 then
                _Com.notify("None of the itineraries could be dispatched... Check log for details.", NotificationColor.RED)
            else
                _Com.notify(string.format("Dispatched only %s out of %s itineraries! Check log for details.", dispatched, #itineraries), NotificationColor.ORANGE)
            end
            return false, dispatched
        end
        itinerary:dispatch()
        dispatched = dispatched + 1
    end
	return true, dispatched
end

---Returns `true` if the schematic can find a path between all tiles in this order.
---All provided tiles must be a part of this schematic.
---@param tiles Tile[] A list of tiles to find a path through.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param head TrainHead? Where the front of the train is, if the train is on the first tile's track. Restricts the start of the path like in `:pathfind()`.
---@param allowReverse boolean? If the direction of the train is known, whether it can start backwards.
---@return boolean
function Schematic:doesPathExist(tiles, mode, head, allowReverse)
	self:say(string.format("Checking whether path exists between the following tiles: %s", _StrTileList(tiles)))
	if #tiles == 2 and tiles[1].warpID and tiles[2].warpID and not head then
		-- Try a more general example by using the index.
		local routingInfo = self.index:getRoutingInfo(tiles[1].warpID, tiles[2].warpID)
		local result = routingInfo and routingInfo.traversable or false
		self:say(string.format("The answer is: %s!", result and "yes" or "no"))
		return result
	end
	-- Custom list of tiles - do it on the fly.
	-- TODO: Caching?
	for i = 1, #tiles - 1 do
		local tile1 = tiles[i]
		local tile2 = tiles[i + 1]
		-- The direction of the train matters only where it is now.
		local startHead = i == 1 and head or nil
		if not self:canReach(tile1.trackID, tile2.trackID, mode, true, startHead, allowReverse) then
			self:say(string.format("No path found between %s and %s! The answer is: no!", tile1:getLocation(), tile2:getLocation()))
			return false
		end
	end
	self:say("The answer is: yes!")
	return true
end

---Returns the timetable IDs of the trains on the given occupied track, in alphabetical order.
---Contrary to `Track:getTimetable()`, this function scans the entire stretch of occupied tracks.
---
---Only a vehicle with a driver tells which train it belongs to (see `API:trainGetName()`). If there is none on the track,
---e.g. when only the rear of a train is still there, the trains are looked for on the occupied tracks connected to it on this schematic,
---as the vehicles of a train take an unbroken line of tracks. Returns an empty list if no train is found, e.g. for wagons standing alone.
---@param track Track The occupied track.
---@return string[]
function Schematic:getTrainsOnTrack(track)
	local names = track:getTimetables()
	if #names > 0 then
		return names
	end
	local found = {}
	local visited = {[track.id] = true}
	local queue = {track.id}
	local i = 1
	while queue[i] do
		local neighbors = self.index.boundaries[queue[i]] or {}
		for j, trackID in ipairs(_Utils.tableGetSortedKeys(neighbors)) do
			local neighbor = _Obj:getTrack(trackID)
			if not visited[trackID] and neighbor and neighbor.occupied then
				visited[trackID] = true
				local neighborNames = neighbor:getTimetables()
				for k, name in ipairs(neighborNames) do
					found[name] = true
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

---Sends an information about this schematic to the log.
---@param text string The message to be written.
---@param severity LogSeverity? The message severity.
function Schematic:say(text, severity)
	_Log.write(string.format("%s: %s", self.shortcut, text), severity)
end

---Deserializes the schematic data loaded from a file.
---@param t table The saved data.
function Schematic:deserialize(t)
	self.name = t.name
	-- The shortcut is deliberately omitted as it could cause desynchronization and other bad things! It's constant anyway lol
	self.w, self.h = t.w, t.h
	self.tiles = {}
	for x = 1, self.w do
		self.tiles[x] = {}
		for y = 1, self.h do
			local tile = Tile(self, x, y)
			tile:deserialize(t.tiles[tostring(x) .. "," .. tostring(y)])
			self.tiles[x][y] = tile
		end
	end
end

return Schematic