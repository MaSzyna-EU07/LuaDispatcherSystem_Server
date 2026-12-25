local Class = require("lua.core.class")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TrainTracker = require("lua.TrainTracker")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local Time = require("lua.core.Time")
local ShuntingProgramState = require("lua.core.Enums.ShuntingProgramState")
local ShuntingWaitReason = require("lua.core.Enums.ShuntingWaitReason")
local TimetableFile = require("lua.core.TimetableFile")
local Utils = require("lua.core.utils")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
local TrackHolds = require("lua.Dispatcher.TrackHolds")

---A shunting program of the file of the timetables (see `TimetableFile`): one shunting locomotive, found by its vehicle name in the scenery,
---which stands on its home track and does the tasks one after another, from the first one, each taking the cars from a track to another and
---going back home (see `ShuntingTask`). A task starts at the earliest at its time (see `TimetableFile.findShuntingTimes()`), once the task
---before it has finished and the locomotive stands on its home track; a late task starts at once. A task which fails or is stopped
---(see `Objects:stopShunting()`) pauses the program, as the cars may not stand where the next tasks expect them: it is resumed from that task,
---or the task is skipped, by a command (see `:resume()`, `:skip()`).
---
---A task may be tied to a train (see `TimetableFile.isTrainTask()`), standing at the station of the home track (see `:checkTrain()`):
---- after its arrival, the given minutes after it has entered its track there, the cars are taken from that track: all its vehicles but its
---  locomotive, which stays there, the shunting locomotive coming from the other end (`"stays"`); or, once its locomotive has left the track,
---  the cars left there (`"leaves"`); the track is remembered, so that several tasks can take the cars of one train;
---- before its departure, from the given minutes before its planned departure, the cars are brought to its track and coupled to it, from the end
---  away from its locomotive; the train waits for it (see `:holdsTrain()`), unless the program is paused.
---The client is told once if the train has not come `TRAIN_WAIT_LIMIT` after its time, and the program is paused if it has left without the task.
---
---The client is told the tasks of the program (see `:sendTasks()`), and its state and what it waits for whenever they change (see `:sendStatus()`).
---It can be started from any task (see `:startFrom()`), and its data loaded again from the file during the session (see `:reload()`).
---@class ShuntingProgram : Class
---@overload fun(data: table): ShuntingProgram
local ShuntingProgram = Class:derive("ShuntingProgram")

---How many seconds a train must have stood on a track of the station after its arrival for its cars to be looked for there, see `:noteArrival()`.
ShuntingProgram.ARRIVAL_STAND_TIME = 5
---After how many seconds without the locomotive on its home track, when a task could start, the client is told, once.
local LOCOMOTIVE_WAIT_LIMIT = 2 * 60
---The byte of each state of a program, as the client is told it (see `ShuntingProgramState`).
local STATES = {
	ready = ShuntingProgramState.READY,
	running = ShuntingProgramState.RUNNING,
	paused = ShuntingProgramState.PAUSED,
	stopped = ShuntingProgramState.STOPPED,
	done = ShuntingProgramState.DONE,
}

---What the current task does, by the state of its shunting (see `ShuntingTask`), while it goes on and does not move.
local TASK_REASONS = {
	planning = ShuntingWaitReason.PLANNING,
	coupling = ShuntingWaitReason.COUPLING,
	cutting = ShuntingWaitReason.COUPLING,
	uncoupling = ShuntingWaitReason.UNCOUPLING,
}

---What a program waits for, or does (see `ShuntingWaitReason`): the track, the train or the problem it names, and the time it gives, as the seconds
---of `_CurrentTime`.
---@alias ShuntingWait {reason: ShuntingWaitReason, by: string?, time: integer?}

---The state of a program, as the client is told it (see `:getStatus()`): the number of the current task and of all of them, and since when
---it has been so, as the seconds of `_CurrentTime`.
---Whether a new version of it waits for its task going on to finish, and whether it has been removed and stops then (see `:reload()`, `:remove()`).
---@alias ShuntingStatus {state: ShuntingProgramState, index: integer, count: integer, reason: ShuntingWaitReason?, by: string?, time: integer?, since: integer, pending: boolean, removing: boolean}

---After how many seconds of the simulation after the time of a task tied to a train, or after it could start if that is not known, without
---the train, the client is told, once.
local TRAIN_WAIT_LIMIT = 30 * 60

---Creates the program of the given data of the file. It starts on the first update, see `:update()`.
---@param data table The program, see `TimetableFile`.
function ShuntingProgram:new(data)
	self.id = tostring(data.id)
	---The JSON of the data of the program, as the client is told it, to tell whether it has changed when the file is loaded again (see `:reload()`).
	self.encoded = TimetableFile.encodeShuntingProgram(data)
	self.locomotive = tostring(data.locomotive)
	---The name of the locomotive as the simulator gives it, once it has been found (see `:findLocomotive()`): the simulator gives the names
	---of the vehicles in lower case, e.g. `sm42-550` for `SM42-550` in the scenery, and so is the name of the technical timetable of its driver,
	---and of the shunting it does, see `ShuntingTask`.
	---@type string?
	self.foundName = nil
	self.home = tostring(data.home)
	---@type table[]
	self.tasks = Utils.asTable(data.tasks)
	---The number of the current task.
	self.index = 1
	---`ready`: the current task waits for its time and for the locomotive; `running`: it goes on; `paused`: it has failed or been stopped;
	---`stopped`: the program has been stopped; `done`: all the tasks have been done.
	---@type "ready"|"running"|"paused"|"stopped"|"done"
	self.state = "ready"
	---The earliest starts of the tasks, found on the first update, see `TimetableFile.findShuntingTimes()`, and the time of the session they
	---have been found at, so that they are found the same way when the tasks change (see `:apply()`).
	---@type (Time|false)[]?
	self.times = nil
	---@type Time?
	self.timesFrom = nil
	---Why the program has been paused, see `:pause()`.
	---@type Message?
	self.problem = nil
	---What the current task waits for before it starts, see `:getStatus()`.
	---@type ShuntingWait?
	self.wait = nil
	---The state the client has been told last (see `:sendStatus()`): its text without the time it gives, to tell whether it has changed,
	---since when it has been so, and its text with that time.
	---@type string?
	self.statusKey = nil
	self.statusSince = 0
	---@type string?
	self.sentText = nil
	---The new data of the program, loaded again while a task went on, which it takes once that task has finished (see `:reload()`).
	---@type table?
	self.pending = nil
	---Whether the program has been removed from the file while a task went on: it is stopped once that task has finished. Once it has been
	---stopped, it is `removed`, and the program is no longer updated (see `Circulations:update()`).
	self.removing = false
	self.removed = false
	---The current task, while it goes on.
	---@type ShuntingTask?
	self.task = nil
	---Since when the locomotive has been waited for on its home track, as `_Ticks`, and whether the client has been told.
	---@type integer?
	self.waitingSince = nil
	self.waitTold = false
	---Whether the client has been told that the locomotive stands on its home track.
	self.locomotiveFound = false
	---The tracks of the current task while it goes on, see `:hasTrack()`, and the train it is tied to, if any.
	---@type {from: string, to: string}?
	self.taskTracks = nil
	---@type string?
	self.taskTrain = nil
	---What has been seen of the train of the current task, if it is tied to one (see `:checkTrain()`): the track it has stood on at the station
	---before its departure, since when it has been waited for, as the seconds of `_CurrentTime`, and whether the client has been told.
	---@type string?
	self.trainTrack = nil
	---@type integer?
	self.trainWaitSince = nil
	self.trainWaitTold = false
	---Since when the current task has waited for a track held for another move (see `:waitForTrack()`), as `_Ticks`, and whether the client
	---has been told.
	---@type integer?
	self.trackWaitSince = nil
	self.trackWaitTold = false
	---The trains of the tasks seen at the station after their arrival, by their timetable IDs: the track each has stood on, and when it has
	---arrived, as the seconds of `_CurrentTime`. Kept for all the tasks, so that the next ones take the cars left on that track, also after
	---the locomotive of the train has left them (see `:checkArrived()`).
	---@type table<string, {track: string, time: integer}>
	self.arrivals = {}
end

---Returns the schematic where the home track of this program has a shunting target, if any.
---@return Schematic?
function ShuntingProgram:getSchematic()
	return _MapIndex:getShuntingSchematicForTrack(self.home)
end

---Returns the name of the station of this program, where the trains of its tasks stop: of its home track, or of the tracks of its tasks
---(see `TimetableFile.getShuntingStation()`), or `nil` if there is none.
---@return string?
function ShuntingProgram:getStation()
	return TimetableFile.getShuntingStation({home = self.home, tasks = self.tasks}, function(trackID) return _MapIndex:getStationForTrack(trackID) end)
end

---Returns the index of the stop of the given timetable at the station of this program which its train has not left yet: after its arrival
---(`"arrival"`), at a station where it stands, not the first one, or before its departure (`"departure"`), where the dispatcher waits for it;
---or `nil` if there is none.
---@param timetable ServerTimetable The timetable.
---@param at "arrival"|"departure" Which.
---@return integer?
function ShuntingProgram:findStop(timetable, at)
	local station = self:getStation()
	for i, entry in ipairs(timetable.stations) do
		if entry.name == station and not entry.departureAct then
			if (at == "arrival" and i > 1 and ServerTimetable.isStop(entry)) or (at == "departure" and ServerTimetable.waitsForDeparture(timetable, entry)) then
				return i
			end
		end
	end
	return nil
end

---Returns the track the train of the given timetable stands on at the given stop, at the station of this program, if it stands there: it has
---arrived, or starts there, has not departed, and its front is on a track with a shunting target on the schematic of this program.
---@private
---@param timetable ServerTimetable The timetable.
---@param index integer The index of the stop.
---@return string?
function ShuntingProgram:findTrainTrack(timetable, index)
	local entry = timetable.stations[index]
	if timetable.currentStation ~= index or entry.departureAct or not (entry.arrivalAct or index == 1) then
		return nil
	end
	local head = _Obj.trainTracker:getHead(timetable.id)
	if not head or _MapIndex:getShuntingSchematicForTrack(head.track) ~= self:getSchematic() then
		return nil
	end
	return head.track
end

---Returns the number of the cars of the given train standing on the given track: the vehicles of its consist without a drive, or, if the consist
---is not known, the vehicles on the track but its locomotive.
---@private
---@param trainID string The timetable ID of the train.
---@param trackID string The track.
---@return integer
function ShuntingProgram:countTrainCars(trainID, trackID)
	local consist = _Obj.trainTracker:getConsist(trainID)
	if not consist then
		local track = _Obj:getTrack(trackID)
		return track and #track:getVehicles() - 1 or 0
	end
	local cars = 0
	for i, entry in ipairs(consist) do
		local _, engineType = _API:vehicleGetData(entry.vehicle)
		if not TrainTracker.isDrive(engineType) then
			cars = cars + 1
		end
	end
	return cars
end

---Returns the tracks of the current task, which is tied to a train, once it can start, see `ShuntingProgram`: the track of the cars, the target track,
---how many cars are taken, if not all of them, and whether its train is still there, so that the shunting locomotive comes to it from the end
---away from its locomotive. A train seen after its arrival is remembered (see `arrivals`, `:checkArrived()`). Returns `nil` while it waits,
---or `nil` and why the task cannot be done: no station is known, the train has left without it, or no cars are left.
---@private
---@param task table The task.
---@return {from: string, to: string, count: integer?, train: string?}?, Message?
function ShuntingProgram:checkTrain(task)
	local trainID = tostring(task.train)
	local seconds = (tonumber(task.minutes) or 0) * 60
	if not self:getStation() then
		return nil, Message("shunting.program.noStation")
	end
	local timetable = _Obj:getTimetable(trainID)
	local index = timetable and self:findStop(timetable, task.at)
	local trackID = (timetable and index) and self:findTrainTrack(timetable, index) or nil
	local arrived = task.at == "arrival" and self:noteArrival(trainID) or nil
	if arrived then
		return self:checkArrived(task, trainID, arrived, trackID == arrived.track and trackID or nil, seconds)
	end
	if self.trainTrack and not trackID then
		return nil, Message("shunting.program.trainGone", {train = trainID})
	elseif timetable and not index then
		return nil, Message("shunting.program.trainGone", {train = trainID})
	end
	local entry = (timetable and index) and timetable.stations[index] or nil
	local time = nil
	if entry and task.at == "arrival" then
		time = entry.arrival and entry.arrival:getInt() + seconds
	elseif entry and entry.departure then
		time = entry.departure:getInt() - seconds
	end
	if not trackID then
		self:waitForTrain(trainID, time)
		self.wait = {reason = ShuntingWaitReason.TRAIN, by = trainID, time = time}
		return nil
	elseif task.at == "arrival" then
		-- Not stood on its track yet (see `:noteArrival()`): its arrival counts once its front enters the station, e.g. late, after the time of the task.
		self.wait = {reason = ShuntingWaitReason.TRAIN, by = trainID, time = time}
		return nil
	end
	self.trainTrack = trackID
	if not time or _CurrentTime:getInt() < time then
		self.wait = {reason = ShuntingWaitReason.TRAIN_TIME, by = trainID, time = time}
		return nil
	end
	return {from = tostring(task.from), to = trackID, train = trainID}
end

---Notes where the given train stands after its arrival at the station of this program, if it has not been seen there yet (see `arrivals`),
---and returns where it has been seen, or `nil` if it has not. The track counts once the train has stood on it for `ARRIVAL_STAND_TIME`
---(see `TrainTracker:hasStood()`): its arrival is counted as soon as its front enters a track of the station, which may be another one
---it goes through to its stop.
---@private
---@param trainID string The timetable ID of the train.
---@return {track: string, time: integer}?
function ShuntingProgram:noteArrival(trainID)
	local arrived = self.arrivals[trainID]
	if arrived then
		return arrived
	end
	local timetable = _Obj:getTimetable(trainID)
	local index = timetable and self:findStop(timetable, "arrival")
	local trackID = (timetable and index) and self:findTrainTrack(timetable, index) or nil
	if not (timetable and index and trackID) then
		return nil
	end
	local stood = _Obj.trainTracker:hasStood(trainID, trackID, ShuntingProgram.ARRIVAL_STAND_TIME)
	if not stood then
		return nil
	end
	local entry = timetable.stations[index]
	arrived = {track = trackID, time = (entry.arrivalAct or _CurrentTime):getInt()}
	self.arrivals[trainID] = arrived
	return arrived
end

---Notes the arrivals of the trains of the tasks after their arrival not done yet, also while another task goes on, so that their tracks are known
---if their locomotives leave them before their tasks start (see `:noteArrival()`).
---@private
function ShuntingProgram:watchArrivals()
	for k = self.index, #self.tasks do
		local task = self.tasks[k]
		if TimetableFile.isTrainTask(task) and task.at == "arrival" then
			self:noteArrival(tostring(task.train))
		end
	end
end

---Returns whether a vehicle with a driver is on the given track, of any train, also of one under another name, e.g. a locomotive which has got
---the next timetable of its circulation there.
---@private
---@param track Track The track.
---@return boolean
function ShuntingProgram.hasDriver(track)
	for i, vehicle in ipairs(track:getVehicles()) do
		if _API:trainGetName(vehicle) then
			return true
		end
	end
	return false
end

---Returns the tracks of the current task after the arrival of its train, which has been seen on the given track (see `arrivals`), the given
---seconds after it has arrived, see `:checkTrain()`. While the train stands there, and its locomotive stays (`"stays"`), the cars are taken from it;
---once the locomotive has left them, or if it is to (`"leaves"`), the ones left there, as soon as no driver is on the track. So the cars of a train
---can be taken by several tasks, one after another, e.g. a number of them each time.
---@private
---@param task table The task.
---@param trainID string The timetable ID of the train.
---@param arrived {track: string, time: integer} Where it has stood after its arrival, and when it has arrived.
---@param standing string? The track it stands on now, if it is the same one.
---@param seconds integer How many seconds after its arrival the task starts.
---@return {from: string, to: string, count: integer?, train: string?}?, Message?
function ShuntingProgram:checkArrived(task, trainID, arrived, standing, seconds)
	if _CurrentTime:getInt() < arrived.time + seconds then
		self.wait = {reason = ShuntingWaitReason.TRAIN_TIME, by = trainID, time = arrived.time + seconds}
		return nil
	end
	local count = tonumber(task.count)
	if standing and task.trainLocomotive ~= "leaves" then
		local cars = self:countTrainCars(trainID, standing)
		if cars < 1 then
			return nil, Message("shunting.program.noTrainCars", {train = trainID, track = standing})
		end
		return {from = standing, to = tostring(task.to), count = count and math.min(count, cars) or cars, train = trainID}
	end
	local track = _Obj:getTrack(arrived.track)
	if not track or standing or ShuntingProgram.hasDriver(track) then
		self.wait = {reason = ShuntingWaitReason.TRAIN_LOCOMOTIVE, by = trainID}
		return nil
	elseif not track.occupied then
		return nil, Message("shunting.program.noTrainCars", {train = trainID, track = arrived.track})
	end
	return {from = arrived.track, to = tostring(task.to), count = count}
end

---Notes that the train of the current task is waited for, and tells the client once if it has not come `TRAIN_WAIT_LIMIT` after the given time,
---or after it has been waited for since, if that is not known.
---@private
---@param trainID string The timetable ID of the train.
---@param time integer? When it is to be there, as the seconds of `_CurrentTime`.
function ShuntingProgram:waitForTrain(trainID, time)
	self.trainWaitSince = self.trainWaitSince or _CurrentTime:getInt()
	local since = time or self.trainWaitSince
	local now = _CurrentTime:getInt()
	if not self.trainWaitTold and now >= since + TRAIN_WAIT_LIMIT then
		self.trainWaitTold = true
		self:say(Message("shunting.program.waitsForTrain", {task = self.index, train = trainID, minutes = math.floor((now - since) / 60)}), NotificationColor.ORANGE)
	end
end

---Returns whether a task of this program not done yet takes the cars of the given train after its arrival, so that they stay where the train
---has come. A stopped or finished program does not take them; a paused one may, once it is resumed.
---@param trainID string The timetable ID of the train.
---@return boolean
function ShuntingProgram:takesCarsOf(trainID)
	if self.state == "stopped" or self.state == "done" then
		return false
	end
	for i = self.index, #self.tasks do
		local task = self.tasks[i]
		if TimetableFile.isTrainTask(task) and tostring(task.train) == trainID and task.at == "arrival" then
			return true
		end
	end
	return false
end

---Returns whether the train of the given timetable waits for this program before its departure (see `ShuntingProgram`): the current task,
---going on, is tied to it, or a task not done yet is to bring the cars to it, from the given minutes before its planned departure from
---the station where it stands now. A paused, stopped or finished program does not hold it.
---@param trainID string The timetable ID of the train.
---@return boolean
function ShuntingProgram:holdsTrain(trainID)
	if self.state == "running" and self.taskTrain == trainID then
		return true
	elseif self.state ~= "ready" and self.state ~= "running" then
		return false
	end
	local timetable = _Obj:getTimetable(trainID)
	local index = timetable and self:findStop(timetable, "departure")
	if not (timetable and index and self:findTrainTrack(timetable, index)) then
		return false
	end
	local departure = timetable.stations[index].departure
	for k = self.index, #self.tasks do
		local task = self.tasks[k]
		if TimetableFile.isTrainTask(task) and tostring(task.train) == trainID and task.at == "departure" then
			local seconds = (tonumber(task.minutes) or 0) * 60
			if departure and _CurrentTime:getInt() >= departure:getInt() - seconds then
				return true
			end
		end
	end
	return false
end

---Tells the client the given message about this program, in the given color, or only writes it to the log without one.
---@param text Message The message.
---@param color NotificationColor? The color.
function ShuntingProgram:say(text, color)
	ShuntingJob.tell(Message("shunting.program.message", {program = self.id, text = text}), color)
end

---Returns the track the locomotive of this program stands on alone with its driver, if it is its home track, or `nil`. Its name is compared
---without regard to the case of the letters, see `foundName`.
---@private
---@return Track?
function ShuntingProgram:findLocomotive()
	local track = _Obj:getTrack(self.home)
	local driver = track and TrainCommands.findDriver(track)
	local name = driver and _API:vehicleGetSceneryName(driver)
	if name and name:lower() == self.locomotive:lower() then
		self.foundName = name
		return track
	end
	return nil
end

---Returns the name of the locomotive as the simulator gives it, or as given in the file while it has not been found, in lower case,
---as the simulator gives it.
---@private
---@return string
function ShuntingProgram:getName()
	return self.foundName or self.locomotive:lower()
end

---Advances the program: starts the current task once it is time and the locomotive stands on its home track, and goes on to the next one once
---it has finished, or pauses. Called every second, once the session runs.
function ShuntingProgram:update()
	if self.state == "ready" or self.state == "running" or self.state == "paused" then
		self:watchArrivals()
	end
	if self.state == "ready" then
		self:updateReady()
	elseif self.state == "running" then
		self:updateRunning()
	end
	self:sendStatus()
end

---Starts the current task, once it is time and the locomotive stands on its home track, see `:update()`.
---@private
function ShuntingProgram:updateReady()
	self.wait = nil
	self.timesFrom = self.timesFrom or Time({s = _CurrentTime:getInt()})
	self.times = self.times or TimetableFile.findShuntingTimes(self.tasks, self.timesFrom)
	if not self.times then
		-- A bad start, told when the file has been checked.
		self.state = "stopped"
		return
	end
	local task = self.tasks[self.index]
	local tracks
	if TimetableFile.isTrainTask(task) then
		local found, trainProblem = self:checkTrain(task)
		if trainProblem then
			self:pause(trainProblem)
			return
		elseif not found then
			return
		end
		tracks = found
	else
		local time = self.times[self.index]
		if not time or _CurrentTime:getInt() < time:getInt() then
			self.wait = {reason = ShuntingWaitReason.TIME, time = time and time:getInt() or nil}
			return
		end
		tracks = {from = tostring(task.from), to = tostring(task.to), count = tonumber(task.count)}
	end
	local track = self:findLocomotive()
	if not track then
		self.wait = {reason = ShuntingWaitReason.LOCOMOTIVE, by = self.home}
		self.waitingSince = self.waitingSince or _Ticks
		if not self.waitTold and _Ticks - self.waitingSince >= LOCOMOTIVE_WAIT_LIMIT then
			self.waitTold = true
			self:say(Message("shunting.program.waitsForLocomotive", {locomotive = self.locomotive, track = self.home, minutes = math.floor((_Ticks - self.waitingSince) / 60)}), NotificationColor.ORANGE)
		end
		return
	end
	self.waitingSince, self.waitTold = nil, false
	if not self.locomotiveFound then
		self.locomotiveFound = true
		self:say(Message("shunting.program.started", {locomotive = self.locomotive, track = self.home}), NotificationColor.GREEN)
	end
	-- Told once, not each time it is tried again while it waits for a track (see `:waitForTrack()`).
	if not self.trackWaitSince then
		if TimetableFile.isTrainTask(task) then
			self:say(Message("shunting.program.trainTask", {task = self.index, tasks = #self.tasks, from = tracks.from, to = tracks.to, train = tostring(task.train)}))
		else
			self:say(Message("shunting.program.task", {task = self.index, tasks = #self.tasks, from = tracks.from, to = tracks.to}))
		end
	end
	local passenger = TimetableFile.SHUNTING_CARS[task.cars] == true
	-- The cars brought to a train are coupled to it.
	local couple = task.couple ~= false or task.at == "departure"
	local options = {fill = task.count == TimetableFile.SHUNTING_FILL, pieces = task.pieces == true}
	local started, problem, held = _Obj:createShuntingTask(track, tracks.from, tracks.to, passenger, tracks.count, couple, tracks.train, options)
	if not started and held then
		self:waitForTrack(held)
		return
	elseif not started then
		self:pause(assert(problem))
		return
	end
	self.trackWaitSince, self.trackWaitTold = nil, false
	self.task, self.state = started, "running"
	self.taskTracks, self.taskTrain = {from = tracks.from, to = tracks.to}, tracks.train
end

---Forgets what has been seen of the current task: its tracks, its train and the waiting for it.
---@private
function ShuntingProgram:resetTask()
	self.taskTracks, self.taskTrain = nil, nil
	self.trainTrack, self.trainWaitSince, self.trainWaitTold = nil, nil, false
	self.trackWaitSince, self.trackWaitTold = nil, false
end

---Waits for the given track of the current task, held for another move, e.g. of another shunting locomotive (see `TrackHolds`), before
---the task starts: tries again each second. The client is told once after `TrackHolds.WAIT_LIMIT`.
---@private
---@param wait TrackHoldWait The track and its hold.
function ShuntingProgram:waitForTrack(wait)
	self.wait = {reason = ShuntingWaitReason.TRACK_HELD, by = TrackHolds.getWaitText(wait)}
	self.trackWaitSince = self.trackWaitSince or _Ticks
	if not self.trackWaitTold and _Ticks - self.trackWaitSince >= TrackHolds.WAIT_LIMIT then
		self.trackWaitTold = true
		local minutes = math.floor((_Ticks - self.trackWaitSince) / 60)
		self:say(Message("shunting.waitsForTrack", {track = wait.track, holder = TrackHolds.describeWait(wait), minutes = minutes}), NotificationColor.ORANGE)
	end
end

---Goes on to the next task once the current one has finished, or pauses the program if it has failed or been stopped, see `:update()`.
---@private
function ShuntingProgram:updateRunning()
	local task = assert(self.task)
	if not task:isDone() then
		return
	end
	self.task = nil
	self.taskTrain = nil
	if self.removing then
		self:finishRemoval()
		return
	end
	-- The data loaded again meanwhile: from the next task on, or from this one again once the program is resumed.
	local pending = self.pending
	if pending then
		self.pending = nil
		self:apply(pending)
		self:say(Message("shunting.program.changed", {task = task.succeeded and self.index + 1 or self.index}), NotificationColor.ORANGE)
	end
	if task.succeeded then
		self:next()
	elseif self.index > #self.tasks then
		self:finish()
	else
		self:pause(task.problem or Message("shunting.program.taskStopped"))
	end
end

---Goes on to the next task, or finishes the program after the last one.
---@private
function ShuntingProgram:next()
	self:resetTask()
	self.index = self.index + 1
	if self.index > #self.tasks then
		self:finish()
	else
		self.state = "ready"
	end
end

---Finishes the program, all its tasks done: its current task is the one after the last one, so that the first new one starts once it has got more
---(see `:reload()`).
---@private
function ShuntingProgram:finish()
	self.state, self.index = "done", #self.tasks + 1
	self:say(Message("shunting.program.done"), NotificationColor.GREEN)
end

---Pauses the program at the current task, for the given reason, which the client is told.
---@private
---@param problem Message Why.
function ShuntingProgram:pause(problem)
	self.state, self.problem = "paused", problem
	self:say(Message("shunting.program.paused", {task = self.index, problem = problem}), NotificationColor.RED)
end

---Resumes the paused program from its current task, which starts at once if its time has passed. Returns whether it has been paused.
---@return boolean
function ShuntingProgram:resume()
	if self.state ~= "paused" then
		return false
	end
	self.state = "ready"
	self:resetTask()
	self:say(Message("shunting.program.resumed", {task = self.index}), NotificationColor.GREEN)
	return true
end

---Skips the current task of the paused program, and goes on to the next one. Returns whether it has been paused.
---@return boolean
function ShuntingProgram:skip()
	if self.state ~= "paused" then
		return false
	end
	self:say(Message("shunting.program.skipped", {task = self.index}), NotificationColor.ORANGE)
	self:next()
	return true
end

---Stops the task going on, if any, whose routes set stay.
---@private
function ShuntingProgram:stopTask()
	if self.task then
		self.task:stop()
		_Obj.shuntingTasks[self.task.timetableID] = nil
		self.task = nil
	end
	self.taskTrain = nil
end

---Stops the program, and its task going on, whose routes set stay.
function ShuntingProgram:stop()
	self:stopTask()
	self.state = "stopped"
	self:say(Message("shunting.program.stopped"), NotificationColor.ORANGE)
end

---Starts the program from the given task, in any state: the task going on is stopped, its routes set stay, and the given one starts at its time,
---or at once if it has passed, or after the arrival or before the departure of its train. Returns whether the program has such a task.
---@param index integer The number of the task.
---@return boolean
function ShuntingProgram:startFrom(index)
	if index < 1 or index > #self.tasks then
		return false
	end
	self:stopTask()
	self:resetTask()
	self.index, self.state, self.problem = index, "ready", nil
	self.waitingSince, self.waitTold = nil, false
	self:say(Message("shunting.program.startedFrom", {task = index}), NotificationColor.GREEN)
	return true
end

---Takes the given data of the program, loaded again from the file (see `Circulations:reloadShunting()`), if it has changed: at once, from
---the current task, or, while a task goes on, once it has finished, from the next one (see `:updateRunning()`). A finished program which has got
---more tasks goes on with the first new one, and one which has got fewer tasks than the current one finishes. The trains seen after their
---arrival are kept.
---@param data table The program, see `TimetableFile`.
function ShuntingProgram:reload(data)
	self.removing = false
	if TimetableFile.encodeShuntingProgram(data) == self.encoded then
		self.pending = nil
		return
	end
	if self.state == "running" then
		self.pending = data
		self:say(Message("shunting.program.changedAfterTask"), NotificationColor.ORANGE)
		return
	end
	self:apply(data)
	self:say(Message("shunting.program.changed", {task = self.index}), NotificationColor.ORANGE)
	if self.state == "done" and self.index <= #self.tasks then
		self.state = "ready"
	elseif (self.state == "ready" or self.state == "paused") and self.index > #self.tasks then
		self:finish()
	end
	if self.state == "ready" then
		self:resetTask()
	end
end

---Sets the given data of the program, keeping its current task number, and tells the client its tasks.
---@private
---@param data table The program, see `TimetableFile`.
function ShuntingProgram:apply(data)
	self.encoded = TimetableFile.encodeShuntingProgram(data)
	local locomotive = tostring(data.locomotive)
	if locomotive:lower() ~= self.locomotive:lower() then
		self.foundName, self.locomotiveFound = nil, false
	end
	self.locomotive = locomotive
	self.home = tostring(data.home)
	self.tasks = Utils.asTable(data.tasks)
	self.times = self.timesFrom and TimetableFile.findShuntingTimes(self.tasks, self.timesFrom) or nil
	self:sendTasks()
end

---Stops the program, as it has been removed from the file (see `Circulations:reloadShunting()`): at once, or once its task going on has
---finished. Returns whether it is kept until then.
---@return boolean
function ShuntingProgram:remove()
	if self.state == "running" then
		self.removing = true
		self:say(Message("shunting.program.removedAfterTask"), NotificationColor.ORANGE)
		return true
	end
	self:finishRemoval()
	return false
end

---Stops the program removed from the file, see `:remove()`, and tells the client that it is gone.
---@private
function ShuntingProgram:finishRemoval()
	self:stopTask()
	self.state, self.removing, self.removed = "stopped", false, true
	self:say(Message("shunting.program.removed"), NotificationColor.ORANGE)
	_Com:setShuntingTasks(self.id, nil)
end

---Tells the client the tasks of this program, as the server does them (`SET_SHUNTING_TASKS`).
function ShuntingProgram:sendTasks()
	_Com:setShuntingTasks(self.id, self.encoded)
end

---Returns the state of this program, as the client is told it: what the current task waits for before it starts, or what it does while it goes on,
---or why the program has been paused.
---@return ShuntingStatus
function ShuntingProgram:getStatus()
	local status = {state = STATES[self.state], index = self.index, count = #self.tasks, since = self.statusSince, pending = self.pending ~= nil, removing = self.removing}
	local wait = nil
	local task = self.task
	if self.state == "ready" then
		wait = self.wait
	elseif self.state == "running" and task then
		if task.state == "planning" and task.trackWait then
			wait = {reason = ShuntingWaitReason.TRACK_HELD, by = TrackHolds.getWaitText(task.trackWait)}
		elseif task.state == "moving" and task.waitingFor then
			wait = {reason = ShuntingWaitReason.ROUTE, by = task.waitingFor}
		elseif task.state == "moving" then
			wait = {reason = ShuntingWaitReason.MOVE, by = task.current and task.current.target}
		elseif TASK_REASONS[task.state] then
			wait = {reason = TASK_REASONS[task.state]}
		end
	elseif self.state == "paused" and self.problem then
		wait = {reason = ShuntingWaitReason.PROBLEM, by = Message.toText(self.problem, "pl")}
	end
	if wait then
		status.reason, status.by, status.time = wait.reason, wait.by, wait.time
	end
	return status
end

---Tells the client the state of this program (`SET_SHUNTING_PROGRAM`, see `:getStatus()`), if it has changed since it has been told last.
---Since when it has been so changes only with the state, the task, what it waits for and what that names, not with the time it gives.
---Nothing is told once the program has been removed (see `:finishRemoval()`), nor for the second between a task and the next one, which has not
---been checked yet, so it is not known what it waits for.
function ShuntingProgram:sendStatus()
	if self.removed then
		return
	end
	local status = self:getStatus()
	if status.state == ShuntingProgramState.READY and not status.reason then
		return
	end
	local key = table.concat({status.state, status.index, status.count, tostring(status.reason), status.by or "", tostring(status.pending), tostring(status.removing)}, "\t")
	if key ~= self.statusKey then
		self.statusKey, self.statusSince = key, _CurrentTime:getInt()
		status.since = self.statusSince
	end
	local text = key .. "\t" .. tostring(status.time) .. "\t" .. self.locomotive
	if text == self.sentText then
		return
	end
	self.sentText = text
	_Com:setShuntingProgram(self.id, self.locomotive, status)
end

---Returns whether the given track is one of this program: its home track, the tracks of its current task, also the track of its train
---once it has started, or a track its locomotive is on.
---@param track Track The track.
---@return boolean
function ShuntingProgram:hasTrack(track)
	local task = self.tasks[self.index]
	local tracks = self.taskTracks
	if track.id == self.home or (task and (task.from == track.id or task.to == track.id)) then
		return true
	elseif tracks and (tracks.from == track.id or tracks.to == track.id) then
		return true
	end
	return _Obj.trainTracker:isOnTrack(self:getName(), track)
end

return ShuntingProgram
