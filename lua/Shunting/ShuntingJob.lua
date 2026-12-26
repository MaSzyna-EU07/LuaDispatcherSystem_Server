local Class = require("lua.core.class")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local ServerTimetable = require("lua.Traffic.ServerTimetable")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")

---Shunting moves of a train, or of its locomotive, at a station, which the server sets the routes of itself, one move after another: the base
---of `RunAround` and `Parking`. Each move goes from a semaphore to a track (see `ShuntingMove`): its route is set as far as it can be, the rest
---on the next update, and the tracks of the route are watched, so that it is known when the train has gone over them (see `:isMoveDone()`).
---The moves give way to the trains: a route is set only if no train needs its tracks before the move has cleared them, see `:findTrainBefore()`.
---The classes derived tell their messages (see `:getMessage()`), the train they move (see `:getTrainID()`), and what is done once the route
---of a move has been set (see `:onRouteSet()`).
---@class ShuntingJob : Class
---@overload fun(schematic: Schematic, trackID: string, timetableID: string): ShuntingJob
local ShuntingJob = Class:derive("ShuntingJob")

---How many seconds to wait before setting the route of a move: so that the driver has uncoupled the locomotive, taken a new timetable,
---or changed the cab.
ShuntingJob.ROUTE_DELAY = 20
---How many seconds the train must have stood on a track it changes its direction on before its driver is told to change it (see
---`TrainTracker:hasStood()`): the move counts as done as soon as the train has left the tracks before, still going, and the driver told
---to change the direction then stops with the semaphore at the entrance of that track behind the new front, so that it does not see it and
---goes back the way it has come.
ShuntingJob.TURN_STAND_TIME = 5
---How many seconds after the train has cleared its way onto a track it changes its direction on its driver is told to stop there, if no semaphore
---stops the train (see `ShuntingJob.leadsOnUnguarded()`). The driver brakes for a while yet, which takes the train past the semaphore it goes
---back from (see `TURN_STAND_TIME`); a train told later may leave the track, e.g. onto a line.
ShuntingJob.TURN_STOP_DELAY = 3
---How many meters longer than the train a track it changes its direction on must be, if no semaphore stops the train there: what it goes
---in `TURN_STOP_DELAY` and while braking from the speed of the shunting moves (40 km/h), so that it does not leave the track.
ShuntingJob.TURN_STOP_DISTANCE = 150
---How many seconds to wait after a move has cleared its route before changing the direction: the track circuits overlap, so the tracks behind
---the train are freed before it has passed the semaphore it goes back from, and while it is still moving. Changing the direction of a moving
---locomotive stops it.
ShuntingJob.STOP_DELAY = 10
---How many seconds to wait after the locomotive has been uncoupled before setting the route of its next move: the driver goes on shunting then.
ShuntingJob.UNCOUPLED_DELAY = 10
---How many seconds the driver has to change the cab after coupling to the cars of the train, as the coupling command tells them.
ShuntingJob.CAB_CHANGE_DELAY = 15
---How many seconds to wait for the coupling or the uncoupling when the simulator does not tell the consists (see `API:canReadConsists()`).
ShuntingJob.BLIND_COUPLING_TIME = 30
---After how many seconds of waiting for the locomotive to couple to the cars the client is told, see `:waitForCoupling()`.
ShuntingJob.COUPLING_LIMIT = 300
---The key of the message telling that the locomotive has not coupled to the cars, with `track` and `seconds`, see `:waitForCoupling()`.
ShuntingJob.NOT_COUPLED = "shunting.notCoupled"
---The key of the message telling that a command has not been sent to the driver, with `command` and `problem`.
ShuntingJob.CANNOT_SEND = "runAround.cannotSend"
---The key of the message telling that the train has not set off on a move whose route has been set, with `target` and `seconds`,
---see `:checkSetOff()`.
ShuntingJob.NOT_SET_OFF = "runAround.notSetOff"
---How many seconds after the route of a move has been set the train must have entered it, or else the client is told,
---see `:checkSetOff()`.
ShuntingJob.SET_OFF_LIMIT = 180
---The key of the message telling that the train has stopped on its way on a move whose route is set, with `target` and `seconds`,
---see `:checkSetOff()`.
ShuntingJob.STANDING = "runAround.standing"
---How many seconds the train may go on along a move without entering or leaving a track of its route, or else the client is told,
---see `:checkSetOff()`. Longer than `SET_OFF_LIMIT`, as a slow train may go over a long track for a while.
ShuntingJob.STANDING_LIMIT = 300
---How many seconds the train must have stood on its way on a track of its next stop for its driver to be told to go on shunting there, see
---`:goPastStop()`.
ShuntingJob.STOP_STAND_TIME = 10
---How many seconds a move may wait for a driver of another train behind a semaphore before the client is told, see `:waitsForDriverBehind()`.
ShuntingJob.BEHIND_LIMIT = 600
---How fast a move is taken to go on the average, in meters per second (about 15 km/h), with the time to start and to stop (`MOVE_MARGIN`,
---in seconds), to tell when it clears its tracks, see `:getMoveTime()`.
ShuntingJob.MOVE_SPEED = 4
ShuntingJob.MOVE_MARGIN = 120
---The length taken for a track whose length is not known, and for the train of the moves if its length is not known, in meters.
ShuntingJob.UNKNOWN_TRACK_LENGTH = 150
ShuntingJob.UNKNOWN_TRAIN_LENGTH = 100
---How many seconds the moves wait for the trains to go first, all of them together, see `:findTrainBefore()`. They belong to a train too, which
---is to depart in time, so with trains coming one after another they go on after that, as soon as their way is free.
ShuntingJob.GIVE_WAY_LIMIT = 300

---A shunting move: the semaphore its route starts on (`start`), or the way without a semaphore it goes (`way`), the track it goes to (`target`),
---the tracks of the dispatched part of its route (`tracks`), the ones of them which have been occupied since (`passed`), whether the whole route
---has been set (`routeSet`), and whether the train has cleared it (`done`). Also when the first part of its route has been set (`routeSetAt`),
---whether the train has entered it since (`setOff`), and whether the client has been told that it has not (`setOffTold`); when the train
---has last gone on (`progressAt`: a part of its route set, a track of it entered or left), how many of the tracks it has passed are free
---(`freed`), and whether the client has been told that it has stopped on its way (`stoppedTold`), see `ShuntingJob:checkSetOff()`. On a track it changes
---its direction on, when it has cleared its way there (`clearedAt`), and whether it has been seen to that it stops there (`stopSent`), see
---`ShuntingJob:stopForTurn()`. Whether the driver has been told to couple to the cars at its end (`coupling`), and the track the driver has been
---told to go on shunting on (`toldOn`), see `ShuntingJob:goPastStop()`. The tracks of its route past the last semaphore on it (`lastTracks`),
---and the numbers of the command to couple given to the driver only there (`couplesLater`), see `ShuntingJob:tellToCouple()`. While it waits for a driver of another train behind a semaphore (see `ShuntingJob:waitsForDriverBehind()`):
---the name of that train (`behind`), since when (`behindSince`), and whether the client has been told (`behindTold`).
---@alias ShuntingMove {start: string?, way: ShuntingWay?, target: string, tracks: table<string, true>, passed: table<string, true>, routeSet: boolean, done: boolean, routeSetAt: integer?, setOff: boolean?, setOffTold: boolean?, progressAt: integer?, freed: integer?, stoppedTold: boolean?, clearedAt: integer?, stopSent: boolean?, coupling: boolean?, toldOn: string?, lastTracks: table<string, true>?, couplesLater: {num1: integer, num2: integer}?, behind: string?, behindSince: integer?, behindTold: boolean?}

---A way from a track to another one through a switch zone (see `ShuntingJob.isZone()`) with no semaphore facing it, which the driver is told
---to go by a command instead of a signal (see `:setWay()`): the tiles of the zone with the directions (`path`), the tracks of the zone (`tracks`),
---whether it leaves the track through the end in front of the train (`ahead`), and where the front of the train arrives on the track it goes to
---(`arrival`).
---@alias ShuntingWay {path: Path, tracks: string[], ahead: boolean, arrival: TrainHead}

---The speed the driver is told to go a way without a semaphore at, in km/h, see `ShuntingJob:setWay()`.
ShuntingJob.WAY_SPEED = 20

---A semaphore on a track a train can start a move from: whether it is the one in front of the train (`ahead`), which the train goes on to,
---or one behind it, which the train goes back to. A semaphore past a switch zone (see `ShuntingJob.isZone()`) tells the first track of the zone
---(`via`).
---@alias ShuntingStart {tile: Tile, ahead: boolean, via: string?}

---A track the train changes its direction on (see `ShuntingJob.findReversal()`), and the semaphore it goes on from there; and the next such
---track on the way, if it changes its direction twice (see `ShuntingJob.findTwoReversals()`).
---@alias ShuntingTurn {via: string, start: string, next: ShuntingTurn?}

---The couplers (a sum of the coupler bits) a locomotive couples to freight cars with.
ShuntingJob.FREIGHT_COUPLERS = 3
---The couplers a locomotive couples to passenger cars with, also the air pipe and the heating.
---The passenger cars are coupled to each other with 115, but the locomotive is coupled only to the car next to it.
ShuntingJob.PASSENGER_COUPLERS = 99

---How many tiles the way through a switch zone can have at most, see `ShuntingJob.getZoneExits()`.
local ZONE_LIMIT = 200

---Creates the shunting moves of the train standing on the given track.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train stands on.
---@param timetableID string The timetable of the train.
function ShuntingJob:new(schematic, trackID, timetableID)
	self.schematic = schematic
	self.trackID = trackID
	self.timetableID = timetableID
	---@type string
	self.state = "planned"
	---The move under way, or the last one.
	---@type ShuntingMove?
	self.current = nil
	---When the route of the current move can be set, as `_Ticks`.
	---@type integer?
	self.routeAllowedAt = nil
	---The tracks of a way without a semaphore which have been reserved for it, see `:setWay()`.
	---@type string[]?
	self.wayTracks = nil
	---Why the moves have stopped before they have finished, e.g. a command not sent, if they have, see `:fail()`.
	---@type Message?
	self.problem = nil
	---The rest of the current move, after the track the train changes its direction on, while it goes there, see `:startMove()`.
	---@type {turn: ShuntingTurn, target: string}?
	self.afterTurn = nil
	---Whether the train stands on the track it changes its direction on, going on from there by the current move, see `:startMove()`.
	self.turned = false
	---Since when the coupling or the uncoupling has been waited for, and when it has been seen, as `_Ticks`, and whether the client has been told
	---that the locomotive has not coupled to the cars, see `:startCoupling()`, `:waitForCoupling()`.
	self.waitingSince = 0
	---@type integer?
	self.coupledAt = nil
	self.couplingTold = false
	---The train the route of the current move waits for, and how many seconds the moves have waited for the trains so far, see `:findTrainBefore()`.
	---@type string?
	self.waitingFor = nil
	self.gaveWay = 0
end

---Returns a new move from the given semaphore, or the given way without a semaphore, to the given track.
---@param start string? The semaphore the route starts on, if it has one.
---@param target string The track the move goes to.
---@param way ShuntingWay? The way without a semaphore, if it goes one.
---@return ShuntingMove
function ShuntingJob.newMove(start, target, way)
	return {start = start, way = way, target = target, tracks = {}, passed = {}, routeSet = false, done = false}
end

---Returns the message about these moves which tells the given one, to the log and to the client.
---@protected
---@param text Message The message.
---@return Message
function ShuntingJob:getMessage(text)
	error("The class derived must tell its messages")
end

---Returns the ID of the timetable the train tracker knows the train by.
---@return string
function ShuntingJob:getTrainID()
	return self.timetableID
end

---Returns who the tracks are held for by these moves (see `TrackHolds`), and the routes found keep off the tracks held for others:
---the train, by default.
---@return TrackHoldHolder, string
function ShuntingJob:getHolder()
	return TrackHoldHolder.TRAIN, self:getTrainID()
end

---Returns the key of the holder of these moves, see `:getHolder()`, `TrackHold.getKey()`.
---@return string
function ShuntingJob:getHolderKey()
	local holder, id = self:getHolder()
	return TrackHold.getKey(holder, id)
end

---Holds the given track for these moves, see `:getHolder()`, `TrackHolds:hold()`.
---@param trackID string The track.
---@param reason TrackHoldReason What it is held for.
function ShuntingJob:holdTrack(trackID, reason)
	local holder, id = self:getHolder()
	_Obj.trackHolds:hold(trackID, holder, id, reason)
end

---Releases the given track held for these moves, see `:getHolder()`. A track held for others stays held.
---@param trackID string The track.
function ShuntingJob:releaseTrack(trackID)
	local holder, id = self:getHolder()
	_Obj.trackHolds:release(trackID, holder, id)
end

---Returns the hold of the given track if it is held for others than these moves, see `:getHolder()`.
---@param trackID string The track.
---@return TrackHold?
function ShuntingJob:getOthersHold(trackID)
	local holder, id = self:getHolder()
	return _Obj.trackHolds:getOthers(trackID, holder, id)
end

---Releases the tracks held for these moves, see `:getHolder()`: once they have finished, or have been stopped.
function ShuntingJob:releaseHolds()
	local holder, id = self:getHolder()
	_Obj.trackHolds:releaseAll(holder, id)
end

---Returns whether the train of this job takes its power from the overhead line, so that it goes only over the electrified tracks
---(see `TrainTracker:isElectric()`); not if it is not known.
---@return boolean
function ShuntingJob:isElectrified()
	return _Obj.trainTracker:isElectric(self:getTrainID()) == true
end

---Executed once the whole route of the given move has been set.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:onRouteSet(move)
end

---Returns how many seconds a move over the given tracks to the given target track takes to clear them: their lengths, without the target
---track, where it stops (see `MapIndex:getTrackLength()`), and the length of what is moved, e.g. a locomotive with the cars coupled
---to it (see `TrainTracker:getLength()`), at `MOVE_SPEED`, with `MOVE_MARGIN`.
---@protected
---@param trackIDs string[] The tracks.
---@param target string The target track.
---@return number
function ShuntingJob:getMoveTime(trackIDs, target)
	local length = _Obj.trainTracker:getLength(self:getTrainID()) or ShuntingJob.UNKNOWN_TRAIN_LENGTH
	for i, trackID in ipairs(trackIDs) do
		if trackID ~= target then
			length = length + (_MapIndex:getTrackLength(trackID) or ShuntingJob.UNKNOWN_TRACK_LENGTH)
		end
	end
	return length / ShuntingJob.MOVE_SPEED + ShuntingJob.MOVE_MARGIN
end

---Returns the trains these moves are of or work with, keyed by their timetable IDs: the moves do not give way to them.
---@protected
---@return table<string, true>
function ShuntingJob:getOwnTrains()
	return {[self.timetableID] = true, [self:getTrainID()] = true}
end

---Returns whether the train of these moves takes the given track, so that no other train goes over it before they have cleared it.
---@protected
---@param trackID string The track.
---@return boolean
function ShuntingJob:standsOn(trackID)
	local track = _Obj:getTrack(trackID)
	return track ~= nil and _Obj.trainTracker:isOnTrack(self:getTrainID(), track)
end

---Returns whether the given train cannot go before these moves do, so that waiting for it would only hold both of them up: it waits for
---a train of these moves (see `DispatcherTrain:isWaitingFor()`), it is busy at its stop itself, e.g. its locomotive runs around it, or its way
---leads over a track these moves are to clear (see `:standsOn()`).
---@private
---@param trainID string The timetable ID of the train.
---@param ownTrains table<string, true> See `:getOwnTrains()`.
---@return boolean
function ShuntingJob:hasToGoBefore(trainID, ownTrains)
	local train = self.schematic.dispatcher.trains[trainID]
	if not train then
		return false
	elseif train:isBusyAtStop() or train:isWaitingFor(ownTrains) then
		return true
	end
	for trackID, _ in pairs(train:getTracksAhead()) do
		if self:standsOn(trackID) then
			return true
		end
	end
	return false
end

---Returns the first train which needs any of the given tracks before a move over them has cleared them (see `:getMoveTime()`), as the trains go
---first (see `Dispatcher:getTrainNeedingTrack()`), but the ones of these moves (see `:getOwnTrains()`) and the ones which cannot go before
---them (see `:hasToGoBefore()`), or `nil` if there is none, or the moves have waited for the trains for `GIVE_WAY_LIMIT` already. Notes it as
---the one the move waits for, and returns also whether it is another one than before, so that the log is told once for each one.
---Called every second while the move waits.
---@private
---@param trackIDs string[] The tracks.
---@param target string The track the move goes to.
---@return string?, boolean
function ShuntingJob:findTrainBefore(trackIDs, target)
	if self.gaveWay >= self.GIVE_WAY_LIMIT then
		return nil, false
	end
	local moveTime = self:getMoveTime(trackIDs, target)
	local ownTrains = self:getOwnTrains()
	local except = _Utils.copyTable(ownTrains)
	for i, trackID in ipairs(trackIDs) do
		local train = self.schematic.dispatcher:getTrainNeedingTrack(trackID, except, moveTime)
		while train and self:hasToGoBefore(train, ownTrains) do
			except[train] = true
			train = self.schematic.dispatcher:getTrainNeedingTrack(trackID, except, moveTime)
		end
		if train then
			local isAnother = train ~= self.waitingFor
			self.waitingFor = train
			self.gaveWay = self.gaveWay + 1
			if self.gaveWay >= self.GIVE_WAY_LIMIT then
				_Log.write(string.format("The moves of %s do not wait for trains any longer, the last one being %s", self:getTrainID(), train), Severity.INFO)
			end
			return train, isAnother
		end
	end
	self.waitingFor = nil
	return nil, false
end

---Returns whether the given route of a move may be set now: no train needs any of its tracks before the move has cleared them
---(see `:findTrainBefore()`). The route waits otherwise, and the log is told which train it waits for, once for each one.
---@private
---@param route Route The route.
---@param target string The track it goes to.
---@return boolean
function ShuntingJob:mayUseRoute(route, target)
	local train, isAnother = self:findTrainBefore(_Utils.tableGetSortedKeys(route:getTracks()), target)
	if isAnother then
		self:say(Message("shunting.waitsForTrain", {semaphore = tostring(route:getStartSemaphore()), train = train}))
	end
	return train == nil
end

---Shows the given message in the client with the given color, or only writes it to the log without one.
---@param message Message The message.
---@param color NotificationColor? The color.
function ShuntingJob.tell(message, color)
	if color then
		_Com:notify(message, color)
	else
		_Log.write(tostring(message), Severity.INFO)
	end
end

---Tells a message about these moves, see `ShuntingJob.tell()`.
---@protected
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function ShuntingJob:say(text, color)
	ShuntingJob.tell(self:getMessage(text), color)
end

---Returns the couplers the locomotive of the given train couples to its cars with by the kind of the train: the ones of the passenger cars
---for a passenger train, a regional or a long-distance one (see `Timetable:getPriority()`), and the ones of the freight cars for the others.
---@param timetable Timetable? The timetable of the train, if known.
---@return integer
function ShuntingJob.getCouplersByKind(timetable)
	if timetable and timetable:getPriority() >= 2 then
		return ShuntingJob.PASSENGER_COUPLERS
	end
	return ShuntingJob.FREIGHT_COUPLERS
end

---Returns the couplers the locomotive of the given train couples to its cars with: the ones it has been coupled to them with before,
---if the simulator has told them (see `TrainTracker:getDriverCouplings()`), or else by the kind of the train (see `ShuntingJob.getCouplersByKind()`).
---@param timetableID string The timetable ID of the train.
---@param timetable Timetable? The timetable of the train, if known.
---@return integer
function ShuntingJob.getCouplersOf(timetableID, timetable)
	return _Obj.trainTracker:getDriverCouplings(timetableID) or ShuntingJob.getCouplersByKind(timetable)
end

---Gives the given driver a technical timetable named after the train of this job, starting shunting, and tells them to wait for a signal.
---Its two stations are named after the schematic and are not in the scenery, so that the driver never reaches their W4, and stays shunting.
---Returns whether it has been taken, and why not.
---@protected
---@param driver TDynamicObject* The vehicle with the driver, on the track of this job.
---@param category string The category of the timetable.
---@param title string What the stations are named, before the schematic.
---@return boolean, (string|Message)?
function ShuntingJob:giveTechnicalTimetable(driver, category, title)
	local track = _Obj:assertGetTrack(self.trackID)
	local name = title .. " " .. self.schematic.shortcut
	local data = {category = category, stations = {{name = name, stopTime = 1}, {name = name .. " koniec", travelTime = 24 * 60}}}
	local timetable = ServerTimetable(self.timetableID, data, _CurrentTime, true)
	local given, reason = TrainCommands.sendTimetable(track, driver, timetable, TrainCommands.SHUNTING_START_SPEED)
	if not given then
		return false, reason
	end
	local wait = TrainCommands.SHUNTING_WAIT
	TrainCommands.sendTo(driver, track.id, wait.str, wait.num1, wait.num2, self.timetableID)
	return true
end

---Returns the path between the two tiles in the shunting mode, with the track occupancy taken into account unless told otherwise,
---or `nil` if there is none. For a train taking its power from the overhead line, only over the electrified tracks, as the routes of its moves
---are set (see `:setRoute()`), so that e.g. an electric locomotive does not change its direction on a track without the overhead line.
---None starts from a semaphore which can show no signal to go on in the simulator (see `Semaphore:canShowProceed()`), as the train would
---stand in front of it for good, e.g. on a track it has gone to only to change its direction.
---@param electrified boolean Whether the train goes only over electrified tracks, see `:isElectrified()`.
---@param startTile Tile The semaphore tile to start from.
---@param targetTile Tile The target tile.
---@param ignoreOccupied boolean? Whether the track occupancy is ignored, e.g. to tell whether the moves are possible at all.
---@return Path?
function ShuntingJob.findPath(electrified, startTile, targetTile, ignoreOccupied)
	local semaphore = startTile.semaphoreID and _Obj:getSemaphore(startTile.semaphoreID)
	if semaphore and not semaphore:canShowProceed() then
		return nil
	end
	local pathfinder = Pathfinder(startTile, targetTile)
	pathfinder:setMode(PathMode.SHUNT)
	pathfinder:setIgnoreOccupied(ignoreOccupied == true)
	pathfinder:setElectrified(electrified)
	return pathfinder:findPath()
end

---Returns the IDs of the tracks of the given schematic which have a shunting target, except the given ones, sorted. The ones without an isolated
---circuit in the simulator (see `MapIndex:hasSimCircuit()`) are left out, as a train is never seen on them, e.g. to change its direction there.
---@param schematic Schematic The schematic.
---@param except table<string, true> The tracks to be skipped.
---@return string[]
function ShuntingJob.getShuntingTracks(schematic, except)
	local tracks = {}
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(schematic.index.tracks)) do
		if not except[trackID] and schematic.index:getTrack(trackID).shuntTarget and _MapIndex:hasSimCircuit(trackID) ~= false then
			table.insert(tracks, trackID)
		end
	end
	return tracks
end

---Returns the shunting path of the train from the given semaphore to the given track, and where its front arrives on that track.
---Returns `nil` if there is no such path.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param start Tile The semaphore tile to start from.
---@param trackID string The track to go to.
---@param ignoreOccupied boolean Whether the track occupancy is ignored.
---@return Path?, TrainHead?
function ShuntingJob.findMove(schematic, electrified, start, trackID, ignoreOccupied)
	local target = schematic:getPathTarget(trackID, PathMode.SHUNT)
	local path = target and ShuntingJob.findPath(electrified, start, target, ignoreOccupied)
	local arrival = path and ShuntingJob.getArrival(path, trackID)
	if arrival then
		return path, arrival
	end
end

---Returns the path of the given move, whether its tracks are occupied or not, and where the front of the train arrives by it: of its way
---without a semaphore, or else of its route from its semaphore, or `nil` if it has none.
---@protected
---@param move ShuntingMove The move.
---@return Path?, TrainHead?
function ShuntingJob:findPathOfMove(move)
	if move.way then
		return move.way.path, move.way.arrival
	end
	local start = move.start and self.schematic.index:getSemaphore(move.start)
	if start then
		return ShuntingJob.findMove(self.schematic, self:isElectrified(), start, move.target, true)
	end
end

---Returns the first way on accepted from a track a train changes its direction on, or `nil` if there is none: from each semaphore behind the train
---on each track it can change its direction on, see `ShuntingJob.findReversal()` for them and for the parameters.
---@param schematic Schematic
---@param electrified boolean
---@param start Tile
---@param onTrack string
---@param trackID string
---@param holder TrackHoldHolder
---@param holderID string
---@param length number?
---@param accept fun(via: string, tile: Tile): ShuntingTurn? Returns the way on from the given semaphore of the given track, if there is one.
---@return ShuntingTurn?
local function findTurn(schematic, electrified, start, onTrack, trackID, holder, holderID, length, accept)
	for i, via in ipairs(ShuntingJob.getShuntingTracks(schematic, {[onTrack] = true, [trackID] = true})) do
		local viaTrack = _Obj:getTrack(via)
		local viaLength = _MapIndex:getTrackLength(via)
		-- How many meters of the track the train leaves free, if both lengths are known.
		local spare = length and viaLength and viaLength - length
		if viaTrack and not viaTrack.occupied and not _Obj.trackHolds:getOthers(via, holder, holderID) and not (spare and spare < 0) then
			local _, arrival = ShuntingJob.findMove(schematic, electrified, start, via, false)
			if arrival and not (spare and spare < ShuntingJob.TURN_STOP_DISTANCE and ShuntingJob.leadsOnUnguarded(schematic, via, arrival)) then
				for j, tile in ipairs(ShuntingJob.getSemaphoresBehind(schematic, via, arrival)) do
					local turn = accept(via, tile)
					if turn then
						return turn
					end
				end
			end
		end
	end
	return nil
end

---Returns the way of a train from the given semaphore to the given track through a track it changes its direction on, as it cannot go there
---straight: that track and the semaphore it goes on from, or `nil` if there is none. The tracks changed the direction on are the free ones
---with a shunting target (see `ShuntingJob.getShuntingTracks()`), but the one the train stands on and the one it goes to, in their order,
---not one held for others, and not one too short for the train (or for it to stop there, if no semaphore stops it, see `TURN_STOP_DISTANCE`),
---if both lengths are known. With a track given to go through, the way
---from the track changed the direction on goes through it, e.g. the end of the cars their next timetable leaves through
---(see `LocoChange.findLeavingEnd()`). The way on is free but for the track it goes to, e.g. the one of the cars a locomotive couples to,
---and the track the train stands on, if it leaves nothing there, as it has left it by then.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param start Tile The semaphore the train starts from.
---@param onTrack string The track it stands on.
---@param trackID string The track it goes to.
---@param holder TrackHoldHolder Who the tracks are held for by the train, see `TrackHolds`.
---@param holderID string The ID of the train, as the holder of the tracks.
---@param through string? The track the way to the given one goes through, if any.
---@param leavesTrack boolean Whether the train leaves the track it stands on free, e.g. a locomotive come alone, not leaving cars there.
---@param length number? The length of the train, in meters, if known.
---@return ShuntingTurn?
function ShuntingJob.findReversal(schematic, electrified, start, onTrack, trackID, holder, holderID, through, leavesTrack, length)
	local target = schematic:getPathTarget(trackID, PathMode.SHUNT)
	if not target then
		return nil
	end
	return findTurn(schematic, electrified, start, onTrack, trackID, holder, holderID, length, function(via, tile)
		local path = ShuntingJob.findPath(electrified, tile, target, true)
		if path and (not through or ShuntingJob.pathGoesThrough(path, through)) and ShuntingJob.isPathFree(path, trackID, leavesTrack and onTrack or nil) then
			return {via = via, start = assert(tile.semaphoreID)}
		end
	end)
end

---Returns the way of a train from the given semaphore to the given track through two tracks it changes its direction on, as it can go there
---neither straight nor through one (see `ShuntingJob.findReversal()`), e.g. from a dead-end track to the far end of the given one:
---the first of them with the semaphore it goes on from, and the second one as `next`, or `nil` if there is none. The first one is chosen
---as the one of `ShuntingJob.findReversal()`, and the way on from there as that function finds it, with the given track to go through.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param start Tile The semaphore the train starts from.
---@param onTrack string The track it stands on.
---@param trackID string The track it goes to.
---@param holder TrackHoldHolder Who the tracks are held for by the train, see `TrackHolds`.
---@param holderID string The ID of the train, as the holder of the tracks.
---@param through string? The track the way to the given one goes through, if any.
---@param length number? The length of the train, in meters, if known.
---@return ShuntingTurn?
function ShuntingJob.findTwoReversals(schematic, electrified, start, onTrack, trackID, holder, holderID, through, length)
	return findTurn(schematic, electrified, start, onTrack, trackID, holder, holderID, length, function(via, tile)
		local next = ShuntingJob.findReversal(schematic, electrified, tile, via, trackID, holder, holderID, through, true, length)
		if next and next.via ~= onTrack then
			return {via = via, start = assert(tile.semaphoreID), next = next}
		end
	end)
end

---Returns whether no track of the given path is occupied, but the given ones.
---@param path table The path, see `Pathfinder:findPath()`.
---@param target string The track the path goes to, which may be occupied.
---@param except string? Another track which may be occupied, if any.
---@return boolean
function ShuntingJob.isPathFree(path, target, except)
	for i, node in ipairs(path) do
		local trackID = node.tile.trackID
		local track = trackID and trackID ~= target and trackID ~= except and _Obj:getTrack(trackID)
		if track and track.occupied then
			return false
		end
	end
	return true
end

---Returns the first track of the given path other than the given track, or `nil` if there is none.
---@param path Path The path.
---@param trackID string The track the path starts on.
---@return string?
function ShuntingJob.getFirstTrackOff(path, trackID)
	for i, node in ipairs(path) do
		if node.tile.trackID and node.tile.trackID ~= trackID then
			return node.tile.trackID
		end
	end
end

---Returns where the front of the train will be after going along the given path, when it enters the given track.
---@param path Path The path.
---@param trackID string The track.
---@return TrainHead?
function ShuntingJob.getArrival(path, trackID)
	for i, node in ipairs(path) do
		if node.tile.trackID == trackID and node.dir1 then
			return {track = trackID, tile = node.tile, dir = _Dir.invertDir(node.dir1)}
		end
	end
end

---Returns whether the given path goes through the given track.
---@param path Path The path.
---@param trackID string The track.
---@return boolean
function ShuntingJob.pathGoesThrough(path, trackID)
	for i, node in ipairs(path) do
		if node.tile.trackID == trackID then
			return true
		end
	end
	return false
end

---Returns the semaphores of the given track a train standing there as given can start a move from: the one in front of it first, if its tile
---is known, and then the ones behind it. With no tile known, none is in front of it. Where the track is left through a switch zone, the
---semaphores past it count (see `ShuntingJob.isZone()`).
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param head TrainHead Where the front of the train is.
---@return ShuntingStart[]
function ShuntingJob.getStarts(schematic, trackID, head)
	local trackInfo = schematic.index:getTrack(trackID)
	if not trackInfo then
		return {}
	end
	local starts = head.tile and ShuntingJob.getSemaphoresAhead(schematic, trackID, head) or {}
	local added = {}
	for i, start in ipairs(starts) do
		added[start.tile] = true
	end
	for i, semaphoreID in ipairs(trackInfo.semaphoreIDs) do
		local tile = schematic.index:getSemaphore(semaphoreID)
		if tile and not added[tile] then
			added[tile] = true
			table.insert(starts, {tile = tile, ahead = false})
		end
	end
	for i, start in ipairs(ShuntingJob.getZoneExits(schematic, trackID)) do
		if not added[start.tile] then
			added[start.tile] = true
			table.insert(starts, start)
		end
	end
	return starts
end

---Returns the semaphores the train of this job, standing on the given track, can start a move to the other given track from (see
---`ShuntingJob.getStarts()`), the ones in front of it first, or `nil` if its direction is not known. At the end of the tracks, e.g. at a buffer stop,
---the train tracker knows only the track it goes towards (see `TrainTracker:getTowards()`).
---@protected
---@param trackID string The track the train stands on.
---@param target string The track the move goes to.
---@return ShuntingStart[]?
function ShuntingJob:getStartsOn(trackID, target)
	local tracker = _Obj.trainTracker
	local head = tracker:getHead(self.timetableID)
	if head and head.track == trackID and head.tile then
		return ShuntingJob.getStarts(self.schematic, trackID, head)
	end
	local towards = tracker:getTowards(self.timetableID)
	if not towards then
		return nil
	end
	-- With no tile, the semaphores of the track, and the ones past the switch zones it is left through, all taken as behind it.
	local starts = ShuntingJob.getStarts(self.schematic, trackID, {track = trackID})
	for i, start in ipairs(starts) do
		local path = ShuntingJob.findMove(self.schematic, self:isElectrified(), start.tile, target, true)
		start.ahead = start.via == towards or (path ~= nil and ShuntingJob.getFirstTrackOff(path, trackID) == towards)
	end
	table.sort(starts, function(a, b) return a.ahead and not b.ahead end)
	return starts
end

---Returns the semaphores on the given track behind a train arriving there as given, i.e. the ones it can go back from.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param arrival TrainHead Where the train arrives.
---@return Tile[]
function ShuntingJob.getSemaphoresBehind(schematic, trackID, arrival)
	local tiles = {}
	for i, start in ipairs(ShuntingJob.getStarts(schematic, trackID, arrival)) do
		if not start.ahead then
			table.insert(tiles, start.tile)
		end
	end
	return tiles
end

---Returns the semaphore on the given track behind a train arrived there as given, from which it can go back to the given track, through
---the given one, if any, or `nil` if there is none.
---@param schematic Schematic The schematic.
---@param electrified boolean Whether the train goes only over electrified tracks, see `ShuntingJob.findPath()`.
---@param trackID string The track the train is on.
---@param arrival TrainHead Where the train has arrived on it.
---@param backTrack string The track to go back to.
---@param through string? The track the way back goes through, e.g. the one a train has arrived from, to come to its other end.
---@param ignoreOccupied boolean? Whether the track occupancy is ignored, see `ShuntingJob.findPath()`.
---@return Tile?
function ShuntingJob.findReturn(schematic, electrified, trackID, arrival, backTrack, through, ignoreOccupied)
	local target = schematic:getPathTarget(backTrack, PathMode.SHUNT)
	if not target then
		return nil
	end
	for i, start in ipairs(ShuntingJob.getStarts(schematic, trackID, arrival)) do
		local path = not start.ahead and ShuntingJob.findPath(electrified, start.tile, target, ignoreOccupied)
		if path and (not through or start.via == through or ShuntingJob.pathGoesThrough(path, through)) then
			return start.tile
		end
	end
	return nil
end

---Returns whether the given track of the given schematic is a part of a switch zone: a track nothing stops on, with neither a train target
---nor a shunting target. A siding may be left through such a zone without a semaphore of its own, e.g. Rembertów 101 and 102 through Iz100
---to Tm11: the semaphore past the zone is where the moves from the siding start (see `ShuntingJob.getZoneExits()`), and the switches of
---the zone are set before the route from it (see `:setZoneSwitches()`).
---@param schematic Schematic The schematic.
---@param trackID string? The track.
---@return boolean
function ShuntingJob.isZone(schematic, trackID)
	local info = trackID and schematic.index:getTrack(trackID)
	return info ~= nil and not info.trainTarget and not info.shuntTarget
end

---Returns whether the given tile has a semaphore facing the given direction, which a route can start on.
---@param tile Tile The tile.
---@param dir integer The direction.
---@return boolean
local function isSemaphoreFacing(tile, dir)
	return tile.semaphoreID ~= nil and tile:isSemaphore() and not tile.semaphoreFake and tile:getSemaphoreDirection() == dir
end

---Returns the tiles the tracks go on to from the given tile, entered going in the given direction, in all directions of its switches, each
---with the direction it is entered in.
---@param tile Tile The tile.
---@param dir integer The direction.
---@return {tile: Tile, dir: integer}[]
local function getNextTiles(tile, dir)
	local results = {}
	for i, nextDir in ipairs(tile:getPossibleTrackDirections(_Dir.invertDir(dir))) do
		local neighbor = tile:getNeighbor(nextDir)
		if neighbor and neighbor:hasTrackInDirection(_Dir.invertDir(nextDir)) then
			table.insert(results, {tile = neighbor, dir = nextDir})
		end
	end
	return results
end

---Finds the way from the given tile, entered going in the given direction, through a switch zone (see `ShuntingJob.isZone()`) in all directions
---of its switches, to a tile of the track looked for, and adds the tiles of the zone on it with the directions to the given list. Returns
---that tile and the direction it is entered in, or `nil` if it is not reached.
---@param tile Tile The tile.
---@param dir integer The direction.
---@param isTarget fun(tile: Tile): boolean Returns whether the given tile is on the track looked for.
---@param stops fun(tile: Tile, dir: integer): boolean Returns whether the way ends at the given tile, entered going in the given direction.
---@param path Path The list.
---@param visited table<Tile, table<integer, true>>? The tiles gone through, by the directions they have been entered in.
---@return Tile?, integer?
local function findZonePath(tile, dir, isTarget, stops, path, visited)
	visited = visited or {}
	if isTarget(tile) then
		return tile, dir
	end
	local dirs = visited[tile] or {}
	if dirs[dir] or #path >= ZONE_LIMIT or not ShuntingJob.isZone(tile.schematic, tile.trackID) or stops(tile, dir) then
		return nil
	end
	dirs[dir] = true
	visited[tile] = dirs
	for i, next in ipairs(getNextTiles(tile, dir)) do
		table.insert(path, {tile = tile, dir1 = _Dir.invertDir(dir), dir2 = next.dir})
		local found, foundDir = findZonePath(next.tile, next.dir, isTarget, stops, path, visited)
		if found then
			return found, foundDir
		end
		table.remove(path)
	end
	return nil
end

---Follows the tracks from the given tile, entered going in the given direction, through a switch zone in all directions of its switches,
---and adds the semaphores facing the way it goes at the ends of the zone to the given list, with the first track of the zone. The semaphore
---on the tile entered first guards the track left, so it is not added.
---@param tile Tile The tile.
---@param dir integer The direction.
---@param depth integer How many tiles of the zone have been gone through.
---@param via string The first track of the zone.
---@param visited table<Tile, true> The tiles of the zone gone through.
---@param results ShuntingStart[] The list.
local function followZone(tile, dir, depth, via, visited, results)
	if isSemaphoreFacing(tile, dir) then
		if depth > 0 and not visited[tile] then
			visited[tile] = true
			table.insert(results, {tile = tile, ahead = false, via = via})
		end
		return
	end
	if depth >= ZONE_LIMIT or visited[tile] or tile:isExitPoint() or not ShuntingJob.isZone(tile.schematic, tile.trackID) then
		return
	end
	visited[tile] = true
	for i, next in ipairs(getNextTiles(tile, dir)) do
		followZone(next.tile, next.dir, depth + 1, via, visited, results)
	end
end

---Returns the semaphores a train on the given track reaches through a switch zone (see `ShuntingJob.isZone()`), at an end of the track
---which has no semaphore of its own, with the first track of the zone, behind the train (`ahead` is `false`).
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@return ShuntingStart[]
function ShuntingJob.getZoneExits(schematic, trackID)
	local trackInfo = schematic.index:getTrack(trackID)
	local results, visited = {}, {}
	if trackInfo then
		for i, tile in ipairs(trackInfo.tiles) do
			for j, dir in ipairs(tile:getTrackDirections()) do
				local neighbor = tile:getNeighbor(dir)
				if neighbor and neighbor.trackID and neighbor.trackID ~= trackID and neighbor:hasTrackInDirection(_Dir.invertDir(dir))
					and not isSemaphoreFacing(tile, dir) and not isSemaphoreFacing(neighbor, dir) then
					followZone(neighbor, dir, 0, neighbor.trackID, visited, results)
				end
			end
		end
	end
	return results
end

---Returns the semaphores a train on the given track standing as given goes on to: the one in front of it, or, if it leaves the track there
---for a switch zone (see `ShuntingJob.isZone()`), the ones past the zone. The track is followed with the switches as they are now.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param head TrainHead Where the front of the train is. The `tile` and `dir` fields must be present.
---@return ShuntingStart[]
function ShuntingJob.getSemaphoresAhead(schematic, trackID, head)
	local trackInfo = schematic.index:getTrack(trackID)
	local ahead = trackInfo and schematic:getSemaphoreTileAhead(trackInfo, head)
	if ahead then
		return {{tile = ahead, ahead = true}}
	end
	local tile, dir = assert(head.tile), assert(head.dir)
	local follower = TrackFollower(tile, dir)
	for i = 1, 1000 do
		if tile.trackID ~= trackID then
			local results = {}
			if tile.trackID and not isSemaphoreFacing(tile, dir) then
				followZone(tile, dir, 0, tile.trackID, {}, results)
			end
			for j, start in ipairs(results) do
				start.ahead = true
			end
			return results
		end
		if isSemaphoreFacing(tile, dir) or not follower:step() then
			return {}
		end
		tile, dir = follower:getTile(), follower.direction
	end
	return {}
end

---Returns whether a way through a switch zone ends at the given tile, entered going in the given direction: at a semaphore facing that way,
---or at an exit.
---@param tile Tile The tile.
---@param dir integer The direction.
---@return boolean
local function endsWay(tile, dir)
	return isSemaphoreFacing(tile, dir) or tile:isExitPoint()
end

---Returns the first tile off the given track in front of a train standing on it as given, following the track with the switches as they are
---now, or `nil` if it ends there.
---@param trackID string The track.
---@param head TrainHead Where the front of the train is. The `tile` and `dir` fields must be present.
---@return Tile?
local function getTileOffAhead(trackID, head)
	local tile = assert(head.tile)
	local follower = TrackFollower(tile, assert(head.dir))
	for i = 1, 1000 do
		if tile.trackID ~= trackID then
			return tile
		end
		if not follower:step() then
			return nil
		end
		tile = follower:getTile()
	end
end

---Returns the way without a semaphore from the given track, where a train stands as given, through a switch zone straight to the given
---track (see `ShuntingWay`), or `nil` if there is none. Used where no route leads there: some sidings have no shunting signals at all,
---and the driver is told to go by a command (see `:setWay()`). The way through the end in front of the train is tried first.
---@param schematic Schematic The schematic.
---@param trackID string The track the train stands on.
---@param head TrainHead Where the front of the train is.
---@param targetID string The track to go to.
---@return ShuntingWay?
function ShuntingJob.findSignallessWay(schematic, trackID, head, targetID)
	local trackInfo = schematic.index:getTrack(trackID)
	local aheadTile = head.tile and head.dir and getTileOffAhead(trackID, head)
	local entries = {}
	if trackInfo then
		for i, tile in ipairs(trackInfo.tiles) do
			for j, dir in ipairs(tile:getTrackDirections()) do
				local neighbor = tile:getNeighbor(dir)
				if neighbor and neighbor.trackID ~= trackID and neighbor:hasTrackInDirection(_Dir.invertDir(dir)) and not isSemaphoreFacing(tile, dir) then
					table.insert(entries, {tile = neighbor, dir = dir, ahead = neighbor == aheadTile})
				end
			end
		end
	end
	table.sort(entries, function(a, b) return a.ahead and not b.ahead end)
	for i, entry in ipairs(entries) do
		local path = {}
		local tile, dir = nil, nil
		if ShuntingJob.isZone(schematic, entry.tile.trackID) then
			tile, dir = findZonePath(entry.tile, entry.dir, function(found) return found.trackID == targetID end, endsWay, path)
		end
		if tile then
			local tracks, added = {}, {}
			for j, node in ipairs(path) do
				if not added[node.tile.trackID] then
					added[node.tile.trackID] = true
					table.insert(tracks, node.tile.trackID)
				end
			end
			return {path = path, tracks = tracks, ahead = entry.ahead, arrival = {track = targetID, tile = tile, dir = dir}}
		end
	end
	return nil
end

---Starts the move from the given semaphore to the given track, through the given track the train changes its direction on, if any:
---it goes there first, and on from there once it has arrived (see `:startMoveOn()`).
---@protected
---@param start string The semaphore.
---@param target string The track.
---@param turn ShuntingTurn? The way through a track the train changes its direction on.
function ShuntingJob:startMove(start, target, turn)
	self.turned = false
	if turn then
		self.current = ShuntingJob.newMove(start, turn.via)
		self.afterTurn = {turn = turn, target = target}
	else
		self.current = ShuntingJob.newMove(start, target)
		self.afterTurn = nil
	end
end

---Advances the current move, called every second: sets its route once it is allowed (see `routeAllowedAt`), and tells the client if the train
---does not go (see `:checkSetOff()`), and the driver to go on past the W4 of the next stop (see `:goPastStop()`). Once the train has cleared the route, its tracks are no longer watched; on a track the train changes
---its direction on, the driver is told to stop if no semaphore stops the train (see `:stopForTurn()`), and to change the direction once the train
---has stood there for `TURN_STAND_TIME`, and the move goes on from there
---(see `:startMoveOn()`). Returns whether the train has arrived at the end of the whole move.
---@protected
---@return boolean
function ShuntingJob:advanceMove()
	local move = assert(self.current)
	if not move.routeSet then
		if _Ticks >= assert(self.routeAllowedAt) then
			self:setRoute(move)
		end
		return false
	end
	if move.couplesLater then
		local told = self:coupleOncePassed(move)
		if not told then
			return false
		end
	end
	if not self:isMoveDone(move) then
		self:checkSetOff(move)
		self:goPastStop(move)
		return false
	end
	if self.afterTurn and not _Obj.trainTracker:hasStood(self:getTrainID(), move.target, ShuntingJob.TURN_STAND_TIME) then
		self:stopForTurn(move)
		return false
	end
	move.done = true
	self:stopWatching(move)
	self:releaseTarget(move)
	if move.way then
		local stopped = self:stopOnWay(move)
		if not stopped then
			return false
		end
	end
	if self.afterTurn then
		local cabChange = self:changeDirection(move.target)
		if cabChange then
			self:onTurned(move.target)
			self:startMoveOn(cabChange)
		end
		return false
	end
	return true
end

---Tells the driver, once, to stop on the target track of the given move, where the train changes its direction, `TURN_STOP_DELAY` after
---the train has cleared its way there, if no semaphore stops it on that track (see `ShuntingJob.leadsOnUnguarded()`): the driver would go on
---past the end of the track, e.g. out onto a line. The command is `Wait_for_orders`: a driver shunting takes the speed of the shunting moves anew
---all the time, so `ShuntVelocity 0 0` keeps only a standing one from setting off. A driver waiting for orders brakes, and takes the ones
---which follow, e.g. to change the direction.
---@private
---@param move ShuntingMove The move.
function ShuntingJob:stopForTurn(move)
	move.clearedAt = move.clearedAt or _Ticks
	if move.stopSent or _Ticks < move.clearedAt + ShuntingJob.TURN_STOP_DELAY then
		return
	end
	move.stopSent = true
	local _, arrival = self:findPathOfMove(move)
	if arrival and ShuntingJob.leadsOnUnguarded(self.schematic, move.target, arrival) then
		self:sendCommand(move.target, "Wait_for_orders", 0, 0)
	end
end

---Returns whether the given track leads on to another track, or out of the schematic, in the direction the train arrives in,
---with no semaphore in front of the train there. A track which ends there, e.g. at a buffer stop, does not lead on.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param arrival TrainHead Where the train arrives on it.
---@return boolean
function ShuntingJob.leadsOnUnguarded(schematic, trackID, arrival)
	local trackInfo = schematic.index:getTrack(trackID)
	if not trackInfo or schematic:getSemaphoreTileAhead(trackInfo, arrival) then
		return false
	end
	local tile = assert(arrival.tile)
	local follower = TrackFollower(tile, assert(arrival.dir))
	for i = 1, 1000 do
		if tile.trackID ~= trackID or tile:isExitPoint() then
			return true
		elseif not follower:step() then
			return false
		end
		tile = follower:getTile()
	end
	return false
end

---Executed once the driver has been told to change the direction on the given track, on the way of a move, see `:advanceMove()`.
---@protected
---@param trackID string The track.
function ShuntingJob:onTurned(trackID)
end

---Tells the driver to change the direction, standing on the given track. The train tracker is told of the cab change only once the driver has been
---told (see `TrainTracker:startCabChange()`), as it takes the train to go the other way after it. Returns how many seconds the cab change takes
---at most, or `nil` if the driver has not been told, so that the moves have stopped.
---@protected
---@param trackID string? The track the train stands on, see `:sendCommand()`.
---@return integer?
function ShuntingJob:changeDirection(trackID)
	local sent = self:sendCommand(trackID, "Change_direction", 0, 0)
	if not sent then
		return nil
	end
	return _Obj.trainTracker:startCabChange(self:getTrainID())
end

---Returns whether the consist of the given train has more vehicles than the given number: with the number it has had before given, whether it has
---coupled to others. Without either of the numbers known, returns whether the given time has passed.
---@param timetableID string The timetable ID of the train.
---@param count integer? The number of the vehicles before.
---@param since integer Since when it has been waited for, as `_Ticks`.
---@param blindTime integer How many seconds to wait without the numbers known.
---@return boolean
function ShuntingJob.hasMoreVehicles(timetableID, count, since, blindTime)
	local length = _Obj.trainTracker:getConsistLength(timetableID)
	if count and length then
		return length > count
	end
	return _Ticks >= since + blindTime
end

---Returns whether the consist of the given train has at most the given number of vehicles: with the number of the ones which stay with it given,
---whether the others have been uncoupled from it. It is not compared with what it has been before: given the number it has now, returns `true`.
---Without either of the numbers known, returns whether the given time has passed.
---@param timetableID string The timetable ID of the train.
---@param count integer? The number of the vehicles which stay with it.
---@param since integer Since when it has been waited for, as `_Ticks`.
---@param blindTime integer How many seconds to wait without the numbers known.
---@return boolean
function ShuntingJob.hasAtMostVehicles(timetableID, count, since, blindTime)
	local length = _Obj.trainTracker:getConsistLength(timetableID)
	if count and length then
		return length <= count
	end
	return _Ticks >= since + blindTime
end

---Starts waiting for the locomotive to couple to the cars at the end of its move, see `:waitForCoupling()`.
---@protected
function ShuntingJob:startCoupling()
	self.state, self.waitingSince, self.coupledAt, self.couplingTold = "coupling", _Ticks, nil, false
end

---Waits until the locomotive has coupled to the cars (see `ShuntingJob.hasMoreVehicles()`), which is noted in `coupledAt`. The client is told once
---if it takes `COUPLING_LIMIT`. Returns whether it has coupled now.
---@protected
---@param count integer? How many vehicles its consist has had before, if known.
---@param blindTime integer How many seconds to wait without the consists known.
---@return boolean
function ShuntingJob:waitForCoupling(count, blindTime)
	if ShuntingJob.hasMoreVehicles(self:getTrainID(), count, self.waitingSince, blindTime) then
		self.coupledAt = _Ticks
		return true
	end
	if not self.couplingTold and _Ticks >= self.waitingSince + ShuntingJob.COUPLING_LIMIT then
		self.couplingTold = true
		self:say(Message(self.NOT_COUPLED, {track = assert(self.current).target, seconds = ShuntingJob.COUPLING_LIMIT}), NotificationColor.ORANGE)
	end
	return false
end

---Starts the rest of the move of `:startMove()` from the track the train has changed its direction on, its route allowed after the given
---number of seconds, e.g. the time of the cab change: to the next track it changes its direction on, if any, or else to the target.
---@protected
---@param delay integer The seconds.
function ShuntingJob:startMoveOn(delay)
	local afterTurn = assert(self.afterTurn)
	self.turned = true
	local next = afterTurn.turn.next
	if next then
		self.afterTurn = {turn = next, target = afterTurn.target}
		self.current = ShuntingJob.newMove(afterTurn.turn.start, next.via)
	else
		self.afterTurn = nil
		self.current = ShuntingJob.newMove(afterTurn.turn.start, afterTurn.target)
	end
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + delay
end

---Returns whether the moves have finished, or have been stopped.
---@return boolean
function ShuntingJob:isDone()
	return self.state == "done"
end

---Stops the moves, e.g. when they are stopped by the player, or their train is gone. The routes which have been set stay.
function ShuntingJob:stop()
	if self.current then
		self:stopWatching(self.current)
	end
	self:releaseWay()
	self:releaseHolds()
	self.state = "done"
end

---Sends a command to the driver of the train, on the given track, and to no other vehicle (see `TrainCommands.findDriver()`).
---If it cannot be sent, e.g. as the train is not there, the moves stop, see `:tellNotSent()`. Returns whether it has been sent.
---@protected
---@param trackID string? The track the driver is on, or `nil` for the track of this job.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function ShuntingJob:sendCommand(trackID, str, num1, num2)
	local sent, problem = TrainCommands.send(_Obj:assertGetTrack(trackID or self.trackID), str, num1, num2, self.timetableID)
	if not sent then
		self:tellNotSent(str, num1, num2, problem)
	end
	self:noteCoupling(str, num2)
	return sent
end

---Tells the driver to couple to the cars at the end of the given move, whose route has just been set (`Shunt <num1> <num2>`). If the track
---behind the train leads on with no semaphore, e.g. onto a line (see `ShuntingJob.leadsOnUnguarded()`), they are told only once the train has
---passed the last semaphore on its route (see `:coupleOncePassed()`): until then it goes by the shunting signals alone. A driver told to couple
---also looks at the semaphores behind the train, until there is none before the cars, and one letting trains go, e.g. of the block signaling,
---makes them change the direction, over and over.
---Returns whether the moves go on: `false` if the command has not been sent, so that they have stopped.
---@protected
---@param move ShuntingMove The move.
---@param trackID string? The track the driver is on, see `:sendCommand()`.
---@param num1 integer The first parameter of the command.
---@param num2 integer The second parameter: the couplers.
---@return boolean
function ShuntingJob:tellToCouple(move, trackID, num1, num2)
	local rear = _Obj.trainTracker:getReversedHead(self:getTrainID())
	if move.lastTracks and rear and rear.tile and rear.dir and ShuntingJob.leadsOnUnguarded(self.schematic, rear.track, rear) then
		move.couplesLater = {num1 = num1, num2 = num2}
		return true
	end
	return self:sendCommand(trackID, "Shunt", num1, num2)
end

---Tells the driver to couple to the cars at the end of the given move, told so late (see `:tellToCouple()`), once the front of the train is past
---the last semaphore on the route, or the train has cleared it. Returns whether the moves go on, see `:tellToCouple()`.
---@private
---@param move ShuntingMove The move.
---@return boolean
function ShuntingJob:coupleOncePassed(move)
	local head = _Obj.trainTracker:getHead(self:getTrainID())
	if not (head and assert(move.lastTracks)[head.track]) and not self:isMoveDone(move) then
		return true
	end
	local command = assert(move.couplesLater)
	move.couplesLater = nil
	return self:sendCommand(head and head.track, "Shunt", command.num1, command.num2)
end

---Notes whether the driver goes on the current move told to couple to the cars at its end, by the given command sent, see `:goPastStop()`.
---@private
---@param str string The command string.
---@param num2 number The second parameter: the couplers, or 0.
function ShuntingJob:noteCoupling(str, num2)
	if self.current and str == "Shunt" then
		self.current.coupling = num2 ~= 0
	end
end

---Sends a command to the given vehicle with the driver of the given train, for a class derived which finds the driver wherever the train is,
---or stops the moves if the driver has not been found, see `:tellNotSent()`. Returns whether it has been sent.
---@protected
---@param driver TDynamicObject*? The vehicle with the driver, if found.
---@param trainID string The train.
---@param trackID string The track the train is on, for the log and the client.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function ShuntingJob:sendToDriver(driver, trainID, trackID, str, num1, num2)
	if not driver then
		self:tellNotSent(str, num1, num2, Message("track.noDriverOf", {train = trainID, track = trackID}))
		return false
	end
	TrainCommands.sendTo(driver, trackID, str, num1, num2, trainID)
	self:noteCoupling(str, num2)
	return true
end

---Tells the client that the given command has not been sent, for the given reason, and stops the moves, as they would go on without the train.
---@protected
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@param problem (string|Message)? Why it has not been sent, see `TrainCommands.send()`.
function ShuntingJob:tellNotSent(str, num1, num2, problem)
	self:fail(Message(self.CANNOT_SEND, {command = string.format("%s %s %s", str, num1, num2), problem = problem}))
end

---Stops the moves before they have finished, for the given reason, which the client is told, and which is kept (see `problem`).
---@protected
---@param problem Message Why the moves stop.
function ShuntingJob:fail(problem)
	self.problem = problem
	self:say(problem, NotificationColor.RED)
	self:stop()
end

---Sets the route of the given move, or as much of it as possible. The rest is tried again on the next update.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:setRoute(move)
	if move.way then
		self:setWay(move)
		return
	end
	local startTile = move.start and self.schematic.index:getSemaphore(move.start)
	local target = self.schematic:getPathTarget(move.target, PathMode.SHUNT)
	local route = startTile and target and self.schematic:pathfindTiles(startTile, target, PathMode.SHUNT, false, self:isElectrified(), self:getHolderKey())
	if not route or self:waitsForDriverBehind(move, startTile) or not self:mayUseRoute(route, move.target) then
		return
	end
	local zoneSet = self:setZoneSwitches(assert(startTile))
	if not zoneSet then
		return
	end
	local success, dispatched = self.schematic:setRoute(route)
	if success or dispatched > 0 then
		move.routeSetAt = move.routeSetAt or _Ticks
		move.progressAt = _Ticks
	end
	for i = 1, dispatched do
		for trackID, _ in pairs(route.itineraries[i].tracks) do
			self:watch(move, trackID)
		end
	end
	if success then
		move.routeSet = true
		move.lastTracks = route.itineraries[#route.itineraries].tracks
		self:onRouteSet(move)
	elseif dispatched > 0 then
		-- Continue from the semaphore where the dispatched part ends.
		move.start = route.itineraries[dispatched + 1].semaphore
	end
end

---Adds the tracks behind the given semaphore tile, from where a driver reaches it without another semaphore, to the given set: going back from it
---through a switch zone (see `ShuntingJob.isZone()`) in all directions of its switches, the tracks of the zone and the ones it leads to, e.g.
---Iz100, 101 and 102 behind Tm11 at Rembertów. Nothing is added if the semaphore has no zone behind it.
---@param startTile Tile The semaphore tile.
---@param tracks table<string, true> The set.
function ShuntingJob.addTracksBehind(startTile, tracks)
	local dir = _Dir.invertDir(assert(startTile:getSemaphoreDirection()))
	local first = startTile:getNeighbor(dir)
	if not first or not ShuntingJob.isZone(startTile.schematic, first.trackID) then
		return
	end
	local visited = {}
	local function follow(tile, inDir, depth)
		if visited[tile] then
			return
		end
		visited[tile] = true
		if tile.trackID then
			tracks[tile.trackID] = true
		end
		if depth >= ZONE_LIMIT or not ShuntingJob.isZone(tile.schematic, tile.trackID) then
			return
		end
		for i, next in ipairs(getNextTiles(tile, inDir)) do
			follow(next.tile, next.dir, depth + 1)
		end
	end
	follow(first, dir, 0)
end

---Returns whether the given name of a driver's train, as the simulator gives it, is of a train this job moves or works with, see
---`:waitsForDriverBehind()`: its own.
---@protected
---@param name string The name, in lower case.
---@return boolean
function ShuntingJob:isOwnDriver(name)
	return name == self:getTrainID():lower()
end

---Returns whether the given move must wait for a driver of another train, e.g. another shunting locomotive, standing behind a semaphore
---with a switch zone behind it, as both would go on its signal: the AI drivers in shunting go on any shunting signal in front of them, not
---only on the one set for them. So a route does not start from such a semaphore (the given one) while another driver is behind it, and no
---move goes to a track behind such a semaphore, while another driver is behind it, e.g. into Rembertów 101 while another locomotive waits on 102
---to leave through Tm11. The log is told once which driver it waits for, and the client once it has waited for `BEHIND_LIMIT`.
---@protected
---@param move ShuntingMove The move.
---@param startTile Tile? The semaphore tile its route starts on, if it has one.
---@return boolean
function ShuntingJob:waitsForDriverBehind(move, startTile)
	local tracks = {}
	if startTile then
		ShuntingJob.addTracksBehind(startTile, tracks)
	end
	for i, exit in ipairs(ShuntingJob.getZoneExits(self.schematic, move.target)) do
		ShuntingJob.addTracksBehind(exit.tile, tracks)
	end
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(tracks)) do
		local track = _Obj:getTrack(trackID)
		if track then
			for j, vehicle in ipairs(track:getVehicles()) do
				local name = _API:trainGetName(vehicle)
				if name and not self:isOwnDriver(name:lower()) then
					if move.behind ~= name then
						move.behind, move.behindSince, move.behindTold = name, _Ticks, false
						self:say(Message("shunting.waitsBehind", {target = move.target, train = name, track = trackID}))
					elseif not move.behindTold and _Ticks - move.behindSince >= ShuntingJob.BEHIND_LIMIT then
						move.behindTold = true
						self:say(Message("shunting.waitsBehind", {target = move.target, train = name, track = trackID}), NotificationColor.ORANGE)
					end
					return true
				end
			end
		end
	end
	move.behind = nil
	return false
end

---Sets the switches of the switch zone between the track the train is on and the given semaphore (see `ShuntingJob.isZone()`) on the way
---from that track, if the track is left through one. Returns `false` if they cannot be set now: the zone is occupied by something else than
---the train, a part of another route, or a switch is forced; they are tried again on the next update.
---@private
---@param startTile Tile The semaphore tile the route starts on.
---@return boolean
function ShuntingJob:setZoneSwitches(startTile)
	local dir = _Dir.invertDir(assert(startTile:getSemaphoreDirection()))
	local first = startTile:getNeighbor(dir)
	if not first or not ShuntingJob.isZone(self.schematic, first.trackID) then
		return true
	end
	-- Going back from the semaphore, to a track the train is on.
	local function isOnTrain(tile)
		local track = tile.trackID and _Obj:getTrack(tile.trackID)
		return track ~= nil and _Obj.trainTracker:isOnTrack(self:getTrainID(), track)
	end
	local path = {}
	if not findZonePath(first, dir, isOnTrain, function() return false end, path) then
		return true
	end
	return self:setSwitches(path)
end

---Sets the switches on the given tiles of a switch zone (see `ShuntingJob.isZone()`) as the directions tell. Returns `false` if they cannot be
---set now: a track of the zone is occupied by something else than the train, a part of a route, held for another move, or a switch is forced.
---@private
---@param path Path The tiles, with the directions.
---@return boolean
function ShuntingJob:setSwitches(path)
	for i, node in ipairs(path) do
		local track = assert(_Obj:getTrack(node.tile.trackID))
		if track.reserved or TrackHold.isOthers(_Obj:getTrackHold(track.id), self:getHolderKey())
			or (track.occupied and not _Obj.trainTracker:isOnTrack(self:getTrainID(), track)) then
			return false
		end
	end
	for i, node in ipairs(path) do
		for suffix, state in pairs(node.tile:getSwitchStatesForDirections(node.dir1, node.dir2)) do
			local switch = node.tile.switchID and _Obj:getSwitch(node.tile.switchID .. suffix)
			if switch and switch.state ~= state then
				local switched = switch:setState(state)
				if not switched then
					return false
				end
			end
		end
	end
	return true
end

---Returns whether the given way without a semaphore can be gone now: no train needs its tracks or the target track soon (see `:mayUseRoute()`).
---@private
---@param way ShuntingWay The way.
---@param target string The track it goes to.
---@return boolean
function ShuntingJob:mayUseWay(way, target)
	local trackIDs = {target}
	for i, trackID in ipairs(way.tracks) do
		table.insert(trackIDs, trackID)
	end
	local train, isAnother = self:findTrainBefore(trackIDs, target)
	if isAnother then
		self:say(Message("shunting.wayWaitsForTrain", {tracks = table.concat(way.tracks, ", "), train = train}))
	end
	return train == nil
end

---Starts the given move along its way without a semaphore (see `ShuntingWay`), if it can be gone now: sets the switches of the zone, reserves
---its tracks, so that no route is set through them, and tells the driver to go (`ShuntVelocity`), as a shunting signal would. The driver
---is told to stop once the move is done, see `:stopOnWay()`. The tracks are released as the train enters them, or when the moves stop.
---@private
---@param move ShuntingMove The move.
function ShuntingJob:setWay(move)
	local way = assert(move.way)
	-- No way over or onto a track held for another move.
	local key = self:getHolderKey()
	if TrackHold.isOthers(_Obj:getTrackHold(move.target), key) then
		return
	end
	for i, trackID in ipairs(way.tracks) do
		if TrackHold.isOthers(_Obj:getTrackHold(trackID), key) then
			return
		end
	end
	if self:waitsForDriverBehind(move, nil) then
		return
	end
	local allowed = self:mayUseWay(way, move.target)
	if not allowed then
		return
	end
	local set = self:setSwitches(way.path)
	if not set then
		return
	end
	local sent = self:sendCommand(self.trackID, "ShuntVelocity", ShuntingJob.WAY_SPEED, 0)
	if not sent then
		return
	end
	self.wayTracks = {}
	for i, trackID in ipairs(way.tracks) do
		local track = assert(_Obj:getTrack(trackID))
		if not track.occupied then
			track:reserve()
			table.insert(self.wayTracks, trackID)
		end
		self:watch(move, trackID)
	end
	move.routeSet = true
	move.routeSetAt = _Ticks
	move.progressAt = _Ticks
	self:onRouteSet(move)
end

---Tells the driver to stop, once the given move along a way without a semaphore is done (see `:setWay()`), and releases its tracks.
---Returns whether the driver has been told; if not, the moves have stopped.
---@private
---@param move ShuntingMove The move.
---@return boolean
function ShuntingJob:stopOnWay(move)
	self:releaseWay()
	return self:sendCommand(self.trackID, "ShuntVelocity", 0, 0)
end

---Releases the tracks reserved for a way without a semaphore (see `:setWay()`) which the train has not entered.
---@private
function ShuntingJob:releaseWay()
	if self.wayTracks then
		for i, trackID in ipairs(self.wayTracks) do
			local track = _Obj:getTrack(trackID)
			if track and track.reserved and not track.occupied then
				track:unreserve()
			end
		end
	end
	self.wayTracks = nil
end

---Starts watching the given track of the route of the given move, to know when the train has gone over it.
---The track is watched for being occupied, as a short track could be occupied for less time than between two updates.
---@private
---@param move ShuntingMove The move.
---@param trackID string The track ID.
function ShuntingJob:watch(move, trackID)
	local track = _Obj:getTrack(trackID)
	if not track or move.tracks[trackID] then
		return
	end
	move.tracks[trackID] = true
	if track.occupied then
		move.passed[trackID] = true
	end
	track:monitor("busy", ShuntingJob.onTrackBusy, self, move, trackID)
end

---Executed when a watched track of the route of a move is occupied.
---@private
---@param move ShuntingMove The move.
---@param trackID string The track ID.
function ShuntingJob:onTrackBusy(move, trackID)
	move.passed[trackID] = true
	move.setOff = true
	move.progressAt = _Ticks
end

---Tells the client once that the train has not set off on the given move: its route, or the first part of it, has been set `SET_OFF_LIMIT`
---ago, and the train has neither entered a track of it nor left one it had been on, e.g. as its driver has not taken the shunting signal.
---Also once that it has stopped on its way: its whole route is set, and for `STANDING_LIMIT` it has neither entered a track of it nor left
---one, e.g. as a semaphore of the route shows nothing in the simulator, having a wrong name. A train standing on the target track is not
---on its way any more, e.g. coupling to the cars there. The moves go on, as the driver may still set off. Called on each update while
---the move is under way.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:checkSetOff(move)
	if not move.routeSetAt then
		return
	end
	local freed = 0
	for trackID, _ in pairs(move.passed) do
		local track = _Obj:getTrack(trackID)
		if track and not track.occupied then
			freed = freed + 1
		end
	end
	if freed > (move.freed or 0) then
		move.setOff = true
		move.progressAt = _Ticks
	end
	move.freed = freed
	local standing = _Ticks - (move.progressAt or move.routeSetAt)
	if not move.setOff and not move.setOffTold and standing >= self.SET_OFF_LIMIT then
		move.setOffTold = true
		self:say(Message(self.NOT_SET_OFF, {target = move.target, seconds = self.SET_OFF_LIMIT}), NotificationColor.ORANGE)
	elseif move.setOff and move.routeSet and not move.stoppedTold and standing >= self.STANDING_LIMIT and not self:isOnTarget(move) then
		move.stoppedTold = true
		self:say(Message(self.STANDING, {target = move.target, seconds = self.STANDING_LIMIT}), NotificationColor.ORANGE)
	end
end

---Tells the driver to go on shunting (`Shunt -1 0`), once on each track, if the train has stood for `STOP_STAND_TIME` on its way on a track of
---the station it stops at next: a driver told to shunt while standing at the W4 of that stop does not look at it any more, but one told so on
---a track without a W4, e.g. a freight track, stops at the one of a platform track on the way, and drives as a train again (MaSzyna
---`shuntAtStop`). A driver told to couple to the cars at the end of the move does not look at the W4, and would not couple after the command.
---The driver does not wait for a signal (`-2`), as the whole route is set: with the last one behind, the train may still stand on the switches.
---
---TODO: This is a workaround: a real locomotive would not stop there at all. To be removed once the simulator does not look at the W4 while the
---driver shunts by a command, wherever the command has been given, until told to drive as a train again.
---@protected
---@param move ShuntingMove The move, whose route is set.
function ShuntingJob:goPastStop(move)
	if move.coupling or not move.setOff or not _API:canReadVelocity() then
		return
	end
	local trainID, tracker = self:getTrainID(), _Obj.trainTracker
	local head, timetable = tracker:getHead(trainID), _Obj:getTimetable(trainID)
	local stop = timetable and not timetable:isFinished() and timetable.stations[timetable.currentStation]
	if not head or not stop or move.toldOn == head.track or _MapIndex:getStationForTrack(head.track) ~= stop.name then
		return
	end
	local stood = tracker:hasStood(trainID, head.track, ShuntingJob.STOP_STAND_TIME)
	if not stood then
		return
	end
	move.toldOn = head.track
	_Log.write(string.format("%s stands on %s on its way to %s: its driver is told to go on shunting", trainID, head.track, move.target), Severity.INFO)
	self:sendCommand(head.track, "Shunt", -1, 0)
end

---Returns whether the train is on the target track of the given move, as the train tracker knows it.
---@private
---@param move ShuntingMove The move.
---@return boolean
function ShuntingJob:isOnTarget(move)
	local target = _Obj:getTrack(move.target)
	return target ~= nil and _Obj.trainTracker:isOnTrack(self:getTrainID(), target)
end

---Stops watching the tracks of the route of the given move.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:stopWatching(move)
	for trackID, _ in pairs(move.tracks) do
		local track = _Obj:getTrack(trackID)
		if track then
			track:unmonitor("busy", self)
		end
	end
end

---Releases the target track of the given move once it is done, if it is still reserved: a track occupied already when the route has been set,
---e.g. by the cars the train couples to, is not freed of the reservation by the train entering it (see `Track:busy()`), and the reservation
---would keep the next routes from being set there, e.g. the next move of a shunting bringing the cars back to that track.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:releaseTarget(move)
	local target = _Obj:getTrack(move.target)
	if target and target.reserved and target.occupied then
		target:unreserve()
	end
end

---Returns whether the train has cleared the route of the given move: the target track is occupied, and all the other tracks of the route
---have been occupied and are free again, e.g. the switches it goes back through. The target track alone does not tell it,
---as e.g. on the last move of a run-around the cars of the train keep it occupied all the time.
---@protected
---@param move ShuntingMove The move.
---@return boolean
function ShuntingJob:isMoveDone(move)
	local target = _Obj:getTrack(move.target)
	if not (target and target.occupied) then
		return false
	end
	for trackID, _ in pairs(move.tracks) do
		local track = _Obj:getTrack(trackID)
		if trackID ~= move.target and track and (not move.passed[trackID] or track.occupied) then
			return false
		end
	end
	return true
end

return ShuntingJob
