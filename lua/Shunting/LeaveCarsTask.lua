local OwnShuntingTask = require("lua.Shunting.OwnShuntingTask")
local Severity = require("lua.core.Utils.LogSeverity")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local Class = require("lua.core.class")

---The action of the shunting of a train with its own locomotive (see `TrainShunting`) which leaves the given number of the cars at the end
---of the train, or all of them, on the track the train stands on (`leave`, see `TrainShuntingAction`): its driver is told to uncouple the cars
---past the ones the locomotive keeps (`Shunt <kept> 0`), and to stand (`ShuntVelocity 0 0`). No move is made, so the locomotive stays
---at the front of the train, and goes on with the cars it keeps, or alone. Done once the consist of the driver has as many vehicles as
---the locomotive and the cars it keeps, and then `STAND_DELAY`.
---
---It has the methods of `OwnShuntingTask` the shunting of the train uses. The number of the cars is told by the consist of the train
---(see `API:canReadConsists()`); without it, only all the cars can be left.
---@class LeaveCarsTask : Class
---@overload fun(trackID: string, timetableID: string, action: TrainShuntingAction): LeaveCarsTask
local LeaveCarsTask = Class:derive("LeaveCarsTask")

---How many seconds to wait for the cars to be uncoupled before the action is stopped.
local CUT_LIMIT = 300
---How many seconds to wait for the uncoupling when the simulator does not tell the consists (see `API:canReadConsists()`).
local BLIND_CUT_TIME = 30
---How many seconds the locomotive stands after the uncoupling before the action is done.
local STAND_DELAY = 10

---Creates the action, see `LeaveCarsTask`. Call `:begin()`.
---@param trackID string The track the train stands on.
---@param timetableID string The timetable ID of the train.
---@param action TrainShuntingAction The action, with `leave`.
function LeaveCarsTask:new(trackID, timetableID, action)
	self.trackID = trackID
	self.timetableID = timetableID
	---How many cars are left, `true` for all of them.
	self.leave = assert(action.leave)
	---@type "starting"|"cutting"|"standing"|"done"
	self.state = "starting"
	---Whether the driver has been told to uncouple the cars: if the action stops after that, the train is not as it has been.
	self.touched = false
	---Whether the action has been done.
	self.succeeded = false
	---Why the action has stopped, if it has.
	---@type Message?
	self.problem = nil
	---How many vehicles the consist of the driver has once the cars have been uncoupled, if known.
	---@type integer?
	self.keptLength = nil
	---How many cars the locomotive keeps, and how many it leaves.
	self.kept, self.left = 0, 0
	self.waitingSince, self.cutAt = 0, nil
end

---Starts the action, telling the given message about it to the log, and to the client if told so.
---@param message Message The message.
---@param tell boolean Whether the client is told, e.g. not when it is tried again.
function LeaveCarsTask:begin(message, tell)
	self:say(message, tell and NotificationColor.GREEN or nil)
end

---Writes a message about the action to the log, and optionally to the client.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function LeaveCarsTask:say(text, color)
	local message = Message("shunting.message", {locomotive = self.timetableID, text = text})
	if color then
		_Com:notify(message, color)
	else
		_Log.write(tostring(message), Severity.INFO)
	end
end

---Returns whether the action has finished, done or stopped.
---@return boolean
function LeaveCarsTask:isDone()
	return self.state == "done"
end

---Stops the action for the given reason, which is kept (see `problem`) and written to the log.
---@private
---@param problem Message Why.
function LeaveCarsTask:fail(problem)
	self.problem = problem
	self:say(problem)
	self.state = "done"
end

---Stops the action.
function LeaveCarsTask:stop()
	self.state = "done"
end

---Releases the tracks held for the action: none, as the train stands on its own track.
function LeaveCarsTask:releaseHolds()
end

---Executed when the hold of a track for the action has been released by hand: none are held.
---@param trackID string The track.
function LeaveCarsTask:onHoldReleased(trackID)
end

---Sends the given command to the driver of the train.
---@private
---@param str string The command.
---@param num1 number The first value.
---@param num2 number The second value.
---@return boolean
function LeaveCarsTask:send(str, num1, num2)
	local sent, problem = TrainCommands.send(_Obj:assertGetTrack(self.trackID), str, num1, num2, self.timetableID)
	if not sent then
		self:fail(Message("shunting.cannotSend", {command = string.format("%s %s %s", str, num1, num2), problem = problem}))
	end
	return sent
end

---Advances the action. Called every second.
function LeaveCarsTask:update()
	if self.state == "starting" then
		self:start()
	elseif self.state == "cutting" then
		self:updateCutting()
	elseif self.state == "standing" and _Ticks >= assert(self.cutAt) + STAND_DELAY then
		_Obj.trainTracker:findDirectionByCab(self.timetableID)
		self.state, self.succeeded = "done", true
	end
end

---Counts the cars of the train, and tells the driver to uncouple the ones left. A train without cars has nothing to leave: the action is done.
---@private
function LeaveCarsTask:start()
	local locomotive, _, length = OwnShuntingTask.countLocomotiveOf(self.timetableID)
	if locomotive and length then
		local cars = length - locomotive
		if cars == 0 then
			self:say(Message("trainShunting.noCars"))
			self.state, self.succeeded = "done", true
			return
		end
		self.kept = self.leave == true and 0 or math.max(0, cars - self.leave --[[@as integer]])
		self.left, self.keptLength = cars - self.kept, locomotive + self.kept
	elseif self.leave ~= true then
		self:fail(Message("trainShunting.consistUnknown"))
		return
	end
	if not self:send("Shunt", self.kept, 0) then
		return
	end
	self.touched, self.state, self.waitingSince = true, "cutting", _Ticks
end

---Waits until the cars have been uncoupled: the consist of the driver has as many vehicles as the locomotive and the cars it keeps
---(see `keptLength`), or `BLIND_CUT_TIME` without the consists known. Then tells the driver to stand.
---@private
function LeaveCarsTask:updateCutting()
	local consist = self.keptLength and _Obj.trainTracker:getConsist(self.timetableID) or nil
	local cut
	if consist then
		cut = #consist <= assert(self.keptLength)
	else
		cut = _Ticks >= self.waitingSince + BLIND_CUT_TIME
	end
	if not cut then
		if _Ticks >= self.waitingSince + CUT_LIMIT then
			self:fail(Message("trainShunting.notLeft", {seconds = CUT_LIMIT}))
		end
		return
	end
	self.cutAt, self.state = _Ticks, "standing"
	self:send("ShuntVelocity", 0, 0)
	self:say(Message("trainShunting.left", {count = consist and self.left or "?", kept = self.kept}))
end

return LeaveCarsTask
