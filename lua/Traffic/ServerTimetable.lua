local Timetable = require("lua.core.Timetable")
local Severity = require("lua.core.Utils.LogSeverity")
local TimetableFile = require("lua.core.TimetableFile")
local TrainWays = require("lua.core.TrainWays")

---The server side of a timetable. Builds itself from the timetable data, tracks the train through its stations,
---exports itself to the simulator and keeps the client up to date.
---@class ServerTimetable : Timetable
---@overload fun(id: string, data: table, startTime: string|Time, technical: boolean?): ServerTimetable
local ServerTimetable = Timetable:derive("ServerTimetable")

---Creates a new Timetable from the timetable data and sends it to the client.
---@param id string Timetable ID (train number).
---@param data table Timetable data.
---@param startTime string|Time The starting timetable time, e.g. `"10:30"`, on the day nearest to the current time (see `TimetableFile.getStartTimeForDay()`).
---Fractions are allowed, like `"10:30.5"`. A time with its day, e.g. of a timetable of a circulation (see `Circulations`), is taken as it is.
---@param technical boolean? Whether it is no timetable of a train, which is not sent to the client, but only given to a driver to name it,
---e.g. a shunting locomotive (see `ShuntingTask`).
function ServerTimetable:new(id, data, startTime, technical)
	Timetable.new(self, id)
	---The track of the current station the front of the train has last been on.
	---@type string?
	self.stationTrackID = nil
	---@type DepartureCandidate?
	self.departureCandidate = nil
	---The indices of the stations where the locomotive runs around its train (`"runAround": true` in the station data).
	---TODO: This is temporary. Whether a run-around happens at a station is not guaranteed (e.g. in emergencies), so it should be decided
	---at run time and not fixed in the timetable. It is needed now, as only the `@` mark makes the AI drivers leave the W4 of a station
	---in the shunting mode, see `RunAround`.
	---@type table<integer, true>
	self.runAroundStations = {}
	---The indices of the stations where the way of the train through the map leads back, so that it changes its direction there
	---(see `:markReversals()`). They get the `@` mark too, once `reversalsGiven` is set: a train with a locomotive gets it run around there,
	---while the driver of a multiple unit changes the cab on their own when stopping there.
	---@type table<integer, true>
	self.reversalStations = {}
	---Whether the driver has been given this timetable with the mark `@` of `reversalStations`. With the mark, the AI driver queues
	---its orders for those stations when it gets the timetable, and a cab change the server tells it before then (`Change_direction`)
	---takes the place of the order to drive as a train: after the cab change the driver goes on with the order of the first marked station,
	---e.g. uncoupling the locomotive from its cars there and then (MaSzyna `TController::OrderNext()`). So the timetable is given
	---without the mark first, and with it again right before the train leaves the track it gets the timetable on (see `TrainCommands.giveReversals()`),
	---unless it is not told to change the cab before it leaves, e.g. coming into the scenery (see `EntrySchedule:giveTimetable()`).
	---TODO: This is a workaround. Once the simulator no longer needs the `@` mark (see `runAroundStations`), giving the timetable again
	---with the marks is to be dropped.
	self.reversalsGiven = false
	---The index of the station where the dispatcher has decided at run time that the locomotive runs around the train standing there the wrong way
	---(see `DispatcherTrain.runAroundOn`), so that it is left out of the timetable for the simulator until the train leaves (see `:markRunAroundHere()`).
	---@type integer?
	self.runAroundHere = nil
	---The first station whose mark `@` the timetable for the simulator has: when given again with `reversalStations` right before the train
	---leaves, the station it leaves has none, as a run-around there has been done (see `TrainCommands.giveReversals()`).
	self.markedFrom = 1
	---The timetable data it has been made of, as for the command `ttd`, e.g. for its return timetable (see `ReturnTimetables`).
	---@type table
	self.data = data
	_Log.write(string.format("Creating timetable for train `%s`, starting at %s...", id, tostring(startTime)), Severity.DEBUG)
	self:setHeader(data.category, data.name, data.line)

	local start = type(startTime) == "table" and startTime or TimetableFile.getStartTimeForDay(_Time.timeToObj(startTime --[[@as string]]), _CurrentTime)
	local times = TimetableFile.getStationTimes(data, start)
	for i, stationData in ipairs(data.stations) do
		---@type TimetableEntry
		local station = {
			name = stationData.name,
			track = stationData.track,
			speed = stationData.speed,
			km = stationData.km,
			tracks = stationData.tracks,
			arrival = times[i].arrival,
			departure = times[i].departure,
		}
		if stationData.runAround then
			self.runAroundStations[i] = true
		end

		self:setStop(i, station)
	end

	_Log.write("- Stations:", Severity.DEBUG)
	self:examine()
	if not technical then
		self:sendToClient()
	end

	_Log.write(string.format("Created timetable `%s`!", id), Severity.DEBUG)
end

---Sends the whole timetable to the client.
function ServerTimetable:sendToClient()
	_Com:setTimetable(self.id, self.category, self.name, self.line, #self.stations)
	for i, station in ipairs(self.stations) do
		_Com:setTimetableStop(self.id, i, station)
		if station.arrivalAct or station.departureAct then
			_Com:setTimetableStopProgress(self.id, i, station.arrivalAct, station.departureAct)
		end
	end
	_Com:setTimetableCurrentStop(self.id, self.currentStation)
end

---The progress of a timetable at some point: the current stop index and the actual times of all stops.
---@alias TimetableProgressSnapshot {currentStation: integer, times: {arrivalAct: Time?, departureAct: Time?}[]}

---Returns the current progress of this timetable: the actual times of all stops and the current stop index.
---Pass it to `:sendProgressChanges()` after changing the progress to send only what has changed to the client.
---@private
---@return TimetableProgressSnapshot
function ServerTimetable:getProgressSnapshot()
	local snapshot = {currentStation = self.currentStation, times = {}}
	for i, station in ipairs(self.stations) do
		snapshot.times[i] = {arrivalAct = station.arrivalAct, departureAct = station.departureAct}
	end
	return snapshot
end

---Sends the progress of this timetable which has changed since the given snapshot was taken to the client.
---@private
---@param snapshot TimetableProgressSnapshot The snapshot from `:getProgressSnapshot()`.
function ServerTimetable:sendProgressChanges(snapshot)
	for i, station in ipairs(self.stations) do
		local times = snapshot.times[i]
		if station.arrivalAct ~= times.arrivalAct or station.departureAct ~= times.departureAct then
			_Com:setTimetableStopProgress(self.id, i, station.arrivalAct, station.departureAct)
		end
	end
	if self.currentStation ~= snapshot.currentStation then
		_Com:setTimetableCurrentStop(self.id, self.currentStation)
	end
end

---Executed when the front of the train with this timetable enters the specified track by its ID, see `TrainTracker:onVehicleEnter()`.
---The front of the train is the vehicle with the driver, the only one with the name of the train, which is in front in most cases.
---It is also counted on a track which is occupied already, e.g. by the cars the train couples to.
---
---Arrivals are marked when the train enters a track of its next station. Departures are marked in two stages, so that
---a locomotive moving away from its train (e.g. a locomotive change or running around the train) does not mark one:
---when the front leaves the station track, the time is remembered as a departure candidate, and it is confirmed when
---the front leaves the schematic of the station and the station track has been freed since (the cars have left too),
---or when the train arrives at a later station. If the front comes back to a track of the station, the candidate is dropped.
---
---While the locomotive is running around the train, or shunting with it (see `TrainShunting`), nothing is marked: it only moves around
---the station, also through its other tracks, and it comes back to the track its cars keep occupied, so that track does not become busy again.
---@param trackID string The track ID.
function ServerTimetable:onFrontEntered(trackID)
	if _Obj:getRunAround(self.id) or _Obj:getTrainShunting(self.id) then
		return
	end
	local snapshot = self:getProgressSnapshot()
	local index = self:getStationIndexForTrack(trackID)
	if index then
		self:onStationTrackEntered(trackID, index)
	elseif self.currentStation < #self.stations then
		self:onOtherTrackEntered(trackID)
	end
	self:examine()
	self:sendProgressChanges(snapshot)
end

---Returns the index of the first station from the current one onwards which the given track belongs to, or `nil` if there is none.
---@private
---@param trackID string The track ID.
---@return integer?
function ServerTimetable:getStationIndexForTrack(trackID)
	local stationID = _MapIndex:getStationForTrack(trackID)
	if not stationID then
		return nil
	end
	-- Look from the current station onwards, so that a station visited again later is not mistaken for an earlier one.
	for i = self.currentStation, #self.stations do
		if self.stations[i].name == stationID then
			return i
		end
	end
end

---Returns whether the train has arrived at its current station (or starts there) and has not departed from it yet.
---@private
---@return boolean
function ServerTimetable:isAtCurrentStation()
	local entry = self.stations[self.currentStation]
	return (entry.arrivalAct ~= nil or self.currentStation == 1) and not entry.departureAct
end

---Handles the train entering a track of the given station of its timetable.
---@private
---@param trackID string The track ID.
---@param index integer The index of the station.
function ServerTimetable:onStationTrackEntered(trackID, index)
	local entry = self.stations[index]
	if index == self.currentStation then
		-- Back on a track of the current station, e.g. after a locomotive change: the train has not departed.
		self:dropDepartureCandidate()
		self.stationTrackID = trackID
		if not entry.arrivalAct then
			entry.arrivalAct = _CurrentTime
			self:say(string.format("Arrived to %s at %s", entry.name, _CurrentTime:str()), Severity.INFO)
		end
		return
	end
	-- A later station: the train has surely departed from the current one.
	if self:isAtCurrentStation() then
		self:confirmDeparture(self.departureCandidate and self.departureCandidate.time or _CurrentTime)
	end
	if index > self.currentStation then
		self:say(string.format("%s stations have been omitted from the timetable", index - self.currentStation), Severity.WARNING)
		self.currentStation = index
	end
	self:dropDepartureCandidate()
	self.stationTrackID = trackID
	entry.arrivalAct = _CurrentTime
	self:say(string.format("Arrived to %s at %s", entry.name, _CurrentTime:str()), Severity.INFO)
end

---Handles the train entering a track which does not belong to any further station of its timetable.
---@private
---@param trackID string The track ID.
function ServerTimetable:onOtherTrackEntered(trackID)
	if not self:isAtCurrentStation() then
		return
	end
	if not self.departureCandidate then
		-- The front has just left the station track: the train may be departing, or only a locomotive may be moving away.
		self:setDepartureCandidate()
	end
	if not self:isTrackOnSchematicOf(trackID, self.stations[self.currentStation].name) then
		self.departureCandidate.frontLeft = true
		self:tryConfirmDeparture()
	end
end

---Returns whether the given track is on the schematic of the given station.
---If the schematic of the station is not known, returns `true`, so that the departure is confirmed only by arriving at a later station.
---@private
---@param trackID string The track ID.
---@param station string The station name.
---@return boolean
function ServerTimetable:isTrackOnSchematicOf(trackID, station)
	local schematic = _MapIndex:getSchematicForStation(station)
	return schematic == nil or schematic.index:getTrack(trackID) ~= nil
end

---A departure which has not been confirmed yet: when the front of the train has left the station track (`time`), which track it was (`trackID`),
---whether that track has been freed since (`trackFreed`), and whether the front has left the schematic of the station (`frontLeft`).
---@alias DepartureCandidate {time: Time, trackID: string?, trackFreed: boolean, frontLeft: boolean}

---Remembers the current time as a departure candidate and starts listening for the station track to be freed.
---@private
function ServerTimetable:setDepartureCandidate()
	local track = self.stationTrackID and _Obj:getTrack(self.stationTrackID)
	-- Without a known, occupied station track, there is nothing to wait for.
	local trackFreed = not (track and track.occupied)
	---@type DepartureCandidate
	self.departureCandidate = {time = _CurrentTime, trackID = self.stationTrackID, trackFreed = trackFreed, frontLeft = false}
	if not trackFreed then
		-- The track is known and occupied here, otherwise it would count as freed.
		assert(track, "The station track must exist to wait for it to be freed")
		track:monitor("free", ServerTimetable.onDepartureTrackFree, self)
	end
	self:say(string.format("Left the track of %s at %s, the departure will be confirmed once the train has left the station", self.stations[self.currentStation].name, _CurrentTime:str()), Severity.INFO)
end

---Forgets the departure candidate, if any, and stops listening for its station track to be freed.
---@private
function ServerTimetable:dropDepartureCandidate()
	local candidate = self.departureCandidate
	if not candidate then
		return
	end
	local track = candidate.trackID and _Obj:getTrack(candidate.trackID)
	if track then
		track:unmonitor("free", self)
	end
	self.departureCandidate = nil
end

---Executed when the station track of the departure candidate is freed.
---@private
function ServerTimetable:onDepartureTrackFree()
	if _Obj:getTimetable(self.id) ~= self then
		-- A timetable issued again replaces this one, which stops listening, as it would on every later freeing of the track.
		self:dropDepartureCandidate()
		return
	end
	if not self.departureCandidate then
		return
	end
	local snapshot = self:getProgressSnapshot()
	self.departureCandidate.trackFreed = true
	self:tryConfirmDeparture()
	self:sendProgressChanges(snapshot)
end

---Confirms the departure candidate if both the front of the train has left the schematic of the station and the station track has been freed.
---@private
function ServerTimetable:tryConfirmDeparture()
	local candidate = self.departureCandidate
	if candidate and candidate.frontLeft and candidate.trackFreed then
		self:confirmDeparture(candidate.time)
	end
end

---Marks the departure from the current station at the given time and moves on to the next station.
---@private
---@param time Time The departure time.
function ServerTimetable:confirmDeparture(time)
	local entry = self.stations[self.currentStation]
	entry.departureAct = time
	self:say(string.format("Departed from %s at %s", entry.name, time:str()), Severity.INFO)
	self:dropDepartureCandidate()
	self.stationTrackID = nil
	self.currentStation = self.currentStation + 1
end

---Returns whether the train stops at the given station of this timetable for some time, i.e. the dispatcher waits for its departure time there,
---see `ServerTimetable.waitsForDeparture()`.
---@param index integer The station index.
---@return boolean
function ServerTimetable:hasStopAt(index)
	return ServerTimetable.waitsForDeparture(self, self.stations[index])
end

-- What a stop is, for the dispatchers. The functions below take a timetable or its entries as tables, so that they work for any timetable.
-- There are two meanings, on purpose:
-- - the train stands at a station (`isStop()`): for some time, or as its final station, so that it takes a track there,
-- - the dispatcher waits there for its departure time (`waitsForDeparture()`): not at its final station, as it does not depart from there,
--   but at its first one, also without a stopping time, as it starts there.
-- A station with an arrival and no stopping time is passed through, as is one without an arrival.

---Returns whether the train stands at the station of the given entry: for some time, or as its final station.
---@param entry TimetableEntry The entry.
---@return boolean
function ServerTimetable.isStop(entry)
	return entry.arrival ~= nil and (entry.departure == nil or entry.departure ~= entry.arrival)
end

---Returns whether the dispatcher waits for the departure of the train at the station of the given entry of the given timetable:
---it stops there for some time, or starts there, and departs from there.
---@param timetable Timetable The timetable.
---@param entry TimetableEntry The entry.
---@return boolean
function ServerTimetable.waitsForDeparture(timetable, entry)
	return entry.arrival ~= nil and entry.departure ~= nil and (entry == timetable.stations[1] or entry.arrival ~= entry.departure)
end

---Returns the first entry of the given station in the given timetable which the train has not left yet, or `nil` if there is none.
---@param timetable Timetable The timetable.
---@param name string The station name.
---@return TimetableEntry?
function ServerTimetable.getPendingEntry(timetable, name)
	for i, entry in ipairs(timetable.stations) do
		if entry.name == name and not entry.departureAct then
			return entry
		end
	end
	return nil
end

---Returns whether the given station of this timetable has the `@` mark: the locomotive runs around its train there,
---as the station data says, or the train changes its direction there (see `:markReversals()`).
---@param index integer The station index.
---@return boolean
function ServerTimetable:hasRunAroundAt(index)
	return self.runAroundStations[index] == true or (self.reversalsGiven and self.reversalStations[index] == true)
end

---Marks the current station as the one where the locomotive runs around the train standing there the wrong way, as the dispatcher has decided
---(see `runAroundHere`): the station is left out of the timetable for the simulator, which must be given to the driver again then
---(see `TrainCommands.giveRunAroundHere()`).
function ServerTimetable:markRunAroundHere()
	self.runAroundHere = self.currentStation
end

---Returns whether the stations where the train changes its direction are still to be given to its driver with their mark `@`,
---see `reversalsGiven`, or the station of the run-around decided at run time is to be given back (see `runAroundHere`).
---@return boolean
function ServerTimetable:hasReversalsToGive()
	return (not self.reversalsGiven and next(self.reversalStations) ~= nil) or self.runAroundHere ~= nil
end

---Finds the stations where the way of the train through the map leads back (see `TrainWays.getReversalStops()`), to mark them with `@`
---in the timetable for the simulator (see `reversalsGiven`). Called when the timetable is issued (see `Objects:addTimetable()`).
function ServerTimetable:markReversals()
	self.reversalStations = TrainWays.getReversalStops(self)
	for i, index in ipairs(_Utils.tableGetSortedKeys(self.reversalStations)) do
		_Log.write(string.format("Timetable %s: the train changes its direction at %s, which is to get the mark @", self.id, self.stations[index].name), Severity.INFO)
	end
end

---Generates timetable text to be parsed by the simulator.
---@return string
function ServerTimetable:generateSimText()
	local station1 = _SanitizeASCII(_Utils.strReplace(self.stations[1].name, " ", "_"))
	local station2 = _SanitizeASCII(_Utils.strReplace(self.stations[#self.stations].name, " ", "_"))

	local result = ""
	-- Header
	result = result .. " __________________________________________________________________ \n"
	result = result .. "[ Rodzaj i numer pociągu                         | " .. self.id .. " ]\n"
	if self.category then
		result = result .. "[ Kategoria                                  | " .. self.category .. " ]\n"
	end
	if self.name or self.line then
		result = result .. "[ Nazwa pociągu                              | " .. (self.name or "") .. (self.line and "#" .. self.line or "") .. " ]\n"
	end
	result = result .. "[________________________________________________|_________________]\n"
	result = result .. "[                                                | " .. station1 .. " ]\n"
	result = result .. "[ Relacja pociągu                                | " .. station2 .. " ]\n"
	result = result .. "[________________________________________________|_________________]\n"
	result = result .. "[ Wymagany % ciężaru hamującego                  | 88%             ]\n"
	result = result .. "[________________________________________________|_________________]\n"
	result = result .. "[ Seria i obciążenie lokomotywy                  | EN57 192        ]\n"
	result = result .. "[________________________________________________|_________________]\n"
	-- Stations. The station of the run-around decided at run time is left out, see `runAroundHere`.
	local tracks = 2
	local first = true
	for i, station in ipairs(self.stations) do
		tracks = station.tracks or tracks
		if i ~= self.runAroundHere then
			if not first then
				result = result .. "[       |" .. (station.speed and "_____" or "     ") .. "|----------------------------------" .. tracks .. "-----------|-----]\n"
			end
			local km = station.km or ""
			local speed = station.speed or ""
			local name = _SanitizeASCII(_Utils.strReplace(station.name, " ", "_"))
			local strArrival = station.arrival and _Time.timeToStr(station.arrival) or "  |  "
			result = result .. "[ " .. km .. " | " .. speed .. " | " .. name .. " " .. tracks .. " " .. strArrival .. " |     ]\n"
			local strDeparture = station.departure and _Time.timeToStr(station.departure) or ""
			-- The station facilities. `@` makes the AI driver uncouple the locomotive after stopping and go on shunting, see `RunAround`,
			-- or, in a multiple unit, change the cab.
			local facilities = i >= self.markedFrom and self:hasRunAroundAt(i) and "po,@" or "po"
			result = result .. "[       |     |                              " .. facilities .. "  " .. tracks .. " " .. strDeparture .. " |     ]\n"
			first = false
		end
	end
	result = result .. "[_______|_____|__________________________________" .. tracks .. "___________|_____]\n"
	return result
end

---Saves the timetable text to a temporary file that can be loaded by the simulator.
function ServerTimetable:exportSim()
	_API:writeSimFile("scenery/luascript/rj_tmp.txt", self:generateSimText())
end

return ServerTimetable
