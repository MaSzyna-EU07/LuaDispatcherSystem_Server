local Class = require("lua.core.class")
local MapPathfinder = require("lua.core.Pathfinder.MapPathfinder")
local StationTrackPicker = require("lua.Dispatcher.StationTrackPicker")
local Overtaking = require("lua.Dispatcher.Overtaking")
local TrainWays = require("lua.core.TrainWays")
local ReturnTimetables = require("lua.Traffic.ReturnTimetables")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
local Protocol = require("lua.core.Protocol")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local RunAround = require("lua.Shunting.RunAround")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")

---A train on the list of a dispatcher: its plan through the dispatcher's schematic and its progress.
---The dispatcher decides which trains it handles and when. This class knows how to dispatch a single train.
---What the dispatcher of a schematic does with a train, or why the train does not get its next route there (see `TrainWaitReason`),
---with the train, station, track or semaphore it names, the time it gives, and since when it has been so, as `Time:getInt()`.
---@alias TrainStatus {reason: TrainWaitReason, by: string|Message|nil, time: Time?, since: integer}

---@class DispatcherTrain : Class
---@overload fun(schematic: Schematic, timetable: ServerTimetable): DispatcherTrain
local DispatcherTrain = Class:derive("DispatcherTrain")

---A place the train is dispatched through, see `DispatcherTrain.steps`.
---@class TrainStep
---@field tile Tile The tile of the place: a track, or an exit.
---@field entry TimetableEntry? The timetable entry of the station the train stops at on this track, if any.
---@field resumeSemaphore string? Set when the route out of this step has been set only partially: the rest starts on this semaphore.
---@field resumeFrom string? The last track of the part of the route set, in front of `resumeSemaphore`.
---@field hold TrainHold? Set when the train waits on this step to let a faster train pass, see `Overtaking`.
---@field waitingSince number? Set while the train waits for the best way out of this step to be cleared by a passing train, see `DispatcherTrain:mayTakeWorseWay()`.
---@field park boolean? Set on the side track a train which cannot go on stays on, see `DispatcherTrain:planParking()`.
---@field reverses boolean? Set on the station track the train changes its direction on to go on, as its way through the map leads back from there
---(see `MapPathNode.reverses`): the way out of it is set only once the train is on that track, see `DispatcherTrain:isStepReady()`.
---@field runAroundStarted boolean? Set once the locomotive of the train has started to run around it on this step, where the train changes
---its direction, see `DispatcherTrain:turnAtStation()`.
---@field runAroundRetryAt integer? When the run-around of the locomotive on this step, which has not started, is tried again, as `_Ticks`,
---see `DispatcherTrain:turnAtStation()`.
---@field waitsForLine boolean? Set on the side track a train which does not stop on the station waits on for its way out, see `DispatcherTrain:mayWaitAt()`.

---The state of a train waiting on a side track of a station to let faster trains pass, see `DispatcherTrain:isHeld()`.
---@class TrainHold
---@field exitOut string The exit the waiting train leaves the station through. The trains let through must leave the station through it too.
---@field by string? The timetable ID of the train being let through now, or `nil` if the next one is yet to be decided.
---@field expected integer? When the train being let through is expected to leave the station, as `Time:getInt()`. It is waited for until `Overtaking.WAIT_LIMIT` seconds after that.
---@field done table<string, true> The trains already let through or waited for long enough, keyed by their timetable IDs. They are not waited for again.
---@field finished boolean? Set when no more trains are to be let through: the train may go on.
---@field fastTracks table<string, true>? The tracks of the way through the station of the faster train decided first, if it does not come behind
---the waiting train, but through another exit or standing on the station, see `DispatcherTrain:placeHold()`.

---How many seconds before the departure time the route leading out of a station track is set.
---The dispatcher ticks every 5-30 seconds and the simulation time is known with a minute precision, so it should not be shorter.
local DEPARTURE_LEAD = 60
---How many seconds an approaching train may be out of sight before it is considered not coming, unless it is known to be still coming
---(see `DispatcherTrain:isStillComing()`). Trains disappear for a moment between the controlled tracks, e.g. when passing a track
---without a track circuit, and the scan of an exit sees only the first train coming, so a train behind another one is out of sight.
---The simulation time is known with a minute precision, so the actual time is 1-2 minutes.
local APPROACH_TIMEOUT = 120
---A worse way than the best one (another station track, or a slower route) is taken only by a train which has at most this many semaphores
---left to the entrance semaphore of the schematic, including it. A train farther away waits, as the best way may be cleared before it comes.
---With 2, the route is set before the train passes the semaphore which shows the aspect of the entrance semaphore in advance.
local NEAR_SEMAPHORES = 2
---How long a train leaving takes to clear the tracks of the head of a station, in seconds, see `DispatcherTrain:getTrainLeavingFirst()`.
local CLEARING_TIME = 60
---How long before a train coming in the tracks of its route must be cleared by a train leaving first, in seconds, so that it is not held up
---in front of its entrance semaphore, see `DispatcherTrain:getTrainLeavingFirst()`.
local CLEARING_MARGIN = 60
---How soon a more important train must leave for a train standing on the station to let it go first by the tracks they share, in seconds,
---see `DispatcherTrain:getTrainLeavingFirst()`.
local STANDING_LOOKAHEAD = 5 * 60
---The lowest priority of the passenger trains (see `Timetable:getPriority()`): the trains of a lower one carry no passengers, e.g. freight trains.
local PASSENGER_PRIORITY = 2
---How many seconds a train waits for the best way to be cleared by trains passing through it, before it takes a worse way.
---A train which does not fit on the track it stops on never clears the tracks behind it.
local PASSING_WAIT = 60
---How many meters longer than a train a track must be for the train to fit on it, as the AI does not stop exactly at the semaphore.
local FIT_MARGIN = 10
---How many seconds a train must have stood before its driver is told to change the cab (see `TrainTracker:hasStood()`): told while still moving,
---e.g. braking to the W4 of its station, the driver would stop short of it.
local STAND_TIME = 5
---A train waits for overtaking, or stays when it cannot go on, on a track which the trains going through the station use
---only if no other train will need that track within this many seconds, see `DispatcherTrain:getTrainNeedingTrack()`.
local MAIN_TRACK_FREE_TIME = 15 * 60
---After how many seconds a run-around which has not started, e.g. as no way around the train is free, is tried again, see `DispatcherTrain:tryRunAround()`.
local RUN_AROUND_RETRY = 30

---Creates a train to be dispatched through a schematic. Call `:plan()` to make its plan.
---@param schematic Schematic The schematic the train is dispatched through.
---@param timetable ServerTimetable The timetable of the train. The plan is made for this timetable.
function DispatcherTrain:new(schematic, timetable)
	self.schematic = schematic
	---@type ServerTimetable
	self.timetable = timetable
	---The places the train is dispatched through, the first one being where the plan has started.
	---@type TrainStep[]
	self.steps = {}
	---The step the train is at: the route leading out of it is the next one to be set. Starts from 1.
	self.step = 1
	---Whether the train has been on the schematic.
	self.entered = false
	---The exit the train has been seen approaching when it was registered, if any.
	---@type string?
	self.approachExit = nil
	---When the train has been last seen approaching that exit, as `Time:getInt()`.
	---@type integer?
	self.lastSeenApproaching = nil
	---Whether the scan of that exit has seen this train at the last tick, i.e. it is the first train coming through it.
	self.seenApproaching = false
	---What this dispatcher does with the train, or why the train does not get its next route, for the client (see `:setStatus()`).
	---@type TrainStatus?
	self.status = nil
	---Why the train cannot go on from this schematic, if it cannot, see `:planParking()`.
	---@type Message?
	self.cannotGoOn = nil
	---Whether any route has been set for the train, so that a train removed before it has gone through its plan is removed early,
	---see `:getRemovalReason()`. The routes set and still to be passed are in `SetRoutes`.
	self.routesSet = false
	---The exit this train leaves through on its return timetable, if its timetable ends here, once found (`false` if there is none),
	---see `:getReturnExit()`.
	---@type string|false|nil
	self.returnExit = nil
	---Whether it has been decided if the train waits on the station to let a faster train pass, see `:decideOvertaking()`.
	self.overtakingDecided = false
	---The semaphores whose routes, cut or taken by another train before this train has passed them, are to be set again, keyed by their IDs,
	---with the step the route from each one leads out of, see `:takeBackTo()`.
	---@type table<string, integer>
	self.pendingRoutes = {}
	---The change of the train tracker when the plan has been made (see `TrainTracker:getChange()`), to tell the tracks the front
	---of the train has entered since, see `:hasPassedStart()`.
	self.plannedChange = 0
	---Whether the way of the train through the map leads back from a station of this schematic, so that it changes its direction there,
	---also where it does not stop (see `:canReverseOn()`). Found with each plan: a plan made again for the train standing on that station
	---takes the one before into account, through `:canReverseOn()`.
	self.reversesHere = false
	---The track this train stands on at a station, where its locomotive is run around it before it goes on (see `:startRunAround()`), and it gets
	---a new plan then: it stands the wrong way, with a locomotive which cannot lead it the other way, or its locomotive pushes it, at its rear end
	---(see `:changeCabIfNeeded()`).
	---@type string?
	self.runAroundOn = nil
	---Whether the driver is to change the cab once the train stands, see `:changeCabIfNeeded()`.
	self.waitsToStand = false
	---When the run-around on `runAroundOn`, which has not started, is tried again, as `_Ticks`, or `nil` before the first try,
	---see `:tryRunAround()`.
	---@type integer?
	self.runAroundRetryAt = nil
	---Whether the run-around on `runAroundOn` has started.
	self.runAroundStarted = false
end

---Makes the plan of this train: the list of steps for it to be dispatched through the schematic.
---@param tile Tile The tile the train is coming from (an exit) or currently at.
function DispatcherTrain:plan(tile)
	local timetable = self.timetable
	_Log.write(string.format("Generating step list for train %s at %s", timetable.id, tile:getLocation()), Severity.INFO)
	self.approachExit = tile.warpID
	self.lastSeenApproaching = tile.warpID and _CurrentTime:getInt() or nil
	self.seenApproaching = tile.warpID ~= nil
	-- The first step is always at the train.
	self.steps = {{tile = tile}}
	self.step = 1
	self.plannedChange = _Obj.trainTracker:getChange()
	-- Why the train cannot go on from this schematic, if it cannot, see `:planParking()`.
	local problem = nil
	-- Find out the correct exit tile first, so that the station tracks can be picked to lead towards it.
	local exitTile, finalHere, reverses = self:getExitTile(tile)
	self.reversesHere = reverses
	self.runAroundOn = nil
	if not exitTile and not finalHere then
		local target = TrainWays.getTarget(timetable)
		if self:wouldGoOnReversed(tile) and _Obj.trainTracker:canReverse(timetable.id) == false and self:mayRunAroundOn(tile) then
			-- The way leads on only the other way: its locomotive is run around it first.
			self.runAroundOn = tile.trackID
			_Log.write(string.format("Train %s stands the wrong way on %s: its locomotive is to be run around it", timetable.id, tile.trackID), Severity.INFO)
		elseif self:wouldGoOnReversed(tile) then
			problem = Message("plan.runAroundNeeded", {track = tostring(tile.trackID)})
		elseif self:standsPastSemaphore(tile) then
			problem = Message("plan.pastSemaphore", {track = tostring(tile.trackID)})
		elseif timetable:hasStations() and not target then
			problem = Message("plan.finalNotOnMap", {station = timetable:getFinalStationName()})
		elseif target and target.exits then
			-- The way through the schematics is broken somewhere, most often by an exit without a track ID, which the log tells.
			problem = Message("plan.noWayToSceneryEnd", {schematic = target.schematic.shortcut})
		else
			problem = Message("plan.noWayOut")
		end
	end
	-- Add any stations in between that are there on this schematic.
	local entries = self:getStationEntries(reverses and tile.warpID ~= nil)
	local random = _Random:derive("station_track", timetable.id, self.schematic.shortcut)
	local picker = StationTrackPicker(self.schematic, tile, entries, exitTile, random)
	picker:setStartDirection(self:getHeadOnTile(tile), self:canReverseOn(tile.trackID))
	picker:setFits(function(stationTile) return self:fitsOn(stationTile) end)
	picker:setElectrified(self:isElectric())
	picker:setPlatformsFirst(self.timetable:getPriority() >= PASSENGER_PRIORITY)
	local runAroundIndex = self:getRunAroundIndex(entries, reverses and tile.warpID ~= nil, tile)
	if runAroundIndex then
		picker:setRunAround(runAroundIndex, function(prevTile, stationTile)
			local head = prevTile == tile and self:getHeadOnTile(tile) or nil
			local allowReverse = prevTile ~= tile or self:canReverseOn(tile.trackID)
			return RunAround.isPossibleOn(self.schematic, prevTile, assert(stationTile.trackID), head, allowReverse, self:isElectric())
		end)
	end
	local stationTiles = picker:pick()
	if exitTile and not picker.exitReachable then
		-- A step which can never be dispatched would hold the train on its last station forever.
		_Log.write(string.format("Exit %s cannot be reached through the picked station tracks, the train %s will not be dispatched out of this schematic", exitTile:getLocation(), timetable.id), Severity.ERROR)
		problem = Message("plan.exitUnreachable", {exit = exitTile:getLocation()})
		exitTile = nil
	end
	for i, entry in ipairs(entries) do
		local stationTile = stationTiles[i]
		if not stationTile then
			_Log.write(string.format("No reachable track for station %s on schematic %s, station skipped", entry.name, self.schematic.shortcut), Severity.ERROR)
			if finalHere and i == #entries then
				problem = Message("plan.finalTrackUnreachable", {station = entry.name})
			end
		else
			if entry.track and stationTile.stationTrack ~= entry.track and not tile.warpID and _IsSameTrack(stationTile, tile) then
				-- E.g. it has gone to another track, as the one of its timetable has been taken (see `:findRouteToAlternativeTrack()`),
				-- and has got its next timetable there.
				_Log.write(string.format("Train %s stands on track %s of station %s, not on track %s of its timetable, and departs from there", timetable.id, tostring(stationTile.stationTrack), entry.name, entry.track), Severity.INFO)
			elseif entry.track and stationTile.stationTrack ~= entry.track then
				_Log.write(string.format("Track %s for station %s is missing or unreachable, picked track %s instead", entry.track, entry.name, tostring(stationTile.stationTrack)), Severity.ERROR)
			end
			self:reportTrackLength(entry, stationTile)
			if not _IsSameTrack(stationTile, self.steps[#self.steps].tile) then
				table.insert(self.steps, {tile = stationTile, entry = entry})
			else
				-- The train is already standing on that track, so it departs from where it is now.
				self.steps[#self.steps].entry = entry
			end
		end
	end
	if reverses and tile.warpID then
		self:markReversal()
	end
	if exitTile then
		table.insert(self.steps, {tile = exitTile})
	end
	-- Routes are set between tracks, so the train is dispatched only up to the step before the first one without a track.
	-- The first step, where the train is, always stays: a plan of one step has nothing to be dispatched.
	for i, step in ipairs(self.steps) do
		if not step.tile.trackID then
			_Log.write(string.format("Tile %s has no track ID, the train %s will not be dispatched %s", step.tile:getLocation(), timetable.id, i == 1 and "from there" or "there"), Severity.ERROR)
			problem = Message("plan.noTrackID", {place = step.tile:getLocation()})
			for j = #self.steps, math.max(i, 2), -1 do
				table.remove(self.steps, j)
			end
			break
		end
	end
	if problem then
		self:planParking(problem)
	end
	-- Whether the train waits to let a faster train pass is decided when its route into the station is to be set, see `:decideOvertaking()`.
	self.overtakingDecided = false
	_Log.write(string.format("Generated step list for train %s at %s:", timetable.id, tile:getLocation()), Severity.INFO)
	self:examineSteps()
end

---Makes this train, which cannot go on from this schematic, stay on a side track of a station instead of where its plan ends,
---so that it does not block the trains behind it: e.g. in front of the station, when the exit it should leave through has no track ID.
---A track which the trains going through the station use is not taken (see `:getSideTrackTile()`). A train whose plan ends on another
---station track already, e.g. its stop, stays there. If no side track is free, the train stays where its plan ends.
---The client is told why, as the cause is usually in the project, and the train goes on once it is fixed and the schematic loaded again.
---@private
---@param problem Message Why the train cannot go on.
function DispatcherTrain:planParking(problem)
	local last = self.steps[#self.steps]
	local throughTracks = self.schematic.index:getThroughTracks()
	local onSideTrack = not last.tile.warpID and not throughTracks[last.tile.trackID or ""]
	local sideTile = not onSideTrack and last.tile.trackID and self:getSideTrackTile(last.tile, nil)
	local where
	if onSideTrack then
		where = Message("parking.staysWhereItIs")
	elseif sideTile then
		table.insert(self.steps, {tile = sideTile, park = true})
		local station = self.schematic.index.stations[sideTile.stationName]
		local platform = station and station.platforms[sideTile.stationTrack]
		local key = platform and "parking.waitsAtPlatform" or "parking.waitsOnTrack"
		where = Message(key, {track = tostring(sideTile.stationTrack), platform = platform})
	else
		where = Message("parking.noSideTrack", {place = last.tile:getLocation()})
	end
	local message = Message("train.cannotGoOn", {train = self.timetable.id, schematic = self.schematic.shortcut, problem = problem, where = where})
	self.cannotGoOn = problem
	_Com:notify(message, NotificationColor.RED)
end

---Returns the IDs of the tracks of the best route between the given tracks of this schematic, with the occupancy ignored,
---or an empty table if there is no route.
---@private
---@param fromID string The track the route starts from.
---@param toID string The track the route leads to.
---@return table<string, true>
function DispatcherTrain:getRouteTracks(fromID, toID)
	local route = self.schematic:pathfind(fromID, toID, PathMode.TRAIN, true)
	return route and route:getTracks() or {}
end

---Returns the tracks of this schematic which this train will go over by its plan: the tracks of the steps of the rest of its plan,
---the tracks of the best routes between those steps, and, before it has entered, the best direct way between the exit it comes through
---and the one it leaves through.
---@return table<string, true>
function DispatcherTrain:getTracksAhead()
	---@type table<string, true>
	local tracks = {}
	for i = self.step, #self.steps do
		local tile = self.steps[i].tile
		if tile.trackID then
			tracks[tile.trackID] = true
		end
		local nextTile = self.steps[i + 1] and self.steps[i + 1].tile
		if tile.trackID and nextTile and nextTile.trackID then
			for trackID, _ in pairs(self:getRouteTracks(tile.trackID, nextTile.trackID)) do
				tracks[trackID] = true
			end
		end
	end
	local exitOut = self.steps[#self.steps].tile.warpID
	local info = self.step == 1 and self.approachExit and exitOut and self.schematic.index:getRoutingInfo(self.approachExit, exitOut)
	for trackID, _ in pairs(info and info.tracks or {}) do
		tracks[trackID] = true
	end
	return tracks
end

---Returns whether this train will go over the given track of this schematic by its plan, see `:getTracksAhead()`.
---@param trackID string The track ID.
---@return boolean
function DispatcherTrain:willGoOver(trackID)
	return self:getTracksAhead()[trackID] == true
end

---Returns the number of semaphores this train has to pass to leave this schematic by the rest of its plan, from the track of its
---current step: the semaphores the best routes between its steps start from, without the mirrors of the semaphores of other schematics.
---The shunting signals do not count, as a train route does not start from them. See `RoutingInfo.semaphores`.
---Returns 1 if a route cannot be found, e.g. as the plan has a step without a track: the train is taken to be a semaphore away from leaving.
---@return integer
function DispatcherTrain:countSemaphoresAhead()
	local count = 0
	for i = self.step, #self.steps - 1 do
		local tile, nextTile = self.steps[i].tile, self.steps[i + 1].tile
		if not tile.trackID or not nextTile.trackID then
			return 1
		end
		-- From the current step, the semaphore in front of the train is preferred, as when the route is set.
		local route = i == self.step and self:findRoute(nil, nextTile, true) or self.schematic:pathfind(tile.trackID, nextTile.trackID, PathMode.TRAIN, true)
		if not route then
			return 1
		end
		for j, itinerary in ipairs(route.itineraries) do
			if self.schematic.index:getSemaphore(itinerary.semaphore) then
				count = count + 1
			end
		end
	end
	return math.max(count, 1)
end

---Returns how many kilometers this train has to go to leave this schematic through the given exit by the rest of its plan:
---the semaphores it has to pass (see `:countSemaphoresAhead()`), each one standing for a section as long as
---`SchematicIndex:getExitSectionLength()` says.
---@param exitOut string The exit.
---@return number
function DispatcherTrain:getKmAhead(exitOut)
	return self:countSemaphoresAhead() * self.schematic.index:getExitSectionLength(exitOut)
end

---Returns the way of this train out of this schematic, if it is on the schematic, e.g. standing on a station, and leaves it through
---the given exit, and its route out of the schematic has not been set yet: a train whose route out has been set leaves before
---any train coming now anyway. Returns `nil` otherwise. The length of the way is counted by `:getKmAhead()`,
---and the time the train still stands on the stations of the schematic by `Overtaking.getStoppingTime()`.
---The tracks of the way are the tracks it will go over, see `:getTracksAhead()`.
---@param exitOut string The exit.
---@return TrainWay?
function DispatcherTrain:getWayOut(exitOut)
	local exitTile = self.steps[#self.steps].tile
	if exitTile.warpID ~= exitOut or self.step >= #self.steps or not self:isOnSchematic() then
		return nil
	end
	local after = TrainWays.getMapPathPast(self.timetable, exitTile)
	if not after then
		return nil
	end
	return {km = self:getKmAhead(exitOut), schematics = {self.schematic}, after = after, tracks = self:getTracksAhead()}
end

---Decides once whether this train waits on this station to let a faster train behind it pass, before its first route here is set
---(see `:planOvertaking()`). For a train approaching the station, which may wait (see `Overtaking.mayWait()`), it is decided
---only when the train is near (see `:isNear()`), so that where the trains are and which tracks are free is known well;
---its route into the station waits until then. A decision that the train goes on holds once it has got its route: while its way is not free,
---it is decided again (see `:dispatchStep()`), as the faster train comes nearer meanwhile, and may have to wait behind it otherwise.
---Returns `false` if the decision waits, with the reason as the second value.
---@private
---@return boolean, string?
function DispatcherTrain:decideOvertaking()
	if self.overtakingDecided then
		return true
	end
	local exitOut = self.steps[#self.steps].tile.warpID
	if #self.steps < 2 or not exitOut or not Overtaking.hasSideTrack(self.schematic) then
		self.overtakingDecided = true
		return true
	end
	local exitIn = self.approachExit
	local way = exitIn and TrainWays.getWayThrough(self.timetable, self.schematic, exitIn, exitOut)
	local info = exitIn and self.schematic.index:getRoutingInfo(exitIn, exitOut)
	local distance = way and way.km or (info and info.km) or Overtaking.KM_PER_SEMAPHORE
	local near, reason = self:isNear()
	if not near and Overtaking.mayWait(self.timetable, self.schematic, exitOut, distance) then
		return false, string.format("whether it lets a faster train pass is decided when it is near, and %s", reason)
	end
	self.overtakingDecided = true
	self:planOvertaking(exitIn, exitOut, distance)
	return true
end

---Decides whether this train waits on this station to let a faster train behind it pass, and if so, makes it wait in its plan.
---The train waits on its last stop on this station, or on a side track if it does not stop here. See `Overtaking`.
---A faster train coming through another exit, or standing on the station, is not behind this one, so this one can wait in front of
---its entrance semaphore instead, and it does, if its way to the track it would wait on crosses the way of the faster train through
---the station (see `:crossesWayOf()`), or if no side track is free.
---The decision is made once: a train which goes on is not stopped later, even if a faster train comes after all, once it has got its route
---(see `:decideOvertaking()`).
---@private
---@param exitIn string? The exit the train enters the station through, or `nil` if it is on the station already.
---@param exitOut string The exit the train leaves the station through.
---@param distance number How many kilometers the train has to go to leave the station.
function DispatcherTrain:planOvertaking(exitIn, exitOut, distance)
	local decision = Overtaking.decide(self.timetable, self.schematic, exitOut, distance, self:getTrainsWaitingForThis())
	if not decision.by then
		return
	end
	-- The tracks of the way of the faster train through the station, if it is not behind this one.
	local fastWay = exitIn and decision.way
	---@type table<string, true>?
	local fastTracks = nil
	if fastWay and fastWay.tracks then
		fastTracks = fastWay.tracks
	elseif fastWay and fastWay.exitIn and fastWay.exitIn ~= exitIn then
		local info = self.schematic.index:getRoutingInfo(fastWay.exitIn, exitOut)
		fastTracks = info and info.tracks or {}
	end
	local hold = {exitOut = exitOut, by = decision.by.id, expected = decision.expected, done = {}, fastTracks = fastTracks}
	self:placeHold(hold, exitIn)
end

---Returns whether this train waits to let a faster train pass on any step of its plan, see `TrainStep.hold`.
---@private
---@return boolean
function DispatcherTrain:isWaitingForOthers()
	for i, step in ipairs(self.steps) do
		if step.hold then
			return true
		end
	end
	return false
end

---Returns the trains of this schematic which wait to let this one pass, keyed by their timetable IDs, so that this one does not wait
---for them in turn, see `:planOvertaking()`.
---@private
---@return table<string, true>
function DispatcherTrain:getTrainsWaitingForThis()
	local waiting = {}
	for id, train in pairs(self.schematic.dispatcher.trains) do
		for i, step in ipairs(train.steps) do
			if step.hold and step.hold.by == self.timetable.id then
				waiting[id] = true
			end
		end
	end
	return waiting
end

---Returns whether this train waits for any of the given ones: it lets it pass (see `:planOvertaking()`), or that train leaves by its way first
---(see `:leavesWayFirst()`), as this train has been told the last time it has been dispatched.
---@param trainIDs table<string, true> The timetable IDs of the trains.
---@return boolean
function DispatcherTrain:isWaitingFor(trainIDs)
	local status = self.status
	if status and status.reason == TrainWaitReason.LEAVING_FIRST and trainIDs[status.by] then
		return true
	end
	for i, step in ipairs(self.steps) do
		if step.hold and trainIDs[step.hold.by] then
			return true
		end
	end
	return false
end

---Makes this train wait in its plan to let a faster train pass, see `:planOvertaking()`: on its last stop on this station,
---on a side track if it does not stop here, or in front of its entrance semaphore. Returns whether it waits: a train which does not
---stop here, whose faster train comes behind it, goes on if no side track is free, as waiting in front of the station would hold up that train.
---@private
---@param hold TrainHold The hold.
---@param exitIn string? The exit the train enters the station through, or `nil` if it is on the station already.
---@return boolean
function DispatcherTrain:placeHold(hold, exitIn)
	local exitStep = self.steps[#self.steps]
	local stepIndex = #self.steps - 1
	local step = self.steps[stepIndex]
	-- Waiting in front of the entrance is considered for the way to the first track of the plan on this station only.
	local mayWaitOutside = hold.fastTracks ~= nil and stepIndex <= 2
	local sideTile = nil
	if stepIndex == 1 and exitIn then
		-- The train does not stop here: it waits on a side track.
		sideTile = self:getSideTrackTile(step.tile, exitStep.tile)
		if not sideTile and not mayWaitOutside then
			_Log.write(string.format("Train %s could let %s pass at %s, but no side track is free", self.timetable.id, hold.by, self.schematic.shortcut), Severity.INFO)
			return false
		end
	end
	local waitTile = sideTile or (stepIndex > 1 and step.tile) or nil
	if mayWaitOutside and (not waitTile or self:crossesWayOf(waitTile, hold.fastTracks)) then
		self.steps[1].hold = hold
		local message = Message("train.waitsInFront", {train = self.timetable.id, station = self.schematic.name, other = hold.by})
		_Com:notify(message)
		return true
	end
	if sideTile then
		step = {tile = sideTile}
		table.insert(self.steps, #self.steps, step)
	end
	step.hold = hold
	local message = Message("train.waitsOnTrack", {train = self.timetable.id, track = tostring(step.tile.stationTrack or step.tile.trackID), station = self.schematic.name, other = hold.by})
	_Com:notify(message)
	return true
end

---Picks another side track for this train to wait on to let a faster train pass, as the one picked has been taken since,
---before the route to it has been set: the side track step is taken out of the plan and the hold placed again (see `:placeHold()`),
---so the train waits on another side track, in front of its entrance semaphore, or not at all.
---@private
function DispatcherTrain:replaceTakenSideTrack()
	local sideStep = table.remove(self.steps, self.step + 1)
	local hold = assert(sideStep.hold, "The side track step has no hold")
	_Log.write(string.format("Train %s does not wait on track %s of %s to let %s pass: it has been taken", self.timetable.id, tostring(sideStep.tile.stationTrack or sideStep.tile.trackID), self.schematic.name, tostring(hold.by)), Severity.INFO)
	local waits = self:placeHold(hold, self.approachExit)
	if not waits then
		local message = Message("train.noSideTrackToWait", {train = self.timetable.id, other = tostring(hold.by), station = self.schematic.name})
		_Com:notify(message, NotificationColor.ORANGE)
	end
end

---Returns whether the way of this train from where its plan starts to the given track would cross the way of another train
---through this schematic, given by its tracks: e.g. the best direct way between two exits (see `RoutingInfo.tracks`), or the way out
---of a train standing on a station (see `:getWayOut()`). They cross if they have a track in common, e.g. a switch.
---@private
---@param tile Tile The tile of the track this train would go to.
---@param tracks table<string, true> The IDs of the tracks of the way of the other train.
---@return boolean
function DispatcherTrain:crossesWayOf(tile, tracks)
	local fromID = self.steps[1].tile.trackID
	if not fromID then
		return false
	end
	for trackID, _ in pairs(self:getRouteTracks(fromID, tile.trackID)) do
		if tracks[trackID] then
			return true
		end
	end
	return false
end

---Returns a free track of a station on this schematic, other than the tracks of the way between the given tiles,
---to which a route can be set from the first tile and from which one can be set to the second one, if given.
---A track on the best direct way between two exits (see `SchematicIndex:getThroughTracks()`), which the trains going through the station use,
---is taken only if no other train will need it within `MAIN_TRACK_FREE_TIME` seconds (see `:getTrainNeedingTrack()`),
---and never for a train which stays there (no second tile), as it would block those trains for good.
---The tracks without a platform are preferred, as the train does not stop here and would keep a platform from the trains which do,
---and then the tracks drawn nearest to the way between the given tiles, or to the first tile. Returns `nil` if there is no such track.
---@private
---@param fromTile Tile The tile the train comes from.
---@param toTile Tile? The tile the train goes to afterwards, or `nil` if it stays on the track.
---@return Tile?
function DispatcherTrain:getSideTrackTile(fromTile, toTile)
	local index = self.schematic.index
	local mainTracks = toTile and self:getRouteTracks(fromTile.trackID, toTile.trackID) or {}
	if not next(mainTracks) then
		mainTracks[fromTile.trackID] = true
	end
	local throughTracks = index:getThroughTracks()
	-- The tracks which the trains going through the station use are checked only if no other track is free.
	local candidates, throughCandidates, distances, platforms = {}, {}, {}, {}
	for i, track in ipairs(index:getStationTracks()) do
		local tile = track.tile
		if not mainTracks[tile.trackID] and not self:isTrackTaken(tile) and self:fitsOn(tile)
			and self.schematic:doesPathExist({fromTile, tile}, PathMode.TRAIN, nil, nil, self:isElectric()) and (not toTile or self:canGoOnForward(fromTile, tile, toTile)) then
			local distance = math.huge
			for trackID, _ in pairs(mainTracks) do
				distance = math.min(distance, index:getTrackDistance(trackID, tile.trackID))
			end
			table.insert(throughTracks[tile.trackID] and throughCandidates or candidates, tile)
			distances[tile] = distance
			platforms[tile] = track.platform ~= nil
		end
	end
	local function nearestFirst(a, b)
		if platforms[a] ~= platforms[b] then
			return platforms[b]
		end
		if distances[a] ~= distances[b] then
			return distances[a] < distances[b]
		end
		return a.stationTrack < b.stationTrack
	end
	table.sort(candidates, nearestFirst)
	if candidates[1] or not toTile then
		-- A train which stays there for good never takes a track which the other trains go through.
		return candidates[1]
	end
	table.sort(throughCandidates, nearestFirst)
	for i, tile in ipairs(throughCandidates) do
		local other = self:getTrainNeedingTrack(tile.trackID)
		if not other then
			return tile
		end
		_Log.write(string.format("Train %s does not wait on track %s of %s: %s needs it soon", self.timetable.id, tostring(tile.stationTrack), self.schematic.name, other), Severity.INFO)
	end
	return nil
end

---Returns whether this train, coming from the first given tile to the second one, can go on from there to the third one without
---changing its direction, as it may not at a station where it does not stop (see `:canReverseOn()`): e.g. not from a track which
---can be entered only from the side it would come from. The direction it comes in is told by the track it comes from on the best
---route there, as the train tracker tells it (see `SchematicIndex:getBoundary()`). If that is not known, only the way on is checked.
---@private
---@param fromTile Tile The tile the train comes from.
---@param tile Tile The tile it goes to.
---@param toTile Tile The tile it goes to afterwards.
---@return boolean
function DispatcherTrain:canGoOnForward(fromTile, tile, toTile)
	-- The tracks of the route in their order, up to the one before the track of the tile: the track it comes from if it is the first one.
	local prevID, reached = fromTile.trackID, false
	local route = self.schematic:pathfind(fromTile.trackID, tile.trackID, PathMode.TRAIN, true)
	if route then
		for i, trackID in ipairs(route:getTrackList()) do
			reached = reached or trackID == tile.trackID
			if not reached then
				prevID = trackID
			end
		end
	end
	local boundary = prevID and self.schematic.index:getBoundary(prevID, tile.trackID)
	if not boundary then
		return self.schematic:doesPathExist({tile, toTile}, PathMode.TRAIN, nil, nil, self:isElectric())
	end
	local head = {track = tile.trackID, from = prevID, tile = boundary.tile, dir = boundary.dir}
	return self.schematic:doesPathExist({tile, toTile}, PathMode.TRAIN, head, false, self:isElectric())
end

---Returns the timetable ID of another train which will need the given track of this schematic within `MAIN_TRACK_FREE_TIME` seconds,
---or `nil` if there is none: a train registered here which will go over that track (see `:willGoOver()`), or a train coming through
---this schematic between two exits whose best direct way goes over that track (see `RoutingInfo.tracks`), expected here within that time.
---The time it needs to come is counted as for overtaking, see `Overtaking.getRunningTime()`.
---@private
---@param trackID string The track ID.
---@param schematic Schematic? The schematic of the track, if it is not the one of this train, e.g. of the station ahead (see `:findWaitingRoomAhead()`).
---@return string?
function DispatcherTrain:getTrainNeedingTrack(trackID, schematic)
	return DispatcherTrain.findTrainNeedingTrack(trackID, schematic or self.schematic, {[self.timetable.id] = true})
end

---Returns the timetable ID of a train other than the given ones which will need the given track of the given schematic within
---`MAIN_TRACK_FREE_TIME` seconds, or `nil` if there is none, see `:getTrainNeedingTrack()`. Also for the shunting moves, which give way
---to the trains (see `ShuntingJob:findTrainBefore()`) only within the given seconds: a train of the dispatcher counts then only once it needs its tracks
---within them (see `:getNeededIn()`), not as soon as it has been planned, e.g. far away, or onto its way out after a long stop.
---@param trackID string The track ID.
---@param schematic Schematic The schematic of the track.
---@param except table<string, true> The timetable IDs of the trains which do not count.
---@param within number? How many seconds ahead count, if not `MAIN_TRACK_FREE_TIME`, in which case each train of the dispatcher counts.
---@return string?
function DispatcherTrain.findTrainNeedingTrack(trackID, schematic, except, within)
	local dispatcher = schematic.dispatcher
	for i, id in ipairs(_Utils.tableGetSortedKeys(dispatcher.trains)) do
		local train = dispatcher.trains[id]
		if not except[id] and train:willGoOver(trackID) and (not within or train:getNeededIn(trackID) <= within) then
			return id
		end
	end
	-- The way of each other train through the schematic is found once, and then its exits tell whether it goes over the track,
	-- only if a way between two exits goes over it at all.
	local index = schematic.index
	if not DispatcherTrain.isOnWayThrough(index, trackID) then
		return nil
	end
	for i, id in ipairs(_Obj:getTimetableList()) do
		if not except[id] then
			local other = _Obj:assertGetTimetable(id)
			for j, way in ipairs(TrainWays.getWaysThrough(other, schematic)) do
				local info = way.exitIn and way.exitIn ~= way.exitOut and index:getRoutingInfo(way.exitIn, way.exitOut)
				if info and info.tracks and info.tracks[trackID]
					and Overtaking.getRunningTime(other, way.km) + Overtaking.getStoppingTime(other, way.schematics) <= (within or MAIN_TRACK_FREE_TIME) then
					return id
				end
			end
		end
	end
	return nil
end

---Returns in how many seconds this train will need the given track of its plan here, at least 0. A track it goes over after a stop where it
---waits for its departure (see `ServerTimetable.waitsForDeparture()`), e.g. on its way out, once its route out of there is set, `DEPARTURE_LEAD`
---before that departure. Any other track: at once once the train is on the schematic or near its entrance (`NEAR_SEMAPHORES`, see
---`TrainWays.getDistanceToEntrance()`), or else once it is expected at its first station of this schematic which it has not left yet,
---its delay included (see `ServerTimetable:getDelay()`); at once if no time is known. The routes may have been set far ahead of the train,
---so its step does not tell how near it is.
---@param trackID string The track ID.
---@return number
function DispatcherTrain:getNeededIn(trackID)
	local now = _CurrentTime:getInt()
	local stop, found = nil, false
	for i = self.step, #self.steps do
		local tile = self.steps[i].tile
		if tile.trackID == trackID then
			found = true
			break
		end
		local entry = self.steps[i].entry
		if entry and ServerTimetable.waitsForDeparture(self.timetable, entry) then
			stop = entry
		end
		local nextTile = self.steps[i + 1] and self.steps[i + 1].tile
		if tile.trackID and nextTile and nextTile.trackID and self:getRouteTracks(tile.trackID, nextTile.trackID)[trackID] then
			found = true
			break
		end
	end
	if found and stop then
		return math.max(0, stop.departure:getInt() - DEPARTURE_LEAD - now)
	end
	return self:getExpectedIn()
end

---Returns in how many seconds this train is expected here, at least 0: at once once it is on the schematic or near its entrance, or if no time
---is known, and otherwise when it is expected at its first station of this schematic, see `:getNeededIn()`.
---@return number
function DispatcherTrain:getExpectedIn()
	local now = _CurrentTime:getInt()
	if self.entered then
		return 0
	end
	local distance = self.approachExit and TrainWays.getDistanceToEntrance(self.timetable, self.schematic, self.approachExit)
	if distance and distance + 1 <= NEAR_SEMAPHORES then
		return 0
	end
	for i, entry in ipairs(self.timetable.stations) do
		local time = entry.arrival or entry.departure
		if time and not entry.departureAct and self.schematic.index.stations[entry.name] then
			return math.max(0, time:getInt() + self.timetable:getDelay(i, now) - now)
		end
	end
	return 0
end

---Returns in how many seconds this train is expected to have left the given track, which it stands on or has its route set over:
---`CLEARING_TIME` after its departure, if it waits for it there, after the start of its next timetable, if its run ends there (see
---`ReturnTimetables.predictStart()`), or after it comes (see `:getExpectedIn()`), if it only goes over the track.
---Returns `math.huge` if it stays there, as far as it is known, e.g. as its run ends there, and it has no next timetable.
---@param trackID string The track ID.
---@return number
function DispatcherTrain:getTimeUntilOff(trackID)
	local leaves = self:getExpectedIn()
	for i = self.step, #self.steps do
		local step = self.steps[i]
		if step.tile.trackID == trackID then
			local departure = nil
			if i == #self.steps and not step.tile.warpID then
				if not ReturnTimetables.hasNext(self.timetable) then
					return math.huge
				end
				departure = ReturnTimetables.predictStart(self.timetable)
			elseif step.entry and ServerTimetable.waitsForDeparture(self.timetable, step.entry) then
				departure = step.entry.departure
			end
			if departure then
				leaves = math.max(leaves, departure:getInt() - _CurrentTime:getInt())
			end
			break
		end
	end
	return leaves + CLEARING_TIME
end

---Returns whether the best direct way between any two exits of the schematic of the given index goes over the given track (see `RoutingInfo.tracks`).
---@param index SchematicIndex The index of the schematic.
---@param trackID string The track ID.
---@return boolean
function DispatcherTrain.isOnWayThrough(index, trackID)
	for exitIn, _ in pairs(index.exits) do
		for exitOut, _ in pairs(index.exits) do
			local info = exitIn ~= exitOut and index:getRoutingInfo(exitIn, exitOut)
			if info and info.tracks and info.tracks[trackID] then
				return true
			end
		end
	end
	return false
end

---Returns whether this train still waits on its current step to let a faster train pass. Returns the reason as the second value if so.
---The train waits until that train has left the station, with its rear too, or for `Overtaking.WAIT_LIMIT` seconds after it was expected to.
---Afterwards, it is decided once whether it waits for the next train, see `Overtaking.decide()`.
---@private
---@param hold TrainHold The hold of the current step.
---@return boolean, string?
function DispatcherTrain:isHeld(hold)
	while not hold.finished do
		if hold.by then
			local other = _Obj:getTimetable(hold.by)
			local head = other and _Obj.trainTracker:getHead(hold.by)
			if other and _CurrentTime:getInt() > hold.expected + Overtaking.WAIT_LIMIT then
				local message = Message("train.otherLate", {train = self.timetable.id, other = hold.by})
				_Com:notify(message, NotificationColor.ORANGE)
			elseif other and (not head or not head.tile or head.tile.schematic == self.schematic
				or _Obj.trainTracker:isOnSchematic(hold.by, self.schematic)
				or TrainWays.getWayThrough(other, self.schematic, nil, hold.exitOut)) then
				-- Still coming, or on this station, until its rear has left it too.
				-- A train whose front is not known for a moment is waited for too.
				return true, string.format("waiting for %s to pass", hold.by)
			end
			hold.done[hold.by] = true
			hold.by = nil
		end
		-- The train stands on the station, or in front of it.
		local decision = Overtaking.decide(self.timetable, self.schematic, hold.exitOut, self:getKmAhead(hold.exitOut), hold.done)
		if decision.by then
			hold.by, hold.expected = decision.by.id, decision.expected
			local message = Message("train.waitsToo", {train = self.timetable.id, station = self.schematic.name, other = hold.by})
			_Com:notify(message)
		else
			hold.finished = true
		end
	end
	return false
end

---Returns a list of timetable entries to be dispatched towards on this schematic, in the order of their servicing.
---Already serviced stations or stations where the train does not stop are omitted, unless the train changes its direction here,
---as it needs a station track to do so (see `:markReversal()`). The train may come through this schematic more than once
---(see `TrainWays.getWaypoints()`), so only the stations of this time are taken: from the current station on (see `Timetable.currentStation`),
---the first ones on this schematic, up to the next station on the map on another schematic.
---@param reverses boolean Whether the train changes its direction here.
---@return TimetableEntry[]
function DispatcherTrain:getStationEntries(reverses)
	local entries = {}
	local stations = self.timetable.stations
	local started = false
	for i = self.timetable.currentStation, #stations do
		local entry = stations[i]
		if self.schematic.index.stations[entry.name] then
			started = true
			if (entry.arrival or reverses) and not entry.departureAct then
				table.insert(entries, entry)
			end
		elseif started and _MapIndex:getSchematicForStation(entry.name) then
			break
		end
	end
	return entries
end

---Returns the index of the given station entries of this train at whose station its locomotive is to be run around it, so that a track
---where it can be is picked there (see `StationTrackPicker:setRunAround()`): the last one if the train changes its direction there, having come
---in through an exit (see `:markReversal()`), or else the first one whose station the train changes its direction at
---(see `ServerTimetable:turnsAt()`), unless the train stands on a track of that station already, e.g. after its run-around.
---Only for a train which cannot be driven from its rear end (see `TrainTracker:canReverse()`), and only where it stops.
---Returns `nil` if there is none.
---@private
---@param entries TimetableEntry[] The station entries, see `:getStationEntries()`.
---@param reverses boolean Whether the train changes its direction here, having come in through an exit.
---@param tile Tile The tile the train is coming from or standing on.
---@return integer?
function DispatcherTrain:getRunAroundIndex(entries, reverses, tile)
	if #entries == 0 or _Obj.trainTracker:canReverse(self.timetable.id) ~= false then
		return nil
	end
	if reverses then
		return entries[#entries].arrival and #entries or nil
	end
	local standingAt = not tile.warpID and tile.trackID and _MapIndex:getStationForTrack(tile.trackID) or nil
	for i, entry in ipairs(entries) do
		for j, station in ipairs(self.timetable.stations) do
			if station == entry and entry.arrival and entry.name ~= standingAt and self.timetable:turnsAt(j) then
				return i
			end
		end
	end
	return nil
end

---Marks the last station step of the plan of this train, which has come in and goes back from a station here (see `:getExitTile()`),
---as the one it changes its direction on (see `TrainStep.reverses`). If it gets to no station track, its plan leads straight to the exit.
---@private
function DispatcherTrain:markReversal()
	for i = #self.steps, 2, -1 do
		if self.steps[i].entry then
			self.steps[i].reverses = true
			return
		end
	end
	_Log.write(string.format("Train %s should change its direction on %s, but no station track there can be reached", self.timetable.id, self.schematic.shortcut), Severity.ERROR)
end

---Returns the exit tile for this train to leave the schematic through: towards its final station, or, if that station is not on the map,
---towards the end of the scenery it leaves through (see `TrainWays.getTarget()`), which may be an exit of this schematic.
---The way leads through the other stations of its timetable on the map (see `TrainWays.getMapPath()`).
---Returns `nil` if the tile cannot be found or the final station of the train is on this schematic, and `true` as the second value in the latter case.
---Returns as the third value whether the train changes its direction here to leave through that exit, see `MapPathNode.reverses`.
---@param tile Tile The tile the train is coming from (or currently at).
---@return Tile?, boolean?, boolean
function DispatcherTrain:getExitTile(tile)
	local timetable = self.timetable
	local target = TrainWays.getTarget(timetable)
	if not target then
		_Log.write(string.format("Could not find schematic for station %s, nor an end of the scenery towards it, aborting", timetable:getFinalStationName()), Severity.ERROR)
		return nil, nil, false
	end
	if not target.exits and TrainWays.endsOn(timetable, self.schematic) then
		-- This is the final station! We're done!
		return nil, true, false
	end
	-- The track of the final station steers which way the train leaves this schematic. If it cannot be reached,
	-- another track of that station is tried, and then only the schematic of that station.
	-- A train coming from an exit is checked with the routing info, while a train standing on the schematic is checked with its tile.
	local start = {tile = tile, head = self:getHeadOnTile(tile), canReverse = self:canReverseOn(tile.trackID)}
	local before = tile.warpID and TrainWays.getSchematicsBefore(timetable, self.schematic, tile.warpID) or nil
	local path, reached, preferred, skipped = TrainWays.getMapPath(timetable, self.schematic, tile.warpID, start, true, before)
	if path and #path == 1 and not path[1].exitOut then
		-- The stations it has still to go through elsewhere cannot be reached, so its way ends here.
		return nil, true, false
	end
	for i, waypoint in ipairs(skipped) do
		_Log.write(string.format("Station %s of train %s cannot be reached on its way, it is left out", table.concat(waypoint.names, ", "), timetable.id), Severity.ERROR)
	end
	if not target.exits then
		local finalEntry = timetable.stations[#timetable.stations]
		local station = target.schematic.index.stations[finalEntry.name]
		if finalEntry.track and not preferred and station then
			_Log.write(string.format("Track %s of the final station %s of train %s is not on that station, so the way will lead to another of its tracks", finalEntry.track, finalEntry.name, timetable.id), Severity.ERROR)
		end
		if path and preferred and reached and reached ~= preferred then
			_Log.write(string.format("Track %s of the final station %s of train %s cannot be reached, the way leads to track %s", finalEntry.track, finalEntry.name, timetable.id, tostring(reached.stationTrack)), Severity.ERROR)
		elseif path and not reached and station and next(station.tracks) then
			_Log.write(string.format("No track of the final station %s of train %s can be reached, the way leads only to its schematic %s", finalEntry.name, timetable.id, target.schematic.shortcut), Severity.ERROR)
		end
	end
	if not path then
		if self:wouldGoOnReversed(tile) then
			-- It stands the wrong way, e.g. with its locomotive at the front, which cannot lead it back: see `:plan()`.
			_Log.write(string.format("Train %s has no way from %s to %s the way it stands, only the other way", timetable.id, self.schematic.shortcut, target.schematic.shortcut), Severity.INFO)
		else
			_Log.write(string.format("Could not find path from %s to %s, aborting", self.schematic.shortcut, target.schematic.shortcut), Severity.ERROR)
		end
		return nil, nil, false
	end
	local exitOut = assert(path[1].exitOut)
	local exitTile = self.schematic.index:getExit(exitOut)
	if not exitTile then
		_Log.write(string.format("Target tile pertaining to exit %s not found, aborting", exitOut), Severity.ERROR)
		return nil, nil, false
	end
	return exitTile, nil, path[1].reverses == true
end

---Returns whether this train, standing on the given tile, could go on from this schematic towards its final station if it went the other way:
---its way out cannot be found as it may not change its direction here (see `:canReverseOn()`), but leads the other way.
---@private
---@param tile Tile The tile the train is standing on.
---@return boolean
function DispatcherTrain:wouldGoOnReversed(tile)
	local target = TrainWays.getTarget(self.timetable)
	if tile.warpID or not target or not self:getHeadOnTile(tile) then
		return false
	end
	local pathfinder = MapPathfinder(self.schematic, target.schematic)
	if target.exits then
		pathfinder:setTargetExits(target.exits)
	end
	pathfinder:setStartTile(tile, nil, true)
	pathfinder:setTrain(self.timetable)
	pathfinder:setWaypoints(TrainWays.getWaypoints(self.timetable))
	local path = pathfinder:findPath()
	return path ~= nil
end

---Returns whether the locomotive of this train, standing on the track of the given tile, may be run around it there by the dispatcher
---(see `runAroundOn`): the track is of a station which is either the current station of its timetable, or not in its timetable at all
---(see `RunAround.check()`).
---@private
---@param tile Tile The tile the train is standing on.
---@return boolean
function DispatcherTrain:mayRunAroundOn(tile)
	if not tile.trackID then
		return false
	end
	local station = _MapIndex:getStationForTrack(tile.trackID)
	if not station then
		return false
	end
	local timetable = self.timetable
	local current = timetable.stations[timetable.currentStation]
	return not timetable:hasStation(station) or (current ~= nil and current.name == station)
end

---Starts the run-around of the locomotive of this train, standing on `runAroundOn`, see `:mayRunAroundOn()`; a locomotive which pushes the train
---leaves from its rear end (see `RunAround:plan()`). The locomotive is uncoupled once the train stands (see `RunAround`).
---A run-around which does not start is tried again later (see `:tryRunAround()`). Once it has finished, the train gets a new plan (see `Objects:updateRunArounds()`).
---@private
function DispatcherTrain:startRunAround()
	self:setStatus(TrainWaitReason.RUN_AROUND)
	self:tryRunAround(self, _Obj:assertGetTrack(assert(self.runAroundOn)))
end

---Tries to start the run-around of the locomotive of this train on the given track, unless it has started already. One which does not start,
---e.g. as no way around the train is free, or its tracks are held for others, is tried again every `RUN_AROUND_RETRY` seconds; the client
---is told why only the first time.
---@private
---@param state DispatcherTrain|TrainStep Where it is kept whether it has started (`runAroundStarted`), and when it is tried again (`runAroundRetryAt`): this train, for the one on `runAroundOn`, or the step the train changes its direction on, see `:turnAtStation()`.
---@param track Track The track the train stands on.
function DispatcherTrain:tryRunAround(state, track)
	if state.runAroundStarted or _Ticks < (state.runAroundRetryAt or 0) then
		return
	end
	local first = state.runAroundRetryAt == nil
	state.runAroundRetryAt = _Ticks + RUN_AROUND_RETRY
	state.runAroundStarted = _Obj:startRunAround(track, not first)
end

---Returns whether the front of this train, standing on the track of the given tile, is past a semaphore: no semaphore guards that track
---in front of it (see `TileGrid:getSemaphoreTileAhead()`), and the track is no place trains are taken to, e.g. a switch zone which the train
---sticks out onto from its track, so that no route can start in front of it.
---@private
---@param tile Tile The tile the train is standing on.
---@return boolean
function DispatcherTrain:standsPastSemaphore(tile)
	local head = self:getHeadOnTile(tile)
	if tile.warpID or not head or not head.tile or not head.dir then
		return false
	end
	local trackInfo = self.schematic.index:getTrack(head.track)
	return trackInfo ~= nil and not trackInfo.trainTarget and self.schematic:getSemaphoreTileAhead(trackInfo, head) == nil
end

---Returns where the front of this train is, or `nil` if it is not known.
---@return TrainHead?
function DispatcherTrain:getHead()
	return _Obj.trainTracker:getHead(self.timetable.id)
end

---Returns where the front of this train is, if it is on the track of the given tile. Otherwise, returns `nil`.
---@param tile Tile The tile the train is standing on.
---@return TrainHead?
function DispatcherTrain:getHeadOnTile(tile)
	local head = self:getHead()
	if head and head.track == tile.trackID then
		return head
	end
end

---Returns the tile to start dispatching this train standing on the given tile from.
---This is the first tile of the track at the front of the train, if the direction of the train is known and that track is on this schematic.
---Otherwise, the given tile is returned.
---@param tile Tile A tile the train is standing on.
---@return Tile
function DispatcherTrain:getFrontTile(tile)
	local head = self:getHead()
	if head and head.tile and head.tile.schematic == self.schematic then
		return head.tile
	end
	return tile
end

---Returns whether this train may change its direction on the given track, i.e. it has a stop on the station this track belongs to,
---or its way through the map leads back from a station here (see `reversesHere`), and a driver's cab leads it the other way,
---if that is known (see `TrainTracker:canReverse()`): otherwise its locomotive is to run around it.
---@param trackID string The track ID.
---@return boolean
function DispatcherTrain:canReverseOn(trackID)
	local trackInfo = self.schematic.index:getTrack(trackID)
	local station = trackInfo and trackInfo.stationID
	if not station or _Obj.trainTracker:canReverse(self.timetable.id) == false then
		return false
	end
	if self.reversesHere then
		return true
	end
	for i, entry in ipairs(self.timetable.stations) do
		-- Arrival times are present only where the train stops.
		if entry.name == station and entry.arrival and not entry.departureAct then
			return true
		end
	end
	return false
end

---Returns whether the route leading out of the current step can be set now.
---If the train stops on the current step's track, the route is set only when the train is standing there
---and the departure time is less than `DEPARTURE_LEAD` seconds away. Otherwise, it can be set right away.
---Returns the reason as the second value if the route cannot be set yet, and the status of the train for the client as the third one
---(see `:setStatus()`).
---@return boolean, string?, {reason: TrainWaitReason, by: string?, time: Time?}?
function DispatcherTrain:isStepReady()
	local step = self.steps[self.step]
	-- The route from the exit is for the first train coming through it, which the scan of the exit sees.
	-- Another train may be in front of this one, and it would take the route.
	if self.step == 1 and self.approachExit and not self.entered and not self.seenApproaching then
		return false, string.format("another train is in front of it at exit %s", self.approachExit), {reason = TrainWaitReason.TRAIN_IN_FRONT}
	end
	if step.hold then
		local held, reason = self:isHeld(step.hold)
		if held then
			return false, reason, {reason = TrainWaitReason.LETS_PASS, by = step.hold.by}
		end
	end
	local entry = step.entry
	local track = step.tile:getTrack()
	if step.reverses and not (track and self:isOnTrack(track)) then
		-- The way back from there starts behind the train, so it is set once the train is there, see `:changeCabIfNeeded()`.
		return false, string.format("waiting for the train to arrive at %s to change its direction", tostring(entry and entry.name)), {reason = TrainWaitReason.ARRIVING, by = entry and entry.name}
	end
	if not entry or not ServerTimetable.waitsForDeparture(self.timetable, entry) then
		return true
	end
	if not track or not self:isOnTrack(track) then
		return false, string.format("waiting for the train to arrive at %s", entry.name), {reason = TrainWaitReason.ARRIVING, by = entry.name}
	end
	if _CurrentTime:getInt() < entry.departure:getInt() - DEPARTURE_LEAD then
		return false, string.format("waiting for the departure from %s at %s", entry.name, entry.departure:str()), {reason = TrainWaitReason.DEPARTURE, time = entry.departure}
	end
	return true
end

---Returns whether this train goes on from the given track by the current step of its plan, and has been waited for to arrive there,
---as told the last time it has been dispatched (see `:isStepReady()`).
---@param trackID string The track ID.
---@return boolean
function DispatcherTrain:isExpectedOn(trackID)
	return self.status ~= nil and self.status.reason == TrainWaitReason.ARRIVING and self.steps[self.step].tile.trackID == trackID
end

---Returns the time by which this train should be dispatched, as `Time:getInt()`: its next departure, or its next arrival if it is not stopping yet.
---Used to dispatch the trains which depart earlier first. Returns `math.huge` if there is no such time.
---@return number
function DispatcherTrain:getPriorityTime()
	for i = self.step, #self.steps do
		local entry = self.steps[i].entry
		local time = entry and (entry.departure or entry.arrival)
		if time then
			return time:getInt()
		end
	end
	return math.huge
end

---Sets what this dispatcher does with this train, or why the train does not get its next route, for the client (see `Dispatcher:sendStatuses()`).
---The time since when it has been so stays while the reason and the train, station, track or semaphore it names stay the same.
---@param reason TrainWaitReason The reason.
---@param by string|Message|nil The train, station, track or semaphore the reason names, if any, or why, e.g. why the train cannot go on.
---@param time Time? The time the reason gives, if any, e.g. the departure.
function DispatcherTrain:setStatus(reason, by, time)
	local status = self.status
	if status and status.reason == reason and status.by == by then
		status.time = time
		return
	end
	self.status = {reason = reason, by = by, time = time, since = _CurrentTime:getInt()}
end

---Returns how the given tile is told to the client in the status of a train (see `:setStatus()`): the station and its track,
---e.g. `"Warszawa Rembertów\t3"` (see `Protocol.encodeStationTrack()`), the schematic an exit leads to, or the track.
---@param tile Tile The tile.
---@return string
function DispatcherTrain.getPlaceText(tile)
	local name = tile.stationName
	if name then
		return Protocol.encodeStationTrack(name, tile.stationTrack)
	end
	return tostring(tile.warp or tile.trackID)
end

---Dispatches as many steps of this train as possible.
function DispatcherTrain:dispatch()
	local parking = _Obj:getParking(self.timetable.id)
	if parking then
		-- The train is parked, or going there or back, and the parking sets its own routes.
		_Log.write(string.format("Train %s not dispatched: it is parked during its layover", self.timetable.id), Severity.INFO)
		self:setStatus(TrainWaitReason.PARKED, parking:getParkingTrack(), parking.backAt)
		return
	end
	if _Obj:holdsForTrainShunting(self.timetable) then
		-- It shunts with its own locomotive at its stop, which sets its own routes, see `TrainShunting`.
		_Log.write(string.format("Train %s not dispatched: it shunts with its own locomotive", self.timetable.id), Severity.INFO)
		self:setStatus(TrainWaitReason.TRAIN_SHUNTING)
		return
	end
	local shunting = _Obj:getShuntingHold(self.timetable.id)
	if shunting then
		-- A shunting locomotive brings the cars to the train, see `ShuntingProgram`.
		_Log.write(string.format("Train %s not dispatched: it waits for the cars brought by %s", self.timetable.id, shunting), Severity.INFO)
		self:setStatus(TrainWaitReason.SHUNTING, shunting)
		return
	end
	if _Obj:getRunAround(self.timetable.id) then
		-- The locomotive is running around the train, and the run-around sets its own routes.
		_Log.write(string.format("Train %s not dispatched: its locomotive is running around it", self.timetable.id), Severity.INFO)
		self:setStatus(TrainWaitReason.RUN_AROUND)
		return
	end
	if self.runAroundOn then
		-- It stands the wrong way: its locomotive is to be run around it first.
		self:startRunAround()
		return
	end
	_Log.write(string.format("Dispatching train %s", self.timetable.id), Severity.INFO)
	self:setPendingRoutes()
	for i = 1, 10 do
		local completed = self:dispatchStep()
		if not completed then
			break
		end
	end
end

---Dispatches the next step of this train: whether it may start (see `:mayStartStep()`), the route out of it (see `:chooseRoute()`),
---and the way out of the schematic, if that route leads there (see `:dispatchWithoutRoute()`, `:mayGoOntoLine()`).
---Returns `true` if the step has been completed, `false` if all steps have been dispatched already or the step has not been fully completed.
---@return boolean
function DispatcherTrain:dispatchStep()
	_Log.write(string.format("Dispatching step for train %s", self.timetable.id), Severity.INFO)
	if self.step == #self.steps then
		self:showLastStepStatus()
		return false
	end
	local resumeTile = self:getResumeTile()
	local skipped = not resumeTile and self:skipStepEnteredWithoutRoute()
	if skipped then
		return true
	end
	if not self:mayStartStep(resumeTile) then
		return false
	end
	local route, waiting = self:chooseRoute(resumeTile)
	if waiting then
		return false
	end
	-- The next step may have been replaced, see `:replaceTakenSideTrack()`.
	local nextStep = self.steps[self.step + 1]
	local leavingFirst = route and self:leavesWayFirst(route)
	if leavingFirst then
		return false
	end
	if not route then
		self:dispatchWithoutRoute(resumeTile, nextStep)
		return false
	end
	if nextStep.tile.warpID and not self:mayGoOntoLine(route, nextStep.tile) then
		return false
	end
	return self:dispatchRoute(route)
end

---Shows the status of this train which has been fully dispatched through this schematic: the normal state of a train on its last step.
---@private
function DispatcherTrain:showLastStepStatus()
	_Log.write(string.format("Train %s has reached its last step", self.timetable.id), Severity.INFO)
	local timetable = self.timetable
	if self.cannotGoOn then
		self:setStatus(TrainWaitReason.CANNOT_GO_ON, self.cannotGoOn)
	elseif ReturnTimetables.hasNext(timetable) and timetable:isFinished() and not _Obj.returnTimetables:isDone(timetable) then
		self:setStatus(TrainWaitReason.RETURN_PENDING, nil, ReturnTimetables.predictStart(timetable))
	else
		self:setStatus(TrainWaitReason.ROUTES_SET)
	end
end

---Returns the semaphore the route of the current step is continued from, as a part of it has been set already, or `nil` if the step
---starts from its beginning. A semaphore which is gone is forgotten, and the step starts over.
---@private
---@return Tile?
function DispatcherTrain:getResumeTile()
	local step = self.steps[self.step]
	local resumeTile = step.resumeSemaphore and self.schematic.index:getSemaphore(step.resumeSemaphore)
	if step.resumeSemaphore and not resumeTile then
		_Log.write(string.format("Semaphore %s to continue the route of train %s from is gone, starting the step over", step.resumeSemaphore, self.timetable.id), Severity.ERROR)
		step.resumeSemaphore = nil
	end
	return resumeTile or nil
end

---Returns whether the current step of this train may start: whether it lets a faster train pass has been decided (see `:decideOvertaking()`),
---its cab has been changed if needed (see `:changeCabIfNeeded()`), and it is ready to go (see `:isStepReady()`). If part of the route has been
---set already, the departure has been allowed, so only the overtaking is checked. Shows the status of the train if it may not.
---@private
---@param resumeTile Tile? The semaphore the route is continued from, see `:getResumeTile()`.
---@return boolean
function DispatcherTrain:mayStartStep(resumeTile)
	local id = self.timetable.id
	if self.step == 1 then
		local decided, reason = self:decideOvertaking()
		if not decided then
			_Log.write(string.format("Train %s not dispatched further: %s", id, reason), Severity.INFO)
			self:setStatus(TrainWaitReason.OVERTAKING_LATER)
			return false
		end
	end
	if resumeTile then
		return true
	end
	self:followArrivalOnOtherTrack()
	local turned, turnReason = self:changeCabIfNeeded()
	if not turned then
		_Log.write(string.format("Train %s not dispatched further: %s", id, turnReason), Severity.INFO)
		local left = _Obj.trainTracker:getCabChangeLeft(id)
		if left then
			self:setStatus(TrainWaitReason.CAB_CHANGE, nil, _CurrentTime + left)
		elseif self.runAroundOn or self.steps[self.step].runAroundRetryAt then
			-- Its locomotive is to be run around it, see `:startRunAround()`, `:turnAtStation()`.
			self:setStatus(TrainWaitReason.RUN_AROUND)
		elseif self.waitsToStand then
			-- Nothing is wrong: the cab is changed once it stands.
		else
			self:setStatus(TrainWaitReason.CAB_PROBLEM)
		end
		return false
	end
	local ready, reason, status = self:isStepReady()
	if not ready then
		_Log.write(string.format("Train %s not dispatched further: %s", id, reason), Severity.INFO)
		if status then
			self:setStatus(status.reason, status.by, status.time)
		end
		return false
	end
	return true
end

---Returns the route out of the current step of this train to the track of the next one, or `nil` if none is free. A side track taken since it
---was picked is replaced, and so is a taken track of a stop, by another track of that station (see `:findRouteToAlternativeTrack()`).
---A slower route than the best one is taken only if the train may not wait for the best one (see `:mayTakeWorseWay()`).
---Returns `true` as the second value if the train waits for its track or its best route, with its status shown, as nothing is to be dispatched.
---@private
---@param resumeTile Tile? The semaphore the route is continued from, see `:getResumeTile()`.
---@return Route?, boolean
function DispatcherTrain:chooseRoute(resumeTile)
	local id = self.timetable.id
	-- In a plan of more than one step, each step has a track, see `:plan()`.
	local step = self.steps[self.step]
	local nextStep = self.steps[self.step + 1]
	if nextStep.hold and not nextStep.entry and not nextStep.park and not resumeTile and self:isTrackTaken(nextStep.tile) then
		-- The side track to wait on for a faster train has been taken since it was picked.
		self:replaceTakenSideTrack()
		if self.steps[self.step].hold then
			-- The train waits in front of the station now.
			self:setStatus(TrainWaitReason.LETS_PASS, self.steps[self.step].hold.by)
			return nil, true
		end
		nextStep = self.steps[self.step + 1]
	end
	if nextStep.park and not resumeTile and self:isTrackTaken(nextStep.tile) then
		-- The side track has been taken since the plan was made: another one may be free.
		nextStep.tile = self:getSideTrackTile(step.tile, nil) or nextStep.tile
	end
	if nextStep.entry and self:isTrackTaken(nextStep.tile) then
		-- The train is not held by another one standing on its track, if another track of that station is free.
		local allowed, reason = self:mayTakeWorseWay(resumeTile, nextStep.tile)
		if not allowed then
			_Log.write(string.format("Train %s waits for track %s of station %s: %s", id, tostring(nextStep.tile.stationTrack), nextStep.entry.name, reason), Severity.INFO)
			self:setStatus(TrainWaitReason.TRACK_TAKEN, DispatcherTrain.getPlaceText(nextStep.tile))
			return nil, true
		end
		return self:findRouteToAlternativeTrack(resumeTile, self.step + 1), false
	end
	local route = self:findRoute(resumeTile, nextStep.tile)
	local best = route and self:findRoute(resumeTile, nextStep.tile, true)
	if route and best and route:getSpeed() < best:getSpeed() then
		local allowed, reason, passing = self:mayTakeWorseWay(resumeTile, nextStep.tile, best)
		if not allowed then
			_Log.write(string.format("Train %s waits for its best route to %s: %s", id, nextStep.tile:getLocation(), reason), Severity.INFO)
			self:setStatus(TrainWaitReason.BEST_ROUTE, passing)
			return nil, true
		end
		_Log.write(string.format("Train %s takes a slower route to %s, as the best one is taken", id, nextStep.tile:getLocation()), Severity.INFO)
	end
	return route, false
end

---Executed when no route out of the current step of this train is free. If the next step is an exit, only the way out of the schematic
---may be taken, e.g. the block section behind the exit semaphore by the train in front: the train comes in up to that semaphore
---and waits there, rather than in front of the station, if it may wait there (see `:mayWaitAt()`). Otherwise, its status is shown.
---@private
---@param resumeTile Tile? The semaphore the route is continued from, see `:getResumeTile()`.
---@param nextStep TrainStep The next step.
function DispatcherTrain:dispatchWithoutRoute(resumeTile, nextStep)
	local id = self.timetable.id
	if nextStep.tile.warpID then
		-- The way out may be taken by a train coming the other way along the line: this train waits for the line all the same.
		self:waitForLine(nextStep.tile, true)
		local partial = self:findRouteUpToLastSemaphore(resumeTile, nextStep.tile)
		if partial then
			local leavingFirst = self:leavesWayFirst(partial)
			-- The train may wait long there, e.g. until it is let onto a single track: not on a track a more important train needs.
			local mayWait = not leavingFirst and self:mayWaitAt(partial)
			if mayWait then
				self:setStatus(TrainWaitReason.NO_ROUTE, DispatcherTrain.getPlaceText(nextStep.tile))
				self:dispatchRoute(partial, "the way on from there is taken")
			end
			return
		end
	end
	-- The train has not been shown its way, so whether it lets a faster train pass is decided again, as that train comes nearer meanwhile.
	if self.step == 1 and not self.routesSet and not self:isWaitingForOthers() then
		self.overtakingDecided = false
	end
	_Log.write(string.format("Train %s not dispatched further: no route to %s is free", id, nextStep.tile:getLocation()), Severity.INFO)
	-- The track of its stop is taken, and no other one of that station is free, see `:findRouteToAlternativeTrack()`.
	local trackTaken = nextStep.entry ~= nil and self:isTrackTaken(nextStep.tile)
	self:setStatus(trackTaken and TrainWaitReason.TRACK_TAKEN or TrainWaitReason.NO_ROUTE, DispatcherTrain.getPlaceText(nextStep.tile))
end

---Returns whether this train may go onto the line behind the given exit, which the given route leads to (see `:letOntoLine()`).
---If it may not, the train comes up to the exit semaphore and waits there, rather than in front of the station, if it may wait there
---(see `:mayWaitAt()`), and its status is shown.
---@private
---@param route Route The route to the exit.
---@param exitTile Tile The exit.
---@return boolean
function DispatcherTrain:mayGoOntoLine(route, exitTile)
	local letIn, reason, lineID = self:letOntoLine(exitTile)
	if letIn then
		return true
	end
	self:setStatus(TrainWaitReason.LINE, lineID)
	local part = route:withoutLast()
	local mayWait = part and self:mayWaitAt(part)
	if mayWait then
		self:dispatchRoute(assert(part), reason)
	elseif not part then
		_Log.write(string.format("Train %s not dispatched further: %s", self.timetable.id, tostring(reason)), Severity.INFO)
	end
	return false
end

---Returns whether this train fits on the track of the given tile: it is at least `FIT_MARGIN` meters longer than the train
---(see `TrainTracker:getLength()`, `MapIndex:getTrackLength()`). A train or a track whose length is not known is taken to fit.
---@param tile Tile The tile.
---@return boolean
function DispatcherTrain:fitsOn(tile)
	local trainLength = _Obj.trainTracker:getLength(self.timetable.id)
	local trackLength = trainLength and tile.trackID and _MapIndex:getTrackLength(tile.trackID)
	return not trackLength or trainLength + FIT_MARGIN <= trackLength
end

---Tells the client when this train does not fit on the track of the given timetable entry (see `:fitsOn()`), on which it was to stop,
---and stops on the track of the given tile instead, or when it fits on no track of that station, and stops on that track all the same.
---@private
---@param entry TimetableEntry The timetable entry.
---@param stationTile Tile The tile of the track the train stops on.
function DispatcherTrain:reportTrackLength(entry, stationTile)
	local id = self.timetable.id
	local trainLength = _Obj.trainTracker:getLength(id)
	local planned = self.schematic.index:getStationTile(entry.name, entry.track)
	local message = nil
	if not self:fitsOn(stationTile) then
		message = Message("train.fitsNowhere", {train = id, length = math.floor(trainLength or 0), station = entry.name,
			track = tostring(stationTile.stationTrack), trackLength = math.floor(_MapIndex:getTrackLength(stationTile.trackID) or 0)})
	elseif planned and not _IsSameTrack(planned, stationTile) and not self:fitsOn(planned) then
		message = Message("train.doesNotFit", {train = id, length = math.floor(trainLength or 0), planned = tostring(entry.track), station = entry.name,
			trackLength = math.floor(_MapIndex:getTrackLength(planned.trackID) or 0), track = tostring(stationTile.stationTrack)})
	end
	if message then
		_Com:notify(message, NotificationColor.ORANGE)
	end
end

---Sets the given route out of the current step, and moves on to the next step if it has been set whole.
---The route is set only up to its first semaphore which can show only the substitute signal (see `Semaphore:showsOnlySubstitute()`),
---until the front of the train is in front of that semaphore (see `:cutAtSubstitute()`), as the signal goes out after a while by itself.
---A route set in part goes on from the semaphore where the part ends (see `TrainStep.resumeSemaphore`): the one where the rest of the given
---route starts, if it is only a part of the route out of the step (see `Route.rest`).
---Returns whether the route has been set whole.
---@private
---@param route Route The route.
---@param reason string? Why the route is set only in part, for the log.
---@return boolean
function DispatcherTrain:dispatchRoute(route, reason)
	local id = self.timetable.id
	local step = self.steps[self.step]
	if not step.resumeSemaphore and self:hasPassedStart(route) then
		self:skipPassedStep(route)
		return true
	end
	local part, substitute = self:cutAtSubstitute(route, step)
	if substitute then
		reason = string.format("%s can show only a substitute signal, which is lit when the train is in front of it", substitute)
		self:setStatus(TrainWaitReason.SUBSTITUTE, substitute)
	end
	if part:count() == 0 then
		_Log.write(string.format("Train %s not dispatched further: %s", id, tostring(reason)), Severity.INFO)
		return false
	end
	local success, dispatched, problem = self.schematic:setRoute(part)
	if not success and dispatched == 0 then
		_Log.write(string.format("Train %s not dispatched further: %s", id, problem and problem.text or "its route cannot be set"), Severity.INFO)
		local nextStep = self.steps[self.step + 1]
		self:setStatus(TrainWaitReason.NO_ROUTE, nextStep and DispatcherTrain.getPlaceText(nextStep.tile) or nil)
	end
	local completed = self:takeSetRoute(part, dispatched, part.rest)
	if completed then
		return true
	end
	if dispatched > 0 then
		_Log.write(string.format("Route of train %s set up to semaphore %s%s; the rest will be set from there", id, step.resumeSemaphore, reason and (", as " .. reason) or ""), Severity.INFO)
	end
	return false
end

---Notes that the given number of the first itineraries of the given route have been set for this train out of the given step (see `SetRoutes`).
---@private
---@param route Route The route.
---@param count integer How many of its itineraries have been set.
---@param stepIndex integer The step the route leads out of.
function DispatcherTrain:noteRoutes(route, count, stepIndex)
	for i = 1, count do
		local semaphoreID = route.itineraries[i].semaphore
		if semaphoreID then
			self.routesSet = true
			_Obj.setRoutes:note(semaphoreID, self.timetable.id, self.schematic, stepIndex)
		end
	end
end

---Takes the given route out of the current step, of which the given number of the first itineraries have been set, as the one of this train:
---goes on to the next step, if the whole route has been set and it leads there, or notes the semaphore where the rest starts
---(see `TrainStep.resumeSemaphore`). Nothing changes in the plan if none of them has been set. Returns whether it has gone on to the next step.
---@private
---@param route Route The route.
---@param count integer How many of its itineraries have been set.
---@param rest string? The semaphore the route goes on from after its end, or `nil` if it leads to the next step.
---@return boolean
function DispatcherTrain:takeSetRoute(route, count, rest)
	self:noteRoutes(route, count, self.step)
	local whole = count == route:count()
	if whole and not rest then
		self:completeStep()
		return true
	end
	if count > 0 then
		local step = self.steps[self.step]
		step.resumeSemaphore = whole and rest or route.itineraries[count + 1].semaphore
		step.resumeFrom = route:getLastTrackOf(count)
	end
	return false
end

---Makes the current step of this train done: goes on to the next one in its plan.
---@private
function DispatcherTrain:completeStep()
	local step = self.steps[self.step]
	step.resumeSemaphore, step.resumeFrom = nil, nil
	self.step = self.step + 1
end

---Returns the part of the given route out of the given step up to its first semaphore which can show only the substitute signal
---(see `Semaphore:showsOnlySubstitute()`), unless the front of the train is in front of that semaphore already, and that semaphore.
---The track in front of a semaphore is the last track of the part of the route before it, or the track the route starts from.
---Returns the whole route and `nil` if there is no such semaphore. The part has that semaphore as the one where the rest starts.
---@private
---@param route Route The route.
---@param step TrainStep The step the route leads out of.
---@return Route, string?
function DispatcherTrain:cutAtSubstitute(route, step)
	for i, itinerary in ipairs(route.itineraries) do
		local semaphore = _Obj:getSemaphore(itinerary.semaphore)
		if semaphore and semaphore:showsOnlySubstitute() then
			local before
			if i > 1 then
				before = route:getLastTrackOf(i - 1)
			else
				before = step.resumeSemaphore and step.resumeFrom or step.tile.trackID
			end
			if not before or not self:isFrontOn(before) then
				return route:upTo(i), itinerary.semaphore
			end
		end
	end
	return route, nil
end

---Returns whether the front of this train is on the given track: as the train tracker knows it, or if it does not know it,
---as this train is on that track.
---@private
---@param trackID string The track ID.
---@return boolean
function DispatcherTrain:isFrontOn(trackID)
	local head = self:getHead()
	if head then
		return head.track == trackID
	end
	local track = _Obj:getTrack(trackID)
	return track ~= nil and self:isOnTrack(track)
end

---Returns the part of the best route from the current step to the given tile (see `:findRoute()`) up to its last semaphore,
---if only the last part of it, from that semaphore on, cannot be set now, e.g. as the train in front is in the block section behind it.
---The part has the semaphore where the rest starts (see `Route.rest`). Returns `nil` otherwise, e.g. if the way into the station
---is taken too: a train is not let in to wait in the middle of the station.
---@private
---@param resumeTile Tile? The semaphore where the part of the route which has been set already ends, if any.
---@param tile Tile The tile to find the route to.
---@return Route?
function DispatcherTrain:findRouteUpToLastSemaphore(resumeTile, tile)
	local best = self:findRoute(resumeTile, tile, true)
	local count = best and best:count() or 0
	if not best or count < 2 or best.itineraries[count]:canBeDispatched() then
		return nil
	end
	for i = 1, count - 1 do
		if not best.itineraries[i]:canBeDispatched() then
			return nil
		end
	end
	return best:withoutLast()
end

---Returns the key of this train as the holder of the tracks the dispatcher holds (see `TrackHold`): its routes keep off the tracks held for others.
---@return string
function DispatcherTrain:getHolderKey()
	return TrackHold.getKey(TrackHoldHolder.TRAIN, self.timetable.id)
end

---Returns the route from the current step to the given tile, or `nil` if it cannot be set now.
---With `ignoreOccupied`, returns the best route, as if no track was occupied or reserved, or `nil` if there is none.
---@private
---@param resumeTile Tile? The semaphore where the part of the route which has been set already ends, if any.
---@param tile Tile The tile to find the route to.
---@param ignoreOccupied boolean? Whether the occupied and reserved tracks can be used.
---@return Route?
function DispatcherTrain:findRoute(resumeTile, tile, ignoreOccupied)
	if resumeTile then
		-- Part of the route has been set already, and the train may be on it. Its tracks are reserved or occupied by the train,
		-- so the rest is found from the semaphore where that part ends. It may take another way than the first attempt.
		local target = self.schematic:getPathTarget(tile.trackID, PathMode.TRAIN)
		return target and self.schematic:pathfindTiles(resumeTile, target, PathMode.TRAIN, ignoreOccupied, self:isElectric(), self:getHolderKey())
	end
	-- The path is planned on free tracks only, so that free detours are preferred over waiting for an occupied track.
	-- Prefer the semaphore in front of the train, and go backwards only where the train can change direction.
	-- `:plan()` leaves no step without a track in a plan of more than one step.
	local trackID = assert(self.steps[self.step].tile.trackID, string.format("Step %s of train %s has no track ID", self.step, self.timetable.id))
	return self.schematic:pathfind(trackID, tile.trackID, PathMode.TRAIN, ignoreOccupied, self:getHead(), self:canReverseOn(trackID), self:isElectric(), self:getHolderKey())
end

---Returns whether this train takes its power from the overhead line, so that its routes go only over electrified tracks
---(see `TrainTracker:isElectric()`). A train whose consist is not known is taken for one which does not.
---@return boolean
function DispatcherTrain:isElectric()
	return _Obj.trainTracker:isElectric(self.timetable.id) == true
end

---Returns whether this train may take a worse way than the best one to the given tile now: another station track, or a slower route.
---It may, if it is near the schematic (see `NEAR_SEMAPHORES`) and the best way will not be cleared soon by itself.
---The best way is cleared soon if it is taken only by trains passing through it: their fronts are on other tracks.
---They are waited for up to `PASSING_WAIT` seconds. A track reserved for a route, or a train standing on it, does not clear soon.
---Returns the reason as the second value if the train may not take a worse way, and the train clearing the best way as the third one, if any.
---@private
---@param resumeTile Tile? The semaphore where the part of the route which has been set already ends, if any.
---@param tile Tile The tile of the next step.
---@param best Route? The best route to that tile, if it has been found already.
---@return boolean, string?, string?
function DispatcherTrain:mayTakeWorseWay(resumeTile, tile, best)
	local step = self.steps[self.step]
	local near, reason = self:isNear()
	if not near then
		step.waitingSince = nil
		return false, reason
	end
	best = best or self:findRoute(resumeTile, tile, true)
	local passing = best and self:getPassingTrain(best)
	if not passing then
		step.waitingSince = nil
		return true
	end
	local now = _CurrentTime:getInt()
	step.waitingSince = step.waitingSince or now
	if now - step.waitingSince >= PASSING_WAIT then
		_Log.write(string.format("Train %s does not wait for %s to clear its best way any longer", self.timetable.id, passing), Severity.INFO)
		return true
	end
	return false, string.format("%s is clearing the best way", passing), passing
end

---Returns the train of this schematic which needs a track of the given route of this train first, and when it is expected to leave:
--- - if this train is still coming, a train which leaves before this one comes in, by `CLEARING_TIME` and `CLEARING_MARGIN` at least,
---   so that it clears that track in time, see `:getComingTime()`. The route is set as late as this only while such a train waits,
---   so a train which gets ready later than expected may still leave first;
--- - if this train stands on this schematic, a more important train (see `Timetable:getPriority()`) which leaves within `STANDING_LOOKAHEAD`,
---   e.g. a passenger train about to turn around, so that a freight train waiting there does not take its way out just before it.
---The trains leaving are:
--- - the ones standing here, ready to leave at their departure times, on their next routes;
--- - for a train coming in, also the ones busy at their stops here (see `:isBusyAtStop()`). How long they are busy yet is not known,
---   but the train coming in waits for them only as long as it is not held up itself;
--- - the ones whose timetables end here and which turn around (see `ReturnTimetables`), once they come in, at their expected
---   return departures (see `ReturnTimetables.predictStart()`), on their ways back out, see `:getReturnExit()`.
---The trains which wait to let this one pass do not count (see `:getTrainsWaitingForThis()`). Returns `nil` if no train leaves first,
---or this train is coming but its distance is not known.
---@private
---@param route Route The route of this train.
---@return string?, Time?
function DispatcherTrain:getTrainLeavingFirst(route)
	-- The latest time a train leaving counts, and how important it must be at least.
	local latest, priority
	if self.entered then
		latest, priority = _CurrentTime:getInt() + STANDING_LOOKAHEAD, self.timetable:getPriority() + 1
	elseif self.approachExit then
		local coming = self:getComingTime()
		if not coming then
			return nil
		end
		latest = _CurrentTime:getInt() + coming - CLEARING_TIME - CLEARING_MARGIN
	else
		return nil
	end
	local tracks = nil
	local waiting = self:getTrainsWaitingForThis()
	local dispatcher = self.schematic.dispatcher
	for i, id in ipairs(_Utils.tableGetSortedKeys(dispatcher.trains)) do
		local other = dispatcher.trains[id]
		if other ~= self and not waiting[id] and (not priority or other.timetable:getPriority() >= priority) then
			local way, departure = other:getWayLeaving(not self.entered)
			-- A train late leaves now.
			local leaves = departure and (departure:getInt() > _CurrentTime:getInt() and departure or _CurrentTime)
			if way and leaves and leaves:getInt() <= latest then
				tracks = tracks or route:getTracks()
				for trackID, _ in pairs(way:getTracks()) do
					if tracks[trackID] then
						return id, leaves
					end
				end
			end
		end
	end
	return nil
end

---Returns in how many seconds this train, still coming, gets to its entrance semaphore at the earliest: after its running time from where it is
---(see `TrainWays.getDistanceToEntrance()`, `Overtaking.KM_PER_SEMAPHORE`) and the time it stands at the stations before this schematic
---(see `Overtaking.getStoppingTime()`), and not before it departs from the last of these stations it waits at for its departure
---(see `ServerTimetable.waitsForDeparture()`): it runs slower than its maximum speed, which its running time is counted by, most of all between
---stops close to each other. Returns `nil` if its distance is not known.
---@private
---@return number?
function DispatcherTrain:getComingTime()
	local exitIn = assert(self.approachExit)
	local distance = TrainWays.getDistanceToEntrance(self.timetable, self.schematic, exitIn)
	if not distance then
		return nil
	end
	local time = Overtaking.getRunningTime(self.timetable, (distance + 1) * Overtaking.KM_PER_SEMAPHORE)
	local before = TrainWays.getSchematicsBefore(self.timetable, self.schematic, exitIn)
	if not before then
		return time
	end
	local schematics = {}
	for schematic, _ in pairs(before) do
		table.insert(schematics, schematic)
	end
	time = time + Overtaking.getStoppingTime(self.timetable, schematics)
	for i, entry in ipairs(self.timetable.stations) do
		if not entry.departureAct and ServerTimetable.waitsForDeparture(self.timetable, entry) and before[_MapIndex:getSchematicForStation(entry.name)] then
			time = math.max(time, entry.departure:getInt() - _CurrentTime:getInt())
		end
	end
	return time
end

---Returns whether this train stands at its stop here and cannot leave yet, as it shunts with its own locomotive (see `TrainShunting`),
---its locomotive is running around it (see `RunAround`), or its driver is changing the cab (see `TrainTracker:getCabChangeLeft()`), e.g. after
---that. Its front may be on any track then, or at the other end than the one it leaves by. The train may have been planned only now, after
---its locomotive has come back, so it may not be known yet as one which has entered.
---@return boolean
function DispatcherTrain:isBusyAtStop()
	if not self.steps[self.step].entry or not (self.entered or self:isOnSchematic()) then
		return false
	end
	local id = self.timetable.id
	return _Obj:getRunAround(id) ~= nil or _Obj:holdsForTrainShunting(self.timetable) or _Obj.trainTracker:getCabChangeLeft(id) ~= nil
end

---Returns the route this train, standing on this schematic, leaves by next, and its departure time: its next route (see `:findRoute()`)
---at the departure from its current stop, or now if it does not stop; or, if its timetable ends here and it turns around
---(see `ReturnTimetables`), once its route onto its final track has been set, the way back from its final track out through the exit of its return (see `:getReturnExit()`), at its expected
---return departure.
---Returns `nil` if this train does not stand here, has left already, or cannot leave now anyway: its way is not free (but for the way back of
---a train coming in, which still takes it itself), or the blockade behind
---its exit would not let it on (see `LineTraffic:canEnter()`), e.g. as the train coming in by that way is on it, so that the two trains
---do not wait for each other.
---@private
---@param busyToo boolean Whether this train counts by its best way out while it is busy at its stop (see `:isBusyAtStop()`), wherever its
---locomotive is, and whether that way is free or not.
---@return Route?, Time?
function DispatcherTrain:getWayLeaving(busyToo)
	local timetable = self.timetable
	if self.step == #self.steps then
		-- A train turning around here counts once it comes in: its route onto its final track has been set.
		if not self.routesSet and not self.entered then
			return nil
		end
		local final = self.steps[#self.steps]
		if not (final.entry and final.tile.trackID and ReturnTimetables.hasNext(timetable)) or _Obj.returnTimetables:isDone(timetable) then
			return nil
		end
		local exitID = self:getReturnExit()
		local exitTile = exitID and self.schematic.index:getExit(exitID)
		if not (exitTile and exitTile.trackID) then
			return nil
		end
		if not DispatcherTrain.canLeaveThrough(exitTile) then
			return nil
		end
		-- As if no track was taken, as the train coming in still takes the tracks of its way back itself.
		local way = self.schematic:pathfind(final.tile.trackID, exitTile.trackID, PathMode.TRAIN, true)
		return way, way and ReturnTimetables.predictStart(timetable)
	end
	local step = self.steps[self.step]
	local nextTile = self.steps[self.step + 1].tile
	if nextTile.warpID and not DispatcherTrain.canLeaveThrough(nextTile) then
		return nil
	end
	if busyToo and self:isBusyAtStop() then
		-- As if no track was taken, and by any semaphore, as its locomotive may be anywhere on the station.
		local way = self.schematic:pathfind(step.tile.trackID, nextTile.trackID, PathMode.TRAIN, true, nil, nil, self:isElectric())
		return way, way and assert(step.entry).departure
	end
	local track = step.tile:getTrack()
	if not track or not self:isOnTrack(track) then
		return nil
	end
	local resumeTile = step.resumeSemaphore and self.schematic.index:getSemaphore(step.resumeSemaphore)
	local way = self:findRoute(resumeTile, nextTile)
	return way, way and (step.entry and step.entry.departure or _CurrentTime)
end

---Returns the exit this train, whose timetable ends here, leaves this schematic through on its return timetable (see `ReturnTimetables.preview()`):
---on a double-track line, the track of the other direction than it has come by. Returns `nil` if there is none, e.g. as the way back cannot be found.
---It is found once, as the way back does not change while the train stands here.
---@private
---@return string?
function DispatcherTrain:getReturnExit()
	if self.returnExit == nil then
		local path = TrainWays.getMapPath(ReturnTimetables.preview(self.timetable), self.schematic, nil)
		self.returnExit = path and path[1].exitOut or false
	end
	return self.returnExit or nil
end

---Returns whether a train could go out through the given exit now as far as the blockade behind it goes (see `LineTraffic:canEnter()`),
---or `true` if there is none.
---@private
---@param exitTile Tile The exit tile.
---@return boolean
function DispatcherTrain.canLeaveThrough(exitTile)
	local blockade, direction = _MapIndex:getBlockadeEntry(exitTile.trackID)
	return not (blockade and direction) or _Obj.lineTraffic:canEnter(blockade, direction)
end

---Returns whether this train, which is to wait on this station for its way out (see `:letOntoLine()`), maybe for long, e.g. until it is let
---onto a single track, may wait at the end of the given part of its route, up to the semaphore where its way out starts.
---A train which stops here waits on its track, and so does a train on a track which no more important train will need soon
---(see `:getTrainNeedingTrack()`, `Timetable:getPriority()`), and, for a train which carries no passengers (the lowest priority, e.g. a freight
---train), one without a platform, as it may keep it from the passenger trains for long. Otherwise the train is to wait
---on a side track (see `:getSideTrackTile()`), which is put in its plan before its way out (see `TrainStep.waitsForLine`), or, if there is
---none, in front of the station, so that it does not keep a platform from the trains stopping here while it waits, maybe for long,
---e.g. for a single track. Returns `false` in these cases, as the given part is not set then.
---@private
---@param part Route The part of the route of this train, up to the semaphore where its way out starts.
---@return boolean
function DispatcherTrain:mayWaitAt(part)
	local step, nextStep = self.steps[self.step], self.steps[self.step + 1]
	if step.entry or nextStep.entry or nextStep.waitsForLine or step.waitsForLine then
		return true
	end
	local trackID = part:getLastTrackOf(part:count())
	local reason = trackID and self:getWaitingProblem(trackID)
	if not reason then
		return true
	end
	local side = self:getSideTrackTile(step.tile, nextStep.tile)
	if side and not self:getWaitingProblem(side.trackID) then
		table.insert(self.steps, self.step + 1, {tile = side, waitsForLine = true})
		_Log.write(string.format("Train %s waits for its way out on track %s of %s, not on track %s, which %s", self.timetable.id, tostring(side.stationTrack), self.schematic.name, trackID, reason), Severity.INFO)
	else
		_Log.write(string.format("Train %s not dispatched further: it waits for its way out in front of the station, as track %s, where it would wait, %s, and no side track is free", self.timetable.id, trackID, reason), Severity.INFO)
		self:setStatus(TrainWaitReason.WAITS_IN_FRONT)
	end
	return false
end

---Returns why this train should not wait long on the given track, see `:mayWaitAt()`, e.g. "has a platform", or `nil` if it may: a more important
---train will need it soon (see `:getTrainNeedingTrack()`, `Timetable:getPriority()`), or this train carries no passengers and the track has a platform.
---@private
---@param trackID string The track ID.
---@param schematic Schematic? The schematic of the track, if it is not the one of this train.
---@return string?
function DispatcherTrain:getWaitingProblem(trackID, schematic)
	local priority = self.timetable:getPriority()
	local other = self:getTrainNeedingTrack(trackID, schematic)
	local otherTimetable = other and _Obj:getTimetable(other)
	if other and (not otherTimetable or otherTimetable:getPriority() > priority) then
		return string.format("is needed by %s", other)
	end
	if priority < PASSENGER_PRIORITY and self:hasPlatform(trackID, schematic) then
		return "has a platform"
	end
	return nil
end

---Returns whether the given track is a track of a station with a platform.
---@private
---@param trackID string The track ID.
---@param schematic Schematic? The schematic of the track, if it is not the one of this train.
---@return boolean
function DispatcherTrain:hasPlatform(trackID, schematic)
	for i, track in ipairs((schematic or self.schematic).index:getStationTracks()) do
		if track.tile.trackID == trackID and track.platform then
			return true
		end
	end
	return false
end

---Returns whether this train does not get the given route now, as another train leaves by it first (see `:getTrainLeavingFirst()`),
---and logs it if so.
---@private
---@param route Route The route of this train.
---@return boolean
function DispatcherTrain:leavesWayFirst(route)
	local other, departure = self:getTrainLeavingFirst(route)
	if not other then
		return false
	end
	_Log.write(string.format("Train %s not dispatched further: %s needs its way out first, at %s", self.timetable.id, other, assert(departure):str()), Severity.INFO)
	self:setStatus(TrainWaitReason.LEAVING_FIRST, other)
	return true
end

---Returns whether this train is on this schematic, or has at most `NEAR_SEMAPHORES` semaphores left to its entrance semaphore, including it.
---An approaching train whose distance cannot be measured, e.g. because the switches of the station before do not lead its way yet, is not near.
---Returns the reason as the second value if the train is not near.
---@private
---@return boolean, string?
function DispatcherTrain:isNear()
	if not self.approachExit or self.entered or self.step > 1 then
		return true
	end
	local distance = TrainWays.getDistanceToEntrance(self.timetable, self.schematic, self.approachExit)
	if not distance then
		return false, "the distance of the train is not known"
	end
	if distance + 1 > NEAR_SEMAPHORES then
		return false, string.format("the train is still %s semaphores away", distance + 1)
	end
	return true
end

---Returns the timetable ID of a train passing through the given route, if the route is taken only by trains passing through it.
---A train is passing through a track if its front is on another track. Returns `nil` if the route is taken by anything else,
---e.g. it is reserved, or a train whose front is not known or which stands on it, or if it is not taken at all.
---@private
---@param route Route The route.
---@return string?
function DispatcherTrain:getPassingTrain(route)
	local passing = nil
	for i, trackID in ipairs(route:getTrackList()) do
		local track = _Obj:getTrack(trackID)
		if track and _Obj:isOnRoute(track) then
			return nil
		end
		if track and track.occupied then
			local names = _Obj.trainTracker:getTrainsOnTrack(track)
			if #names == 0 then
				return nil
			end
			for k, name in ipairs(names) do
				if name ~= self.timetable.id then
					local head = _Obj.trainTracker:getHead(name)
					if not head or head.track == track.id then
						return nil
					end
					passing = name
				end
			end
		end
	end
	return passing
end

---Returns whether the track of the given tile is taken by something else than this train: occupied, reserved for another route,
---or held by the dispatcher for another move, e.g. the track cars are taken to by a shunting locomotive (see `TrackHolds`).
---@private
---@param tile Tile The tile of the track.
---@return boolean
function DispatcherTrain:isTrackTaken(tile)
	local track = tile:getTrack()
	if not track then
		return false
	end
	if track.reserved or TrackHold.isOthers(_Obj:getTrackHold(tile.trackID), self:getHolderKey()) then
		return true
	end
	if not track.occupied then
		return false
	end
	-- Wagons of no known train take it too.
	local names = _Obj.trainTracker:getTrainsOnTrack(track)
	return not (#names == 1 and names[1] == self.timetable.id)
end

---Looks for another track of the station of the given step, to which the route can be set now, and changes the step to that track.
---Returns the route to it, or `nil` if there is no such track.
---The track must lead to the next step. If the track of the step has a platform, the other track must have one too.
---The tracks drawn nearest to the track of the step are tried first, and the ones as near as each other in random order,
---which is the same for this train and station each time, so that the train does not go for another track on each try.
---@private
---@param resumeTile Tile? The semaphore where the part of the route which has been set already ends, if any.
---@param stepIndex integer The index of the step to be changed.
---@return Route?
function DispatcherTrain:findRouteToAlternativeTrack(resumeTile, stepIndex)
	local step = self.steps[stepIndex]
	local planned = step.tile
	local station = self.schematic.index.stations[step.entry.name]
	if not station then
		return nil
	end
	local needsPlatform = station.platforms[planned.stationTrack] ~= nil
	local following = self.steps[stepIndex + 1]
	local candidates = {}
	for i, track in ipairs(self.schematic.index:getStationTracks(step.entry.name)) do
		if not _IsSameTrack(track.tile, planned) and (not needsPlatform or track.platform) and self:fitsOn(track.tile) then
			table.insert(candidates, track.tile)
		end
	end
	_Random:derive("alternative_track", self.timetable.id, step.entry.name):shuffle(candidates)
	local order = {}
	for i, tile in ipairs(candidates) do
		-- A track another train will go over soon comes after the others, so that this train standing there does not hold it up
		-- or make it go round, see `:getTrainNeedingTrack()`.
		local needed = self:getTrainNeedingTrack(tile.trackID) ~= nil
		order[tile] = {needed = needed, distance = self.schematic.index:getTrackDistance(planned.trackID, tile.trackID), shuffled = i}
	end
	table.sort(candidates, function(a, b)
		if order[a].needed ~= order[b].needed then
			return order[b].needed
		end
		if order[a].distance ~= order[b].distance then
			return order[a].distance < order[b].distance
		end
		return order[a].shuffled < order[b].shuffled
	end)
	for i, tile in ipairs(candidates) do
		-- The track must lead to the next step, so that the rest of the plan still works.
		if not self:isTrackTaken(tile) and (not following or self.schematic:doesPathExist({tile, following.tile}, PathMode.TRAIN, nil, nil, self:isElectric())) then
			local route = self:findRoute(resumeTile, tile)
			if route then
				local message = Message("train.alternativeTrack", {train = self.timetable.id, planned = tostring(planned.stationTrack), station = step.entry.name, track = tostring(tile.stationTrack)})
				_Com:notify(message, NotificationColor.ORANGE)
				step.tile = tile
				return route
			end
		end
	end
	_Log.write(string.format("Train %s waits for track %s of station %s: no other track%s is free", self.timetable.id, tostring(planned.stationTrack), step.entry.name, needsPlatform and " with a platform" or ""), Severity.INFO)
	return nil
end

---Returns whether the front of this train has entered the first track of the given route since its plan has been made,
---i.e. the train has passed the semaphore the route starts from already.
---@private
---@param route Route The route.
---@return boolean
function DispatcherTrain:hasPassedStart(route)
	local first = route:getFirstTrack()
	return first ~= nil and _Obj.trainTracker:hasFrontEnteredSince(self.timetable.id, first, self.plannedChange)
end

---Makes the first step of this train done (see `:skipPassedStep()`) and returns `true`, if the train, coming into this schematic through an exit,
---has entered it by a route not set for this plan and passed the semaphore the best route out of that step starts from, e.g. by a route set
---by hand, or for its plan from before the plans have been made again (see `Dispatcher:forgetTrains()`). Otherwise the train would wait
---for a route behind it, which cannot be set while it is on its tracks.
---@private
---@return boolean
function DispatcherTrain:skipStepEnteredWithoutRoute()
	if self.step ~= 1 or not self.approachExit or not self.entered or self.steps[self.step].resumeSemaphore then
		return false
	end
	local best = self:findRoute(nil, self.steps[self.step + 1].tile, true)
	if not best or not self:hasPassedStart(best) then
		return false
	end
	self:skipPassedStep(best)
	return true
end

---Makes the current step of this train done, as the train has passed the semaphore the given route out of it starts from
---(see `:hasPassedStart()`): it has come into the next step otherwise, e.g. by a route set by hand or for its timetable issued earlier.
---A route behind it would only stop the other trains: where the train stops is followed, see `:followArrivalOnOtherTrack()`.
---@private
---@param route Route The route.
function DispatcherTrain:skipPassedStep(route)
	local message = Message("train.passedStart", {train = self.timetable.id, semaphore = tostring(route:getStartSemaphore())})
	_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
	self:completeStep()
end

---If this train has come onto another track of the station of its current step than the planned one, e.g. by a route set by hand
---or for its timetable issued earlier, makes that track the track of the step, so that the train departs from where it is.
---The front of the train must be on that track, and the best routes into the planned track must not go over it,
---so that a train going over another track of the station on its way is not taken for one which has come there.
---@private
function DispatcherTrain:followArrivalOnOtherTrack()
	local step = self.steps[self.step]
	local head = self:getHead()
	if self.step == 1 or not step.entry or not head or head.track == step.tile.trackID then
		return
	end
	local tile = nil
	for i, stationTrack in ipairs(self.schematic.index:getStationTracks(step.entry.name)) do
		if stationTrack.tile.trackID == head.track then
			tile = stationTrack.tile
		end
	end
	local track = step.tile:getTrack()
	if not tile or (track and self:isOnTrack(track)) then
		return
	end
	local previous = self.steps[self.step - 1].tile
	if previous.trackID and self:getRouteTracks(previous.trackID, step.tile.trackID)[head.track] then
		return
	end
	local message = Message("train.cameOntoOtherTrack", {train = self.timetable.id, track = tostring(tile.stationTrack), station = step.entry.name, planned = tostring(step.tile.stationTrack)})
	_Com:notify(message, NotificationColor.ORANGE)
	step.tile = tile
end

---Returns whether the given route out of the current step starts behind this train: from a semaphore which is not in front of it
---(see `Schematic:getPathStartTilesForTrain()`). Returns `false` if the direction of the train is not known or its front is not on the track
---of the step.
---@private
---@param route Route The route.
---@return boolean
function DispatcherTrain:startsBehind(route)
	local head = self:getHead()
	local trackID = self.steps[self.step].tile.trackID
	local trackInfo = trackID and self.schematic.index:getTrack(trackID)
	local start = route:getStartSemaphore()
	if not (head and head.dir and head.track == trackID and trackInfo and start) then
		return false
	end
	assert(trackID, "Track ID must exist!")
	for i, tile in ipairs(self.schematic:getPathStartTilesForTrain(trackID, trackInfo, PathMode.TRAIN, head, false)) do
		if tile.semaphoreID == start then
			return false
		end
	end
	return true
end

---Has the driver of this train change the cab when its way out of the current step starts behind it (see `:startsBehind()`), so that the train
---goes the other way: the driver gets `Change_direction`, and the route is not set until the driver has had the time to change the cab
---(see `TrainTracker:startCabChange()`), and only once the train has stood for `STAND_TIME` (see `TrainTracker:hasStood()`), as
---`waitsToStand` tells meanwhile. A cab change started before, e.g. for a train standing the wrong way (see `WrongWayTrains:update()`),
---is waited for too, so that the driver is not told to change the cab again. A train which no driver's cab leads the other way
---(see `TrainTracker:canReverse()`) gets its locomotive run around it instead, where it stops (see `:runAroundOnStep()`), as does one
---whose way starts in front of it, pushed by its locomotive (see `TrainTracker:canLead()`): this is where the dispatcher decides
---on a run-around, not the timetable. The way out is looked for as soon as the train stands on the track of the step, so that the cab
---is changed before the departure. Nothing is done if the cabs are not known. Returns whether the train may be dispatched on, and why not
---if it may not.
---@private
---@return boolean, string?
function DispatcherTrain:changeCabIfNeeded()
	local id = self.timetable.id
	local tracker = _Obj.trainTracker
	self.waitsToStand = false
	local left = tracker:getCabChangeLeft(id)
	if left then
		return false, string.format("its driver is changing the cab, %d s left", left)
	end
	local nextStep = self.steps[self.step + 1]
	local track = self.steps[self.step].tile:getTrack()
	if not nextStep or not track or tracker:canReverse(id) == nil or not self:isOnTrack(track) then
		return true
	end
	local turning, turnReason = self:turnAtStation(track)
	if turning then
		return false, turnReason
	end
	local best = self:findRoute(nil, nextStep.tile, true)
	if not best then
		return true
	end
	if not self:startsBehind(best) then
		-- Its way starts in front of it, but its locomotive pushes it, at its rear end: it is run around the train first, where it stops.
		if tracker:canLead(id) == false and self:runAroundOnStep("is pushed by its locomotive") then
			return false, "its locomotive pushes it, and is to be run around it"
		end
		return true
	end
	if tracker:canReverse(id) == false then
		-- Its way starts behind it, but no driver's cab leads it that way, e.g. at the station where it has turned around to its next
		-- timetable: its locomotive is run around it first, where it stops.
		if self:runAroundOnStep("goes back, and no driver's cab leads it that way") then
			return false, "its way starts behind it, and its locomotive is to be run around it"
		end
		return false, "its way starts behind it, but no driver's cab leads it that way"
	end
	local head = assert(self:getHead())
	if not tracker:hasStood(id, head.track, STAND_TIME) then
		self.waitsToStand = true
		return false, "it is to change the cab once it stands"
	end
	local sent, problem = TrainCommands.send(_Obj:assertGetTrack(head.track), "Change_direction", 0, 0, id)
	if not sent then
		return false, string.format("the cab cannot be changed: %s", tostring(problem))
	end
	local delay = tracker:startCabChange(id)
	_Log.write(string.format("Train %s changes its cab to go the other way, which takes %d s", id, delay), Severity.INFO)
	return false, string.format("its driver is changing the cab, %d s left", delay)
end

---Has the locomotive of this train run around it on the track of the current step (see `:startRunAround()`), if the train stops there
---and its locomotive may be run around it there (see `:mayRunAroundOn()`). Returns whether it is to be.
---@private
---@param why string Why, for the log, e.g. `"is pushed by its locomotive"`.
---@return boolean
function DispatcherTrain:runAroundOnStep(why)
	local tile = self.steps[self.step].tile
	local stops = self.step == 1 or self.steps[self.step].entry ~= nil
	if not stops or not self:mayRunAroundOn(tile) then
		return false
	end
	_Log.write(string.format("Train %s %s on %s: its locomotive is to be run around it", self.timetable.id, why, tostring(tile.trackID)), Severity.INFO)
	self.runAroundOn = tile.trackID
	self:startRunAround()
	return true
end

---Has the locomotive of this train, standing on the given track of the current step, where it changes its direction (see `TrainStep.reverses`,
---`ServerTimetable:turnsAt()`), run around it there, if the train cannot be driven from its rear end (see `TrainTracker:canReverse()`):
---the locomotive is uncoupled once the train stands (see `RunAround`). A train which can be, e.g. a multiple unit, has its driver change the cab
---instead, as anywhere its way starts behind it (see `:changeCabIfNeeded()`). Returns whether the train waits for the run-around, and why:
---also a train which needs a run-around which has not started, which the client has been told (see `Objects:startRunAround()`).
---@private
---@param track Track The track of the current step.
---@return boolean, string?
function DispatcherTrain:turnAtStation(track)
	local id = self.timetable.id
	local step = self.steps[self.step]
	local current = self.timetable.currentStation
	if not step.reverses or self.timetable.stations[current] ~= step.entry or not self.timetable:turnsAt(current) then
		return false
	end
	if _Obj.trainTracker:canReverse(id) ~= false or step.runAroundStarted and not _Obj:getRunAround(id) then
		return false
	end
	if not step.runAroundRetryAt then
		_Log.write(string.format("Train %s changes its direction at %s: its locomotive is run around it", id, step.entry.name), Severity.INFO)
	end
	self:tryRunAround(step, track)
	if _Obj:getRunAround(id) then
		return true, "its locomotive runs around it"
	end
	return true, string.format("its locomotive has to run around it on %s, but the run-around has not started", track.id)
end

---Returns whether any vehicle of this train is on any track of the schematic, also a wagon (see `TrainTracker:getTracks()`).
---@return boolean
function DispatcherTrain:isOnSchematic()
	return _Obj.trainTracker:isOnSchematic(self.timetable.id, self.schematic)
end

---Returns whether any vehicle of this train is on the given track, also a wagon (see `TrainTracker:getTracks()`).
---@param track Track The track.
---@return boolean
function DispatcherTrain:isOnTrack(track)
	return _Obj.trainTracker:isOnTrack(self.timetable.id, track)
end

---Updates what is known about where this train is: whether it has been on the schematic, and when it has been last seen approaching.
---@param approachingID string? The timetable ID of the train approaching the exit this train has been seen at, if any.
function DispatcherTrain:updatePresence(approachingID)
	self.entered = self.entered or self:isOnSchematic()
	self.seenApproaching = self.approachExit ~= nil and approachingID == self.timetable.id
	if self.seenApproaching then
		self.lastSeenApproaching = _CurrentTime:getInt()
	end
end

---Returns the stops of the given timetable at the stations of this schematic: the entries with an arrival time.
---@private
---@param timetable Timetable The timetable.
---@return TimetableEntry[]
function DispatcherTrain:getStopsHere(timetable)
	local stops = {}
	for i, entry in ipairs(timetable.stations) do
		if entry.arrival and self.schematic.index.stations[entry.name] then
			table.insert(stops, entry)
		end
	end
	return stops
end

---Takes in the given timetable of this train, issued again, if its plan still fits it, so that the train keeps its plan and the routes
---set for it: the timetable must have the same stops at the stations of this schematic, in the same order, and lead out of this schematic
---through the same exit (see `:getExitTile()`). The stops whose route has not been set yet go to the tracks of the new timetable,
---if they lead on. A train which cannot go on from this schematic (see `:planParking()`) is planned again, as it may go on now.
---Returns whether the timetable has been taken in. If it has not, the train is planned again, see `:getRemovalReason()`.
---@param timetable ServerTimetable The timetable issued again.
---@return boolean
function DispatcherTrain:adoptTimetable(timetable)
	local old = self.timetable
	local last = self.steps[#self.steps]
	if last.park then
		return false
	end
	-- The exit is found for the new timetable from where the plan has started, as when it has been made.
	self.timetable = timetable
	local exitTile, finalHere = self:getExitTile(self.steps[1].tile)
	self.timetable = old
	local plannedExit = last.tile.warpID and last.tile or nil
	if exitTile ~= plannedExit or not (exitTile or finalHere) then
		return false
	end
	local oldStops, newStops = self:getStopsHere(old), self:getStopsHere(timetable)
	if #oldStops ~= #newStops then
		return false
	end
	---@type table<TimetableEntry, TimetableEntry>
	local entries = {}
	for i, entry in ipairs(oldStops) do
		if newStops[i].name ~= entry.name then
			return false
		end
		entries[entry] = newStops[i]
	end
	for i, step in ipairs(self.steps) do
		if step.entry and not entries[step.entry] then
			return false
		end
	end
	-- The route into a step has been set once the train has moved on to it, or set in part from the step before.
	local firstUnset = self.step + (self.steps[self.step].resumeSemaphore and 2 or 1)
	for i, step in ipairs(self.steps) do
		local entry = step.entry and entries[step.entry]
		if entry and entry.track ~= step.entry.track and i >= firstUnset then
			self:moveStopToTrack(i, entry)
		end
		step.entry = entry or step.entry
	end
	self.timetable = timetable
	_Log.write(string.format("Train %s keeps its plan on schematic %s, as its timetable issued again has the same stops here", timetable.id, self.schematic.shortcut), Severity.INFO)
	return true
end

---Moves the given step of the plan of this train to the track of the given timetable entry, if that track leads on from the step before
---to the step after. Otherwise, the step stays where it is.
---@private
---@param index integer The index of the step.
---@param entry TimetableEntry The entry of the timetable issued again.
function DispatcherTrain:moveStopToTrack(index, entry)
	local step = self.steps[index]
	local tile = self.schematic.index:getStationTile(entry.name, entry.track)
	local tiles = {self.steps[index - 1].tile, tile, self.steps[index + 1] and self.steps[index + 1].tile}
	if tile and self.schematic:doesPathExist(tiles, PathMode.TRAIN, nil, nil, self:isElectric()) then
		_Log.write(string.format("Train %s goes to track %s of station %s, as its timetable issued again says", self.timetable.id, entry.track, entry.name), Severity.INFO)
		step.tile = tile
	else
		_Log.write(string.format("Track %s of station %s from the timetable issued again of train %s is missing or does not lead on, the train goes to track %s", tostring(entry.track), entry.name, self.timetable.id, tostring(step.tile.stationTrack)), Severity.ERROR)
	end
end

---Returns why this train should be removed from the dispatcher, or `nil` if it should stay.
---The second value is `true` if the train is removed before it could use all the routes planned for it.
---@return Message?, boolean?
function DispatcherTrain:getRemovalReason()
	local timetable = _Obj:getTimetable(self.timetable.id)
	if not timetable then
		return Message("removal.noTimetable"), true
	end
	if timetable ~= self.timetable then
		return Message("removal.reissued"), true
	end
	if timetable:isFinished() then
		-- A train which turns around here stays until it gets its return timetable, so that its way out is not taken meanwhile,
		-- see `:getTrainLeavingFirst()`.
		if ReturnTimetables.hasNext(timetable) and not _Obj.returnTimetables:isDone(timetable) and self:isOnSchematic() then
			return nil
		end
		return Message("removal.finished"), false
	end
	if self.entered then
		if not self:isOnSchematic() then
			if self:hasLeftScenery() then
				return Message("removal.leftScenery", {exit = tostring(self.steps[#self.steps].tile.warpID)}), false
			end
			-- On schematics where no route can be set (e.g. lines), the steps are never done, and that is not a problem.
			return Message("removal.leftSchematic"), self.step < #self.steps and self.routesSet
		end
	elseif self.approachExit and _CurrentTime:getInt() - assert(self.lastSeenApproaching) >= APPROACH_TIMEOUT then
		-- A train for which a route is still set may still come. It stays until it does or the route is canceled.
		if #self:getSemaphoresStillSet() == 0 and not self:isStillComing() then
			-- It is removed early only if some of its routes have been set: otherwise nothing has been dispatched for it, e.g. for a train
			-- which has turned out to go away from the schematic, or which has gone back for a while before coming again.
			return Message("removal.notApproaching", {exit = self.approachExit}), #self.steps > 1 and self.routesSet
		end
	end
end

---Returns whether this train has left the scenery: it has been on this schematic, is no longer on it, and has been dispatched out
---through an end of the scenery (see `Tile:isSceneryEnd()`), which was the last step of its plan. It has gone through the portal
---behind that end then, out of the simulation.
---@return boolean
function DispatcherTrain:hasLeftScenery()
	local last = self.steps[#self.steps]
	return self.entered and self.step == #self.steps and last ~= nil and last.tile:isSceneryEnd() and not self:isOnSchematic()
end

---Returns whether this train, out of sight of the scan of its exit, is known to be still coming through it:
---its front is known, it is still on some tracks, and its way leads into this schematic through that exit.
---@return boolean
function DispatcherTrain:isStillComing()
	local tracker = _Obj.trainTracker
	if not self.approachExit or not tracker:getHead(self.timetable.id) or #tracker:getTracks(self.timetable.id) == 0 then
		return false
	end
	return TrainWays.leadsInThrough(self.timetable, self.schematic, self.approachExit)
end

---Returns the semaphores of the routes set for this train and still to be passed (see `SetRoutes`), which still display a signal other than stop.
---@return string[]
function DispatcherTrain:getSemaphoresStillSet()
	local semaphores = {}
	for i, semaphoreID in ipairs(_Obj.setRoutes:getSemaphoresOf(self.timetable.id, self.schematic)) do
		local semaphore = _Obj:getSemaphore(semaphoreID)
		if semaphore and not semaphore:isStop() then
			table.insert(semaphores, semaphoreID)
		end
	end
	return semaphores
end

---Prints the steps of this train to the log, marking the current one.
function DispatcherTrain:examineSteps()
	for i, step in ipairs(self.steps) do
		_Log.write(string.format("    %s %s%s", self.step == i and ">" or " ", step.tile:getLocation(), step.entry and (" (" .. step.entry.name .. ")") or ""), Severity.DEBUG)
	end
end

-- The methods kept in files of their own.
for i, path in ipairs({"lua.Dispatcher.DispatcherTrainLine", "lua.Dispatcher.DispatcherTrainRouteEvents"}) do
	for name, method in pairs(require(path)) do
		DispatcherTrain[name] = method
	end
end

return DispatcherTrain
