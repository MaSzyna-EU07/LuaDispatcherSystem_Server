local Class = require("lua.core.class")
local Message = require("lua.core.Message")
local Monitoring = require("lua.Monitoring")
local Severity = require("lua.core.Utils.LogSeverity")
local Speed = require("lua.core.Enums.Speed")

---@class Track
local Track = Class:derive("Track")

---Creates a Track.
---@param id string Full track ID, e.g. `"sta1_Iz1"`.
function Track:new(id)
	_Com:initTrack(id)

	self.id = id
	self.occupied = false
	self.reserved = false
	---@type Semaphore?
	self.semaphore = nil
	---The previous and the next track of the route of `self.semaphore`. The first track of the route has no previous one.
	---@type Track?
	self.routePrev = nil
	---@type Track?
	self.routeNext = nil
	---@type table<TDynamicObject*, integer>
	self.vehicles = {}
	self.monitoring = Monitoring()

	self:init()
end

---Initializes callbacks which listen for the changes in the simulator.
function Track:init()
	_Log.write("Creating track: " .. self.id, Severity.INFO)
	_Log.write("- Creating event callbacks...", Severity.INFO)
	-- An event with no delay runs at once; one with a delay waits in the queue of the simulator, which drops the calls of an event
	-- already waiting there. So `:inc` and `:dec` have no delay, or the axles of a train passing in the same frame would be lost.
	-- `:busy` has a very small delay so that it runs after the `:inc` of the first axle and sees the vehicle on the track.
	-- `:free` comes before the `:dec` of the last axle, so it still sees the vehicle which has left the track.
	_API:eventCreate(string.lower(self.id) .. ":busy", 0.001, 0, function() self:busy() end)
	_API:eventCreate(string.lower(self.id) .. ":free", 0, 0, function() self:free() end)
	_API:eventCreate(string.lower(self.id) .. ":inc", 0, 0, function(event, activator) self:addVehicle(activator) end)
	_API:eventCreate(string.lower(self.id) .. ":dec", 0, 0, function(event, activator) self:removeVehicle(activator) end)
	_Log.write("Created track: " .. self.id, Severity.SUCCESS)
end

function Track:__tostring()
	return string.format("T[%s : occupied=%s reserved=%s]", self.id, self.occupied, self.reserved)
end

---Sends an information about this track to the log.
---@param text string The message.
---@param severity LogSeverity? Severity.
function Track:say(text, severity)
	_Log.write(tostring(self.id) .. ": " .. text, severity)
end

---Returns whether this track is neither reserved nor occupied.
---@return boolean
function Track:isClear()
	return not (self.occupied or self.reserved)
end

---Reserves this track.
---@param semaphore Semaphore? If specified, this track will assigned to the semaphore. When this track is occupied, that semaphore will display a stop signal.
---@param prevTrack Track? The previous track of the route of that semaphore, if this is not the first one.
function Track:reserve(semaphore, prevTrack)
	self.reserved = true
	self:say("reserved", Severity.INFO)
	self:refreshSim()
	self:setSemaphore(semaphore, prevTrack)
end

---Cancels this track's reservation.
function Track:unreserve()
	self.reserved = false
	self:say("unreserved", Severity.INFO)
	self:refreshSim()
	self:setSemaphore()
end

---Marks this track as busy and removes reservation.
function Track:busy()
	self.reserved = false
	self.occupied = true
	self:say("occupied", Severity.INFO)
	self:refreshSim()
	-- Display a stop signal on the semaphore that depends on this track.
	-- Sz ("Sygnał zastępczy") is exempt, because it times out naturally.
	-- Ms2 is exempt, since it uses a different mechanism of going back to the stop signal.
	if self.semaphore and self.semaphore:getDisplayedSpeed() ~= Speed.SZ and self.semaphore:getDisplayedSpeed() ~= Speed.MS2 then
		-- A track further on the route than the first one, entered while the route from the semaphore up to it is unbroken, has been
		-- entered by another train than the one the route is for, e.g. one rolling back: that train is told (see `Objects:onRouteCut()`).
		-- The first track is entered by the train passing the semaphore, which may be another one too (see `Objects:onSemaphorePassed()`).
		local semaphore = assert(self.semaphore)
		local first = self.routePrev == nil
		local cut = not first and self:isReservedFromSemaphore()
		self:shutSemaphore()
		self:setSemaphore()
		if cut then
			_Obj:onRouteCut(semaphore.id, self.id)
		elseif first then
			_Obj:onSemaphorePassed(semaphore.id, self.id)
		end
	end
	self:call("busy")
end

---Frees and unreserves this track.
function Track:free()
	self.reserved = false
	self.occupied = false
	self:clearVehicles()
	self:say("freed", Severity.INFO)
	self:refreshSim()
	-- Display a stop signal, if Ms2 is displayed, unless this track belongs to an earlier route of the semaphore (see `:busy()`).
	if self.semaphore and self.semaphore:getDisplayedSpeed() == Speed.MS2 then
		self:shutSemaphore()
	end
	self:setSemaphore()
	self:call("free")
end

---Assigns or unassigns this Track from a semaphore. Affects the semaphore state.
---@private
---@param semaphore Semaphore? Which Semaphore this Track should belong to right now.
---@param prevTrack Track? The previous track of the route of that semaphore, if this is not the first one.
function Track:setSemaphore(semaphore, prevTrack)
	-- Before the early return: a track reserved again by the same semaphore belongs to its new route.
	self.routePrev = semaphore and prevTrack or nil
	self.routeNext = nil
	if self.routePrev then
		self.routePrev.routeNext = self
	end
	if self.semaphore == semaphore then
		return
	end
	if self.semaphore then
		self:say("no longer reserved by " .. self.semaphore.id, Severity.INFO)
		self.semaphore:unreserveTrack(self)
	end
	if semaphore then
		self:say("now reserved by " .. semaphore.id, Severity.INFO)
		semaphore:reserveTrack(self)
	end
	self.semaphore = semaphore
	_Com:setTrackReservation(self.id, semaphore and semaphore.id)
end

---Returns whether the route of this track's semaphore reaches it without a break: each track before it on that route
---still belongs to the semaphore and leads to this one. A train which has passed the semaphore breaks the route,
---as the tracks it has occupied no longer belong to the semaphore.
---@private
---@return boolean
function Track:isReservedFromSemaphore()
	local track = self
	while track.routePrev do
		local prev = track.routePrev
		if not prev or prev.semaphore ~= self.semaphore or prev.routeNext ~= track then
			return false
		end
		track = prev
	end
	return true
end

---If this Track is reserved from a semaphore and there is no break between this track and the semaphore, sets that semaphore to its stop signal.
---If a train has broken the reservation between the semaphore and this track, this track belongs to a route which the train
---has already entered, and the semaphore may display another route by now, so it is left as it is.
function Track:shutSemaphore()
	if self.semaphore and self:isReservedFromSemaphore() then
		self.semaphore:stop()
	end
end

---Removes all vehicles from this track, when it is freed.
---Only the last axle which has left the track should be counted here, as its `:dec` comes after `:free`.
---Anything else is a count gone wrong, which is cleared here so that it does not stay on the track.
function Track:clearVehicles()
	local vehicles = self:getVehicles()
	local axles = {}
	for i, vehicle in ipairs(vehicles) do
		axles[vehicle] = self.vehicles[vehicle]
	end
	_Utils.emptyTable(self.vehicles)
	_Obj.trainTracker:onTrackFreed(self)
	for i, vehicle in ipairs(vehicles) do
		-- The client counts the axles too, so each one still counted is removed there as well.
		for j = 1, axles[vehicle] do
			_Com:decTrackVehicle(self.id, tostring(vehicle))
		end
		_Obj.trainTracker:onVehicleLeave(self, vehicle)
	end
end

---Returns the vehicles on this track, in the order of their labels (`tostring()`), so that whatever is done with each of them is done
---in the same order each time a session is replayed: the label of a vehicle of the simulator is its address, which a replay gives its
---stand-in (see `tools/lib/session.lua`), while the order of `pairs()` depends on where the stand-ins are in the memory.
---@return TDynamicObject*[]
function Track:getVehicles()
	local vehicles = {}
	for vehicle, _ in pairs(self.vehicles) do
		table.insert(vehicles, vehicle)
	end
	table.sort(vehicles, function(a, b) return tostring(a) < tostring(b) end)
	return vehicles
end

---Adds the specified vehicle to this track. Duplicates are ignored.
---@param vehicle TDynamicObject* The vehicle to be added to this track.
function Track:addVehicle(vehicle)
	-- Before the vehicle is counted, so that the tracker can tell whether the train has just entered this track.
	local frontOf = _Obj.trainTracker:onVehicleEnter(self, vehicle)
	self.vehicles[vehicle] = (self.vehicles[vehicle] or 0) + 1
	_Com:incTrackVehicle(self.id, tostring(vehicle))
	-- The timetable of a vehicle can change at any time (e.g. a new one is issued), so check it each time the vehicle moves.
	local timetableID = _API:trainGetName(vehicle)
	_Com:setVehicleTimetable(tostring(vehicle), not _IsNoTimetableName(timetableID) and timetableID or nil)
	self:say("Added vehicle " .. _VehicleLabel(vehicle) .. ", now " .. tostring(self.vehicles[vehicle]))
	-- The timetable counts the train arriving at and leaving the stations by its front, also on a track which is occupied already,
	-- e.g. by the cars it couples to, or by the rear of the train in front.
	local timetable = frontOf and _Obj:getTimetable(frontOf)
	if timetable then
		timetable:onFrontEntered(self.id)
	end
end

---Removes the specified vehicle from this track.
---@param vehicle TDynamicObject* The vehicle to be removed from this track.
function Track:removeVehicle(vehicle)
	if not self.vehicles[vehicle] then
		if not self.occupied then
			-- The `:dec` of the last axle, which comes after `:free` has cleared the vehicles.
			self:say("Vehicle " .. _VehicleLabel(vehicle) .. " has left the track after it has been freed")
		else
			self:say("Attempt to remove vehicle " .. _VehicleLabel(vehicle) .. " with already 0 axles on this track!", Severity.ERROR)
		end
		return
	end
	self.vehicles[vehicle] = self.vehicles[vehicle] > 1 and self.vehicles[vehicle] - 1 or nil
	_Com:decTrackVehicle(self.id, tostring(vehicle))
	self:say("Removed vehicle " .. _VehicleLabel(vehicle) .. ", now " .. tostring(self.vehicles[vehicle] or 0))
	if not self.vehicles[vehicle] then
		_Obj.trainTracker:onVehicleLeave(self, vehicle)
	end
end

---Returns the vehicle with the driver of a train on this track: of the train with the given timetable ID, or, without one,
---of the only train with a driver on this track. Only the vehicle with the driver has the name of its train (`trainGetName()`),
---the cars have none, and each train has one driver. Returns `nil` and the reason if there is no such vehicle, or if there is
---more than one train with a driver on this track and no timetable ID tells which one: a command given to all of them would
---e.g. uncouple the locomotive of another train, or give two trains the same timetable.
---@param timetableID string? The timetable ID of the train, or `nil` for the only train with a driver on this track.
---@return TDynamicObject*?, Message?
function Track:findDriver(timetableID)
	local drivers, names = {}, {}
	for i, vehicle in ipairs(self:getVehicles()) do
		local name = _API:trainGetName(vehicle)
		if name and (not timetableID or name == timetableID) then
			table.insert(drivers, vehicle)
			table.insert(names, _IsNoTimetableName(name) and Message("track.trainWithoutTimetable") or name)
		end
	end
	if #drivers == 0 then
		if timetableID then
			return nil, Message("track.noDriverOf", {train = timetableID, track = self.id})
		end
		return nil, Message("track.noDriver", {track = self.id})
	end
	if #drivers > 1 and not timetableID then
		return nil, Message("track.manyDrivers", {count = #drivers, track = self.id, trains = Message.list(names)})
	end
	return drivers[1]
end

---Sends a command to the driver of a train on this track, see `:findDriver()`: of the train with the given timetable ID,
---or of the only train with a driver on this track. Returns whether it has been sent, and the reason if not.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@param timetableID string? The timetable ID of the train, or `nil` for the only train with a driver on this track.
---@return boolean, (string|Message)?
function Track:sendCommand(str, num1, num2, timetableID)
	local driver, problem = self:findDriver(timetableID)
	if not driver then
		self:say(string.format("Command %s %s %s not sent: %s", str, num1, num2, problem), Severity.ERROR)
		return false, problem
	end
	self:say(string.format("Sending command: %s %s %s", str, num1, num2), Severity.INFO)
	_API:dynobjCommand(driver, {str = str, num1 = num1, num2 = num2})
	return true
end

---Returns the timetable name of the train on this track, or `nil` if nothing is there.
---If the train does not have any timetable, returns `"none"`.
---If there are vehicles of more than one train, returns the first name in alphabetical order, see `:getTimetables()`.
---@return string?
function Track:getTimetable()
	local names = self:getTimetables()
	return names[1] or (not _Utils.tableIsEmpty(self.vehicles) and "none" or nil)
end

---Returns the timetable names of all trains with vehicles on this track, in alphabetical order. Vehicles without a timetable are left out.
---There can be more than one train, e.g. when a train enters the track before another one has left it.
---@return string[]
function Track:getTimetables()
	local names = {}
	for i, vehicle in ipairs(self:getVehicles()) do
		local name = _API:trainGetName(vehicle)
		if name and not _IsNoTimetableName(name) then
			names[name] = true
		end
	end
	return _Utils.tableGetSortedKeys(names)
end

---The first value of the command `Timetable` (also given with a timetable as text) for a train which goes as a shunting move to the track
---of its first station first, e.g. from a parking track (see `Circulations:getStartPlatform()`): the AI driver starts shunting and waits
---for a signal, keeps to the shunting signals, and drives as a train from the W4 of that station on (MaSzyna `TController::OrdersInit()`).
---With 0 the driver drives as a train at once, past the shunting signals; the mark `@` of the station would make the driver change the cab
---of a multiple unit at that W4, or uncouple a locomotive there. As with this speed the driver also pulls up to whatever is ahead, also to the end
---of the tracks, the driver is then told to wait for a signal (`Shunt -2 0`, see `SHUNTING_WAIT`).
Track.SHUNTING_START_SPEED = 0.01
---The command which makes the driver go on shunting and wait for a signal before moving, uncoupling nothing (MaSzyna `TController`,
---the command `Shunt`: `-2` waits, `0` couples nothing).
Track.SHUNTING_WAIT = {str = "Shunt", num1 = -2, num2 = 0}

---Generates and sends a new timetable to the only train with a driver on this track, see `:findDriver()`, or to the given driver.
---A simulator which takes a timetable as text gets it so, otherwise as a file and the command `Timetable` (see `API:canSetTimetableText()`).
---Returns whether it has been sent, and the reason if not. Without a driver the timetable is not created, so that no train is left
---with a timetable it has not got: also when the vehicle given has no driver any longer, e.g. as the driver of a multiple unit has gone
---to its other end to change the cab.
---@param number string The full train number, e.g. `"ROJ55101"`.
---@param data table The timetable data.
---@param startTime string|Time The starting timetable time, e.g. `"10:30"`, see `ServerTimetable:new()`.
---@param driver TDynamicObject*? The vehicle with the driver, e.g. of a train put on this track by the server, see `EntrySchedule`.
---@param shunting boolean? Whether the train first goes as a shunting move to the track of its first station, see `SHUNTING_START_SPEED`.
---@return boolean, (string|Message)?
function Track:setTimetable(number, data, startTime, driver, shunting)
	local problem = nil
	if not driver then
		driver, problem = self:findDriver()
	elseif not _API:trainGetName(driver) then
		driver, problem = nil, Message("track.driverGone", {track = self.id})
	end
	if not driver then
		self:say(string.format("Timetable %s not given: %s", number, problem), Severity.ERROR)
		return false, problem
	end
	local timetable = _Obj:addTimetable(number, data, startTime)
	local speed = shunting and Track.SHUNTING_START_SPEED or 0
	local given, reason = true, nil
	if not _API:canSetTimetableText() then
		timetable:exportSim()
		self:say(string.format("Sending command: Timetable:luascript/rj_tmp for %s", number), Severity.INFO)
		_API:dynobjCommand(driver, {str = "Timetable:luascript/rj_tmp", num1 = speed, num2 = 0})
	else
		self:say(string.format("Giving timetable %s as text", number), Severity.INFO)
		given, reason = _API:vehicleSetTimetable(driver, timetable:generateSimText(), speed, 0)
		if not given then
			self:say(string.format("Timetable %s not taken by the simulator: %s", number, tostring(reason)), Severity.ERROR)
		end
	end
	if given and shunting then
		local wait = Track.SHUNTING_WAIT
		self:say(string.format("Sending command: %s %s %s", wait.str, wait.num1, wait.num2), Severity.INFO)
		_API:dynobjCommand(driver, {str = wait.str, num1 = wait.num1, num2 = wait.num2})
	end
	return given, reason
end

---Subscribes the track to the specified action. When that action is performed, the specified function will be called.
---@param action "busy"|"free" The action to be listening for.
---@param f function The function to be called when the action happens.
---@param ... any Parameters for the function to be executed with.
function Track:monitor(action, f, ...)
	self.monitoring:monitor(action, f, ...)
end

---Unsubscribes the specified owner from the specified action.
---@param action "busy"|"free" The action to stop listening for.
---@param owner any The owner, i.e. the first parameter the functions have been subscribed with.
function Track:unmonitor(action, owner)
	self.monitoring:unmonitor(action, owner)
end

---Performs the specified action for the listeners to handle. Executes all previously subscribed functions.
---@param action "busy"|"free" The action to be listening for.
function Track:call(action)
	self.monitoring:call(action)
end

---Sends current state of this track to the dispatcher log.
function Track:refreshSim()
	_Com:setTrack(self.id, self.occupied, self.reserved)
end

return Track