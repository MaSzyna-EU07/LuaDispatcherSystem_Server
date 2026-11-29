local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")

---Keeps track of where the front of each train is and which way it is going.
---
---The simulator does not tell the direction of a vehicle. Instead, when a vehicle enters a track next to a track it has been on,
---it has crossed the boundary between these tracks, and that boundary tells the direction on the schematic.
---The front of a train is the track that any of its vehicles has entered last while no other vehicle of the train was there.
---This also handles trains changing direction: the next track they enter is on the other end of the train.
---
---Only the `:inc` events are used, because the `:dec` events are not reliable yet (see `Track:free()`).
---A vehicle enters a track only when it is not counted on it yet: the axles of a vehicle moving between the parts
---of the same track send more `:inc` events for it, also after the vehicle has entered the next track.
---
---In practice, only the vehicle with the driver has the timetable name, so the front of a train is where that vehicle is.
---@class TrainTracker : Class
---@overload fun(): TrainTracker
local TrainTracker = Class:derive("TrainTracker")

---Where the front of a train is: the track it has entered last, and the track it came from, if known.
---@alias TrainHeadData {track: string, from: string?}
---Where the front of a train is: the track it has entered last, the track it came from (if known), and if the direction is known,
---the boundary it has entered that track through (`tile`, the first tile of the track, entered by moving in the direction `dir`).
---@alias TrainHead {track: string, from: string?, tile: Tile?, dir: integer?}
---A track entered by a vehicle and the value of `_Ticks` at that moment.
---@alias TrainTrackerEntry {track: string, tick: integer}

---How many recently entered tracks are remembered for each vehicle.
local RECENT_TRACK_COUNT = 8

---Creates a Train Tracker.
function TrainTracker:new()
    ---The tracks each vehicle has recently entered, the most recent one last.
    ---@type table<TDynamicObject*, TrainTrackerEntry[]>
    self.vehicleTracks = {}
    ---The front of each train, keyed by timetable ID.
    ---@type table<string, TrainHeadData>
    self.heads = {}
end

---Updates the train data when an axle of a vehicle enters a track.
---@param track Track The track.
---@param vehicle TDynamicObject* The vehicle.
function TrainTracker:onVehicleEnter(track, vehicle)
    if track.vehicles[vehicle] then
        -- The vehicle is on this track already: another of its axles, or an axle moving between the parts of this track.
        return
    end
    local entries = self.vehicleTracks[vehicle] or {}
    self.vehicleTracks[vehicle] = entries
    local last, beforeLast = entries[#entries], entries[#entries - 1]
    if last and beforeLast and beforeLast.track == track.id and last.tick >= _Ticks - 1 then
        -- Going back right after entering the next track is not a real move, as changing direction takes longer.
        -- It happens when the axles of the vehicle on the track it has left are counted inaccurately.
        return
    end
    local timetableID = _API:trainGetName(vehicle)
    if _IsNoTimetableName(timetableID) then
        timetableID = nil
    end
    -- The vehicle came from the most recent track it has been on that meets this one.
    local from = self:getPreviousTrack(entries, track.id)
    -- Vehicles placed across two tracks, e.g. when the scenery starts, enter both of them at the same moment without moving.
    -- If the train has been moving already, a vehicle quickly crossing a short track is fine.
    if from and from.tick == _Ticks and not (timetableID and self:getHead(timetableID) and self:getHead(timetableID).dir) then
        from = nil
    end
    self:addEntry(entries, track.id)
    if timetableID and not self:isTrainOnTrack(timetableID, track, vehicle) then
        self.heads[timetableID] = {track = track.id, from = from and from.track}
        _Log.write(string.format("[TRAIN TRACKER] %s: front on %s, from %s", timetableID, track.id, from and from.track or "unknown"), Severity.INFO)
    end
end

---Returns the most recently entered track from the list which meets the given track, or `nil` if there is none.
---@private
---@param entries TrainTrackerEntry[] The tracks recently entered by a vehicle.
---@param trackID string The track the vehicle is entering.
---@return TrainTrackerEntry?
function TrainTracker:getPreviousTrack(entries, trackID)
    for i = #entries, 1, -1 do
        if entries[i].track ~= trackID and self:findBoundary(entries[i].track, trackID) then
            return entries[i]
        end
    end
end

---Adds a track to the end of a vehicle's track list, removing its earlier entry and the oldest entries over the limit.
---@private
---@param entries TrainTrackerEntry[] The tracks recently entered by a vehicle.
---@param trackID string The entered track.
function TrainTracker:addEntry(entries, trackID)
    for i = #entries, 1, -1 do
        if entries[i].track == trackID then
            table.remove(entries, i)
        end
    end
    table.insert(entries, {track = trackID, tick = _Ticks})
    while #entries > RECENT_TRACK_COUNT do
        table.remove(entries, 1)
    end
end

---Returns whether any vehicle of the given train other than the given one is on the given track.
---@private
---@param timetableID string The timetable ID of the train.
---@param track Track The track.
---@param vehicle TDynamicObject* The vehicle to be skipped.
---@return boolean
function TrainTracker:isTrainOnTrack(timetableID, track, vehicle)
    for other, _ in pairs(track.vehicles) do
        if other ~= vehicle and _API:trainGetName(other) == timetableID then
            return true
        end
    end
    return false
end

---Returns the place where a train moving from the first track enters the second one, looking through all schematics.
---Returns `nil` if these tracks do not meet.
---@private
---@param track1 string The track the train is leaving.
---@param track2 string The track the train is entering.
---@return TrackBoundary?
function TrainTracker:findBoundary(track1, track2)
    for i, name in ipairs(_Obj:getSchematicList()) do
        local index = _Obj:getSchematic(name).index
        local boundary = index and index:getBoundary(track1, track2)
        if boundary then
            return boundary
        end
    end
end

---Returns where the front of the given train is, or `nil` if it is not known.
---The `tile` and `dir` fields are present only if the direction of the train is known.
---@param timetableID string The timetable ID of the train.
---@return TrainHead?
function TrainTracker:getHead(timetableID)
    local data = self.heads[timetableID]
    if not data then
        return nil
    end
    -- The boundary is looked up each time, as the schematics and their tiles are recreated when they are reloaded.
    local boundary = data.from and self:findBoundary(data.from, data.track)
    return {track = data.track, from = data.from, tile = boundary and boundary.tile, dir = boundary and boundary.dir}
end

---Sets where the front of the given train is, when it is known otherwise than from its vehicles entering tracks.
---E.g. after a run-around, the locomotive is back on the track where it has not stopped being counted, so its coming back is not noticed.
---The vehicles of the train on the given track are treated as if they have entered it now, so the next track they enter is entered from it.
---@param timetableID string The timetable ID of the train.
---@param track Track The track the front of the train is on.
---@param from string? The track behind the front of the train, i.e. at the other end of the given track, as the train is going to move.
function TrainTracker:setHead(timetableID, track, from)
    for vehicle, _ in pairs(track.vehicles) do
        if _API:trainGetName(vehicle) == timetableID then
            local entries = self.vehicleTracks[vehicle] or {}
            self.vehicleTracks[vehicle] = entries
            self:addEntry(entries, track.id)
        end
    end
    self.heads[timetableID] = {track = track.id, from = from}
    _Log.write(string.format("[TRAIN TRACKER] %s: front set on %s, from %s", timetableID, track.id, from or "unknown"), Severity.INFO)
end

---Forgets everything known about the given train. Called when a timetable is (re)issued, as the train may go the other way now.
---@param timetableID string The timetable ID of the train.
function TrainTracker:forgetTrain(timetableID)
    self.heads[timetableID] = nil
end

return TrainTracker
