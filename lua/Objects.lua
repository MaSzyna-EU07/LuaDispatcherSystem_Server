local Class = require("lua.core.class")
local Registry = require("lua.core.Registry")
local Schematic = require("lua.Schematic")
local Blockade = require("lua.Blockade")
local ServerTimetable = require("lua.ServerTimetable")
local Track = require("lua.Track")
local Switch = require("lua.Switch")
local Semaphore = require("lua.Semaphore")
local TrainTracker = require("lua.TrainTracker")
local RunAround = require("lua.RunAround")
local Parking = require("lua.Parking")
local TrainWays = require("lua.TrainWays")
local LineTraffic = require("lua.LineTraffic")
local Circulations = require("lua.Circulations")
local Message = require("lua.core.Message")
local SetRoutes = require("lua.SetRoutes")
local EntrySchedule = require("lua.EntrySchedule")
local TrainLights = require("lua.TrainLights")
local ReturnTimetables = require("lua.ReturnTimetables")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")

---@class Objects : Class
---@overload fun(): Objects
local Objects = Class:derive("Objects")

function Objects:new()
    -- The objects of each kind, see the typed functions below. The IDs of the tracks, the switches and the semaphores are case-insensitive.
    ---@type Registry<Schematic>
    self.schematics = Registry("schematic")
    ---@type Registry<Blockade>
    self.blockades = Registry("blockade")
    ---@type Registry<ServerTimetable>
    self.timetables = Registry("timetable")
    ---@type Registry<Track>
    self.tracks = Registry("track", true)
    ---@type Registry<Switch>
    self.switches = Registry("switch", true)
    ---@type Registry<Semaphore>
    self.semaphores = Registry("semaphore", true)
    ---Knows where the trains are and which way they are going.
    self.trainTracker = TrainTracker()
    ---Which trains are let onto the line tracks, see `LineTraffic:letIn()`.
    self.lineTraffic = LineTraffic()
    ---The run-arounds in progress, keyed by the timetable IDs of their trains.
    ---@type table<string, RunAround>
    self.runArounds = {}
    ---The trains of the circulations parked during their long layovers, or going there or back, keyed by their timetable IDs, see `Parking`.
    ---@type table<string, Parking>
    self.parkings = {}
    ---The front each train has been checked to stand the wrong way at last, as `track|from`, keyed by the timetable ID,
    ---see `:turnTrainsStandingTheWrongWay()`.
    ---@type table<string, string>
    self.wrongWayChecked = {}
    ---The routes the dispatchers have set for their trains, see `SetRoutes`.
    self.setRoutes = SetRoutes()
    ---The trains which come into the scenery through its ends, see `EntrySchedule`.
    self.entrySchedule = EntrySchedule()
    ---The Pc2 signal at the head of the trains on the tracks of the opposite direction, see `TrainLights`.
    self.trainLights = TrainLights()
    ---The return timetables of the trains which turn around at their final stations, see `ReturnTimetables`.
    self.returnTimetables = ReturnTimetables()
    ---The timetables of the project and the circulations of the trains, known ahead, see `Circulations`.
    self.circulations = Circulations()
end

---Adds a schematic to the schematic list. The index is the schematic name, e.g. "Eb".
---Returns the created object.
---@param id string The schematic ID (shortcut).
---@return Schematic
function Objects:addSchematic(id)
    return self.schematics:set(id, Schematic(id))
end

---Adds a blockade to the blockade list. The index is the blockade name, e.g. "Eb-Tp".
---If a blockade with this name already exists (e.g. when reloading the schematic), it is destroyed first,
---so that it stops controlling the semaphores together with the new one.
---A bidirectional blockade keeps the direction of the old one, as the simulator still has it set, and a closed track stays closed.
---Returns the created object.
---@param id string The blockade ID (shortcut).
---@param data table The blockade data.
---@return Blockade
function Objects:addBlockade(id, data)
    local oldBlockade = self.blockades:get(id)
    if oldBlockade then
        oldBlockade:destroy()
    end
    local blockade = Blockade(id, data)
    if oldBlockade then
        -- Also tells the client, which knows the blockade as a new one, with the default direction.
        blockade:setDirection(oldBlockade.direction)
        blockade:setClosed(oldBlockade.closed)
    end
    return self.blockades:set(id, blockade)
end

---Closes or opens the track of the given blockade (see `Blockade:setClosed()`), if it may be (see `Blockade:getClosingProblem()`),
---and tells the client either way. The dispatchers make the plans of all trains again, so that their ways do not lead onto the closed track,
---or lead onto the opened one again: the trains go on their own tracks then, and the blockades are turned back for them.
---@param blockade Blockade The blockade.
---@param closed boolean Whether the track is to be closed.
function Objects:setBlockadeClosed(blockade, closed)
    if blockade.closed == closed then
        return
    end
    local problem = closed and blockade:getClosingProblem()
    if problem then
        local message = Message("blockade.cannotClose", {blockade = blockade.id, problem = problem})
        _Log.write(tostring(message), Severity.ERROR)
        _Com:notify(message, NotificationColor.ORANGE)
        return
    end
    blockade:setClosed(closed)
    if not closed then
        self.lineTraffic:clearAdmissions(blockade)
    end
    for i, name in ipairs(self:getSchematicList()) do
        self:assertGetSchematic(name).dispatcher:forgetTrains()
    end
    local message = Message(closed and "blockade.closed" or "blockade.opened", {blockade = blockade.id})
    _Log.write(tostring(message), Severity.INFO)
    _Com:notify(message, NotificationColor.GREEN)
end

---Admits the given train onto the closed track of the given blockade, e.g. a work train, or takes the admission back
---(see `LineTraffic:setAdmitted()`), and tells the client. A train is admitted only onto a closed track. The dispatchers make the plan
---of the train again, so that its way may lead onto the track.
---@param blockade Blockade The blockade.
---@param timetableID string The timetable ID of the train.
---@param admitted boolean Whether the train is admitted.
function Objects:setBlockadeAdmitted(blockade, timetableID, admitted)
    if admitted and not blockade.closed then
        local message = Message("blockade.notClosedToAdmit", {train = timetableID, blockade = blockade.id})
        _Log.write(tostring(message), Severity.ERROR)
        _Com:notify(message, NotificationColor.ORANGE)
        return
    end
    self.lineTraffic:setAdmitted(blockade, timetableID, admitted)
    for i, name in ipairs(self:getSchematicList()) do
        self:assertGetSchematic(name).dispatcher:removeTrain(timetableID)
    end
    local message = Message(admitted and "blockade.admitted" or "blockade.notAdmitted", {train = timetableID, blockade = blockade.id})
    _Log.write(tostring(message), Severity.INFO)
    _Com:notify(message, NotificationColor.GREEN)
end

---Removes a blockade, so that it no longer controls the semaphores. Does nothing if there is no such blockade.
---@param id string The blockade ID (shortcut).
function Objects:removeBlockade(id)
    local blockade = self.blockades:get(id)
    if blockade then
        blockade:destroy()
        self.blockades:remove(id)
    end
end

---Adds a timetable to the timetable list. The index is the timetable name, e.g. "ROJ55101".
---Returns the created object.
---@param id string The timetable ID (its full name).
---@param data table The timetable data.
---@param startTime string|Time The starting timetable time, e.g. `"10:30"`, see `ServerTimetable:new()`.
---@return ServerTimetable
function Objects:addTimetable(id, data, startTime)
    local timetable = self.timetables:set(id, ServerTimetable(id, data, startTime))
    -- The train may go the other way with its new timetable, so it is checked again, see `:turnTrainsStandingTheWrongWay()`.
    self.trainTracker:forgetTrain(id)
    self.wrongWayChecked[id] = nil
    return timetable
end

---Adds a track to the track list. The index is the track ID, converted to lowercase, e.g. "Eb_It2" -> "eb_it2".
---Returns the created object.
---@param id string The track ID.
---@return Track
function Objects:addTrack(id)
    return self.tracks:set(id, Track(id))
end

---Adds a switch to the switch list. The index is the switch ID, converted to lowercase, e.g. "Eb_25ab" -> "eb_25ab".
---Returns the created object.
---@param id string The switch ID.
---@return Switch
function Objects:addSwitch(id)
    return self.switches:set(id, Switch(id))
end

---Adds a semaphore to the semaphore list. The index is the semaphore ID, converted to lowercase, e.g. "Eb_A" -> "eb_a".
---Returns the created object.
---@param id string The semaphore ID.
---@param data table The semaphore data.
---@return Semaphore
function Objects:addSemaphore(id, data)
    return self.semaphores:set(id, Semaphore(id, data))
end

---Returns a Schematic based on its simulation name (shortcut), or `nil` if it's not found.
---@param name string? Schematic shortcut.
---@return Schematic?
function Objects:getSchematic(name)
	return self.schematics:get(name)
end

---Returns a Schematic based on its simulation name (shortcut), or throws an error if it's not found.
---@param name string Schematic shortcut.
---@return Schematic
function Objects:assertGetSchematic(name)
	return self.schematics:assertGet(name)
end

---Returns a Blockade based on its simulation name, or `nil` if it's not found.
---@param name string? Blockade ID.
---@return Blockade?
function Objects:getBlockade(name)
	return self.blockades:get(name)
end

---Returns a Blockade based on its simulation name, or throws an error if it's not found.
---@param name string Blockade ID.
---@return Blockade
function Objects:assertGetBlockade(name)
	return self.blockades:assertGet(name)
end

---Returns a Timetable based on its name (number), or `nil` if it's not found.
---@param name string? Timetable shortcut.
---@return ServerTimetable?
function Objects:getTimetable(name)
	return self.timetables:get(name)
end

---Returns a Timetable based on its name (number), or throws an error if it's not found.
---@param name string Timetable shortcut.
---@return ServerTimetable
function Objects:assertGetTimetable(name)
	return self.timetables:assertGet(name)
end

---Returns a Track based on its simulation name, or `nil` if it is not found.
---@param name string? For example: `"Eb_It2"`. Case-insensitive.
---@return Track?
function Objects:getTrack(name)
	return self.tracks:get(name)
end

---Returns a Track based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_It2"`. Case-insensitive.
---@return Track
function Objects:assertGetTrack(name)
	return self.tracks:assertGet(name)
end

---Returns a Switch based on its simulation name, or `nil` if it is not found.
---@param name string? For example: `"Eb_39"`. Case-insensitive.
---@return Switch?
function Objects:getSwitch(name)
	return self.switches:get(name)
end

---Returns a Switch based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_39"`. Case-insensitive.
---@return Switch
function Objects:assertGetSwitch(name)
	return self.switches:assertGet(name)
end

---Returns a Semaphore based on its simulation name, or `nil` if it is not found.
---@param name string? For example: `"Eb_A"`. Case-insensitive.
---@return Semaphore?
function Objects:getSemaphore(name)
	return self.semaphores:get(name)
end

---Returns a Semaphore based on its simulation name, or throws an error if it is not found.
---@param name string For example: `"Eb_A"`. Case-insensitive.
---@return Semaphore
function Objects:assertGetSemaphore(name)
	return self.semaphores:assertGet(name)
end

---Returns a list of schematic IDs, sorted alphabetically.
---@return string[]
function Objects:getSchematicList()
	return self.schematics:getList()
end

---Returns a list of blockade IDs, sorted alphabetically.
---@return string[]
function Objects:getBlockadeList()
	return self.blockades:getList()
end

---Returns a list of timetable IDs, sorted alphabetically.
---@return string[]
function Objects:getTimetableList()
	return self.timetables:getList()
end

---Returns a list of track IDs, sorted alphabetically.
---@return string[]
function Objects:getTrackList()
	return self.tracks:getList()
end

---Returns a list of switch IDs, sorted alphabetically.
---@return string[]
function Objects:getSwitchList()
	return self.switches:getList()
end

---Returns a list of semaphore IDs, sorted alphabetically.
---@return string[]
function Objects:getSemaphoreList()
	return self.semaphores:getList()
end

---Returns the run-around in progress of the train with the given timetable, if any.
---@param timetableID string The timetable ID of the train.
---@return RunAround?
function Objects:getRunAround(timetableID)
	return self.runArounds[timetableID]
end

---Starts running the locomotive of the train standing on the given track around its train. Problems are reported to the client.
---@param track Track The track the train is standing on.
---@param givenStanding boolean? Whether the train has been given the timetable with the run-around while it has been standing there, e.g. the next
---one of its circulation: its driver has stopped before the station had the mark of the run-around, so the locomotive is uncoupled by a command,
---as at a station which is not in the timetable (see `RunAround`).
function Objects:startRunAround(track, givenStanding)
	local timetableID = track:getTimetable()
	local timetableIDs = track:getTimetables()
	local problem = nil
	if not timetableID or _IsNoTimetableName(timetableID) then
		problem = Message("runAround.noTrain")
	elseif #timetableIDs > 1 then
		-- The run-around would be done for the first of them, which may not be the one meant.
		problem = Message("runAround.manyTrains", {count = #timetableIDs, trains = table.concat(timetableIDs, ", ")})
	elseif self.runArounds[timetableID] then
		problem = Message("runAround.inProgress")
	end
	-- The track may be on more than one schematic: the run-around is planned where the locomotive can be shunted to and from it.
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not problem and not schematic then
		problem = Message("runAround.noShuntTarget")
	end
	-- See `RunAround` for why the timetable must say so. At a station which is not in its timetable, e.g. where the train waits
	-- as it cannot go on, the driver has no W4 of its own station there: the locomotive is uncoupled by a command instead.
	local timetable = self:getTimetable(timetableID)
	local station = _MapIndex:getStationForTrack(track.id)
	local offTimetable = timetable ~= nil and station ~= nil and not timetable:hasStation(station)
	if not problem and not offTimetable and not (timetable and timetable:hasRunAroundAt(timetable.currentStation)) then
		problem = Message("runAround.notInTimetable")
	elseif not problem and not offTimetable and timetable and not timetable:hasStopAt(timetable.currentStation) then
		-- Without a stop, the route out of the station would be set right after the run-around, without waiting for the departure time.
		problem = Message("runAround.noStop")
	end
	if problem then
		_Com:notify(Message("runAround.notStartedOn", {track = track.id, problem = problem}), NotificationColor.RED)
		return
	end
	assert(timetableID)
	assert(schematic)
	local runAround = RunAround(schematic, track.id, timetableID, offTimetable or givenStanding == true)
	local planned, reason = runAround:plan()
	if not planned then
		_Com:notify(Message("runAround.notStarted", {train = timetableID, track = track.id, problem = reason}), NotificationColor.RED)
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
			_Com:notify(Message("runAround.stopped", {train = timetableID, track = track.id}), NotificationColor.ORANGE)
		end
	end
end

---Tells the dispatchers that the route from the given semaphore has been cut, as another train has entered a track of it,
---see `DispatcherTrain:onRouteCut()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The track entered.
function Objects:onRouteCut(semaphoreID, trackID)
	for i, name in ipairs(self:getSchematicList()) do
		self:assertGetSchematic(name).dispatcher:onRouteCut(semaphoreID, trackID)
	end
end

---Tells the dispatchers that a train has passed the given semaphore along the route from it, entering its first track,
---see `DispatcherTrain:onSemaphorePassed()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The first track of the route.
function Objects:onSemaphorePassed(semaphoreID, trackID)
	for i, name in ipairs(self:getSchematicList()) do
		self:assertGetSchematic(name).dispatcher:onSemaphorePassed(semaphoreID, trackID)
	end
	self.trainLights:onSemaphorePassed(semaphoreID, trackID, self:isEntranceSemaphore(semaphoreID))
end

---Returns whether the given semaphore is the entrance semaphore of a station, the first one a train coming from an exit meets
---(see `SchematicIndex.exitsToEntranceSemaphores`).
---@param semaphoreID string The ID of the semaphore.
---@return boolean
function Objects:isEntranceSemaphore(semaphoreID)
	for i, name in ipairs(self:getSchematicList()) do
		local index = self:assertGetSchematic(name).index
		for exitID, entranceID in pairs(index and index.exitsToEntranceSemaphores or {}) do
			if entranceID == semaphoreID then
				return true
			end
		end
	end
	return false
end

---Tells the dispatchers that the substitute signal (Sz) of the given semaphore has gone out, see `DispatcherTrain:onSubstituteSignalGone()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackIDs string[] The tracks of the route which it has led to, now unreserved.
function Objects:onSubstituteSignalGone(semaphoreID, trackIDs)
	for i, name in ipairs(self:getSchematicList()) do
		self:assertGetSchematic(name).dispatcher:onSubstituteSignalGone(semaphoreID, trackIDs)
	end
end

---Has the driver of each train which stands the wrong way change the cab, so that it goes the way of its timetable: a train which has not moved
---since its timetable has been issued (see `TrainTracker:hasMoved()`), whose direction is known, which no dispatcher leads (e.g. one standing
---on a line, going away from the station it should go to), and whose way leads on only the other way (see `TrainWays.leadsOnFrom()`).
---A dispatcher leads a train standing on its schematic itself, see `DispatcherTrain:changeCabIfNeeded()`. The driver gets `Change_direction`
---if a driver's cab leads the train the other way (see `TrainTracker:canReverse()`), and the train tracker turns the front of the train around
---when it sees the driver in the other cab, or once the driver has had the time (see `TrainTracker:getCabChangeLeft()`, also for the cab
---changes of the dispatchers, which end here too). Otherwise the client is told. Each train is checked once for each place of its front, and
---not while its driver changes the cab. Done only if the simulator tells the cabs (see `API:canReadCabs()`). Called every second.
function Objects:turnTrainsStandingTheWrongWay()
    if not _API:canReadCabs() then
        return
    end
    for i, id in ipairs(self:getTimetableList()) do
        local timetable = self:assertGetTimetable(id)
        -- Read each second, so that the cab change of a train no dispatcher looks at turns its front around soon, see `TrainTracker:hasTurnedAround()`.
        self.trainTracker:getConsist(id)
        local changing = self.trainTracker:getCabChangeLeft(id) ~= nil
        local head = self.trainTracker:getHead(id)
        local key = head and head.tile and head.dir and string.format("%s|%s", head.track, tostring(head.from))
        if key and not changing and self.wrongWayChecked[id] ~= key and not timetable:isFinished() and not self.runArounds[id]
            and not self.trainTracker:hasMoved(id) and not self:isDispatched(id) then
            self.wrongWayChecked[id] = key
            self:turnIfStandingTheWrongWay(timetable, assert(head))
        end
    end
end

---Returns whether a dispatcher leads the given train, see `Dispatcher.trains`.
---@private
---@param timetableID string The timetable ID of the train.
---@return boolean
function Objects:isDispatched(timetableID)
    for i, name in ipairs(self:getSchematicList()) do
        if self:assertGetSchematic(name).dispatcher.trains[timetableID] then
            return true
        end
    end
    return false
end

---Has the driver of the given train change the cab if its way leads on only the other way than it goes, see `:turnTrainsStandingTheWrongWay()`.
---@private
---@param timetable Timetable The timetable of the train.
---@param head TrainHead The front of the train, with its direction.
function Objects:turnIfStandingTheWrongWay(timetable, head)
    local tile, dir = assert(head.tile), assert(head.dir)
    if TrainWays.leadsOnFrom(timetable, {tile = tile, dir = dir}) or not TrainWays.leadsOnFrom(timetable, {tile = tile, dir = _Dir.invertDir(dir)}) then
        return
    end
    if self.trainTracker:canReverse(timetable.id) ~= true then
        local message = Message("train.wrongWayNoCab", {train = timetable.id})
        _Log.write(tostring(message), Severity.ERROR)
        _Com:notify(message, NotificationColor.ORANGE)
        return
    end
    local sent, problem = self:assertGetTrack(head.track):sendCommand("Change_direction", 0, 0, timetable.id)
    if sent then
        self.trainTracker:startCabChange(timetable.id)
    end
    local message = sent and Message("train.wrongWayCabChange", {train = timetable.id})
        or Message("train.wrongWayCannotTell", {train = timetable.id, problem = problem})
    _Log.write(tostring(message), sent and Severity.INFO or Severity.ERROR)
    _Com:notify(message, sent and NotificationColor.GREEN or NotificationColor.ORANGE)
end

---Issues the return timetables of the trains which have finished their timetables, see `ReturnTimetables:update()`, and starts the circulations,
---see `Circulations:update()`. Called every second.
function Objects:updateReturnTimetables()
    self.circulations:update()
    self.returnTimetables:update()
end

---Makes the changes of the head lights of the trains whose delay has passed, see `TrainLights:update()`. Called every second.
function Objects:updateTrainLights()
    self.trainLights:update()
end

---Puts the trains coming into the scenery on the tracks and gives them their timetables, see `EntrySchedule:update()`. Called every second.
function Objects:updateEntries()
    self.entrySchedule:update()
end

---Ends the admissions of the trains which have left the closed tracks, see `LineTraffic:update()`. Called every second.
function Objects:updateLineTraffic()
    self.lineTraffic:update()
end

---Returns the parking of the train with the given timetable, if it is parked, or going there or back, see `Parking`.
---@param timetableID string The timetable ID of the train.
---@return Parking?
function Objects:getParking(timetableID)
	return self.parkings[timetableID]
end

---Returns whether the given parking track is taken by a parking in progress, see `Parking.canTake()`.
---@param trackID string The track.
---@return boolean
function Objects:isParkingTaken(trackID)
	for timetableID, parking in pairs(self.parkings) do
		if parking:getParkingTrack() == trackID then
			return true
		end
	end
	return false
end

---Starts parking the train standing on the given track with the given plan, see `Parking.plan()`.
---@param track Track The track the train stands on.
---@param timetableID string The timetable ID of the train: of its next timetable, given to it on the parking track.
---@param plan ParkingPlan The plan.
---@param backAt Time When the train goes back.
---@param timetable ParkingTimetable The next timetable of the train.
function Objects:startParking(track, timetableID, plan, backAt, timetable)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not schematic then
		return
	end
	local parking = Parking(schematic, track.id, timetableID, plan, backAt, timetable)
	self.parkings[timetableID] = parking
	parking:start()
end

---Takes the given train, which stands on the given parking track, for parked there: it goes to the given track of the platform before
---its departure from there, see `Parking:startParked()`. Returns whether it has been taken.
---@param parkingTrack Track The parking track the train stands on.
---@param timetableID string The timetable ID of the train.
---@param platformTrack string The track the train departs from.
---@param departure Time When the train departs.
---@return boolean
function Objects:startParked(parkingTrack, timetableID, platformTrack, departure)
	local schematic = _MapIndex:getShuntingSchematicForTrack(parkingTrack.id)
	if not schematic then
		return false
	end
	local parking = Parking(schematic, platformTrack, timetableID, {parkingTrack = parkingTrack.id, start = "", changeDirection = false})
	self.parkings[timetableID] = parking
	parking:startParked(departure)
	return true
end

---Advances the parkings in progress and forgets the finished ones: a train back at the platform which cannot be driven from its front end
---gets its locomotive run around it. Its timetable, given on the parking track with the mark of the run-around (see `ReturnTimetables:issue()`),
---has made its driver uncouple the locomotive at the W4 of the station. Called every second.
function Objects:updateParkings()
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.parkings)) do
		local parking = self.parkings[timetableID]
		parking:update()
		if parking:isDone() then
			self.parkings[timetableID] = nil
			-- The plan of the train was made before: it is made again for the train standing back at the platform.
			parking.schematic.dispatcher:removeTrain(timetableID)
			if parking.runAroundNeeded then
				self:startRunAround(self:assertGetTrack(parking.trackID), false)
			end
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