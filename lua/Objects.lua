local Class = require("lua.core.class")
local Schematic = require("lua.Schematic")
local Blockade = require("lua.Blockade")
local Station = require("lua.Station")
local ServerTimetable = require("lua.ServerTimetable")
local Track = require("lua.Track")
local Switch = require("lua.Switch")
local Semaphore = require("lua.Semaphore")
local TrainTracker = require("lua.TrainTracker")
local RunAround = require("lua.RunAround")
local NotificationColor = require("lua.core.Enums.NotificationColor")

---@class Objects : Class
---@overload fun(): Objects
local Objects = Class:derive("Objects")

function Objects:new()
    ---@type table<string, Schematic>
    self.schematics = {}
    ---@type table<string, Blockade>
    self.blockades = {}
    ---@type table<string, Station>
    self.stations = {}
    ---@type table<string, ServerTimetable>
    self.timetables = {}
    -- Keys for `tracks`, `switches` and `semaphores` are guaranteed to be lowercase.
    ---@type table<string, Track>
    self.tracks = {}
    ---@type table<string, Switch>
    self.switches = {}
    ---@type table<string, Semaphore>
    self.semaphores = {}
    ---Knows where the trains are and which way they are going.
    self.trainTracker = TrainTracker()
    ---The run-arounds in progress, keyed by the timetable IDs of their trains.
    ---@type table<string, RunAround>
    self.runArounds = {}
end

---Adds a schematic to the schematic list. The index is the schematic name, e.g. "Eb".
---Returns the created object.
---@param id string The schematic ID (shortcut).
---@return Schematic
function Objects:addSchematic(id)
    self.schematics[id] = Schematic(id)
    return self.schematics[id]
end

---Adds a blockade to the blockade list. The index is the blockade name, e.g. "Eb-Tp".
---If a blockade with this name already exists (e.g. when reloading the schematic), it is destroyed first,
---so that it stops controlling the semaphores together with the new one.
---A bidirectional blockade keeps the direction of the old one, as the simulator still has it set.
---Returns the created object.
---@param id string The blockade ID (shortcut).
---@param data table The blockade data.
---@return Blockade
function Objects:addBlockade(id, data)
    local oldBlockade = self.blockades[id]
    if oldBlockade then
        oldBlockade:destroy()
    end
    local blockade = Blockade(id, data)
    if oldBlockade and blockade.bidirectional then
        blockade.direction = oldBlockade.direction
    end
    self.blockades[id] = blockade
    return blockade
end

---Removes a blockade, so that it no longer controls the semaphores. Does nothing if there is no such blockade.
---@param id string The blockade ID (shortcut).
function Objects:removeBlockade(id)
    local blockade = self.blockades[id]
    if blockade then
        blockade:destroy()
        self.blockades[id] = nil
    end
end

---Adds a station to the station list. The index is the station name, e.g. "Sulejówek Miłosna".
---Returns the created object.
---@param id string The station ID (its full name).
---@return Station
function Objects:addStation(id)
    self.stations[id] = Station(id)
    return self.stations[id]
end

---Adds a timetable to the timetable list. The index is the timetable name, e.g. "ROJ55101".
---Returns the created object.
---@param id string The timetable ID (its full name).
---@param data table The timetable data.
---@param startTime string The starting timetable time, e.g. `"10:30"`. Fractions are allowed, like `"10:30.5"`.
---@return ServerTimetable
function Objects:addTimetable(id, data, startTime)
    self.timetables[id] = ServerTimetable(id, data, startTime)
    -- The train may go the other way with its new timetable.
    self.trainTracker:forgetTrain(id)
    return self.timetables[id]
end

---Adds a track to the track list. The index is the track ID, converted to lowercase, e.g. "Eb_It2" -> "eb_it2".
---Returns the created object.
---@param id string The track ID.
---@return Track
function Objects:addTrack(id)
    self.tracks[string.lower(id)] = Track(id)
    return self.tracks[string.lower(id)]
end

---Adds a switch to the switch list. The index is the switch ID, converted to lowercase, e.g. "Eb_25ab" -> "eb_25ab".
---Returns the created object.
---@param id string The switch ID.
---@return Switch
function Objects:addSwitch(id)
    self.switches[string.lower(id)] = Switch(id)
    return self.switches[string.lower(id)]
end

---Adds a semaphore to the semaphore list. The index is the semaphore ID, converted to lowercase, e.g. "Eb_A" -> "eb_a".
---Returns the created object.
---@param id string The semaphore ID.
---@param data table The semaphore data.
---@return Semaphore
function Objects:addSemaphore(id, data)
    self.semaphores[string.lower(id)] = Semaphore(id, data)
    return self.semaphores[string.lower(id)]
end

---Returns a Schematic based on its simulation name (shortcut), or `nil` if it's not found.
---@param name string Schematic shortcut.
---@return Schematic?
function Objects:getSchematic(name)
	return self.schematics[name]
end

---Returns a Schematic based on its simulation name (shortcut), or throws an error if it's not found.
---@param name string Schematic shortcut.
---@return Schematic
function Objects:assertGetSchematic(name)
    local schematic = assert(self:getSchematic(name), "Tried to access a nonexistent schematic: " .. tostring(name))
    return schematic
end

---Returns a Blockade based on its simulation name, or `nil` if it's not found.
---@param name string Blockade ID.
---@return Blockade?
function Objects:getBlockade(name)
	return self.blockades[name]
end

---Returns a Blockade based on its simulation name, or throws an error if it's not found.
---@param name string Blockade ID.
---@return Blockade
function Objects:assertGetBlockade(name)
	local blockade = assert(self:getBlockade(name), "Tried to access a nonexistent blockade: " .. tostring(name))
    return blockade
end

---Returns a Station based on its simulation name, or `nil` if it's not found.
---@param name string Station ID.
---@return Station?
function Objects:getStation(name)
	return self.stations[name]
end

---Returns a Station based on its simulation name, or throws an error if it's not found.
---@param name string Station ID.
---@return Station
function Objects:assertGetStation(name)
	local station = assert(self:getStation(name), "Tried to access a nonexistent station: " .. tostring(name))
    return station
end

---Returns a Timetable based on its name (number), or `nil` if it's not found.
---@param name string Timetable shortcut.
---@return ServerTimetable?
function Objects:getTimetable(name)
	return self.timetables[name]
end

---Returns a Timetable based on its name (number), or throws an error if it's not found.
---@param name string Timetable shortcut.
---@return ServerTimetable
function Objects:assertGetTimetable(name)
    local timetable = assert(self:getTimetable(name), "Tried to access a nonexistent timetable: " .. tostring(name))
    return timetable
end

---Returns a Track based on its simulation name, or `nil` if it is not found.
---@param name string For example: `"Eb_It2"`. Case-insensitive.
---@return Track?
function Objects:getTrack(name)
	return self.tracks[string.lower(name)]
end

---Returns a Track based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_It2"`. Case-insensitive.
---@return Track
function Objects:assertGetTrack(name)
	local track = assert(self:getTrack(name), "Tried to access an invalid track: " .. tostring(name):lower())
    return track
end

---Returns a Switch based on its simulation name, or `nil` if it is not found.
---@param name string For example: `"Eb_39"`. Case-insensitive.
---@return Switch?
function Objects:getSwitch(name)
	return self.switches[string.lower(name)]
end

---Returns a Switch based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_39"`. Case-insensitive.
---@return Switch
function Objects:assertGetSwitch(name)
	local switch = assert(self:getSwitch(name), "Tried to access an invalid switch: " .. tostring(name):lower())
    return switch
end

---Returns a Semaphore based on its simulation name, or `nil` if it is not found.
---@param name string For example: `"Eb_A"`. Case-insensitive.
---@return Semaphore?
function Objects:getSemaphore(name)
	return self.semaphores[string.lower(name)]
end

---Returns a Semaphore based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_A"`. Case-insensitive.
---@return Semaphore
function Objects:assertGetSemaphore(name)
	local semaphore = assert(self:getSemaphore(name), "Tried to access an invalid semaphore: " .. tostring(name):lower())
    return semaphore
end

---Returns a list of schematic IDs, sorted alphabetically.
---@return string[]
function Objects:getSchematicList()
	return _Utils.tableGetSortedKeys(self.schematics)
end

---Returns a list of blockade IDs, sorted alphabetically.
---@return string[]
function Objects:getBlockadeList()
	return _Utils.tableGetSortedKeys(self.blockades)
end

---Returns a list of station IDs, sorted alphabetically.
---@return string[]
function Objects:getStationList()
	return _Utils.tableGetSortedKeys(self.stations)
end

---Returns a list of timetable IDs, sorted alphabetically.
---@return string[]
function Objects:getTimetableList()
	return _Utils.tableGetSortedKeys(self.timetables)
end

---Returns a list of track IDs, sorted alphabetically.
---@return string[]
function Objects:getTrackList()
	return _Utils.tableGetSortedKeys(self.tracks)
end

---Returns a list of switch IDs, sorted alphabetically.
---@return string[]
function Objects:getSwitchList()
	return _Utils.tableGetSortedKeys(self.switches)
end

---Returns a list of semaphore IDs, sorted alphabetically.
---@return string[]
function Objects:getSemaphoreList()
	return _Utils.tableGetSortedKeys(self.semaphores)
end

---Returns the run-around in progress of the train with the given timetable, if any.
---@param timetableID string The timetable ID of the train.
---@return RunAround?
function Objects:getRunAround(timetableID)
	return self.runArounds[timetableID]
end

---Starts running the locomotive of the train standing on the given track around its train. Problems are reported to the client.
---@param track Track The track the train is standing on.
function Objects:startRunAround(track)
	local timetableID = track:getTimetable()
	local problem = nil
	if not timetableID or _IsNoTimetableName(timetableID) then
		problem = "there is no train with a timetable"
	elseif self.runArounds[timetableID] then
		problem = "it is in progress already"
	end
	-- The track may be on more than one schematic: the run-around is planned where the locomotive can be shunted to and from it.
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not problem and not schematic then
		problem = "the track has no shunting target on any schematic"
	end
	-- See `RunAround` for why the timetable must say so.
	local timetable = timetableID and self.timetables[timetableID]
	if not problem and not (timetable and timetable:hasRunAroundAt(timetable.currentStation)) then
		problem = "the timetable of the train has no run-around (`runAround`) at its current station"
	elseif not problem and timetable and not timetable:hasStopAt(timetable.currentStation) then
		-- Without a stop, the route out of the station would be set right after the run-around, without waiting for the departure time.
		problem = "the train has no stop at its current station"
	end
	if problem then
		_Com.notify(string.format("Run-around on %s not started: %s", track.id, problem), NotificationColor.RED)
		return
	end
	---@cast timetableID string
	---@cast schematic Schematic
	local runAround = RunAround(schematic, track.id, timetableID)
	local planned, reason = runAround:plan()
	if not planned then
		_Com.notify(string.format("Run-around of %s on %s not started: %s", timetableID, track.id, reason), NotificationColor.RED)
		return
	end
	self.runArounds[timetableID] = runAround
	runAround:start()
end

---Stops the run-around of the train which has been standing on the given track, if any. The routes set for it stay.
---@param track Track The track the train has been standing on.
function Objects:stopRunAround(track)
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.runArounds)) do
		if self.runArounds[timetableID].trackID == track.id then
			self.runArounds[timetableID]:stop()
			self.runArounds[timetableID] = nil
			_Com.notify(string.format("Run-around of %s on %s stopped", timetableID, track.id), NotificationColor.ORANGE)
		end
	end
end

---Advances the run-arounds in progress and forgets the finished ones. Called every second.
function Objects:updateRunArounds()
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.runArounds)) do
		local runAround = self.runArounds[timetableID]
		runAround:update()
		if runAround:isDone() then
			self.runArounds[timetableID] = nil
			-- The plan of the train was made for it arriving, possibly without a way out: it can leave through the exit it came from now.
			-- The dispatcher makes a new plan for it standing on the track, in its next tick.
			runAround.schematic.dispatcher:removeTrain(timetableID)
		end
	end
end

return Objects