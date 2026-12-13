local Message = require("lua.core.Message")
local Severity = require("lua.core.Utils.LogSeverity")

---What the dispatcher tells the drivers of the trains (the AI of MaSzyna): the commands and the timetables. The tracks only tell which
---vehicles stand on them (see `Track:getVehicles()`), and the driver of a train is found among them.
local TrainCommands = {}

---Sends a command to the given vehicle with a driver, and writes it to the log.
---@param driver TDynamicObject* The vehicle with the driver.
---@param trackID string The track the vehicle is on, for the log.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@param trainID string? The train the driver drives, for the log, if the vehicle does not tell it, e.g. after its timetable has finished.
function TrainCommands.sendTo(driver, trackID, str, num1, num2, trainID)
	local to = trainID and string.format(" to the driver of %s", trainID) or ""
	_Log.write(string.format("%s: Sending command%s: %s %s %s", trackID, to, str, num1, num2), Severity.INFO)
	_API:dynobjCommand(driver, {str = str, num1 = num1, num2 = num2})
end

---Returns the vehicle with the driver of a train on the given track: of the train with the given timetable ID, or, without one,
---of the only train with a driver on this track. Only the vehicle with the driver has the name of its train (`trainGetName()`),
---the cars have none, and each train has one driver. Returns `nil` and the reason if there is no such vehicle, or if there is
---more than one train with a driver on this track and no timetable ID tells which one: a command given to all of them would
---e.g. uncouple the locomotive of another train, or give two trains the same timetable.
---@param track Track The track.
---@param timetableID string? The timetable ID of the train, or `nil` for the only train with a driver on this track.
---@return TDynamicObject*?, Message?
function TrainCommands.findDriver(track, timetableID)
	local drivers, names = {}, {}
	for i, vehicle in ipairs(track:getVehicles()) do
		local name = _API:trainGetName(vehicle)
		if name and (not timetableID or name == timetableID) then
			table.insert(drivers, vehicle)
			table.insert(names, _IsNoTimetableName(name) and Message("track.trainWithoutTimetable") or name)
		end
	end
	if #drivers == 0 then
		if timetableID then
			return nil, Message("track.noDriverOf", {train = timetableID, track = track.id})
		end
		return nil, Message("track.noDriver", {track = track.id})
	end
	if #drivers > 1 and not timetableID then
		return nil, Message("track.manyDrivers", {count = #drivers, track = track.id, trains = Message.list(names)})
	end
	return drivers[1]
end

---Sends a command to the driver of a train on the given track, see `.findDriver()`: of the train with the given timetable ID,
---or of the only train with a driver on this track. Returns whether it has been sent, and the reason if not.
---@param track Track The track.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@param timetableID string? The timetable ID of the train, or `nil` for the only train with a driver on this track.
---@return boolean, (string|Message)?
function TrainCommands.send(track, str, num1, num2, timetableID)
	local driver, problem = TrainCommands.findDriver(track, timetableID)
	if not driver then
		track:say(string.format("Command %s %s %s not sent: %s", str, num1, num2, problem), Severity.ERROR)
		return false, problem
	end
	TrainCommands.sendTo(driver, track.id, str, num1, num2)
	return true
end

---The first value of the command `Timetable` (also given with a timetable as text) for a train which goes as a shunting move to the track
---of its first station first, e.g. from a parking track (see `Circulations:getStartPlatform()`): the AI driver starts shunting and waits
---for a signal, keeps to the shunting signals, and drives as a train from the W4 of that station on (MaSzyna `TController::OrdersInit()`).
---With 0 the driver drives as a train at once, past the shunting signals; the mark `@` of the station would make the driver change the cab
---of a multiple unit at that W4, or uncouple a locomotive there. As with this speed the driver also pulls up to whatever is ahead, also to the end
---of the tracks, the driver is then told to wait for a signal (`Shunt -2 0`, see `SHUNTING_WAIT`).
TrainCommands.SHUNTING_START_SPEED = 0.01
---The command which makes the driver go on shunting and wait for a signal before moving, uncoupling nothing (MaSzyna `TController`,
---the command `Shunt`: `-2` waits, `0` couples nothing).
TrainCommands.SHUNTING_WAIT = {str = "Shunt", num1 = -2, num2 = 0}
---The first value of the command `Timetable` a timetable is given again with, this way and the other, to a train standing with its direction
---known, if its driver has changed the cab when given it with `0` (see `.keepCab()`). The simulator sets the direction of the driver by
---the sign of the product of this value and of the direction to the place the timetable is given from, which for a script is the origin of
---the scenery: with `0` always to the rear of the driver's vehicle (MaSzyna `TController::takeTimetableOrders()`). A value from 0.02 to 1
---starts as a train too, waiting for a signal, as `0` does (`TController::OrdersInit()`).
TrainCommands.KEEP_CAB_SPEED = 0.1

---Returns the end of the cab the driver of the given vehicle sits in (see `API:vehicleGetCabs()`), or `nil` if it is not known.
---@param driver TDynamicObject* The vehicle with the driver.
---@return integer?
local function getCab(driver)
	return select(3, _API:vehicleGetCabs(driver))
end

---Has the driver of the given vehicle, just given the given timetable as text, sit in the given cab again, as before: the simulator may have
---put them in the other one (see `KEEP_CAB_SPEED`), so that the train would go the other way. The timetable is given again with the start
---speed one way, and then the other, until the driver sits in that cab. A driver who has gone to another vehicle, e.g. to the other end
---of a multiple unit, is left there. Returns whether the timetable has been taken, and the reason if not.
---@param track Track The track the driver is on, for the log.
---@param driver TDynamicObject* The vehicle with the driver.
---@param timetable ServerTimetable The timetable.
---@param text string The timetable as text.
---@param cab integer The cab the driver sat in before.
---@return boolean, string?
function TrainCommands.keepCab(track, driver, timetable, text, cab)
	for i, speed in ipairs({TrainCommands.KEEP_CAB_SPEED, -TrainCommands.KEEP_CAB_SPEED}) do
		local now = getCab(driver)
		if now == cab then
			return true
		elseif now == nil then
			break
		end
		track:say(string.format("Giving timetable %s again with the speed %s, as its driver has changed the cab", timetable.id, speed), Severity.INFO)
		local given, reason = _API:vehicleSetTimetable(driver, text, speed, 0)
		if not given then
			track:say(string.format("Timetable %s not taken by the simulator: %s", timetable.id, tostring(reason)), Severity.ERROR)
			return false, reason
		end
	end
	if getCab(driver) ~= cab then
		track:say(string.format("The driver of %s has changed the cab with the timetable given again", timetable.id), Severity.WARNING)
	end
	return true
end

---Sends the given timetable to the given driver: as text if the simulator takes it so, otherwise as a file and the command `Timetable`
---(see `API:canSetTimetableText()`). Returns whether it has been taken, and the reason if not.
---@param track Track The track the driver is on, for the log.
---@param driver TDynamicObject* The vehicle with the driver.
---@param timetable ServerTimetable The timetable.
---@param speed number The first value of the command `Timetable`, see `SHUNTING_START_SPEED`.
---@param keepCab boolean? Whether the driver stays in the cab they sit in, for a train given its timetable again, standing with its direction
---known: given as text only, as the simulator tells the cab at once (see `.keepCab()`).
---@return boolean, string?
function TrainCommands.sendTimetable(track, driver, timetable, speed, keepCab)
	if not _API:canSetTimetableText() then
		timetable:exportSim()
		track:say(string.format("Sending command: Timetable:luascript/rj_tmp for %s", timetable.id), Severity.INFO)
		_API:dynobjCommand(driver, {str = "Timetable:luascript/rj_tmp", num1 = speed, num2 = 0})
		return true
	end
	local cab = keepCab and _API:canReadCabs() and getCab(driver) or nil
	track:say(string.format("Giving timetable %s as text", timetable.id), Severity.INFO)
	local text = timetable:generateSimText()
	local given, reason = _API:vehicleSetTimetable(driver, text, speed, 0)
	if not given then
		track:say(string.format("Timetable %s not taken by the simulator: %s", timetable.id, tostring(reason)), Severity.ERROR)
		return given, reason
	end
	if cab then
		return TrainCommands.keepCab(track, driver, timetable, text, cab)
	end
	return given, reason
end

---Generates and sends a new timetable to the only train with a driver on the given track, see `.findDriver()`, or to the given driver.
---A simulator which takes a timetable as text gets it so, otherwise as a file and the command `Timetable` (see `API:canSetTimetableText()`).
---Returns whether it has been sent, and the reason if not. Without a driver the timetable is not created, so that no train is left
---with a timetable it has not got: also when the vehicle given has no driver any longer, e.g. as the driver of a multiple unit has gone
---to its other end to change the cab.
---The stations where the train changes its direction get their mark `@` only with `withReversals` (see `ServerTimetable.reversalsGiven`):
---otherwise the timetable is given again with them before the train leaves, see `.giveReversals()`.
---@param track Track The track.
---@param number string The full train number, e.g. `"ROJ55101"`.
---@param data table The timetable data.
---@param startTime string|Time The starting timetable time, e.g. `"10:30"`, see `ServerTimetable:new()`.
---@param driver TDynamicObject*? The vehicle with the driver, e.g. of a train put on this track by the server, see `EntrySchedule`.
---@param shunting boolean? Whether the train first goes as a shunting move to the track of its first station, see `SHUNTING_START_SPEED`.
---@param withReversals boolean? Whether the stations where the train changes its direction get their mark `@` at once, for a train which
---is not told to change the cab before it leaves, e.g. one coming into the scenery.
---@param runAroundHere boolean? Whether the locomotive is run around the train standing at the first station of the timetable, e.g. at the end
---of the previous one of its circulation: the station is left out of the timetable for the simulator until the train leaves, as for a run-around
---decided at run time (see `.giveRunAroundHere()`).
---@return boolean, (string|Message)?
function TrainCommands.giveTimetable(track, number, data, startTime, driver, shunting, withReversals, runAroundHere)
	local problem = nil
	if not driver then
		driver, problem = TrainCommands.findDriver(track)
	elseif not _API:trainGetName(driver) then
		driver, problem = nil, Message("track.driverGone", {track = track.id})
	end
	if not driver then
		track:say(string.format("Timetable %s not given: %s", number, problem), Severity.ERROR)
		return false, problem
	end
	local timetable = _Obj:addTimetable(number, data, startTime)
	timetable.reversalsGiven = withReversals == true
	if runAroundHere then
		timetable:markRunAroundHere()
	end
	local given, reason = TrainCommands.sendTimetable(track, driver, timetable, shunting and TrainCommands.SHUNTING_START_SPEED or 0)
	if given and shunting then
		local wait = TrainCommands.SHUNTING_WAIT
		TrainCommands.sendTo(driver, track.id, wait.str, wait.num1, wait.num2)
	end
	return given, reason
end

---Gives the train standing on the given track its timetable again, with the mark `@` of the stations where it changes its direction
---(see `ServerTimetable.reversalsGiven`), right before it leaves the track: it is not told to change the cab after that until it gets there.
---The driver starts as a train, as when it is given the timetable at its first station (see `SHUNTING_START_SPEED`), in the cab they sit in
---(see `.keepCab()`). The station it leaves
---has no mark `@` then (see `ServerTimetable.markedFrom`), as the driver would uncouple the locomotive at its W4 again.
---Returns whether it has been given, and the reason if not.
---@param track Track The track.
---@param timetable ServerTimetable The timetable of the train.
---@return boolean, (string|Message)?
function TrainCommands.giveReversals(track, timetable)
	local driver, problem = TrainCommands.findDriver(track, timetable.id)
	if not driver then
		track:say(string.format("Timetable %s not given with its direction changes: %s", timetable.id, problem), Severity.ERROR)
		return false, problem
	end
	local reversalsGiven, markedFrom, runAroundHere = timetable.reversalsGiven, timetable.markedFrom, timetable.runAroundHere
	timetable.reversalsGiven = true
	timetable.markedFrom = timetable.currentStation + 1
	-- The run-around decided at run time has been done there: the station is given back.
	timetable.runAroundHere = nil
	local given, reason = TrainCommands.sendTimetable(track, driver, timetable, 0, true)
	if not given then
		timetable.reversalsGiven, timetable.markedFrom, timetable.runAroundHere = reversalsGiven, markedFrom, runAroundHere
	end
	return given, reason
end

---Gives the train standing the wrong way on the given track, at the current station of its timetable, its timetable again without that station,
---as its locomotive is to be run around it (see `ServerTimetable:markRunAroundHere()`): the W4 of the station is then not one of the driver's
---stations, as at a station which is not in the timetable, so it does not turn shunting back into driving as a train (see `RunAround`).
---The mark `@` is of no use there: the driver who has stopped without it does not uncouple the locomotive on their own, so it is uncoupled
---by a command, and the uncoupled locomotive, alone at that W4, would take the mark as one for a multiple unit: the driver would change the cab
---towards the cars and drive as a train; after that, the W4 would turn shunting back into driving as a train again (MaSzyna `TController`,
---the speed table at a W4). The station is given back when the train leaves (see `.giveReversals()`). The driver stays in the cab they sit in
---(see `.keepCab()`), so that the direction of the train stays as known.
---Returns whether it has been given, and the reason if not.
---@param track Track The track.
---@param timetable ServerTimetable The timetable of the train.
---@return boolean, (string|Message)?
function TrainCommands.giveRunAroundHere(track, timetable)
	local driver, problem = TrainCommands.findDriver(track, timetable.id)
	if not driver then
		track:say(string.format("Timetable %s not given with the run-around: %s", timetable.id, problem), Severity.ERROR)
		return false, problem
	end
	local runAroundHere = timetable.runAroundHere
	timetable:markRunAroundHere()
	local given, reason = TrainCommands.sendTimetable(track, driver, timetable, 0, true)
	if not given then
		timetable.runAroundHere = runAroundHere
	end
	return given, reason
end

return TrainCommands
