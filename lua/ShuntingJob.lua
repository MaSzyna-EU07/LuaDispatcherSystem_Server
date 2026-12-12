local Class = require("lua.core.class")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.TrainCommands")

---Shunting moves of a train, or of its locomotive, at a station, which the server sets the routes of itself, one move after another: the base
---of `RunAround` and `Parking`. Each move goes from a semaphore to a track (see `ShuntingMove`): its route is set as far as it can be, the rest
---on the next update, and the tracks of the route are watched, so that it is known when the train has gone over them (see `:isMoveDone()`).
---The classes derived tell their messages (see `:getMessage()`), the train they move (see `:getTrainID()`), and what is done once the route
---of a move has been set (see `:onRouteSet()`).
---@class ShuntingJob : Class
---@overload fun(schematic: Schematic, trackID: string, timetableID: string): ShuntingJob
local ShuntingJob = Class:derive("ShuntingJob")

---How many seconds to wait before setting the route of a move: so that the driver has uncoupled the locomotive, taken a new timetable,
---or changed the cab.
ShuntingJob.ROUTE_DELAY = 20
---The key of the message telling that a command has not been sent to the driver, with `command` and `problem`.
ShuntingJob.CANNOT_SEND = "runAround.cannotSend"

---A shunting move: the semaphore its route starts on (`start`), the track it goes to (`target`), the tracks of the dispatched part of its route
---(`tracks`), the ones of them which have been occupied since (`passed`), whether the whole route has been set (`routeSet`), and whether the train
---has cleared it (`done`).
---@alias ShuntingMove {start: string, target: string, tracks: table<string, true>, passed: table<string, true>, routeSet: boolean, done: boolean}

---A semaphore on a track a train can start a move from: whether it is the one in front of the train (`ahead`), which the train goes on to,
---or one behind it, which the train goes back to.
---@alias ShuntingStart {tile: Tile, ahead: boolean}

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
end

---Returns a new move from the given semaphore to the given track.
---@param start string The semaphore the route starts on.
---@param target string The track the move goes to.
---@return ShuntingMove
function ShuntingJob.newMove(start, target)
	return {start = start, target = target, tracks = {}, passed = {}, routeSet = false, done = false}
end

---Returns the message about these moves which tells the given one, to the log and to the client.
---@protected
---@param text Message The message.
---@return Message
function ShuntingJob:getMessage(text)
	error("The class derived must tell its messages")
end

---Returns the ID of the timetable the train tracker knows the train by.
---@protected
---@return string
function ShuntingJob:getTrainID()
	return self.timetableID
end

---Executed once the whole route of the given move has been set.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:onRouteSet(move)
end

---Writes a message about these moves to the log, and optionally to the client.
---@protected
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function ShuntingJob:say(text, color)
	local message = self:getMessage(text)
	if color then
		_Com:notify(message, color)
	else
		_Log.write(tostring(message), Severity.INFO)
	end
end

---Returns the path between the two tiles in the shunting mode, with the track occupancy taken into account unless told otherwise,
---or `nil` if there is none.
---@param startTile Tile The semaphore tile to start from.
---@param targetTile Tile The target tile.
---@param ignoreOccupied boolean? Whether the track occupancy is ignored, e.g. to tell whether the moves are possible at all.
---@return Path?
function ShuntingJob.findPath(startTile, targetTile, ignoreOccupied)
	local pathfinder = Pathfinder(startTile, targetTile)
	pathfinder:setMode(PathMode.SHUNT)
	pathfinder:setIgnoreOccupied(ignoreOccupied == true)
	return pathfinder:findPath()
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
---is known, and then the ones behind it. With no tile known, none is in front of it.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param head TrainHead Where the front of the train is.
---@return ShuntingStart[]
function ShuntingJob.getStarts(schematic, trackID, head)
	local trackInfo = schematic.index:getTrack(trackID)
	if not trackInfo then
		return {}
	end
	local ahead = head.tile and schematic:getSemaphoreTileAhead(trackInfo, head)
	local starts = {}
	if ahead then
		table.insert(starts, {tile = ahead, ahead = true})
	end
	for i, semaphoreID in ipairs(trackInfo.semaphoreIDs) do
		local tile = schematic.index:getSemaphore(semaphoreID)
		if tile and tile ~= ahead then
			table.insert(starts, {tile = tile, ahead = false})
		end
	end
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
---@param trackID string The track the train is on.
---@param arrival TrainHead Where the train has arrived on it.
---@param backTrack string The track to go back to.
---@param through string? The track the way back goes through, e.g. the one a train has arrived from, to come to its other end.
---@param ignoreOccupied boolean? Whether the track occupancy is ignored, see `ShuntingJob.findPath()`.
---@return Tile?
function ShuntingJob.findReturn(schematic, trackID, arrival, backTrack, through, ignoreOccupied)
	local target = schematic:getPathTarget(backTrack, PathMode.SHUNT)
	if not target then
		return nil
	end
	for i, start in ipairs(ShuntingJob.getSemaphoresBehind(schematic, trackID, arrival)) do
		local path = ShuntingJob.findPath(start, target, ignoreOccupied)
		if path and (not through or ShuntingJob.pathGoesThrough(path, through)) then
			return start
		end
	end
	return nil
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
	self.state = "done"
end

---Sends a command to the driver of the train, on the given track, and to no other vehicle (see `TrainCommands.findDriver()`).
---If it cannot be sent, e.g. as the train is not there, the moves stop, see `:tellNotSent()`. Returns whether it has been sent.
---@protected
---@param trackID string The track the driver is on.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function ShuntingJob:sendCommand(trackID, str, num1, num2)
	local sent, problem = TrainCommands.send(_Obj:assertGetTrack(trackID), str, num1, num2, self.timetableID)
	if not sent then
		self:tellNotSent(str, num1, num2, problem)
	end
	return sent
end

---Tells the client that the given command has not been sent, for the given reason, and stops the moves, as they would go on without the train.
---@protected
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@param problem (string|Message)? Why it has not been sent, see `TrainCommands.send()`.
function ShuntingJob:tellNotSent(str, num1, num2, problem)
	self:say(Message(self.CANNOT_SEND, {command = string.format("%s %s %s", str, num1, num2), problem = problem}), NotificationColor.RED)
	self:stop()
end

---Sets the route of the given move, or as much of it as possible. The rest is tried again on the next update.
---@protected
---@param move ShuntingMove The move.
function ShuntingJob:setRoute(move)
	local startTile = self.schematic.index:getSemaphore(move.start)
	local target = self.schematic:getPathTarget(move.target, PathMode.SHUNT)
	local electric = _Obj.trainTracker:isElectric(self:getTrainID()) == true
	local route = startTile and target and self.schematic:pathfindTiles(startTile, target, PathMode.SHUNT, false, electric)
	if not route then
		return
	end
	local success, dispatched = self.schematic:setRoute(route)
	for i = 1, dispatched do
		for trackID, _ in pairs(route.itineraries[i].tracks) do
			self:watch(move, trackID)
		end
	end
	if success then
		move.routeSet = true
		self:onRouteSet(move)
	elseif dispatched > 0 then
		-- Continue from the semaphore where the dispatched part ends.
		move.start = route.itineraries[dispatched + 1].semaphore
	end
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
