local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Timetable = require("lua.core.Timetable")
local Message = require("lua.core.Message")
local TimetableFile = require("lua.core.TimetableFile")
local Parking = require("lua.Parking")

---How long after a train has finished its timetable it gets its return timetable, in seconds, so that it has stopped by then.
local ISSUE_DELAY = 60
---The time to turn around, in minutes, if the timetable does not give it: for a train whose driver changes the cab, and for one whose
---locomotive runs around it.
local TURNAROUND_CAB_CHANGE = 10
local TURNAROUND_RUN_AROUND = 20

---The return timetables of the trains which finish their timetables on the map and turn around there: a timetable with the field `"return"`
---gets the next one when it is finished. It is the mirror of the finished timetable (see `ReturnTimetables.mirror()`), under the other number
---of its pair (see `ReturnTimetables.getNumber()`), departing once the train has turned around (see `ReturnTimetables.getStartTime()`).
---The mirror stands in for the next timetable of the circulation of the train, as long as the timetables are not known ahead.
---A train whose locomotive has to run around it starts doing so, if the station allows it. The return timetable has the field too,
---so that the train goes back and forth until the session ends.
---`"return"` is `true` for the default time to turn around, the number of minutes, or `{turnaround: number?, number: string?}`, also giving
---the number of the return timetable.
---@class ReturnTimetables : Class
---@overload fun(): ReturnTimetables
local ReturnTimetables = Class:derive("ReturnTimetables")

ReturnTimetables.ISSUE_DELAY = ISSUE_DELAY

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
	---@type table<ServerTimetable, {driver: TDynamicObject*?, canReverse: boolean?}>
	self.trains = setmetatable({}, {__mode = "k"})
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
---(see `TimetableFile.PARKING_DEFAULT`), or than the least stay and the time to go back, or no parking track can take it.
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
	local layover = next.start:getInt() - _CurrentTime:getInt()
	-- The train goes back the other way than it has gone there.
	local backAt = Parking.getBackAt(next.start, runAround, _Obj.trainTracker:getCabChangeTime(timetable.id))
	if layover < minutes * 60 or backAt:getInt() - _CurrentTime:getInt() < Parking.MIN_STAY then
		return nil
	end
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	local plan = schematic and Parking.plan(schematic, track.id, timetable.id, next.carrier)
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
---under the other number of its pair, starting once the train has turned around (see `:getStartTime()`). Its first station has the run-around
---if so given.
---Returns `nil` if the train gets none: its number, if one could be found, its data, its start, and its circulation, if it is of one.
---@param timetable ServerTimetable The timetable.
---@param runAround boolean Whether the locomotive runs around the train before it leaves.
---@return {number: string?, data: table, start: Time, circulation: string?, parking: number?, carrier: string?}?
function ReturnTimetables.getNext(timetable, runAround)
	local circulations = _Obj.circulations
	local next = circulations and circulations:getNext(timetable.id)
	if next then
		local data = {}
		for key, value in pairs(next.data) do
			data[key] = value
		end
		data.stations = {}
		for i, station in ipairs(next.data.stations) do
			local copy = {}
			for key, value in pairs(station) do
				copy[key] = value
			end
			data.stations[i] = copy
		end
		data.stations[1].runAround = runAround or nil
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
	return {number = ReturnTimetables.getNumber(timetable.id, given), data = ReturnTimetables.mirror(timetable.data, timetable.id, final.track, runAround), start = earliest}
end

---Returns whether the train of the given timetable gets another one once it has finished it, see `ReturnTimetables.getNext()`.
---@param timetable ServerTimetable The timetable.
---@return boolean
function ReturnTimetables.hasNext(timetable)
	local circulations = _Obj.circulations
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
	local preview = Timetable(next.number or timetable.id)
	preview:setHeader(next.data.category, next.data.name, next.data.line)
	for i, station in ipairs(next.data.stations) do
		preview:setStop(i, {name = station.name, track = station.track, speed = station.speed})
	end
	return preview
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

---Returns the vehicle with the driver of the given train, whose driver has dropped its timetable name: the only vehicle with a driver on its tracks
---(see `TrainTracker:getTracks()`), or `nil` if there is none or more than one.
---@param timetableID string The timetable ID of the train.
---@return TDynamicObject*?
local function findNamelessDriver(timetableID)
	local found = nil
	for i, trackID in ipairs(_Obj.trainTracker:getTracks(timetableID)) do
		local track = _Obj:getTrack(trackID)
		for j, vehicle in ipairs(track and track:getVehicles() or {}) do
			if _API:trainGetName(vehicle) and vehicle ~= found then
				if found then
					return nil
				end
				found = vehicle
			end
		end
	end
	return found
end

---Issues the return timetable of the given finished timetable to its train, standing at its final station (see `Track:setTimetable()`), and starts
---the run-around of its locomotive if it cannot go the other way otherwise (see `TrainTracker:canReverse()`). The client is told what has been
---done, or why it could not be.
---@private
---@param timetable ServerTimetable The finished timetable.
function ReturnTimetables:issue(timetable)
	local id = timetable.id
	local known = self.trains[timetable] or {}
	-- A train whose way back cannot be told is taken to turn around as most do, with a cab change: it is told if it cannot.
	local runAround = known.canReverse == false
	local next = ReturnTimetables.getNext(timetable, runAround)
	local number = next and next.number
	local driver = known.driver or findNamelessDriver(id)
	local track = timetable.stationTrackID and _Obj:getTrack(timetable.stationTrackID)
	local problem = not number and Message("return.noNumber")
		or not driver and Message("return.noDriver") or not track and Message("return.noTrack") or nil
	if problem then
		local message = Message("return.none", {train = id, problem = problem})
		_Log.write(tostring(message), Severity.ERROR)
		_Com:notify(message, NotificationColor.RED)
		return
	end
	assert(next and number and track)
	local start = next.start
	-- A long layover of a circulation: the train is parked, see `Parking`. Planned for the train as the train tracker knows it now.
	local parking = self:planParking(timetable, next, track, runAround)
	if parking then
		-- The mark of the station lets the driver go on shunting, see `Parking`; the run-around, if needed, is done back at the platform.
		next.data.stations[1].runAround = true
	end
	local sent, reason = track:setTimetable(number, next.data, start, driver)
	local message = sent and Message(next.circulation and "return.goesOn" or "return.goesBack", {train = id, number = number, time = start:str()})
		or Message("return.notTaken", {train = id, reason = tostring(reason)})
	_Log.write(tostring(message), sent and Severity.INFO or Severity.ERROR)
	_Com:notify(message, sent and NotificationColor.GREEN or NotificationColor.RED)
	if sent then
		_Obj.trainTracker:forgetTrain(id)
		_Obj.trainLights:forget(id)
		if parking then
			_Obj:startParking(track, number, parking.plan, parking.backAt)
		elseif runAround then
			-- The driver has stopped with the timetable before, without the mark of the run-around: the locomotive is uncoupled by a command.
			_Obj:startRunAround(track, true)
		end
	end
end

---Issues the next timetables of the timetables with one (see `ReturnTimetables.hasNext()`) which have been finished for `ISSUE_DELAY` seconds.
---Called every second.
function ReturnTimetables:update()
	for i, id in ipairs(_Obj:getTimetableList()) do
		local timetable = _Obj:assertGetTimetable(id)
		if not self.done[timetable] and timetable:isFinished() and ReturnTimetables.hasNext(timetable) then
			if not self.finishedFor[timetable] then
				-- Before the driver drops the timetable name.
				local tracker = _Obj.trainTracker
				self.trains[timetable] = {driver = tracker:findDriverVehicle(id), canReverse = tracker:canReverse(id)}
			end
			self.finishedFor[timetable] = (self.finishedFor[timetable] or 0) + 1
			if self.finishedFor[timetable] >= ISSUE_DELAY then
				self.finishedFor[timetable] = nil
				self.done[timetable] = true
				self:issue(timetable)
			end
		end
	end
end

return ReturnTimetables
