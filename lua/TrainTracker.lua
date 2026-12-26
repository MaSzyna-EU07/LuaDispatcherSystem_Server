local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---Keeps track of where the front of each train is and which way it is going.
---
---The simulator does not tell the direction of a vehicle. Instead, when a vehicle enters a track next to a track it has been on,
---it has crossed the boundary between these tracks, and that boundary tells the direction on the schematic.
---The front of a train is the track that any of its vehicles has entered last while no other vehicle of the train was there.
---This also handles trains changing direction: the next track they enter is on the other end of the train.
---
---A vehicle enters a track when its first axle does, i.e. when it is not counted on the track yet: its other axles,
---and the axles moving between the parts of the same track, send more `:inc` events for it. A vehicle leaves a track
---when its last axle does. A train going back without entering a new track, i.e. onto the track behind its front, which its vehicles
---have not left yet, is noticed when its front leaves the track of the front.
---
---In practice, only the vehicle with the driver has the timetable name, so the front of a train is where that vehicle is.
---The other vehicles of the train are found by the occupied tracks connected to it, see `:getTracks()`.
---@class TrainTracker : Class
---@overload fun(): TrainTracker
local TrainTracker = Class:derive("TrainTracker")

---Where the front of a train is: the track it has entered last, and the track it came from, if known.
---@alias TrainHeadData {track: string, from: string?}
---A track entered by a vehicle, the value of `_Ticks` at that moment, and the number of that change (see `TrainTracker.changes`).
---@alias TrainTrackerEntry {track: string, tick: integer, change: integer}

---Returns the vehicles which are the keys of the given table, in the same order each time, as `Track:getVehicles()` gives them:
---the order of `pairs()` depends on where the vehicles are in the memory, which differs between the simulator and a replay.
---@param vehicles table<TDynamicObject*, any> The table.
---@return TDynamicObject*[]
local function getSortedVehicles(vehicles)
	local list = {}
	for vehicle, _ in pairs(vehicles) do
		table.insert(list, vehicle)
	end
	table.sort(list, function(a, b) return tostring(a) < tostring(b) end)
	return list
end

---How many recently entered tracks are remembered for each vehicle. Enough for the longest train, see `:getTracks()`.
local RECENT_TRACK_COUNT = 32
---The bit of the coupler itself in what a coupling joins (see `API:vehicleGetCoupler()`): the vehicles coupled with it are one consist.
---The other bits: 2 the brake pipe, 4 the control, 8 the high voltage, 16 the gangway, 32 the main reservoir pipe, 64 the heating,
---128 permanent, 256 24 V, 512 110 V, 1024 3x400 V.
local COUPLER = 1
---The bit of the control in what a coupling joins: a vehicle coupled so is driven from the cab of another one, e.g. a control car.
local CONTROL = 4
---How many seconds the driver of a train takes to change the cab within the vehicle, e.g. a locomotive, for the train to go the other way.
local CAB_CHANGE_TIME = 60
---How many seconds the driver takes to go to a cab of another vehicle, e.g. at the other end of a multiple unit or to a control car.
local CAB_CHANGE_TIME_OTHER_VEHICLE = 180
---The kinds of drive of the vehicles which take their power from the overhead line, as their `.fiz` names them.
local ELECTRIC_ENGINES = {ElectricSeriesMotor = true, ElectricInductionMotor = true}

---A vehicle of the consist of a train, see `TrainTracker:getConsist()`: the vehicle, and whether it is turned the other way,
---i.e. its rear end faces the start of the consist.
---@alias TrainConsistVehicle {vehicle: TDynamicObject*, reversed: boolean}

---Returns whether the vehicle of the given entry of a consist has a driver's cab at its end facing the start of the consist, or the end of it.
---@param entry TrainConsistVehicle The entry.
---@param towardsStart boolean Whether the end facing the start of the consist is meant.
---@return boolean
local function hasCabTowards(entry, towardsStart)
	local front, rear = _API:vehicleGetCabs(entry.vehicle)
	-- A vehicle which is not turned the other way faces the start of the consist with its front end.
	if towardsStart ~= entry.reversed then
		return front
	end
	return rear
end

---Creates a Train Tracker.
function TrainTracker:new()
	---The tracks each vehicle has recently entered, the most recent one last.
	---@type table<TDynamicObject*, TrainTrackerEntry[]>
	self.vehicleTracks = {}
	---The front of each train, keyed by timetable ID.
	---@type table<string, TrainHeadData>
	self.heads = {}
	---The number of vehicles which have entered a track and of tracks which have been freed so far, to tell which came first.
	self.changes = 0
	---The number of the change when each track has been freed last, keyed by the track ID.
	---@type table<string, integer>
	self.freedAt = {}
	---The vehicles without a driver known to be in the consist of each train, keyed by its timetable ID, see `:getTracks()`.
	---@type table<string, table<TDynamicObject*, true>>
	self.consists = {}
	---The number of the change when the front of each train has entered each track last, keyed by the timetable ID and the track ID,
	---see `:hasFrontEnteredSince()`.
	---@type table<string, table<string, integer>>
	self.frontEntered = {}
	---The consist of each train as last read from the couplers, keyed by its timetable ID, with the moment it has been read at,
	---see `:getConsist()`.
	---@type table<string, {consist: TrainConsistVehicle[]?, set: table<TDynamicObject*, true>?, tick: integer?, change: integer, head: string?}>
	self.consistCache = {}
	---The vehicle with the driver of each train as last found by its timetable name, keyed by the timetable ID, see `:findLastDriver()`.
	---@type table<string, TDynamicObject*>
	self.lastDrivers = {}
	---The consist of each train as last known, keyed by the timetable ID, see `:findLastDriver()`.
	---@type table<string, TrainConsistVehicle[]>
	self.lastConsists = {}
	---What the coupling of the vehicle with the driver of each train with the rest of its consist joins, as last seen,
	---keyed by the timetable ID, see `:getDriverCouplings()`.
	---@type table<string, integer>
	self.driverCouplings = {}
	---The vehicle the vehicle with the driver of each train has been seen coupled to last, keyed by the timetable ID, none while it is uncoupled,
	---see `:noteDriverCouplings()`.
	---@type table<string, TDynamicObject*>
	self.driverCoupledTo = {}
	---Whether the consist of each train has been found to start behind the driver's vehicle (on the side of its rear end) last,
	---keyed by the timetable ID, see `:orderByDirection()`.
	---@type table<string, boolean>
	self.consistTurned = {}
	---The change (see `:getChange()`) at which the direction of each train has been looked for last by its cab, keyed by the timetable ID,
	---see `:inferDirection()`.
	---@type table<string, integer>
	self.directionLookedFor = {}
	---The trains whose direction could not be told by the isolated circuits, keyed by the timetable ID: the client has been told so once,
	---see `:inferDirection()`.
	---@type table<string, true>
	self.directionUnknownTold = {}
	---The circuit each train standing at the end of the tracks goes towards, keyed by the timetable ID: it has no track it has come from,
	---so its front is not set (see `:inferDirectionByIsolated()`, `:getTowards()`). Logged once.
	---@type table<string, string>
	self.towards = {}
	---The cab change the driver of each train is making for the train to go the other way, keyed by the timetable ID: when it has started,
	---as `_Ticks`, how many seconds it takes, the front of the train then, and whether the train is prepared (see `:startCabChange()`).
	---@type table<string, {since: integer, delay: number, track: string?, from: string?, prepared: boolean}>
	self.cabChanges = {}
	---The trains placed at the start of their circulation, keyed by the timetable ID: their crew has prepared them before, so that their driver
	---changes the cab at once until the train moves, see `:setPrepared()`.
	---@type table<string, true>
	self.prepared = {}
	---Since when the driver's vehicle of each train has been seen standing, and when it has been asked last, as `_Ticks`, keyed by
	---the timetable ID, see `:hasStood()`.
	---@type table<string, {since: integer, askedAt: integer}>
	self.standing = {}
end

---How many seconds may pass between two questions whether a train has stood (see `TrainTracker:hasStood()`) for it to be taken to have stood
---all the time between them: more than the 5 to 30 s between two ticks of a dispatcher (see `Dispatcher:tick()`), as otherwise a train which
---only its dispatcher asks about would be taken to have only just stopped after each longer one, and might never be told to change the cab.
local STANDING_ASKED_GAP = 35

---Executed when the front of the given train has entered the given track, once the track has counted its vehicle (see `:onVehicleEnter()`).
---The timetable counts the train arriving at and leaving the stations by its front, also on a track which is occupied already, e.g. by the cars
---it couples to, or by the rear of the train in front. The dispatchers waiting for the train there are told, see `Dispatcher:onFrontEntered()`.
---@param timetableID string The timetable ID of the train.
---@param trackID string The track.
function TrainTracker:onFrontEntered(timetableID, trackID)
	local timetable = _Obj:getTimetable(timetableID)
	if timetable then
		timetable:onFrontEntered(trackID)
	end
	for i, dispatcher in ipairs(_Obj:getDispatchers()) do
		dispatcher:onFrontEntered(timetableID, trackID)
	end
end

---Updates the train data when an axle of a vehicle enters a track.
---Returns the timetable ID of the train whose front has entered the track, if it has, or `nil`.
---@param track Track The track.
---@param vehicle TDynamicObject* The vehicle.
---@return string?
function TrainTracker:onVehicleEnter(track, vehicle)
	if track.vehicles[vehicle] then
		-- The vehicle is on this track already: another of its axles, or an axle moving between the parts of this track.
		return nil
	end
	local entries = self.vehicleTracks[vehicle] or {}
	self.vehicleTracks[vehicle] = entries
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
		self.frontEntered[timetableID] = self.frontEntered[timetableID] or {}
		self.frontEntered[timetableID][track.id] = self.changes
		_Log.write(string.format("[TRAIN TRACKER] %s: front on %s, from %s", timetableID, track.id, from and from.track or "unknown"), Severity.INFO)
		return timetableID
	end
	return nil
end

---Updates the train data when the last axle of a vehicle has left a track, or the track has been freed.
---If the vehicle with the timetable name has left the track of the front of its train and it is still on a track next to it,
---the train has gone back onto that track: its front is there now, going away from the track it has left.
---@param track Track The track.
---@param vehicle TDynamicObject* The vehicle.
function TrainTracker:onVehicleLeave(track, vehicle)
	local timetableID = _API:trainGetName(vehicle)
	if not timetableID or _IsNoTimetableName(timetableID) then
		return
	end
	local data = self.heads[timetableID]
	if not data or data.track ~= track.id or self:isTrainOnTrack(timetableID, track, vehicle) then
		return
	end
	local entries = self.vehicleTracks[vehicle] or {}
	for i = #entries, 1, -1 do
		local other = _Obj:getTrack(entries[i].track)
		if other and other ~= track and other.vehicles[vehicle] and self:findBoundary(track.id, other.id) then
			self.heads[timetableID] = {track = other.id, from = track.id}
			_Log.write(string.format("[TRAIN TRACKER] %s: front back on %s, from %s", timetableID, other.id, track.id), Severity.INFO)
			return
		end
	end
end

---Remembers that the given track has been freed. Called before its vehicles leave it, see `Track:clearVehicles()`.
---@param track Track The track.
function TrainTracker:onTrackFreed(track)
	self.changes = self.changes + 1
	self.freedAt[track.id] = self.changes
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
	self.changes = self.changes + 1
	table.insert(entries, {track = trackID, tick = _Ticks, change = self.changes})
	while #entries > RECENT_TRACK_COUNT do
		table.remove(entries, 1)
	end
end

---Returns whether any vehicle of the given train, other than the given one if any, is counted on the given track.
---Only the vehicle with the driver has the name of the train (see `API:trainGetName()`).
---@private
---@param timetableID string The timetable ID of the train.
---@param track Track The track.
---@param vehicle TDynamicObject*? The vehicle to be skipped.
---@return boolean
function TrainTracker:isTrainOnTrack(timetableID, track, vehicle)
	for i, other in ipairs(track:getVehicles()) do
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
	for i, schematic in ipairs(_Obj:getSchematics()) do
		local boundary = schematic.index and schematic.index:getBoundary(track1, track2)
		if boundary then
			return boundary
		end
	end
end


---Returns the tracks the given train takes, in order along the train, from its end in front (in the direction it goes) to its end behind,
---or an empty list if it is on no track. Only the vehicle with the driver tells which train it belongs to (see `API:trainGetName()`),
---so the other vehicles are found by the occupied tracks connected to it, as the vehicles of a train take an unbroken line of tracks.
---That line may go through the exits of the schematics, and it ends at a track which is free or has a vehicle of another train with a driver.
---
---If the direction of the train is known, the line goes backwards from the track of the locomotive (the front, see `:getHead()`) the way
---the train has come, through the switches as they are set now: what stands on the other branch of a switch is not its part, nor what
---has come to a track after the train has left it whole (it has been freed since), e.g. another train going the same way.
---What stands in front of the locomotive is not its part either, unless it is in its consist: the vehicles which have been seen on the tracks
---behind the locomotive are remembered (`consists`), so the line also goes forwards from the locomotive while the tracks hold any of them,
---as when the locomotive pushes its train. A vehicle of the consist on a track off the line has been uncoupled, and it is forgotten.
---The vehicles on the track of the locomotive are not learned, as they may be standing further on that track, e.g. for the train to couple to.
---If the direction is not known, the line goes through all the tracks next to each one, except from the track of the front,
---which the line leaves only to the tracks the locomotive or a vehicle of its consist is on too. This updates the consist of the train.
---
---A locomotive which has left the track of the front and is counted on no track is between the track circuits, e.g. on a stretch
---of the scenery which is in no circuit: the line still starts from the track of the front as long as that track is occupied by nothing
---of another train, so the train does not vanish there. Its front moves on when the locomotive enters the next track.
---@param timetableID string The timetable ID of the train.
---@return string[]
function TrainTracker:getTracks(timetableID)
	local data = self.heads[timetableID]
	local front = data and _Obj:getTrack(data.track)
	local betweenCircuits = false
	if data and front and not self:isTrainOnTrack(timetableID, front) then
		betweenCircuits = front.occupied and self:isPartOfTrain(timetableID, front) and not self:findCountedTrack(timetableID)
		if not betweenCircuits then
			return self:getTracksAround(timetableID)
		end
	end
	if not (data and data.from and front) then
		return self:getTracksAround(timetableID, betweenCircuits)
	end
	local boundary = self:findBoundary(front.id, data.from)
	if not boundary then
		return self:getTracksAround(timetableID, betweenCircuits)
	end
	local visited = {[front.id] = true}
	local locomotives = {}
	for i, vehicle in ipairs(front:getVehicles()) do
		if _API:trainGetName(vehicle) == timetableID then
			table.insert(locomotives, vehicle)
		end
	end
	-- Backwards, from the first tile of the track behind the front, entered by going backwards.
	local behind = self:followTracks(boundary.tile, boundary.dir, visited, function(track)
		return self:isPartOfTrain(timetableID, track) and not self:isFreedSincePassed(locomotives, track.id)
	end)
	self:learnConsist(timetableID, behind)
	-- Forwards, from the first tile of the track in front of the front, while the tracks hold any vehicle of the consist.
	local ahead = {}
	local entry = self:findBoundary(data.from, front.id)
	if entry then
		local follower = TrackFollower(entry.tile, entry.dir)
		follower:stepUntil(function(tile) return tile.trackID ~= nil and tile.trackID ~= front.id end)
		local tile = follower:getTile()
		if tile.trackID ~= front.id then
			ahead = self:followTracks(tile, follower.direction, visited, function(track)
				return self:hasConsistVehicle(timetableID, track) and self:isPartOfTrain(timetableID, track)
			end)
		end
	end
	local tracks = {}
	for i = #ahead, 1, -1 do
		table.insert(tracks, ahead[i])
	end
	table.insert(tracks, front.id)
	for i, trackID in ipairs(behind) do
		table.insert(tracks, trackID)
	end
	self:forgetUncoupled(timetableID, visited)
	return tracks
end

---Follows the tracks from the given tile in the given direction, through the switches as they are set now, while each next track
---meets the given condition, and returns their IDs in order. The tracks met are marked as visited, and a visited one ends the line.
---@private
---@param tile Tile The tile to start from, the first one of the first track.
---@param dir integer The direction of travel on that tile.
---@param visited table<string, true> The tracks visited already.
---@param condition fun(track: Track): boolean Whether a track is a part of the line.
---@return string[]
function TrainTracker:followTracks(tile, dir, visited, condition)
	local tracks = {}
	local follower = TrackFollower(tile, dir)
	local trackID = tile.trackID
	while trackID and not visited[trackID] do
		local track = _Obj:getTrack(trackID)
		if not track or not condition(track) then
			break
		end
		visited[trackID] = true
		table.insert(tracks, trackID)
		follower:stepUntil(function(t) return t.trackID ~= nil and t.trackID ~= trackID end)
		trackID = follower:getTile().trackID
	end
	return tracks
end

---Adds the vehicles without a driver on the given tracks, which are behind the locomotive of the given train, to its consist.
---@private
---@param timetableID string The timetable ID of the train.
---@param trackIDs string[] The tracks.
function TrainTracker:learnConsist(timetableID, trackIDs)
	local consist = self.consists[timetableID] or {}
	self.consists[timetableID] = consist
	for i, trackID in ipairs(trackIDs) do
		for j, vehicle in ipairs(_Obj:getTrack(trackID):getVehicles()) do
			if _IsNoTimetableName(_API:trainGetName(vehicle)) then
				consist[vehicle] = true
			end
		end
	end
end

---Returns whether any vehicle of the consist of the given train is counted on the given track.
---@private
---@param timetableID string The timetable ID of the train.
---@param track Track The track.
---@return boolean
function TrainTracker:hasConsistVehicle(timetableID, track)
	local consist = self:getConsistSet(timetableID) or self.consists[timetableID]
	if not consist then
		return false
	end
	for i, vehicle in ipairs(track:getVehicles()) do
		if consist[vehicle] then
			return true
		end
	end
	return false
end

---Forgets the vehicles of the consist of the given train which are counted on a track off its line: they have been uncoupled.
---A vehicle counted on no track is kept, as it may be between the track circuits.
---@private
---@param timetableID string The timetable ID of the train.
---@param line table<string, true> The tracks of the train.
function TrainTracker:forgetUncoupled(timetableID, line)
	local consist = self.consists[timetableID] or {}
	for i, vehicle in ipairs(getSortedVehicles(consist)) do
		if self.vehicleTracks[vehicle] then
			for j, entry in ipairs(self.vehicleTracks[vehicle]) do
				local track = _Obj:getTrack(entry.track)
				if track and track.vehicles[vehicle] and not line[entry.track] then
					consist[vehicle] = nil
					break
				end
			end
		end
	end
end

---Returns whether the given track has been freed since any of the given vehicles has entered it last.
---If so, the train of these vehicles has left it whole, and what is on it now has come there later, e.g. another train going the same way.
---Returns `false` if none of them is remembered to have entered it.
---@private
---@param vehicles TDynamicObject*[] The vehicles.
---@param trackID string The track ID.
---@return boolean
function TrainTracker:isFreedSincePassed(vehicles, trackID)
	local freedAt = self.freedAt[trackID]
	if not freedAt then
		return false
	end
	local entered = nil
	for i, vehicle in ipairs(vehicles) do
		if self.vehicleTracks[vehicle] then
			for j, entry in ipairs(self.vehicleTracks[vehicle]) do
				if entry.track == trackID and (not entered or entry.change > entered) then
					entered = entry.change
				end
			end
		end
	end
	return entered ~= nil and freedAt > entered
end

---Returns the first track, in the order of their IDs, which a vehicle of the given train is counted on, or `nil` if there is none.
---@private
---@param timetableID string The timetable ID of the train.
---@return Track?
function TrainTracker:findCountedTrack(timetableID)
	for i, trackID in ipairs(_MapIndex:getTrackIDs()) do
		local track = _Obj:getTrack(trackID)
		if track and self:isTrainOnTrack(timetableID, track) then
			return track
		end
	end
end

---Returns the tracks the given train takes when its direction is not known, see `:getTracks()`.
---@private
---@param timetableID string The timetable ID of the train.
---@param betweenCircuits boolean? Whether its locomotive is between the track circuits, so that the line starts from the track of the front anyway.
---@return string[]
function TrainTracker:getTracksAround(timetableID, betweenCircuits)
	local data = self.heads[timetableID]
	local start = data and _Obj:getTrack(data.track)
	-- The front, if the line starts from it.
	local front = nil
	if start and (betweenCircuits or self:isTrainOnTrack(timetableID, start)) then
		front = data
	else
		-- Not moved since its timetable has been issued, or the front is not known for another reason.
		start = self:findCountedTrack(timetableID)
		if not start then
			return {}
		end
	end
	local tracks = {start.id}
	local visited = {[start.id] = true}
	local i = 1
	while tracks[i] do
		local trackID = tracks[i]
		local neighbors = _MapIndex:getTrackNeighbors(trackID)
		local atFront = front ~= nil and trackID == front.track
		local from = front and front.from
		if atFront and from then
			neighbors = {from}
		end
		for j, neighborID in ipairs(neighbors) do
			local neighbor = _Obj:getTrack(neighborID)
			if not visited[neighborID] and neighbor then
				local isPart
				if atFront and not from then
					-- The train may be on either side of its front, so what stands there is not known to be its part,
					-- unless it is in its consist.
					isPart = self:isTrainOnTrack(timetableID, neighbor)
						or self:hasConsistVehicle(timetableID, neighbor) and self:isPartOfTrain(timetableID, neighbor)
				else
					isPart = self:isPartOfTrain(timetableID, neighbor)
				end
				if isPart then
					visited[neighborID] = true
					table.insert(tracks, neighborID)
				end
			end
		end
		i = i + 1
	end
	return tracks
end

---Returns whether the given track, next to a track of the given train, takes a part of that train: a vehicle of the train is counted on it,
---or it is occupied and no vehicle of another train with a driver is counted on it.
---@private
---@param timetableID string The timetable ID of the train.
---@param track Track The track.
---@return boolean
function TrainTracker:isPartOfTrain(timetableID, track)
	local consist = self:getConsistSet(timetableID)
	if consist then
		-- The consist is known: the track takes a part of the train if a vehicle of it is counted there.
		return self:hasAnyVehicle(track, consist)
	end
	local names = track:getTimetables()
	if #names == 0 then
		return track.occupied
	end
	for i, name in ipairs(names) do
		if name == timetableID then
			return true
		end
	end
	return false
end

---Returns the track of the rear of the given train, i.e. the last of its tracks (see `:getTracks()`), or `nil` if it is on no track.
---@param timetableID string The timetable ID of the train.
---@return string?
function TrainTracker:getRear(timetableID)
	local tracks = self:getTracks(timetableID)
	return tracks[#tracks]
end

---Returns whether the given train takes any track of the given schematic.
---@param timetableID string The timetable ID of the train.
---@param schematic Schematic The schematic.
---@return boolean
function TrainTracker:isOnSchematic(timetableID, schematic)
	for i, trackID in ipairs(self:getTracks(timetableID)) do
		if schematic.index:getTrack(trackID) then
			return true
		end
	end
	return false
end

---Returns whether the given train takes the given track (see `:getTracks()`).
---@param timetableID string The timetable ID of the train.
---@param track Track The track.
---@return boolean
function TrainTracker:isOnTrack(timetableID, track)
	for i, trackID in ipairs(self:getTracks(timetableID)) do
		if trackID == track.id then
			return true
		end
	end
	return false
end

---Returns the timetable IDs of the trains known for sure to have vehicles on the given track, in alphabetical order: the trains with
---a driver on it, and the trains of the other vehicles on it by their couplers, if the simulator tells them (see `API:canReadConsists()`).
---Unlike `:getTrainsOnTrack()`, no train is guessed by the tracks around.
---@param track Track The track.
---@return string[]
function TrainTracker:getKnownTrainsOnTrack(track)
	local found = {}
	for i, name in ipairs(track:getTimetables()) do
		found[name] = true
	end
	if _API:canReadConsists() then
		for i, vehicle in ipairs(track:getVehicles()) do
			local name = self:getTrainOfVehicle(vehicle)
			if name then
				found[name] = true
			end
		end
	end
	return _Utils.tableGetSortedKeys(found)
end

---Returns the timetable IDs of the trains which take the given track (see `:getTracks()`), in alphabetical order.
---These are the trains with a driver on the track, or if there is none, the trains whose line of tracks reaches it.
---Returns an empty list if no train is found, e.g. for wagons standing alone.
---@param track Track The track.
---@return string[]
function TrainTracker:getTrainsOnTrack(track)
	local names = track:getTimetables()
	if #names > 0 or not track.occupied then
		return names
	end
	if _API:canReadConsists() then
		-- The couplers tell the train of each vehicle.
		local found = {}
		for i, vehicle in ipairs(track:getVehicles()) do
			local name = self:getTrainOfVehicle(vehicle)
			if name then
				found[name] = true
			end
		end
		return _Utils.tableGetSortedKeys(found)
	end
	-- The trains with a driver on the occupied tracks connected to this one, which may reach it.
	local found = {}
	local visited = {[track.id] = true}
	local queue = {track.id}
	local i = 1
	while queue[i] do
		for j, neighborID in ipairs(_MapIndex:getTrackNeighbors(queue[i])) do
			local neighbor = _Obj:getTrack(neighborID)
			if not visited[neighborID] and neighbor and neighbor.occupied then
				visited[neighborID] = true
				local neighborNames = neighbor:getTimetables()
				for k, name in ipairs(neighborNames) do
					if not found[name] and self:isOnTrack(name, track) then
						found[name] = true
					end
				end
				if #neighborNames == 0 then
					table.insert(queue, neighborID)
				end
			end
		end
		i = i + 1
	end
	return _Utils.tableGetSortedKeys(found)
end

---Returns where the front of the given train is, or `nil` if it is not known.
---The `tile` and `dir` fields are present only if the direction of the train is known.
---@param timetableID string The timetable ID of the train.
---@return TrainHead?
function TrainTracker:getHead(timetableID)
	if not (self.heads[timetableID] and self.heads[timetableID].from) then
		self:inferDirection(timetableID)
	end
	local data = self.heads[timetableID]
	if not data then
		return nil
	end
	return self:toHead(data)
end

---Returns the front of a train as given, with the tile and the direction it has entered its track with, if the track behind it is known.
---@private
---@param data TrainHeadData The front.
---@return TrainHead
function TrainTracker:toHead(data)
	-- The boundary is looked up each time, as the schematics and their tiles are recreated when they are reloaded.
	local boundary = data.from and self:findBoundary(data.from, data.track)
	return {track = data.track, from = data.from, tile = boundary and boundary.tile, dir = boundary and boundary.dir}
end

---Returns where the front of the given train would be if it went the other way, see `:reverseHead()`, without turning it around,
---e.g. to plan the run-around of a locomotive which pushes the train, at its rear end (see `RunAround:plan()`). Returns `nil` if the front
---or its direction is not known.
---@param timetableID string The timetable ID of the train.
---@return TrainHead?
function TrainTracker:getReversedHead(timetableID)
	local reversed = self:findReversedHead(timetableID)
	return reversed and reversed.from and self:toHead(reversed) or nil
end

---Sets where the front of the given train is, when it is known otherwise than from its vehicles entering tracks.
---E.g. after a run-around, the locomotive has come back to its cars from the other end, so it has been seen going that way,
---while the train will leave the other way.
---The vehicles of the train on the given track are treated as if they have entered it now, so the next track they enter is entered from it.
---@param timetableID string The timetable ID of the train.
---@param track Track The track the front of the train is on.
---@param from string? The track behind the front of the train, i.e. at the other end of the given track, as the train is going to move.
function TrainTracker:setHead(timetableID, track, from)
	for i, vehicle in ipairs(track:getVehicles()) do
		if _API:trainGetName(vehicle) == timetableID then
			local entries = self.vehicleTracks[vehicle] or {}
			self.vehicleTracks[vehicle] = entries
			self:addEntry(entries, track.id)
		end
	end
	self.heads[timetableID] = {track = track.id, from = from}
	_Log.write(string.format("[TRAIN TRACKER] %s: front set on %s, from %s", timetableID, track.id, from or "unknown"), Severity.INFO)
end

---Returns the number of the last change so far: of the vehicles which have entered a track and the tracks which have been freed.
---It grows with each change, so it tells what has happened since, see `:hasFrontEnteredSince()`.
---@return integer
function TrainTracker:getChange()
	return self.changes
end

---Returns whether the front of the given train has entered the given track after the given change (see `:getChange()`).
---@param timetableID string The timetable ID of the train.
---@param trackID string The track ID.
---@param change integer The number of the change.
---@return boolean
function TrainTracker:hasFrontEnteredSince(timetableID, trackID, change)
	local entered = self.frontEntered[timetableID]
	return entered ~= nil and entered[trackID] ~= nil and entered[trackID] > change
end

---Returns the number of the change (see `:getChange()`) at which the front of the given train has entered the given track last,
---or `nil` if it has not entered it while followed, e.g. as it has been put there: of two trains on one track going the same way,
---the one whose front has entered it first is in front.
---@param timetableID string The timetable ID of the train.
---@param trackID string The track ID.
---@return integer?
function TrainTracker:getFrontEnteredChange(timetableID, trackID)
	local entered = self.frontEntered[timetableID]
	return entered and entered[trackID]
end

---Returns the vehicle with the driver of the given train: on the track of its front, or on the first track it is counted on.
---Returns `nil` if it is on no track. Also used to give the driver commands, e.g. to switch the head lights (see `TrainLights`).
---@param timetableID string The timetable ID of the train.
---@return TDynamicObject*?
function TrainTracker:findDriverVehicle(timetableID)
	local data = self.heads[timetableID]
	local track = data and _Obj:getTrack(data.track)
	if not (track and self:isTrainOnTrack(timetableID, track)) then
		track = self:findCountedTrack(timetableID)
	end
	if track then
		for i, vehicle in ipairs(track:getVehicles()) do
			if _API:trainGetName(vehicle) == timetableID then
				return vehicle
			end
		end
	end
end

---Returns the vehicle with the driver of the given train, who has dropped its timetable name, e.g. after the end of its timetable, and has not got
---another one: the vehicle they have been found in last, or else, if they have left it for the cab at the other end of the train, the only
---vehicle of its consist as last known with a driver without a timetable name. Returns `nil` if there is none.
---@private
---@param timetableID string The timetable ID of the train.
---@return TDynamicObject*?
function TrainTracker:findLastDriver(timetableID)
	local driver = self.lastDrivers[timetableID]
	local name = driver and _API:trainGetName(driver)
	if name then
		return _IsNoTimetableName(name) and driver or nil
	end
	local found = nil
	local consist = self.lastConsists[timetableID]
	if consist then
		for i, entry in ipairs(consist) do
			local other = _API:trainGetName(entry.vehicle)
			if other and _IsNoTimetableName(other) then
				if found then
					return nil
				end
				found = entry.vehicle
			end
		end
	end
	return found
end

---Returns the vehicle with the driver of the given train, whose driver has dropped its timetable name, e.g. after the end of its timetable:
---the one known from before (see `:findLastDriver()`), wherever it has gone since, as the tracks of a train without a name are not followed, or else
---the only vehicle with a driver on its tracks (see `:getTracks()`), or `nil` if there is none or more than one.
---@param timetableID string The timetable ID of the train.
---@return TDynamicObject*?
function TrainTracker:findNamelessDriver(timetableID)
	local last = self:findLastDriver(timetableID)
	if last then
		return last
	end
	local found = nil
	for i, trackID in ipairs(self:getTracks(timetableID)) do
		local track = _Obj:getTrack(trackID)
		if track then
			for j, vehicle in ipairs(track:getVehicles()) do
				if _API:trainGetName(vehicle) and vehicle ~= found then
					if found then
						return nil
					end
					found = vehicle
				end
			end
		end
	end
	return found
end

---Returns the vehicles coupled one after another from the given end of the given vehicle, outwards, while the couplings have the coupler,
---each with the end it is coupled by to the vehicle before it. A vehicle met already ends the line.
---@private
---@param vehicle TDynamicObject* The vehicle to start from.
---@param fromEnd integer The end of that vehicle to go from: `0` the front, `1` the rear.
---@param seen table<TDynamicObject*, true> The vehicles met already.
---@return {vehicle: TDynamicObject*, entered: integer}[], integer? # The vehicles, and what the first coupling joins.
function TrainTracker:followCouplers(vehicle, fromEnd, seen)
	local line = {}
	local firstCouplings = nil
	local current, outEnd = vehicle, fromEnd
	while true do
		local other, otherEnd, couplings = _API:vehicleGetCoupler(current, outEnd)
		if not other or not couplings or couplings % (COUPLER * 2) < COUPLER or seen[other] then
			break
		end
		firstCouplings = firstCouplings or couplings
		seen[other] = true
		table.insert(line, {vehicle = other, entered = otherEnd})
		current, outEnd = other, 1 - otherEnd
	end
	return line, firstCouplings
end

---Returns the vehicles coupled to the given one, outwards from its front end and from its rear end, as the simulator tells the couplers
---(see `API:canReadConsists()`), e.g. to tell where the cars of a train stand from its locomotive, also after its driver has dropped
---the timetable name. Returns `nil` if the simulator does not tell the couplers.
---@param vehicle TDynamicObject* The vehicle.
---@return TDynamicObject*[]?, TDynamicObject*[]?
function TrainTracker:getCoupledVehicles(vehicle)
	if not _API:canReadConsists() then
		return nil, nil
	end
	local seen = {[vehicle] = true}
	local lines = {}
	for i, fromEnd in ipairs({0, 1}) do
		local line = {}
		for j, entry in ipairs((self:followCouplers(vehicle, fromEnd, seen))) do
			line[j] = entry.vehicle
		end
		lines[i] = line
	end
	return lines[1], lines[2]
end

---Returns the vehicles of the given train in their order along it, as the simulator tells their couplers (see `API:canReadConsists()`):
---from the vehicle with the driver of the train through the couplings with the coupler (`COUPLER`) both ways. The consist starts at the front
---of the train in the direction it goes, if that is known (see `:orderByDirection()`), otherwise at the end of the train in front of
---the driver's vehicle (on the side of its front end). Returns `nil` if the simulator does not tell the couplers or the train is on no track.
---A train which has finished its timetable, so that its driver has dropped its name, is still known by its driver (see `:findLastDriver()`):
---its length and its drive are needed to park it.
---The consist is read once in each tick, and again when a vehicle has entered a track or a track has been freed since. When it has changed,
---the client is told it, with the length of the train (see `Communication:setTrainConsist()`).
---@param timetableID string The timetable ID of the train.
---@return TrainConsistVehicle[]?
function TrainTracker:getConsist(timetableID)
	if not _API:canReadConsists() then
		return nil
	end
	local cached = self.consistCache[timetableID]
	if cached and cached.tick == _Ticks and cached.change == self.changes then
		return cached.consist
	end
	-- The consist read before is compared to tell a cab change only if the front of the train has not changed since, e.g. by the train moving.
	local previous = cached and cached.head == self:getHeadKey(timetableID) and cached.consist or nil
	local consist, set = nil, nil
	local driver = self:findDriverVehicle(timetableID)
	if not driver then
		driver = self:findLastDriver(timetableID)
	end
	self.lastDrivers[timetableID] = driver or self.lastDrivers[timetableID]
	if driver then
		local seen = {[driver] = true}
		local ahead, aheadCouplings = self:followCouplers(driver, 0, seen)
		local behind, behindCouplings = self:followCouplers(driver, 1, seen)
		consist = {}
		-- In front of the driver's vehicle: a vehicle coupled by its front end faces the driver with it, so its rear faces the start.
		for i = #ahead, 1, -1 do
			table.insert(consist, {vehicle = ahead[i].vehicle, reversed = ahead[i].entered == 0})
		end
		table.insert(consist, {vehicle = driver, reversed = false})
		-- Behind it: a vehicle coupled by its rear end faces the start with it.
		for i, entry in ipairs(behind) do
			table.insert(consist, {vehicle = entry.vehicle, reversed = entry.entered == 1})
		end
		set = {}
		for i, entry in ipairs(consist) do
			set[entry.vehicle] = true
		end
		local coupled = ahead[1] or behind[1]
		self:noteDriverCouplings(timetableID, coupled and coupled.vehicle, aheadCouplings or behindCouplings)
	end
	self.consistCache[timetableID] = {consist = consist, set = set, tick = _Ticks, change = self.changes}
	if consist then
		-- With the vehicles of the consist known, the tracks of the train are found by them, so the order comes after.
		consist = self:orderByDirection(timetableID, consist, assert(driver))
		self.consistCache[timetableID].consist = consist
		self.lastConsists[timetableID] = consist
		if self:hasTurnedAround(timetableID, previous, consist) then
			-- The driver has changed the cab: the train goes the other way now.
			_Log.write(string.format("[TRAIN TRACKER] %s: the driver has changed the cab, the train goes the other way", timetableID), Severity.INFO)
			self:reverseHead(timetableID)
		end
		_Com:setTrainConsist(timetableID, consist, self:getLength(timetableID))
	end
	self.consistCache[timetableID].head = self:getHeadKey(timetableID)
	return consist
end

---Notes what the coupling of the vehicle with the driver of the given train joins, see `:getDriverCouplings()`. A vehicle being uncoupled
---loses its couplings one by one: the simulator tells e.g. `3`, then `1` with the air pipe off already, and then none. So while it stays
---coupled to the same vehicle, fewer couplings than before do not count, as it would couple again without the air pipe.
---@private
---@param timetableID string The timetable ID of the train.
---@param coupledTo TDynamicObject*? The vehicle it is coupled to, or `nil` if it is uncoupled.
---@param couplings integer? What the coupling joins, as the bits of the couplings, or `nil` if it is uncoupled.
function TrainTracker:noteDriverCouplings(timetableID, coupledTo, couplings)
	local known = self.driverCouplings[timetableID]
	local uncoupling = known ~= nil and couplings ~= nil and couplings < known and coupledTo == self.driverCoupledTo[timetableID]
	if couplings and not uncoupling then
		self.driverCouplings[timetableID] = couplings
	end
	self.driverCoupledTo[timetableID] = coupledTo
end

---Returns the front of the given train as one text, `track|from`, to tell whether it has changed, or `nil` if it is not known.
---@private
---@param timetableID string The timetable ID of the train.
---@return string?
function TrainTracker:getHeadKey(timetableID)
	local data = self.heads[timetableID]
	return data and string.format("%s|%s", data.track, tostring(data.from))
end

---Returns the given consist of the given train (starting in front of the driver's vehicle) starting at the front of the train in the direction
---it goes: turned around, with each vehicle turned too, if its last vehicle is nearer the front (on a track nearer the front of the train,
---see `:getTracks()`) than its first one. Where it cannot be told, as the direction of the train is not known or both ends of the consist are
---on the same track, the order found last stays, so that the consist does not turn around while the whole train is on one track.
---If the simulator tells the cabs (see `API:canReadCabs()`), the cab the driver sits in tells it instead, as the driver drives from it:
---the train goes the way the front end of the driver's vehicle faces if the driver sits in the front cab, otherwise the other way.
---@private
---@param timetableID string The timetable ID of the train.
---@param consist TrainConsistVehicle[] The consist.
---@param driver TDynamicObject* The vehicle with the driver of the train, which faces the start of the consist with its front end.
---@return TrainConsistVehicle[]
function TrainTracker:orderByDirection(timetableID, consist, driver)
	local data = self.heads[timetableID]
	local occupied = nil
	if _API:canReadCabs() then
		occupied = select(3, _API:vehicleGetCabs(driver))
	end
	if occupied then
		self.consistTurned[timetableID] = occupied == 1
	elseif data and data.from and #consist >= 2 then
		local first, last = consist[1].vehicle, consist[#consist].vehicle
		local firstAt, lastAt = nil, nil
		for i, trackID in ipairs(self:getTracks(timetableID)) do
			local track = _Obj:getTrack(trackID)
			if track and track.vehicles[first] and not firstAt then
				firstAt = i
			end
			if track and track.vehicles[last] and not lastAt then
				lastAt = i
			end
		end
		if firstAt and lastAt and firstAt ~= lastAt then
			self.consistTurned[timetableID] = lastAt < firstAt
		end
	end
	if not self.consistTurned[timetableID] then
		return consist
	end
	local turned = {}
	for i = #consist, 1, -1 do
		table.insert(turned, {vehicle = consist[i].vehicle, reversed = not consist[i].reversed})
	end
	return turned
end

---Returns whether the given train can go the other way than it goes: the vehicle at its rear end has a driver's cab at that end, so that
---the driver can drive from it, e.g. a multiple unit, a train with a control car, or a locomotive at the rear end of its train. The vehicle
---must also have a drive, or be coupled with the control to the rest of the train, as the simulator tells the cabs of a passenger car too:
---its `.mmd` defines them for the views of the passengers (see `API:vehicleGetCabs()`).
---Returns `nil` if it is not known: the simulator does not tell the cabs (see `API:canReadCabs()`), or the consist or the direction of the train
---is not known.
---@param timetableID string The timetable ID of the train.
---@return boolean?
function TrainTracker:canReverse(timetableID)
	if not _API:canReadCabs() then
		return nil
	end
	local head = self:getHead(timetableID)
	local consist = self:getConsist(timetableID)
	if not (consist and head and head.from) then
		return nil
	end
	return TrainTracker.canDriveFrom(consist[#consist], false)
end

---Returns whether the driver can drive the train from the given vehicle at one of its ends: it has a driver's cab at that end, and a drive,
---or it is coupled with the control to the rest of the train, as the simulator tells the cabs of a passenger car too: its `.mmd` defines them
---for the views of the passengers (see `API:vehicleGetCabs()`).
---@param entry TrainConsistVehicle The vehicle, at an end of the consist.
---@param towardsStart boolean Whether its end facing the start of the consist is meant, i.e. the vehicle is the first one.
---@return boolean
function TrainTracker.canDriveFrom(entry, towardsStart)
	if not hasCabTowards(entry, towardsStart) then
		return false
	end
	local _, engineType = _API:vehicleGetData(entry.vehicle)
	if TrainTracker.isDrive(engineType) then
		return true
	end
	-- The end of the vehicle facing the rest of the train.
	local inner = (towardsStart ~= entry.reversed) and 1 or 0
	local _, _, couplings = _API:vehicleGetCoupler(entry.vehicle, inner)
	return couplings ~= nil and math.floor(couplings / CONTROL) % 2 == 1
end

---Returns whether the given train can be driven from its front end, the way it goes: the vehicle at its front end has a driver's cab there,
---and a drive or the control (see `TrainTracker.canDriveFrom()`), e.g. not a train hauled by a locomotive which has pushed it, with the locomotive
---at its rear end. Returns `nil` if it is not known, see `:canReverse()`.
---@param timetableID string The timetable ID of the train.
---@return boolean?
function TrainTracker:canLead(timetableID)
	if not _API:canReadCabs() then
		return nil
	end
	local head = self:getHead(timetableID)
	local consist = self:getConsist(timetableID)
	if not (consist and head and head.from) then
		return nil
	end
	return TrainTracker.canDriveFrom(consist[1], true)
end

---Returns whether the driver of the given train changes the cab within its vehicle when the train goes the other way: the vehicle at the rear
---end of the train is the driver's one, e.g. a locomotive. Otherwise the driver goes to a cab of another vehicle, e.g. at the other end
---of a multiple unit, which takes longer. Returns `false` if the consist is not known.
---@param timetableID string The timetable ID of the train.
---@return boolean
function TrainTracker:changesCabWithinVehicle(timetableID)
	local consist = self:getConsist(timetableID)
	return consist ~= nil and consist[#consist].vehicle == self:findDriverVehicle(timetableID)
end

---Returns how many seconds the driver of the given train takes to change the cab, for the train to go the other way: `CAB_CHANGE_TIME`
---within the vehicle, or `CAB_CHANGE_TIME_OTHER_VEHICLE` to another one (see `:changesCabWithinVehicle()`).
---@param timetableID string The timetable ID of the train.
---@return integer
function TrainTracker:getCabChangeTime(timetableID)
	return self:changesCabWithinVehicle(timetableID) and CAB_CHANGE_TIME or CAB_CHANGE_TIME_OTHER_VEHICLE
end

---Notes that the given train has been placed at the start of its circulation, with its timetable given (see `Circulations:startCirculation()`):
---its crew has prepared it before, so that if it stands the wrong way, its driver changes the cab at once, until it moves (see `:isPrepared()`):
---the cab change ends as soon as the tracker sees the driver in the other cab (see `:getCabChangeLeft()`).
---The simulator places the trainset with the direction of its speed, which the server cannot tell before, as it does not know the geometry of the tracks.
---@param timetableID string The timetable ID of the train.
function TrainTracker:setPrepared(timetableID)
	self.prepared[timetableID] = true
end

---Returns whether the given train has been placed at the start of its circulation (see `:setPrepared()`), and has not moved since
---(see `:hasMoved()`).
---@param timetableID string The timetable ID of the train.
---@return boolean
function TrainTracker:isPrepared(timetableID)
	return self.prepared[timetableID] == true and not self:hasMoved(timetableID)
end

---Notes that the driver of the given train has been told to change the cab (`Change_direction`), for the train to go the other way.
---Returns how many seconds it takes at most, see `:getCabChangeTime()`. Until then, the train is not told to change the cab again (see `:getCabChangeLeft()`).
---@param timetableID string The timetable ID of the train.
---@return integer
function TrainTracker:startCabChange(timetableID)
	local delay = self:getCabChangeTime(timetableID)
	local head = self:getHead(timetableID)
	self.cabChanges[timetableID] = {since = _Ticks, delay = delay, track = head and head.track, from = head and head.from, prepared = self:isPrepared(timetableID)}
	return delay
end

---Returns how many seconds the driver of the given train still takes to change the cab (see `:startCabChange()`), or `nil` if the train
---makes no cab change. When the time is over, the cab change is done: the tracker turns the front of the train around when it sees the driver
---in the cab at the other end (see `:hasTurnedAround()`), and if it has not by then, e.g. as the cab the driver sits in is not told,
---the front is turned around here (see `:reverseHead()`). The cab change of a prepared train (see `:setPrepared()`) ends as soon as the tracker
---has turned its front around: its front is never turned around by the time before the driver is seen in the other cab, as it would be
---turned around again then.
---@param timetableID string The timetable ID of the train.
---@return integer?
function TrainTracker:getCabChangeLeft(timetableID)
	local change = self.cabChanges[timetableID]
	if not change then
		return nil
	end
	local head = self:getHead(timetableID)
	local turned = head ~= nil and (head.track ~= change.track or head.from ~= change.from)
	local left = change.since + change.delay - _Ticks
	if left > 0 and not (change.prepared and turned) then
		return left
	end
	self.cabChanges[timetableID] = nil
	if head and not turned then
		self:reverseHead(timetableID)
	end
	_Log.write(string.format("Train %s has changed its cab, it goes the other way now", timetableID), Severity.INFO)
	return nil
end

---Looks for the direction of the given train, whose front or direction is not known, e.g. a train standing where it has been placed,
---by the cab its driver sits in (see `:orderByDirection()`): the train goes towards the first vehicle of its consist, so its front is on
---the track of that vehicle, and it has come from the track next to it which holds the rest of the train. A train within one track
---(one isolated circuit), also a vehicle alone, e.g. a shunting locomotive, is told its direction by the circuits past the ends of its consist,
---if the simulator tells them (see `:inferDirectionByIsolated()`). Sets the front so found (see `:setHead()`). Nothing is found if the simulator does not tell the cabs.
---The direction is looked for once until a vehicle enters a track or a track is freed.
---@private
---@param timetableID string The timetable ID of the train.
function TrainTracker:inferDirection(timetableID)
	if not _API:canReadCabs() or self.directionLookedFor[timetableID] == self.changes then
		return
	end
	self.directionLookedFor[timetableID] = self.changes
	local consist = self:getConsist(timetableID)
	if not consist or #consist == 0 then
		return
	end
	local set = self.consistCache[timetableID].set or {}
	local leading = consist[1].vehicle
	local frontTrack, count = nil, 0
	for i, trackID in ipairs(_MapIndex:getTrackIDs()) do
		local track = _Obj:getTrack(trackID)
		if track and track.vehicles[leading] then
			frontTrack = frontTrack or track
			count = count + 1
		end
	end
	if not frontTrack then
		return
	elseif #consist == 1 then
		-- A vehicle alone, e.g. a shunting locomotive: on two tracks, which of them its front is on is not known.
		if count == 1 then
			self:inferDirectionByIsolated(timetableID, consist, frontTrack)
		end
		return
	end
	for i, neighborID in ipairs(_MapIndex:getTrackNeighbors(frontTrack.id)) do
		local neighbor = _Obj:getTrack(neighborID)
		if neighbor and self:hasAnyVehicle(neighbor, set) then
			_Log.write(string.format("[TRAIN TRACKER] %s: the direction found by the cab of the driver", timetableID), Severity.INFO)
			self:setHead(timetableID, frontTrack, neighborID)
			return
		end
	end
	self:inferDirectionByIsolated(timetableID, consist, frontTrack)
end

---Finds the direction of the given train again by the cab its driver sits in (see `:inferDirection()`), instead of the one known so far,
---e.g. after its locomotive has been run around it: the locomotive has been seen coming back to its cars, and its driver changes the cab
---right after coupling to them, which may not be seen as a cab change (see `:hasTurnedAround()`), e.g. when both come between two reads
---of the consist. Returns whether the direction has been found; if it has not, e.g. as the simulator does not tell the cabs, the front stays
---as it has been, and the client is not told the direction is not known (see `:inferDirectionByIsolated()`), as the caller knows another one.
---@param timetableID string The timetable ID of the train.
---@return boolean
function TrainTracker:findDirectionByCab(timetableID)
	local before, told = self.heads[timetableID], self.directionUnknownTold[timetableID]
	self.heads[timetableID] = nil
	self.directionLookedFor[timetableID] = nil
	self.consistCache[timetableID] = nil
	self.directionUnknownTold[timetableID] = true
	self:inferDirection(timetableID)
	self.directionUnknownTold[timetableID] = told
	local found = self.heads[timetableID]
	if found and found.from then
		return true
	end
	self.heads[timetableID] = before
	return false
end

---Looks for the direction of the given train, which is within one track, by the isolated circuits past the ends of its consist
---(see `API:vehicleGetNextIsolated()`): the circuit past its rear end is the track it has come from, and the circuit past its front end
---the track it goes to, from which the track it has come from is the next one past the other end of its track. Either is enough.
---A circuit further than the next track, past the tracks between which have no isolated circuit in the scenery, stands for the next track
---towards it (see `:findNeighborTowards()`), if that is found through the switches as they are set now; otherwise the circuit itself is taken.
---A train going to the circuit past its front end, from the end of a track with nothing past it (e.g. a buffer stop), has no track it has come
---from, so its front is not set, but it can go one way only. If neither circuit is a track of the server, the client is told once that
---the direction of the train is not known.
---@private
---@param timetableID string The timetable ID of the train.
---@param consist TrainConsistVehicle[] The consist of the train, from its front (see `:getConsist()`).
---@param track Track The track the train is on.
function TrainTracker:inferDirectionByIsolated(timetableID, consist, track)
	if not _API:canReadIsolated() then
		return
	end
	local first, last = consist[1], consist[#consist]
	-- The ends of the consist: the end of the first vehicle facing the front of the train, and of the last one facing its rear.
	local behind = _Obj:getTrack(_API:vehicleGetNextIsolated(last.vehicle, last.reversed and 0 or 1))
	local from = behind and behind ~= track and (self:findNeighborTowards(track.id, behind.id) or behind.id) or nil
	local ahead = nil
	if not from then
		ahead = _Obj:getTrack(_API:vehicleGetNextIsolated(first.vehicle, first.reversed and 1 or 0))
		local next = ahead and ahead ~= track and self:findNeighborTowards(track.id, ahead.id)
		local entry = next and self:findBoundary(next, track.id)
		if entry then
			-- Through the track, from the end the train goes to, to the next track past its other end.
			local follower = TrackFollower(entry.tile, entry.dir)
			follower:stepUntil(function(tile) return tile.trackID ~= nil and tile.trackID ~= track.id end)
			local tile = follower:getTile()
			from = tile.trackID ~= track.id and tile.trackID or nil
		end
	end
	if from then
		_Log.write(string.format("[TRAIN TRACKER] %s: the direction found by the cab of the driver and the isolated circuits", timetableID), Severity.INFO)
		self:setHead(timetableID, track, from)
	elseif ahead and ahead ~= track then
		if self.towards[timetableID] ~= ahead.id then
			self.towards[timetableID] = ahead.id
			_Log.write(string.format("[TRAIN TRACKER] %s: goes towards %s, from the end of the tracks", timetableID, ahead.id), Severity.INFO)
		end
	elseif not self.directionUnknownTold[timetableID] then
		self.directionUnknownTold[timetableID] = true
		local message = Message("tracker.directionUnknown", {train = timetableID})
		_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
	end
end

---Returns the track next to the given one which leads to the given track further on, through the switches as they are set now, e.g. to
---the isolated circuit past an end of a train, beyond the tracks which have no isolated circuit in the scenery and are not seen. Returns
---the given track itself if it is next to the given one, or `nil` if it is not reached.
---@private
---@param trackID string The track.
---@param targetID string The track further on.
---@return string?
function TrainTracker:findNeighborTowards(trackID, targetID)
	if self:findBoundary(targetID, trackID) then
		return targetID
	end
	for i, neighborID in ipairs(_MapIndex:getTrackNeighbors(trackID)) do
		local boundary = self:findBoundary(trackID, neighborID)
		if boundary then
			local reached = false
			self:followTracks(boundary.tile, boundary.dir, {[trackID] = true}, function(track)
				reached = track.id == targetID
				return not reached
			end)
			if reached then
				return neighborID
			end
		end
	end
	return nil
end

---Turns the front of the given train around, after its driver has changed the cab for the train to go the other way: the front is on the track
---of the rear of the train now, coming from the track next to it which holds the rest of the train. The rear is found going back from the front,
---the way the train has come, while the tracks take a part of it (see `:isPartOfTrain()`), wherever the driver sits now. A train on one track
---has its front on that track, coming from the track it has been going to. If that is not found, the direction is forgotten.
---@param timetableID string The timetable ID of the train.
function TrainTracker:reverseHead(timetableID)
	local reversed = self:findReversedHead(timetableID)
	if reversed then
		self:setHead(timetableID, _Obj:assertGetTrack(reversed.track), reversed.from)
	end
end

---Returns where the front of the given train is when it is turned around, see `:reverseHead()`, or `nil` if its front is not known.
---@private
---@param timetableID string The timetable ID of the train.
---@return TrainHeadData?
function TrainTracker:findReversedHead(timetableID)
	local data = self.heads[timetableID]
	if not data then
		return nil
	end
	local tracks = {data.track}
	local boundary = data.from and self:findBoundary(data.track, data.from)
	if boundary then
		for i, trackID in ipairs(self:followTracks(boundary.tile, boundary.dir, {[data.track] = true}, function(track)
			return self:isPartOfTrain(timetableID, track)
		end)) do
			table.insert(tracks, trackID)
		end
	end
	if #tracks >= 2 then
		return {track = tracks[#tracks], from = tracks[#tracks - 1]}
	end
	-- The track the train has been going to: the next one on from the track of its front.
	local ahead = nil
	local entry = data.from and self:findBoundary(data.from, data.track)
	if entry then
		local follower = TrackFollower(entry.tile, entry.dir)
		follower:stepUntil(function(tile) return tile.trackID ~= nil and tile.trackID ~= data.track end)
		local tile = follower:getTile()
		ahead = tile.trackID ~= data.track and tile.trackID or nil
	end
	return {track = data.track, from = ahead}
end

---Returns whether the given train, whose direction is known, goes the other way now than when its consist has been read before, by the cab
---its driver sits in (see `:orderByDirection()`): its consist starts with the vehicle it has ended with before, and ends with the one it has
---started with. This is so when the driver has changed the cab within the vehicle, or gone to the cab at the other end of the train.
---The consist read before is given only if the front of the train has not changed since (see `:getConsist()`): a train which has moved
---the other way already has its front there.
---@private
---@param timetableID string The timetable ID of the train.
---@param previous TrainConsistVehicle[]? The consist read before.
---@param consist TrainConsistVehicle[] The consist read now.
---@return boolean
function TrainTracker:hasTurnedAround(timetableID, previous, consist)
	local data = self.heads[timetableID]
	if not (_API:canReadCabs() and previous and data and data.from) or #previous < 2 or #consist < 2 then
		return false
	end
	if not (consist[1].vehicle == previous[#previous].vehicle and consist[#consist].vehicle == previous[1].vehicle) then
		return false
	end
	-- The front is turned around only if the track of the front holds the vehicle at the rear now and not the one at the front:
	-- a train which has moved the other way before the cab change is seen has its front at that vehicle already.
	-- The track of the front is looked at alone, as the tracks behind it are found by the driver's vehicle, which may have changed.
	local front = _Obj:getTrack(data.track)
	if front and front.vehicles[consist[1].vehicle] and not front.vehicles[consist[#consist].vehicle] then
		return false
	end
	return true
end

---Returns how many vehicles the consist of the given train has, see `:getConsist()`, or `nil` if it is not known.
---@param timetableID string The timetable ID of the train.
---@return integer?
function TrainTracker:getConsistLength(timetableID)
	local consist = self:getConsist(timetableID)
	return consist and #consist
end

---Returns whether the given kind of drive of a vehicle (see `API:vehicleGetData()`) is a drive at all: not for a car, nor for a vehicle whose
---kind is not known.
---@param engineType string? The kind of drive.
---@return boolean
function TrainTracker.isDrive(engineType)
	return engineType ~= nil and engineType ~= "None"
end

---Returns the vehicles of the consist of the given train as a set, see `:getConsist()`, or `nil` if it is not known.
---@private
---@param timetableID string The timetable ID of the train.
---@return table<TDynamicObject*, true>?
function TrainTracker:getConsistSet(timetableID)
	if not self:getConsist(timetableID) then
		return nil
	end
	return self.consistCache[timetableID].set
end

---Returns whether any of the given vehicles is counted on the given track.
---@private
---@param track Track The track.
---@param vehicles table<TDynamicObject*, true> The vehicles.
---@return boolean
function TrainTracker:hasAnyVehicle(track, vehicles)
	for i, vehicle in ipairs(track:getVehicles()) do
		if vehicles[vehicle] then
			return true
		end
	end
	return false
end

---Returns the timetable ID of the train the given vehicle is a part of: the name of the first vehicle with a driver which has a timetable,
---going through the couplings with the coupler both ways (see `:getConsist()`). Returns `nil` if there is none, e.g. for cars standing alone.
---@private
---@param vehicle TDynamicObject* The vehicle.
---@return string?
function TrainTracker:getTrainOfVehicle(vehicle)
	local seen = {[vehicle] = true}
	local candidates = {vehicle}
	for i, entry in ipairs(self:followCouplers(vehicle, 0, seen)) do
		table.insert(candidates, entry.vehicle)
	end
	for i, entry in ipairs(self:followCouplers(vehicle, 1, seen)) do
		table.insert(candidates, entry.vehicle)
	end
	for i, candidate in ipairs(candidates) do
		local name = _API:trainGetName(candidate)
		if name and not _IsNoTimetableName(name) then
			return name
		end
	end
end

---Returns the length of the given train in meters: the sum of the lengths of the vehicles of its consist (see `:getConsist()`),
---or `nil` if the consist or the length of any of its vehicles is not known.
---@param timetableID string The timetable ID of the train.
---@return number?
function TrainTracker:getLength(timetableID)
	local cached = self.consistCache[timetableID]
	local consist = cached and cached.consist or self:getConsist(timetableID)
	if not consist then
		return nil
	end
	local length = 0
	for i, entry in ipairs(consist) do
		local vehicleLength = _API:vehicleGetData(entry.vehicle)
		if not vehicleLength then
			return nil
		end
		length = length + vehicleLength
	end
	return length
end

---Returns whether the given train takes its power from the overhead line: any vehicle of its consist (see `:getConsist()`) has an electric drive.
---Returns `nil` if its consist is not known.
---@param timetableID string The timetable ID of the train.
---@return boolean?
function TrainTracker:isElectric(timetableID)
	local consist = self:getConsist(timetableID)
	if not consist then
		return nil
	end
	for i, entry in ipairs(consist) do
		local _, engineType = _API:vehicleGetData(entry.vehicle)
		if ELECTRIC_ENGINES[engineType] then
			return true
		end
	end
	return false
end

---Returns what the coupling of the vehicle with the driver of the given train with the rest of its consist has joined when it has been
---seen last (see `:getConsist()`), as the bits of the couplings, e.g. `99`, or `nil` if it has not been seen. The ones left while it is being
---uncoupled do not count (see `:noteDriverCouplings()`). It is remembered after the vehicle has been uncoupled, e.g. for the locomotive
---to couple to the other end of its train in the same way.
---@param timetableID string The timetable ID of the train.
---@return integer?
function TrainTracker:getDriverCouplings(timetableID)
	self:getConsist(timetableID)
	return self.driverCouplings[timetableID]
end

---Returns whether the front of the given train has entered a track since its timetable has been issued (see `:forgetTrain()`), i.e. it has moved.
---@param timetableID string The timetable ID of the train.
---@return boolean
function TrainTracker:hasMoved(timetableID)
	return self.frontEntered[timetableID] ~= nil and next(self.frontEntered[timetableID]) ~= nil
end

---Forgets everything known about the given train. Called when a timetable is (re)issued, as the train may go the other way now, or its
---vehicles go on under another number, e.g. with its return timetable. The client is told that its consist is no longer known, so that
---its vehicles are not shown as two trains (see `Communication:setTrainConsist()`). Only the couplings of its driver are kept, see `:getDriverCouplings()`.
---@param timetableID string The timetable ID of the train.
function TrainTracker:forgetTrain(timetableID)
	_Com:setTrainConsist(timetableID, {}, nil)
	self.heads[timetableID] = nil
	self.consists[timetableID] = nil
	self.frontEntered[timetableID] = nil
	self.consistCache[timetableID] = nil
	self.lastDrivers[timetableID] = nil
	self.lastConsists[timetableID] = nil
	self.consistTurned[timetableID] = nil
	self.directionLookedFor[timetableID] = nil
	self.directionUnknownTold[timetableID] = nil
	self.towards[timetableID] = nil
	-- A cab change still under way would turn the front found anew around, see `:getCabChangeLeft()`.
	self.cabChanges[timetableID] = nil
	self.standing[timetableID] = nil
	self.prepared[timetableID] = nil
end

---Returns whether the given train has stood for the given number of seconds: the vehicle of its driver, on the given track or else where
---the train is known to be (see `:findDriverVehicle()`), or the one without the timetable name, after the end of its timetable
---(see `:findNamelessDriver()`), has stood (see `API:vehicleIsStanding()`) each time it has been asked, the questions
---being no more than `STANDING_ASKED_GAP` seconds apart, so that the driver is told to change the cab or to uncouple the locomotive only once
---the train has stopped, e.g. at the W4 of its station. Returns `true` if the simulator does not tell the speeds (see `API:canReadVelocity()`),
---and `false` if the driver is not found.
---@param timetableID string The timetable ID of the train.
---@param trackID string? The track the driver is on, if known.
---@param seconds number How long the train must have stood.
---@return boolean
function TrainTracker:hasStood(timetableID, trackID, seconds)
	if not _API:canReadVelocity() then
		return true
	end
	local track = trackID and _Obj:getTrack(trackID)
	local driver = nil
	if track then
		for i, vehicle in ipairs(track:getVehicles()) do
			if not driver and _API:trainGetName(vehicle) == timetableID then
				driver = vehicle
			end
		end
	end
	driver = driver or self:findDriverVehicle(timetableID) or self:findNamelessDriver(timetableID)
	local standing = driver ~= nil and _API:vehicleIsStanding(driver)
	if not standing then
		self.standing[timetableID] = nil
		return false
	end
	local entry = self.standing[timetableID]
	if not entry or _Ticks - entry.askedAt > STANDING_ASKED_GAP then
		entry = {since = _Ticks, askedAt = _Ticks}
		self.standing[timetableID] = entry
	end
	entry.askedAt = _Ticks
	return _Ticks - entry.since >= seconds
end

---Returns the track the given train, standing at the end of the tracks (e.g. at a buffer stop), goes towards, while its front is not known
---as it has no track it has come from (see `:inferDirectionByIsolated()`), or `nil`.
---@param timetableID string The timetable ID of the train.
---@return string?
function TrainTracker:getTowards(timetableID)
	local head = self:getHead(timetableID)
	if head and head.from then
		return nil
	end
	return self.towards[timetableID]
end

return TrainTracker
