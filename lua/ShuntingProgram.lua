local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local TimetableFile = require("lua.core.TimetableFile")
local Utils = require("lua.core.utils")
local TrainCommands = require("lua.TrainCommands")

---A shunting program of the file of the timetables (see `TimetableFile`): one shunting locomotive, found by its vehicle name in the scenery,
---which stands on its home track and does the tasks one after another, from the first one, each taking the cars from a track to another and
---going back home (see `ShuntingTask`). A task starts at the earliest at its time (see `TimetableFile.findShuntingTimes()`), once the task
---before it has finished and the locomotive stands on its home track; a late task starts at once. A task which fails or is stopped
---(see `Objects:stopShunting()`) pauses the program, as the cars may not stand where the next tasks expect them: it is resumed from that task,
---or the task is skipped, by a command (see `:resume()`, `:skip()`).
---@class ShuntingProgram : Class
---@overload fun(data: table): ShuntingProgram
local ShuntingProgram = Class:derive("ShuntingProgram")

---After how many seconds without the locomotive on its home track, when a task could start, the client is told, once.
local LOCOMOTIVE_WAIT_LIMIT = 2 * 60

---Creates the program of the given data of the file. It starts on the first update, see `:update()`.
---@param data table The program, see `TimetableFile`.
function ShuntingProgram:new(data)
	self.id = tostring(data.id)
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
	---The earliest starts of the tasks, found on the first update, see `TimetableFile.findShuntingTimes()`.
	---@type Time[]?
	self.times = nil
	---The current task, while it goes on.
	---@type ShuntingTask?
	self.task = nil
	---Since when the locomotive has been waited for on its home track, as `_Ticks`, and whether the client has been told.
	---@type integer?
	self.waitingSince = nil
	self.waitTold = false
	---Whether the client has been told that the locomotive stands on its home track.
	self.locomotiveFound = false
end

---Tells the client the given message about this program, in the given color, or only writes it to the log without one.
---@private
---@param text Message The message.
---@param color NotificationColor? The color.
function ShuntingProgram:say(text, color)
	local message = Message("shunting.program.message", {program = self.id, text = text})
	if color then
		_Com:notify(message, color)
	else
		_Log.write(tostring(message), Severity.INFO)
	end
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
	if self.state == "ready" then
		self:updateReady()
	elseif self.state == "running" then
		self:updateRunning()
	end
end

---Starts the current task, once it is time and the locomotive stands on its home track, see `:update()`.
---@private
function ShuntingProgram:updateReady()
	self.times = self.times or TimetableFile.findShuntingTimes(self.tasks, _CurrentTime)
	if not self.times then
		-- A bad start, told when the file has been checked.
		self.state = "stopped"
		return
	end
	if _CurrentTime:getInt() < self.times[self.index]:getInt() then
		return
	end
	local track = self:findLocomotive()
	if not track then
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
	local task = self.tasks[self.index]
	self:say(Message("shunting.program.task", {task = self.index, tasks = #self.tasks, from = tostring(task.from), to = tostring(task.to)}))
	local passenger = TimetableFile.SHUNTING_CARS[task.cars] == true
	local started, problem = _Obj:createShuntingTask(track, tostring(task.from), tostring(task.to), passenger, tonumber(task.count), task.couple ~= false)
	if not started then
		self:pause(assert(problem))
		return
	end
	self.task, self.state = started, "running"
end

---Goes on to the next task once the current one has finished, or pauses the program if it has failed or been stopped, see `:update()`.
---@private
function ShuntingProgram:updateRunning()
	local task = assert(self.task)
	if not task:isDone() then
		return
	end
	self.task = nil
	if not task.succeeded then
		self:pause(task.problem or Message("shunting.program.taskStopped"))
		return
	end
	self:next()
end

---Goes on to the next task, or finishes the program after the last one.
---@private
function ShuntingProgram:next()
	self.index = self.index + 1
	if self.index > #self.tasks then
		self.state = "done"
		self:say(Message("shunting.program.done"), NotificationColor.GREEN)
	else
		self.state = "ready"
	end
end

---Pauses the program at the current task, for the given reason, which the client is told.
---@private
---@param problem Message Why.
function ShuntingProgram:pause(problem)
	self.state = "paused"
	self:say(Message("shunting.program.paused", {task = self.index, problem = problem}), NotificationColor.RED)
end

---Resumes the paused program from its current task, which starts at once if its time has passed. Returns whether it has been paused.
---@return boolean
function ShuntingProgram:resume()
	if self.state ~= "paused" then
		return false
	end
	self.state = "ready"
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

---Stops the program, and its task going on, whose routes set stay.
function ShuntingProgram:stop()
	if self.task then
		self.task:stop()
		_Obj.shuntingTasks[self.task.timetableID] = nil
		self.task = nil
	end
	self.state = "stopped"
	self:say(Message("shunting.program.stopped"), NotificationColor.ORANGE)
end

---Returns whether the given track is one of this program: its home track, the tracks of its current task, or a track its locomotive is on.
---@param track Track The track.
---@return boolean
function ShuntingProgram:hasTrack(track)
	local task = self.tasks[self.index]
	if track.id == self.home or (task and (task.from == track.id or task.to == track.id)) then
		return true
	end
	return _Obj.trainTracker:isOnTrack(self:getName(), track)
end

return ShuntingProgram
