local Registry = require("lua.core.Registry")
local TrackHold = require("lua.core.TrackHold")
local ObjectsBase = require("lua.core.ObjectsBase")
local Schematic = require("lua.Schematic")
local Blockade = require("lua.Devices.Blockade")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
local Track = require("lua.Devices.Track")
local Switch = require("lua.Devices.Switch")
local Semaphore = require("lua.Devices.Semaphore")
local TrainTracker = require("lua.TrainTracker")
local RunAround = require("lua.Shunting.RunAround")
local Parking = require("lua.Shunting.Parking")
local ShuntingJob = require("lua.Shunting.ShuntingJob")
local ShuntingTask = require("lua.Shunting.ShuntingTask")
local LocoChange = require("lua.Shunting.LocoChange")
local TrainShunting = require("lua.Shunting.TrainShunting")
local LineTraffic = require("lua.Dispatcher.LineTraffic")
local Circulations = require("lua.Traffic.Circulations")
local Message = require("lua.core.Message")
local SetRoutes = require("lua.Dispatcher.SetRoutes")
local EntrySchedule = require("lua.Traffic.EntrySchedule")
local TrainLights = require("lua.Dispatcher.TrainLights")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
local PlatformBoards = require("lua.Traffic.PlatformBoards")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Severity = require("lua.core.Utils.LogSeverity")
local WrongWayTrains = require("lua.Dispatcher.WrongWayTrains")
local TrackHolds = require("lua.Dispatcher.TrackHolds")
local SubstituteWays = require("lua.Dispatcher.SubstituteWays")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")

---@class Objects : ObjectsBase
---@overload fun(): Objects
local Objects = ObjectsBase:derive("Objects")

function Objects:new()
	-- The devices, see `ObjectsBase`, and the objects of the other kinds, see the typed functions below.
	ObjectsBase.new(self)
	---@type Registry<Schematic>
	self.schematics = Registry("schematic")
	---@type Registry<ServerTimetable>
	self.timetables = Registry("timetable")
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
	---The shunting in progress, keyed by the names of the locomotives in the scenery, see `ShuntingTask`.
	---@type table<string, ShuntingTask>
	self.shuntingTasks = {}
	---The locomotives of circulations of their own between their trains, keyed by their names in the scenery, see `LocoChange`.
	---@type table<string, LocoChange>
	self.locoChanges = {}
	---The shunting of the trains with their own locomotives at their stops, keyed by their timetable IDs, see `TrainShunting`, and the station
	---of each train whose shunting has been done or skipped last.
	---@type table<string, TrainShunting>
	self.trainShuntings = {}
	---@type table<string, {timetable: Timetable, index: integer}>
	self.trainShuntingsDone = {}
	---The trains which stand the wrong way, turned around, see `WrongWayTrains`.
	self.wrongWayTrains = WrongWayTrains()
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
	---The tracks the dispatcher holds without a route, see `TrackHolds`.
	self.trackHolds = TrackHolds()
	---The ways past the semaphores showing the substitute signal, which hold their tracks instead of reserving them, see `SubstituteWays`.
	self.substituteWays = SubstituteWays()
	---The platform boards of the station tracks, see `PlatformBoards`.
	self.platformBoards = PlatformBoards()
end

---Registers the devices drawn on the given schematic (see `SchematicIndex`): its tracks and switches, if they are not registered yet,
---and its semaphores, whose data is set again if they are, as it may have changed in the editor.
---@param index SchematicIndex The index of the schematic.
function Objects:registerSchematic(index)
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(index.tracks)) do
		if not self:getTrack(trackID) then
			self:addTrack(trackID)
		end
	end
	for i, switchID in ipairs(_Utils.tableGetSortedKeys(index.switches)) do
		if not self:getSwitch(switchID) then
			self:addSwitch(switchID)
		end
	end
	for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(index.semaphores)) do
		local tile = index.semaphores[semaphoreID]
		local data = {
			shape = tile.semaphoreShape,
			type = tile.semaphoreType,
			next = tile.semaphoreNext,
			fourPhase = tile.semaphoreFourPhase,
			shortSpeed = tile.semaphoreShortSpeed,
			repeaters = tile.semaphoreRepeaters,
		}
		local semaphore = self:getSemaphore(semaphoreID)
		if semaphore then
			semaphore:setData(data)
		else
			self:addSemaphore(semaphoreID, data)
		end
	end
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
---The blockade keeps the direction of the old one, as the simulator still has it set, and a closed blockade stays closed.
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
		self.lineTraffic:onBlockadeGenerated(blockade)
	end
	return self.blockades:set(id, blockade)
end

---Closes or opens the track of the given blockade (see `LineTraffic:setClosed()`), if it may be (see `Blockade:getClosingProblem()`),
---and tells the client either way. The dispatchers make the plans of all trains again, so that their ways do not lead onto the closed track,
---or lead onto the opened one again: the trains go on their own tracks then, and the blockades are turned back for them.
---@param blockade Blockade The blockade.
---@param closed boolean Whether the track is to be closed.
function Objects:setBlockadeClosed(blockade, closed)
	if self.lineTraffic:isClosed(blockade) == closed then
		return
	end
	local problem = closed and blockade:getClosingProblem()
	if problem then
		local message = Message("blockade.cannotClose", {blockade = blockade.id, problem = problem})
		_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
		return
	end
	self.lineTraffic:setClosed(blockade, closed)
	for i, dispatcher in ipairs(self:getDispatchers()) do
		dispatcher:forgetTrains()
	end
	local message = Message(closed and "blockade.closed" or "blockade.opened", {blockade = blockade.id})
	_Com:notify(message, NotificationColor.GREEN)
end

---Admits the given train onto the closed track of the given blockade, e.g. a work train, or takes the admission back
---(see `LineTraffic:setAdmitted()`), and tells the client. A train is admitted only onto a closed track. The dispatchers make the plan
---of the train again, so that its way may lead onto the track.
---@param blockade Blockade The blockade.
---@param timetableID string The timetable ID of the train.
---@param admitted boolean Whether the train is admitted.
function Objects:setBlockadeAdmitted(blockade, timetableID, admitted)
	if admitted and not self.lineTraffic:isClosed(blockade) then
		local message = Message("blockade.notClosedToAdmit", {train = timetableID, blockade = blockade.id})
		_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
		return
	end
	self.lineTraffic:setAdmitted(blockade, timetableID, admitted)
	for i, dispatcher in ipairs(self:getDispatchers()) do
		dispatcher:removeTrain(timetableID)
	end
	local message = Message(admitted and "blockade.admitted" or "blockade.notAdmitted", {train = timetableID, blockade = blockade.id})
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
	-- Before the train is forgotten: finding its way reads its consist (see `MapPathfinder:setTrain()`), which may not be known under
	-- its new number yet, as its driver gets the timetable only after this, and the tracker would keep that until the next tick.
	timetable:markReversals()
	-- The train may go the other way with its new timetable, so it is checked again, see `WrongWayTrains:update()`.
	self.trainTracker:forgetTrain(id)
	self.wrongWayTrains:forget(id)
	return timetable
end

---Returns whether a dispatcher leads the given train, see `Dispatcher.trains`.
---@param timetableID string The timetable ID of the train.
---@return boolean
function Objects:isDispatched(timetableID)
	for i, dispatcher in ipairs(self:getDispatchers()) do
		if dispatcher.trains[timetableID] then
			return true
		end
	end
	return false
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

---Returns a list of schematic IDs, sorted alphabetically.
---@return string[]
function Objects:getSchematicList()
	return self.schematics:getList()
end

---Returns the schematics, in the order of their IDs (see `:getSchematicList()`).
---@return Schematic[]
function Objects:getSchematics()
	local schematics = {}
	for i, name in ipairs(self:getSchematicList()) do
		table.insert(schematics, self:assertGetSchematic(name))
	end
	return schematics
end

---Returns the dispatchers of the schematics, in the order of the schematic IDs (see `:getSchematicList()`).
---@return Dispatcher[]
function Objects:getDispatchers()
	local dispatchers = {}
	for i, schematic in ipairs(self:getSchematics()) do
		table.insert(dispatchers, schematic.dispatcher)
	end
	return dispatchers
end

---Returns a list of timetable IDs, sorted alphabetically.
---@return string[]
function Objects:getTimetableList()
	return self.timetables:getList()
end

---Returns the train on the given track which keeps a route from being set (see `ObjectsBase:getTrackTrain()`): the first one with a timetable,
---or `nil` if no vehicle there has one.
---@param track Track The track.
---@return string?
function Objects:getTrackTrain(track)
	return track:getTimetables()[1]
end

---Returns where the front of the given train is, see `ObjectsBase:getTrainHead()` and `TrainTracker:getHead()`.
---@param timetableID string The timetable ID of the train.
---@return TrainHead?
function Objects:getTrainHead(timetableID)
	return self.trainTracker:getHead(timetableID)
end

---Returns the tracks with any vehicle on them, in alphabetical order, so that the simulator is asked about their vehicles in the same order
---each time, and a session can be replayed: they are found in no order first, without asking it, which is quicker than sorting all the tracks.
---@return Track[]
function Objects:getTracksWithVehicles()
	local occupied = {}
	for key, track in pairs(self.tracks:getItems()) do
		if not _Utils.tableIsEmpty(track.vehicles) then
			table.insert(occupied, track)
		end
	end
	table.sort(occupied, function(a, b) return a.id < b.id end)
	return occupied
end

---Returns the ID of the track all the vehicles of the given names stand on (see `API:vehicleGetSceneryName()`), the first one if there are more,
---or `nil` if there is none, e.g. as they stand on several tracks.
---@param names string[] The names, in lower case.
---@return string?
function Objects:findTrackWith(names)
	for i, track in ipairs(self:getTracksWithVehicles()) do
		if #track:getVehicles() >= #names and _HasVehicles(track:getVehicles(), names) then
			return track.id
		end
	end
	return nil
end

---Returns the shunting going on which takes the cars from the given track, or `nil` if there is none.
---@param trackID string The track.
---@return ShuntingTask?
function Objects:findShuntingFrom(trackID)
	for i, locomotive in ipairs(_Utils.tableGetSortedKeys(self.shuntingTasks)) do
		local task = self.shuntingTasks[locomotive]
		if not task:isDone() and task.from:lower() == trackID:lower() then
			return task
		end
	end
	return nil
end

---Returns the IDs of the tracks the given train is on, in alphabetical order, see `ObjectsBase:getTrainTrackIDs()`: the tracks with a vehicle
---of that train (see `Track:getTimetables()`).
---@param timetableID string The timetable ID of the train.
---@return string[]
function Objects:getTrainTrackIDs(timetableID)
	local occupied = self:getTracksWithVehicles()
	local trackIDs = {}
	for i, track in ipairs(occupied) do
		for j, id in ipairs(track:getTimetables()) do
			if id == timetableID then
				table.insert(trackIDs, track.id)
			end
		end
	end
	return trackIDs
end

---Returns whether the given train takes its power from the overhead line, see `ObjectsBase:isTrainElectric()` and `TrainTracker:isElectric()`.
---@param timetableID string The timetable ID of the train.
---@return boolean?
function Objects:isTrainElectric(timetableID)
	return self.trainTracker:isElectric(timetableID)
end

---Returns whether the given blockade is closed for the given train, see `ObjectsBase:isLineClosedFor()`: closed (see `LineTraffic:setClosed()`),
---with the train not admitted onto it (see `LineTraffic:isAdmitted()`), or, without a train, with no train admitted onto it.
---@param blockade Blockade The blockade.
---@param timetableID string? The timetable ID of the train, or `nil` for any train.
---@return boolean
function Objects:isLineClosedFor(blockade, timetableID)
	if not self.lineTraffic:isClosed(blockade) then
		return false
	end
	if timetableID then
		return not self.lineTraffic:isAdmitted(blockade, timetableID)
	end
	return #self.lineTraffic:getAdmitted(blockade) == 0
end

---Returns the run-around in progress of the train with the given timetable, if any.
---@param timetableID string The timetable ID of the train.
---@return RunAround?
function Objects:getRunAround(timetableID)
	return self.runArounds[timetableID]
end

---Starts running the locomotive of the train standing on the given track around its train. Problems are reported to the client, unless `quiet`.
---Returns whether it has started.
---@param track Track The track the train is standing on.
---@param quiet boolean? Whether the client is not told why it has not started, e.g. when it is tried again, see `DispatcherTrain:startRunAround()`.
---@return boolean
function Objects:startRunAround(track, quiet)
	local start, problem = RunAround.check(track, self.runArounds)
	if not start then
		if not quiet then
			_Com:notify(Message("runAround.notStartedOn", {track = track.id, problem = problem}), NotificationColor.RED)
		end
		return false
	end
	local timetableID = start.timetableID
	local runAround = RunAround(start.schematic, track.id, timetableID)
	local planned, reason = runAround:plan()
	if not planned then
		if not quiet then
			_Com:notify(Message("runAround.notStarted", {train = timetableID, track = track.id, problem = reason}), NotificationColor.RED)
		end
		return false
	end
	self.runArounds[timetableID] = runAround
	runAround:start()
	return true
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

---Tells the train the route from the given semaphore has been set for (see `SetRoutes:getTrain()`) that the route has been cut, as another train
---has entered a track of it, see `DispatcherTrain:onRouteCut()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The track entered.
function Objects:onRouteCut(semaphoreID, trackID)
	local train = self.setRoutes:getTrain(semaphoreID)
	if train then
		train:onRouteCut(semaphoreID, trackID)
	end
end

---Tells the train the route from the given semaphore has been set for (see `SetRoutes:getTrain()`) that a train has passed that semaphore
---along the route, entering its first track, see `DispatcherTrain:onSemaphorePassed()`.
---@param semaphoreID string The ID of the semaphore.
---@param trackID string The first track of the route.
function Objects:onSemaphorePassed(semaphoreID, trackID)
	local train = self.setRoutes:getTrain(semaphoreID)
	if train then
		train:onSemaphorePassed(semaphoreID, trackID)
	end
	self.trainLights:onSemaphorePassed(semaphoreID, trackID, _MapIndex:isEntranceSemaphore(semaphoreID))
end

---Executed when the substitute signal (Sz) of the given semaphore has gone out: it is lit again if the way past it has not been entered yet,
---see `SubstituteWays:onSignalGone()`. Once it has been, the route from the semaphore is no longer the one of the train it has been set for,
---see `SetRoutes`.
---@param semaphoreID string The ID of the semaphore.
function Objects:onSubstituteSignalGone(semaphoreID)
	if self.substituteWays:onSignalGone(semaphoreID) then
		self.setRoutes:forget(semaphoreID)
	end
end

---Executed when the given track has become occupied: it may be a track of the way past a semaphore showing the substitute signal,
---see `SubstituteWays:onTrackBusy()`.
---@param track Track The track.
function Objects:onTrackBusy(track)
	self.substituteWays:onTrackBusy(track.id)
end

---Executed when the given track has become free, see `SubstituteWays:onTrackFree()`, `:onTrackAvailable()`.
---@param track Track The track.
function Objects:onTrackFree(track)
	self.substituteWays:onTrackFree(track.id)
	self:onTrackAvailable(track.id)
end

---Executed when the given track can be taken again: it has become free, or it is no longer reserved or held. The dispatchers whose trains
---may wait for it are told, see `Dispatcher:onTrackAvailable()`.
---@param trackID string The track ID.
function Objects:onTrackAvailable(trackID)
	for i, dispatcher in ipairs(self:getDispatchers()) do
		dispatcher:onTrackAvailable(trackID)
	end
end

---Executed whenever the given semaphore has refreshed its signal, changed or not: the route from it may become a way past Sz,
---or a way past Sz a route again, see `SubstituteWays:onSignalRefreshed()`.
---@param semaphore Semaphore The semaphore.
function Objects:onSignalRefreshed(semaphore)
	self.substituteWays:onSignalRefreshed(semaphore)
end

---Returns whether a route is set over the given track: it is reserved, or held for the way past a semaphore showing the substitute signal,
---which reserves nothing (see `SubstituteWays`).
---@param track Track The track.
---@return boolean
function Objects:isOnRoute(track)
	if track.reserved then
		return true
	end
	local hold = self.trackHolds:get(track.id)
	return hold ~= nil and hold.reason == TrackHoldReason.SUBSTITUTE
end

---Starts the shunting of the locomotive standing on the given track: it takes the cars from the first given track to the second one,
---and goes back, see `ShuntingTask`. Problems are reported to the client.
---@param track Track The track the locomotive stands on.
---@param from Track The track the cars stand on.
---@param to Track The track the cars are taken to.
---@param passenger boolean Whether the cars are passenger cars, which the locomotive couples to with the air pipe and the heating too.
---@param count integer? How many cars are taken, the ones nearest to the locomotive, or `nil` for all of them.
---@param options ShuntingTaskOptions? Whether it takes as many cars as fit, and whether it may take them in pieces.
function Objects:startShunting(track, from, to, passenger, count, options)
	local task, problem = self:createShuntingTask(track, from.id, to.id, passenger, count, nil, nil, options)
	if not task then
		_Com:notify(Message("shunting.notStarted", {track = track.id, problem = problem}), NotificationColor.RED)
	end
end

---Returns the first of the given tracks taken by a train other than the given one, as a wait for it: with the route of the train set over it
---(see `SetRoutes:getTrain()`), or with a named train standing on it (see `Circulations.findTrainOn()`). Cars standing there have no name.
---@param trackIDs string[] The tracks.
---@param except string? The train which does not count, if any, e.g. the one a shunting is tied to.
---@return TrackHoldWait?
function Objects:findTrainWait(trackIDs, except)
	for i, trackID in ipairs(trackIDs) do
		local track = self:getTrack(trackID)
		local routeTrain = track and track.semaphore and self.setRoutes:getTrain(track.semaphore.id)
		local routeID = routeTrain and routeTrain.timetable.id
		if routeID and routeID ~= except then
			return {track = trackID, hold = {holder = TrackHoldHolder.TRAIN, id = routeID}, route = true}
		end
		local standing = Circulations.findTrainOn(trackID, except)
		if standing then
			return {track = trackID, hold = {holder = TrackHoldHolder.TRAIN, id = standing}}
		end
	end
	return nil
end

---Starts the shunting of the locomotive standing on the given track, see `:startShunting()`, and returns it, or `nil` and why it has not started,
---which the client is not told: e.g. for a task of a shunting program (see `ShuntingProgram`), which tells it itself.
---@param track Track The track the locomotive stands on, and goes back to.
---@param from string The track the cars stand on.
---@param to string The track the cars are taken to.
---@param passenger boolean Whether the cars are passenger cars.
---@param count integer? How many cars are taken, the ones nearest to the locomotive, or `nil` for all of them.
---@param couple boolean? Whether the cars are coupled to the ones on the target track, if there are any; `true` by default.
---@param train string? The timetable ID of the train standing on the track of the cars or on the target track, which the shunting is tied to.
---If the track of the cars or the target track is held for another move (see `TrackHolds`), or taken by another train than the given one
---(see `:findTrainWait()`), it does not start, and that is returned too, so that a program waits for it. Both tracks are held for the shunting once it has started: the target track until it has finished,
---the track of the cars until it is not needed any more (see `ShuntingTask:releaseUnneeded()`).
---@param options ShuntingTaskOptions? Whether it takes as many cars as fit, and whether it may take them in pieces.
---@return ShuntingTask?, Message?, TrackHoldWait?
function Objects:createShuntingTask(track, from, to, passenger, count, couple, train, options)
	local start, problem = ShuntingTask.check(track, from, to, self.shuntingTasks)
	if not start then
		return nil, problem
	end
	local couplers = passenger and ShuntingJob.PASSENGER_COUPLERS or ShuntingJob.FREIGHT_COUPLERS
	-- A train goes first: it may be on its way there, with its route set, before the shunting would be ready to go.
	local held = self.trackHolds:findOthers({from, to}, TrackHoldHolder.SHUNTING, start.locomotive) or self:findTrainWait({from, to}, train)
	if held then
		return nil, Message("shunting.trackHeld", {track = held.track, holder = TrackHolds.describeWait(held)}), held
	end
	local task = ShuntingTask(start.schematic, track.id, start.locomotive, from, to, couplers, count, couple, train, options)
	local started, reason = task:start(start.driver)
	if not started then
		return nil, reason
	end
	self.shuntingTasks[start.locomotive] = task
	-- The tracks of the cars and the target: no other move goes there meanwhile.
	task:holdTrack(from, TrackHoldReason.SHUNTING_CARS)
	task:holdTrack(to, TrackHoldReason.SHUNTING_TARGET)
	return task
end

---Stops the shunting of the locomotive which is on the given track, or which has started there, or takes the cars from or to it.
---The routes set for it stay.
---@param track Track The track.
function Objects:stopShunting(track)
	local stopped = false
	for i, locomotive in ipairs(_Utils.tableGetSortedKeys(self.shuntingTasks)) do
		local task = self.shuntingTasks[locomotive]
		if task.trackID == track.id or task.from == track.id or task.to == track.id or self.trainTracker:isOnTrack(locomotive, track) then
			task:stop()
			self.shuntingTasks[locomotive] = nil
			stopped = true
			_Com:notify(Message("shunting.stopped", {locomotive = locomotive}), NotificationColor.ORANGE)
		end
	end
	if not stopped then
		_Com:notify(Message("shunting.notStopped", {track = track.id}), NotificationColor.ORANGE)
	end
end

---Resumes, skips the task of, or stops the shunting program of the given track (see `Circulations:findShuntingProgram()`). Problems are reported
---to the client.
---@param track Track The track.
---@param action "resume"|"skip"|"stop" What to do.
function Objects:controlShuntingProgram(track, action)
	local program = self.circulations:findShuntingProgram(track)
	if not program then
		_Com:notify(Message("shunting.program.notFound", {track = track.id}), NotificationColor.ORANGE)
		return
	end
	self:controlProgram(program, action)
end

---Returns the shunting program of the given ID, or `nil` if there is none, which the client is told.
---@private
---@param id string The ID of the program.
---@return ShuntingProgram?
function Objects:findShuntingProgramByID(id)
	local program = self.circulations:getShuntingProgram(id)
	if not program then
		_Com:notify(Message("shunting.program.unknownID", {program = id}), NotificationColor.ORANGE)
	end
	return program
end

---Controls the shunting program of the given ID, as `:controlShuntingProgram()` does.
---@param id string The ID of the program.
---@param action "resume"|"skip"|"stop" What to do.
function Objects:controlShuntingProgramByID(id, action)
	local program = self:findShuntingProgramByID(id)
	if program then
		self:controlProgram(program, action)
	end
end

---Starts the shunting program of the given ID from the given task, see `ShuntingProgram:startFrom()`. The client is told if it has no such task.
---@param id string The ID of the program.
---@param index integer The number of the task.
function Objects:startShuntingProgram(id, index)
	local program = self:findShuntingProgramByID(id)
	if program and not program:startFrom(index) then
		_Com:notify(Message("shunting.program.message", {program = program.id, text = Message("shunting.program.noTask", {task = index})}), NotificationColor.ORANGE)
	end
end

---Resumes, skips the task of, or stops the given shunting program, see `:controlShuntingProgram()`.
---@private
---@param program ShuntingProgram The program.
---@param action "resume"|"skip"|"stop" What to do.
function Objects:controlProgram(program, action)
	if action == "stop" then
		program:stop()
		return
	end
	local done = false
	if action == "resume" then
		done = program:resume()
	else
		done = program:skip()
	end
	if not done then
		_Com:notify(Message("shunting.program.message", {program = program.id, text = Message("shunting.program.notPaused")}), NotificationColor.ORANGE)
	end
end

---Returns the name of the locomotive of the shunting program which the given train waits for before its departure, or `nil` if there is none
---(see `ShuntingProgram:holdsTrain()`).
---@param timetableID string The timetable ID of the train.
---@return string?
function Objects:getShuntingHold(timetableID)
	local program = self.circulations:findShuntingHold(timetableID)
	return program and program.locomotive
end

---Returns the hold of the given track by the dispatcher, if it is held, see `TrackHolds`.
---@param trackID string The track.
---@return TrackHold?
function Objects:getTrackHold(trackID)
	return self.trackHolds:get(trackID)
end

---Holds the given track by hand, so that no move takes it until the dispatcher releases it (see `TrackHolds`). Problems are reported to the client.
---@param track Track The track.
function Objects:holdTrackByHand(track)
	local held, other = self.trackHolds:hold(track.id, TrackHoldHolder.DISPATCHER, TrackHolds.DISPATCHER_ID, TrackHoldReason.DISPATCHER)
	if not held then
		_Com:notify(Message("trackHold.alreadyHeld", {track = track.id, holder = TrackHold.describe(assert(other))}), NotificationColor.ORANGE)
		return
	end
	_Com:notify(Message("trackHold.held", {track = track.id}), NotificationColor.GREEN)
end

---Releases the hold of the given track by hand, whoever it is for, and stops its holder: the shunting fails, which pauses its program,
---and the parking takes another parking track, or the train stays at the platform (see `Parking:onHoldReleased()`). Problems are reported
---to the client.
---@param track Track The track.
function Objects:releaseTrackByHand(track)
	local hold = self.trackHolds:releaseByHand(track.id)
	if not hold then
		_Com:notify(Message("trackHold.notHeld", {track = track.id}), NotificationColor.ORANGE)
		return
	end
	_Com:notify(Message("trackHold.released", {track = track.id, holder = TrackHold.describe(hold)}), NotificationColor.ORANGE)
	if hold.holder == TrackHoldHolder.SHUNTING then
		local trainShunting = self.trainShuntings[hold.id]
		local task = self.shuntingTasks[hold.id] or (trainShunting and trainShunting.task) or self.locoChanges[hold.id]
		if task then
			task:onHoldReleased(track.id)
		end
	elseif hold.holder == TrackHoldHolder.PARKING then
		local parking = self.parkings[hold.id]
		if parking then
			parking:onHoldReleased(track.id)
		end
	end
end

---Advances the given jobs, and forgets the finished ones, whose holds are released (see `ShuntingJob:releaseHolds()`). The dispatcher of their
---station looks at its trains again soon then, see `Dispatcher:wake()`.
---@private
---@param jobs table<string, RunAround|Parking|ShuntingTask|LocoChange> The jobs, by their IDs.
---@param replan boolean? Whether the dispatcher of the station makes a new plan of the train of a finished one, whose timetable ID is the ID of the job.
function Objects:updateJobs(jobs, replan)
	for i, id in ipairs(_Utils.tableGetSortedKeys(jobs)) do
		local job = jobs[id]
		job:update()
		if job:isDone() then
			jobs[id] = nil
			job:releaseHolds()
			if replan then
				job.schematic.dispatcher:removeTrain(id)
			end
			job.schematic.dispatcher:wake()
		end
	end
end

---Advances the shunting in progress, and forgets the finished one.
function Objects:updateShuntingTasks()
	self:updateJobs(self.shuntingTasks)
end

---Starts changing the locomotive of the train of the given finished timetable standing on the given track (see `LocoChange:startFromTrain()`):
---it leaves the cars for its next timetable, or to stay on a locomotive track. Returns whether it has started, and why not.
---@param track Track The track the train stands on.
---@param driver TDynamicObject* The vehicle with the driver of the train.
---@param previousID string The finished timetable.
---@param exchange CirculationExchange How the train is split, see `Circulations:getExchange()`.
---@param parksCars boolean? Whether the locomotive takes the cars to a parking track first, if it can.
---@return boolean, Message?
function Objects:startLocoChange(track, driver, previousID, exchange, parksCars)
	local change, problem = self:createLocoChange(track, driver, exchange.circulation, exchange.next, exchange.carrier)
	if not change then
		return false, problem
	end
	local started
	started, problem = change:startFromTrain(previousID, exchange.carsNext, exchange.alone == true, parksCars and exchange.cars or nil)
	if started then
		self.locoChanges[change.timetableID] = change
	end
	return started, problem
end

---Has the locomotive standing on the given track wait there for its next timetable, see `LocoChange:startWaiting()`, e.g. at the start
---of its circulation. Returns whether it waits, and why not.
---@param track Track The track the locomotive stands on.
---@param driver TDynamicObject* The vehicle with its driver.
---@param circulation string The ID of its circulation.
---@param next LocoChangeNext Its next timetable.
---@param carrier string? The carrier of its circulation.
---@return boolean, Message?
function Objects:startLocoWaiting(track, driver, circulation, next, carrier)
	local change, problem = self:createLocoChange(track, driver, circulation, next, carrier)
	if not change then
		return false, problem
	end
	local started
	started, problem = change:startWaiting()
	if started then
		self.locoChanges[change.timetableID] = change
	end
	return started, problem
end

---Creates the locomotive of a circulation of its own between its trains on the given track, see `LocoChange`, or returns `nil` and why
---if it cannot be: the track is on no shunting schematic, the vehicle has no name in the scenery, or that locomotive is already between
---its trains. The locomotive is known by its name in the scenery.
---@private
---@param track Track The track the locomotive stands on.
---@param driver TDynamicObject* The vehicle with its driver.
---@param circulation string The ID of its circulation.
---@param next LocoChangeNext? Its next timetable.
---@param carrier string? The carrier of its circulation.
---@return LocoChange?, Message?
function Objects:createLocoChange(track, driver, circulation, next, carrier)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not schematic then
		return nil, Message("runAround.noShuntTarget")
	end
	local sceneryName = _API:vehicleGetSceneryName(driver)
	if not sceneryName then
		return nil, Message("locoChange.noName")
	end
	-- The name of its technical timetable: only the characters a timetable name surely takes, e.g. `754_028-9_17` for `754_028-9'17`.
	local name = (sceneryName:gsub("[^%w%-_]", "_"))
	local existing = self.locoChanges[name]
	if existing and not existing:isDone() then
		return nil, Message("locoChange.inProgress", {locomotive = name})
	end
	return LocoChange(schematic, track.id, name, driver, circulation, next, carrier)
end

---Advances the locomotives between their trains, and forgets the ones which have their next timetables. Called every second.
function Objects:updateLocoChanges()
	self:updateJobs(self.locoChanges)
end

---Returns the shunting of the given train with its own locomotive, once it has started (see `TrainShunting:hasStarted()`), or `nil`.
---@param timetableID string The timetable ID of the train.
---@return TrainShunting?
function Objects:getTrainShunting(timetableID)
	local shunting = self.trainShuntings[timetableID]
	return (shunting and shunting:hasStarted()) and shunting or nil
end

---Returns whether the train with the given timetable does not leave its station for its shunting with its own locomotive there, which has
---not been done yet: it is going on, or it is to start, as the train stands there (see `TrainShunting.findTrack()`).
---@param timetable Timetable The timetable of the train.
---@return boolean
function Objects:holdsForTrainShunting(timetable)
	local shunting = self.trainShuntings[timetable.id]
	if shunting and shunting.timetable == timetable then
		return true
	end
	return TrainShunting.findTrack(timetable, self.trainShuntingsDone[timetable.id]) ~= nil
end

---Skips the shunting with its own locomotive of the train standing on the given track (see `TrainShunting:skip()`): the train may leave.
---Problems are reported to the client.
---@param track Track The track.
function Objects:skipTrainShunting(track)
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trainShuntings)) do
		local shunting = self.trainShuntings[timetableID]
		if shunting.trackID == track.id or self.trainTracker:isOnTrack(timetableID, track) then
			shunting:skip()
			return
		end
	end
	_Com:notify(Message("trainShunting.notSkipped", {track = track.id}), NotificationColor.ORANGE)
end

---Starts the shunting with their own locomotives of the trains standing at their stations where their timetables have it (see `TrainShunting`),
---advances it, and forgets it once it has finished: the train gets a new plan, as for a run-around (see `:updateRunArounds()`), if an action
---has started. Called every second.
function Objects:updateTrainShuntings()
	for i, timetableID in ipairs(self:getTimetableList()) do
		local timetable = self:assertGetTimetable(timetableID)
		local shunting = self.trainShuntings[timetableID]
		if shunting and shunting.timetable ~= timetable then
			-- A timetable issued again replaces the one of the shunting.
			shunting:skip()
			self.trainShuntings[timetableID] = nil
		end
		if not self.trainShuntings[timetableID] and not self.runArounds[timetableID] and not self.parkings[timetableID] then
			local trackID = TrainShunting.findTrack(timetable, self.trainShuntingsDone[timetableID])
			if trackID then
				self.trainShuntings[timetableID] = TrainShunting(timetable --[[@as ServerTimetable]], timetable.currentStation, trackID)
			end
		end
	end
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.trainShuntings)) do
		local shunting = self.trainShuntings[timetableID]
		shunting:update()
		if shunting:isDone() then
			self.trainShuntings[timetableID] = nil
			self.trainShuntingsDone[timetableID] = {timetable = shunting.timetable, index = shunting.stationIndex}
			if shunting.started then
				for j, schematic in ipairs(self:getSchematics()) do
					if schematic.index and schematic.index:getTrack(shunting.trackID) then
						schematic.dispatcher:removeTrain(timetableID)
						schematic.dispatcher:wake()
					end
				end
			end
		end
	end
end

---Advances what goes on by itself, in this order: the run-arounds, the parkings and the shunting, the locomotives between their trains, the trains standing the wrong way (see `WrongWayTrains`),
---the admissions onto the closed blockades (see `LineTraffic:update()`), the trains coming into the scenery (see `EntrySchedule:update()`),
---the head lights of the trains (see `TrainLights:update()`), the circulations (see `Circulations:update()`) and the return timetables
---(see `ReturnTimetables:update()`), the platform boards (see `PlatformBoards:update()`), and the dispatchers which are to tick earlier than
---regularly (see `Dispatcher:update()`), so that they see all of it. Called every second.
function Objects:update()
	self:updateRunArounds()
	self:updateParkings()
	self:updateShuntingTasks()
	self:updateLocoChanges()
	self:updateTrainShuntings()
	self.wrongWayTrains:update()
	self.lineTraffic:update()
	self.entrySchedule:update()
	self.trainLights:update()
	self.substituteWays:update()
	self.circulations:update()
	self.returnTimetables:update()
	self.platformBoards:update()
	for i, dispatcher in ipairs(self:getDispatchers()) do
		dispatcher:update()
	end
end

---Returns the parking of the train with the given timetable, if it is parked, or going there or back, see `Parking`.
---@param timetableID string The timetable ID of the train.
---@return Parking?
function Objects:getParking(timetableID)
	return self.parkings[timetableID]
end

---Starts parking the train standing on the given track with the given plan, see `Parking.findPlan()`.
---@param track Track The track the train stands on.
---@param timetableID string The timetable ID of the train: of its next timetable, given to it on the parking track, or the finished one
---of a train which has finished its circulation.
---@param plan ParkingPlan The plan.
---@param backAt Time? When the train goes back: not for a train which has finished its circulation, as it does not go back.
---@param timetable ParkingTimetable The next timetable of the train.
function Objects:startParking(track, timetableID, plan, backAt, timetable)
	local parking = self:createParking(track, track.id, timetableID, plan, backAt, timetable)
	if parking then
		parking:start()
	end
end

---Creates the parking of the given train, and holds its parking track, or returns `nil` if the track the train stands on is on no shunting schematic.
---@private
---@param track Track The track the train stands on.
---@param platformTrack string The track of the platform the train goes from, or to.
---@param timetableID string The timetable ID of the train.
---@param plan ParkingPlan The plan.
---@param backAt Time? When the train goes back.
---@param timetable ParkingTimetable? The next timetable of the train, if it gets one.
---@return Parking?
function Objects:createParking(track, platformTrack, timetableID, plan, backAt, timetable)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not schematic then
		return nil
	end
	local parking = Parking(schematic, platformTrack, timetableID, plan, backAt, timetable)
	self.parkings[timetableID] = parking
	parking:holdParkingTrack()
	return parking
end

---Takes the given train, which stands on the given parking track, for parked there: it goes to the given track of the platform before
---its departure from there, see `Parking:startParked()`.
---@param parkingTrack Track The parking track the train stands on.
---@param timetableID string The timetable ID of the train.
---@param platformTrack string The track the train departs from.
---@param departure Time When the train departs.
function Objects:startParked(parkingTrack, timetableID, platformTrack, departure)
	local parking = self:createParking(parkingTrack, platformTrack, timetableID, {parkingTrack = parkingTrack.id})
	if parking then
		parking:startParked(departure)
	end
end

---Advances the parkings in progress and forgets the finished ones: the train gets a new plan, standing back at the platform, so that it is turned
---there if it has to be, e.g. its locomotive run around it (see `DispatcherTrain.runAroundOn`). Called every second.
function Objects:updateParkings()
	-- The plan of the train was made before: it is made again for the train standing back at the platform.
	self:updateJobs(self.parkings, true)
end

---Advances the run-arounds in progress and forgets the finished ones. Called every second.
function Objects:updateRunArounds()
	-- The plan of the train was made for it arriving, possibly without a way out: it can leave through the exit it came from now.
	-- The dispatcher makes a new plan for it standing on the track, in its next tick.
	self:updateJobs(self.runArounds, true)
end

return Objects