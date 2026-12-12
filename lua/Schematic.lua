local TileGrid = require("lua.core.TileGrid")
local SchematicIndex = require("lua.core.SchematicIndex")
local Dispatcher = require("lua.Dispatcher")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local TrackFollowerSwitchPolicy = require("lua.core.Pathfinder.TrackFollowerSwitchPolicy")
local Speed = require("lua.core.Enums.Speed")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Protocol = require("lua.core.Protocol")
local Message = require("lua.core.Message")

---Represents a station schematic, comprised of tiles (see `TileGrid`).
---@class Schematic : TileGrid
---@overload fun(shortcut): Schematic
local Schematic = TileGrid:derive("Schematic")

---Creates a new empty schematic.
---To load data from it, call `:reload()` on the created schematic.
---@param shortcut string The schematic shortcut.
function Schematic:new(shortcut)
	_Com:initSchematic(shortcut)
	TileGrid.new(self, shortcut)

	self.index = nil
	self.dispatcher = Dispatcher(self)
end

---Reloads this schematic.
---@param data table New schematic data.
function Schematic:reload(data)
	self:say("Reloading schematic...", Severity.INFO)
	self:deserialize(data)
	self.index = SchematicIndex(self)
	self.dispatcher:forgetTrains()
	self.index:generateIndex()
	_Obj:registerSchematic(self.index)
	self.index:print()
	self:say("Schematic reloaded!", Severity.SUCCESS)
	_Com:notify(Message("schematic.reloaded", {schematic = self.shortcut}))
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

---Goes through the uncontrollable semaphores of this schematic, and if they have no next default semaphore/speed in their data,
---attempts to fill this in with the semaphore physically behind.
---The scan can go through other schematics, so the semaphores filled in before are scanned again, e.g. after another schematic has been reloaded.
---
---This works only if the given semaphore is guaranteed to have the same next semaphore, no matter the route.
---If there's a diverging route between the two semaphores, the next semaphore is ambiguous and the next default semaphore field will stay empty.
---
---Typically, this only affects blockade semaphores.
---The reason why we're not doing this in the blockade itself is that the station entrance semaphores are not considered part of the blockade.
function Schematic:generateSemaphoreNextDefaults()
	_Log.write("Generating next semaphore defaults...", Severity.DEBUG)
	-- In the order of the IDs, so that the log is the same each time.
	for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.index.semaphores)) do
		local tile = self.index.semaphores[semaphoreID]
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

---Creates the blockades which start on this schematic, found by `SchematicIndex:findBlockades()`, from their tracks and semaphores.
function Schematic:generateBlockades()
	for i, id in ipairs(self.index:findBlockades()) do
		local blockadeData = self.index.blockades[id]
		---@type BlockadeData
		local data = {type = "sbl", bidirectional = #blockadeData.semaphoresN > 0, blocks = {}}
		for j, trackID in ipairs(blockadeData.tracks) do
			local semaphore, semaphoreN = blockadeData.semaphores[j - 1], blockadeData.semaphoresN[j]
			table.insert(data.blocks, {
				track = _Obj:assertGetTrack(trackID),
				semaphore = semaphore and _Obj:assertGetSemaphore(semaphore),
				semaphoreN = semaphoreN and _Obj:assertGetSemaphore(semaphoreN),
			})
		end
		_Obj:addBlockade(id, data)
		_Obj:assertGetBlockade(id):init()
	end
end

---Attempts to pathfind between two given tracks on this schematic with the given path mode.
---Returns the route on success, `nil` on failure. The route can be passed to `:setRoute()` to set it.
---@param track1 string The ID of the first track to pathfind from. This would usually be a track a train is on.
---@param track2 string The ID of the destination track to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param head TrainHead? Where the front of the train is. If it is on the first track and its direction is known, the semaphore in front of the train is tried first.
---@param allowReverse boolean? If the direction of the train is known, whether the semaphores behind the train can be tried as well, e.g. when the train can change direction there.
---@param electrified boolean? Whether the train takes its power from the overhead line, so that the path goes only over electrified tracks.
---@return Route?
function Schematic:pathfind(track1, track2, mode, ignoreOccupied, head, allowReverse, electrified)
	self:say(string.format("Finding path from %s to %s...", track1, track2), Severity.INFO)
	local track1Info = self.index:getTrack(track1)
	if not track1Info or not self.index:getTrack(track2) then
		self:say("Failed: Not all tracks exist", Severity.FAIL)
		-- If any of the tracks doesn't exist, we're out.
		return nil
	end
	local target = self:getPathTarget(track2, mode)
	if not target then
		self:say("Failed: Target point not found", Severity.FAIL)
		-- We cannot pathfind there.
		return nil
	end
	-- Attempt to pathfind from any of the semaphores on the starting track.
	for i, tile in ipairs(self:getPathStartTilesForTrain(track1, track1Info, mode, head, allowReverse)) do
		self:say(string.format("Attempting with %s...", tile.semaphoreID), Severity.INFO)
		local route = self:pathfindTiles(tile, target, mode, ignoreOccupied, electrified)
		if route then
			-- Hooray! The route has been found!
			return route
		end
	end
	self:say("Failed: Pathfinding failed for all semaphores", Severity.FAIL)
	-- Nothing worked... :(
	return nil
end

---Returns the tile of the given track which a path in the given mode leads to: its train target or its shunting target.
---A train path never leads to a shunting target: trains ignore the shunting signals, so the train would go on past it.
---Returns `nil` if the track is not on this schematic or has no such target.
---@param trackID string The track ID.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@return Tile?
function Schematic:getPathTarget(trackID, mode)
	local trackInfo = self.index:getTrack(trackID)
	if not trackInfo then
		return nil
	end
	if mode == PathMode.TRAIN then
		return trackInfo.trainTarget
	end
	return trackInfo.shuntTarget
end

---Returns `true` if a path can be found between two given tracks on this schematic with the given path mode.
---Unlike `:pathfind()`, no itineraries are generated, so this check can be used freely for planning.
---@param track1 string? The ID of the first track to pathfind from.
---@param track2 string? The ID of the destination track to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param head TrainHead? Where the front of the train is, if the train is on the first track. Restricts the semaphores like in `:pathfind()`.
---@param allowReverse boolean? If the direction of the train is known, whether the semaphores behind the train can be used as well.
---@param electrified boolean? Whether the train takes its power from the overhead line, so that the path goes only over electrified tracks,
---as in `:pathfind()`.
---@return boolean
function Schematic:canReach(track1, track2, mode, ignoreOccupied, head, allowReverse, electrified)
	if not track1 or not track2 then
		return false
	end
	local track1Info = self.index:getTrack(track1)
	local target = self:getPathTarget(track2, mode)
	if not track1Info or not target then
		return false
	end
	for i, tile in ipairs(self:getPathStartTilesForTrain(track1, track1Info, mode, head, allowReverse)) do
		local pathfinder = self:newPathfinder(tile, target, mode, ignoreOccupied, electrified)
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
	for i, semaphoreID in ipairs(trackInfo.semaphoreIDs) do
		local tile = self.index:getSemaphore(semaphoreID)
		if tile and tile:isSemaphore() and (mode == PathMode.SHUNT or tile.semaphoreType ~= SemaphoreType.TM) then
			table.insert(tiles, tile)
		end
	end
	return tiles
end

---Returns the semaphore tiles on the given track which a path in the given mode can start from, the one in front of the train first.
---If the direction of the train is not known, all of them are returned, in the same order as in `:getPathStartTiles()`.
---If it is known, the semaphores behind the train are returned only if `allowReverse` is set.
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
	for i, semaphoreID in ipairs(trackInfo.semaphoreIDs) do
		guarding[semaphoreID] = true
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
---Returns the route on success, `nil` on failure. The route can be passed to `:setRoute()` to set it.
---@param tile1 Tile The first tile to pathfind from. Must be a semaphore tile.
---@param tile2 Tile The destination tile to pathfind to.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param electrified boolean? Whether the train takes its power from the overhead line, so that the path goes only over electrified tracks.
---@return Route?
function Schematic:pathfindTiles(tile1, tile2, mode, ignoreOccupied, electrified)
	if not tile1:isSemaphore() then
		-- The first tile must be a semaphore.
		return nil
	end
	if mode == PathMode.TRAIN and tile1.semaphoreType == SemaphoreType.TM then
		-- Shunting semaphores cannot start a train path. Same rule as in `:getPathStartTiles()`.
		return nil
	end
	-- Summon a pathfinder and let it find the path...
	return self:newPathfinder(tile1, tile2, mode, ignoreOccupied, electrified):findRoute()
end

---Returns a pathfinder between the two given tiles in the given mode, the same for planning (`:canReach()`) and for routing (`:pathfindTiles()`).
---@private
---@param tile1 Tile The tile to start from.
---@param tile2 Tile The tile to get to.
---@param mode PathMode The mode of the dispatching.
---@param ignoreOccupied boolean? Whether track occupancy should be ignored.
---@param electrified boolean? Whether the path goes only over electrified tracks.
---@return Pathfinder
function Schematic:newPathfinder(tile1, tile2, mode, ignoreOccupied, electrified)
	local pathfinder = Pathfinder(tile1, tile2)
	pathfinder:setMode(mode)
	pathfinder:setIgnoreOccupied(ignoreOccupied == true)
	pathfinder:setElectrified(electrified == true)
	return pathfinder
end

---Sets the given route: reserves all tracks, sets all switches and displays a clear signal on the semaphores, itinerary by itinerary.
---Returns `true` if all itineraries have been successfully dispatched, `false` otherwise, the number of itineraries which have been
---dispatched, and what has kept the first one which has not from being dispatched (see `Itinerary:getProblem()`).
---For a route asked for by hand, given with what it leads to, the client is told what keeps the rest of the route from being set
---(see `:reportRouteProblems()`); for the routes of the dispatchers, it is only written to the log, as they wait for their routes often.
---@param route Route The route to be set.
---@param byHandTo string? What the route asked for by hand leads to, e.g. the track ID, for the client.
---@return boolean, integer, ItineraryProblem?
function Schematic:setRoute(route, byHandTo)
	local dispatched = 0
	for i, itinerary in ipairs(route.itineraries) do
		-- Itineraries are dispatched in order until the first one which cannot be dispatched,
		-- so that the dispatched part always starts where the train is. The rest starts on the semaphore where that part ends.
		local problem = itinerary:getProblem()
		if problem then
			if byHandTo then
				self:reportRouteProblems(assert(route:getStartSemaphore()), byHandTo, route:from(i):getProblems(), dispatched > 0 and itinerary.semaphore or nil)
			else
				_Log.write(string.format("Route from %s not set: %s", itinerary.semaphore, problem.text), Severity.INFO)
			end
			return false, dispatched, problem
		end
		itinerary:dispatch()
		-- A new route from the semaphore: it is no longer for the train the route before has been set for, see `SetRoutes`.
		_Obj.setRoutes:forget(itinerary.semaphore)
		_Obj.trainLights:onRouteSet(itinerary.semaphore, itinerary.pc2)
		dispatched = dispatched + 1
	end
	return true, dispatched
end

---Tells the client what keeps the route asked for by hand from the given semaphore to the given target from being set: the problems
---in the notification, or only their number if there are more than three, and each of them highlighted on this schematic.
---@param from string What the route starts from, e.g. the semaphore ID.
---@param to string What the route leads to, e.g. the track ID.
---@param problems ItineraryProblem[] The problems, see `Route:getProblems()`.
---@param upTo string? The semaphore up to which the route has been set, if it has been set in part.
function Schematic:reportRouteProblems(from, to, problems, upTo)
	local reason = #problems > 3 and Message("route.obstacles", {count = #problems}) or nil
	if not reason then
		local texts = {}
		for i, problem in ipairs(problems) do
			table.insert(texts, problem.text)
		end
		reason = #texts > 0 and Message.list(texts, "; ") or Message("route.wayTaken")
	end
	local message = upTo and Message("route.setUpTo", {from = from, to = to, upTo = upTo, reason = reason})
		or Message("route.notSet", {from = from, to = to, reason = reason})
	_Com:notify(message, NotificationColor.RED, Severity.INFO)
	for i, problem in ipairs(problems) do
		for j, tile in ipairs(problem.tiles) do
			_Com:highlightTile(self.shortcut, tile.x, tile.y, Protocol.HighlightType.PROBLEM)
		end
	end
end

---Returns `true` if the schematic can find a path between all tiles in this order.
---All provided tiles must be a part of this schematic.
---@param tiles Tile[] A list of tiles to find a path through.
---@param mode PathMode The mode of the dispatching: whether to display a train or a shunting signal.
---@param head TrainHead? Where the front of the train is, if the train is on the first tile's track. Restricts the start of the path like in `:pathfind()`.
---@param allowReverse boolean? If the direction of the train is known, whether it can start backwards.
---@param electrified boolean? Whether the train takes its power from the overhead line, so that the path goes only over electrified tracks.
---@return boolean
function Schematic:doesPathExist(tiles, mode, head, allowReverse, electrified)
	self:say(string.format("Checking whether path exists between the following tiles: %s", _StrTileList(tiles)), Severity.DEBUG)
	if #tiles == 2 and tiles[1].warpID and tiles[2].warpID and not head then
		-- Try a more general example by using the index, which knows also whether an electric train can go that way.
		local routingInfo = self.index:getRoutingInfo(tiles[1].warpID, tiles[2].warpID)
		local result = routingInfo and routingInfo.traversable and (not electrified or routingInfo.electrified) or false
		self:say(string.format("The answer is: %s!", result and "yes" or "no"), Severity.DEBUG)
		return result
	end
	-- Custom list of tiles - do it on the fly.
	-- TODO: Caching?
	for i = 1, #tiles - 1 do
		local tile1 = tiles[i]
		local tile2 = tiles[i + 1]
		-- The direction of the train matters only where it is now.
		local startHead = i == 1 and head or nil
		if not self:canReach(tile1.trackID, tile2.trackID, mode, true, startHead, allowReverse, electrified) then
			self:say(string.format("No path found between %s and %s! The answer is: no!", tile1:getLocation(), tile2:getLocation()), Severity.DEBUG)
			return false
		end
	end
	self:say("The answer is: yes!", Severity.DEBUG)
	return true
end

---Sends an information about this schematic to the log.
---@param text string The message to be written.
---@param severity LogSeverity The message severity.
function Schematic:say(text, severity)
	_Log.write(string.format("%s: %s", self.shortcut, text), severity)
end

return Schematic