local LeaveCarsTask = require("lua.Shunting.LeaveCarsTask")
local LocoChange = require("lua.Shunting.LocoChange")
local OwnShuntingTask = require("lua.Shunting.OwnShuntingTask")
local Severity = require("lua.core.Utils.LogSeverity")
local ShuntingTask = require("lua.Shunting.ShuntingTask")
local TrackHold = require("lua.core.TrackHold")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local Message = require("lua.core.Message")
local Class = require("lua.core.class")

---The shunting of a train with its own locomotive at a station where it stops, as its timetable tells (the `shunting` of the station, see
---`TimetableFile.checkStationShunting()`), like a pickup goods train: its actions, done one after another (see `OwnShuntingTask`), drop cars
---on other tracks, or pick them up, or leave the last cars of the train on its track (see `LeaveCarsTask`). The train does not leave until they have been done (see `Objects:holdsForTrainShunting()`).
---
---They start once the train has stood at the station for `START_DELAY` seconds of the simulation since its arrival, by commands to its driver:
---told to shunt while standing at the W4 of the station, the driver no longer looks at it until they drive as a train again, e.g. at the signal
---of the departure (MaSzyna `TController`, `shuntAtStop`). Once they have been done, the train gets a new plan.
---
---An action which cannot start, e.g. as there is no way for it, or its tracks are held for another move, is tried again every `RETRY` seconds;
---the client is told why only the first time. If it stops after the locomotive has been uncoupled from its train, the train is not as it has
---been: the dispatcher finishes the shunting by hand, and skips it (see `:skip()`), which may be done at any time.
---@class TrainShunting : Class
---@overload fun(timetable: ServerTimetable, stationIndex: integer, trackID: string): TrainShunting
local TrainShunting = Class:derive("TrainShunting")

---How many seconds of the simulation after the arrival of the train the shunting starts.
TrainShunting.START_DELAY = 90
---How many seconds the tracks of the train have to stay the same before the shunting starts: it stands.
local STAND_TIME = 10
---How often an action which has not started is tried again, in seconds.
TrainShunting.RETRY = 30

---Returns the actions of the shunting at the given station of the given timetable, or `nil` if there are none: the ones of the station,
---then the one leaving the groups of cars which go on to another timetable from there (`split`, see `Circulations:getSplitOnTheWay()`),
---all the cars but the ones of the groups going on in the train, which the locomotive keeps, and then the one taking the groups waiting
---there for the train (`join`, see `Circulations:getJoin()`), which come between the locomotive and the rest of the train.
---@param timetable Timetable The timetable.
---@param index integer The index of the station.
---@return TrainShuntingAction[]?
function TrainShunting.getActions(timetable, index)
	local data = (timetable --[[@as ServerTimetable]]).data
	local station = data and type(data.stations) == "table" and data.stations[index] or nil
	local actions = station and station.shunting
	local list = {}
	for i, action in ipairs(type(actions) == "table" and actions or {}) do
		table.insert(list, action)
	end
	local split = _Obj.circulations and _Obj.circulations:getSplitOnTheWay(timetable.id, index)
	if split then
		table.insert(list, {leave = true, split = split})
	end
	local join = _Obj.circulations and _Obj.circulations:getJoin(timetable.id, index)
	if join then
		table.insert(list, {join = {train = timetable.id, station = join}})
	end
	if #list == 0 then
		return nil
	end
	return list
end

---Returns the track the given train stands on at the current station of its timetable, whose shunting has not been done yet, or `nil`
---if it has no shunting there, or does not stand there: it has arrived there, or it starts there, and its front is on a track of the station.
---@param timetable Timetable The timetable of the train.
---@param done {timetable: Timetable, index: integer}? The station whose shunting has been done or skipped, if any.
---@return string?
function TrainShunting.findTrack(timetable, done)
	local index = timetable.currentStation
	local entry = timetable.stations[index]
	if not entry or index >= #timetable.stations or entry.departureAct or not (entry.arrivalAct or index == 1) then
		return nil
	end
	if done and done.timetable == timetable and done.index == index then
		return nil
	end
	if not TrainShunting.getActions(timetable, index) then
		return nil
	end
	local trackID = _Obj.trainTracker:getTracks(timetable.id)[1]
	if not trackID or _MapIndex:getStationForTrack(trackID) ~= entry.name then
		return nil
	end
	return trackID
end

---Creates the shunting of the train with the given timetable, standing on the given track at the given station, see `TrainShunting.findTrack()`.
---@param timetable ServerTimetable The timetable of the train.
---@param stationIndex integer The index of the station.
---@param trackID string The track.
function TrainShunting:new(timetable, stationIndex, trackID)
	self.timetable = timetable
	self.timetableID = timetable.id
	self.stationIndex = stationIndex
	self.trackID = trackID
	self.actions = assert(TrainShunting.getActions(timetable, stationIndex))
	---The number of the current action.
	self.action = 1
	---The current action under way, if any.
	---@type (OwnShuntingTask|LeaveCarsTask)?
	self.task = nil
	---@type "waiting"|"running"|"retry"|"stuck"|"done"
	self.state = "waiting"
	---When the train has arrived, as `Time:getInt()`: the shunting starts `START_DELAY` seconds after it.
	local arrival = timetable.stations[stationIndex].arrivalAct
	self.arrivedAt = (arrival or _CurrentTime):getInt()
	---The tracks of the train as they have been last, and since when, as `_Ticks`: it stands once they have stayed the same for `STAND_TIME`.
	---@type string?
	self.tracksKey = nil
	self.tracksSince = 0
	---When the action which has not started is tried again, as `_Ticks`.
	self.retryAt = 0
	---Whether the client has been told why an action has not started.
	self.told = false
	---Whether an action has started, so that the train needs a new plan once the shunting has finished.
	self.started = false
	---Whether the shunting has been skipped by the dispatcher.
	self.skipped = false
end

---Writes a message about the shunting to the log, and optionally to the client.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function TrainShunting:say(text, color)
	local message = Message("shunting.message", {locomotive = self.timetableID, text = text})
	if color then
		_Com:notify(message, color)
	else
		_Log.write(tostring(message), Severity.INFO)
	end
end

---Returns whether the shunting has finished, or has been skipped.
---@return boolean
function TrainShunting:isDone()
	return self.state == "done"
end

---Returns whether the shunting has started: the train is no longer just standing at the station.
---@return boolean
function TrainShunting:hasStarted()
	return self.state ~= "waiting" and self.state ~= "done"
end

---Advances the shunting. Called every second.
function TrainShunting:update()
	if self.timetable.currentStation ~= self.stationIndex then
		-- The train has left, e.g. by a route set by hand.
		self:stopTask()
		self.state = "done"
		return
	end
	if self.state == "waiting" then
		self:updateWaiting()
	elseif self.state == "running" then
		self:updateTask()
	elseif self.state == "retry" and _Ticks >= self.retryAt then
		self:startAction()
	end
end

---Starts the first action once the train has stood at the station for `START_DELAY` seconds since its arrival, and its tracks have stayed
---the same for `STAND_TIME` seconds, on the track of the station its front stands on then: the train has arrived once its front has entered
---a track of the station, and may have gone on from there, e.g. to the track its dispatcher has planned it onto, through a route set ahead.
---@private
function TrainShunting:updateWaiting()
	local tracks = _Obj.trainTracker:getTracks(self.timetableID)
	local key = table.concat(tracks, ",")
	if key ~= self.tracksKey then
		self.tracksKey, self.tracksSince = key, _Ticks
		return
	end
	-- Past midnight, the time of the day starts again.
	local stood = (_CurrentTime:getInt() - self.arrivedAt) % 86400
	if _Ticks < self.tracksSince + STAND_TIME or stood < TrainShunting.START_DELAY then
		return
	end
	local trackID = tracks[1]
	if not trackID or _MapIndex:getStationForTrack(trackID) ~= self.timetable.stations[self.stationIndex].name then
		return
	end
	self.trackID = trackID
	self:startAction()
end

---Returns the message which tells the client what the current action does.
---@private
---@return Message
function TrainShunting:getActionMessage()
	local action = self.actions[self.action]
	local values = {action = self.action, actions = #self.actions, count = action.drop or action.count, to = action.to, from = action.pickup}
	if action.join then
		return Message("trainShunting.join", {train = action.join.train, track = tostring(action.pickup)})
	end
	local split = action.split
	if split then
		local vehicles = split.vehicles and table.concat(split.vehicles, ", ") or "?"
		return Message(vehicles == "" and "trainShunting.splitNone" or "trainShunting.split", {vehicles = vehicles, next = split.carsNext})
	end
	if action.leave then
		values.count, values.track = action.leave, self.trackID
		return Message(action.leave == true and "trainShunting.leaveAll" or "trainShunting.leave", values)
	end
	if action.drop then
		return Message(action.couple and "trainShunting.dropCouple" or "trainShunting.drop", values)
	end
	return Message(action.count and "trainShunting.pickupCount" or "trainShunting.pickup", values)
end

---Returns the couplers the locomotive couples to the cars with: the ones it is coupled to its train with, if the simulator has told them
---(see `TrainTracker:getDriverCouplings()`), or else the ones of the passenger cars for a passenger train, and of the freight cars for the others,
---as for a run-around (see `RunAround:getCouplers()`).
---@private
---@return integer
function TrainShunting:getCouplers()
	local seen = _Obj.trainTracker:getDriverCouplings(self.timetableID)
	if seen then
		return seen
	end
	if self.timetable:getPriority() >= 2 then
		return ShuntingTask.PASSENGER_COUPLERS
	end
	return ShuntingTask.FREIGHT_COUPLERS
end

---Starts the current action: holds the track of the train and the other track of the action for the shunting (see `TrackHolds`).
---If it cannot start, it is tried again (see `:onFailed()`): nothing is told to the driver before the tracks of the action are known
---to be right and free, so that the train is left as it is otherwise.
---@private
function TrainShunting:startAction()
	if not _Obj:getTrack(self.trackID) then
		self:onFailed(Message("shunting.noShuntTarget", {track = self.trackID}), false)
		return
	end
	local action = self.actions[self.action]
	if action.leave then
		self:startLeaving(action)
		return
	end
	local join = action.join
	if join then
		-- The cars waiting for the train: on a track known once they wait there, which the train they have come by has left.
		local cars = _Obj.circulations:getWaitingCars(join.train, join.station)
		local other = cars and _Obj.circulations.findTrainOn(cars, self.timetableID)
		if not cars then
			self:onFailed(Message("trainShunting.joinWaiting", {train = join.train, station = join.station}), false)
			return
		elseif other then
			self:onFailed(Message("trainShunting.joinTrainWithCars", {train = join.train, track = cars, other = other}), false)
			return
		end
		action.pickup = cars
	end
	-- One of them, see `TimetableFile.checkShuntingAction()`.
	local other = assert(action.drop and action.to or action.pickup)
	local schematic = _MapIndex:getShuntingSchematicForTrack(self.trackID)
	local otherSchematic = _MapIndex:getShuntingSchematicForTrack(other)
	local problem = nil
	if not schematic then
		problem = Message("shunting.noShuntTarget", {track = self.trackID})
	elseif not otherSchematic then
		problem = Message("shunting.noShuntTarget", {track = other})
	elseif otherSchematic ~= schematic then
		problem = Message("shunting.otherSchematic", {tracks = self.trackID .. ", " .. other})
	elseif other == self.trackID then
		problem = action.drop and Message("trainShunting.dropOwnTrack") or Message("shunting.sameTrack")
	end
	local holds = _Obj.trackHolds
	local held = not problem and holds:findOthers({self.trackID, other}, TrackHoldHolder.SHUNTING, self.timetableID) or nil
	if held then
		problem = Message("shunting.trackHeld", {track = held.track, holder = TrackHold.describe(held.hold)})
	end
	if problem then
		self:onFailed(problem, false)
		return
	end
	self.started = true
	if not action.drop then
		action.through = self:findLeavingEnd(assert(schematic), other)
	end
	local task = OwnShuntingTask(assert(schematic), self.trackID, self.timetableID, action, self:getCouplers())
	-- Tried again quietly, see `:onFailed()`.
	task:begin(self:getActionMessage(), not self.told)
	holds:hold(self.trackID, TrackHoldHolder.SHUNTING, self.timetableID, action.drop and TrackHoldReason.SHUNTING_CARS or TrackHoldReason.SHUNTING_TARGET)
	holds:hold(other, TrackHoldHolder.SHUNTING, self.timetableID, action.drop and TrackHoldReason.SHUNTING_TARGET or TrackHoldReason.SHUNTING_CARS)
	self.task, self.state = task, "running"
end

---Returns the track next to the given one at the end the train leaves it through, going on from this station, see `LocoChange.findLeavingEnd()`,
---or `nil` if it cannot be told, e.g. for a timetable of no circulation, whose data is not known.
---@private
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@return string?
function TrainShunting:findLeavingEnd(schematic, trackID)
	local data = _Obj.circulations.timetables[self.timetableID]
	if type(data) ~= "table" or type(data.stations) ~= "table" then
		return nil
	end
	-- From this station on.
	local rest = {}
	for key, value in pairs(data) do
		rest[key] = value
	end
	rest.stations = {}
	for i = self.stationIndex, #data.stations do
		table.insert(rest.stations, data.stations[i])
	end
	return LocoChange.findLeavingEnd(schematic, trackID, self.timetableID, rest)
end

---Starts the given action leaving the last cars of the train on the track it stands on (see `LeaveCarsTask`).
---@private
---@param action TrainShuntingAction The action.
function TrainShunting:startLeaving(action)
	self.started = true
	local task = LeaveCarsTask(self.trackID, self.timetableID, action)
	task:begin(self:getActionMessage(), not self.told)
	self.task, self.state = task, "running"
end

---Advances the current action, and goes on to the next one once it has been done, or finishes the shunting after the last one.
---@private
function TrainShunting:updateTask()
	local task = assert(self.task)
	task:update()
	if not task:isDone() then
		return
	end
	task:releaseHolds()
	self.task = nil
	if not task.succeeded then
		self:onFailed(task.problem or Message("shunting.stopped", {locomotive = self.timetableID}), task.touched)
		return
	end
	if task.alone then
		-- The locomotive has come to the cars: the train stands there now.
		self.trackID = tostring(self.actions[self.action].pickup)
	end
	local join = self.actions[self.action].join
	if join then
		local cars = self.actions[self.action].pickup
		_Obj.circulations:takeCars(join.train, join.station)
		self:say(Message("join.done", {train = join.train, track = tostring(cars)}), NotificationColor.GREEN)
	end
	if self.action < #self.actions then
		self.action = self.action + 1
		self.told = false
		self:startAction()
		return
	end
	self.state = "done"
	self:say(Message("trainShunting.done"), NotificationColor.GREEN)
end

---Handles the current action which has not been done for the given reason. If the locomotive has not been uncoupled from its train yet,
---it is tried again after `RETRY` seconds, and the client is told only the first time, but the split of the train (see `TrainShunting.getActions()`)
---is given up, the client told in red, and the train goes on whole; otherwise the shunting waits for the dispatcher to finish it by hand
---and skip it (see `:skip()`).
---@private
---@param problem Message Why.
---@param touched boolean Whether the locomotive has been uncoupled from its train.
function TrainShunting:onFailed(problem, touched)
	if not touched and self.actions[self.action].split then
		_Com:notify(Message("split.notPossible", {train = self.timetableID, track = self.trackID, problem = problem}), NotificationColor.RED)
		if self.action < #self.actions then
			self.action = self.action + 1
			self.told = false
			self:startAction()
		else
			self.state = "done"
		end
		return
	end
	if touched then
		self.state = "stuck"
		self:say(Message("trainShunting.stuck", {problem = problem}), NotificationColor.RED)
		return
	end
	self.state, self.retryAt = "retry", _Ticks + TrainShunting.RETRY
	local message = Message("trainShunting.failed", {problem = problem, seconds = TrainShunting.RETRY})
	self:say(message, not self.told and NotificationColor.RED or nil)
	self.told = true
end

---Stops the current action, if any. The routes set for it stay.
---@private
function TrainShunting:stopTask()
	local task = self.task
	if task then
		task:stop()
		self.task = nil
	end
end

---Skips what is left of the shunting, e.g. after the dispatcher has finished it by hand: the train may leave. The routes set for it stay.
function TrainShunting:skip()
	self:stopTask()
	self.state, self.skipped = "done", true
	self:say(Message("trainShunting.skipped"), NotificationColor.ORANGE)
end

return TrainShunting
