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
---A train of a circulation which starts on a parking track is taken for parked there, and goes to the platform the same way, see `:startParked()`.
---
---TODO: The real model (see the memory of the project): the parking tracks of the carriers, a technical timetable to a parking station,
---and the locomotives going to their own tracks or being swapped.
---@class Parking : RunAround
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, plan: ParkingPlan, backAt: Time?): Parking
local Parking = RunAround:derive("Parking")

---How many seconds to wait before setting a route, so that the driver has taken the new timetable, or changed the cab.
local ROUTE_DELAY = 20
---How many seconds to wait before trying the way back again, when it is not free.
local RETRY_DELAY = 30
---The least time the train stays parked, in seconds: a shorter stay is not worth the moves.
Parking.MIN_STAY = 10 * 60
---How many minutes before the start of its next timetable the train comes back, at random within them: a train which will need its locomotive
---run around it at the platform comes back earlier, as the run-around takes time. The cab change before the move back comes on top of them.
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

---Returns when the train goes back before the given departure: the minutes of `BACK_LEAD`, at random, and the time of the cab change before
---the move back, as the train moves only after it.
---@param departure Time When the train departs from the platform.
---@param runAround boolean Whether the train will need its locomotive run around it at the platform.
---@param cabChange integer How many seconds the cab change before the move back takes, 0 if there is none (see `TrainTracker:getCabChangeTime()`).
---@return Time
function Parking.getBackAt(departure, runAround, cabChange)
	local lead = runAround and Parking.BACK_LEAD_RUN_AROUND or Parking.BACK_LEAD
	return departure - (_Random:int(lead.min, lead.max) * 60 + cabChange)
end

---Returns the track of the given station which a train standing on the given parking track goes to before its departure from that station:
---the given track of the station, or with none given, the first one of its tracks, in the order of their numbers, which shunting moves can go to.
---Returns `nil` if there is none on the schematic.
---@param schematic Schematic The schematic of the parking track.
---@param station string The name of the station.
---@param stationTrack string? The number of the track of the station the train departs from.
---@return string?
function Parking.findPlatform(schematic, station, stationTrack)
	local stationData = schematic.index.stations[station]
	if not stationData then
		return nil
	end
	local numbers = stationTrack and {tostring(stationTrack)} or _Utils.tableGetSortedKeys(stationData.tracks)
	for i, number in ipairs(numbers) do
		local tile = stationData.tracks[number]
		if tile and tile.trackID and schematic:getPathTarget(tile.trackID, PathMode.SHUNT) then
			return tile.trackID
		end
	end
	return nil
end

---Creates a parking of the train standing on the given track. Call `:start()` then.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train stands on, the platform it comes back to.
---@param timetableID string The timetable of the train.
---@param plan ParkingPlan The plan, see `Parking.plan()`.
---@param backAt Time? When the train goes back. Not given for a train which already stands on its parking track, see `:startParked()`.
function Parking:new(schematic, trackID, timetableID, plan, backAt)
	RunAround.new(self, schematic, trackID, timetableID, false)
	self.plan = plan
	---When the train goes back, once it is known.
	---@type Time?
	self.backAt = backAt
	---When the train departs from the platform, for a train which already stands on its parking track, see `:startParked()`.
	---@type Time?
	self.departure = nil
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

---Writes a message about this parking to the log, and optionally to the client: of a train taken to the platform from the parking track
---it stands on from the start of its circulation (see `:startParked()`), or else of a parking from the platform.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function Parking:say(text, color)
	local message = self.departure
		and Message("parking.fromStart", {train = self.timetableID, parking = self.plan.parkingTrack, track = self.trackID, text = text})
		or Message("parking.message", {train = self.timetableID, track = self.trackID, text = text})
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
	self:say(Message("parking.planned", {parking = self.plan.parkingTrack, time = assert(self.backAt):str()}), NotificationColor.GREEN)
end

---Starts the parking of a train which already stands on its parking track (see `Parking.plan()`, its start is not used), e.g. one of a circulation
---starting there (see `Circulations:startCirculation()`): it goes to the platform before the given departure from there, as a parked train does
---(see `BACK_LEAD`), facing either way. When is found once the train tracker knows which way the train faces, see `:planBack()`.
---@param departure Time When the train departs from the platform.
function Parking:startParked(departure)
	self.state = "parked"
	self.departure = departure
	self.backAt = nil
end

---Finds when the train of `:startParked()` goes back, once the train tracker knows which way it faces: its front, or the track it goes towards
---from the end of the tracks, e.g. from a buffer stop (see `TrainTracker:getTowards()`). It goes back as a parked train, earlier if it will need
---its locomotive run around it, as it cannot be driven from the end leading it to the platform (see `TrainTracker:canLead()`), and earlier by its cab change,
---if it makes one (see `Parking.getBackAt()`), but now at the latest.
---@private
function Parking:planBack()
	local head = _Obj.trainTracker:getHead(self.timetableID)
	local changeDirection = false
	if head and head.track == self.plan.parkingTrack and head.tile then
		local trackInfo = assert(self.schematic.index:getTrack(self.plan.parkingTrack))
		changeDirection = self.schematic:getSemaphoreTileAhead(trackInfo, head) == nil
		self.arrival = head
	elseif _Obj.trainTracker:getTowards(self.timetableID) then
		-- At the end of the tracks, facing the only way off them.
		self.arrival = {track = self.plan.parkingTrack}
	else
		return
	end
	local canLead = changeDirection and _Obj.trainTracker:canReverse(self.timetableID) or _Obj.trainTracker:canLead(self.timetableID)
	local cabChange = changeDirection and _Obj.trainTracker:getCabChangeTime(self.timetableID) or 0
	local backAt = Parking.getBackAt(assert(self.departure), canLead == false, cabChange)
	self.backAt = backAt:getInt() > _CurrentTime:getInt() and backAt or _CurrentTime
	self:say(Message("parking.startWaits", {time = self.backAt:str()}))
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
		if not move.routeSet and self.state == "back" and self:isBackWithoutRoute() then
			-- The driver has not waited for the signal, e.g. driving as a train, so that the route cannot be set any longer: the train is back.
			_Log.write(string.format("Train %s has come back to %s before its route has been set", self.timetableID, self.trackID), Severity.ERROR)
			self:stopWatching(move)
			self:arriveBack()
			return
		end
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
	elseif self.state == "parked" and not self.backAt then
		if _CurrentTime then
			self:planBack()
		end
	elseif self.state == "parked" and _CurrentTime and _CurrentTime:getInt() >= self.backAt:getInt() and _Ticks >= (self.routeAllowedAt or 0) then
		self:goBack()
	end
end

---Returns the semaphore from which the train standing on its parking track as given goes back to the platform, and whether it changes its direction
---for it, or `nil` if there is no free way. A parked train has come there and goes back the other way (see `:findWayBackTo()`), while the one
---of `:startParked()` may face either way: it goes on the way it faces if it can, also from the end of the tracks, where its front is not known
---(see `:planBack()`), and otherwise the other way.
---@private
---@param head TrainHead Where the front of the train is.
---@return Tile?, boolean
function Parking:findWayBack(head)
	if not self.departure then
		return self:findWayBackTo(self.plan.parkingTrack, head, self.trackID), true
	end
	local trackInfo = self.schematic.index:getTrack(self.plan.parkingTrack)
	local target = self.schematic:getPathTarget(self.trackID, PathMode.SHUNT)
	if not trackInfo or not target then
		return nil, false
	end
	local ahead = head.tile and self.schematic:getSemaphoreTileAhead(trackInfo, head)
	local tiles = {ahead}
	for i, semaphore in ipairs(trackInfo.semaphores) do
		local tile = self.schematic.index:getSemaphore(semaphore.id)
		if tile and tile ~= ahead then
			table.insert(tiles, tile)
		end
	end
	for i, tile in ipairs(tiles) do
		if self:findPath(tile, target) then
			return tile, head.tile ~= nil and tile ~= ahead
		end
	end
	return nil, false
end

---Returns whether the train has come back to the platform from its parking track, which it has left, before the route of the move back
---has been set.
---@private
---@return boolean
function Parking:isBackWithoutRoute()
	local head = _Obj.trainTracker:getHead(self.timetableID)
	local parkingTrack = _Obj:getTrack(self.plan.parkingTrack)
	return head ~= nil and head.track == self.trackID and parkingTrack ~= nil and not parkingTrack.occupied
end

---Starts the move back to the platform, if its way is free; otherwise it is tried again later, and the client is told once.
---@private
function Parking:goBack()
	local head = _Obj.trainTracker:getHead(self.timetableID) or self.arrival
	local track = _Obj:getTrack(self.trackID)
	local start, changeDirection = nil, false
	if head and head.track == self.plan.parkingTrack and track and not track.occupied then
		start, changeDirection = self:findWayBack(head)
	end
	if not start then
		self.routeAllowedAt = _Ticks + RETRY_DELAY
		if not self.toldNoWayBack then
			self.toldNoWayBack = true
			self:say(Message(self.departure and "parking.noWay" or "parking.noWayBack", {track = self.trackID}), NotificationColor.ORANGE)
		end
		return
	end
	if changeDirection and not self:changeDirection(self.plan.parkingTrack) then
		return
	end
	self.state = "back"
	self.current = {start = start.semaphoreID, target = self.trackID, tracks = {}, passed = {}, routeSet = false, done = false}
	self.routeAllowedAt = _Ticks + ROUTE_DELAY + self:getCabChangeDelay()
	self:say(self.departure and Message("parking.startGoing") or Message("parking.back", {track = self.trackID}))
end

---Ends the parking with the train back at the platform: its driver waits for the signals of the dispatcher, and a train which cannot be driven
---from its front end gets its locomotive run around it.
---@private
function Parking:arriveBack()
	self.state = "done"
	if not self:sendCommand(self.trackID, "Wait_for_orders", 0, 0) then
		return
	end
	self:say(Message(self.departure and "parking.startDone" or "parking.done"), NotificationColor.GREEN)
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
