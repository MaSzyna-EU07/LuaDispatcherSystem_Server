local LeaveCarsTask = require("lua.Shunting.LeaveCarsTask")
local LocoChange = require("lua.Shunting.LocoChange")
local OwnShuntingTask = require("lua.Shunting.OwnShuntingTask")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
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
---Cars waiting on the track the timetable starts from, while the train stands on another one, are not brought to it: the whole train backs to them,
---and departs from there (`backs`, see `OwnShuntingTask`). If it has not been able to for `BACKING_LIMIT`, they are taken as from any other track.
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
---How many seconds a train tries to back to the cars waiting on the track it starts from, before they are brought to it instead.
TrainShunting.BACKING_LIMIT = 10 * 60

---Returns the actions of the shunting at the given station of the given timetable, or `nil` if there are none: the ones of the station,
---then the one leaving the groups of cars which go on to another timetable from there (`split`, see `Circulations:getSplitOnTheWay()`),
---all the cars but the ones of the groups going on in the train, which the locomotive keeps, and then the ones taking the groups waiting
---there for the train (`join`, see `Circulations:getJoin()`), one for each train or start they come from, in the order they are taken,
---each at the end of the train it can be left from (`place`, see `TimetableFile.orderJoins()`), most often between the locomotive and the rest
---of the train. A locomotive without cars, taking two groups waiting already, takes the second
---one first, and brings it to the first one, which saves it the moves of coming to the first one and leaving it again (see `onto`).
---@param timetable Timetable The timetable.
---@param index integer The index of the station.
---@return TrainShuntingAction[]?
function TrainShunting.getActions(timetable, index)
	local data = (timetable --[[@as ServerTimetable]]).data
	local station = data and type(data.stations) == "table" and data.stations[index] or nil
	local actions = station and station.shunting
	local list = {}
	if type(actions) == "table" then
		for i, action in ipairs(actions) do
			table.insert(list, action)
		end
	end
	local split = _Obj.circulations and _Obj.circulations:getSplitOnTheWay(timetable.id, index)
	if split then
		table.insert(list, {leave = true, split = split})
	end
	local station, origins, places = nil, {}, {}
	if _Obj.circulations then
		station, origins, places = _Obj.circulations:getJoin(timetable.id, index)
	end
	if station then
		for i, origin in ipairs(origins) do
			table.insert(list, {join = {train = timetable.id, station = station, origin = origin}, place = places[origin]})
		end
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
	---Since when the train has tried to back to the cars waiting on the track it starts from, as `_Ticks`, see `:startAction()`.
	---@type integer?
	self.backsSince = nil
	---Whether an action has started, so that the train needs a new plan once the shunting has finished.
	self.started = false
	---Whether the shunting has been skipped by the dispatcher.
	self.skipped = false
end

---Tells a message about the shunting, see `ShuntingJob.tell()`.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function TrainShunting:say(text, color)
	ShuntingJob.tell(Message("shunting.message", {locomotive = self.timetableID, text = text}), color)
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
	if action.join and action.onto then
		return Message("trainShunting.joinOnto", {train = action.join.train, track = tostring(action.pickup), onto = action.onto})
	elseif action.join then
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
		local cars = _Obj.circulations:getWaitingCars(join.train, join.station, join.origin)
		local other = cars and _Obj.circulations.findTrainOn(cars, self.timetableID)
		if not cars and _Obj.circulations:areInTrain(join.train, join.origin) then
			-- Brought to the train already, e.g. by a shunting program.
			self:nextAction()
			return
		elseif not cars then
			self:onFailed(Message("trainShunting.joinWaiting", {train = join.train, station = join.station}), false)
			return
		elseif other then
			self:onFailed(Message("trainShunting.joinTrainWithCars", {train = join.train, track = cars, other = other}), false)
			return
		end
		action.pickup, action.onto, action.chained = cars, nil, nil
		self:chainJoin(action)
		action.backs = nil
		if self.stationIndex == 1 and not action.onto and cars ~= self.trackID and cars == _Obj.circulations:getStartTrack(join.train) then
			self.backsSince = self.backsSince or _Ticks
			action.backs = _Ticks < self.backsSince + TrainShunting.BACKING_LIMIT
		end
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
	local tracks = {self.trackID, other, action.onto}
	local held = not problem and _Obj.trackHolds:findOthers(tracks, TrackHoldHolder.SHUNTING, self.timetableID) or nil
	if held then
		problem = Message("shunting.trackHeld", {track = held.track, holder = TrackHold.describe(held.hold)})
	end
	if problem then
		self:onFailed(problem, false)
		return
	end
	self.started = true
	if not action.drop then
		action.through = self:findLeavingEnd(assert(schematic), action.onto or other)
		self:findPlace(action, assert(schematic))
	end
	local task = OwnShuntingTask(assert(schematic), self.trackID, self.timetableID, action, ShuntingJob.getCouplersOf(self.timetableID, self.timetable))
	-- Tried again quietly, see `:onFailed()`.
	task:begin(self:getActionMessage(), not self.told)
	task:holdTrack(self.trackID, action.drop and TrackHoldReason.SHUNTING_CARS or TrackHoldReason.SHUNTING_TARGET)
	task:holdTrack(other, action.drop and TrackHoldReason.SHUNTING_TARGET or TrackHoldReason.SHUNTING_CARS)
	if action.onto then
		task:holdTrack(action.onto, TrackHoldReason.SHUNTING_TARGET)
	end
	self.task, self.state = task, "running"
end

---Finds at which end of the train the cars of the given action are put, by the end of the train it has to be (`place`) and the one its locomotive
---is at now: at the other one than the locomotive (`atRear`), and whether the locomotive has to be run around the train after that (`runAround`),
---as the train leaves its track through the end the locomotive is at (see `:findLeavingEnd()`; if it cannot be told, it is taken to be that end).
---A train changing its direction here leaves through the other one, so the cars which have to be at its rear end come next to the locomotive.
---A train backing to the cars on the track it starts from (`backs`) comes to them from the right end instead, see `OwnShuntingTask:planBacks()`.
---@private
---@param action TrainShuntingAction The action.
---@param schematic Schematic The schematic.
function TrainShunting:findPlace(action, schematic)
	action.atRear, action.runAround = nil, nil
	if not action.place or action.backs then
		return
	end
	local head = _Obj.trainTracker:getHead(self.timetableID)
	local leavingEnd = self:findLeavingEnd(schematic, self.trackID)
	local turns = head ~= nil and leavingEnd ~= nil and head.track == self.trackID and head.from == leavingEnd
	action.atRear = (action.place == "rear") ~= turns
	action.runAround = action.atRear and not turns
end

---Has the given action taking the cars waiting for the train take the ones of the next action too, if the locomotive is without cars,
---the next action takes cars waiting at this station too, and they wait already, with no train on their track, the leaving end of the track
---of the cars of this action known: it takes the cars of the next action first, and brings them to the ones of this action (see `onto`),
---so that they are between the locomotive and these, as they are once taken one after another.
---@private
---@param action TrainShuntingAction The action, with the track of its cars.
function TrainShunting:chainJoin(action)
	local nextAction = self.actions[self.action + 1]
	local join = nextAction and nextAction.join
	if not join then
		return
	end
	local count, _, consistCount = OwnShuntingTask.countLocomotiveOf(self.timetableID)
	if not count or count ~= consistCount then
		return
	end
	local cars = _Obj.circulations:getWaitingCars(join.train, join.station, join.origin)
	local schematic = _MapIndex:getShuntingSchematicForTrack(self.trackID)
	if not cars or _Obj.circulations.findTrainOn(cars, self.timetableID) or not schematic
		or _MapIndex:getShuntingSchematicForTrack(cars) ~= schematic or _MapIndex:getShuntingSchematicForTrack(assert(action.pickup)) ~= schematic
		or not self:findLeavingEnd(schematic, assert(action.pickup)) then
		return
	end
	action.onto, action.pickup, action.chained = action.pickup, cars, nextAction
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

---Notes that the group of cars of the given train has joined this one on the given track, see `Circulations:takeCars()`: the client is told.
---@private
---@param join {train: string, station: string, origin: string} The group of cars.
---@param trackID string The track.
function TrainShunting:takeJoined(join, trackID)
	_Obj.circulations:takeCars(join.train, join.station, join.origin)
	self:say(Message("join.done", {train = join.train, track = trackID}), NotificationColor.GREEN)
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
	local action = self.actions[self.action]
	if task.alone or action.onto then
		-- The locomotive has come to the cars: the train stands there now.
		self.trackID = tostring(action.onto or action.pickup)
	end
	local join = action.join
	if join then
		self:takeJoined(join, tostring(action.onto or action.pickup))
	end
	local chained = action.chained
	if chained and chained.join then
		self:takeJoined(chained.join, tostring(action.pickup))
		-- Done with this one.
		self.action = self.action + 1
	end
	self:nextAction()
end

---Goes on to the next action once the current one has been done, or finishes the shunting after the last one.
---@private
function TrainShunting:nextAction()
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
