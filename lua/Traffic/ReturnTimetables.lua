local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Circulations = require("lua.Traffic.Circulations")
local Message = require("lua.core.Message")
local TimetableFile = require("lua.core.TimetableFile")
local Parking = require("lua.Shunting.Parking")
local TrainCommands = require("lua.Dispatcher.TrainCommands")

---How long after a train has finished its timetable it gets its return timetable, in seconds, so that it has stopped by then.
local ISSUE_DELAY = 60
---The time to turn around, in minutes, if the timetable does not give it: for a train whose driver changes the cab, and for one whose
---locomotive runs around it.
local TURNAROUND_CAB_CHANGE = 10
local TURNAROUND_RUN_AROUND = 20
---How many seconds to wait before trying again to park a train which has finished its circulation, when no parking track can take it.
local PARKING_RETRY = 60
---How many seconds the train of a finished timetable must have stood before its locomotive is changed (see `TrainTracker:hasStood()`):
---its arrival counted as soon as it has entered a track of the station, it may still go on to its stop, and the shunting programs note
---where it stands after `ShuntingProgram.ARRIVAL_STAND_TIME`, before the train is known by its locomotive alone.
local LOCO_CHANGE_STAND_TIME = 10
---How many seconds to wait for the train to split after its driver has been told to uncouple the cars left behind (see `:splitCars()`),
---before it goes on as it is.
local SPLIT_TIMEOUT = 60
---How many seconds after the train has split its locomotive with no next timetable stands before it goes to a parking track.
local SPLIT_STAND_DELAY = 10

---The return timetables of the trains which finish their timetables on the map and turn around there: a timetable with the field `"return"`
---gets the next one when it is finished. It is the mirror of the finished timetable (see `ReturnTimetables.mirror()`), under the other number
---of its pair (see `ReturnTimetables.getNumber()`), departing once the train has turned around (see `ReturnTimetables.getStartTime()`).
---The mirror stands in for the next timetable of the circulation of the train, as long as the timetables are not known ahead.
---A train whose locomotive has to run around it gets more time to turn around; the run-around itself is started by the dispatcher of the station,
---which finds the train standing the wrong way (see `DispatcherTrain.runAroundOn`). The return timetable has the field too, so that the train
---goes back and forth until the session ends. The train of the last timetable of a circulation is parked when it has finished it
---(see `:parkAtEnd()`), and stays on its parking track. A train whose locomotive and cars go on to different timetables, or one of them
---to none, has its locomotive changed instead (see `Circulations:getExchange()`, `LocoChange`): the cars wait for their next locomotive.
---A train whose locomotive goes on with some groups of its cars only is split (see `:splitCars()`), and so is one whose locomotive ends there with
---some of them, while the others go on: it is parked with the ones it keeps.
---`"return"` is `true` for the default time to turn around, the number of minutes, or `{turnaround: number?, number: string?}`, also giving
---the number of the return timetable.
---@class ReturnTimetables : Class
---@overload fun(): ReturnTimetables
local ReturnTimetables = Class:derive("ReturnTimetables")

ReturnTimetables.ISSUE_DELAY = ISSUE_DELAY
ReturnTimetables.PARKING_RETRY = PARKING_RETRY
ReturnTimetables.SPLIT_TIMEOUT = SPLIT_TIMEOUT
ReturnTimetables.SPLIT_STAND_DELAY = SPLIT_STAND_DELAY
---How many minutes the locomotive must have before its own next timetable to park the cars it leaves.
ReturnTimetables.LOCO_LAYOVER = 45

---Creates the register, with no timetable finished yet.
function ReturnTimetables:new()
	---How many seconds ago each timetable with a return has been seen finished, until its return is issued. Keyed by the timetables,
	---not by their IDs, as the return of a return comes under the first number again.
	---@type table<ServerTimetable, integer>
	self.finishedFor = setmetatable({}, {__mode = "k"})
	---The timetables whose returns have been issued, or could not be.
	---@type table<ServerTimetable, true>
	self.done = setmetatable({}, {__mode = "k"})
	---What has been known of the train of each finished timetable when it has been seen finished first: the vehicle with its driver, and whether
	---it can go the other way (see `TrainTracker:canReverse()`). The driver drops the timetable name once the train stands at the end of its route,
	---so its vehicle cannot be found by it afterwards.
	---@type table<ServerTimetable, {driver: TDynamicObject*?, canReverse: boolean?, canLead: boolean?}>
	self.trains = setmetatable({}, {__mode = "k"})
	---When the train of each timetable which has finished its circulation is tried to be parked again (see `:parkAtEnd()`), as `_Ticks`.
	---@type table<ServerTimetable, integer>
	self.retryAt = setmetatable({}, {__mode = "k"})
	---The timetables which have finished their circulations whose trains the client has been told cannot be parked yet.
	---@type table<ServerTimetable, true>
	self.toldNotParked = setmetatable({}, {__mode = "k"})
	---The finished timetables whose trains the client has been told cannot have their locomotives changed, or be split, yet, with the text told,
	---in English, see `:tellNotYet()`.
	---@type table<ServerTimetable, string>
	self.toldNotChanged = setmetatable({}, {__mode = "k"})
	---The trains being split (see `:splitCars()`): the vehicle with the driver, how many vehicles were coupled to it before, and when
	---the driver has been told to uncouple, as `_Ticks`.
	---@type table<ServerTimetable, {driver: TDynamicObject*, length: integer, sentAt: integer}>
	self.splits = setmetatable({}, {__mode = "k"})
	---The timetables whose trains have been split, their locomotives having no next one, until they are parked (see `:parkAtEnd()`).
	---@type table<ServerTimetable, true>
	self.leftCars = setmetatable({}, {__mode = "k"})
end

---Returns the time to turn around and the number given by the field `"return"` of the given timetable data, see `TimetableFile.readReturn()`.
local readReturn = TimetableFile.readReturn

---Returns whether the given timetable data asks for a return timetable.
---@param data table? The timetable data.
---@return boolean
function ReturnTimetables.hasReturn(data)
	local value = data and data["return"]
	return value ~= nil and value ~= false
end

---Returns the number of the return timetable of the given train, see `TimetableFile.getReturnNumber()`.
ReturnTimetables.getNumber = TimetableFile.getReturnNumber

---Returns the timetable data of the way back of the given one, see `TimetableFile.mirror()`.
ReturnTimetables.mirror = TimetableFile.mirror

---Returns the plan of parking the train of the given finished timetable during its layover before the given next timetable of its circulation
---(see `Parking`), and when it goes back, or `nil` if it is not parked: the layover is shorter than the parking of the circulation
---(see `TimetableFile.PARKING_DEFAULT`), or than the least stay and the time to go back, no parking track can take it, or cars wait for it on the track
---its next timetable starts from (see `Circulations:getStartTrackWithCars()`).
---@param timetable ServerTimetable The finished timetable.
---@param next table The next timetable, see `ReturnTimetables.getNext()`.
---@param track Track The track the train stands on.
---@param runAround boolean Whether the train will need its locomotive run around it before it leaves.
---@return {plan: ParkingPlan, backAt: Time}?
function ReturnTimetables:planParking(timetable, next, track, runAround)
	local minutes = next.parking or TimetableFile.PARKING_DEFAULT
	if not next.circulation or minutes <= 0 or not _CurrentTime then
		return nil
	end
	local startTrack = _Obj.circulations:getStartTrackWithCars(next.number)
	if startTrack and startTrack ~= track.id then
		-- It backs to the cars waiting there, and stands with them until it departs.
		return nil
	end
	local layover = next.start:getInt() - _CurrentTime:getInt()
	-- The train goes back the other way than it has gone there.
	local backAt = Parking.getBackAt(next.start, runAround, _Obj.trainTracker:getCabChangeTime(timetable.id))
	if layover < minutes * 60 or backAt:getInt() - _CurrentTime:getInt() < Parking.MIN_STAY then
		return nil
	end
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	local plan = schematic and Parking.findPlan(schematic, track.id, timetable.id, next.carrier)
	if not plan then
		_Log.write(string.format("Train %s is not parked during its layover: no parking track can take it", timetable.id), Severity.INFO)
		return nil
	end
	return {plan = plan, backAt = backAt}
end

---Returns the time to turn around of the given train, in minutes: the one its timetable gives, or the default one, longer if its locomotive
---has to run around it.
---@param timetable ServerTimetable The timetable of the train.
---@param runAround boolean Whether its locomotive has to run around it.
---@return number
function ReturnTimetables.getTurnaround(timetable, runAround)
	return readReturn(timetable.data) or (runAround and TURNAROUND_RUN_AROUND or TURNAROUND_CAB_CHANGE)
end

---Returns the timetable the train of the given timetable gets once it has finished it: the next one of its circulation (see `Circulations:getNext()`),
---starting at its time in the file, however short the layover; or, for a timetable with the field `"return"`, its mirror (see `ReturnTimetables.mirror()`)
---under the other number of its pair, starting once the train has turned around (see `:getStartTime()`).
---Returns `nil` if the train gets none: its number, if one could be found, its data, its start, and its circulation, if it is of one.
---@param timetable ServerTimetable The timetable.
---@param runAround boolean Whether the locomotive runs around the train before it leaves, so that it takes longer to turn around.
---@return {number: string?, data: table, start: Time, circulation: string?, parking: number?, carrier: string?}?
function ReturnTimetables.getNext(timetable, runAround)
	local circulations = _Obj.circulations
	local next = circulations and circulations:getNext(timetable.id)
	if next then
		local data = TimetableFile.copyData(next.data, nil)
		-- The start of the file, whatever the layover: the author of the file has planned it, e.g. of a metro. A train not ready by then,
		-- e.g. late, or still turning around, leaves once it is, late on its timetable, as the dispatchers wait for it.
		return {number = next.number, data = data, start = next.start, circulation = next.circulation, parking = next.parking, carrier = next.carrier}
	end
	if not ReturnTimetables.hasReturn(timetable.data) then
		return nil
	end
	local earliest = ReturnTimetables.getStartTime(timetable, ReturnTimetables.getTurnaround(timetable, runAround))
	local _, given = readReturn(timetable.data)
	local final = timetable.stations[#timetable.stations]
	return {number = ReturnTimetables.getNumber(timetable.id, given), data = ReturnTimetables.mirror(timetable.data, timetable.id, final.track), start = earliest}
end

---Returns whether the train of the given timetable gets another one once it has finished it, see `ReturnTimetables.getNext()`: not a train
---whose locomotive is changed then (see `Circulations:getExchange()`), as it does not go on as a whole.
---@param timetable ServerTimetable The timetable.
---@return boolean
function ReturnTimetables.hasNext(timetable)
	local circulations = _Obj.circulations
	if circulations and circulations:getExchange(timetable.id) then
		return false
	end
	return circulations ~= nil and circulations:getNext(timetable.id) ~= nil or ReturnTimetables.hasReturn(timetable.data)
end

---Returns when the given train, which finishes its timetable now or soon, is expected to leave on its next timetable (see `ReturnTimetables.getNext()`),
---or now if that is earlier, e.g. as the train comes late: so that its way out is not taken by another train meanwhile, see
---`DispatcherTrain:getTrainLeavingFirst()`.
---@param timetable ServerTimetable The timetable of the train, with a next one.
---@return Time
function ReturnTimetables.predictStart(timetable)
	local runAround = _Obj.trainTracker:canReverse(timetable.id) == false
	local next = ReturnTimetables.getNext(timetable, runAround)
	local start = next and next.start or ReturnTimetables.getStartTime(timetable, ReturnTimetables.getTurnaround(timetable, runAround))
	return start:getInt() > _CurrentTime:getInt() and start or _CurrentTime
end

---Returns what the next timetable of the given timetable will be (see `ReturnTimetables.getNext()`), for planning only: its stations, under
---its number, but not issued, so that the client is not told and no train gets it. E.g. its way out of the station where the train turns around
---is found by it, see `DispatcherTrain:getReturnExit()`.
---@param timetable ServerTimetable The timetable, with a next one.
---@return Timetable
function ReturnTimetables.preview(timetable)
	local next = assert(ReturnTimetables.getNext(timetable, false), "The timetable has no next one")
	return Circulations.preview(next.number or timetable.id, next.data)
end

---Returns whether the return timetable of the given finished timetable has been issued, or could not be.
---@param timetable ServerTimetable The timetable.
---@return boolean
function ReturnTimetables:isDone(timetable)
	return self.done[timetable] == true
end

---Returns when the return timetable of the given finished timetable starts: the given time to turn around after the planned arrival at its final
---station, rounded up to the whole minute, also if the train has come late, as a timetable is planned ahead: the late train leaves late.
---The actual arrival is taken only if there is no planned one.
---@param timetable Timetable The finished timetable.
---@param turnaround number The time to turn around, in minutes.
---@return Time
function ReturnTimetables.getStartTime(timetable, turnaround)
	local final = timetable.stations[#timetable.stations]
	local arrival = assert(final.arrival or final.arrivalAct)
	local time = arrival + turnaround * 60
	time:fix()
	if time.s > 0 then
		time = time + (60 - time.s)
		time:fix()
	end
	return time
end

---Tells the client that the train of the given finished timetable has taken its next one, and forgets the train by the finished one,
---as it is known by the next one from then on. Also for a train parked during its layover, given it on its parking track, see `Parking`.
---@param previousID string The finished timetable.
---@param number string The number of the next timetable.
---@param next {start: Time, circulation: string?} The next timetable: its start, and its circulation, if any.
function ReturnTimetables:tellGiven(previousID, number, next)
	_Com:notify(Message(next.circulation and "return.goesOn" or "return.goesBack", {train = previousID, number = number, time = next.start:str()}), NotificationColor.GREEN)
	_Obj.trainTracker:forgetTrain(previousID)
	_Obj.trainLights:forget(previousID)
end

---Returns the track the train of the given finished timetable stands on, or `nil` if it is not known.
---@param timetable ServerTimetable The finished timetable.
---@return Track?
function ReturnTimetables.getTrack(timetable)
	return timetable.stationTrackID and _Obj:getTrack(timetable.stationTrackID)
end

---Returns the vehicle with the driver of the train of the given finished timetable: the one seen at the end of the timetable (see `trains`), unless
---the driver has left it since, e.g. changing the cab, or else the only one with a driver on the tracks of the train
---(see `TrainTracker:findNamelessDriver()`), or `nil` if it is not found.
---@private
---@param timetable ServerTimetable The finished timetable.
---@return TDynamicObject*?
function ReturnTimetables:findDriver(timetable)
	local known = self.trains[timetable]
	if known and known.driver and _API:trainGetName(known.driver) then
		return known.driver
	end
	return _Obj.trainTracker:findNamelessDriver(timetable.id)
end

---Issues the return timetable of the given finished timetable to its train, standing at its final station (see `TrainCommands.giveTimetable()`).
---The dispatcher of the station then turns the train: its driver changes the cab, or its locomotive runs around it if it cannot go the other way
---otherwise (see `DispatcherTrain.runAroundOn`). A train parked during its layover gets it later, on its parking track (see `Parking`).
---The client is told what has been done, or why it could not be.
---@private
---@param timetable ServerTimetable The finished timetable.
function ReturnTimetables:issue(timetable)
	local id = timetable.id
	local known = self.trains[timetable] or {}
	-- A train whose way back cannot be told is taken to turn around as most do, with a cab change: it is told if it cannot.
	local runAround = known.canReverse == false
	local next = ReturnTimetables.getNext(timetable, runAround)
	local number = next and next.number
	local driver = self:findDriver(timetable)
	local track = ReturnTimetables.getTrack(timetable)
	local problem = not number and Message("return.noNumber")
		or not driver and Message("return.noDriver") or not track and Message("return.noTrack") or nil
	if problem then
		local message = Message("return.none", {train = id, problem = problem})
		_Com:notify(message, NotificationColor.RED)
		return
	end
	assert(next and number and driver and track)
	local start = next.start
	-- A long layover of a circulation: the train is parked, see `Parking`. Planned for the train as the train tracker knows it now.
	-- It goes there with its timetable finished, and gets the next one there; the run-around, if needed, is done back at the platform.
	local parking = self:planParking(timetable, next, track, runAround)
	if parking then
		_Obj:startParking(track, number, parking.plan, parking.backAt, {data = next.data, start = start, driver = driver, previousID = id, circulation = next.circulation, carrier = next.carrier})
		return
	end
	local sent, reason = TrainCommands.giveTimetable(track, number, next.data, start, driver)
	if not sent then
		_Com:notify(Message("return.notTaken", {train = id, reason = tostring(reason)}), NotificationColor.RED)
	else
		self:tellGiven(id, number, next)
	end
end

---Parks the train of the given timetable, which has finished it, the last one of its circulation, on a parking track of its station until
---the session ends (see `Parking`), unless its circulation is not parked (`"parking"` 0). A train which has left cars behind it (see `:splitCars()`)
---does not go back through them. Returns whether it is done with: parked, or not to be.
---A train which no parking track can take now, or whose driver is not found, is tried again later: the client is told once.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param ending {circulation: string, parking: number?, carrier: string?} Its circulation, see `Circulations:getEnd()`.
---@return boolean
function ReturnTimetables:parkAtEnd(timetable, ending)
	local id = timetable.id
	local track = ReturnTimetables.getTrack(timetable)
	if (ending.parking or TimetableFile.PARKING_DEFAULT) <= 0 or not track then
		return true
	end
	local driver = self:findDriver(timetable)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	local leavesCars = self.leftCars[timetable] == true
	local plan = driver and schematic and Parking.findPlan(schematic, track.id, id, ending.carrier, nil, true, nil, leavesCars)
	if not driver or not plan then
		if not self.toldNotParked[timetable] then
			self.toldNotParked[timetable] = true
			local problem = Message(driver and "parking.noParkingTrack" or "return.noDriver")
			local text = Message("parking.endNotParked", {problem = problem})
			_Com:notify(Message("parking.message", {train = id, track = track.id, text = text}), NotificationColor.ORANGE)
		end
		return false
	end
	_Obj:startParking(track, id, plan, nil, {driver = driver, previousID = id, circulation = ending.circulation, carrier = ending.carrier, final = true,
		leavesCars = leavesCars})
	return true
end

---Tells the client why the train of the given finished timetable cannot have its locomotive changed, or be split, yet, as it is tried again:
---once, and again when the problem changes, e.g. the train has stopped on its track, but no locomotive track can take the locomotive.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param message Message The message.
function ReturnTimetables:tellNotYet(timetable, message)
	if self.toldNotChanged[timetable] ~= tostring(message) then
		self.toldNotChanged[timetable] = tostring(message)
		_Com:notify(message, NotificationColor.ORANGE)
	end
end

---Returns whether the cars the locomotive of the given finished train leaves on the given track are to be parked by it on a parking track first
---(see `LocoChange`): their layover is long enough for their circulations (see `Circulations:getCarsLeft()`) and for the moves there and back
---(see `TimetableFile.CARS_PARKING_MIN`), or they have no next timetable; the locomotive has the time for it before its own next one (see `LOCO_LAYOVER`); they do not
---stand on a parking track already, no shunting program takes them, and their next locomotive comes to them alone.
---@private
---@param timetableID string The finished timetable.
---@param track Track The track the train stands on.
---@param exchange CirculationExchange How the train is split, see `Circulations:getExchange()`.
---@return boolean
function ReturnTimetables:parksCars(timetableID, track, exchange)
	local cars, next, circulations = exchange.cars, exchange.next, _Obj.circulations
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	local trackInfo = schematic and schematic.index:getTrack(track.id)
	if not cars or cars.parking <= 0 or not trackInfo or trackInfo.parking or not _CurrentTime then
		return false
	end
	local now = _CurrentTime:getInt()
	if next and next.start:getInt() - now < ReturnTimetables.LOCO_LAYOVER * 60 then
		return false
	end
	if circulations:hasArrivalTask(timetableID) then
		return false
	end
	if not exchange.carsNext then
		return true
	end
	return cars.start ~= nil and cars.start:getInt() - now >= math.max(cars.parking, TimetableFile.CARS_PARKING_MIN) * 60
		and circulations:comesAloneTo(exchange.carsNext, timetableID)
end

---Starts changing the locomotive of the train of the given finished timetable, see `Objects:startLocoChange()`. Returns whether it has started:
---if it has not, e.g. as no locomotive track can take the locomotive now, it is tried again later, and the client is told once.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param exchange CirculationExchange How the train is split, see `Circulations:getExchange()`.
---@return boolean
function ReturnTimetables:changeLocomotive(timetable, exchange)
	local id = timetable.id
	local track = ReturnTimetables.getTrack(timetable)
	local driver = self:findDriver(timetable)
	local started, problem = false, nil
	if not track then
		problem = Message("return.noTrack")
	elseif not driver then
		problem = Message("return.noDriver")
	else
		started, problem = _Obj:startLocoChange(track, driver, id, exchange, self:parksCars(id, track, exchange))
	end
	if not started then
		self:tellNotYet(timetable, Message("locoChange.notStarted", {train = id, problem = problem or Message("return.noDriver")}))
	end
	return started
end

---Returns how many cars the locomotive of the train of the given finished timetable keeps when the train is split (see `:splitCars()`):
---the vehicles of the groups staying with it (see `Circulations:getExchange()`), which must stand next to it, the locomotive leading the train
---at one end of it, and its next timetable, if it has one, leaving the station the way it stands (see `Circulations.leavesThrough()`). Returns also how many
---vehicles are coupled to it, or `nil` and why the train cannot be split.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param driver TDynamicObject* The vehicle with the driver.
---@param track Track The track the train stands on.
---@param exchange CirculationExchange How the train is split.
---@return integer?, integer|Message
function ReturnTimetables:findSplitCount(timetable, driver, track, exchange)
	local vehicles = assert(exchange.split, "The train is not split").vehicles
	local next = exchange.next
	if not vehicles then
		return nil, Message("split.unknownVehicles")
	end
	local tracker = _Obj.trainTracker
	local ahead, behind = tracker:getCoupledVehicles(driver)
	if not ahead or not behind then
		return nil, Message("split.noConsist")
	end
	if #ahead > 0 and #behind > 0 then
		return nil, Message("split.locoNotAtEnd")
	end
	local known = self.trains[timetable] or {}
	if known.canLead == false then
		return nil, Message("split.locoPushes")
	end
	-- From the locomotive on: the groups staying with it first.
	local line = #ahead > 0 and ahead or behind
	local going, found, wrong = {}, {}, #line < #vehicles
	for i, name in ipairs(vehicles) do
		going[name] = true
	end
	for i = 1, math.min(#vehicles, #line) do
		local name = (_API:vehicleGetSceneryName(line[i]) or "?"):lower()
		table.insert(found, name)
		wrong = wrong or not going[name]
	end
	if wrong then
		return nil, Message("split.notNextToLoco", {vehicles = table.concat(vehicles, ", "), found = table.concat(found, ", ")})
	end
	if not next then
		-- Whether a parking track can take it does not matter: the cars left may be taken from behind it all the same.
		return #vehicles, #line
	end
	local head = tracker:getHead(timetable.id)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not schematic then
		return nil, Message("runAround.noSemaphore")
	end
	local trackInfo = schematic.index:getTrack(track.id)
	local start = head and head.tile and trackInfo and schematic:getSemaphoreTileAhead(trackInfo, head)
	if not start then
		return nil, Message("runAround.noSemaphore")
	end
	if not Circulations.leavesThrough(schematic, track.id, start, next.number, next.data) then
		return nil, Message("split.wrongWay", {train = next.number})
	end
	return #vehicles, #line
end

---Leaves the train of the given finished timetable whole, as it cannot be split (see `:splitCars()`): the client is told why in red, and
---the train gets its next timetable, if its locomotive has one.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param track Track The track the train stands on.
---@param exchange CirculationExchange How the train was to be split.
---@param problem (string|Message)? Why it cannot be split.
function ReturnTimetables:keepWhole(timetable, track, exchange, problem)
	_Com:notify(Message(exchange.next and "split.notPossible" or "split.notPossibleEnd", {train = timetable.id, track = track.id, problem = problem}), NotificationColor.RED)
	if exchange.next then
		self:issue(timetable)
	end
end

---Splits the train of the given finished timetable, whose locomotive keeps some groups of its cars only (see `Circulations:getExchange()`):
---its driver is told to uncouple the cars behind the groups staying with it (`Shunt <count> 0`, see `:findSplitCount()`), and once the train has split,
---the cars left wait on their track for the locomotive of their next timetable, if they have one (see `Circulations:setCarsWaiting()`), and the train
---gets its next timetable there (see `:issue()`). A train which cannot be split, or has not split within `SPLIT_TIMEOUT`, goes on whole:
---the client is told in red. A locomotive with no next timetable is told to stand instead (`ShuntVelocity 0 0`), and is parked with the groups
---it has kept after `SPLIT_STAND_DELAY` (see `:parkAtEnd()`); such a train which cannot be split stays where it is.
---A train whose driver is not found is tried again later. Returns whether it is done with, and in how many seconds to call it again, if not.
---@private
---@param timetable ServerTimetable The finished timetable.
---@param exchange CirculationExchange How the train is split.
---@return boolean, integer?
function ReturnTimetables:splitCars(timetable, exchange)
	local id = timetable.id
	local track = ReturnTimetables.getTrack(timetable)
	local state = self.splits[timetable]
	if not track then
		if exchange.next then
			self:issue(timetable)
		end
		return true
	end
	local function tell(text, color)
		_Com:notify(Message("split.message", {train = id, track = track.id, text = text}), color)
	end
	local driver = state and state.driver or self:findDriver(timetable)
	if not state then
		if not driver then
			self:tellNotYet(timetable, Message("split.notYet", {train = id, track = track.id, problem = Message("return.noDriver")}))
			return false, nil
		end
		local count, length = self:findSplitCount(timetable, driver, track, exchange)
		if not count then
			assert(type(length) == "table")
			self:keepWhole(timetable, track, exchange, length)
			return true
		end
		assert(type(length) == "number")
		if length > count then
			TrainCommands.sendTo(driver, track.id, "Shunt", count, 0, id)
			self.splits[timetable] = {driver = driver, length = length, sentAt = _Ticks}
			tell(Message("split.started", {count = count}))
			return false, 1
		end
		-- Nothing behind the groups staying with the locomotive.
	else
		local ahead, behind = _Obj.trainTracker:getCoupledVehicles(state.driver)
		local split = ahead ~= nil and behind ~= nil and #ahead + #behind < state.length
		if not split and _Ticks < state.sentAt + SPLIT_TIMEOUT then
			return false, 1
		end
		self.splits[timetable] = nil
		if not split then
			self:keepWhole(timetable, track, exchange, Message("split.notUncoupled", {seconds = SPLIT_TIMEOUT}))
			return true
		end
	end
	if exchange.carsNext then
		_Obj.circulations:setCarsWaiting(exchange.carsNext, track.id, TimetableFile.getTimetableOrigin(id))
		tell(Message("split.done", {track = track.id, next = exchange.carsNext}), NotificationColor.GREEN)
	else
		tell(Message("split.doneEnd", {track = track.id}), NotificationColor.GREEN)
	end
	if not exchange.next then
		-- The driver would go on on their own once the cars have been uncoupled.
		TrainCommands.sendTo(assert(driver), track.id, "ShuntVelocity", 0, 0, id)
		self.leftCars[timetable] = true
		return false, SPLIT_STAND_DELAY
	end
	self:issue(timetable)
	return true
end

---Issues the next timetables of the timetables with one (see `ReturnTimetables.hasNext()`) which have been finished for `ISSUE_DELAY` seconds,
---and parks the trains which have finished their circulations then, see `:parkAtEnd()`, or changes their locomotives, see `:changeLocomotive()`,
---or splits them, see `:splitCars()`, once the trains have stood for `LOCO_CHANGE_STAND_TIME` too. Called every second.
function ReturnTimetables:update()
	local circulations = _Obj.circulations
	for i, id in ipairs(_Obj:getTimetableList()) do
		local timetable = _Obj:assertGetTimetable(id)
		local finished = not self.done[timetable] and timetable:isFinished()
		local exchange = nil
		if finished and circulations then
			exchange = circulations:getExchange(id)
		end
		local hasNext = finished and not exchange and ReturnTimetables.hasNext(timetable)
		local ending = nil
		if finished and not hasNext and not exchange and circulations then
			ending = circulations:getEnd(id)
		end
		if hasNext or ending or exchange then
			if not self.finishedFor[timetable] then
				-- Before the driver drops the timetable name.
				local tracker = _Obj.trainTracker
				self.trains[timetable] = {driver = tracker:findDriverVehicle(id), canReverse = tracker:canReverse(id), canLead = tracker:canLead(id)}
			end
			self.finishedFor[timetable] = (self.finishedFor[timetable] or 0) + 1
			local retryAt = self.retryAt[timetable]
			-- Asked every second, so that the standing is counted on.
			local stood = not exchange or _Obj.trainTracker:hasStood(id, timetable.stationTrackID, LOCO_CHANGE_STAND_TIME)
			if stood and self.finishedFor[timetable] >= ISSUE_DELAY and (not retryAt or _Ticks >= retryAt) then
				local done, delay = true, nil
				if self.leftCars[timetable] and circulations then
					done = self:parkAtEnd(timetable, assert(circulations:getEnd(id)))
				elseif exchange and exchange.split then
					done, delay = self:splitCars(timetable, exchange)
				elseif exchange then
					done = self:changeLocomotive(timetable, exchange)
				elseif hasNext then
					self.done[timetable] = true
					self:issue(timetable)
				else
					done = self:parkAtEnd(timetable, assert(ending))
				end
				if done then
					self.finishedFor[timetable] = nil
					self.done[timetable] = true
				else
					self.retryAt[timetable] = _Ticks + (delay or PARKING_RETRY)
				end
			end
		end
	end
end

return ReturnTimetables
