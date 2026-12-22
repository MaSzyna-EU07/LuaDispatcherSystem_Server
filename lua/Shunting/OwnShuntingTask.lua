local ShuntingTask = require("lua.Shunting.ShuntingTask")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
local ShuntingLength = require("lua.Shunting.ShuntingLength")
local TrainTracker = require("lua.TrainTracker")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---An action of the shunting of a train with its own locomotive, as its timetable has it at a station (see `TimetableFile.checkStationShunting()`):
---dropping the given number of the cars nearest to the locomotive on a track (`drop`, `to`), coupled to the cars standing there if told so
---(`couple`), picking up the cars standing on a track (`pickup`), all of them or the given number of the ones at its end (`count`), or leaving
---the given number of the cars at the end of the train, or all of them with `true`, on the track it stands on (`leave`, see `LeaveCarsTask`).
---Taking the cars waiting for the train at the station (`join`, see `Circulations:getJoin()`) picks up all of them from the track they wait on,
---known once they wait there. A pickup knows the track next to the track of the cars at the end the train leaves it through (`through`),
---if it can be told, for a locomotive without cars, which comes to them from there (see `OwnShuntingTask`). A locomotive without cars taking
---two groups one after another takes the second one first, and brings it to the first one, on their track (`onto`), the action taking
---the first one done with it (`chained`), see `TrainShunting`.
---@alias TrainShuntingAction {drop: integer?, to: string?, couple: boolean?, pickup: string?, count: integer?, leave: (integer|true)?, split: {vehicles: string[]?, carsNext: string}?, join: {train: string, station: string, origin: string}?, through: string?, onto: string?, chained: TrainShuntingAction?}

---One action of the shunting of a train with its own locomotive at its stop (see `TrainShunting`), done the way a shunting locomotive takes
---the cars (see `ShuntingTask`). The locomotive is at the front of its train, and it is there again once the action has been done:
---- dropping: the locomotive is uncoupled with the given number of the cars nearest to it from the rest of the train (`Shunt <count> 0`),
---  pulls them out the way it faces, takes them to the target track, as a shunting locomotive takes the cars (see `ShuntingTask:findTransfer()`),
---  leaves them there, coupled to the cars standing there if told so, and goes back to the front of its train;
---- picking up: the locomotive is uncoupled from its train (`Shunt 0 0`), goes to the cars, couples to them, and brings them to the front
---  of the train, so that they are between it and the rest of the train. A locomotive without cars (see `alone`) only goes to them,
---  coming through the end the train leaves their track through (see `through`), so that it leads them, and the train goes on from there;
---  or, taking two groups, it goes to the second one, and brings it to the first one (see `onto`), at the end the train leaves their track through,
---  as to the front of a train, so that the second group is between it and the first one.
---The last move comes to the front of the train (see `frontArrival`), and its driver is told to couple to the cars standing there, change
---the direction away from them and wait as a train (`Shunt -3 -<couplers>`), as after a run-around (see `RunAround`). With the cars picked up
---brought to the front, the driver is told instead to couple and go on (`Shunt -1 <couplers>`), pushing the whole train on into its track
---up to the signal at its other end, as the cars and the locomotive would stand out of it, past its signal; once the train has stood,
---the driver changes the direction (`Change_direction`) and waits as a train (`Shunt -3 0`), see `:updatePushing()`.
---
---The moves are planned while the locomotive is still coupled to its train, and nothing is done to the train before they have been,
---so a shunting which cannot be planned can be tried again (see `touched`). Its tracks are held for the train, as for a shunting
---locomotive. The trains go first, but the one of the shunting.
---@class OwnShuntingTask : ShuntingTask
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, action: TrainShuntingAction, couplers: integer): OwnShuntingTask
local OwnShuntingTask = ShuntingTask:derive("OwnShuntingTask")

---After how many seconds of waiting for the locomotive to couple to its train the client is told.
local COUPLING_LIMIT = 300
---How many seconds to wait for the coupling to the train when the simulator does not tell the consists (see `API:canReadConsists()`).
local BLIND_COUPLING_TIME = 30
---How many seconds the driver has to change the cab after coupling to the train, as the coupling command tells them, see `RunAround`.
local CAB_CHANGE_DELAY = 15
---How many seconds after coupling the train pushed on into its track is looked at to stand at the earliest, see `:updatePushing()`.
local PUSH_MIN_TIME = 10
---How many seconds the train pushed on into its track must have stood for the push to be over, see `:updatePushing()`.
local PUSH_STAND_TIME = 5

---Creates one action of the shunting of the given train with its own locomotive. Call `:begin()`.
---@param schematic Schematic The schematic the moves are planned on.
---@param trackID string The track the train stands on.
---@param timetableID string The timetable ID of the train; its locomotive keeps it while shunting.
---@param action TrainShuntingAction The action.
---@param couplers integer The couplers the locomotive couples to the cars with, see `ShuntingJob.FREIGHT_COUPLERS`.
function OwnShuntingTask:new(schematic, trackID, timetableID, action, couplers)
	local drop = action.drop ~= nil
	local onto = not drop and action.onto or nil
	local from = drop and trackID or assert(action.pickup)
	local to = drop and assert(action.to) or onto or trackID
	local count = drop and action.drop or action.count
	-- The cars picked up are always coupled to the train.
	local couple = not drop or action.couple == true
	ShuntingTask.new(self, schematic, trackID, timetableID, from, to, couplers, count, couple, timetableID)
	---Whether the cars are dropped, rather than picked up.
	self.drop = drop
	---Where the front of the locomotive arrives on the track of the train when it comes to the front of the train, as found while
	---the locomotive is still there (see `:findTrainEnd()`), and the track behind the front of the train, as it goes.
	---@type TrainHead?
	self.frontArrival = nil
	---@type string?
	self.frontFrom = nil
	---How many vehicles the locomotive has, if known (see `:countLocomotive()`).
	---@type integer?
	self.locomotiveCount = nil
	---Whether the locomotive has been told to be uncoupled from its train: if the shunting stops after that, the train is not as it has been.
	self.touched = false
	---Whether the last move, to the front of the train, is being coupled to it.
	self.final = false
	---Whether the last move pushes the whole train on into its track after coupling, see `:updatePushing()`.
	self.pushing = false
	---When the driver has been told to change the direction after the push, if they have.
	---@type integer?
	self.turnedAt = nil
	---The track next to the track of the cars picked up at the end the train leaves it through, if it is known.
	self.through = action.through
	---Whether the locomotive is the whole train, and picks up the cars without coming back (see `:planAlone()`).
	self.alone = false
	---The track of the cars the locomotive without cars brings the ones picked up to, coming through the end the train leaves it
	---through (see `through`), if it does, see `OwnShuntingTask`.
	---@type string?
	self.onto = onto
	---How many vehicles the consist of the train has, if known (see `:countLocomotive()`).
	---@type integer?
	self.consistCount = nil
end

---Starts the shunting, telling the given message about it to the log, and to the client if told so.
---@param message Message The message.
---@param tell boolean Whether the client is told, e.g. not when it is tried again.
function OwnShuntingTask:begin(message, tell)
	self.startedAt, self.planningSince = _Ticks, _Ticks
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
	self:say(message, tell and NotificationColor.GREEN or nil)
end

---Finds where the locomotive comes to the front of its train, standing at the front (see `frontArrival`): from the track the train goes
---towards, at the end of its track. That is where the moves to the train end (see `trainEnd`). Returns whether it is known; `nil` if the direction
---of the train is not known yet, or its track has no track past its front, e.g. at a buffer stop.
---@protected
---@return boolean?
function OwnShuntingTask:findTrainEnd()
	if self.trainEnd then
		return true
	end
	if self.onto then
		-- The cars the locomotive brings the others to stand there as the train: their front is at the end the train leaves through.
		local front = self.through and self.schematic.index:getBoundary(self.through, self.onto)
		if not front then
			return nil
		end
		self.frontArrival = {track = self.onto, from = self.through, tile = front.tile, dir = front.dir}
		self.trainEnd = {track = self.onto, tile = front.tile}
		return true
	end
	local head = _Obj.trainTracker:getHead(self.timetableID)
	if not (head and head.track == self.trackID and head.tile and head.dir) then
		return nil
	end
	local follower = TrackFollower(head.tile, head.dir)
	follower:stepUntil(function(tile) return tile.trackID ~= nil and tile.trackID ~= self.trackID end)
	local ahead = follower:getTile().trackID
	local front = (ahead and ahead ~= self.trackID) and self.schematic.index:getBoundary(ahead, self.trackID) or nil
	if not front then
		return nil
	end
	self.frontArrival = {track = self.trackID, from = ahead, tile = front.tile, dir = front.dir}
	self.frontFrom = head.from
	self.trainEnd = {track = self.trackID, tile = front.tile}
	return true
end

---Finds the locomotive of the given train, standing at an end of it, by its consist (see `TrainTracker:getConsist()`): the vehicles with a drive
---coupled one after another, one of them with the driver, e.g. two locomotives with the driver in either. Returns how many they are and their
---length, if known, and the number of the vehicles of the consist. If they are not at an end of the train, only that number is returned
---(after two `nil`s), and nothing if the consist is not known.
---@param timetableID string The timetable ID of the train.
---@return integer?, number?, integer?
function OwnShuntingTask.countLocomotiveOf(timetableID)
	local consist = _Obj.trainTracker:getConsist(timetableID)
	if not consist or #consist == 0 then
		return nil
	end
	-- The vehicles with a drive in a row, and whether the driver is in one of them.
	local count, first, hasDriver = 0, 1, false
	---@type number?
	local length = 0
	for i, entry in ipairs(consist) do
		local vehicleLength, engineType = _API:vehicleGetData(entry.vehicle)
		if not TrainTracker.isDrive(engineType) then
			if hasDriver then
				break
			end
			count, first, length = 0, i + 1, 0
		else
			count = count + 1
			length = (length and vehicleLength) and length + vehicleLength or nil
			hasDriver = hasDriver or _API:trainGetName(entry.vehicle) == timetableID
		end
	end
	if not hasDriver or (first > 1 and first + count - 1 < #consist) then
		return nil, nil, #consist
	end
	return count, length, #consist
end

---Finds the locomotive of the train, see `.countLocomotiveOf()`. Sets how many vehicles it has (see `locomotiveCount`) and their length
---(see `locomotiveLength`), and how many the consist has (see `consistCount`), if known.
---@private
function OwnShuntingTask:countLocomotive()
	self.locomotiveCount, self.locomotiveLength, self.consistCount = OwnShuntingTask.countLocomotiveOf(self.timetableID)
end

---Checks whether the cars fit on the free part of the target track: the cars dropped with the locomotive, or the cars picked up, as the locomotive
---stands on the track of the train already (see `ShuntingTask:checkLengths()`). Returns why not, if they do not.
---@protected
---@return Message?
function OwnShuntingTask:checkLengths()
	self.targetSpace = ShuntingLength.getSpace(self.to)
	self.groupLength, self.fillLimited, self.lengthProblem = nil, false, nil
	local locomotive, space = self.locomotiveLength, self.targetSpace
	local cars = self:getCarsOnTrack()
	local length = self.count and ShuntingLength.sumLongest(cars, self.count) or ShuntingLength.sum(cars)
	if not locomotive or not length then
		return nil
	end
	-- With the locomotive, on a head track they are pulled to.
	self.groupLength = locomotive + length
	local needed = self.drop and self.groupLength or length
	if not space or needed <= space then
		return nil
	end
	local values = {count = self.count, length = ShuntingLength.round(needed), track = self.to, free = ShuntingLength.round(space)}
	return Message(self.count and "shunting.tooLong" or "shunting.allTooLong", values)
end

---Plans the moves, see `OwnShuntingTask`: dropping the cars, as if the locomotive had come to them from the front of the train, or picking
---them up as a shunting locomotive standing at the front of the train would (see `ShuntingTask:plan()`), leaving it only the way it faces:
---the cars of the train stand behind it; a locomotive without cars bringing them to others (see `onto`) either way. By routes first, then with ways without a semaphore, and only then with the locomotive alone going
---through a track it changes its direction on. Returns `false` and why if they cannot be planned; `nil` if the direction of the train
---is not known yet.
---@return boolean?, Message?
function OwnShuntingTask:plan()
	self.heldHead, self.backReversals = nil, {}
	if not self:findTrainEnd() then
		return nil, Message("shunting.trainDirectionUnknown", {train = self.timetableID})
	end
	self:countLocomotive()
	if not self.drop and not self.onto and self.locomotiveCount and self.consistCount == self.locomotiveCount then
		return self:planAlone()
	end
	local lengthProblem = self:checkLengths()
	if lengthProblem then
		return false, lengthProblem
	end
	if self.drop then
		for pass = 1, 3 do
			local steps = self:findTransfer(assert(self.frontArrival), pass >= 2, pass == 3)
			if steps then
				self.steps = steps
				return true
			end
		end
		return false, self.lengthProblem or Message("trainShunting.noWayDrop", {track = self.trackID, to = self.to})
	end
	local starts = self:getStarts()
	if not starts then
		return nil, Message("shunting.directionUnknown")
	end
	for pass = 1, 3 do
		for i, start in ipairs(starts) do
			-- A locomotive without cars goes either way.
			if start.ahead or self.onto then
				for j, fetch in ipairs(self:findFetches(start, pass == 3, self.trackID)) do
					local rest = self:findTransfer(fetch.arrival, pass >= 2, pass == 3)
					if rest then
						self.steps, self.fetchVia = fetch.steps, fetch.via
						for k, step in ipairs(rest) do
							table.insert(self.steps, step)
						end
						return true
					end
				end
			end
		end
	end
	return false, self.lengthProblem or Message("trainShunting.noWayPickup", {from = self.from, track = self.to})
end

---Plans the moves of a locomotive without cars picking them up (see `alone`): to the cars, coming through the end the train leaves their track
---through (see `through`), if it is known, straight first, then through a track it changes its direction on (see `ShuntingTask:findFetches()`),
---either way it faces. The last move couples to them, as to the train (see `:onRouteSet()`). Returns `false` and why if there is no way.
---@private
---@return boolean?, Message?
function OwnShuntingTask:planAlone()
	local starts = self:getStarts()
	if not starts then
		return nil, Message("shunting.directionUnknown")
	end
	for pass = 1, 2 do
		for i, start in ipairs(starts) do
			for j, fetch in ipairs(self:findFetches(start, pass == 2, self.trackID)) do
				if not self.through or self:arrivesThrough(fetch.steps[#fetch.steps], self.through) then
					self.steps, self.fetchVia, self.alone = fetch.steps, fetch.via, true
					return true
				end
			end
		end
	end
	if self.through then
		return false, Message("locoChange.leavingEndBlocked", {train = self.timetableID, track = self.from, through = self.through})
	end
	return false, Message("trainShunting.noWayPickup", {from = self.from, track = self.trackID})
end

---Returns whether the given step comes to its target track through the given track next to it (see `ShuntingJob.pathGoesThrough()`).
---@private
---@param step ShuntingStep The step.
---@param through string The track.
---@return boolean
function OwnShuntingTask:arrivesThrough(step, through)
	local move = step.move
	local path = nil
	if move.way then
		path = move.way.path
	else
		local start = move.start and self.schematic.index:getSemaphore(move.start)
		path = start and ShuntingJob.findMove(self.schematic, self:isElectrified(), start, move.target, true) or nil
	end
	return path ~= nil and ShuntingJob.pathGoesThrough(path, through)
end

---Returns the steps of the locomotive back to its train from the target track of the cars dropped, see `ShuntingTask:findBack()`.
---None for the cars picked up: the locomotive brings them to the train, and stays with them.
---@protected
---@param arrival TrainHead Where the front of the locomotive arrives on the target track.
---@param allowWay boolean Whether a way without a semaphore may be gone.
---@param allowReversal boolean Whether the way may go through a track the locomotive changes its direction on.
---@return ShuntingStep[]?, string?
function OwnShuntingTask:findBack(arrival, allowWay, allowReversal)
	if not self.drop then
		return {}
	end
	return ShuntingTask.findBack(self, arrival, allowWay, allowReversal)
end

---Returns whether the locomotive going back with the given step comes to the front of its train (see `trainEnd`).
---@protected
---@param step ShuntingStep The step.
---@return boolean
function OwnShuntingTask:acceptsBack(step)
	local move = step.move
	local arrival = nil
	if move.way then
		arrival = move.way.arrival
	else
		local start = move.start and self.schematic.index:getSemaphore(move.start)
		if start then
			local _
			_, arrival = ShuntingJob.findMove(self.schematic, self:isElectrified(), start, move.target, true)
		end
	end
	return arrival ~= nil and self:arrivesAtTrainEnd(arrival)
end

---Plans the moves (see `ShuntingTask:updatePlanning()`), and once they have been planned, uncouples the locomotive from its train first:
---with the cars it drops (see `ShuntingTask:updateCutting()`), or alone (see `ShuntingTask:updateUncoupling()`).
---@protected
function OwnShuntingTask:updatePlanning()
	ShuntingTask.updatePlanning(self)
	if self.state ~= "moving" or self.touched then
		return
	end
	self.touched = true
	-- Its own vehicles: the cars are counted from them on, see `ShuntingTask.consistLength`.
	self.consistLength = self.locomotiveCount
	if self.alone or self.onto then
		-- Nothing to uncouple: it goes to the cars at once.
		return
	end
	self.step = 0
	if self.drop then
		self.state, self.cutSent, self.cutAt = "cutting", false, nil
	else
		self.state, self.uncoupleAt, self.uncoupleSent = "uncoupling", _Ticks, false
	end
end

---Executed once the whole route of the given move has been set, see `ShuntingTask:onRouteSet()`. On the last move, to the front of the train,
---the driver is told to couple to the cars standing there, change the direction away from them and wait as a train.
---@protected
---@param move ShuntingMove The move.
function OwnShuntingTask:onRouteSet(move)
	if self.step < #self.steps then
		ShuntingTask.onRouteSet(self, move)
		return
	end
	self.final, self.joining, self.joinLength = true, true, _Obj.trainTracker:getConsistLength(self.timetableID)
	-- Without the consists known, the coupling is not seen, nor how the push goes.
	self.pushing = not self.drop and not self.alone and self.joinLength ~= nil
	local sent
	if self.pushing then
		sent = self:sendCommand(nil, "Shunt", -1, self.couplers)
	else
		sent = self:sendCommand(nil, "Shunt", -3, -self.couplers)
	end
	if not sent then
		return
	end
	self:say(Message("shunting.move", {move = self.step, moves = #self.steps, target = move.target}))
end

---Waits until the locomotive has coupled to the cars (see `ShuntingTask:updateCoupling()`), or, on the last move, to its train: its consist
---has more vehicles than before (see `joinLength`), and then `CAB_CHANGE_DELAY`. Without the consists known, waits `BLIND_COUPLING_TIME`.
---The direction of the train is then found by the cab of the driver, as after a run-around (see `RunAround:updateCoupling()`), or else taken
---to be the one it has been before, and the action is done.
---@protected
function OwnShuntingTask:updateCoupling()
	if not self.final then
		ShuntingTask.updateCoupling(self)
		return
	end
	if not self.coupledAt then
		local length = _Obj.trainTracker:getConsistLength(self.timetableID)
		local coupled
		if self.joinLength and length then
			coupled = length > self.joinLength
		else
			coupled = _Ticks >= self.waitingSince + BLIND_COUPLING_TIME
		end
		if not coupled then
			if not self.couplingTold and _Ticks >= self.waitingSince + COUPLING_LIMIT then
				self.couplingTold = true
				self:say(Message("shunting.notCoupled", {seconds = COUPLING_LIMIT}), NotificationColor.ORANGE)
			end
			return
		end
		self.coupledAt = _Ticks
		self:say(Message("trainShunting.rejoined"))
	end
	if self.pushing then
		self:updatePushing()
		return
	end
	if _Ticks < self.coupledAt + CAB_CHANGE_DELAY then
		return
	end
	local tracker = _Obj.trainTracker
	-- A locomotive without cars stands at the cars, at the end it leads them from.
	if not tracker:findDirectionByCab(self.timetableID) and self.frontFrom and not self.alone then
		tracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), self.frontFrom)
	end
	self.state, self.succeeded = "done", true
end

---Waits until the train, coupled to the cars brought to its front, has been pushed on into its track and has stood, at least `PUSH_MIN_TIME`
---after coupling, so that the driver has gone on (see `OwnShuntingTask`); then tells the driver to change the direction, and once they have had
---`CAB_CHANGE_DELAY` to change the cab, to wait as a train. The direction of the train is then found by the cab of the driver.
---@private
function OwnShuntingTask:updatePushing()
	local tracker = _Obj.trainTracker
	if not self.turnedAt then
		if _Ticks < assert(self.coupledAt) + PUSH_MIN_TIME or not tracker:hasStood(self.timetableID, nil, PUSH_STAND_TIME) then
			return
		end
		tracker:startCabChange(self.timetableID)
		if not self:sendCommand(nil, "Change_direction", 0, 0) then
			return
		end
		self.turnedAt = _Ticks
		self:say(Message("trainShunting.pushed"))
		return
	end
	if _Ticks < self.turnedAt + CAB_CHANGE_DELAY then
		return
	end
	if not self:sendCommand(nil, "Shunt", -3, 0) then
		return
	end
	tracker:findDirectionByCab(self.timetableID)
	self.state, self.succeeded = "done", true
end

---Stops the shunting for the given reason, which is kept (see `problem`) and written to the log: the client is told by the shunting
---of the train (see `TrainShunting`), which tries it again, or waits for the dispatcher.
---@protected
---@param problem Message Why.
function OwnShuntingTask:fail(problem)
	self.problem = problem
	self:say(problem)
	self:stop()
end

return OwnShuntingTask
