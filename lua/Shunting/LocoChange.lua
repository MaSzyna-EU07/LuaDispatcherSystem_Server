local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TimetableFile = require("lua.core.TimetableFile")
local Parking = require("lua.Shunting.Parking")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local Circulations = require("lua.Traffic.Circulations")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")

---A locomotive of a circulation of its own (see `TimetableFile.PARTS`) between its trains: it leaves the cars of the train it has come with,
---as their next timetable is not its own, waits on a locomotive track (see `Tile.locoTrack`), and comes to the cars of its next train before
---its departure. So the locomotive of a train is changed at a station ("zmiana lokomotywy").
---
---The locomotive is known by its name in the scenery (see `API:vehicleGetSceneryName()`), as a shunting locomotive is (see `ShuntingTask`):
---its driver gets a technical timetable of that name, which the train tracker follows it by, and which keeps the driver shunting, as its stations
---are not in the scenery.
---
---Cars with a long layover, or with no next timetable, do not stay at the platform (see `ReturnTimetables:parksCars()`): the locomotive takes the whole
---train to a parking track first, one it can leave after uncoupling, with the cars on its other side (see `:findCarParking()`), and leaves the cars
---there. If there is none, or its way is not free for `PARK_LIMIT`, the cars are left at the platform. The locomotive of their next timetable
---comes for them earlier, coupling at the end from which it leads the train at the platform if it can (see `LocoChange.findEnds()`), and gets
---the timetable there, and goes to the platform as a train standing on a parking track does (see `Objects:startParked()`).
---
---The states:
--- - `parking`: the train goes to the parking track its cars are left on, known by the technical timetable of the locomotive already,
--- - `uncoupling`: the train has finished its timetable (see `:startFromTrain()`); its driver, given the technical timetable and told to wait
---   for a signal, is told to uncouple the locomotive (`Shunt 0 0`) `UNCOUPLE_DELAY` later, and the move to the locomotive track starts once
---   the consist is shorter (see `RunAround:isUncoupled()`),
--- - `out`: the locomotive goes from the semaphore in front of it to the locomotive track; the cars left on their track then wait there
---   for their next timetable (see `Circulations:setCarsWaiting()`),
--- - `waiting`: the locomotive stands on the locomotive track, also from the start of its circulation (see `:startWaiting()`), until `COME_LEAD`
---   before the start of its next timetable, and until the cars of that timetable wait on their track,
--- - `coming`: the locomotive goes to the cars, coming to them through the end their next timetable leaves through, and is told to couple
---   to them, change the cab and wait as a train (`Shunt -3 -<couplers>`, see `RunAround`),
--- - `coupling`: once coupled, and once the driver has had the time to change the cab, the driver gets the next timetable, and the train
---   is led by the dispatchers from then on,
--- - `stays`: the locomotive has finished its circulation, and stays on the locomotive track until the session ends,
--- - `done`: it has its next timetable, or the moves have been stopped.
---A next timetable of the locomotive alone, without cars, is given to it on the locomotive track, from which it goes to the track of its first
---station as a train standing on a parking track does (see `Objects:startParked()`).
---@class LocoChange : ShuntingJob
---@overload fun(schematic: Schematic, trackID: string, locomotive: string, driver: TDynamicObject*, circulation: string, next: LocoChangeNext?, carrier: string?): LocoChange
local LocoChange = ShuntingJob:derive("LocoChange")

---How many seconds after the technical timetable the driver is told to uncouple the locomotive, so that the two commands do not come together.
LocoChange.UNCOUPLE_DELAY = 10
---How many minutes before the start of its next timetable the locomotive comes to the cars, at random within them: the time to couple
---and to test the brakes.
LocoChange.COME_LEAD = {min = 15, max = 25}
---How many minutes earlier than that it comes to cars on a parking track, as it takes them to the platform then; the second one if it will need
---to run around them there. If the way to an end of the cars from which it does not is still not free `PARKED_LEAD_ANY_END` earlier, it comes to any.
LocoChange.PARKED_LEAD = 20
LocoChange.PARKED_LEAD_RUN_AROUND = 30
LocoChange.PARKED_LEAD_ANY_END = 15
---How many seconds the train waits for its way to the parking track before its cars are left at the platform.
LocoChange.PARK_LIMIT = 10 * 60
---How many seconds the locomotive stands after uncoupling from the cars it has parked, before its direction is looked at, as in `ShuntingTask`.
LocoChange.PARKED_UNCOUPLED_DELAY = 10
---How many seconds to wait before looking for the way to the cars again, when it is not free.
LocoChange.RETRY_DELAY = 30
LocoChange.NOT_COUPLED = "locoChange.notCoupled"

---The next timetable of the locomotive: its number, its data, when it starts, and whether it has cars (see `Circulations:hasCars()`).
---@alias LocoChangeNext {number: string, data: table, start: Time, cars: boolean}

---Returns whether the given track of the given schematic can take a locomotive of the given carrier: a locomotive track (see `Tile.locoTrack`),
---or, if the schematic has none, a parking track of nobody or of that carrier (see `Parking.canTake()`), which is free and not held.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param carrier string? The carrier of the locomotive.
---@param anyLoco boolean Whether the schematic has a locomotive track.
---@return boolean
function LocoChange.canTake(schematic, trackID, carrier, anyLoco)
	local data = schematic.index:getTrack(trackID)
	if not data then
		return false
	end
	if not anyLoco then
		return Parking.canTake(schematic, trackID, carrier, nil)
	end
	local track = _Obj:getTrack(trackID)
	return data.loco == true and track ~= nil and not track.occupied and not _Obj:getTrackHold(trackID)
		and schematic:getPathTarget(trackID, PathMode.SHUNT) ~= nil
end

---Returns the first locomotive track of the given schematic, in the order of the IDs of the tracks, which can take a locomotive of the given
---carrier (see `LocoChange.canTake()`) and which a shunting move from the given semaphore leads to, or `nil` if there is none. A track
---the locomotive goes to straight is taken first; otherwise one it goes to through a track it changes its direction on, which is returned too
---(see `ShuntingJob.findReversal()`).
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param start Tile The semaphore the locomotive starts from.
---@param carrier string? The carrier of the locomotive.
---@param onTrack string The track the locomotive stands on.
---@param holderID string The ID of the locomotive, as the holder of the tracks.
---@param leavesTrack boolean Whether the locomotive leaves the track it stands on free, see `ShuntingJob.findReversal()`.
---@param freed string? A track the train still stands on, which will be free by then: the platform, for a locomotive leaving parked cars.
---@param twoTurns boolean? Whether it may also go there through two tracks it changes its direction on (see `ShuntingJob.findTwoReversals()`).
---@return string?, ShuntingTurn?
function LocoChange.findLocoTrack(schematic, electrified, start, carrier, onTrack, holderID, leavesTrack, freed, twoTurns)
	local anyLoco = false
	for trackID, data in pairs(schematic.index.tracks) do
		anyLoco = anyLoco or data.loco == true
	end
	local candidates = {}
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if trackID ~= onTrack and LocoChange.canTake(schematic, trackID, carrier, anyLoco) then
			local target = assert(schematic:getPathTarget(trackID, PathMode.SHUNT))
			local path = ShuntingJob.findPath(electrified, start, target, freed ~= nil)
			if path and (not freed or ShuntingJob.isPathFree(path, trackID, freed)) then
				return trackID, nil
			end
			table.insert(candidates, trackID)
		end
	end
	for i, trackID in ipairs(candidates) do
		local turn = ShuntingJob.findReversal(schematic, electrified, start, onTrack, trackID, TrackHoldHolder.SHUNTING, holderID, nil, leavesTrack)
		if turn then
			return trackID, turn
		end
	end
	if twoTurns then
		for i, trackID in ipairs(candidates) do
			local turn = ShuntingJob.findTwoReversals(schematic, electrified, start, onTrack, trackID, TrackHoldHolder.SHUNTING, holderID, nil)
			if turn then
				return trackID, turn
			end
		end
	end
	return nil, nil
end

---Returns the track next to the given one of the given schematic at the end the train of the given timetable, standing there, leaves through
---(see `Circulations.findExitFrom()`), or `nil` if it cannot be told.
---@param schematic Schematic The schematic.
---@param trackID string The track the train stands on.
---@param number string The number of the timetable.
---@param data table The timetable data.
---@return string?
function LocoChange.findLeavingEnd(schematic, trackID, number, data)
	local exitTile = Circulations.findExitFrom(schematic, trackID, number, data)
	local off = exitTile and Circulations.findWayOut(schematic, trackID, exitTile)
	if off == trackID then
		return nil
	end
	return off
end

---An end of the cars on a parking track the locomotive may couple at: the track next to it there (`through`), and whether it will have to run
---around the cars at the platform, see `LocoChange.findEnds()`.
---@alias LocoChangeEnd {through: string, runAround: boolean}

---Returns whether a locomotive coupled to the cars on the given parking track at the given end of it has to run around them at the given platform
---before it leaves with the given timetable, or `nil` if there is no way from there to the platform, whether the tracks are occupied or not.
---The way is the one the train takes then (see `Parking:findWay()`): straight, pulling the cars if it can, or pushing them, or else through
---a track it changes its direction on. Pulled there, the cars have the locomotive at the end away from the one they enter the platform through.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param carsTrack string The parking track.
---@param through string The track next to it at the end of the locomotive.
---@param platform string The platform track.
---@param leavingEnd string? The track next to the platform the timetable leaves through, if known (see `LocoChange.findLeavingEnd()`).
---@param length number? The length of the cars with the locomotive, in meters, if known.
---@return boolean?
function LocoChange.needsRunAround(schematic, electrified, carsTrack, through, platform, leavingEnd, length)
	local target = schematic:getPathTarget(platform, PathMode.SHUNT)
	if not target then
		return nil
	end
	local starts = ShuntingJob.getStarts(schematic, carsTrack, {track = carsTrack})
	local pushed = nil
	for i, start in ipairs(starts) do
		local path = ShuntingJob.findPath(electrified, start.tile, target, true)
		if path then
			if start.via == through or ShuntingJob.getFirstTrackOff(path, carsTrack) == through then
				return leavingEnd ~= nil and ShuntingJob.pathGoesThrough(path, leavingEnd)
			end
			pushed = pushed or path
		end
	end
	if pushed then
		return leavingEnd ~= nil and not ShuntingJob.pathGoesThrough(pushed, leavingEnd)
	end
	pushed = nil
	for i, via in ipairs(ShuntingJob.getShuntingTracks(schematic, {[carsTrack] = true, [platform] = true})) do
		local viaLength = _MapIndex:getTrackLength(via)
		if not (length and viaLength and length > viaLength) then
			for j, start in ipairs(starts) do
				local path, arrival = ShuntingJob.findMove(schematic, electrified, start.tile, via, true)
				local pulls = path ~= nil and (start.via == through or ShuntingJob.getFirstTrackOff(path, carsTrack) == through)
				if path and arrival and (pulls or not pushed) then
					for k, tile in ipairs(ShuntingJob.getSemaphoresBehind(schematic, via, arrival)) do
						local rest = ShuntingJob.findPath(electrified, tile, target, true)
						if rest and pulls then
							return leavingEnd ~= nil and not ShuntingJob.pathGoesThrough(rest, leavingEnd)
						end
						pushed = pushed or rest
					end
				end
			end
		end
	end
	if pushed then
		return leavingEnd ~= nil and ShuntingJob.pathGoesThrough(pushed, leavingEnd)
	end
	return nil
end

---Returns the ends of the cars on the given parking track the locomotive of the given timetable may couple at, so that it can take them
---to the given platform from there: first the ones from which it leads the train at the platform (see `LocoChange.needsRunAround()`).
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param carsTrack string The parking track.
---@param platform string The platform track.
---@param next LocoChangeNext The timetable.
---@param length number? The length of the cars with the locomotive, in meters, if known.
---@return LocoChangeEnd[]
function LocoChange.findEnds(schematic, electrified, carsTrack, platform, next, length)
	local leavingEnd = LocoChange.findLeavingEnd(schematic, platform, next.number, next.data)
	local leading, others = {}, {}
	for i, through in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if through ~= carsTrack and schematic.index:getBoundary(through, carsTrack) then
			local runAround = LocoChange.needsRunAround(schematic, electrified, carsTrack, through, platform, leavingEnd, length)
			if runAround ~= nil then
				table.insert(runAround and others or leading, {through = through, runAround = runAround})
			end
		end
	end
	for i, carsEnd in ipairs(others) do
		table.insert(leading, carsEnd)
	end
	return leading
end

---Returns whether the locomotive standing on the given track of the given schematic, in front of the given semaphore, may leave from there
---as the train of the given next timetable, without its cars: the timetable starts there, on that track or on none given, and its way out
---of the scenery goes on from that semaphore (see `Circulations.leavesThrough()`), so that the locomotive does not go back into the cars.
---@param schematic Schematic The schematic.
---@param trackID string The track the locomotive stands on.
---@param start Tile The semaphore in front of it.
---@param next LocoChangeNext? Its next timetable.
---@return boolean
function LocoChange.canLeaveFrom(schematic, trackID, start, next)
	if not next or next.cars then
		return false
	end
	if not Parking.departsFrom(schematic, trackID, next.data.stations[1]) then
		return false
	end
	return Circulations.leavesThrough(schematic, trackID, start, next.number, next.data)
end

---Creates the locomotive between its trains. Call `:startFromTrain()` or `:startWaiting()` then.
---@param schematic Schematic The schematic it is on.
---@param trackID string The track it stands on.
---@param locomotive string Its name in the scenery, also the name of its technical timetable.
---@param driver TDynamicObject* The vehicle with its driver.
---@param circulation string The ID of its circulation.
---@param next LocoChangeNext? Its next timetable, or `nil` if it has finished its circulation.
---@param carrier string? The carrier of its circulation, whose parking tracks it may take on a schematic without a locomotive track.
function LocoChange:new(schematic, trackID, locomotive, driver, circulation, next, carrier)
	ShuntingJob.new(self, schematic, trackID, locomotive)
	self.driver = driver
	self.circulation = circulation
	self.next = next
	self.carrier = carrier
	---See the class description.
	---@type "planned"|"parking"|"uncoupling"|"out"|"waiting"|"coming"|"coupling"|"stays"|"done"
	self.state = "planned"
	---The train the locomotive has come with, the track its cars are left on, and their next timetable, if they have one, while it leaves them,
	---and the track it has parked them from, if it has.
	---@type {id: string, track: string, carsNext: string?, parkedFrom: string?}?
	self.train = nil
	---The plan of parking the cars, while the train goes there, when it may start, as `_Ticks`, and the semaphore in front of the locomotive
	---at the platform, from which it leaves the cars there if they cannot be parked, see `:updateParking()`.
	---@type {plan: ParkingPlan, startAt: integer, platformStart: Tile}?
	self.carParking = nil
	---Whether the locomotive may face the cars once uncoupled, having moved the train (see `:faceOut()`), and when it has been uncoupled then,
	---as `_Ticks`.
	self.mayFaceCars = false
	---@type integer?
	self.uncoupledAt = nil
	---The semaphore of the move to the locomotive track, the track, and the track it changes its direction on, if any, while it is uncoupled;
	---`nil` for a locomotive which leaves from where it stands, see `LocoChange.canLeaveFrom()`.
	---@type {start: string, target: string, turn: ShuntingTurn?}?
	self.outPlan = nil
	---When the driver is told to uncouple the locomotive, as `_Ticks`, and whether they have been.
	---@type integer?
	self.uncoupleAt = nil
	self.uncoupleSent = false
	---How many vehicles the consist has had when the locomotive has been told to uncouple or to couple, see `:updateUncoupling()`
	---and `:updateCoupling()`.
	---@type integer?
	self.consistLength = nil
	---When the locomotive comes to the cars, once it waits on the locomotive track for them.
	---@type Time?
	self.comeAt = nil
	---The track the cars of the next timetable stand on, once the locomotive goes there.
	---@type string?
	self.carsTrack = nil
	---Whether the client has been told that there is no way to the cars, and that the next timetable has not been taken.
	self.toldNoWay = false
	self.toldNotTaken = false
	---The train standing with the cars the client has been told the locomotive waits for, see `:findTrainWithCars()`.
	---@type string?
	self.toldTrainWithCars = nil
	---The ends of the cars on a parking track it may couple at, once found, see `:getEnds()`.
	---@type {key: string, list: LocoChangeEnd[]}?
	self.ends = nil
end

---Returns the message about this locomotive which tells the given one.
---@protected
---@param text Message The message.
---@return Message
function LocoChange:getMessage(text)
	return Message("locoChange.message", {locomotive = self.timetableID, text = text})
end

---Returns who the tracks are held for by this locomotive: it, as a shunting locomotive, see `ShuntingJob:getHolder()`.
---@return TrackHoldHolder, string
function LocoChange:getHolder()
	return TrackHoldHolder.SHUNTING, self.timetableID
end

---Returns the trains the locomotive does not give way to: also the one it has come with, and the next one, whose cars it goes to, see
---`ShuntingJob:getOwnTrains()`.
---@protected
---@return table<string, true>
function LocoChange:getOwnTrains()
	local trains = ShuntingJob.getOwnTrains(self)
	if self.train then
		trains[self.train.id] = true
	end
	if self.next then
		trains[self.next.number] = true
	end
	return trains
end

---Returns whether the locomotive or its cars take the given track, see `ShuntingJob:standsOn()`: also the track it leaves its cars on, and
---the one of the cars it goes to.
---@protected
---@param trackID string The track.
---@return boolean
function LocoChange:standsOn(trackID)
	return trackID == self.trackID or trackID == self.carsTrack or ShuntingJob.standsOn(self, trackID)
end

---Goes on without the given track, which the dispatcher has released (see `Objects:releaseTrackByHand()`): the locomotive track it goes to,
---which it goes on to all the same. The client is told.
---@param trackID string The track.
function LocoChange:onHoldReleased(trackID)
	self:say(Message("parking.holdGone", {parking = trackID}), NotificationColor.ORANGE)
end

---Gives the driver the technical timetable of the locomotive, see `ShuntingJob:giveTechnicalTimetable()`.
---@private
---@return boolean, (string|Message)?
function LocoChange:giveOwnTimetable()
	return self:giveTechnicalTimetable(self.driver, "LT", "Lokomotywa")
end

---Starts leaving the cars of the train of the given finished timetable, which the locomotive has come with: the locomotive track is found
---ahead of the locomotive, at the front of the train, or at its rear, if it pushes the train (see `TrainTracker:canLead()`), so that it does not
---go back into the cars; the driver gets the technical timetable, and is told to uncouple the locomotive later (see `UNCOUPLE_DELAY`).
---Returns `false` and why if it cannot start now, e.g. as no locomotive track can take it: it is tried again later.
---@param previousID string The finished timetable.
---@param carsNext string? The next timetable of the cars, if they have one: they wait for it on their track.
---@param alone boolean Whether the locomotive has come alone, with no cars to uncouple: it goes to a locomotive track at once, or waits where
---it stands if no locomotive track can take it.
---@param cars CirculationCars? The cars, if they are to be parked first: they are left where they stand if they cannot be.
---@return boolean, Message?
function LocoChange:startFromTrain(previousID, carsNext, alone, cars)
	local tracker = _Obj.trainTracker
	local head = tracker:getHead(previousID)
	local pushes = tracker:canLead(previousID) == false
	if head and pushes then
		head = tracker:getReversedHead(previousID)
	end
	-- By the finished timetable: the locomotive is not known by its own name yet.
	local electrified = tracker:isElectric(previousID) == true
	if not head or head.track ~= self.trackID or not head.tile then
		return false, Message("runAround.directionUnknown")
	end
	local start = self.schematic:getSemaphoreTileAhead(assert(self.schematic.index:getTrack(self.trackID)), head)
	if not start then
		return false, Message("runAround.noSemaphore")
	end
	if cars and not alone and not pushes then
		local plan, outPlan = self:findCarParking(previousID, electrified, carsNext == nil, cars.carrier)
		if plan and outPlan then
			return self:startParking(previousID, carsNext, head, start, plan, outPlan)
		end
		_Log.write(string.format("Locomotive %s leaves the cars of %s on %s: there is no parking track to take them to and to leave them on", self.timetableID,
			previousID, self.trackID), Severity.INFO)
	end
	-- Its next timetable starts here, the way it faces, and its cars stay: it leaves from here, after uncoupling.
	local staysHere = not carsNext and LocoChange.canLeaveFrom(self.schematic, self.trackID, start, self.next)
	-- Come alone to cars which wait already: it goes to them at once, rather than to a locomotive track.
	local toCars = alone and self.next ~= nil and self.next.cars and _Obj.circulations:getWaitingCars(self.next.number) ~= nil
	local target, turn = nil, nil
	if not staysHere and not toCars then
		target, turn = LocoChange.findLocoTrack(self.schematic, electrified, start, self.carrier, self.trackID, self.timetableID, alone)
	end
	if not staysHere and not target and not alone then
		return false, Message("locoChange.noLocoTrack")
	end
	local given, reason = self:giveOwnTimetable()
	if not given then
		return false, Message("locoChange.timetableNotTaken", {train = self.timetableID, problem = tostring(reason)})
	end
	tracker:forgetTrain(previousID)
	_Obj.trainLights:forget(previousID)
	tracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), head.from)
	self.train = {id = previousID, track = self.trackID, carsNext = carsNext}
	if alone then
		-- Nothing to uncouple.
		self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
		if toCars then
			self:arrive(true)
			return true
		elseif not target then
			self:arrive()
			return true
		end
		self.outPlan = {start = assert(start.semaphoreID), target = target, turn = turn}
		self:holdTrack(target, TrackHoldReason.PARKING)
		self.state = "out"
		self:startMove(start.semaphoreID, target, turn)
		self:say(Message("locoChange.goesToLocoTrack", {track = self.trackID, target = target}), NotificationColor.GREEN)
		return true
	end
	self.state = "uncoupling"
	self.uncoupleAt = _Ticks + LocoChange.UNCOUPLE_DELAY
	if not target then
		self:say(Message("locoChange.uncouplesHere", {train = previousID, track = self.trackID}), NotificationColor.GREEN)
		return true
	end
	self.outPlan = {start = assert(start.semaphoreID), target = target, turn = turn}
	self:holdTrack(target, TrackHoldReason.PARKING)
	self:say(Message("locoChange.leaves", {train = previousID, track = self.trackID, target = target}), NotificationColor.GREEN)
	return true
end

---Returns the plan of taking the whole train to a parking track to leave its cars there (see `Parking.findPlan()`), and the plan of the locomotive
---leaving them for a locomotive track (see `outPlan`): the parking track must let it out at its end of the train, as the cars close the other one.
---The locomotive is at the front of the train. A parking track which it leaves through one track it changes its direction on at most is taken first,
---and otherwise one it leaves through two of them, e.g. from the dead-end side of the parking tracks. Returns `nil` if there is none.
---@private
---@param previousID string The finished timetable, which the train tracker knows the train by.
---@param electrified boolean Whether the train goes only over electrified tracks.
---@param final boolean Whether the cars have no next timetable, so that they do not come back.
---@param carrier string? The carrier of the cars.
---@return ParkingPlan?, {start: string, target: string, turn: ShuntingTurn?}?
function LocoChange:findCarParking(previousID, electrified, final, carrier)
	for i, twoTurns in ipairs({false, true}) do
		local outPlan = nil
		local plan = Parking.findPlan(self.schematic, self.trackID, previousID, carrier, nil, final, function(parkingTrack, arrival, leads)
			for j, start in ipairs(ShuntingJob.getStarts(self.schematic, parkingTrack, arrival)) do
				if start.ahead == leads then
					local target, turn = LocoChange.findLocoTrack(self.schematic, electrified, start.tile, self.carrier, parkingTrack, self.timetableID, false,
						self.trackID, twoTurns)
					if target then
						outPlan = {start = assert(start.tile.semaphoreID), target = target, turn = turn}
						return true
					end
				end
			end
			return false
		end)
		if plan then
			return plan, outPlan
		end
	end
	return nil
end

---Starts taking the whole train to the parking track of the given plan: the driver gets the technical timetable now, by which the train is known
---from then on, and the move starts later (see `:updateParking()`), so that the commands do not come together.
---@private
---@param previousID string The finished timetable.
---@param carsNext string? The next timetable of the cars, if they have one.
---@param head TrainHead Where the front of the train is.
---@param platformStart Tile The semaphore in front of the train.
---@param plan ParkingPlan The plan of the parking.
---@param outPlan {start: string, target: string, turn: ShuntingTurn?} The plan of the locomotive leaving the cars.
---@return boolean, Message?
function LocoChange:startParking(previousID, carsNext, head, platformStart, plan, outPlan)
	local given, reason = self:giveOwnTimetable()
	if not given then
		return false, Message("locoChange.timetableNotTaken", {train = self.timetableID, problem = tostring(reason)})
	end
	_Obj.trainTracker:forgetTrain(previousID)
	_Obj.trainLights:forget(previousID)
	_Obj.trainTracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), head.from)
	self.train = {id = previousID, track = self.trackID, carsNext = carsNext}
	self.outPlan, self.mayFaceCars = outPlan, true
	self.carParking = {plan = plan, startAt = _Ticks + LocoChange.UNCOUPLE_DELAY, platformStart = platformStart}
	self:holdTrack(plan.parkingTrack, TrackHoldReason.PARKING)
	self:holdTrack(outPlan.target, TrackHoldReason.PARKING)
	self.state, self.current = "parking", nil
	self:say(Message("locoChange.parksCars", {train = previousID, track = self.trackID, parking = plan.parkingTrack, target = outPlan.target}), NotificationColor.GREEN)
	return true
end

---Takes the whole train to the parking track: starts the move, after the driver has changed the cab, if the train goes the other way, advances it,
---and has the locomotive uncoupled there. A train whose way there has not been free for `PARK_LIMIT` leaves its cars where it stands
---(see `:leaveAtPlatform()`).
---@private
function LocoChange:updateParking()
	local parking = assert(self.carParking)
	if not self.current then
		if _Ticks < parking.startAt then
			return
		end
		local cabChange = 0
		if parking.plan.changeDirection then
			local told = self:changeDirection(self.trackID)
			if not told then
				return
			end
			cabChange = told
		end
		self:startMove(assert(parking.plan.start), parking.plan.parkingTrack, parking.plan.turn)
		self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + cabChange
		return
	end
	local move = self.current
	if not self.turned and next(move.tracks) == nil and _Ticks >= parking.startAt + LocoChange.PARK_LIMIT then
		self:leaveAtPlatform()
		return
	end
	local arrived = self:advanceMove()
	if not arrived then
		return
	end
	local train = assert(self.train)
	train.parkedFrom, train.track = train.track, parking.plan.parkingTrack
	self.trackID, self.carParking = parking.plan.parkingTrack, nil
	self:releaseTrack(self.trackID)
	self.state, self.uncoupleAt = "uncoupling", _Ticks + ShuntingJob.STOP_DELAY
	self:say(Message("locoChange.carsParked", {train = train.id, track = self.trackID}), NotificationColor.GREEN)
end

---Has the locomotive leave the cars at the platform, as the way to the parking track is not free, and go to a locomotive track from there, the way
---it has stood there. While no locomotive track can take it, the train goes on waiting for its way to the parking track.
---@private
function LocoChange:leaveAtPlatform()
	local parking = assert(self.carParking)
	local start = parking.platformStart
	self:releaseTrack(assert(self.outPlan).target)
	local target, turn = LocoChange.findLocoTrack(self.schematic, self:isElectrified(), start, self.carrier, self.trackID, self.timetableID, false)
	if not target then
		self:holdTrack(assert(self.outPlan).target, TrackHoldReason.PARKING)
		parking.startAt = _Ticks
		return
	end
	self:releaseTrack(parking.plan.parkingTrack)
	self:stopWatching(assert(self.current))
	self.outPlan = {start = assert(start.semaphoreID), target = target, turn = turn}
	self:holdTrack(target, TrackHoldReason.PARKING)
	self.carParking, self.current, self.afterTurn = nil, nil, nil
	self.state, self.uncoupleAt = "uncoupling", _Ticks
	self:say(Message("locoChange.carsNotParked", {parking = parking.plan.parkingTrack, track = self.trackID, target = target}), NotificationColor.ORANGE)
end

---Has the locomotive which has moved the train stand after uncoupling, as its driver goes on on its own then, and change its direction if it faces
---the cars, e.g. having pushed them, unless the driver has turned away from them already (see `ShuntingTask:faceStep()`). Returns how many seconds
---the change of the direction takes, or `nil` until it is known.
---@private
---@param plan {start: string, target: string, turn: ShuntingTurn?} The plan of leaving the cars.
---@return integer?
function LocoChange:faceOut(plan)
	if not self.uncoupledAt then
		self.uncoupledAt = _Ticks
		self:sendCommand(self.trackID, "ShuntVelocity", 0, 0)
		return nil
	elseif _Ticks < self.uncoupledAt + LocoChange.PARKED_UNCOUPLED_DELAY then
		return nil
	end
	_Obj.trainTracker:findDirectionByCab(self.timetableID)
	local starts = self:getStartsOn(self.trackID, plan.turn and plan.turn.via or plan.target)
	if starts then
		for i, start in ipairs(starts) do
			if start.tile.semaphoreID == plan.start and not start.ahead then
				return self:changeDirection(self.trackID)
			end
		end
	end
	return 0
end

---Starts waiting on the track the locomotive stands on, e.g. at the start of its circulation, for its next timetable: the driver gets
---the technical timetable. Returns whether it has started, and why not.
---@return boolean, Message?
function LocoChange:startWaiting()
	local given, reason = self:giveOwnTimetable()
	if not given then
		return false, Message("locoChange.timetableNotTaken", {train = self.timetableID, problem = tostring(reason)})
	end
	self:arrive()
	return true
end

---Advances the locomotive. Called every second.
function LocoChange:update()
	if self.state == "parking" then
		self:updateParking()
	elseif self.state == "uncoupling" then
		self:updateUncoupling()
	elseif self.state == "out" or self.state == "coming" then
		self:updateMove()
	elseif self.state == "waiting" then
		self:updateWaiting()
	elseif self.state == "coupling" then
		self:updateCoupling()
	end
end

---Tells the driver to uncouple the locomotive at its time, and starts the move to the locomotive track once it has been uncoupled,
---see `ShuntingJob.hasAtMostVehicles()`.
---@private
function LocoChange:updateUncoupling()
	if not self.uncoupleSent then
		if _Ticks < assert(self.uncoupleAt) then
			return
		end
		self.consistLength = _Obj.trainTracker:getConsistLength(self.timetableID)
		if not self:sendCommand(self.trackID, "Shunt", 0, 0) then
			return
		end
		self.uncoupleSent = true
		self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
		return
	end
	-- Its consist is shorter than when its driver has been told to uncouple it.
	if not ShuntingJob.hasAtMostVehicles(self.timetableID, self.consistLength and self.consistLength - 1, assert(self.routeAllowedAt), 0) then
		return
	end
	local plan = self.outPlan
	if not plan then
		-- It leaves from here: its next timetable is given now.
		self:arrive()
		return
	end
	local cabChange = 0
	if self.mayFaceCars then
		local told = self:faceOut(plan)
		if not told then
			return
		end
		cabChange = told
	end
	self.state = "out"
	self:startMove(plan.start, plan.target, plan.turn)
	self.routeAllowedAt = math.max(assert(self.routeAllowedAt), _Ticks + ShuntingJob.UNCOUPLED_DELAY + cabChange)
end

---Returns whether the cars the locomotive is to come to do not wait on their track any more, as a shunting takes them to another one
---(see `Circulations:getWaitingCars()`), while no route has been set for its current move yet: it waits for them again then.
---@private
---@return boolean
function LocoChange:haveCarsGone()
	local tracks = assert(self.current).tracks
	return next(tracks) == nil and _Obj.circulations:getWaitingCars(assert(self.next).number) ~= self.carsTrack
end

---Advances the move to the locomotive track or to the cars (see `ShuntingJob:advanceMove()`): then the locomotive waits on the locomotive track,
---see `:arrive()`, or couples to the cars, see `:updateCoupling()`.
---@private
function LocoChange:updateMove()
	if self.state == "coming" and self:haveCarsGone() then
		self.state, self.current, self.afterTurn = "waiting", nil, nil
		self.routeAllowedAt = _Ticks + LocoChange.RETRY_DELAY
		return
	end
	local arrived = self:advanceMove()
	if not arrived then
		return
	end
	local move = assert(self.current)
	if self.state == "out" then
		self:releaseTrack(move.target)
		local train = assert(self.train)
		if train.carsNext then
			-- Only now, with the locomotive gone, so that the next one does not come while it is still there.
			_Obj.circulations:setCarsWaiting(train.carsNext, train.track, TimetableFile.getTimetableOrigin(train.id), train.parkedFrom)
		end
		self.trackID = move.target
		self:arrive()
	else
		self:startCoupling()
	end
end

---The locomotive goes on from the track it has changed its direction on, see `ShuntingJob:onTurned()`.
---@protected
---@param trackID string The track.
function LocoChange:onTurned(trackID)
	self.trackID = trackID
end

---Executed once the whole route of the given move has been set: on the way to the cars, the driver is told to couple to them, change the cab
---and wait as a train (see `RunAround:onRouteSet()`).
---@protected
---@param move ShuntingMove The move.
function LocoChange:onRouteSet(move)
	-- Told to couple only on the way to the cars, not on the way to the track it changes its direction on.
	if self.state == "coming" and not self.afterTurn then
		self.consistLength = _Obj.trainTracker:getConsistLength(self.timetableID) or 1
		if not self:tellToCouple(move, self.trackID, -3, -self:getCouplers()) then
			return
		end
	end
	self:say(Message("locoChange.move", {target = move.target}))
end

---Returns the couplers the locomotive couples to the cars of its next timetable with, see `ShuntingJob.getCouplersByKind()`: the ones it has been
---coupled to the cars of its last train with do not count.
---@private
---@return integer
function LocoChange:getCouplers()
	local next = assert(self.next)
	return ShuntingJob.getCouplersByKind(Circulations.preview(next.number, next.data))
end

---Has the locomotive wait on the track it stands on for its next timetable: until the session ends, if it has none; the next timetable
---of the locomotive alone is given to it at once, as to a train on a parking track, see `:giveTimetable()`; and for the next timetable
---of a train, it comes to the cars `COME_LEAD` before its start, or now, if that is later, or if told to come now; earlier to cars on a parking
---track (see `PARKED_LEAD`), which may come there only later.
---@private
---@param now boolean? Whether it comes to the cars now, e.g. as they wait already for a locomotive come alone.
function LocoChange:arrive(now)
	local next = self.next
	if not next then
		self.state = "stays"
		self:say(Message("locoChange.stays", {track = self.trackID}), NotificationColor.GREEN)
		return
	end
	if not next.cars then
		self:giveTimetable(self.trackID, true)
		return
	end
	local comeAt = not now and next.start - _Random:int(LocoChange.COME_LEAD.min, LocoChange.COME_LEAD.max) * 60 or nil
	self.comeAt = (comeAt and comeAt:getInt() > _CurrentTime:getInt()) and comeAt or _CurrentTime
	self.state = "waiting"
	self:say(Message("locoChange.waits", {track = self.trackID, train = next.number, time = self.comeAt:str()}))
end

---Returns the platform track the cars of the given timetable, waiting on the given track, are to be taken to before the departure, if they wait
---on a parking track, or `nil` if the train departs from there: the track of its first station, or, with none given, the one the cars have been
---parked from, as a train parked whole comes back (see `Parking`), and otherwise the one of a train starting there (see `Parking.findPlatform()`).
---@private
---@param carsTrack string The track of the cars.
---@param next LocoChangeNext The timetable.
---@return string?
function LocoChange:findPlatformOfCars(carsTrack, next)
	local trackInfo = self.schematic.index:getTrack(carsTrack)
	if not trackInfo or not trackInfo.parking then
		return nil
	end
	local first = next.data.stations[1]
	local parkedFrom = not first.track and _Obj.circulations:getCarsParkedFrom(carsTrack) or nil
	local fromInfo = parkedFrom and self.schematic.index:getTrack(parkedFrom)
	if fromInfo and fromInfo.stationID == first.name then
		return parkedFrom
	end
	if Parking.departsFrom(self.schematic, carsTrack, first) then
		return nil
	end
	return Parking.findPlatform(self.schematic, first.name, first.track)
end

---Returns the ends of the cars on the given parking track the locomotive may couple at (see `LocoChange.findEnds()`), found once, as they do not
---depend on the occupancy of the tracks. While there is time, only the ones from which it does not have to run around the cars, if there are any.
---@private
---@param carsTrack string The parking track.
---@param platform string The platform track.
---@param next LocoChangeNext The next timetable.
---@param inTime boolean Whether there is time to wait for the way to a better end.
---@return LocoChangeEnd[]
function LocoChange:getEnds(carsTrack, platform, next, inTime)
	local key = carsTrack .. " " .. platform
	if not self.ends or self.ends.key ~= key then
		self.ends = {key = key, list = LocoChange.findEnds(self.schematic, self:isElectrified(), carsTrack, platform, next, self:getLengthWithCars(carsTrack))}
	end
	local list = self.ends.list
	if not inTime or not list[1] or list[1].runAround then
		return list
	end
	local leading = {}
	for i, carsEnd in ipairs(list) do
		if not carsEnd.runAround then
			table.insert(leading, carsEnd)
		end
	end
	return leading
end

---Returns the length of the cars on the given track with the locomotive, in meters, or `nil` if that of any vehicle is not known.
---@private
---@param carsTrack string The track of the cars.
---@return number?
function LocoChange:getLengthWithCars(carsTrack)
	local length = _Obj.trainTracker:getLength(self.timetableID)
	if not length then
		return nil
	end
	for i, vehicle in ipairs(_Obj:assertGetTrack(carsTrack):getVehicles()) do
		local vehicleLength = _API:vehicleGetData(vehicle)
		if not vehicleLength then
			return nil
		end
		length = length + vehicleLength
	end
	return length
end

---Starts the move to the cars of the next timetable, once it is time, they wait on their track (see `Circulations:getWaitingCars()`) and no train
---stands there with them any more, e.g. the one which has left them there, standing in front of them till it leaves.
---The way comes to the cars through the end the next timetable leaves through (see `LocoChange.findLeavingEnd()`), so that the locomotive
---leads the train, going the way the locomotive faces if it can. A way which is not free is looked for again after `RETRY_DELAY`, and the client
---is told once. To cars on a parking track it comes earlier (see `PARKED_LEAD`), and through the end it takes them to the platform best from
---(see `LocoChange.findEnds()`).
---@private
function LocoChange:updateWaiting()
	local next = assert(self.next)
	-- How many seconds are left till the locomotive comes to cars at the platform.
	local left = assert(self.comeAt):getInt() - _CurrentTime:getInt()
	if left > LocoChange.PARKED_LEAD_RUN_AROUND * 60 or _Ticks < (self.routeAllowedAt or 0) then
		return
	end
	local carsTrack = _Obj.circulations:getWaitingCars(next.number)
	if not carsTrack then
		return
	end
	local platform = self:findPlatformOfCars(carsTrack, next)
	if not platform and left > 0 then
		return
	end
	local other = self:findTrainWithCars(carsTrack)
	if other then
		self.routeAllowedAt = _Ticks + LocoChange.RETRY_DELAY
		if self.toldTrainWithCars ~= other then
			self.toldTrainWithCars = other
			self:say(Message("locoChange.trainWithCars", {train = next.number, track = carsTrack, other = other}))
		end
		return
	end
	---@type LocoChangeEnd[]?
	local ends = nil
	if platform then
		ends = self:getEnds(carsTrack, platform, next, left > LocoChange.PARKED_LEAD_ANY_END * 60)
		if left > (ends[1] and ends[1].runAround and LocoChange.PARKED_LEAD_RUN_AROUND or LocoChange.PARKED_LEAD) * 60 then
			-- Too early for cars it does not have to run around.
			self.routeAllowedAt = _Ticks + LocoChange.RETRY_DELAY
			return
		end
	end
	local start, changeDirection, problem, turn = self:findWayToCars(carsTrack, next, ends)
	if not start then
		self.routeAllowedAt = _Ticks + LocoChange.RETRY_DELAY
		if not self.toldNoWay then
			self.toldNoWay = true
			self:say(problem or Message("locoChange.noWay", {train = next.number, track = carsTrack}), NotificationColor.ORANGE)
		end
		return
	end
	local cabChange = 0
	if changeDirection then
		local told = self:changeDirection(self.trackID)
		if not told then
			return
		end
		cabChange = told
	end
	self.carsTrack = carsTrack
	self.state = "coming"
	self:startMove(assert(start.semaphoreID), carsTrack, turn)
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + cabChange
	self:say(Message("locoChange.comes", {train = next.number, track = carsTrack}), NotificationColor.GREEN)
end

---Returns the name of a train standing on the given track of the cars, other than the locomotive, or `nil` if there is none: the cars
---themselves have no driver, and so no name.
---@private
---@param carsTrack string The track of the cars.
---@return string?
function LocoChange:findTrainWithCars(carsTrack)
	return Circulations.findTrainOn(carsTrack, self.timetableID)
end

---Returns the semaphore the locomotive goes to the cars on the given track from, whether it changes its direction first, and the track it changes
---its direction on, on the way, if it cannot go there straight (see `ShuntingJob.findReversal()`), or `nil` if there is no free way, or its
---direction is not known yet, which is told then. The way comes through the end the next timetable leaves through: straight, the way
---the locomotive faces before the other way, then through a track it changes its direction on, then through two of them (see
---`ShuntingJob.findTwoReversals()`), e.g. from a dead-end locomotive track to the far end of the cars. While there is no free one, e.g. as the train
---the cars have been left by still stands in front of them, the locomotive waits, as coupled at the other end it would push the train;
---any way is taken only if that end is not known. To cars on a parking track, the way comes through the first of the given ends which has one.
---@private
---@param carsTrack string The track of the cars.
---@param next LocoChangeNext The next timetable.
---@param ends LocoChangeEnd[]? The ends of the cars it may couple at, if they stand on a parking track, see `:getEnds()`.
---@return Tile?, boolean, Message?, ShuntingTurn?
function LocoChange:findWayToCars(carsTrack, next, ends)
	local target = self.schematic:getPathTarget(carsTrack, PathMode.SHUNT)
	local starts = self:getStartsOn(self.trackID, carsTrack)
	if not starts then
		return nil, false, Message("runAround.directionUnknown"), nil
	elseif not target then
		return nil, false, nil, nil
	end
	if ends then
		for i, carsEnd in ipairs(ends) do
			local start, changeDirection, turn = self:findWayThrough(carsTrack, starts, target, carsEnd.through)
			if start then
				return start, changeDirection, nil, turn
			end
		end
		return nil, false, nil, nil
	end
	local through = LocoChange.findLeavingEnd(self.schematic, carsTrack, next.number, next.data)
	local start, changeDirection, turn = self:findWayThrough(carsTrack, starts, target, through)
	if start then
		return start, changeDirection, nil, turn
	elseif through then
		return nil, false, Message("locoChange.leavingEndBlocked", {train = next.number, track = carsTrack, through = through}), nil
	end
	return nil, false, nil, nil
end

---Returns the semaphore the locomotive goes to the cars on the given track from through the given end of theirs, whether it changes its direction
---first, and the track it changes its direction on, on the way, if any, or `nil` if there is no free way, see `:findWayToCars()`.
---@private
---@param carsTrack string The track of the cars.
---@param starts ShuntingStart[] The semaphores it can start from.
---@param target Tile The shunting target of the track of the cars.
---@param through string? The track next to the one of the cars it comes through, or any way if not given.
---@return Tile?, boolean, ShuntingTurn?
function LocoChange:findWayThrough(carsTrack, starts, target, through)
	for i, start in ipairs(starts) do
		local path = ShuntingJob.findPath(self:isElectrified(), start.tile, target)
		if path and (not through or ShuntingJob.pathGoesThrough(path, through)) then
			return start.tile, not start.ahead, nil
		end
	end
	-- Through a track it changes its direction on, and then through two of them.
	for i, start in ipairs(starts) do
		local turn = ShuntingJob.findReversal(self.schematic, self:isElectrified(), start.tile, self.trackID, carsTrack, TrackHoldHolder.SHUNTING, self.timetableID, through, true)
		if turn then
			return start.tile, not start.ahead, turn
		end
	end
	for i, start in ipairs(starts) do
		local turn = ShuntingJob.findTwoReversals(self.schematic, self:isElectrified(), start.tile, self.trackID, carsTrack, TrackHoldHolder.SHUNTING, self.timetableID, through)
		if turn then
			return start.tile, not start.ahead, turn
		end
	end
	return nil, false, nil
end

---Gives the driver the next timetable once the locomotive has coupled to the cars (its consist is longer than when it has been told to couple)
---and the driver has had `ShuntingJob.CAB_CHANGE_DELAY` to change the cab. The client is told once if it has not coupled in time
---(see `ShuntingJob:waitForCoupling()`).
---@private
function LocoChange:updateCoupling()
	if not self.coupledAt then
		local coupled = self:waitForCoupling(self.consistLength or 1, 0)
		if not coupled then
			return
		end
	end
	if _Ticks < self.coupledAt + ShuntingJob.CAB_CHANGE_DELAY or _Ticks < (self.routeAllowedAt or 0) then
		return
	end
	self:giveTimetable(assert(self.carsTrack), false)
end

---Gives the driver the next timetable on the given track: the cars track, or the locomotive track, for a locomotive going alone, which goes
---to the track of the first station of its timetable from there as a train from a parking track (see `Objects:startParked()`), unless
---it departs from there (see `Parking.departsFrom()`). So does a train whose cars have been on a parking track (see `:findPlatformOfCars()`). A timetable which has not been taken is given again after `RETRY_DELAY`, and the client
---is told once.
---@private
---@param trackID string The track.
---@param alone boolean Whether the locomotive goes alone.
function LocoChange:giveTimetable(trackID, alone)
	local next = assert(self.next)
	local track = _Obj:assertGetTrack(trackID)
	local driver = _Obj.trainTracker:findDriverVehicle(self.timetableID) or self.driver
	local first = next.data.stations[1]
	-- Going alone from a locomotive track, or with cars from a parking track, it goes shunting to the platform first.
	local shuntingFirst, platform
	if alone then
		shuntingFirst = not Parking.departsFrom(self.schematic, trackID, first)
		platform = shuntingFirst and Parking.findPlatform(self.schematic, first.name, first.track) or nil
	else
		platform = self:findPlatformOfCars(trackID, next)
		shuntingFirst = platform ~= nil
	end
	local given, reason = TrainCommands.giveTimetable(track, next.number, next.data, next.start, driver, shuntingFirst)
	if not given then
		self.state = alone and "waiting" or "coupling"
		self.comeAt = self.comeAt or _CurrentTime
		self.routeAllowedAt = _Ticks + LocoChange.RETRY_DELAY
		if not self.toldNotTaken then
			self.toldNotTaken = true
			self:say(Message("locoChange.timetableNotTaken", {train = next.number, problem = tostring(reason)}), NotificationColor.RED)
		end
		return
	end
	_Obj.trainTracker:forgetTrain(self.timetableID)
	self.state = "done"
	if alone then
		if platform and platform ~= trackID then
			_Obj:startParked(track, next.number, platform, next.start)
		end
		self:say(Message("locoChange.goesAlone", {train = next.number, time = next.start:str()}), NotificationColor.GREEN)
		return
	end
	_Obj.circulations:takeCars(next.number)
	_Obj.trainTracker:findDirectionByCab(next.number)
	if platform then
		_Obj:startParked(track, next.number, platform, next.start)
	end
	self:say(Message("locoChange.coupled", {track = trackID, train = next.number, time = next.start:str()}), NotificationColor.GREEN)
end

---Sends a command to the driver of the locomotive, wherever it is (see `TrainTracker:findDriverVehicle()`), or else to the vehicle it has been
---found in last. A driver who is not found stops the moves.
---@protected
---@param trackID string? The track the locomotive is on, for the log.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function LocoChange:sendCommand(trackID, str, num1, num2)
	local driver = _Obj.trainTracker:findDriverVehicle(self.timetableID)
	if not driver and _API:trainGetName(self.driver) then
		driver = self.driver
	end
	self.driver = driver or self.driver
	return self:sendToDriver(driver, self.timetableID, trackID or self.trackID, str, num1, num2)
end

return LocoChange
