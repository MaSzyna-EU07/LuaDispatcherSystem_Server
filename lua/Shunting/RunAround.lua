local ShuntingJob = require("lua.Shunting.ShuntingJob")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local Severity = require("lua.core.Utils.LogSeverity")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")

---Runs the locomotive of a train around its train, so that it can leave the other way ("oblot").
---
---The train stands on a track with its locomotive in front. The locomotive is uncoupled, and then makes three shunting moves:
---forward to a track X behind the switches, back through another track to a track Y behind the switches on the other end,
---and back to the train, where it couples to the other end of the train. The routes are planned before starting,
---so that the locomotive does not get stuck halfway, but each one is set only right before its move, the first one once the locomotive
---has been uncoupled (see `RunAround:isUncoupled()`). The tracks X and Y are held for the train from the start (see `TrackHolds`), so that no other
---move takes them meanwhile, each one until the locomotive has left it; tracks held for others are not chosen.
---The run-around is done once the locomotive has coupled to the other end of the train and its driver has changed the cab
---(see `RunAround:updateCoupling()`).
---Moving the locomotive needs only a shunting signal (Ms2), as the driver is shunting by then.
---
---The station must be marked with `@` in the timetable of the train (`ServerTimetable:hasRunAroundAt()`): an AI driver standing at the W4
---of a station from its timetable turns any shunting order back into driving as a train, unless the station has that mark.
---With it, the driver uncouples the locomotive on their own after stopping (with the cars behind it), goes on shunting and no longer
---looks at that W4. That is why no command is sent to uncouple: sent to an uncoupled locomotive, `Shunt 0 0` would hold it in place.
---The scenery may have no W4 of the station for the track of the train, though (e.g. Grzebowilk): the driver then stops in front of the semaphore
---without uncoupling, and is told to uncouple once the train has been standing for a while (see `RunAround:uncoupleIfStanding()`).
---At a station which is not in the timetable of the train, the driver has no W4 of its own station, so no mark is needed there,
---and the locomotive is uncoupled with `Shunt 0 0` instead (`uncouple`), as it is for a train given the timetable with the mark while it has been
---standing at the station, e.g. the next one of its circulation (see `ReturnTimetables:issue()`): its driver has stopped without the mark,
---and does not uncouple on their own. A train standing the wrong way at a station of its timetable is given it without that station instead
---(see `TrainCommands.giveRunAroundHere()`). Either way, once it has coupled to the other end of the train, the driver changes the cab
---and drives as a train again (`Shunt -3 -<couplers>`, see `RunAround:getCouplers()`).
---@class RunAround : ShuntingJob
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, uncouple: boolean?): RunAround
local RunAround = ShuntingJob:derive("RunAround")

---The couplers (a sum of the coupler bits) the locomotive couples to freight cars with.
local FREIGHT_COUPLERS = 3
---The couplers the locomotive couples to passenger cars with, also the air pipe and the heating.
---The passenger cars are coupled to each other with 115, but the locomotive is coupled only to the car next to it.
local PASSENGER_COUPLERS = 99

---How many seconds to wait after the locomotive has cleared the route of its move before changing its direction:
---the track circuits overlap, so the tracks behind it are freed before it has passed the semaphore it goes back from, and while it is still moving.
---Changing the direction of a moving locomotive stops it.
local STOP_DELAY = 10

---How many seconds to wait after the locomotive has been uncoupled before setting the route of its first move: the driver goes on shunting
---then (see `RunAround:isUncoupled()`). The route is not set before `ShuntingJob.ROUTE_DELAY` after the start anyway.
local UNCOUPLED_DELAY = 10

---How many seconds the tracks of the train must stay the same, as it stands, before its driver, who has not uncoupled the locomotive on their own,
---is told to (see `RunAround:uncoupleIfStanding()`).
local UNCOUPLE_COMMAND_DELAY = 180

---How many seconds to wait after the locomotive has coupled to the cars before the direction of the train is found by the cab of its driver,
---who changes the cab right after coupling (see `RunAround:updateCoupling()`).
local CAB_CHANGE_DELAY = 15

---Where the run-around of a train starts: the timetable ID of the train, the schematic the run-around is planned on, and whether the station
---is not in the timetable of the driver (also when left out of it, see `TrainCommands.giveRunAroundHere()`), so that the locomotive is uncoupled
---by a command (see `RunAround:new()`).
---@alias RunAroundStart {timetableID: string, schematic: Schematic, offTimetable: boolean}

---Returns where the run-around of the train standing on the given track starts, or `nil` and why it cannot be started: no train or more than
---one stands there, its run-around is in progress already, its locomotive cannot be shunted on any schematic of the track, or its timetable
---has no run-around or no stop at its station.
---@param track Track The track the train is standing on.
---@param inProgress table<string, RunAround> The run-arounds in progress, keyed by the timetable IDs of their trains.
---@return RunAroundStart?, Message?
function RunAround.check(track, inProgress)
	local timetableID = track:getTimetable()
	local timetableIDs = track:getTimetables()
	if not timetableID or _IsNoTimetableName(timetableID) then
		return nil, Message("runAround.noTrain")
	elseif #timetableIDs > 1 then
		-- The run-around would be done for the first of them, which may not be the one meant.
		return nil, Message("runAround.manyTrains", {count = #timetableIDs, trains = table.concat(timetableIDs, ", ")})
	elseif inProgress[timetableID] then
		return nil, Message("runAround.inProgress")
	end
	-- The track may be on more than one schematic: the run-around is planned where the locomotive can be shunted to and from it.
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	if not schematic then
		return nil, Message("runAround.noShuntTarget")
	end
	-- See `RunAround` for why the timetable must say so. At a station which is not in its timetable, e.g. where the train waits
	-- as it cannot go on, the driver has no W4 of its own station there: the locomotive is uncoupled by a command instead.
	local timetable = _Obj:getTimetable(timetableID)
	local station = _MapIndex:getStationForTrack(track.id)
	local offTimetable = timetable ~= nil and station ~= nil and not timetable:hasStation(station)
	-- The current station left out of the timetable for the simulator, see `TrainCommands.giveRunAroundHere()`: it is off the timetable for the driver.
	local leftOut = timetable ~= nil and (timetable --[[@as ServerTimetable]]).runAroundHere == timetable.currentStation
	if not offTimetable and not leftOut and not (timetable and timetable:hasRunAroundAt(timetable.currentStation)) then
		return nil, Message("runAround.notInTimetable")
	elseif not offTimetable and timetable and not timetable:hasStopAt(timetable.currentStation) then
		-- Without a stop, the route out of the station would be set right after the run-around, without waiting for the departure time.
		return nil, Message("runAround.noStop")
	end
	return {timetableID = timetableID, schematic = schematic, offTimetable = offTimetable or leftOut}
end

---Creates a run-around for the train standing on the given track. Call `:plan()` and then `:start()`.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train is standing on.
---@param timetableID string The timetable of the train.
---@param uncouple boolean? Whether the locomotive is uncoupled by a command, at a station which is not in the timetable of the train.
function RunAround:new(schematic, trackID, timetableID, uncouple)
	ShuntingJob.new(self, schematic, trackID, timetableID)
	self.uncouple = uncouple == true
	---The three moves of the locomotive.
	---@type ShuntingMove[]
	self.moves = {}
	---@type "planned"|"moving"|"coupling"|"done"
	self.state = "planned"
	---The number of the current move, see `ShuntingJob.current`.
	self.move = 0
	---When the direction of the locomotive can be changed after its move, as `_Ticks`.
	---@type integer?
	self.directionChangeAt = nil
	---The track next to the track of the train at the end the locomotive leaves from in its first move.
	---The front of the train is set to come from there when the run-around is done, as the train will then leave the other way.
	---@type string?
	self.farEnd = nil
	---How many vehicles the train has when the run-around starts, as the train tracker reads them by the couplers (see `TrainTracker:getConsist()`),
	---or `nil` if it cannot tell: the first route is set only once the locomotive has been uncoupled, see `:isUncoupled()`.
	---@type integer?
	self.consistLength = nil
	---Whether the locomotive has been uncoupled from the cars, see `:isUncoupled()`.
	self.uncoupled = false
	---Whether the log has been told that the run-around waits for the locomotive to be uncoupled.
	self.uncouplingTold = false
	---The tracks of the train, as one text, the last time they have been looked at while waiting for the locomotive to be uncoupled,
	---and since when they have been so, as `_Ticks`, see `:uncoupleIfStanding()`.
	---@type string?
	self.tracksKey = nil
	self.tracksSince = 0
	---When the locomotive has been seen coupled to the cars again, as `_Ticks`, see `:updateCoupling()`.
	---@type integer?
	self.coupledAt = nil
end

---The moves of a run-around, as found by `RunAround.findMoves()`: the semaphore in front of the train the locomotive leaves from, the track X
---it goes to, the semaphore behind it there, the track Y it goes to from there, and the semaphore behind it there, from which it goes back
---to the train. `farEnd` is the track next to the track of the train at the end the locomotive leaves from.
---@alias RunAroundMoves {start1: Tile, x: string, start2: Tile, y: string, start3: Tile, farEnd: string?}

---Finds the three moves of the locomotive of the train standing on the given track of the given schematic as given (see `RunAroundMoves`):
---forward to a track X, back through another track to a track Y, and back from Y to the train, coming to it from the side it has arrived from,
---through the track it has come from (`head.from`). Returns `nil` and why if there are no such moves.
---@param schematic Schematic The schematic the run-around is planned on.
---@param trackID string The track the train is standing on.
---@param head TrainHead Where the front of the train is: on that track, with `tile` and `from` known.
---@param ignoreOccupied boolean Whether the track occupancy is ignored, to tell whether a run-around is possible there at all.
---@param holder string? The key of the holder the moves are for (see `TrackHold.getKey()`): the tracks held for others are not chosen as X and Y.
---@return RunAroundMoves?, Message?
function RunAround.findMoves(schematic, trackID, head, ignoreOccupied, holder)
	if head.track ~= trackID or not head.tile or not head.from then
		return nil, Message("runAround.directionUnknown")
	end
	local trackInfo = schematic.index:getTrack(trackID)
	if not trackInfo or not trackInfo.shuntTarget then
		return nil, Message("runAround.noTarget")
	end
	local start1 = schematic:getSemaphoreTileAhead(trackInfo, head)
	if not start1 then
		return nil, Message("runAround.noSemaphore")
	end
	local function isHeld(id)
		return holder ~= nil and TrackHold.isOthers(_Obj:getTrackHold(id), holder)
	end
	for i, x in ipairs(ShuntingJob.getShuntingTracks(schematic, {[trackID] = true})) do
		local path1, arrivalX = nil, nil
		if not isHeld(x) then
			path1, arrivalX = ShuntingJob.findMove(schematic, start1, x, ignoreOccupied)
		end
		if path1 and arrivalX then
			-- Back from X to a track Y, and from Y to the train, coming from the side it has arrived from.
			for j, y in ipairs(ShuntingJob.getShuntingTracks(schematic, {[trackID] = true, [x] = true})) do
				if not isHeld(y) then
					for k, start2 in ipairs(ShuntingJob.getSemaphoresBehind(schematic, x, arrivalX)) do
						local _, arrivalY = ShuntingJob.findMove(schematic, start2, y, ignoreOccupied)
						local start3 = arrivalY and ShuntingJob.findReturn(schematic, y, arrivalY, trackID, head.from, ignoreOccupied)
						if start3 then
							return {start1 = start1, x = x, start2 = start2, y = y, start3 = start3, farEnd = ShuntingJob.getFirstTrackOff(path1, trackID)}
						end
					end
				end
			end
		end
	end
	return nil, Message("runAround.noWay")
end

---Returns where a train coming from the given tile arrives on the given track of the given schematic, by a train path which ignores the track
---occupancy, as `RunAround.findMoves()` takes it: the tile it enters the track on, the direction it goes there, and the track it comes from.
---Returns `nil` if there is no such path.
---@param schematic Schematic The schematic.
---@param fromTile Tile The tile the train comes from: an exit, or a track it stands on.
---@param trackID string The track the train goes to.
---@param head TrainHead? Where the front of the train is, if it stands on the track of `fromTile`, see `TileGrid:pathfind()`.
---@param allowReverse boolean Whether the train can go the other way from there.
---@param electrified boolean Whether the train goes only over electrified tracks.
---@return TrainHead?
function RunAround.findArrival(schematic, fromTile, trackID, head, allowReverse, electrified)
	local fromInfo = fromTile.trackID and schematic.index:getTrack(fromTile.trackID)
	local target = schematic:getPathTarget(trackID, PathMode.TRAIN)
	if not fromInfo or not target then
		return nil
	end
	for i, start in ipairs(schematic:getPathStartTilesForTrain(fromTile.trackID, fromInfo, PathMode.TRAIN, head, allowReverse)) do
		local pathfinder = Pathfinder(start, target)
		pathfinder:setMode(PathMode.TRAIN)
		pathfinder:setIgnoreOccupied(true)
		pathfinder:setElectrified(electrified)
		local path = pathfinder:findPath()
		for j, node in ipairs(path or {}) do
			local previous = path and path[j - 1]
			if node.tile.trackID == trackID and node.dir1 and previous and previous.tile.trackID and previous.tile.trackID ~= trackID then
				return {track = trackID, tile = node.tile, dir = _Dir.invertDir(node.dir1), from = previous.tile.trackID}
			end
		end
	end
	return nil
end

---Returns whether the locomotive of a train coming from the given tile to the given track of the given schematic can be run around it there,
---regardless of the tracks occupied now: the train arrives as `RunAround.findArrival()` finds it, and the moves are found on the schematic
---the run-around would be planned on (see `MapIndex:getShuntingSchematicForTrack()`). Returns `nil` if it cannot be told: no way of the train
---to the track is found, or the run-around would be planned on another schematic, whose tiles the way does not lead over.
---@param schematic Schematic The schematic the train goes through.
---@param fromTile Tile The tile the train comes from.
---@param trackID string The track the train goes to.
---@param head TrainHead? Where the front of the train is, if it stands on the track of `fromTile`.
---@param allowReverse boolean Whether the train can go the other way from there.
---@param electrified boolean Whether the train goes only over electrified tracks.
---@return boolean?
function RunAround.isPossibleOn(schematic, fromTile, trackID, head, allowReverse, electrified)
	local shunting = _MapIndex:getShuntingSchematicForTrack(trackID)
	if not shunting then
		return false
	elseif shunting ~= schematic then
		return nil
	end
	local arrival = RunAround.findArrival(schematic, fromTile, trackID, head, allowReverse, electrified)
	if not arrival then
		return nil
	end
	return RunAround.findMoves(schematic, trackID, arrival, true) ~= nil
end

---Returns the message about this run-around which tells the given one.
---@protected
---@param text Message The message.
---@return Message
function RunAround:getMessage(text)
	return Message("runAround.message", {train = self.timetableID, track = self.trackID, text = text})
end

---Plans the three moves of the locomotive. Returns `false` and the reason if the run-around is not possible right now.
---A locomotive which pushes the train, at its rear end (see `TrainTracker:canLead()`), leaves from that end: the moves are planned as if the train
---went the other way (see `TrainTracker:getReversedHead()`). Its driver, told to uncouple it (`Shunt 0 0`) with the cars in front of the cab,
---changes the direction first on their own, so that the locomotive pulls away from them.
---All three moves must be possible on the tracks free right now, and the last one must come to the train from the side it has arrived from.
---The tracks X and Y must not be held for others (see `TrackHolds`).
---@return boolean, Message?
function RunAround:plan()
	local tracker = _Obj.trainTracker
	local head = tracker:getHead(self.timetableID)
	if head and tracker:canLead(self.timetableID) == false then
		head = tracker:getReversedHead(self.timetableID)
	end
	if not head then
		return false, Message("runAround.directionUnknown")
	end
	local moves, problem = RunAround.findMoves(self.schematic, self.trackID, head, false, self:getHolderKey())
	if not moves then
		return false, problem
	end
	local newMove = ShuntingJob.newMove
	self.moves = {newMove(moves.start1.semaphoreID, moves.x), newMove(moves.start2.semaphoreID, moves.y), newMove(moves.start3.semaphoreID, self.trackID)}
	self.farEnd = moves.farEnd
	self:say(Message("runAround.planned", {first = moves.x, second = moves.y}))
	return true
end

---Starts the run-around: the tracks X and Y are held for the train (see `TrackHolds`). The driver uncouples the locomotive on their own,
---or is told to, see the class description.
function RunAround:start()
	assert(#self.moves == 3, "Plan the run-around first")
	local holder, id = self:getHolder()
	_Obj.trackHolds:hold(self.moves[1].target, holder, id, TrackHoldReason.RUN_AROUND)
	_Obj.trackHolds:hold(self.moves[2].target, holder, id, TrackHoldReason.RUN_AROUND)
	self.state = "moving"
	self.move = 1
	self.current = self.moves[1]
	local consist = _Obj.trainTracker:getConsist(self.timetableID)
	self.consistLength = consist and #consist or nil
	if self.uncouple then
		local sent = self:sendCommand(self.trackID, "Shunt", 0, 0)
		if not sent then
			return
		end
	end
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
	self:say(Message("runAround.started", {first = self.moves[1].target, second = self.moves[2].target}), NotificationColor.GREEN)
end

---Advances the run-around. Called every second.
function RunAround:update()
	if self.state == "coupling" then
		self:updateCoupling()
		return
	end
	if self.state ~= "moving" then
		return
	end
	local move = self.moves[self.move]
	if not move.routeSet then
		if not self.uncoupled then
			local uncoupled = self:isUncoupled()
			self.uncoupled = uncoupled
			if uncoupled and self.uncouplingTold then
				-- The driver has only just uncoupled the locomotive: they get the time to go on shunting.
				self.routeAllowedAt = math.max(self.routeAllowedAt, _Ticks + UNCOUPLED_DELAY)
			elseif not uncoupled then
				self:uncoupleIfStanding()
			end
		end
		if self.uncoupled and _Ticks >= self.routeAllowedAt then
			self:setRoute(move)
		end
		return
	end
	if not move.done then
		move.done = self:isMoveDone(move)
		if not move.done then
			return
		end
		self:stopWatching(move)
		self:releaseTarget(move)
		-- The locomotive has left the track of the previous move: it is not held any longer.
		local left = self.moves[self.move - 1]
		if left then
			local holder, id = self:getHolder()
			_Obj.trackHolds:release(left.target, holder, id)
		end
		if self.move == #self.moves then
			self.state = "coupling"
			self:updateCoupling()
			return
		end
		self.directionChangeAt = _Ticks + STOP_DELAY
		return
	end
	if _Ticks >= self.directionChangeAt then
		-- The locomotive stands behind the switches: it goes back from here.
		local sent = self:sendCommand(move.target, "Change_direction", 0, 0)
		if not sent then
			return
		end
		self.move = self.move + 1
		self.current = self.moves[self.move]
		self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
	end
end

---Returns whether the locomotive has been uncoupled from the cars of its train, so that its first move can start: the consist of its driver
---has fewer vehicles than when the run-around has started (see `consistLength`). The route of the first move must not be set before:
---a driver who has not stopped at the W4 of the station yet, still driving as a train, would go on shunting at its shunting signal
---with the whole train, without uncoupling the locomotive (with the mark `@` the driver uncouples it only after stopping at that W4).
---Returns `true` if the train tracker cannot tell the consist, so that the moves start after `ShuntingJob.ROUTE_DELAY` only.
---@private
---@return boolean
function RunAround:isUncoupled()
	local consist = _Obj.trainTracker:getConsist(self.timetableID)
	if not self.consistLength or not consist or #consist < self.consistLength then
		return true
	end
	if not self.uncouplingTold then
		self.uncouplingTold = true
		_Log.write(string.format("Run-around of %s on %s: waiting for the locomotive to be uncoupled from its %d vehicles", self.timetableID, self.trackID, self.consistLength - 1), Severity.INFO)
	end
	return false
end

---Tells the driver to uncouple the locomotive (`Shunt 0 0`), once, if they have not uncoupled it on their own while the train has been standing
---for `UNCOUPLE_COMMAND_DELAY`, i.e. its tracks have stayed the same (see `TrainTracker:getTracks()`): the mark `@` takes effect only
---at the W4 of the station, which the scenery may not have for the track of the train. A driver who has stopped at it has uncoupled by then.
---@private
function RunAround:uncoupleIfStanding()
	if self.uncouple then
		return
	end
	local key = table.concat(_Obj.trainTracker:getTracks(self.timetableID), ",")
	if key ~= self.tracksKey then
		self.tracksKey, self.tracksSince = key, _Ticks
		return
	end
	if _Ticks < self.tracksSince + UNCOUPLE_COMMAND_DELAY then
		return
	end
	self.uncouple = true
	_Log.write(string.format("Run-around of %s on %s: the driver has not uncoupled the locomotive on their own within %d s of standing, e.g. without a W4 of the station there: told to", self.timetableID, self.trackID, UNCOUPLE_COMMAND_DELAY), Severity.INFO)
	self:sendCommand(self.trackID, "Shunt", 0, 0)
end

---Finishes the run-around once the locomotive has coupled to the cars (its consist has as many vehicles as at the start, see `consistLength`)
---and its driver has had `CAB_CHANGE_DELAY` to change the cab, as the coupling command tells them (see `:onRouteSet()`). The direction
---of the train is then found by the cab of the driver (see `TrainTracker:findDirectionByCab()`): the train tracker has seen the locomotive
---coming back to its cars, and may have missed the cab change, e.g. when it has come together with the coupling. So a driver who has not changed
---the cab is seen standing the wrong way, and is told to change it when the train is dispatched (see `DispatcherTrain:changeCabIfNeeded()`).
---If the train tracker cannot tell the consist, the run-around is done at once, and if it cannot tell the cab, the train is taken to leave
---through the end the locomotive is at now.
---@private
function RunAround:updateCoupling()
	if self.consistLength then
		if not self.coupledAt then
			local consist = _Obj.trainTracker:getConsist(self.timetableID)
			if consist and #consist < self.consistLength then
				return
			end
			self.coupledAt = _Ticks
		end
		if _Ticks < self.coupledAt + CAB_CHANGE_DELAY then
			return
		end
	end
	self.state = "done"
	if not _Obj.trainTracker:findDirectionByCab(self.timetableID) then
		_Obj.trainTracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), self.farEnd)
	end
	self:say(Message("runAround.done"), NotificationColor.GREEN)
end

---Executed once the whole route of the given move has been set: on the last move, the locomotive is told to couple to the cars.
---@protected
---@param move ShuntingMove The move.
function RunAround:onRouteSet(move)
	if self.move == #self.moves then
		-- Couple to the cars at the end of the route, change the cab, and then wait as a train: the driver looks at the W4 of the station again,
		-- stops there and leaves at the departure time. With the couplers given as a positive number, the driver would stay in the cab
		-- facing the cars, and so would not leave.
		-- The locomotive is where the previous move has taken it.
		local sent = self:sendCommand(self.moves[self.move - 1].target, "Shunt", -3, -self:getCouplers())
		if not sent then
			return
		end
	end
	self:say(Message("runAround.move", {move = self.move, moves = #self.moves, target = move.target}))
end

---Returns the couplers the locomotive couples to the cars of its train with: the ones it has been coupled to them with before, if the simulator
---has told them (see `TrainTracker:getDriverCouplings()`). Otherwise the kind of the train tells them: the ones of the passenger cars
---for a passenger train, a regional or a long-distance one (see `Timetable:getPriority()`), and the ones of the freight cars for the others.
---@private
---@return integer
function RunAround:getCouplers()
	local seen = _Obj.trainTracker:getDriverCouplings(self.timetableID)
	if seen then
		return seen
	end
	local timetable = _Obj:getTimetable(self.timetableID)
	if timetable and timetable:getPriority() >= 2 then
		return PASSENGER_COUPLERS
	end
	return FREIGHT_COUPLERS
end

return RunAround
