local RunAround = require("lua.RunAround")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local Time = require("lua.core.Time")

---Parks a train of a circulation with a long layover on a parking track of its station (see `Tile.parkingTrack`), so that it does not block
---the platform, and takes it back there before its next timetable starts. This is the simple way: the whole train goes there and back
---in the shunting mode, its locomotive pulling or pushing it.
---
---The train has been given its next timetable while standing at the platform, with the mark of the run-around at its station (`@`), so that
---its driver goes on shunting and does not look at the W4 of the station, and does not uncouple the locomotive either, as the driver has stopped
---before (see `ReturnTimetables:issue()`). A shunting signal (Ms2) then moves the whole train. Going the other way than it has come, the driver
---changes the cab first (`Change_direction`). Back at the platform, the driver waits for orders (`Wait_for_orders`), so that the next signal
---of the dispatcher, a train one, makes them drive as a train again; a train which cannot be driven from its front end then, e.g. a locomotive
---which has pushed its cars back, gets its locomotive run around it (see `RunAround`).
---
---TODO: The real model (see the memory of the project): the parking tracks of the carriers, a technical timetable to a parking station,
---and the locomotives going to their own tracks or being swapped.
---@class Parking : RunAround
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, plan: ParkingPlan, backAt: Time): Parking
local Parking = RunAround:derive("Parking")

---How many seconds to wait before setting a route, so that the driver has taken the new timetable, or changed the cab.
local ROUTE_DELAY = 20
---How many seconds to wait before trying the way back again, when it is not free.
local RETRY_DELAY = 30
---The least time the train stays parked, in seconds: a shorter stay is not worth the moves.
Parking.MIN_STAY = 10 * 60
---How many minutes before the start of its next timetable the train comes back, at random within them: a train which will need its locomotive
---run around it at the platform comes back earlier, as the run-around takes time.
Parking.BACK_LEAD = {min = 5, max = 10}
Parking.BACK_LEAD_RUN_AROUND = {min = 20, max = 30}

---A plan of parking a train: the parking track, the semaphore of the move there, and whether the train changes its direction before it.
---@alias ParkingPlan {parkingTrack: string, start: string, changeDirection: boolean}

---Returns whether the given parking track may take the given train: it is a parking track of nobody or of the carrier of the train,
---it is free and not taken by another parking, it is long enough for the train, if both lengths are known, and it has a shunting target.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param carrier string? The carrier of the train.
---@param length number? The length of the train, in metres.
---@return boolean
function Parking.canTake(schematic, trackID, carrier, length)
	local data = schematic.index:getTrack(trackID)
	local track = _Obj:getTrack(trackID)
	if not data or not data.parking or not track or track.occupied or _Obj:isParkingTaken(trackID) then
		return false
	end
	if data.carrier and data.carrier ~= carrier then
		return false
	end
	local trackLength = _MapIndex:getTrackLength(trackID)
	if length and trackLength and length > trackLength then
		return false
	end
	return schematic:getPathTarget(trackID, PathMode.SHUNT) ~= nil
end

---Returns the plan of parking the given train standing on the given track: the first parking track it can go to and come back from,
---in the order of the IDs of the tracks, going on the way it stands if it can, and otherwise the other way. Returns `nil` if there is none.
---@param schematic Schematic The schematic.
---@param trackID string The track the train stands on.
---@param timetableID string The timetable ID of the train, as the train tracker knows it.
---@param carrier string? The carrier of the train.
---@return ParkingPlan?
function Parking.plan(schematic, trackID, timetableID, carrier)
	local head = _Obj.trainTracker:getHead(timetableID)
	local trackInfo = schematic.index:getTrack(trackID)
	local platformTarget = schematic:getPathTarget(trackID, PathMode.SHUNT)
	if not head or head.track ~= trackID or not head.tile or not trackInfo or not platformTarget then
		return nil
	end
	-- The semaphore in front of the train first, and then the ones behind it, going the other way.
	local ahead = schematic:getSemaphoreTileAhead(trackInfo, head)
	local starts = {}
	if ahead then
		table.insert(starts, {tile = ahead, changeDirection = false})
	end
	for i, semaphore in ipairs(trackInfo.semaphores) do
		local tile = schematic.index:getSemaphore(semaphore.id)
		if tile and tile ~= ahead then
			table.insert(starts, {tile = tile, changeDirection = true})
		end
	end
	local length = _Obj.trainTracker:getLength(timetableID)
	local finder = Parking(schematic, trackID, timetableID, {parkingTrack = "", start = "", changeDirection = false}, Time({s = 0}))
	for i, parkingTrack in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if parkingTrack ~= trackID and Parking.canTake(schematic, parkingTrack, carrier, length) then
			local target = assert(schematic:getPathTarget(parkingTrack, PathMode.SHUNT))
			for j, start in ipairs(starts) do
				local path = finder:findPath(start.tile, target)
				local arrival = path and finder:getArrival(path, parkingTrack)
				if arrival and finder:findWayBackTo(parkingTrack, arrival, trackID) then
					return {parkingTrack = parkingTrack, start = start.tile.semaphoreID, changeDirection = start.changeDirection}
				end
			end
		end
	end
	return nil
end

---Returns the minutes before the start of the next timetable when the train comes back, at random, see `BACK_LEAD`.
---@param runAround boolean Whether the train will need its locomotive run around it at the platform.
---@return integer
function Parking.getBackLead(runAround)
	local lead = runAround and Parking.BACK_LEAD_RUN_AROUND or Parking.BACK_LEAD
	return _Random:int(lead.min, lead.max)
end

---Creates a parking of the train standing on the given track. Call `:start()` then.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train stands on, the platform it comes back to.
---@param timetableID string The timetable of the train.
---@param plan ParkingPlan The plan, see `Parking.plan()`.
---@param backAt Time When the train goes back.
function Parking:new(schematic, trackID, timetableID, plan, backAt)
	RunAround.new(self, schematic, trackID, timetableID, false)
	self.plan = plan
	self.backAt = backAt
	---@type "planned"|"out"|"parked"|"back"|"done"
	self.state = "planned"
	---The move under way, see `RunAroundMove`.
	---@type RunAroundMove?
	self.current = nil
	---Where the train has arrived on the parking track, once it has.
	---@type TrainHead?
	self.arrival = nil
	---When the route of the current move can be set, or the way back tried again, as `_Ticks`.
	---@type integer?
	self.routeAllowedAt = nil
	---Whether the client has been told that the way back is not free.
	self.toldNoWayBack = false
end

---Returns the track the parking takes, see `Objects:isParkingTaken()`.
---@return string
function Parking:getParkingTrack()
	return self.plan.parkingTrack
end

---Writes a message about this parking to the log, and optionally to the client.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function Parking:say(text, color)
	local message = Message("parking.message", {train = self.timetableID, track = self.trackID, text = text})
	_Log.write(tostring(message), color == NotificationColor.RED and Severity.ERROR or Severity.INFO)
	if color then
		_Com:notify(message, color)
	end
end

---Returns the semaphore on the given track behind a train arrived there as given, from which it can go back to the given track,
---or `nil` if there is none.
---@param trackID string The track the train is on.
---@param arrival TrainHead Where the train has arrived on it.
---@param backTrack string The track to go back to.
---@return Tile?
function Parking:findWayBackTo(trackID, arrival, backTrack)
	local target = self.schematic:getPathTarget(backTrack, PathMode.SHUNT)
	if not target then
		return nil
	end
	for i, start in ipairs(self:getSemaphoresBehind(trackID, arrival)) do
		if self:findPath(start, target) then
			return start
		end
	end
	return nil
end

---Starts the parking: the move to the parking track, after the driver has taken the new timetable, or changed the cab.
function Parking:start()
	self.state = "out"
	self.current = {start = self.plan.start, target = self.plan.parkingTrack, tracks = {}, passed = {}, routeSet = false, done = false}
	if self.plan.changeDirection and not self:changeDirection(self.trackID) then
		return
	end
	self.routeAllowedAt = _Ticks + ROUTE_DELAY + self:getCabChangeDelay()
	self:say(Message("parking.planned", {parking = self.plan.parkingTrack, time = self.backAt:str()}), NotificationColor.GREEN)
end

---Tells the driver to change the cab, standing on the given track. Returns whether it has been told.
---@private
---@param trackID string The track the train stands on.
---@return boolean
function Parking:changeDirection(trackID)
	self.cabChangeDelay = _Obj.trainTracker:startCabChange(self.timetableID)
	return self:sendCommand(trackID, "Change_direction", 0, 0)
end

---Returns how many seconds the cab change told last takes, 0 if none has been told.
---@private
---@return integer
function Parking:getCabChangeDelay()
	local delay = self.cabChangeDelay or 0
	self.cabChangeDelay = nil
	return delay
end

---Returns whether the parking has finished: the train is back at the platform, or the parking has been stopped.
---@return boolean
function Parking:isDone()
	return self.state == "done"
end

---Advances the parking. Called every second.
function Parking:update()
	if self.state == "out" or self.state == "back" then
		local move = assert(self.current)
		if not move.routeSet then
			if _Ticks >= self.routeAllowedAt then
				self:setRoute(move)
			end
			return
		end
		if not self:isMoveDone(move) then
			return
		end
		self:stopWatching(move)
		if self.state == "out" then
			self.state = "parked"
			self.arrival = _Obj.trainTracker:getHead(self.timetableID)
			self:say(Message("parking.parked", {parking = self.plan.parkingTrack, time = self.backAt:str()}))
		else
			self:arriveBack()
		end
	elseif self.state == "parked" and _CurrentTime and _CurrentTime:getInt() >= self.backAt:getInt() and _Ticks >= (self.routeAllowedAt or 0) then
		self:goBack()
	end
end

---Starts the move back to the platform, if its way is free; otherwise it is tried again later, and the client is told once.
---@private
function Parking:goBack()
	local head = _Obj.trainTracker:getHead(self.timetableID) or self.arrival
	local track = _Obj:getTrack(self.trackID)
	local start = head and head.track == self.plan.parkingTrack and track and not track.occupied and self:findWayBackTo(self.plan.parkingTrack, head, self.trackID)
	if not start then
		self.routeAllowedAt = _Ticks + RETRY_DELAY
		if not self.toldNoWayBack then
			self.toldNoWayBack = true
			self:say(Message("parking.noWayBack", {track = self.trackID}), NotificationColor.ORANGE)
		end
		return
	end
	if not self:changeDirection(self.plan.parkingTrack) then
		return
	end
	self.state = "back"
	self.current = {start = start.semaphoreID, target = self.trackID, tracks = {}, passed = {}, routeSet = false, done = false}
	self.routeAllowedAt = _Ticks + ROUTE_DELAY + self:getCabChangeDelay()
	self:say(Message("parking.back", {track = self.trackID}))
end

---Ends the parking with the train back at the platform: its driver waits for the signals of the dispatcher, and a train which cannot be driven
---from its front end gets its locomotive run around it.
---@private
function Parking:arriveBack()
	self.state = "done"
	if not self:sendCommand(self.trackID, "Wait_for_orders", 0, 0) then
		return
	end
	self:say(Message("parking.done"), NotificationColor.GREEN)
	if _Obj.trainTracker:canLead(self.timetableID) == false then
		self.runAroundNeeded = true
	end
end

---Stops the parking, e.g. when its train is gone. The routes which have been set stay.
function Parking:stop()
	if (self.state == "out" or self.state == "back") and self.current then
		self:stopWatching(self.current)
	end
	self.state = "done"
end

---Sets the route of the given move, or as much of it as possible. The rest is tried again on the next update.
---@private
---@param move RunAroundMove The move.
function Parking:setRoute(move)
	local startTile = self.schematic.index:getSemaphore(move.start)
	local target = self.schematic:getPathTarget(move.target, PathMode.SHUNT)
	local electric = _Obj.trainTracker:isElectric(self.timetableID) == true
	local route = startTile and target and self.schematic:pathfindTiles(startTile, target, PathMode.SHUNT, false, electric)
	if not route then
		return
	end
	local success, dispatched = self.schematic:setRoute(route)
	for i = 1, dispatched do
		for trackID, _ in pairs(route.itineraries[i].tracks) do
			self:watch(move, trackID)
		end
	end
	if success then
		move.routeSet = true
		if self.state == "out" then
			self:say(Message("parking.out", {parking = move.target}))
		end
	elseif dispatched > 0 then
		-- Continue from the semaphore where the dispatched part ends.
		move.start = route.itineraries[dispatched + 1].semaphore
	end
end

return Parking
