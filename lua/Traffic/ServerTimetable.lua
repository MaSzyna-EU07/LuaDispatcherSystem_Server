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
	---The indices of the stations where the way of the train through the map leads back, so that it changes its direction there
	---(see `:markReversals()`).
	---@type table<integer, true>
	self.reversalStations = {}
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

---Notes that the train stands on the given track as it gets this timetable: on a track of a later station than its first one, e.g. a train put
---on the tracks at a station on its way, its first stations being beyond the scenery, it has arrived there now, so that it departs from there
---(and is shunted there, see `TrainShunting`). Its vehicles have entered the track before it has had the timetable, so the front has not been
---counted entering it (see `:onFrontEntered()`). At its first station, or on a track of none of its stations, nothing changes.
---@param trackID string The track ID.
function ServerTimetable:placeOn(trackID)
	local index = self:getStationIndexForTrack(trackID)
	if not index or index == 1 then
		return
	end
	local snapshot = self:getProgressSnapshot()
	self.currentStation, self.stationTrackID = index, trackID
	self.stations[index].arrivalAct = _CurrentTime
	self:say(string.format("Stands at %s on %s as it gets the timetable", self.stations[index].name, trackID), Severity.INFO)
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

---Returns the delay of the train at its station of the given index, in seconds, at least 0: that of the last time it has been seen
---at a station, or more if it should have got further by now: left the station it stands at, or come to the next one on the map, e.g. while
---it has not left its first station yet. The stations beyond the scenery do not count for the latter, as the train is not seen there.
---@param index integer The index of the station.
---@param now integer The current time, as `Time:getInt()`.
---@return integer
function ServerTimetable:getDelay(index, now)
	local delay = 0
	-- The first time of the timetable up to that station which the train has not got to yet.
	local pending = nil
	for i = index, 1, -1 do
		local entry = self.stations[i]
		if entry.departureAct or entry.arrivalAct then
			if entry.departureAct and entry.departure then
				delay = entry.departureAct:getInt() - entry.departure:getInt()
			elseif entry.arrivalAct and entry.arrival then
				delay = entry.arrivalAct:getInt() - entry.arrival:getInt()
			end
			if not entry.departureAct then
				pending = entry.departure or pending
			end
			break
		end
		if _MapIndex:getSchematicForStation(entry.name) then
			pending = entry.arrival or entry.departure or pending
		end
	end
	if pending then
		delay = math.max(delay, now - pending:getInt())
	end
	return math.max(0, delay)
end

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

---Returns whether the train changes its direction at the given station of this timetable: its way leads back from there (see `:markReversals()`).
---The dispatcher has the driver do it there once the train stands, by commands (see `DispatcherTrain:turnAtStation()`): the timetable
---for the simulator has no mark `@` of the station. Whether the locomotive runs around the train, there or at any other station, is decided
---at run time by its train, standing there the wrong way or pushed by its locomotive (see `DispatcherTrain.runAroundOn`), not by the timetable.
---@param index integer The station index.
---@return boolean
function ServerTimetable:turnsAt(index)
	return self.reversalStations[index] == true
end

---Finds the stations where the way of the train through the map leads back (see `TrainWays.getReversalStops()`), see `:turnsAt()`.
---Called when the timetable is issued (see `Objects:addTimetable()`).
function ServerTimetable:markReversals()
	self.reversalStations = TrainWays.getReversalStops(self)
	for i, index in ipairs(_Utils.tableGetSortedKeys(self.reversalStations)) do
		_Log.write(string.format("Timetable %s: the train changes its direction at %s", self.id, self.stations[index].name), Severity.INFO)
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
	-- Stations.
	local tracks = 2
	for i, station in ipairs(self.stations) do
		tracks = station.tracks or tracks
		if i > 1 then
			result = result .. "[       |" .. (station.speed and "_____" or "     ") .. "|----------------------------------" .. tracks .. "-----------|-----]\n"
		end
		local km = station.km or ""
		local speed = station.speed or ""
		local name = _SanitizeASCII(_Utils.strReplace(station.name, " ", "_"))
		local strArrival = station.arrival and _Time.timeToStr(station.arrival) or "  |  "
		result = result .. "[ " .. km .. " | " .. speed .. " | " .. name .. " " .. tracks .. " " .. strArrival .. " |     ]\n"
		local strDeparture = station.departure and _Time.timeToStr(station.departure) or ""
		-- The station facilities. Never `@`: the dispatcher tells the driver what to do at a station, see `:turnsAt()`.
		result = result .. "[       |     |                              po  " .. tracks .. " " .. strDeparture .. " |     ]\n"
	end
	result = result .. "[_______|_____|__________________________________" .. tracks .. "___________|_____]\n"
	return result
end

---Saves the timetable text to a temporary file that can be loaded by the simulator.
function ServerTimetable:exportSim()
	_API:writeSimFile("scenery/luascript/rj_tmp.txt", self:generateSimText())
end

return ServerTimetable
