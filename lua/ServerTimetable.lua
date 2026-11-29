local Timetable = require("lua.core.Timetable")

---The server side of a timetable. Builds itself from the timetable data, tracks the train through its stations,
---exports itself to the simulator and keeps the client up to date.
---@class ServerTimetable : Timetable
---@overload fun(id: string, data: table, startTime: string): ServerTimetable
local ServerTimetable = Timetable:derive("ServerTimetable")

---Creates a new Timetable from the timetable data and sends it to the client.
---@param id string Timetable ID (train number).
---@param data table Timetable data.
---@param startTime string The starting timetable time, e.g. `"10:30"`. Fractions are allowed, like `"10:30.5"`.
function ServerTimetable:new(id, data, startTime)
    Timetable.new(self, id)
    _Log.write(string.format("Creating timetable for train `%s`, starting at %s...", id, startTime))
    self:setHeader(data.category, data.name, data.line)

    -- Generate actual data.
    local time = ServerTimetable.getStartTimeForDay(_Time.timeToObj(startTime), _CurrentTime)
    for i, stationData in ipairs(data.stations) do
        ---@type TimetableEntry
        local station = {
            name = stationData.name,
            track = stationData.track,
            speed = stationData.speed,
            km = stationData.km,
            tracks = stationData.tracks
        }

        -- Calculate arrival and departure times
        time = time + (stationData.travelTime or 0) * 60
        -- Arrival time is present if the train is stopping on the station, and also on the first and last stop
        station.arrival = (stationData.stopTime or i == 1 or i == #data.stations) and time or nil
        time = time + (stationData.stopTime or 0) * 60
        -- Departure time is present if this is not the final stop
        station.departure = i < #data.stations and time or nil

        self:setStop(i, station)
    end

    _Log.write("- Stations:")
    self:examine()
    self:sendToClient()

    _Log.write(string.format("Created timetable `%s`!", id))
end

---Moves the given start time of day to the simulation day closest to the current time, so that the timetable times can be compared with the actual ones.
---For example, a timetable starting at 00:40 issued at 00:10 on day 1 starts on day 1, and one starting at 23:50 issued at 00:10 on day 1 started on day 0.
---@param startTime Time The start time of day (day 0).
---@param currentTime Time? The current simulation time. If not given, the start time is returned unchanged.
---@return Time
function ServerTimetable.getStartTimeForDay(startTime, currentTime)
    if not currentTime then
        return startTime
    end
    local day = 24 * 3600
    local time = startTime + currentTime.d * day
    local difference = time:getInt() - currentTime:getInt()
    if difference > day / 2 then
        time = time - day
    elseif difference < -day / 2 then
        time = time + day
    end
    return time
end

---Sends the whole timetable to the client.
function ServerTimetable:sendToClient()
    _Com.setTimetable(self.id, self.category, self.name, self.line, #self.stations)
    for i, station in ipairs(self.stations) do
        _Com.setTimetableStop(self.id, i, station)
        if station.arrivalAct or station.departureAct then
            _Com.setTimetableStopProgress(self.id, i, station.arrivalAct, station.departureAct)
        end
    end
    _Com.setTimetableCurrentStop(self.id, self.currentStation)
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
            _Com.setTimetableStopProgress(self.id, i, station.arrivalAct, station.departureAct)
        end
    end
    if self.currentStation ~= snapshot.currentStation then
        _Com.setTimetableCurrentStop(self.id, self.currentStation)
    end
end

---Executed when a train with this timetable enters the specified track by its ID.
---@param trackID string The track ID.
function ServerTimetable:onTrackBusy(trackID)
    local snapshot = self:getProgressSnapshot()
    -- This might be the train entering or leaving the station. Look for a station ID attached to this track... somewhere.
    local stationID = nil
    for i, schematicID in ipairs(_Obj:getSchematicList()) do
        -- TODO: Instead of iterating against every schematic, consider making a single global index.
        local schematic = _Obj:assertGetSchematic(schematicID)
        local trackIndexData = schematic.index:getTrack(trackID)
        if trackIndexData and trackIndexData.stationID then
            -- Found a station!
            stationID = trackIndexData.stationID
            break
        end
    end
    if stationID then
        -- Bingo! We've just entered a station. Which one?
        for i = self.currentStation, #self.stations do
            local stationEntry = self.stations[i]
            if stationEntry.name == stationID then
                self:say(string.format("Arrived to %s at %s", stationEntry.name, _CurrentTime:str()))
                -- If this is not the station we were supposed to go now, but instead later, advance the marker and print a warning.
                if i > self.currentStation then
                    self:say(string.format("WARNING: While doing so, %s stations have been omitted from the timetable!", i - self.currentStation))
                    -- If the current station has arrival and no departure time set, set it now before skipping over stations.
                    local currentStationEntry = self.stations[self.currentStation]
                    if (currentStationEntry.arrivalAct or self.currentStation == 1) and not currentStationEntry.departureAct then
                        currentStationEntry.departureAct = _CurrentTime
                    end
                    self.currentStation = i
                end
                -- Mark the arrival time.
                stationEntry.arrivalAct = _CurrentTime
                -- Avoid looking for another station. We've marked this one, that's enough. Especially important if we are going to be back here later.
                break
            end
        end
    elseif self.currentStation < #self.stations then
        -- We have entered a non-station track, so we need to mark the current station as left if we have arrived but not departed yet.
        -- TODO: Stuff like loco swapping or turning the loco around will trigger this mechanism! Make sure to rewrite this mechanism
        -- so that it activates when the train LEAVES the station track.
        local stationEntry = self.stations[self.currentStation]
        if (stationEntry.arrivalAct or self.currentStation == 1) and not stationEntry.departureAct then
            self:say(string.format("Departed from %s at %s", stationEntry.name, _CurrentTime:str()))
            -- Mark the departure time.
            stationEntry.departureAct = _CurrentTime
            -- Advance to the next station!
            self.currentStation = self.currentStation + 1
        end
    end
    self:say("Ping!")
    self:examine()
    self:sendProgressChanges(snapshot)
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
    -- Stations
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
        result = result .. "[       |     |                              po  " .. tracks .. " " .. strDeparture .. " |     ]\n"
    end
    result = result .. "[_______|_____|__________________________________" .. tracks .. "___________|_____]\n"
    return result
end

---Saves the timetable text to a temporary file that can be loaded by the simulator.
function ServerTimetable:exportSim()
    _Utils.saveFile("scenery/luascript/rj_tmp.txt", self:generateSimText())
end

return ServerTimetable
