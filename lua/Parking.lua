local RunAround = require("lua.RunAround")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local Time = require("lua.core.Time")
local Track = require("lua.Track")

---Parks a train of a circulation with a long layover on a parking track of its station (see `Tile.parkingTrack`), so that it does not block
---the platform, and takes it back there before its next timetable starts. This is the simple way: the whole train goes there and back
---in the shunting mode, its locomotive pulling or pushing it.
---
---The train goes to the parking track with its timetable finished, as its driver then goes on shunting (MaSzyna `TController::OrdersInit()`):
---it is told to wait for a shunting signal (`Shunt -2 0`, see `Track.SHUNTING_WAIT`), and a shunting signal (Ms2) then moves the whole train.
---Going the other way than it has come, the driver changes the cab first (`Change_direction`). As the driver has dropped the name of the finished
---timetable, the commands go to its vehicle (see `:findDriver()`), which is looked for again once the driver has left it, e.g. the driver
---of a multiple unit going to its other end to change the cab. On the parking track, the train gets its next timetable to go to its first
---station as a shunting move (see `Track.SHUNTING_START_SPEED`), and from then on it is a train standing on its parking track, as the one
---of a circulation starting there (see `:startParked()`): it goes back to the platform before its departure, and its driver drives as a train
---from the W4 of the station on, waiting there for the departure. The mark of the run-around at the station (`@`) is not used for it, as it makes
---the driver of a multiple unit change the cab at that W4. A train which cannot be driven from its front end then, e.g. a locomotive which has
---pushed its cars back, gets its locomotive run around it (see `RunAround`): only such a train has the mark in its timetable.
---
---TODO: The real model (see the memory of the project): the parking tracks of the carriers, a technical timetable to a parking station,
---and the locomotives going to their own tracks or being swapped.
---@class Parking : RunAround
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, plan: ParkingPlan, backAt: Time?, timetable: ParkingTimetable?): Parking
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

---The next timetable of a train parked from the platform, given to it on the parking track (see `ReturnTimetables:issue()`): its data, its start,
---the vehicle with the driver, as last found (see `Parking:findDriver()`), the ID of the finished timetable, which the train tracker knows the train by
---until then, and the circulation, if any.
---@alias ParkingTimetable {data: table, start: Time, driver: TDynamicObject*, previousID: string, circulation: string?}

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
---@param timetableID string The timetable of the train: the next one, for a train with its timetable finished.
---@param plan ParkingPlan The plan, see `Parking.plan()`.
---@param backAt Time? When the train goes back. Not given for a train which already stands on its parking track, see `:startParked()`.
---@param timetable ParkingTimetable? The next timetable of the train, given to it on the parking track.
function Parking:new(schematic, trackID, timetableID, plan, backAt, timetable)
	RunAround.new(self, schematic, trackID, timetableID, false)
	self.plan = plan
	---When the train goes back, once it is known.
	---@type Time?
	self.backAt = backAt
	---When the train goes back, as it has been planned and told, see `:planBack()`.
	---@type Time?
	self.plannedBackAt = backAt
	---The next timetable of the train, until it has been given, see `:giveTimetable()`.
	---@type ParkingTimetable?
	self.next = timetable
	---When the train departs from the platform, once it has its next timetable.
	---@type Time?
	self.departure = nil
	---Whether the train stands on its parking track from the start of its circulation, see `:startParked()`.
	self.fromStart = false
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
	---When the next timetable is given again after it has not been taken, as `_Ticks`.
	---@type integer?
	self.timetableRetryAt = nil
	---Whether the client has been told that the next timetable has not been taken.
	self.toldNotTaken = false
	---Whether the train departs from the platform, as it could not leave it by the time it would have come back, see `:giveTimetable()`.
	self.staysAtPlatform = false
	---How many seconds the cab change told last takes, see `:changeDirection()`.
	---@type integer?
	self.cabChangeDelay = nil
	---Whether the train back at the platform needs its locomotive run around it, see `:arriveBack()`.
	self.runAroundNeeded = false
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
	local message = self.fromStart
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

---Returns the ID of the timetable the train tracker knows the train by: the finished one, until the train has its next timetable.
---@private
---@return string
function Parking:getTrainID()
	return self.next and self.next.previousID or self.timetableID
end

---Returns the vehicle with the driver of the train with its timetable finished: the one found last, if the driver is still in it, or else the only
---vehicle with a driver on the tracks of the train (see `TrainTracker:findNamelessDriver()`), or on the given track, which only this train
---stands on, e.g. its parking track. The driver of a multiple unit changing the cab goes to the vehicle at its other end. Returns `nil`
---if the driver is not found.
---@private
---@param trackID string? The track only this train stands on.
---@return TDynamicObject*?
function Parking:findDriver(trackID)
	local next = assert(self.next)
	if _API:trainGetName(next.driver) then
		return next.driver
	end
	local driver = _Obj.trainTracker:findNamelessDriver(next.previousID)
	if not driver and trackID then
		driver = _Obj:assertGetTrack(trackID):findDriver()
	end
	if driver then
		_Log.write(string.format("Parking of %s: the driver of %s found in another vehicle", self.timetableID, next.previousID), Severity.INFO)
		next.driver = driver
	end
	return driver
end

---Sends a command to the driver, see `RunAround:sendCommand()`: to its vehicle, while the train has its timetable finished, as the driver has
---dropped its name then (see `:findDriver()`). A driver who is not found stops the parking.
---@protected
---@param trackID string The track the train is on.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function Parking:sendCommand(trackID, str, num1, num2)
	if not self.next then
		return RunAround.sendCommand(self, trackID, str, num1, num2)
	end
	local driver = self:findDriver()
	if not driver then
		local problem = Message("track.noDriverOf", {train = self.next.previousID, track = trackID})
		self:say(Message("parking.cannotSend", {command = string.format("%s %s %s", str, num1, num2), problem = problem}), NotificationColor.RED)
		self:stop()
		return false
	end
	_Log.write(string.format("%s: Sending command to the driver of %s: %s %s %s", trackID, self.next.previousID, str, num1, num2), Severity.INFO)
	_API:dynobjCommand(driver, {str = str, num1 = num1, num2 = num2})
	return true
end

---Starts the parking: the move to the parking track, after the driver has been told to wait for the signal, or changed the cab.
function Parking:start()
	self.state = "out"
	self.current = {start = self.plan.start, target = self.plan.parkingTrack, tracks = {}, passed = {}, routeSet = false, done = false}
	if self.next then
		local wait = Track.SHUNTING_WAIT
		local sent = self:sendCommand(self.trackID, wait.str, wait.num1, wait.num2)
		if not sent then
			return
		end
	end
	if self.plan.changeDirection then
		local told = self:changeDirection(self.trackID)
		if not told then
			return
		end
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
	self.fromStart = true
end

---Gives the train standing on its parking track its next timetable, to go to the platform as a shunting move (see `Track:setTimetable()`),
---and tells the client: from then on it is known by it, and goes back as a train standing there, see `:planBack()`. Where its front is
---is known from the finished timetable, if the train tracker has followed it there, or else from the move there (see `:getArrivalFrom()`),
---as the tracker does not follow a driver without a timetable name. A timetable which has not been taken is given again
---after `RETRY_DELAY`, and the client is told once. A train which has not left the platform by the time it would have come back gets it there
---instead, as a train which is not parked (see `ReturnTimetables:issue()`), and the parking ends.
---@private
---@param onPlatform boolean? Whether the train still stands at the platform.
function Parking:giveTimetable(onPlatform)
	local next = assert(self.next)
	local track = _Obj:assertGetTrack(onPlatform and self.trackID or self.plan.parkingTrack)
	local tracker = _Obj.trainTracker
	local previous = tracker:getHead(next.previousID)
	local driver = self:findDriver(track.id)
	local given, reason = false, Message("track.noDriverOf", {train = next.previousID, track = track.id})
	if driver then
		given, reason = track:setTimetable(self.timetableID, next.data, next.start, driver, not onPlatform)
	end
	if not given then
		self.timetableRetryAt = _Ticks + RETRY_DELAY
		if not self.toldNotTaken then
			self.toldNotTaken = true
			self:say(Message("parking.timetableNotTaken", {number = self.timetableID, track = track.id, reason = tostring(reason)}), NotificationColor.RED)
		end
		return
	end
	local message = Message(next.circulation and "return.goesOn" or "return.goesBack", {train = next.previousID, number = self.timetableID, time = next.start:str()})
	_Log.write(tostring(message), Severity.INFO)
	_Com:notify(message, NotificationColor.GREEN)
	tracker:forgetTrain(next.previousID)
	_Obj.trainLights:forget(next.previousID)
	local from = previous and previous.track == track.id and previous.from or (not onPlatform and self:getArrivalFrom())
	if from then
		tracker:setHead(self.timetableID, track, from)
	end
	self.next = nil
	self.departure = next.start
	self.backAt = nil
	if onPlatform then
		self.state = "done"
		if next.data.stations[1].runAround then
			-- The driver has stopped there before, without the mark of the run-around: the locomotive is uncoupled by a command.
			_Obj:startRunAround(track, true)
		end
	end
end

---Returns the track of the move to the parking track which the train has entered the parking track from, so that its front, leading it there,
---is on the parking track and has come from that track, or `nil` if it is not known.
---@private
---@return string?
function Parking:getArrivalFrom()
	local move = self.current
	if not move or move.target ~= self.plan.parkingTrack then
		return nil
	end
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(move.tracks)) do
		if trackID ~= move.target and self.schematic.index:getBoundary(trackID, move.target) then
			return trackID
		end
	end
	return nil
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
	-- Not with `and`/`or`: a train which cannot be driven the other way (`false`) would be taken for one which can lead.
	local canLead
	if changeDirection then
		canLead = _Obj.trainTracker:canReverse(self.timetableID)
	else
		canLead = _Obj.trainTracker:canLead(self.timetableID)
	end
	local cabChange = changeDirection and _Obj.trainTracker:getCabChangeTime(self.timetableID) or 0
	-- A train parked from the platform keeps the time it has been told.
	local backAt = self.plannedBackAt or Parking.getBackAt(assert(self.departure), canLead == false, cabChange)
	self.backAt = backAt:getInt() > _CurrentTime:getInt() and backAt or _CurrentTime
	if self.fromStart then
		self:say(Message("parking.startWaits", {time = self.backAt:str()}))
	else
		self:say(Message("parking.parked", {parking = self.plan.parkingTrack, time = self.backAt:str()}))
	end
end

---Tells the driver to change the cab, standing on the given track. Returns whether it has been told.
---@private
---@param trackID string The track the train stands on.
---@return boolean
function Parking:changeDirection(trackID)
	self.cabChangeDelay = _Obj.trainTracker:startCabChange(self:getTrainID())
	return self:sendCommand(trackID, "Change_direction", 0, 0)
end

---Returns how many seconds the cab change told last takes, 0 if none has been told, and forgets it.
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
	if self.staysAtPlatform or (self.state == "parked" and self.next) then
		-- The next timetable, not taken before.
		if _Ticks >= (self.timetableRetryAt or 0) then
			self:giveTimetable(self.staysAtPlatform)
		end
		return
	end
	if self.state == "out" or self.state == "back" then
		local move = assert(self.current)
		if not move.routeSet and self.state == "back" and self:isBackWithoutRoute() then
			-- The driver has not waited for the signal, e.g. driving as a train, so that the route cannot be set any longer: the train is back.
			_Log.write(string.format("Train %s has come back to %s before its route has been set", self.timetableID, self.trackID), Severity.ERROR)
			self:stopWatching(move)
			self:arriveBack()
			return
		end
		if not move.routeSet and self.next and _CurrentTime and _CurrentTime:getInt() >= assert(self.backAt):getInt() then
			-- No way to the parking track all the time: the train departs from the platform.
			self:say(Message("parking.notGone"), NotificationColor.ORANGE)
			self:stopWatching(move)
			self.staysAtPlatform = true
			self:giveTimetable(true)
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
			-- The way back is found once the train has its next timetable, see `:planBack()`.
			self.state = "parked"
			if self.next then
				self:giveTimetable()
			end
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
---for it, or `nil` if there is no free way. The train goes on the way it faces if it can, also from the end of the tracks, where its front
---is not known (see `:planBack()`), and otherwise the other way, as a train parked from the platform, which has come there.
---@private
---@param head TrainHead Where the front of the train is.
---@return Tile?, boolean
function Parking:findWayBack(head)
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
			self:say(Message(self.fromStart and "parking.noWay" or "parking.noWayBack", {track = self.trackID}), NotificationColor.ORANGE)
		end
		return
	end
	if changeDirection and not self:changeDirection(self.plan.parkingTrack) then
		return
	end
	self.state = "back"
	self.current = {start = start.semaphoreID, target = self.trackID, tracks = {}, passed = {}, routeSet = false, done = false}
	self.routeAllowedAt = _Ticks + ROUTE_DELAY + self:getCabChangeDelay()
	self:say(self.fromStart and Message("parking.startGoing") or Message("parking.back", {track = self.trackID}))
end

---Ends the parking with the train back at the platform, and gets the locomotive run around the train (see `Objects:updateParkings()`) if its timetable
---has the mark of the run-around at the station, as decided when the timetable has been issued (see `ReturnTimetables:issue()`): its driver uncouples
---the locomotive at the W4 then, also when it leads the train there, e.g. back from a parking track behind it. A train which cannot be driven
---from its front end gets it too: without the mark, the client is told why it cannot be done (see `Objects:startRunAround()`).
---The driver is not told anything: having gone there as a shunting move, they drive as a train from the W4 of the station on, and wait there
---for the departure (see `Track.SHUNTING_START_SPEED`), while a command now would stop the train short of the W4, as it may still be moving.
---@private
function Parking:arriveBack()
	self.state = "done"
	self:say(Message(self.fromStart and "parking.startDone" or "parking.done"), NotificationColor.GREEN)
	local timetable = _Obj:getTimetable(self.timetableID)
	local marked = timetable ~= nil and timetable:hasRunAroundAt(timetable.currentStation)
	self.runAroundNeeded = marked or _Obj.trainTracker:canLead(self.timetableID) == false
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
	local electric = _Obj.trainTracker:isElectric(self:getTrainID()) == true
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
