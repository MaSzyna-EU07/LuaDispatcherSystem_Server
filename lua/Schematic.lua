local TileGrid = require("lua.core.TileGrid")
local SchematicIndex = require("lua.core.SchematicIndex")
local Dispatcher = require("lua.Dispatcher.Dispatcher")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local TrackFollowerSwitchPolicy = require("lua.core.Pathfinder.TrackFollowerSwitchPolicy")
local Speed = require("lua.core.Enums.Speed")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Protocol = require("lua.core.Protocol")
local Message = require("lua.core.Message")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHolds = require("lua.Dispatcher.TrackHolds")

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

---Lights the substitute signal (Sz) by hand on the semaphore of the first given tile, for the way to the second given tile, as the dispatcher
---has asked: the way is found and set as for Sz (see `TileGrid:pathfindSubstitute()`), over occupied tracks and forced switches, and held
---instead of reserved (see `SubstituteWays`). The way is held for the train of this dispatcher whose front stands in front of the semaphore,
---if it fits the plan of that train, which takes it as its route (see `DispatcherTrain:fitSubstituteRoute()`); for the dispatcher otherwise.
---The client is told what keeps the way from being set, like for a route by hand (see `:setRoute()`).
---@param tile Tile The tile of the semaphore.
---@param target Tile The tile the way leads to.
function Schematic:lightSubstituteByHand(tile, target)
	local from, to = tile.semaphoreID or tile:getLocation(), target.trackID or target:getLocation()
	local semaphore = tile:getSemaphore()
	if not semaphore or semaphore:findDisplayedSpeed(Speed.SZ) ~= Speed.SZ then
		_Com:notify(Message("route.substituteCannotShow", {semaphore = from}), NotificationColor.RED)
		return
	end
	local train = self.dispatcher:getTrainInFrontOf(tile)
	local route = train and self:pathfindSubstitute(tile, target, train:getHolderKey())
	local fit = route and assert(train):fitSubstituteRoute(route, target.trackID)
	if not fit then
		train, route = nil, self:pathfindSubstitute(tile, target, TrackHold.getKey(TrackHoldHolder.DISPATCHER, TrackHolds.DISPATCHER_ID))
	end
	if not route then
		_Com:notify(Message("route.noTrainRoute", {from = from, to = to}), NotificationColor.RED)
		return
	end
	local _, dispatched = self:setRoute(route, to)
	if train and fit and dispatched > 0 then
		train:takeSubstituteRoute(route, dispatched, fit)
	end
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
	-- A semaphore of the route may show Sz only until the semaphores after it have been set: only one which still shows it then
	-- has its route taken as a way past Sz.
	if _Obj.substituteWays then
		_Obj.substituteWays:defer()
	end
	local success, dispatched, problem = self:dispatchItineraries(route, byHandTo)
	if _Obj.substituteWays then
		_Obj.substituteWays:resume()
	end
	return success, dispatched, problem
end

---Dispatches the itineraries of the given route, see `:setRoute()`.
---@private
---@param route Route The route to be set.
---@param byHandTo string? What the route asked for by hand leads to, for the client.
---@return boolean, integer, ItineraryProblem?
function Schematic:dispatchItineraries(route, byHandTo)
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
		if _Obj.substituteWays then
			_Obj.substituteWays:onRouteSet(itinerary)
		end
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

return Schematic