local ShuntingJob = require("lua.Shunting.ShuntingJob")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHold = require("lua.core.TrackHold")

---Parks a train of a circulation with a long layover on a parking track of its station (see `Tile.parkingTrack`), so that it does not block
---the platform, and takes it back there before its next timetable starts. This is the simple way: the whole train goes there and back
---in the shunting mode, its locomotive pulling or pushing it.
---
---The train goes to the parking track with its timetable finished, as its driver then goes on shunting (MaSzyna `TController::OrdersInit()`):
---it is told to wait for a shunting signal (`Shunt -2 0`, see `TrainCommands.SHUNTING_WAIT`), and a shunting signal (Ms2) then moves the whole train.
---Going the other way than it has come, the driver changes the cab first (`Change_direction`). Where the train cannot go to the parking track
---or back straight, e.g. Mińsk Mazowiecki track 1 to tracks 3 to 9, it goes through a track it changes its direction on
---(see `ShuntingJob.findReversal()`), long enough for it. As the driver has dropped the name of the finished
---timetable, the commands go to its vehicle (see `:findDriver()`), which is looked for again once the driver has left it, e.g. the driver
---of a multiple unit going to its other end to change the cab. On the parking track, the train gets its next timetable to go to its first
---station as a shunting move (see `TrainCommands.SHUNTING_START_SPEED`), and from then on it is a train standing on its parking track, as the one
---of a circulation starting there (see `:startParked()`): it goes back to the platform before its departure, and its driver drives as a train
---from the W4 of the station on, waiting there for the departure. The parking ends there, and the dispatcher of the station makes a new plan
---of the train: a train standing the wrong way, or which cannot be driven from its front end, e.g. a locomotive which has pushed its cars back,
---gets its locomotive run around it (see `DispatcherTrain.runAroundOn`).
---
---When the straight way back is taken, the train waits for it if it is expected to be free soon, and in time for its departure. Otherwise it goes
---to another free track of its station, and departs from there (see `:findOtherPlatform()`), or, with none, back through a track it changes
---its direction on. See `:findWay()`.
---
---The train of a circulation which has finished its last timetable is parked too (see `ReturnTimetables:parkAtEnd()`), and stays on its parking
---track until the session ends, holding it: it gets no next timetable and does not go back (see `ParkingTimetable.final`).
---
---TODO: The real model (see the memory of the project): the parking tracks of the carriers, a technical timetable to a parking station,
---and the locomotives going to their own tracks or being swapped.
---
---The states of a parking:
--- - `planned`: created, see `:start()`,
--- - `out`: the train goes to its parking track,
--- - `timetable`: the train is on its parking track, and gets its next timetable there, see `:giveTimetable()`,
--- - `planning`: the train is on its parking track, and when it goes back is found once the train tracker knows which way it faces,
---   see `:planBack()`; a train standing there from the start of its circulation starts here, see `:startParked()`,
--- - `parked`: the train waits on its parking track to go back,
--- - `back`: the train goes back to the platform,
--- - `platform`: the train has not left the platform by the time it would have come back, and gets its next timetable there,
--- - `stays`: the train has finished its circulation, and stays on its parking track until the session ends,
--- - `done`: the train is back at the platform, or has stayed there, or the parking has been stopped.
---@class Parking : ShuntingJob
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, plan: ParkingPlan, backAt: Time?, timetable: ParkingTimetable?): Parking
local Parking = ShuntingJob:derive("Parking")

Parking.CANNOT_SEND = "parking.cannotSend"
Parking.NOT_SET_OFF = "parking.notSetOff"
Parking.STANDING = "parking.standing"
---How many seconds to wait before trying the way back again, when it is not free.
local RETRY_DELAY = 30
---How many seconds the train may wait for the straight way back, as far as it can be told, before it goes another way, see `Parking:waitsTooLong()`.
local WAIT_LIMIT = 5 * 60
---How many seconds before its departure the train has to set off back at the latest: it does not wait for the straight way any longer then.
local LATEST_BACK = 3 * 60
---How many seconds after the departure of the train no other train may need the track it goes to instead of its own one, see
---`Parking:findOtherPlatform()`: it may leave late.
local OTHER_PLATFORM_MARGIN = 5 * 60
---The least time the train stays parked, in seconds: a shorter stay is not worth the moves.
Parking.MIN_STAY = 10 * 60
---How many minutes before the start of its next timetable the train comes back, at random within them: a train which will need its locomotive
---run around it at the platform comes back earlier, as the run-around takes time. The cab change before the move back comes on top of them.
Parking.BACK_LEAD = {min = 5, max = 10}
Parking.BACK_LEAD_RUN_AROUND = {min = 20, max = 30}

---A plan of parking a train: the parking track, the semaphore of the move there, whether the train changes its direction before it, and the track
---it changes its direction on on the way, if it does (see `ShuntingJob.findReversal()`). A train standing on its parking track already
---(see `:startParked()`) has only the parking track.
---@alias ParkingPlan {parkingTrack: string, start: string?, changeDirection: boolean?, turn: ShuntingTurn?}

---The next timetable of a train parked from the platform, given to it on the parking track (see `ReturnTimetables:issue()`): its data, its start,
---the vehicle with the driver, as last found (see `Parking:findDriver()`), the ID of the finished timetable, which the train tracker knows the train by
---until then, the circulation, if any, and the carrier of the train, whose parking tracks it may take. A train which has finished its circulation
---(`final`) has no next timetable: no data and no start. It may have left cars behind it on its track (`leavesCars`, see `Parking.findPlan()`).
---@alias ParkingTimetable {data: table?, start: Time?, driver: TDynamicObject*, previousID: string, circulation: string?, carrier: string?, final: boolean?, leavesCars: boolean?}

---Returns whether the given parking track may take the given train: it is a parking track of nobody or of the carrier of the train,
---it is free and not held by the dispatcher (see `TrackHolds`), e.g. for another parking, it is long enough for the train, if both lengths
---are known, and it has a shunting target. A track without an isolated circuit in the simulator (see `MapIndex:hasSimCircuit()`) takes none,
---as the train would never be seen there.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param carrier string? The carrier of the train.
---@param length number? The length of the train, in meters.
---@return boolean
function Parking.canTake(schematic, trackID, carrier, length)
	local data = schematic.index:getTrack(trackID)
	local track = _Obj:getTrack(trackID)
	if not data or not data.parking or not track or track.occupied or _Obj:getTrackHold(trackID) then
		return false
	end
	if data.carrier and data.carrier ~= carrier or _MapIndex:hasSimCircuit(trackID) == false then
		return false
	end
	local trackLength = _MapIndex:getTrackLength(trackID)
	if length and trackLength and length > trackLength then
		return false
	end
	return schematic:getPathTarget(trackID, PathMode.SHUNT) ~= nil
end

---Returns the plan of parking the given train standing on the given track: the first parking track it can go to and come back from
---(only go to, for a train which has finished its circulation, as it does not come back), in the order of the IDs of the tracks, going on
---the way it stands if it can, and otherwise the other way. A parking track the train goes to straight is taken first; otherwise one it goes to
---through a track it changes its direction on (see `ShuntingJob.findReversal()`). Returns `nil` if there is none.
---@param schematic Schematic The schematic.
---@param trackID string The track the train stands on.
---@param timetableID string The timetable ID of the train, as the train tracker knows it.
---@param carrier string? The carrier of the train.
---@param except table<string, true>? The parking tracks not to be taken.
---@param final boolean? Whether the train has finished its circulation, so that it does not come back.
---@param accept (fun(parkingTrack: string, arrival: TrainHead, leads: boolean): boolean)? Tells whether the train can be parked on the given
---track, arriving there as given, the end leading it being its front as it stands now (`leads`), or its rear; any one is taken without it.
---@param leavesCars boolean? Whether cars stay behind the train on its track: it can only go on the way it stands, and not back through that track.
---@return ParkingPlan?
function Parking.findPlan(schematic, trackID, timetableID, carrier, except, final, accept, leavesCars)
	local head = _Obj.trainTracker:getHead(timetableID)
	if not head or head.track ~= trackID or not head.tile or not schematic:getPathTarget(trackID, PathMode.SHUNT) then
		return nil
	end
	-- The semaphore in front of the train first, and then the ones behind it, going the other way.
	local starts = {}
	for i, start in ipairs(ShuntingJob.getStarts(schematic, trackID, head)) do
		if start.ahead or not leavesCars then
			table.insert(starts, start)
		end
	end
	local length = _Obj.trainTracker:getLength(timetableID)
	-- Only over the electrified tracks for an electric train, see `ShuntingJob.findPath()`.
	local electrified = _Obj.trainTracker:isElectric(timetableID) == true
	local candidates = {}
	for i, parkingTrack in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if parkingTrack ~= trackID and not (except and except[parkingTrack]) and Parking.canTake(schematic, parkingTrack, carrier, length) then
			table.insert(candidates, parkingTrack)
		end
	end
	for i, parkingTrack in ipairs(candidates) do
		local target = assert(schematic:getPathTarget(parkingTrack, PathMode.SHUNT))
		for j, start in ipairs(starts) do
			local path = ShuntingJob.findPath(electrified, start.tile, target)
			local arrival = path and ShuntingJob.getArrival(path, parkingTrack)
			if arrival and (final or Parking.canComeBack(schematic, electrified, parkingTrack, arrival, trackID, timetableID, length))
				and (not accept or accept(parkingTrack, arrival, start.ahead)) then
				return {parkingTrack = parkingTrack, start = start.tile.semaphoreID, changeDirection = not start.ahead}
			end
		end
	end
	for i, parkingTrack in ipairs(candidates) do
		for j, start in ipairs(starts) do
			local turn = ShuntingJob.findReversal(schematic, electrified, start.tile, trackID, parkingTrack, TrackHoldHolder.PARKING, timetableID, nil, not leavesCars, length)
			local turnStart = turn and schematic.index:getSemaphore(turn.start)
			local _, arrival = nil, nil
			if turnStart then
				_, arrival = ShuntingJob.findMove(schematic, electrified, turnStart, parkingTrack, true)
			end
			-- Having changed its direction, the other end leads.
			if turn and arrival and (final or Parking.canComeBack(schematic, electrified, parkingTrack, arrival, trackID, timetableID, length))
				and (not accept or accept(parkingTrack, arrival, not start.ahead)) then
				return {parkingTrack = parkingTrack, start = start.tile.semaphoreID, changeDirection = not start.ahead, turn = turn}
			end
		end
	end
	return nil
end

---Returns whether the train arriving on the given parking track as given can come back from there to the given track: straight, the way it has
---come (see `ShuntingJob.findReturn()`), or through a track it changes its direction on (see `ShuntingJob.findReversal()`).
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param parkingTrack string The parking track.
---@param arrival TrainHead Where the train arrives on it.
---@param backTrack string The track it comes back to.
---@param timetableID string The timetable ID of the train, as the train tracker knows it.
---@param length number? The length of the train, in meters, if known.
---@return boolean
function Parking.canComeBack(schematic, electrified, parkingTrack, arrival, backTrack, timetableID, length)
	if ShuntingJob.findReturn(schematic, electrified, parkingTrack, arrival, backTrack) then
		return true
	end
	for i, start in ipairs(ShuntingJob.getStarts(schematic, parkingTrack, arrival)) do
		if ShuntingJob.findReversal(schematic, electrified, start.tile, parkingTrack, backTrack, TrackHoldHolder.PARKING, timetableID, nil, true, length) then
			return true
		end
	end
	return false
end

---Returns whether a shunting move of a train standing on the given track as given could go to the given track at all, were every track free:
---straight, or through a track it changes its direction on, long enough for the train, if both lengths are known.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param trackID string The track the train stands on.
---@param head TrainHead Where the front of the train is.
---@param targetTrack string The track to go to.
---@param length number? The length of the train, in meters, if known.
---@return boolean
function Parking.isWayPossible(schematic, electrified, trackID, head, targetTrack, length)
	local target = schematic:getPathTarget(targetTrack, PathMode.SHUNT)
	if not target then
		return false
	end
	local starts = ShuntingJob.getStarts(schematic, trackID, head)
	for i, start in ipairs(starts) do
		if ShuntingJob.findPath(electrified, start.tile, target, true) then
			return true
		end
	end
	for i, via in ipairs(ShuntingJob.getShuntingTracks(schematic, {[trackID] = true, [targetTrack] = true})) do
		local viaLength = _MapIndex:getTrackLength(via)
		if not (length and viaLength and length > viaLength) then
			for j, start in ipairs(starts) do
				local _, arrival = ShuntingJob.findMove(schematic, electrified, start.tile, via, true)
				if arrival then
					for k, turn in ipairs(ShuntingJob.getStarts(schematic, via, arrival)) do
						if not turn.ahead and ShuntingJob.findPath(electrified, turn.tile, target, true) then
							return true
						end
					end
				end
			end
		end
	end
	return false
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
	for i, track in ipairs(schematic.index:getStationTracks(station)) do
		local trackID = track.tile.trackID
		local wanted = not stationTrack or track.number == tostring(stationTrack)
		if wanted and trackID and schematic:getPathTarget(trackID, PathMode.SHUNT) then
			return trackID
		end
	end
	return nil
end

---Returns whether a train standing on the given track of the given schematic departs from there as the train of a timetable with the given
---first station, without going to another track first: the track is one of that station, and the timetable gives no track there, or that one,
---e.g. track 3 of a freight train, which is a parking track too.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param first table The first station of the timetable data.
---@return boolean
function Parking.departsFrom(schematic, trackID, first)
	local trackInfo = schematic.index:getTrack(trackID)
	if not trackInfo or trackInfo.stationID ~= first.name then
		return false
	end
	if not first.track then
		return true
	end
	local given = schematic.index:getStationTile(first.name, tostring(first.track))
	return given ~= nil and given.trackID == trackID
end

---Creates a parking of the train standing on the given track. Call `:start()` then.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train stands on, the platform it comes back to.
---@param timetableID string The timetable of the train: the next one, for a train with its timetable finished, or the finished one, for a train
---which has finished its circulation.
---@param plan ParkingPlan The plan, see `Parking.findPlan()`.
---@param backAt Time? When the train goes back. Not given for a train which already stands on its parking track, see `:startParked()`,
---nor for one which has finished its circulation, as it does not go back.
---@param timetable ParkingTimetable? The next timetable of the train, given to it on the parking track.
function Parking:new(schematic, trackID, timetableID, plan, backAt, timetable)
	ShuntingJob.new(self, schematic, trackID, timetableID)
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
	---See the class description.
	---@type "planned"|"out"|"timetable"|"planning"|"parked"|"back"|"platform"|"stays"|"done"
	self.state = "planned"
	---Where the train has arrived on the parking track, once it has.
	---@type TrainHead?
	self.arrival = nil
	---Whether the client has been told that the way back is not free, and that the schematic has no way back at all.
	self.toldNoWayBack = false
	self.toldNoWayAtAll = false
	---The track the train has been parked from, or is to depart from: `trackID` is another one once the train goes to another track
	---of its station instead, see `:findOtherPlatform()`.
	self.plannedPlatform = trackID
	---Since when the train has waited for its way back, as `_Ticks`.
	---@type integer?
	self.waitsForWaySince = nil
	---When the next timetable is given again after it has not been taken, as `_Ticks`.
	---@type integer?
	self.timetableRetryAt = nil
	---Whether the client has been told that the next timetable has not been taken.
	self.toldNotTaken = false
	---The parking tracks the dispatcher has released for this parking, so that it does not take them again, see `:onHoldReleased()`.
	---@type table<string, true>
	self.released = {}
end

---Returns the track the parking takes, held for it (see `:holdParkingTrack()`).
---@return string
function Parking:getParkingTrack()
	return self.plan.parkingTrack
end

---Returns who the tracks are held for by this parking, see `ShuntingJob:getHolder()`.
---@return TrackHoldHolder, string
function Parking:getHolder()
	return TrackHoldHolder.PARKING, self.timetableID
end

---Holds the parking track for this parking, until it has finished (see `TrackHolds`), so that no other move takes it.
function Parking:holdParkingTrack()
	self:holdTrack(self.plan.parkingTrack, TrackHoldReason.PARKING)
end

---Goes on without the given parking track, which the dispatcher has released, see `Objects:releaseTrackByHand()`: a train which has not left
---the platform yet takes another parking track, if one can take it, or else stays at the platform and gets its next timetable there.
---A train which is going there or stands there goes on, as it is, and the client is told.
---@param trackID string The track.
function Parking:onHoldReleased(trackID)
	if trackID ~= self.plan.parkingTrack then
		-- The track the train goes back to instead of its own one: its move there goes on, as a move to its own track, which is not held.
		return
	end
	local move = self.current
	if self.state == "stays" then
		-- The train stays where it is; the track is not kept for it any longer.
		self:say(Message("parking.holdGone", {parking = trackID}), NotificationColor.ORANGE)
		self.state = "done"
		return
	end
	if self.state ~= "out" or not move or move.routeSet or self.turned or not self.next then
		self:say(Message("parking.holdGone", {parking = trackID}), NotificationColor.ORANGE)
		return
	end
	self:stopWatching(move)
	self.released[trackID] = true
	local plan = Parking.findPlan(self.schematic, self.trackID, self:getTrainID(), self.next.carrier, self.released, self.next.final, nil,
		self.next.leavesCars)
	if plan then
		self.plan = plan
		self:holdParkingTrack()
		self:say(Message("parking.otherTrack", {old = trackID, parking = plan.parkingTrack}), NotificationColor.ORANGE)
		self:start()
		return
	end
	self:say(Message("parking.staysAtPlatform", {parking = trackID}), NotificationColor.ORANGE)
	if self.next.final then
		self.state = "done"
		return
	end
	self.state = "platform"
	self:giveTimetable(true)
end

---Returns the message about this parking which tells the given one: of a train taken to the platform from the parking track it stands on
---from the start of its circulation (see `:startParked()`), or else of a parking from the platform.
---@protected
---@param text Message The message.
---@return Message
function Parking:getMessage(text)
	if self.fromStart then
		return Message("parking.fromStart", {train = self.timetableID, parking = self.plan.parkingTrack, track = self.trackID, text = text})
	end
	return Message("parking.message", {train = self.timetableID, track = self.plannedPlatform, text = text})
end

---Returns the ID of the timetable the train tracker knows the train by: the finished one, until the train has its next timetable.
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
		driver = TrainCommands.findDriver(_Obj:assertGetTrack(trackID))
	end
	if driver then
		_Log.write(string.format("Parking of %s: the driver of %s found in another vehicle", self.timetableID, next.previousID), Severity.INFO)
		next.driver = driver
	end
	return driver
end

---Sends a command to the driver, see `ShuntingJob:sendCommand()`: to its vehicle, while the train has its timetable finished, as the driver has
---dropped its name then (see `:findDriver()`). A driver who is not found stops the parking.
---@protected
---@param trackID string? The track the train is on.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function Parking:sendCommand(trackID, str, num1, num2)
	if not self.next then
		return ShuntingJob.sendCommand(self, trackID, str, num1, num2)
	end
	local driver = self:findDriver()
	return self:sendToDriver(driver, self.next.previousID, trackID or self.trackID, str, num1, num2)
end

---Starts the parking: the move to the parking track, after the driver has been told to wait for the signal, or changed the cab.
function Parking:start()
	self.state = "out"
	self:startMove(assert(self.plan.start, "The plan has no move to the parking track"), self.plan.parkingTrack, self.plan.turn)
	if self.next then
		local wait = TrainCommands.SHUNTING_WAIT
		local sent = self:sendCommand(self.trackID, wait.str, wait.num1, wait.num2)
		if not sent then
			return
		end
	end
	local cabChange = 0
	if self.plan.changeDirection then
		local told = self:changeDirection(self.trackID)
		if not told then
			return
		end
		cabChange = told
	end
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + cabChange
	if self.next and self.next.final then
		self:say(Message("parking.plannedFinal", {parking = self.plan.parkingTrack}), NotificationColor.GREEN)
	else
		self:say(Message("parking.planned", {parking = self.plan.parkingTrack, time = assert(self.backAt):str()}), NotificationColor.GREEN)
	end
end

---Starts the parking of a train which already stands on its parking track (see `ParkingPlan`, without a move there), e.g. one of a circulation
---starting there (see `Circulations:startCirculation()`): it goes to the platform before the given departure from there, as a parked train does
---(see `BACK_LEAD`), facing either way. When is found once the train tracker knows which way the train faces, see `:planBack()`.
---@param departure Time When the train departs from the platform.
function Parking:startParked(departure)
	self.state = "planning"
	self.departure = departure
	self.backAt = nil
	self.fromStart = true
end

---Gives the train standing on its parking track its next timetable, to go to the platform as a shunting move (see `TrainCommands.giveTimetable()`),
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
	local given, reason = false, nil
	if driver then
		given, reason = TrainCommands.giveTimetable(track, self.timetableID, assert(next.data), assert(next.start), driver, not onPlatform)
	else
		reason = Message("track.noDriverOf", {train = next.previousID, track = track.id})
	end
	if not given then
		self.timetableRetryAt = _Ticks + RETRY_DELAY
		if not self.toldNotTaken then
			self.toldNotTaken = true
			self:say(Message("parking.timetableNotTaken", {number = self.timetableID, track = track.id, reason = tostring(reason)}), NotificationColor.RED)
		end
		return
	end
	_Obj.returnTimetables:tellGiven(next.previousID, self.timetableID, {start = assert(next.start), circulation = next.circulation})
	local from = previous and previous.track == track.id and previous.from or (not onPlatform and self:getArrivalFrom())
	if from then
		tracker:setHead(self.timetableID, track, from)
	end
	self.next = nil
	self.departure = next.start
	self.backAt = nil
	if onPlatform then
		-- The dispatcher of the station makes a new plan of the train, and has it turned, see `Objects:updateParkings()`.
		self.state = "done"
	else
		self.state = "planning"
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
	self.state = "parked"
	if self.fromStart then
		self:say(Message("parking.startWaits", {time = self.backAt:str()}))
	else
		self:say(Message("parking.parked", {parking = self.plan.parkingTrack, time = self.backAt:str()}))
	end
end

---Does nothing, see `ShuntingJob:goPastStop()`: the train coming back to the platform is to become a train at the W4 there, and a driver told to
---go on shunting at a W4 would not look at it any more. On its way to the parking track, the train has its timetable finished.
---@protected
---@param move ShuntingMove The move.
function Parking:goPastStop(move)
end

---Advances the parking. Called every second.
function Parking:update()
	if self.state == "timetable" or self.state == "platform" then
		-- The next timetable, not taken before.
		if _Ticks >= (self.timetableRetryAt or 0) then
			self:giveTimetable(self.state == "platform")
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
		if not move.routeSet and not self.turned and self.next and self.backAt and _CurrentTime and _CurrentTime:getInt() >= self.backAt:getInt() then
			-- No way to the parking track all the time: the train departs from the platform.
			self:say(Message("parking.notGone"), NotificationColor.ORANGE)
			self:stopWatching(move)
			self.state = "platform"
			self:giveTimetable(true)
			return
		end
		local arrived = self:advanceMove()
		if not arrived then
			return
		end
		if self.state == "out" and self.next and self.next.final then
			self.state = "stays"
			self:say(Message("parking.parkedFinal", {parking = self.plan.parkingTrack}), NotificationColor.GREEN)
		elseif self.state == "out" then
			-- The way back is found once the train has its next timetable, see `:planBack()`.
			self.state = "timetable"
			self:giveTimetable()
		else
			self:arriveBack()
		end
	elseif self.state == "planning" then
		if _CurrentTime then
			self:planBack()
		end
	elseif self.state == "parked" and _CurrentTime and _CurrentTime:getInt() >= assert(self.backAt):getInt() and _Ticks >= (self.routeAllowedAt or 0) then
		self:goBack()
	end
end

---The way of a train back from its parking track: the semaphore it starts from (`start`), whether the train changes its direction for it
---(`changeDirection`), the track it changes its direction on on the way, if any (`turn`), and the track it leads to (`platform`).
---@alias ParkingWay {start: Tile, changeDirection: boolean, turn: ShuntingTurn?, platform: string}

---Returns the straight way of the train standing on its parking track as given to the given track, and its path, or `nil` if there is none.
---The train goes on the way it faces if it can, also from the end of the tracks, where its front is not known (see `:planBack()`), and otherwise
---the other way, as a train parked from the platform, which has come there.
---@private
---@param head TrainHead Where the front of the train is.
---@param platform string The track to go to.
---@param ignoreOccupied boolean Whether the track occupancy is ignored.
---@return ParkingWay?, Path?
function Parking:findStraightWay(head, platform, ignoreOccupied)
	local target = self.schematic:getPathTarget(platform, PathMode.SHUNT)
	if not target then
		return nil, nil
	end
	for i, start in ipairs(ShuntingJob.getStarts(self.schematic, self.plan.parkingTrack, head)) do
		local path = ShuntingJob.findPath(self:isElectrified(), start.tile, target, ignoreOccupied)
		if path then
			return {start = start.tile, changeDirection = head.tile ~= nil and not start.ahead, platform = platform}, path
		end
	end
	return nil, nil
end

---Returns the way of the train standing on its parking track as given to its platform through a track it changes its direction on
---(see `ShuntingJob.findReversal()`), the way it faces first, as `:findStraightWay()`, or `nil` if there is no free one.
---@private
---@param head TrainHead Where the front of the train is.
---@return ParkingWay?
function Parking:findWayThroughTurn(head)
	local length = _Obj.trainTracker:getLength(self.timetableID)
	for i, start in ipairs(ShuntingJob.getStarts(self.schematic, self.plan.parkingTrack, head)) do
		local turn = ShuntingJob.findReversal(self.schematic, self:isElectrified(), start.tile, self.plan.parkingTrack, self.trackID, TrackHoldHolder.PARKING, self.timetableID, nil, true, length)
		if turn then
			return {start = start.tile, changeDirection = head.tile ~= nil and not start.ahead, turn = turn, platform = self.trackID}
		end
	end
	return nil
end

---Returns the way the train standing on its parking track as given goes back now, or `nil` if it waits: straight to its platform, if that way
---is free. If it is taken, the train waits for it, unless it would wait too long (see `:waitsTooLong()`): then it goes to another track of its station
---(see `:findOtherPlatform()`), or, with none, through a track it changes its direction on. Where no straight way leads to its platform at all,
---the way through such a track is the usual one, and is taken first.
---@private
---@param head TrainHead Where the front of the train is.
---@return ParkingWay?
function Parking:findWay(head)
	local free = not _Obj:assertGetTrack(self.trackID).occupied
	local way = free and self:findStraightWay(head, self.trackID, false) or nil
	if way then
		return way
	end
	local _, path = self:findStraightWay(head, self.trackID, true)
	if not path then
		way = free and self:findWayThroughTurn(head) or nil
		if way then
			return way
		end
	end
	local tooLong = self:waitsTooLong(path)
	if not tooLong then
		return nil
	end
	return self:findOtherPlatform(head) or (path and free and self:findWayThroughTurn(head)) or nil
end

---Returns whether the train, whose way back is taken, would wait for it too long: it is expected to be free only in `WAIT_LIMIT` or later
---(see `Dispatcher:getTimeUntilFree()`), or less than `LATEST_BACK` before the departure of the train, or the train has waited for
---`WAIT_LIMIT` already, whatever has been expected.
---@private
---@param path Path? The straight way to its platform, if there is one; otherwise only the platform itself is known to be taken.
---@return boolean
function Parking:waitsTooLong(path)
	self.waitsForWaySince = self.waitsForWaySince or _Ticks
	if _Ticks - self.waitsForWaySince >= WAIT_LIMIT then
		return true
	end
	local dispatcher, holder = self.schematic.dispatcher, self:getHolderKey()
	local wait = dispatcher:getTimeUntilFree(self.trackID, holder)
	if path then
		for i, node in ipairs(path) do
			local trackID = node.tile.trackID
			if trackID and trackID ~= self.plan.parkingTrack then
				wait = math.max(wait, dispatcher:getTimeUntilFree(trackID, holder))
			end
		end
	end
	return wait >= WAIT_LIMIT or _CurrentTime:getInt() + wait > assert(self.departure):getInt() - LATEST_BACK
end

---Returns the way of the train standing on its parking track as given to another track of the station of its platform, which it departs from instead,
---or `nil` if there is none: a free track the train fits on, with a platform if its own one has a platform (as for a train coming in, see
---`DispatcherTrain:findRouteToAlternativeTrack()`), which a straight way leads to now, the way of its timetable leads on from, and which no other
---train needs until the train has left it. The track drawn nearest to its own one is taken first, and of the ones as near, one at random.
---@private
---@param head TrainHead Where the front of the train is.
---@return ParkingWay?
function Parking:findOtherPlatform(head)
	local index = self.schematic.index
	local trackInfo = index:getTrack(self.trackID)
	local timetable = _Obj:getTimetable(self.timetableID)
	if not trackInfo or not trackInfo.stationID or not timetable then
		return nil
	end
	local tracks = index:getStationTracks(trackInfo.stationID)
	local needsPlatform = false
	for i, track in ipairs(tracks) do
		needsPlatform = needsPlatform or (track.tile.trackID == self.trackID and track.platform ~= nil)
	end
	local length = _Obj.trainTracker:getLength(self.timetableID)
	---@type {tile: Tile, trackID: string, distance: number, shuffled: integer}[]
	local candidates = {}
	for i, stationTrack in ipairs(tracks) do
		local trackID = stationTrack.tile.trackID
		local track = trackID and _Obj:getTrack(trackID)
		if trackID and track and trackID ~= self.trackID and trackID ~= self.plan.parkingTrack and (not needsPlatform or stationTrack.platform)
			and track:isClear() and not TrackHold.isOthers(_Obj:getTrackHold(trackID), self:getHolderKey()) then
			local trackLength = _MapIndex:getTrackLength(trackID)
			if not (length and trackLength and length > trackLength) then
				table.insert(candidates, {tile = stationTrack.tile, trackID = trackID, distance = index:getTrackDistance(self.trackID, trackID), shuffled = 0})
			end
		end
	end
	_Random:derive("other_platform", self.timetableID, self.trackID):shuffle(candidates)
	for i, candidate in ipairs(candidates) do
		candidate.shuffled = i
	end
	table.sort(candidates, function(a, b)
		if a.distance ~= b.distance then
			return a.distance < b.distance
		end
		return a.shuffled < b.shuffled
	end)
	local within = math.max(0, assert(self.departure):getInt() - _CurrentTime:getInt()) + OTHER_PLATFORM_MARGIN
	for i, candidate in ipairs(candidates) do
		local way = self:findStraightWay(head, candidate.trackID, false)
		local exitTile = way and _Obj.circulations.findExitFrom(self.schematic, candidate.trackID, self.timetableID, timetable.data)
		if exitTile and self.schematic:doesPathExist({candidate.tile, exitTile}, PathMode.TRAIN, nil, nil, self:isElectrified())
			and not self.schematic.dispatcher:getTrainNeedingTrack(candidate.trackID, {[self.timetableID] = true}, within) then
			return way
		end
	end
	return nil
end

---Returns the number of the station track the train goes to instead of its own one, to depart from there (see `:findOtherPlatform()`), or `nil`
---if it goes to its own one. The plan of its dispatcher has its own one until the train is there.
---@return string?
function Parking:getOtherStationTrack()
	local trackInfo = self.trackID ~= self.plannedPlatform and self.schematic.index:getTrack(self.trackID)
	if trackInfo then
		for i, tile in ipairs(trackInfo.tiles) do
			if tile.stationTrack then
				return tile.stationTrack
			end
		end
	end
	return nil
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

---Starts the move back to the platform, or to another track of its station (see `:findWay()`), if its way is free; otherwise it is tried again
---later, and the client is told once. That other track is held for the train, so that no other train takes it meanwhile.
---@private
function Parking:goBack()
	local head = _Obj.trainTracker:getHead(self.timetableID) or self.arrival
	local way = head and head.track == self.plan.parkingTrack and self:findWay(head) or nil
	if not way then
		self.routeAllowedAt = _Ticks + RETRY_DELAY
		if head and head.track == self.plan.parkingTrack
			and not Parking.isWayPossible(self.schematic, self:isElectrified(), self.plan.parkingTrack, head, self.trackID, _Obj.trainTracker:getLength(self.timetableID)) then
			-- Not a way taken for a while: the schematic has none at all.
			if not self.toldNoWayAtAll then
				self.toldNoWayAtAll = true
				self:say(Message("parking.noWayAtAll", {parking = self.plan.parkingTrack, track = self.trackID}), NotificationColor.RED)
			end
		elseif not self.toldNoWayBack then
			self.toldNoWayBack = true
			self:say(Message(self.fromStart and "parking.noWay" or "parking.noWayBack", {track = self.trackID}), NotificationColor.ORANGE)
		end
		return
	end
	if way.platform ~= self.trackID then
		self:holdTrack(way.platform, TrackHoldReason.PARKING)
		self.trackID = way.platform
		self:say(Message("parking.otherPlatform", {planned = self.plannedPlatform, track = self.trackID}), NotificationColor.ORANGE)
	end
	local cabChange = 0
	if way.changeDirection then
		local told = self:changeDirection(self.plan.parkingTrack)
		if not told then
			return
		end
		cabChange = told
	end
	self.state = "back"
	self:startMove(assert(way.start.semaphoreID), self.trackID, way.turn)
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + cabChange
	self:say(self.fromStart and Message("parking.startGoing") or Message("parking.back", {track = self.trackID}))
end

---Ends the parking with the train back at the platform: the dispatcher of the station makes a new plan of the train (see `Objects:updateParkings()`),
---and has its locomotive run around it if it stands the wrong way, or cannot be driven from its front end (see `DispatcherTrain.runAroundOn`),
---e.g. as the locomotive leads the train there back from a parking track behind it. Having gone there as a shunting move, the driver drives
---as a train from the W4 of the station on, and waits there for the departure (see `TrainCommands.SHUNTING_START_SPEED`): the locomotive
---is uncoupled only once the train stands (see `RunAround`).
---@private
function Parking:arriveBack()
	self.state = "done"
	self:say(Message(self.fromStart and "parking.startDone" or "parking.done"), NotificationColor.GREEN)
end

---Executed once the whole route of the given move has been set.
---@protected
---@param move ShuntingMove The move.
function Parking:onRouteSet(move)
	if self.afterTurn then
		self:say(Message("parking.turn", {track = move.target}))
	elseif self.state == "out" then
		self:say(Message("parking.out", {parking = move.target}))
	end
end

return Parking
