local ShuntingJob = require("lua.Shunting.ShuntingJob")
local TrackHold = require("lua.core.TrackHold")
local ShuntingLength = require("lua.Shunting.ShuntingLength")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local TrainTracker = require("lua.TrainTracker")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHolds = require("lua.Dispatcher.TrackHolds")

---A shunting locomotive takes the cars standing on one track to another one ("manewry"), and goes back to the track it has come from.
---
---The locomotive is a vehicle with a driver placed in the scenery, e.g. by the trainsets of the timetable file (see `Circulations`), and it is
---known by its name in the scenery (see `API:vehicleGetSceneryName()`), e.g. `SM42-550`. Its driver gets a technical timetable of that name,
---which is not a timetable of a train: the train tracker follows the locomotive by it, while no dispatcher leads it. The timetable starts
---in the shunting mode (see `TrainCommands.SHUNTING_START_SPEED`), and its stations are not in the scenery, so the driver never reaches
---their W4 and never drives as a train: it stays shunting, and keeps the name.
---
---The moves (see `ShuntingStep`), planned once the direction of the locomotive is known:
---1. To the cars, with the command to couple to them at the end of the route (`Shunt -2 <couplers>`), and waiting until they have been coupled.
---   If only a given number of the cars is taken, the locomotive is uncoupled from the rest (`Shunt <count> 0`), which stay on their track:
---   the cars nearest to it go with it (see `count`).
---2. With the cars to the target track: pushing them on through the other end of their track, or pulling them back the way the locomotive has
---   come, either straight to the target track, or to a head track first, from which it pushes them there (see `ShuntingTask.findTransfer()`).
---   Cars standing on the target track already are coupled to the ones brought, if the task says so (see `couple`): the cars are pushed to them
---   with the command to couple (`Shunt -2 <couplers>`).
---3. Once they stand there, the locomotive is uncoupled (`Shunt 0 0`), and goes back to the track it has come from.
---The driver goes the way it faces: before a move the other way, it is told to change the direction (`Change_direction`).
---If the locomotive alone cannot go straight to the cars from the side the rest of the moves needs, or straight back home, it may go through
---a track it changes its direction on (`reverse`), e.g. from Rembertów 18 to the cars on 10 through 8a, as the sidings 101 and 102 are reached
---only from the other side. Only if no moves without it can be planned (see `:plan()`). So it may go back for the next piece of the cars too
---(see `:planPiece()`), e.g. from Rembertów 102 to the cars on 12 through 16.
---
---The lengths are checked (see `ShuntingLength`): the cars with the locomotive, which is uncoupled there, have to fit on the free part
---of the target track, and on the head track the cars are pulled to. Before the locomotive has coupled to them, the cars taken are not known,
---so the longest ones are counted. The cars may be as many as fit on the target track (see `fill`), counted once the locomotive has coupled
---to them, by its consist. If the cars fit on no head track, they may be taken in pieces (see `pieces`): as many as fit there each time, or
---the fewest pieces of about the same number of the cars, as chosen at random; each piece is coupled to the one before it on the target
---track, and the locomotive goes back for the next one from there. A length which is not known is taken to fit.
---
---The shunting gives way to the trains: the route of a move is set only if no train needs any of its tracks before the move has cleared them
---(see `DispatcherTrain.findTrainNeedingTrack()`, `:getMoveTime()`); a train still far away, though planned, does not stop it. Its tracks are held for it (see `TrackHolds`), so that no other move goes there, e.g. of another
---shunting locomotive: the track of the cars and the target track from its start (see `Objects:createShuntingTask()`), and the head track
---and the tracks the locomotive changes its direction on once the moves have been planned through them, which skips the ones held for others,
---or waits for one if no other one will do. The track of the cars and the head track are released once they are not needed any more
---(see `:releaseUnneeded()`), a track changed the direction on once the locomotive has left it (see `:releaseLeftReversal()`), and the target
---track once the shunting has finished. If the dispatcher releases one of them, the shunting stops (see `:onHoldReleased()`).
---
---The shunting may be tied to a train standing on the track of the cars or on the target track (see `train`), e.g. by a shunting program
---(see `ShuntingProgram`): the locomotive comes to that track from the end away from the front of the train, where its locomotive is, to take
---its cars, or to bring the cars to it, and it does not give way to that train.
---@class ShuntingTask : ShuntingJob
---@overload fun(schematic: Schematic, trackID: string, locomotive: string, from: string, to: string, couplers: integer, count: integer?, couple: boolean?, train: string?, options: ShuntingTaskOptions?): ShuntingTask
local ShuntingTask = ShuntingJob:derive("ShuntingTask")

ShuntingTask.CANNOT_SEND = "shunting.cannotSend"
ShuntingTask.NOT_SET_OFF = "shunting.notSetOff"
ShuntingTask.STANDING = "shunting.standing"
---How fast a move is taken to go on the average, in meters per second (about 15 km/h), with the time to start and to stop (`MOVE_MARGIN`,
---in seconds), to tell when it clears its tracks, see `:getMoveTime()`.
ShuntingTask.MOVE_SPEED = 4
ShuntingTask.MOVE_MARGIN = 120
---The length taken for a track whose length is not known, and for the train of the shunting if its length is not known, in meters.
ShuntingTask.UNKNOWN_TRACK_LENGTH = 150
ShuntingTask.UNKNOWN_TRAIN_LENGTH = 100

---How many seconds to wait after the locomotive has coupled to the cars, or been uncoupled from them, before its next move.
local COUPLING_DELAY = 10
---How many seconds to wait for the direction of the locomotive to be known before the shunting stops.
local DIRECTION_LIMIT = 60
---How many seconds to wait for the locomotive to be uncoupled from the cars which stay on their track before the shunting stops.
local CUT_LIMIT = 120
---How likely the cars taken in pieces are split into the fewest pieces of about the same number of the cars, rather than as many cars
---as fit each time (see `ShuntingLength.split()`).
local EQUAL_PIECES_CHANCE = 0.75

---The options of a shunting: whether it takes as many cars as fit on the target track (`fill`), and whether it may take them in pieces
---when they fit on no head track (`pieces`).
---@alias ShuntingTaskOptions {fill: boolean?, pieces: boolean?}

---What a move of the shunting is for: to the cars (`fetch`), with them (`transfer`), back to the track the locomotive has come from (`back`),
---or alone to a track it changes its direction on, on the way to the cars or back (`reverse`).
---@alias ShuntingStepRole "fetch"|"transfer"|"reverse"|"back"

---A move of the shunting: the move itself, whether the driver changes the direction before it, and what it is for.
---Also, after a move to a track to change the direction on, whether that track has been seen left.
---@alias ShuntingStep {move: ShuntingMove, changeDirection: boolean, role: ShuntingStepRole, directionChanged: boolean?, left: boolean?}

---A way of the locomotive alone through a track it changes its direction on, see `ShuntingTask:findReversals()`: its two steps, where
---the locomotive arrives at its end, and the track changed the direction on; or through two such tracks, the first one as `firstVia`,
---see `ShuntingTask:findDoubleReversals()`; and how long the way is, in the tiles of its paths.
---@alias ShuntingReversal {steps: ShuntingStep[], arrival: TrainHead, via: string, firstVia: string?, length: integer}

---Where a shunting starts: the schematic its moves are planned on, the name of the locomotive in the scenery, and the vehicle with its driver.
---@alias ShuntingTaskStart {schematic: Schematic, locomotive: string, driver: TDynamicObject*}

---A way on from a track the locomotive changes its direction on, see `ShuntingTask:findWayOn()`: the semaphore it starts from, its path,
---and where the locomotive arrives.
---@alias ShuntingWayOn {start: Tile, path: Path, arrival: TrainHead}

---Returns a new step of the shunting.
---@param start Tile The semaphore the move starts from.
---@param target string The track it goes to.
---@param changeDirection boolean Whether the driver changes the direction before it.
---@param role ShuntingStepRole What it is for.
---@return ShuntingStep
local function newStep(start, target, changeDirection, role)
	return {move = ShuntingJob.newMove(assert(start.semaphoreID), target), changeDirection = changeDirection, role = role}
end

---Returns new steps the same as the given ones, not started yet, e.g. to do them again for the next piece: the steps are changed as they are done.
---@param steps ShuntingStep[] The steps.
---@return ShuntingStep[]
local function copySteps(steps)
	local copies = {}
	for i, step in ipairs(steps) do
		local move = step.move
		copies[i] = {move = ShuntingJob.newMove(move.start, move.target, move.way), changeDirection = step.changeDirection, role = step.role}
	end
	return copies
end

---Appends the given steps to the other given ones, and returns them.
---@param steps ShuntingStep[] The steps appended to.
---@param more ShuntingStep[] The steps appended.
---@return ShuntingStep[]
local function appendSteps(steps, more)
	for i, step in ipairs(more) do
		table.insert(steps, step)
	end
	return steps
end

---Sorts the given ways by their lengths, the shortest first, and the ones of the same length by the given order, and returns them.
---@param reversals ShuntingReversal[] The ways.
---@param order table<ShuntingReversal, integer> The place of each of them.
---@return ShuntingReversal[]
local function sortReversals(reversals, order)
	table.sort(reversals, function(a, b)
		if a.length ~= b.length then
			return a.length < b.length
		end
		return order[a] < order[b]
	end)
	return reversals
end

---Returns a new step along the given way without a semaphore to the given track, see `ShuntingWay`.
---@param way ShuntingWay The way.
---@param target string The track the step goes to.
---@param role "fetch"|"transfer"|"back" What the step is for.
---@return ShuntingStep
local function newWayStep(way, target, role)
	return {move = ShuntingJob.newMove(nil, target, way), changeDirection = not way.ahead, role = role}
end

---Returns where the shunting of the locomotive standing on the given track starts, taking the cars from the first given track to the second one,
---or `nil` and why it cannot start: no or more than one driver stands on the track, it is a train with a timetable, the simulator does not tell
---the name of the locomotive, it is shunting already, or the tracks are not different shunting targets of one schematic.
---@param track Track The track the locomotive stands on.
---@param from string The track the cars stand on.
---@param to string The track the cars are taken to.
---@param inProgress table<string, ShuntingTask> The shunting in progress, keyed by the names of the locomotives.
---@return ShuntingTaskStart?, Message?
function ShuntingTask.check(track, from, to, inProgress)
	local driver, problem = TrainCommands.findDriver(track)
	if not driver then
		return nil, problem
	end
	local name = _API:trainGetName(driver)
	local locomotive = _API:vehicleGetSceneryName(driver)
	if name and _Obj:getTimetable(name) then
		return nil, Message("shunting.isTrain", {train = name})
	elseif not locomotive then
		return nil, Message("shunting.noSceneryName")
	elseif inProgress[locomotive] then
		return nil, Message("shunting.inProgress", {locomotive = locomotive})
	elseif track.id == from or track.id == to or from == to then
		return nil, Message("shunting.sameTrack")
	end
	local schematic = nil
	for i, trackID in ipairs({track.id, from, to}) do
		local shunting = _MapIndex:getShuntingSchematicForTrack(trackID)
		if not shunting then
			return nil, Message("shunting.noShuntTarget", {track = trackID})
		elseif schematic and shunting ~= schematic then
			return nil, Message("shunting.otherSchematic", {tracks = table.concat({track.id, from, to}, ", ")})
		end
		schematic = shunting
	end
	return {schematic = assert(schematic), locomotive = locomotive, driver = driver}
end

---Creates the shunting of the given locomotive standing on the given track. Call `:start()`.
---@param schematic Schematic The schematic the moves are planned on.
---@param trackID string The track the locomotive stands on, and comes back to.
---@param locomotive string The name of the locomotive in the scenery, also the name of its technical timetable.
---@param from string The track the cars stand on.
---@param to string The track the cars are taken to.
---@param couplers integer The couplers the locomotive couples to the cars with, see `ShuntingJob.FREIGHT_COUPLERS`, `ShuntingJob.PASSENGER_COUPLERS`.
---@param count integer? How many cars are taken, the ones nearest to the locomotive, or `nil` for all of them.
---@param couple boolean? Whether the cars are coupled to the ones standing on the target track, if there are any; `true` by default.
---@param train string? The timetable ID of the train standing on the track of the cars or on the target track, which the shunting is tied to.
---@param options ShuntingTaskOptions? Whether it takes as many cars as fit, and whether it may take them in pieces.
function ShuntingTask:new(schematic, trackID, locomotive, from, to, couplers, count, couple, train, options)
	ShuntingJob.new(self, schematic, trackID, locomotive)
	self.from = from
	self.to = to
	self.couplers = couplers
	---How many cars are taken, the ones nearest to the locomotive, or `nil` for all of them. The rest stays on their track, so the cars
	---are pulled out the way the locomotive has come (see `:findTransfer()`).
	---@type integer?
	self.count = count
	---Whether the cars are coupled to the ones standing on the target track, if there are any.
	self.couple = couple ~= false
	---The train standing on the track of the cars or on the target track, which the shunting is tied to, see `ShuntingTask`.
	---@type string?
	self.train = train
	---Whether as many cars are taken as fit on the target track, at most `count` if given, and on the head track if they are pulled there
	---without `pieces`; once the locomotive has coupled to them, `count` is how many (see `:countCars()`).
	self.fill = options ~= nil and options.fill == true
	---Whether the cars may be taken in pieces if they fit on no head track, see `ShuntingTask`.
	self.pieces = options ~= nil and options.pieces == true
	---Whether some cars stay on their track as not all of them fit (see `fill`), so that they are not pushed on through its other end.
	self.fillLimited = false
	---The length of the locomotive, the free part of the target track, and the cars taken with the locomotive, in meters, once the moves
	---are planned, if known (see `:checkLengths()`).
	---@type number?
	self.locomotiveLength = nil
	---@type number?
	self.targetSpace = nil
	---@type number?
	self.groupLength = nil
	---Why the moves cannot be planned, if it is the length of the head tracks (see `:findTransfer()`).
	---@type Message?
	self.lengthProblem = nil
	---The head track the cars are pulled to, and its length, when they are taken in pieces or as many as fit there.
	---@type string?
	self.headTrack = nil
	---@type number?
	self.headSpace = nil
	---The head track the moves have been planned through, held for the shunting until the cars have left it (see `:releaseUnneeded()`).
	---@type string?
	self.viaHead = nil
	---The tracks the locomotive alone changes its direction on (see `reverse`), as planned: on the way to the cars, for the first piece or
	---the current one, and on the way back. Held until it has left them (see `:releaseLeftReversal()`).
	---@type string?
	self.fetchVia = nil
	---The first of the two tracks the locomotive changes its direction on, on the way to the cars, if there are two.
	---@type string?
	self.fetchFirstVia = nil
	---@type string?
	self.backVia = nil
	---The ways back home through a track to change the direction on found while planning, by where the locomotive arrives on the target
	---track (see `:findBack()`).
	---@type table<string, ShuntingReversal|false>
	self.backReversals = {}
	---The ways on from the tracks changed the direction on found while planning, see `:findWayOn()`.
	---@type table<string, ShuntingWayOn|false>
	self.waysOn = {}
	---Whether any way leads on from a track to another one, found while planning, see `:leadsOnTo()`.
	---@type table<string, boolean>
	self.leadingOn = {}
	---The first head track, or track to change the direction on, skipped while planning, as it is held for another move: the moves wait for it
	---if no other one will do.
	---@type TrackHoldWait?
	self.heldHead = nil
	---The head track the planning waits for (see `heldHead`), since when, and whether the client has been told.
	---@type TrackHoldWait?
	self.trackWait = nil
	---@type integer?
	self.trackWaitSince = nil
	self.trackWaitTold = false
	---Whether the cars are taken in pieces, as planned (see `pieces`), how many cars each piece has, once the locomotive has coupled to them,
	---the number of the current piece, how many cars have been brought, and how many in all.
	self.pieceMode = false
	---@type integer[]?
	self.pieceCounts = nil
	self.piece = 1
	self.moved = 0
	---@type integer?
	self.total = nil
	---The steps after the move to the cars, done again for each piece, and where the front of the locomotive arrives on the track of the cars.
	---@type ShuntingStep[]?
	self.template = nil
	---@type Tile?
	self.fetchTile = nil
	---Since when the moves have been planned, as `_Ticks`, see `:updatePlanning()`.
	self.planningSince = 0
	---Where the train is entered from the end away from its front, as the moves are planned (see `:plan()`): its track, and the first tile of it
	---there on the schematic.
	---@type {track: string, tile: Tile}?
	self.trainEnd = nil
	---Whether the cars brought are being coupled to the ones on the target track (see `couple`), and how many vehicles the consist
	---of the locomotive has then.
	self.joining = false
	---@type integer?
	self.joinLength = nil
	---How many cars the locomotive has coupled to on their track, if known.
	---@type integer?
	self.carsCoupled = nil
	---Whether the locomotive has been told to be uncoupled from the cars which stay on their track, and when it has been, as `_Ticks`.
	self.cutSent = false
	---@type integer?
	self.cutAt = nil
	---@type "planning"|"moving"|"coupling"|"cutting"|"uncoupling"|"done"
	self.state = "planning"
	---The moves, once planned.
	---@type ShuntingStep[]
	self.steps = {}
	---The number of the current step.
	self.step = 0
	---When the shunting has started, as `_Ticks`.
	self.startedAt = 0
	---When the driver may be told to change the direction before the current move, as `_Ticks`.
	self.directionChangeAt = 0
	---How many vehicles the consist of the locomotive has before it couples to the cars (see `TrainTracker:getConsist()`), or `nil` if it is
	---not known: the coupling and the uncoupling are then waited for `ShuntingJob.BLIND_COUPLING_TIME`.
	---@type integer?
	self.consistLength = nil
	---When the locomotive is told to uncouple from the cars, as `_Ticks`, and whether it has been told.
	self.uncoupleAt = 0
	self.uncoupleSent = false
	---The train the route of the current move waits for, see `:mayUseRoute()`.
	---@type string?
	self.waitingFor = nil
	---Whether the shunting has finished: the cars are on the target track, and the locomotive is back. Not set if it has been stopped
	---or has failed (see `problem`).
	self.succeeded = false
end

---Returns the message about this shunting which tells the given one.
---@protected
---@param text Message The message.
---@return Message
function ShuntingTask:getMessage(text)
	return Message("shunting.message", {locomotive = self.timetableID, text = text})
end

---Starts the shunting: gives the driver the technical timetable named after the locomotive, if it does not have it yet, and tells it to wait
---for a signal. Returns whether it has started, and why not.
---@param driver TDynamicObject* The vehicle with the driver.
---@return boolean, Message?
function ShuntingTask:start(driver)
	local started = self.count and Message("shunting.startedCount", {from = self.from, to = self.to, count = self.count})
		or Message("shunting.started", {from = self.from, to = self.to})
	if _API:trainGetName(driver) ~= self.timetableID then
		local given, reason = self:giveTechnicalTimetable(driver, "M", "Manewry")
		if not given then
			return false, Message("shunting.timetableNotTaken", {problem = tostring(reason)})
		end
	end
	self.startedAt, self.planningSince = _Ticks, _Ticks
	self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY
	self:say(started, NotificationColor.GREEN)
	return true
end

---Returns who the tracks are held for by this shunting: its locomotive, see `ShuntingJob:getHolder()`.
---@return TrackHoldHolder, string
function ShuntingTask:getHolder()
	return TrackHoldHolder.SHUNTING, self.timetableID
end

---Stops the shunting, as the dispatcher has released the given track held for it, see `Objects:releaseTrackByHand()`.
---@param trackID string The track.
function ShuntingTask:onHoldReleased(trackID)
	if not self:isDone() then
		self:fail(Message("trackHold.releasedByDispatcher", {track = trackID}))
	end
end

---Returns whether a move arriving as given comes to the track of the train of the shunting from the end away from its front (see `trainEnd`),
---or does not go to that track, or the shunting has no train.
---@protected
---@param arrival TrainHead Where the front of the locomotive arrives.
---@return boolean
function ShuntingTask:arrivesAtTrainEnd(arrival)
	local trainEnd = self.trainEnd
	return not trainEnd or arrival.track ~= trainEnd.track or arrival.tile == trainEnd.tile
end

---Finds where the train of the shunting is entered from the end away from its front, on the schematic of the shunting (see `trainEnd`).
---Returns whether it is known, or whether the shunting has no train; `nil` if the direction of the train is not known yet.
---@protected
---@return boolean?
function ShuntingTask:findTrainEnd()
	if not self.train then
		return true
	end
	local head = _Obj.trainTracker:getHead(self.train)
	local boundary = (head and head.from) and self.schematic.index:getBoundary(head.from, head.track)
	if not (head and boundary) then
		return nil
	end
	self.trainEnd = {track = head.track, tile = boundary.tile}
	return true
end

---Returns the steps of the cars from their track, where the front of the locomotive arrives as given, to the target track,
---and of the locomotive back to its track, or `nil` if there are none. Tried in this order:
---1. pushing them on through the other end of their track, and going back from the target track the way the locomotive has come, unless
---   only some of the cars are taken: the rest stays in the way then;
---2. pulling them back the way it has come, straight to the target track, and going on from there through its other end, unless cars stand
---   on the target track: the locomotive would run into them;
---3. pulling them back to a free head track, also the one the locomotive has come from, and pushing them from there to the target track,
---   going back the way it has come: of the head tracks they fit on, the one of the shortest moves (see `:measureSteps()`).
---The occupancy of the tracks is ignored, as the cars and the locomotive move meanwhile: the routes are set only when they are free.
---If allowed, the locomotive may pull them, and go back alone, without a semaphore (see `ShuntingWay`), where no route leads.
---The cars are brought to a train standing on the target track only from the end away from its front (see `:arrivesAtTrainEnd()`).
---@param arrival TrainHead Where the front of the locomotive arrives on the track of the cars.
---@param allowWay boolean Whether ways without a semaphore may be gone.
---@param allowReversal boolean Whether the locomotive may go back through a track it changes its direction on, see `:findBack()`.
---@return ShuntingStep[]?
function ShuntingTask:findTransfer(arrival, allowWay, allowReversal)
	local schematic = self.schematic
	self.viaHead, self.backVia = nil, nil
	-- 1. Pushing them on.
	for i, ahead in ipairs(self:leavesCars() and {} or ShuntingJob.getSemaphoresAhead(schematic, self.from, arrival)) do
		local _, arrivalTo = ShuntingJob.findMove(schematic, self:isElectrified(), ahead.tile, self.to, true)
		if arrivalTo and self:arrivesAtTrainEnd(arrivalTo) then
			local back, backVia = self:findBack(arrivalTo, allowWay, allowReversal)
			if back then
				self.backVia = backVia
				return appendSteps({newStep(ahead.tile, self.to, false, "transfer")}, back)
			end
		end
	end
	-- 2. Pulling them straight there.
	local target = _Obj:getTrack(self.to)
	local pullsTo = (target and target.occupied) and {} or self:findPulls(arrival, self.to, allowWay)
	for i, pull in ipairs(pullsTo) do
		for j, onward in ipairs(ShuntingJob.getSemaphoresAhead(schematic, self.to, pull.arrival)) do
			local back = ShuntingJob.findMove(schematic, self:isElectrified(), onward.tile, self.trackID, true) and newStep(onward.tile, self.trackID, false, "back")
			if back and self:acceptsBack(back) then
				return {pull.step, back}
			end
		end
	end
	-- 3. Pulling them to a head track, and pushing them from there. The track of the locomotive is free by then, as it has left it for the cars.
	-- The head track of the shortest moves of the ones they fit on, or else the longest one, if they may be taken in pieces, or as many of them as fit there.
	local except = {[self.from] = true, [self.to] = true}
	local longest, shortest = nil, nil
	for j, head in ipairs(ShuntingJob.getShuntingTracks(schematic, except)) do
		local headTrack = _Obj:getTrack(head)
		local held = self:getOthersHold(head)
		if held then
			-- Held for another move, e.g. by another shunting locomotive: waited for only if no other one will do.
			self.heldHead = self.heldHead or {track = head, hold = held}
		end
		local steps, backVia = nil, nil
		if not held and (head == self.trackID or not (headTrack and headTrack.occupied)) then
			steps, backVia = self:findThroughHead(arrival, head, allowWay, allowReversal)
		end
		if steps then
			local space = ShuntingLength.getSpace(head, head == self.trackID)
			if not space or not self.groupLength or self.groupLength <= space then
				local length = self:measureSteps(steps)
				if not shortest or length < shortest.length then
					shortest = {steps = steps, head = head, backVia = backVia, length = length}
				end
			elseif not longest or space > longest.space then
				longest = {steps = steps, space = space, head = head, backVia = backVia}
			end
		end
	end
	if shortest then
		self.viaHead, self.backVia = shortest.head, shortest.backVia
		return shortest.steps
	elseif not longest then
		return nil
	elseif self.pieces or self.fill then
		self.headTrack, self.headSpace = longest.head, longest.space
		self.viaHead, self.backVia = longest.head, longest.backVia
		self.pieceMode = self.pieces
		self.fillLimited = self.fillLimited or not self.pieces
		return longest.steps
	end
	self.lengthProblem = Message("shunting.noHeadTrack", {length = ShuntingLength.round(assert(self.groupLength)), track = longest.head, space = ShuntingLength.round(longest.space)})
	return nil
end

---Returns how long the moves of the given steps are, in the tiles of their paths, whether the tracks are occupied or not: the ones of the ways
---without a semaphore as they are found, and the others from their semaphores.
---@private
---@param steps ShuntingStep[] The steps.
---@return integer
function ShuntingTask:measureSteps(steps)
	local length = 0
	for i, step in ipairs(steps) do
		local path = self:findPathOfMove(step.move)
		length = length + (path and #path or 0)
	end
	return length
end

---Returns the steps of pulling the cars back from their track, where the front of the locomotive arrives as given, to the given head track,
---pushing them from there to the target track, and going back, or `nil` if there are none, see `:findTransfer()`. Also the track
---the locomotive changes its direction on to go back, if any.
---@private
---@param arrival TrainHead Where the front of the locomotive arrives on the track of the cars.
---@param head string The head track.
---@param allowWay boolean Whether ways without a semaphore may be gone.
---@param allowReversal boolean Whether the locomotive may go back through a track it changes its direction on.
---@return ShuntingStep[]?, string?
function ShuntingTask:findThroughHead(arrival, head, allowWay, allowReversal)
	for i, pull in ipairs(self:findPulls(arrival, head, allowWay)) do
		for k, start2 in ipairs(ShuntingJob.getSemaphoresBehind(self.schematic, head, pull.arrival)) do
			local _, arrivalTo = ShuntingJob.findMove(self.schematic, self:isElectrified(), start2, self.to, true)
			if arrivalTo and self:arrivesAtTrainEnd(arrivalTo) then
				local back, backVia = self:findBack(arrivalTo, allowWay, allowReversal)
				if back then
					return appendSteps({pull.step, newStep(start2, self.to, true, "transfer")}, back), backVia
				end
			end
		end
	end
	return nil
end

---Returns whether some cars stay on their track: only a given number of them is taken, or as many as fit (see `fillLimited`).
---@private
---@return boolean
function ShuntingTask:leavesCars()
	return self.count ~= nil or self.fillLimited
end

---Returns the cars standing on their track which may be taken: all the vehicles there, but the ones with a drive of the train of the shunting
---standing there, e.g. its locomotive.
---@protected
---@return TDynamicObject*[]
function ShuntingTask:getCarsOnTrack()
	local track = _Obj:getTrack(self.from)
	local trainThere = self.trainEnd ~= nil and self.trainEnd.track == self.from
	local cars = {}
	if track then
		for i, vehicle in ipairs(track:getVehicles()) do
			local _, engineType = _API:vehicleGetData(vehicle)
			if not trainThere or not TrainTracker.isDrive(engineType) then
				table.insert(cars, vehicle)
			end
		end
	end
	return cars
end

---Checks whether the cars with the locomotive fit on the free part of the target track, see `ShuntingTask`: the longest ones of the given
---number, or all of them, or, taking as many as fit (see `fill`), at least one. Returns why not, if they do not.
---@protected
---@return Message?
function ShuntingTask:checkLengths()
	self.locomotiveLength = _Obj.trainTracker:getLength(self.timetableID)
	self.targetSpace = ShuntingLength.getSpace(self.to)
	self.groupLength, self.fillLimited, self.lengthProblem = nil, false, nil
	local locomotive, space = self.locomotiveLength, self.targetSpace
	local cars = self:getCarsOnTrack()
	local length = self.count and ShuntingLength.sumLongest(cars, self.count) or ShuntingLength.sum(cars)
	if not locomotive or not length then
		return nil
	end
	self.groupLength = locomotive + length
	if not space or self.groupLength <= space then
		return nil
	elseif self.fill then
		local shortest = ShuntingLength.shortest(cars)
		if shortest and locomotive + shortest > space then
			return Message("shunting.noRoom", {track = self.to, free = ShuntingLength.round(space)})
		end
		-- The most the cars taken may be.
		self.groupLength, self.fillLimited = space, true
		return nil
	end
	local values = {count = self.count, length = ShuntingLength.round(self.groupLength), track = self.to, free = ShuntingLength.round(space)}
	return Message(self.count and "shunting.tooLong" or "shunting.allTooLong", values)
end

---Returns the ways of pulling the cars back from their track, where the front of the locomotive arrives as given, to the given track: the steps,
---each with where the front of the locomotive arrives there. By routes from the semaphores behind it first, then, if allowed, by a way without
---a semaphore (see `ShuntingWay`).
---@private
---@param arrival TrainHead Where the front of the locomotive arrives on the track of the cars.
---@param trackID string The track to pull them to.
---@param allowWay boolean Whether a way without a semaphore may be gone.
---@return {step: ShuntingStep, arrival: TrainHead}[]
function ShuntingTask:findPulls(arrival, trackID, allowWay)
	local pulls = {}
	for i, start in ipairs(ShuntingJob.getSemaphoresBehind(self.schematic, self.from, arrival)) do
		local _, arrivalTo = ShuntingJob.findMove(self.schematic, self:isElectrified(), start, trackID, true)
		if arrivalTo then
			table.insert(pulls, {step = newStep(start, trackID, true, "transfer"), arrival = arrivalTo})
		end
	end
	local way = allowWay and ShuntingJob.findSignallessWay(self.schematic, self.from, arrival, trackID) or nil
	if way and not way.ahead then
		table.insert(pulls, {step = newWayStep(way, trackID, "transfer"), arrival = way.arrival})
	end
	return pulls
end

---Returns the steps of the locomotive back home from the target track, where it arrives as given: by a route from a semaphore behind it, or,
---if allowed, by a way without a semaphore (see `ShuntingWay`), or else, if allowed, through a track it changes its direction on
---(see `:findReversals()`), or `nil` if there are none. Also the track changed the direction on, if any. Only the ways whose last step
---the shunting accepts (see `:acceptsBack()`).
---@protected
---@param arrival TrainHead Where the front of the locomotive arrives on the target track.
---@param allowWay boolean Whether a way without a semaphore may be gone.
---@param allowReversal boolean Whether the way may go through a track the locomotive changes its direction on.
---@return ShuntingStep[]?, string?
function ShuntingTask:findBack(arrival, allowWay, allowReversal)
	local back = ShuntingJob.findReturn(self.schematic, self:isElectrified(), self.to, arrival, self.trackID, nil, true)
	local backStep = back and newStep(back, self.trackID, true, "back")
	if backStep and self:acceptsBack(backStep) then
		return {backStep}
	end
	local way = allowWay and ShuntingJob.findSignallessWay(self.schematic, self.to, arrival, self.trackID) or nil
	local wayStep = way and newWayStep(way, self.trackID, "back")
	if wayStep and self:acceptsBack(wayStep) then
		return {wayStep}
	end
	if not allowReversal then
		return nil
	end
	-- Looked for once for each place the locomotive arrives at, while planning: the same for every way there.
	local key = string.format("%s:%s:%s", arrival.track, tostring(arrival.tile), tostring(arrival.dir))
	if self.backReversals[key] == nil then
		self.backReversals[key] = false
		for i, start in ipairs(ShuntingJob.getSemaphoresBehind(self.schematic, self.to, arrival)) do
			local reversal = self:findReversals(start, true, self.to, self.trackID, "back")[1]
			if reversal then
				self.backReversals[key] = reversal
				break
			end
		end
	end
	local reversal = self.backReversals[key]
	if not reversal or not self:acceptsBack(reversal.steps[#reversal.steps]) then
		return nil
	end
	return copySteps(reversal.steps), reversal.via
end

---Returns whether the locomotive may go back home with the given step, the last one of the way back: any way, by default.
---@protected
---@param step ShuntingStep The step.
---@return boolean
function ShuntingTask:acceptsBack(step)
	return true
end

---Returns whether the locomotive with the vehicles coupled to it now (see `TrainTracker:getLength()`) fits on the given track, next to the vehicles
---standing there (see `ShuntingLength.getSpace()`). If either length is not known, it is taken to fit.
---@protected
---@param trackID string The track.
---@return boolean
function ShuntingTask:fitsTrack(trackID)
	local length = _Obj.trainTracker:getLength(self.timetableID)
	local space = ShuntingLength.getSpace(trackID)
	return not length or not space or length <= space
end

---Returns whether the given track can be gone to from the other one, either way, whether the tracks are occupied or not, so that only the ways
---to the tracks which lead on are looked for. Looked for once for each pair of tracks while planning (see `leadingOn`).
---@private
---@param via string The track to go from.
---@param trackID string The track to go to.
---@return boolean
function ShuntingTask:leadsOnTo(via, trackID)
	local key = via .. ":" .. trackID
	if self.leadingOn[key] == nil then
		-- With no tile of the train, all its semaphores are taken to be behind it.
		self.leadingOn[key] = ShuntingJob.findReturn(self.schematic, self:isElectrified(), via, {track = via}, trackID, nil, true) ~= nil
	end
	return self.leadingOn[key]
end

---Returns the way of the locomotive back from the track it changes its direction on, where it arrives as given, to the given track, whether
---the tracks are occupied or not, or `nil` if there is none. Looked for once for each place it arrives at, while planning (see `waysOn`).
---@private
---@param arrival TrainHead Where the front of the locomotive arrives on the track it changes its direction on.
---@param trackID string The track to go to.
---@return ShuntingWayOn?
function ShuntingTask:findWayOn(arrival, trackID)
	local key = string.format("%s:%s:%s:%s", arrival.track, tostring(arrival.tile), tostring(arrival.dir), trackID)
	if self.waysOn[key] == nil then
		self.waysOn[key] = false
		local start = ShuntingJob.findReturn(self.schematic, self:isElectrified(), arrival.track, arrival, trackID, nil, true)
		if start then
			local path, arrivalOn = ShuntingJob.findMove(self.schematic, self:isElectrified(), start, trackID, true)
			if path and arrivalOn then
				self.waysOn[key] = {start = start, path = path, arrival = arrivalOn}
			end
		end
	end
	return self.waysOn[key] or nil
end

---Returns the ways of the locomotive alone from the given semaphore to the given track through a track it changes its direction on, as it
---cannot go there straight the way needed: to the cars from their other side (see `:plan()`, `:planPiece()`), or back home (see `:findBack()`).
---The tracks changed the direction on are the free ones with a shunting target, but the tracks of the cars and the target, the one
---the locomotive stands on and the one it goes to; the shortest ways first (by the tiles of both moves), then in the order of the tracks.
---A track held for another move is skipped, and noted to be waited for if no other one will do (see `heldHead`).
---@protected
---@param start Tile The semaphore the locomotive starts from.
---@param changeDirection boolean Whether the driver changes the direction before the first move.
---@param onTrack string The track the locomotive stands on.
---@param trackID string The track to go to.
---@param role "fetch"|"back" What the move to it is for.
---@return ShuntingReversal[]
function ShuntingTask:findReversals(start, changeDirection, onTrack, trackID, role)
	local reversals = {}
	local order = {}
	local except = {[self.from] = true, [self.to] = true, [onTrack] = true, [trackID] = true}
	for i, via in ipairs(ShuntingJob.getShuntingTracks(self.schematic, except)) do
		local viaTrack = _Obj:getTrack(via)
		local pathVia, arrivalVia = nil, nil
		if not (viaTrack and viaTrack.occupied) and self:leadsOnTo(via, trackID) then
			pathVia, arrivalVia = ShuntingJob.findMove(self.schematic, self:isElectrified(), start, via, true)
		end
		local wayOn = arrivalVia and self:findWayOn(arrivalVia, trackID)
		if wayOn then
			local held = self:getOthersHold(via)
			if held then
				self.heldHead = self.heldHead or {track = via, hold = held}
			else
				local steps = {newStep(start, via, changeDirection, "reverse"), newStep(wayOn.start, trackID, true, role)}
				local reversal = {steps = steps, arrival = wayOn.arrival, via = via, length = #assert(pathVia) + #wayOn.path}
				table.insert(reversals, reversal)
				order[reversal] = #reversals
			end
		end
	end
	return sortReversals(reversals, order)
end

---Returns the ways of the locomotive alone from the given semaphore to the given track through two tracks it changes its direction on, as
---`:findReversals()` finds them through one, e.g. around a train to the cars from their far end; the shortest ways first.
---@protected
---@param start Tile The semaphore the locomotive starts from.
---@param changeDirection boolean Whether the driver changes the direction before the first move.
---@param onTrack string The track the locomotive stands on.
---@param trackID string The track to go to.
---@param role "fetch"|"back" What the move to it is for.
---@return ShuntingReversal[]
function ShuntingTask:findDoubleReversals(start, changeDirection, onTrack, trackID, role)
	local reversals, order = {}, {}
	local except = {[self.from] = true, [self.to] = true, [onTrack] = true, [trackID] = true}
	for i, via in ipairs(ShuntingJob.getShuntingTracks(self.schematic, except)) do
		local viaTrack = _Obj:getTrack(via)
		local path, arrival = nil, nil
		if not (viaTrack and viaTrack.occupied) then
			path, arrival = ShuntingJob.findMove(self.schematic, self:isElectrified(), start, via, true)
		end
		local held = arrival and self:getOthersHold(via)
		if held then
			self.heldHead = self.heldHead or {track = via, hold = held}
		elseif arrival then
			for j, turn in ipairs(ShuntingJob.getSemaphoresBehind(self.schematic, via, arrival)) do
				for k, onward in ipairs(self:findReversals(turn, true, via, trackID, role)) do
					local steps = appendSteps({newStep(start, via, changeDirection, "reverse")}, onward.steps)
					local reversal = {steps = steps, arrival = onward.arrival, via = onward.via, firstVia = via, length = #assert(path) + onward.length}
					table.insert(reversals, reversal)
					order[reversal] = #reversals
				end
			end
		end
	end
	return sortReversals(reversals, order)
end

---Returns the ways of the locomotive alone from the given semaphore to the cars: straight, and, if allowed, through a track it changes its
---direction on (see `:findReversals()`).
---@protected
---@param start ShuntingStart The semaphore.
---@param allowReversal boolean Whether the ways through a track the locomotive changes its direction on are returned too.
---@param onTrack string The track the locomotive stands on.
---@return {steps: ShuntingStep[], arrival: TrainHead, via: string?, firstVia: string?}[]
function ShuntingTask:findFetches(start, allowReversal, onTrack)
	local fetches = {}
	local _, arrival = ShuntingJob.findMove(self.schematic, self:isElectrified(), start.tile, self.from, true)
	if arrival then
		table.insert(fetches, {steps = {newStep(start.tile, self.from, not start.ahead, "fetch")}, arrival = arrival})
	end
	if allowReversal then
		for i, reversal in ipairs(self:findReversals(start.tile, not start.ahead, onTrack, self.from, "fetch")) do
			table.insert(fetches, reversal)
		end
	end
	return fetches
end

---Returns the semaphores the locomotive can start its first move from, see `:getStartsOn()`.
---@protected
---@return ShuntingStart[]?
function ShuntingTask:getStarts()
	return self:getStartsOn(self.trackID, self.from)
end

---Tells again whether the locomotive has to change its direction for the given step, from the track it stands on, by where it faces now.
---The planned direction is kept if that is not known. Needed after uncoupling: with the cars in front of it, the driver turns away from them
---to uncouple, and stays so (see `Shunt` in MaSzyna `vehicle/ai/orders.cpp`), unlike after pulling them.
---@private
---@param step ShuntingStep The step.
---@param trackID string The track the locomotive stands on.
function ShuntingTask:faceStep(step, trackID)
	local move = step.move
	local tracker = _Obj.trainTracker
	if move.way then
		local head = tracker:getHead(self.timetableID)
		local towards = tracker:getTowards(self.timetableID)
		local known = head and head.track == trackID and head.tile and head.dir
		local way = ShuntingJob.findSignallessWay(self.schematic, trackID, known and head or {track = trackID}, move.target)
		if way and not known then
			way.ahead = towards ~= nil and way.path[1] ~= nil and way.path[1].tile.trackID == towards
		end
		if way and (known or towards) then
			move.way = way
			step.changeDirection = not way.ahead
		end
		return
	end
	local starts = self:getStartsOn(trackID, move.target)
	if starts then
		for i, start in ipairs(starts) do
			if start.tile.semaphoreID == move.start then
				step.changeDirection = not start.ahead
				return
			end
		end
	end
end

---Plans the moves, see `ShuntingTask`: the first move to the cars which the rest can follow, going the way the locomotive faces if it can,
---and coming to the cars of a train from the end away from its front (see `:arrivesAtTrainEnd()`). By routes first, then with ways without
---a semaphore, and only then with the locomotive alone going through a track it changes its direction on (see `reverse`). Returns `false`
---and why if they cannot be planned; `nil` if the direction of the locomotive, or of the train, is not known yet.
---@return boolean?, Message?
function ShuntingTask:plan()
	self.heldHead, self.backReversals, self.waysOn, self.leadingOn = nil, {}, {}, {}
	local starts = self:getStarts()
	if not starts then
		return nil, Message("shunting.directionUnknown")
	end
	local trainEndFound = self:findTrainEnd()
	if not trainEndFound then
		return nil, Message("shunting.trainDirectionUnknown", {train = tostring(self.train)})
	end
	local lengthProblem = self:checkLengths()
	if lengthProblem then
		return false, lengthProblem
	end
	-- The moves by signals first; only then the locomotive may go back without a semaphore, and only then through a track it changes
	-- its direction on.
	for pass = 1, 3 do
		for i, start in ipairs(starts) do
			for j, fetch in ipairs(self:findFetches(start, pass == 3, self.trackID)) do
				local rest = self:arrivesAtTrainEnd(fetch.arrival) and self:findTransfer(fetch.arrival, pass >= 2, pass == 3)
				if rest then
					self.steps, self.fetchVia = fetch.steps, fetch.via
					self.template, self.fetchTile = copySteps(rest), fetch.arrival.tile
					appendSteps(self.steps, rest)
					return true
				end
			end
		end
	end
	return false, self.lengthProblem or Message("shunting.noWay", {from = self.from, to = self.to, track = self.trackID})
end

---Plans the moves of the next piece (see `pieces`) from the target track, where the locomotive stands: to the cars, coming to them where it
---has come before, straight or else through a track it changes its direction on (see `reverse`), and then as for the first piece.
---Returns `false` and why if they cannot be planned; `nil` if the direction of the locomotive is not known yet.
---@private
---@return boolean?, Message?
function ShuntingTask:planPiece()
	self.heldHead, self.waysOn, self.leadingOn = nil, {}, {}
	local starts = self:getStartsOn(self.to, self.from)
	if not starts then
		return nil, Message("shunting.directionUnknown")
	end
	for pass = 1, 2 do
		for i, start in ipairs(starts) do
			for j, fetch in ipairs(self:findFetches(start, pass == 2, self.to)) do
				if fetch.arrival.tile == self.fetchTile then
					self.steps, self.fetchVia = fetch.steps, fetch.via
					appendSteps(self.steps, copySteps(assert(self.template)))
					self.step = 0
					return true
				end
			end
		end
	end
	return false, Message("shunting.noWay", {from = self.from, to = self.to, track = self.to})
end

---Goes on to the next step, after the given number of seconds.
---@private
---@param delay integer The seconds.
function ShuntingTask:nextStep(delay)
	self.step = self.step + 1
	self.current = self.steps[self.step].move
	self.state = "moving"
	self.directionChangeAt = _Ticks + delay
	self.routeAllowedAt = math.max(self.routeAllowedAt or 0, _Ticks + delay)
end

---Advances the shunting. Called every second.
function ShuntingTask:update()
	if self.state == "planning" then
		self:updatePlanning()
	elseif self.state == "moving" then
		self:updateMove()
	elseif self.state == "coupling" then
		self:updateCoupling()
	elseif self.state == "cutting" then
		self:updateCutting()
	elseif self.state == "uncoupling" then
		self:updateUncoupling()
	end
end

---Plans the moves once the direction of the locomotive is known, see `:plan()`, and stops the shunting if they cannot be planned.
---If they cannot be planned without a head track, or a track to change the direction on, held for another move, they wait for it
---(see `trackWait`); the client is told once after `TrackHolds.WAIT_LIMIT`. The head track and the tracks to change the direction on planned
---through are held for the shunting.
---@protected
function ShuntingTask:updatePlanning()
	local planned, problem
	if self.piece > 1 then
		planned, problem = self:planPiece()
	else
		planned, problem = self:plan()
	end
	if planned == false and self.heldHead then
		self:waitForTrack(self.heldHead)
		return
	end
	if planned == nil and _Ticks < self.planningSince + DIRECTION_LIMIT then
		return
	end
	if not planned then
		self:fail(assert(problem))
		return
	end
	self.trackWait, self.trackWaitSince, self.trackWaitTold = nil, nil, false
	local held = self.piece == 1 and {self.viaHead or false, self.fetchVia or false, self.fetchFirstVia or false, self.backVia or false}
		or {self.fetchVia or false}
	for i, trackID in ipairs(held) do
		if trackID then
			self:holdTrack(trackID, TrackHoldReason.SHUNTING_HEAD)
		end
	end
	self.consistLength = _Obj.trainTracker:getConsistLength(self.timetableID)
	self:nextStep(0)
end

---Waits for the given track held for another move, see `:updatePlanning()`.
---@private
---@param wait TrackHoldWait The track and its hold.
function ShuntingTask:waitForTrack(wait)
	self.trackWait = wait
	self.trackWaitSince = self.trackWaitSince or _Ticks
	-- The direction of the locomotive may be looked for again once the track is free.
	self.planningSince = _Ticks
	if not self.trackWaitTold and _Ticks - self.trackWaitSince >= TrackHolds.WAIT_LIMIT then
		self.trackWaitTold = true
		local minutes = math.floor((_Ticks - self.trackWaitSince) / 60)
		self:say(Message("shunting.waitsForTrack", {track = wait.track, holder = TrackHold.describe(wait.hold), minutes = minutes}), NotificationColor.ORANGE)
	end
end

---Releases the tracks held for the shunting which it does not need any more, once the move of the given step has been done: the track of
---the cars once they have left it, and the head track once they have left it for the target track, unless more pieces are still to come
---(see `pieces`), or the locomotive changes its direction there on the way back. The target track stays held until the shunting has finished.
---@private
---@param step ShuntingStep The step.
function ShuntingTask:releaseUnneeded(step)
	local counts = self.pieceCounts
	if counts and self.piece < #counts then
		return
	end
	if step.role == "transfer" or step.role == "back" then
		self:releaseTrack(self.from)
	end
	local head = self.viaHead
	if head and head ~= self.to and head ~= self.backVia and step.move.target == self.to and step.role == "transfer" then
		self:releaseTrack(head)
	end
end

---Releases the track the locomotive has changed its direction on (see `reverse`) before the current move, once it has left it, unless
---a later move goes there again, e.g. with the cars to the head track.
---@private
function ShuntingTask:releaseLeftReversal()
	local before = self.steps[self.step - 1]
	if not before or before.role ~= "reverse" or before.left then
		return
	end
	local via = before.move.target
	local track = _Obj:getTrack(via)
	if track and track.occupied then
		return
	end
	before.left = true
	for i = self.step, #self.steps do
		if self.steps[i].move.target == via then
			return
		end
	end
	self:releaseTrack(via)
end

---Advances the current move: the direction change before it, its route, and what follows once it has cleared the route.
---@private
function ShuntingTask:updateMove()
	local step = self.steps[self.step]
	local move = step.move
	if not move.routeSet and step.changeDirection and not step.directionChanged then
		if _Ticks < self.directionChangeAt then
			return
		end
		local cabChange = self:changeDirection()
		if cabChange then
			step.directionChanged = true
			self.routeAllowedAt = _Ticks + ShuntingJob.ROUTE_DELAY + cabChange
		end
		return
	end
	if move.routeSet then
		self:releaseLeftReversal()
	end
	local arrived = self:advanceMove()
	if not arrived then
		return
	end
	self:releaseUnneeded(step)
	local nextStep = self.steps[self.step + 1]
	if step.role == "fetch" or self.joining then
		-- To the cars, or with them to the ones on the target track: coupling to them.
		self:startCoupling()
	elseif step.role == "back" then
		self.state, self.succeeded = "done", true
		self:say(Message("shunting.done", {to = self.to, track = self.trackID}), NotificationColor.GREEN)
	elseif step.role == "reverse" then
		self:nextStep(ShuntingJob.STOP_DELAY)
	elseif nextStep.role == "back" or nextStep.role == "reverse" then
		self.state, self.uncoupleAt, self.uncoupleSent = "uncoupling", _Ticks + ShuntingJob.STOP_DELAY, false
	else
		self:nextStep(ShuntingJob.STOP_DELAY)
	end
end

---Waits until the locomotive has coupled to the cars, or the cars it has brought to the ones on the target track (see `joining`): its consist
---has more vehicles than before (see `consistLength`, `joinLength` and `ShuntingJob:waitForCoupling()`), and then `COUPLING_DELAY`.
---Then the locomotive is uncoupled from the cars which stay on their track, if only some are taken (see `:updateCutting()`), or from all the cars on the target track (see `:updateUncoupling()`).
---@protected
function ShuntingTask:updateCoupling()
	if not self.coupledAt then
		local coupled = self:waitForCoupling(self.joining and self.joinLength or self.consistLength, ShuntingJob.BLIND_COUPLING_TIME)
		if not coupled then
			return
		end
		if self.joining then
			self:say(Message("shunting.joined", {to = self.to}))
		else
			local length = _Obj.trainTracker:getConsistLength(self.timetableID)
			self.carsCoupled = (length and self.consistLength) and length - self.consistLength or nil
			self:say(Message("shunting.coupled", {track = self.from}))
			if self.piece == 1 and not self:countCars() then
				return
			end
		end
	end
	if _Ticks < self.coupledAt + COUPLING_DELAY then
		return
	end
	if self.joining then
		self.joining = false
		self.state, self.uncoupleAt, self.uncoupleSent = "uncoupling", _Ticks, false
	elseif self.count and (not self.carsCoupled or self.carsCoupled > self.count) then
		self.state, self.cutSent, self.cutAt = "cutting", false, nil
	else
		self:nextStep(0)
	end
end

---Uncouples the locomotive with the given number of the cars nearest to it from the rest, which stays on their track (`Shunt <count> 0`):
---with the cars in front of it, the driver changes the direction first, so that it pulls them (see `Shunt` in MaSzyna `vehicle/ai/orders.cpp`).
---Waits until its consist has as many cars as taken (see `consistLength`), and then `COUPLING_DELAY`, telling the driver to stand meanwhile,
---as it goes on on its own. Without the consists known, waits `ShuntingJob.BLIND_COUPLING_TIME`. Stops the shunting after `CUT_LIMIT`.
---@private
function ShuntingTask:updateCutting()
	local count = assert(self.count)
	if not self.cutSent then
		local sent = self:sendCommand(nil, "Shunt", count, 0)
		if not sent then
			return
		end
		self.cutSent, self.waitingSince = true, _Ticks
		return
	end
	if not self.cutAt then
		local kept = self.consistLength and self.consistLength + count
		if not ShuntingJob.hasAtMostVehicles(self.timetableID, kept, self.waitingSince, ShuntingJob.BLIND_COUPLING_TIME) then
			if _Ticks >= self.waitingSince + CUT_LIMIT then
				self:fail(Message("shunting.notCut", {count = count, track = self.from, seconds = CUT_LIMIT}))
			end
			return
		end
		self.cutAt = _Ticks
		local sent = self:sendCommand(nil, "ShuntVelocity", 0, 0)
		if not sent then
			return
		end
		self:say(Message("shunting.cut", {count = count, track = self.from}))
	end
	if _Ticks >= self.cutAt + COUPLING_DELAY then
		_Obj.trainTracker:findDirectionByCab(self.timetableID)
		self:nextStep(0)
		self:faceStep(self.steps[self.step], self.from)
	end
end

---Tells the locomotive standing with the cars on the target track to uncouple from them (`Shunt 0 0`), after `ShuntingJob.STOP_DELAY`,
---and waits until its consist has as many vehicles as before it has coupled to them (see `consistLength`), and then `COUPLING_DELAY`.
---Without the consists known, waits `ShuntingJob.BLIND_COUPLING_TIME`.
---@private
function ShuntingTask:updateUncoupling()
	if not self.uncoupleSent then
		if _Ticks < self.uncoupleAt then
			return
		end
		local sent = self:sendCommand(nil, "Shunt", 0, 0)
		if not sent then
			return
		end
		self.uncoupleSent, self.waitingSince, self.coupledAt = true, _Ticks, nil
		return
	end
	if not self.coupledAt then
		if not ShuntingJob.hasAtMostVehicles(self.timetableID, self.consistLength, self.waitingSince, ShuntingJob.BLIND_COUPLING_TIME) then
			return
		end
		self.coupledAt = _Ticks
		-- The driver goes on on its own after uncoupling, e.g. away from the cars it has pushed: it is told to stand until the next move.
		local sent = self:sendCommand(nil, "ShuntVelocity", 0, 0)
		if not sent then
			return
		end
		self:say(Message("shunting.uncoupled", {to = self.to}))
	end
	if _Ticks >= self.coupledAt + COUPLING_DELAY then
		_Obj.trainTracker:findDirectionByCab(self.timetableID)
		local counts = self.pieceCounts
		if counts and self.piece < #counts then
			-- The next piece: from the target track back to the cars.
			self.moved = self.moved + counts[self.piece]
			self.piece = self.piece + 1
			self.count = counts[self.piece]
			self.state, self.planningSince = "planning", _Ticks
			self:say(Message("shunting.piece", {piece = self.piece, pieces = #counts, count = self.count}), NotificationColor.GREEN)
			return
		end
		self:nextStep(0)
		self:faceStep(self.steps[self.step], self.to)
	end
end

---Returns the cars the locomotive has coupled to, in their order from it, by its consist (see `consistLength`), or `nil` if it is not known.
---@private
---@return TDynamicObject*[]?
function ShuntingTask:getCoupledCars()
	local consist = _Obj.trainTracker:getConsist(self.timetableID)
	local own = self.consistLength
	if not consist or not own then
		return nil
	end
	local cars = {}
	if _API:trainGetName(consist[1].vehicle) == self.timetableID then
		for i = own + 1, #consist do
			table.insert(cars, consist[i].vehicle)
		end
	elseif _API:trainGetName(consist[#consist].vehicle) == self.timetableID then
		for i = #consist - own, 1, -1 do
			table.insert(cars, consist[i].vehicle)
		end
	else
		return nil
	end
	return cars
end

---Finds how many cars are taken, once the locomotive has coupled to them, by their lengths: as many as fit (see `fill`), and the pieces
---(see `pieces`), as many cars as fit on the head track each, or about the same number of the cars each, as chosen at random. Returns whether
---the shunting goes on; it stops if not even one car fits.
---@private
---@return boolean
function ShuntingTask:countCars()
	if not self.fill and not self.pieceMode then
		return true
	end
	local cars = self:getCoupledCars()
	if not cars then
		return true
	end
	local locomotive = self.locomotiveLength
	local total = math.min(self.count or #cars, #cars)
	if self.fill then
		total = ShuntingLength.countFitting(cars, total, locomotive, self.targetSpace)
		if not self.pieceMode and self.headSpace then
			total = ShuntingLength.countFitting(cars, total, locomotive, self.headSpace)
		end
		if total < 1 then
			self:fail(Message("shunting.noRoom", {track = self.to, free = ShuntingLength.round(self.targetSpace or 0)}))
			return false
		end
		self:say(Message("shunting.fillCount", {track = self.to, count = total}), NotificationColor.GREEN)
		self.count = total
	end
	if not self.pieceMode or total < 1 then
		return true
	end
	local most, equal = ShuntingLength.split(cars, total, locomotive, self.headSpace)
	if not most then
		self:fail(Message("shunting.noHeadRoom", {track = tostring(self.headTrack), space = ShuntingLength.round(self.headSpace or 0)}))
		return false
	end
	local counts = most
	if equal and _Random:derive("shunting_pieces", self.timetableID, self.from, self.to, self.startedAt):float() < EQUAL_PIECES_CHANCE then
		counts = equal
	end
	self.pieceCounts, self.total, self.count = counts, total, counts[1]
	if #counts > 1 then
		local texts = {}
		for i, count in ipairs(counts) do
			texts[i] = tostring(count)
		end
		self:say(Message("shunting.pieces", {track = tostring(self.headTrack), counts = table.concat(texts, " + ")}), NotificationColor.GREEN)
	end
	return true
end

---Stops the shunting for the given reason, see `ShuntingJob:fail()`, telling how many cars have been brought if it takes them in pieces.
---@protected
---@param problem Message Why.
function ShuntingTask:fail(problem)
	if self.pieceCounts and self.moved > 0 then
		problem = Message("shunting.piecesMoved", {moved = self.moved, total = self.total, problem = problem})
	end
	ShuntingJob.fail(self, problem)
end

---Returns whether the given name of a driver's train is of the locomotive of this shunting, or of the train it is tied to (see `train`),
---which waits for it, see `ShuntingJob:waitsForDriverBehind()`.
---@protected
---@param name string The name, in lower case.
---@return boolean
function ShuntingTask:isOwnDriver(name)
	return ShuntingJob.isOwnDriver(self, name) or (self.train ~= nil and name == self.train:lower())
end

---Returns how many seconds a move over the given tracks to the given target track takes to clear them: their lengths, without the target
---track, where it stops (see `MapIndex:getTrackLength()`), and the length of the train of the shunting, the locomotive with the cars coupled
---to it (see `TrainTracker:getLength()`), at `MOVE_SPEED`, with `MOVE_MARGIN`.
---@protected
---@param trackIDs string[] The tracks.
---@param target string The target track.
---@return number
function ShuntingTask:getMoveTime(trackIDs, target)
	local length = _Obj.trainTracker:getLength(self.timetableID) or ShuntingTask.UNKNOWN_TRAIN_LENGTH
	for i, trackID in ipairs(trackIDs) do
		if trackID ~= target then
			length = length + (_MapIndex:getTrackLength(trackID) or ShuntingTask.UNKNOWN_TRACK_LENGTH)
		end
	end
	return length / ShuntingTask.MOVE_SPEED + ShuntingTask.MOVE_MARGIN
end

---Returns the first train which needs any of the given tracks before a move over them has cleared them (see `:getMoveTime()`), as the trains go
---first (see `DispatcherTrain.findTrainNeedingTrack()`), but the train of the shunting (see `train`), which waits for it. Notes it as the one
---the move waits for, and returns also whether it is another one than before, so that the log is told once for each one.
---@private
---@param trackIDs string[] The tracks.
---@param target string The track the move goes to.
---@return string?, boolean
function ShuntingTask:findTrainBefore(trackIDs, target)
	local moveTime = self:getMoveTime(trackIDs, target)
	for i, trackID in ipairs(trackIDs) do
		local train = DispatcherTrain.findTrainNeedingTrack(trackID, self.schematic, self.train, moveTime)
		if train then
			local isAnother = train ~= self.waitingFor
			self.waitingFor = train
			return train, isAnother
		end
	end
	self.waitingFor = nil
	return nil, false
end

---Returns whether the given route of a move may be set now: no train needs any of its tracks before the move has cleared them
---(see `:findTrainBefore()`). The route waits otherwise, and the log is told which train it waits for, once for each one.
---@protected
---@param route Route The route.
---@param target string The track it goes to.
---@return boolean
function ShuntingTask:mayUseRoute(route, target)
	local train, isAnother = self:findTrainBefore(_Utils.tableGetSortedKeys(route:getTracks()), target)
	if isAnother then
		self:say(Message("shunting.waitsForTrain", {semaphore = tostring(route:getStartSemaphore()), train = train}))
	end
	return train == nil
end

---Returns whether the given way without a semaphore can be gone now: no train needs its tracks or the target track soon (see `:mayUseRoute()`).
---@protected
---@param way ShuntingWay The way.
---@param target string The track it goes to.
---@return boolean
function ShuntingTask:mayUseWay(way, target)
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

---Executed once the whole route of the given move has been set: on the move to the cars, the locomotive is told to couple to them
---at its end, and to wait there for a signal; so it is on the move with them to the target track, if other cars stand there, and they are
---to be coupled to them (see `couple`, `joining`).
---@protected
---@param move ShuntingMove The move.
function ShuntingTask:onRouteSet(move)
	local step = self.steps[self.step]
	-- Each piece after the first one is coupled to the one before it.
	if step.role == "transfer" and move.target == self.to and (self.couple or self.piece > 1) then
		local target = _Obj:getTrack(self.to)
		if target and target.occupied and not _Obj.trainTracker:isOnTrack(self.timetableID, target) then
			self.joining, self.joinLength = true, _Obj.trainTracker:getConsistLength(self.timetableID)
		end
	end
	if step.role == "fetch" or self.joining then
		local sent = self:sendCommand(nil, "Shunt", -2, self.couplers)
		if not sent then
			return
		end
	end
	if move.way then
		self:say(Message("shunting.wayMove", {move = self.step, moves = #self.steps, target = move.target, tracks = table.concat(move.way.tracks, ", ")}))
	else
		self:say(Message("shunting.move", {move = self.step, moves = #self.steps, target = move.target}))
	end
end

---Sends a command to the driver of the locomotive, wherever it is (see `TrainTracker:findDriverVehicle()`): with the cars, it may not be
---on the track of its front. A driver who is not found stops the shunting.
---@protected
---@param trackID string? Not used: the driver is found by the train tracker.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function ShuntingTask:sendCommand(trackID, str, num1, num2)
	local tracker, id = _Obj.trainTracker, self.timetableID
	local head = tracker:getHead(id)
	return self:sendToDriver(tracker:findDriverVehicle(id), id, head and head.track or self.trackID, str, num1, num2)
end

return ShuntingTask
