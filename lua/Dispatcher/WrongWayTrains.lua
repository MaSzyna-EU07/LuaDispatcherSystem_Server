local Class = require("lua.core.class")
local Message = require("lua.core.Message")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local TrainWays = require("lua.core.TrainWays")
local TrainCommands = require("lua.Dispatcher.TrainCommands")

---The trains which stand the wrong way: their way leads on only the other way than they go. Their drivers are told to change the cab,
---see `:update()`.
---@class WrongWayTrains : Class
---@overload fun(): WrongWayTrains
local WrongWayTrains = Class:derive("WrongWayTrains")

---Creates the check of the trains, with no train checked yet.
function WrongWayTrains:new()
	---The front each train has been checked to stand the wrong way at last, as `track|from`, keyed by the timetable ID, see `:update()`.
	---@type table<string, string>
	self.checked = {}
end

---Forgets that the given train has been checked, e.g. as it has got a new timetable, with which it may go the other way.
---@param timetableID string The timetable ID of the train.
function WrongWayTrains:forget(timetableID)
	self.checked[timetableID] = nil
end

---Has the driver of each train which stands the wrong way change the cab, so that it goes the way of its timetable: a train which has not moved
---since its timetable has been issued (see `TrainTracker:hasMoved()`), whose direction is known, which no dispatcher leads (e.g. one standing
---on a line, going away from the station it should go to), and whose way leads on only the other way (see `TrainWays.leadsOnFrom()`).
---A dispatcher leads a train standing on its schematic itself, see `DispatcherTrain:changeCabIfNeeded()`. The driver gets `Change_direction`
---if a driver's cab leads the train the other way (see `TrainTracker:canReverse()`), and the train tracker turns the front of the train around
---when it sees the driver in the other cab, or once the driver has had the time (see `TrainTracker:getCabChangeLeft()`, also for the cab
---changes of the dispatchers, which end here too). A train placed at the start of its circulation changes the cab at once, and the client
---is not told (see `TrainTracker:setPrepared()`). A train which no driver's cab leads the other way, standing on a track of a station,
---gets its locomotive run around it by the dispatcher of the station once it leads the train. Otherwise the client is told. Each train is checked once for each place of its front, and
---not while its driver changes the cab. Done only if the simulator tells the cabs (see `API:canReadCabs()`). Called every second.
function WrongWayTrains:update()
	if not _API:canReadCabs() then
		return
	end
	for i, id in ipairs(_Obj:getTimetableList()) do
		local timetable = _Obj:assertGetTimetable(id)
		-- Read each second, so that the cab change of a train no dispatcher looks at turns its front around soon, see `TrainTracker:hasTurnedAround()`.
		_Obj.trainTracker:getConsist(id)
		local changing = _Obj.trainTracker:getCabChangeLeft(id) ~= nil
		local head = _Obj.trainTracker:getHead(id)
		local key = head and head.tile and head.dir and string.format("%s|%s", head.track, tostring(head.from))
		if key and not changing and self.checked[id] ~= key and not timetable:isFinished() and not _Obj:getRunAround(id)
			and not _Obj:holdsForTrainShunting(timetable)
			and not _Obj.trainTracker:hasMoved(id) and not _Obj:isDispatched(id) then
			self.checked[id] = key
			self:turnIfStandingTheWrongWay(timetable, assert(head))
		end
	end
end

---Has the driver of the given train change the cab if its way leads on only the other way than it goes, see `:update()`.
---@private
---@param timetable Timetable The timetable of the train.
---@param head TrainHead The front of the train, with its direction.
function WrongWayTrains:turnIfStandingTheWrongWay(timetable, head)
	local tile, dir = assert(head.tile), assert(head.dir)
	if TrainWays.leadsOnFrom(timetable, {tile = tile, dir = dir}) or not TrainWays.leadsOnFrom(timetable, {tile = tile, dir = _Dir.invertDir(dir)}) then
		return
	end
	local canReverse = _Obj.trainTracker:canReverse(timetable.id)
	if canReverse == false and _MapIndex:getStationForTrack(head.track) then
		-- The dispatcher of the station has its locomotive run around it, see `DispatcherTrain:changeCabIfNeeded()`.
		return
	end
	if canReverse ~= true then
		local message = Message("train.wrongWayNoCab", {train = timetable.id})
		_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
		return
	end
	local sent, problem = TrainCommands.send(_Obj:assertGetTrack(head.track), "Change_direction", 0, 0, timetable.id)
	if sent then
		_Obj.trainTracker:startCabChange(timetable.id)
	end
	if sent and _Obj.trainTracker:isPrepared(timetable.id) then
		-- Placed at the start of its circulation, see `TrainTracker:setPrepared()`: its crew sits in the right cab at once, which is no news.
		_Log.write(string.format("Train %s, placed at the start of its circulation, stands the wrong way: its driver changes the cab at once", timetable.id), Severity.INFO)
		return
	end
	local message = sent and Message("train.wrongWayCabChange", {train = timetable.id})
		or Message("train.wrongWayCannotTell", {train = timetable.id, problem = problem})
	_Com:notify(message, sent and NotificationColor.GREEN or NotificationColor.ORANGE, sent and Severity.INFO or Severity.ERROR)
end

return WrongWayTrains
