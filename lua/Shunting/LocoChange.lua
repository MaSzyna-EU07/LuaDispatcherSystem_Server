local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TimetableFile = require("lua.core.TimetableFile")
local Parking = require("lua.Shunting.Parking")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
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
---The states:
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
---How many seconds to wait after the locomotive has been uncoupled before setting the route of its move out: the driver goes on shunting then.
LocoChange.UNCOUPLED_DELAY = 10
---How many minutes before the start of its next timetable the locomotive comes to the cars, at random within them: the time to couple
---and to test the brakes.
LocoChange.COME_LEAD = {min = 15, max = 25}
---How many seconds to wait before looking for the way to the cars again, when it is not free.
LocoChange.RETRY_DELAY = 30
---How many seconds after the locomotive has coupled to the cars its driver gets the next timetable: the driver changes the cab first.
LocoChange.CAB_CHANGE_DELAY = 15
---How many seconds the locomotive may stand at the cars without coupling to them before the client is told.
LocoChange.COUPLING_LIMIT = 300
---The couplers the locomotive couples to freight and to passenger cars with, see `RunAround`.
LocoChange.FREIGHT_COUPLERS = 3
LocoChange.PASSENGER_COUPLERS = 99

---The next timetable of the locomotive: its number, its data, when it starts, and whether it has cars (see `Circulations:hasCars()`).
---@alias LocoChangeNext {number: string, data: table, start: Time, cars: boolean}

---Returns the data of the technical timetable of the given locomotive on the given schematic: two stations named after the schematic, which are
---not in the scenery, so that the driver never reaches their W4, and stays shunting.
---@param schematic Schematic The schematic.
---@return table
function LocoChange.getTimetableData(schematic)
	local name = "Lokomotywa " .. schematic.shortcut
	return {category = "LT", stations = {{name = name, stopTime = 1}, {name = name .. " koniec", travelTime = 24 * 60}}}
end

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
---@return string?, ShuntingTurn?
function LocoChange.findLocoTrack(schematic, electrified, start, carrier, onTrack, holderID, leavesTrack)
	local anyLoco = false
	for trackID, data in pairs(schematic.index.tracks) do
		anyLoco = anyLoco or data.loco == true
	end
	local candidates = {}
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if LocoChange.canTake(schematic, trackID, carrier, anyLoco) then
			local target = assert(schematic:getPathTarget(trackID, PathMode.SHUNT))
			if ShuntingJob.findPath(electrified, start, target) then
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
	---@type "planned"|"uncoupling"|"out"|"waiting"|"coming"|"coupling"|"stays"|"done"
	self.state = "planned"
	---The train the locomotive has come with, and the next timetable of its cars, if they have one, while it leaves them.
	---@type {id: string, track: string, carsNext: string?}?
	self.train = nil
	---The semaphore of the move to the locomotive track, the track, and the track it changes its direction on, if any, while it is uncoupled;
	---`nil` for a locomotive which leaves from where it stands, see `LocoChange.canLeaveFrom()`.
	---@type {start: string, target: string, turn: ShuntingTurn?}?
	self.outPlan = nil
	---When the driver is told to uncouple the locomotive, as `_Ticks`, and whether they have been.
	---@type integer?
	self.uncoupleAt = nil
	self.uncoupleSent = false
	---How many vehicles the consist has had when the locomotive has been told to uncouple or to couple, see `:isUncoupled()` and `:updateCoupling()`.
	---@type integer?
	self.consistLength = nil
	---When the locomotive comes to the cars, once it waits on the locomotive track for them.
	---@type Time?
	self.comeAt = nil
	---The track the cars of the next timetable stand on, once the locomotive goes there.
	---@type string?
	self.carsTrack = nil
	---When the locomotive has arrived at the cars, and when it has coupled to them, as `_Ticks`.
	---@type integer?
	self.arrivedAt = nil
	---@type integer?
	self.coupledAt = nil
	---Whether the client has been told that there is no way to the cars, that the locomotive has not coupled, and that the next timetable
	---has not been taken.
	self.toldNoWay = false
	self.toldNotCoupled = false
	self.toldNotTaken = false
	---The train standing with the cars the client has been told the locomotive waits for, see `:findTrainWithCars()`.
	---@type string?
	self.toldTrainWithCars = nil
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

---Goes on without the given track, which the dispatcher has released (see `Objects:releaseTrackByHand()`): the locomotive track it goes to,
---which it goes on to all the same. The client is told.
---@param trackID string The track.
function LocoChange:onHoldReleased(trackID)
	self:say(Message("parking.holdGone", {parking = trackID}), NotificationColor.ORANGE)
end

---Gives the driver the technical timetable of the locomotive (see `LocoChange.getTimetableData()`), starting shunting, and tells them to wait
---for a signal. Returns whether it has been taken, and why not.
---@private
---@return boolean, (string|Message)?
function LocoChange:giveOwnTimetable()
	local track = _Obj:assertGetTrack(self.trackID)
	local timetable = ServerTimetable(self.timetableID, LocoChange.getTimetableData(self.schematic), _CurrentTime, true)
	local given, reason = TrainCommands.sendTimetable(track, self.driver, timetable, TrainCommands.SHUNTING_START_SPEED)
	if not given then
		return false, reason
	end
	local wait = TrainCommands.SHUNTING_WAIT
	TrainCommands.sendTo(self.driver, track.id, wait.str, wait.num1, wait.num2, self.timetableID)
	return true
end

---Starts leaving the cars of the train of the given finished timetable, which the locomotive has come with: the locomotive track is found
---ahead of the locomotive, at the front of the train, or at its rear, if it pushes the train (see `TrainTracker:canLead()`), so that it does not
---go back into the cars; the driver gets the technical timetable, and is told to uncouple the locomotive later (see `UNCOUPLE_DELAY`).
---Returns `false` and why if it cannot start now, e.g. as no locomotive track can take it: it is tried again later.
---@param previousID string The finished timetable.
---@param carsNext string? The next timetable of the cars, if they have one: they wait for it on their track.
---@param alone boolean Whether the locomotive has come alone, with no cars to uncouple: it goes to a locomotive track at once, or waits where
---it stands if no locomotive track can take it.
---@return boolean, Message?
function LocoChange:startFromTrain(previousID, carsNext, alone)
	local tracker = _Obj.trainTracker
	local head = tracker:getHead(previousID)
	if head and tracker:canLead(previousID) == false then
		head = tracker:getReversedHead(previousID)
	end
	if not head or head.track ~= self.trackID or not head.tile then
		return false, Message("runAround.directionUnknown")
	end
	local start = self.schematic:getSemaphoreTileAhead(assert(self.schematic.index:getTrack(self.trackID)), head)
	if not start then
		return false, Message("runAround.noSemaphore")
	end
	-- Its next timetable starts here, the way it faces, and its cars stay: it leaves from here, after uncoupling.
	local staysHere = not carsNext and LocoChange.canLeaveFrom(self.schematic, self.trackID, start, self.next)
	-- Come alone to cars which wait already: it goes to them at once, rather than to a locomotive track.
	local toCars = alone and self.next ~= nil and self.next.cars and _Obj.circulations:getWaitingCars(self.next.number) ~= nil
	local target, turn = nil, nil
	if not staysHere and not toCars then
		target, turn = LocoChange.findLocoTrack(self.schematic, self:isElectrified(), start, self.carrier, self.trackID, self.timetableID, alone)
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
		_Obj.trackHolds:hold(target, TrackHoldHolder.SHUNTING, self.timetableID, TrackHoldReason.PARKING)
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
	_Obj.trackHolds:hold(target, TrackHoldHolder.SHUNTING, self.timetableID, TrackHoldReason.PARKING)
	self:say(Message("locoChange.leaves", {train = previousID, track = self.trackID, target = target}), NotificationColor.GREEN)
	return true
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
	if self.state == "uncoupling" then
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
---see `:isUncoupled()`.
---@private
function LocoChange:updateUncoupling()
	if not self.uncoupleSent then
		if _Ticks < assert(self.uncoupleAt) then
			return
		end
		local consist = _Obj.trainTracker:getConsist(self.timetableID)
		self.consistLength = consist and #consist or nil
		if not self:sendCommand(self.trackID, "Shunt", 0, 0) then
			return
		end
		self.uncoupleSent = true
		self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
		return
	end
	if not self:isUncoupled() then
		return
	end
	local plan = self.outPlan
	if not plan then
		-- It leaves from here: its next timetable is given now.
		self:arrive()
		return
	end
	self.state = "out"
	self:startMove(plan.start, plan.target, plan.turn)
	self.routeAllowedAt = math.max(assert(self.routeAllowedAt), _Ticks + LocoChange.UNCOUPLED_DELAY)
end

---Returns whether the locomotive has been uncoupled from the cars: its consist is shorter than when its driver has been told to uncouple it,
---or, if the train tracker cannot tell the consist, `ShuntingJob.ROUTE_DELAY` has passed since.
---@private
---@return boolean
function LocoChange:isUncoupled()
	local consist = _Obj.trainTracker:getConsist(self.timetableID)
	if not self.consistLength or not consist then
		return _Ticks >= assert(self.routeAllowedAt)
	end
	return #consist < self.consistLength
end

---Advances the move to the locomotive track or to the cars: its route is set once it is allowed, and once the locomotive has cleared it,
---it waits on the locomotive track, see `:arrive()`, or couples to the cars, see `:updateCoupling()`. Arrived at a track it changes
---its direction on, the driver changes it, and the move goes on from there.
---@private
function LocoChange:updateMove()
	local move = assert(self.current)
	if not move.routeSet then
		if _Ticks >= assert(self.routeAllowedAt) then
			self:setRoute(move)
		end
		return
	end
	if not self:isMoveDone(move) then
		self:checkSetOff(move)
		return
	end
	if self.afterTurn and not self:hasStoodToTurn(move, self.timetableID) then
		return
	end
	self:stopWatching(move)
	self:releaseTarget(move)
	if self.afterTurn then
		self.trackID = move.target
		local delay = _Obj.trainTracker:startCabChange(self.timetableID)
		if not self:sendCommand(self.trackID, "Change_direction", 0, 0) then
			return
		end
		self:startMoveOn(delay or 0)
		return
	end
	if self.state == "out" then
		_Obj.trackHolds:release(move.target, TrackHoldHolder.SHUNTING, self.timetableID)
		local train = assert(self.train)
		if train.carsNext then
			-- Only now, with the locomotive gone, so that the next one does not come while it is still there.
			_Obj.circulations:setCarsWaiting(train.carsNext, train.track, TimetableFile.getTimetableOrigin(train.id))
		end
		self.trackID = move.target
		self:arrive()
	else
		self.state = "coupling"
		self.arrivedAt = _Ticks
	end
end

---Executed once the whole route of the given move has been set: on the way to the cars, the driver is told to couple to them, change the cab
---and wait as a train (see `RunAround:onRouteSet()`).
---@protected
---@param move ShuntingMove The move.
function LocoChange:onRouteSet(move)
	-- Told to couple only on the way to the cars, not on the way to the track it changes its direction on.
	if self.state == "coming" and not self.afterTurn then
		local consist = _Obj.trainTracker:getConsist(self.timetableID)
		self.consistLength = consist and #consist or 1
		if not self:sendCommand(self.trackID, "Shunt", -3, -self:getCouplers()) then
			return
		end
	end
	self:say(Message("locoChange.move", {target = move.target}))
end

---Returns the couplers the locomotive couples to the cars of its next timetable with: the ones of the passenger cars for a passenger train,
---a regional or a long-distance one (see `Timetable:getPriority()`), and the ones of the freight cars for the others.
---@private
---@return integer
function LocoChange:getCouplers()
	local next = assert(self.next)
	if Circulations.preview(next.number, next.data):getPriority() >= 2 then
		return LocoChange.PASSENGER_COUPLERS
	end
	return LocoChange.FREIGHT_COUPLERS
end

---Has the locomotive wait on the track it stands on for its next timetable: until the session ends, if it has none; the next timetable
---of the locomotive alone is given to it at once, as to a train on a parking track, see `:giveTimetable()`; and for the next timetable
---of a train, it comes to the cars `COME_LEAD` before its start, or now, if that is later, or if told to come now.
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

---Starts the move to the cars of the next timetable, once it is time, they wait on their track (see `Circulations:getWaitingCars()`) and no train
---stands there with them any more, e.g. the one which has left them there, standing in front of them till it leaves.
---The way comes to the cars through the end the next timetable leaves through (see `LocoChange.findLeavingEnd()`), so that the locomotive
---leads the train, going the way the locomotive faces if it can. A way which is not free is looked for again after `RETRY_DELAY`, and the client
---is told once.
---@private
function LocoChange:updateWaiting()
	local next = assert(self.next)
	if _CurrentTime:getInt() < assert(self.comeAt):getInt() or _Ticks < (self.routeAllowedAt or 0) then
		return
	end
	local carsTrack = _Obj.circulations:getWaitingCars(next.number)
	if not carsTrack then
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
	local start, changeDirection, problem, turn = self:findWayToCars(carsTrack, next)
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
		local delay = _Obj.trainTracker:startCabChange(self.timetableID)
		if not self:sendCommand(self.trackID, "Change_direction", 0, 0) then
			return
		end
		cabChange = delay or 0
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
---any way is taken only if that end is not known.
---@private
---@param carsTrack string The track of the cars.
---@param next LocoChangeNext The next timetable.
---@return Tile?, boolean, Message?, ShuntingTurn?
function LocoChange:findWayToCars(carsTrack, next)
	local target = self.schematic:getPathTarget(carsTrack, PathMode.SHUNT)
	local starts = self:getStarts(carsTrack)
	if not starts then
		return nil, false, Message("runAround.directionUnknown"), nil
	elseif not target then
		return nil, false, nil, nil
	end
	local through = LocoChange.findLeavingEnd(self.schematic, carsTrack, next.number, next.data)
	for i, start in ipairs(starts) do
		local path = ShuntingJob.findPath(self:isElectrified(), start.tile, target)
		if path and (not through or ShuntingJob.pathGoesThrough(path, through)) then
			return start.tile, not start.ahead, nil, nil
		end
	end
	-- Through a track it changes its direction on, and then through two of them.
	for i, start in ipairs(starts) do
		local turn = ShuntingJob.findReversal(self.schematic, self:isElectrified(), start.tile, self.trackID, carsTrack, TrackHoldHolder.SHUNTING, self.timetableID, through, true)
		if turn then
			return start.tile, not start.ahead, nil, turn
		end
	end
	for i, start in ipairs(starts) do
		local turn = ShuntingJob.findTwoReversals(self.schematic, self:isElectrified(), start.tile, self.trackID, carsTrack, TrackHoldHolder.SHUNTING, self.timetableID, through)
		if turn then
			return start.tile, not start.ahead, nil, turn
		end
	end
	if through then
		return nil, false, Message("locoChange.leavingEndBlocked", {train = next.number, track = carsTrack, through = through}), nil
	end
	return nil, false, nil, nil
end

---Returns the semaphores the locomotive can start its move to the given track from, the ones in front of it first (see `ShuntingTask:getStartsOn()`),
---or `nil` if its direction is not known yet.
---@private
---@param target string The track it goes to.
---@return ShuntingStart[]?
function LocoChange:getStarts(target)
	local tracker = _Obj.trainTracker
	local head = tracker:getHead(self.timetableID)
	if head and head.track == self.trackID and head.tile then
		return ShuntingJob.getStarts(self.schematic, self.trackID, head)
	end
	local towards = tracker:getTowards(self.timetableID)
	if not towards then
		return nil
	end
	local starts = ShuntingJob.getStarts(self.schematic, self.trackID, {track = self.trackID})
	for i, start in ipairs(starts) do
		local path = ShuntingJob.findMove(self.schematic, self:isElectrified(), start.tile, target, true)
		start.ahead = start.via == towards or (path ~= nil and ShuntingJob.getFirstTrackOff(path, self.trackID) == towards)
	end
	table.sort(starts, function(a, b) return a.ahead and not b.ahead end)
	return starts
end

---Gives the driver the next timetable once the locomotive has coupled to the cars (its consist is longer than when it has been told to couple)
---and the driver has had `CAB_CHANGE_DELAY` to change the cab. The client is told once if it has not coupled within `COUPLING_LIMIT`.
---@private
function LocoChange:updateCoupling()
	if not self.coupledAt then
		local consist = _Obj.trainTracker:getConsist(self.timetableID)
		if consist and #consist <= (self.consistLength or 1) then
			if not self.toldNotCoupled and _Ticks - assert(self.arrivedAt) >= LocoChange.COUPLING_LIMIT then
				self.toldNotCoupled = true
				self:say(Message("locoChange.notCoupled", {track = self.carsTrack}), NotificationColor.ORANGE)
			end
			return
		end
		self.coupledAt = _Ticks
	end
	if _Ticks < self.coupledAt + LocoChange.CAB_CHANGE_DELAY or _Ticks < (self.routeAllowedAt or 0) then
		return
	end
	self:giveTimetable(assert(self.carsTrack), false)
end

---Gives the driver the next timetable on the given track: the cars track, or the locomotive track, for a locomotive going alone, which goes
---to the track of the first station of its timetable from there as a train from a parking track (see `Objects:startParked()`), unless
---it departs from there (see `Parking.departsFrom()`). A timetable which has not been taken is given again after `RETRY_DELAY`, and the client
---is told once.
---@private
---@param trackID string The track.
---@param alone boolean Whether the locomotive goes alone.
function LocoChange:giveTimetable(trackID, alone)
	local next = assert(self.next)
	local track = _Obj:assertGetTrack(trackID)
	local driver = _Obj.trainTracker:findDriverVehicle(self.timetableID) or self.driver
	local first = next.data.stations[1]
	-- Going alone from a locomotive track, it goes shunting to the platform first.
	local shuntingFirst = alone and not Parking.departsFrom(self.schematic, trackID, first)
	local platform = shuntingFirst and Parking.findPlatform(self.schematic, first.name, first.track) or nil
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
	self:say(Message("locoChange.coupled", {track = trackID, train = next.number, time = next.start:str()}), NotificationColor.GREEN)
end

---Sends a command to the driver of the locomotive, wherever it is (see `TrainTracker:findDriverVehicle()`), or else to the vehicle it has been
---found in last. A driver who is not found stops the moves.
---@protected
---@param trackID string The track the locomotive is on, for the log.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function LocoChange:sendCommand(trackID, str, num1, num2)
	local driver = _Obj.trainTracker:findDriverVehicle(self.timetableID)
	if not driver and _API:trainGetName(self.driver) then
		driver = self.driver
	end
	if not driver then
		self:tellNotSent(str, num1, num2, Message("track.noDriverOf", {train = self.timetableID, track = trackID}))
		return false
	end
	self.driver = driver
	TrainCommands.sendTo(driver, trackID, str, num1, num2, self.timetableID)
	return true
end

return LocoChange
