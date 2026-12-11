local Class = require("lua.core.class")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")

---Runs the locomotive of a train around its train, so that it can leave the other way ("oblot").
---
---The train stands on a track with its locomotive in front. The locomotive is uncoupled, and then makes three shunting moves:
---forward to a track X behind the switches, back through another track to a track Y behind the switches on the other end,
---and back to the train, where it couples to the other end of the train. The routes are planned before starting,
---so that the locomotive does not get stuck halfway, but each one is set only right before its move.
---Moving the locomotive needs only a shunting signal (Ms2), as the driver is shunting by then.
---
---The station must be marked with `@` in the timetable of the train (`ServerTimetable:hasRunAroundAt()`): an AI driver standing at the W4
---of a station from its timetable turns any shunting order back into driving as a train, unless the station has that mark.
---With it, the driver uncouples the locomotive on their own after stopping (with the cars behind it), goes on shunting and no longer
---looks at that W4. That is why no command is sent to uncouple: sent to an uncoupled locomotive, `Shunt 0 0` would hold it in place.
---At a station which is not in the timetable of the train, the driver has no W4 of its own station, so no mark is needed there,
---and the locomotive is uncoupled with `Shunt 0 0` instead (`uncouple`), as it is for a train given the timetable with the mark while it has been
---standing at the station, e.g. the next one of its circulation (see `ReturnTimetables:issue()`): its driver has stopped without the mark,
---and does not uncouple on their own. Either way, the driver drives as a train again once it has coupled
---to the other end of the train (`Shunt -3 <couplers>`, see `RunAround:getCouplers()`).
---@class RunAround : Class
---@overload fun(schematic: Schematic, trackID: string, timetableID: string, uncouple: boolean?): RunAround
local RunAround = Class:derive("RunAround")

---The couplers (a sum of the coupler bits) the locomotive couples to freight cars with.
local FREIGHT_COUPLERS = 3
---The couplers the locomotive couples to passenger cars with, also the air pipe and the heating.
---The passenger cars are coupled to each other with 115, but the locomotive is coupled only to the car next to it.
local PASSENGER_COUPLERS = 99

---How many seconds to wait before setting each route: after the start, so that the driver has uncoupled the locomotive,
---and after changing the direction, so that the driver has changed the cab.
local ROUTE_DELAY = 20
---How many seconds to wait after the locomotive has cleared the route of its move before changing its direction:
---the track circuits overlap, so the tracks behind it are freed before it has passed the semaphore it goes back from, and while it is still moving.
---Changing the direction of a moving locomotive stops it.
local STOP_DELAY = 10

---A shunting move of the locomotive: the semaphore its route starts on (`start`), the track it goes to (`target`),
---the tracks of the dispatched part of its route (`tracks`), the ones of them which have been occupied since (`passed`),
---whether the whole route has been set (`routeSet`), and whether the locomotive has cleared it (`done`).
---@alias RunAroundMove {start: string, target: string, tracks: table<string, true>, passed: table<string, true>, routeSet: boolean, done: boolean}

---Creates a run-around for the train standing on the given track. Call `:plan()` and then `:start()`.
---@param schematic Schematic The schematic the train is on.
---@param trackID string The track the train is standing on.
---@param timetableID string The timetable of the train.
---@param uncouple boolean? Whether the locomotive is uncoupled by a command, at a station which is not in the timetable of the train.
function RunAround:new(schematic, trackID, timetableID, uncouple)
    self.schematic = schematic
    self.trackID = trackID
    self.timetableID = timetableID
    self.uncouple = uncouple == true
    ---The three moves of the locomotive.
    ---@type RunAroundMove[]
    self.moves = {}
    ---@type "planned"|"moving"|"done"
    self.state = "planned"
    ---The current move.
    self.move = 0
    ---When the route of the current move can be set, as `_Ticks`.
    ---@type integer?
    self.routeAllowedAt = nil
    ---When the direction of the locomotive can be changed after its move, as `_Ticks`.
    ---@type integer?
    self.directionChangeAt = nil
    ---The track next to the track of the train at the end the locomotive leaves from in its first move.
    ---The front of the train is set to come from there when the run-around is done, as the train will then leave the other way.
    ---@type string?
    self.farEnd = nil
end

---Writes a message about this run-around to the log, and optionally to the client.
---@private
---@param text Message The message.
---@param color NotificationColor? If given, the message is also shown in the client with this color.
function RunAround:say(text, color)
    local message = Message("runAround.message", {train = self.timetableID, track = self.trackID, text = text})
    _Log.write(tostring(message), color == NotificationColor.RED and Severity.ERROR or Severity.INFO)
    if color then
        _Com:notify(message, color)
    end
end

---Returns the path between the two tiles in the shunting mode, with the track occupancy taken into account, or `nil` if there is none.
---@protected
---@param startTile Tile The semaphore tile to start from.
---@param targetTile Tile The target tile.
---@return Path?
function RunAround:findPath(startTile, targetTile)
    local pathfinder = Pathfinder(startTile, targetTile)
    pathfinder:setMode(PathMode.SHUNT)
    return pathfinder:findPath()
end

---Returns where the locomotive will be after going along the given path, when it enters the given track.
---@protected
---@param path Path The path.
---@param trackID string The track.
---@return TrainHead?
function RunAround:getArrival(path, trackID)
    for i, node in ipairs(path) do
        if node.tile.trackID == trackID and node.dir1 then
            return {track = trackID, tile = node.tile, dir = _Dir.invertDir(node.dir1)}
        end
    end
end

---Returns the semaphore tiles on the given track behind a locomotive arriving there as given, i.e. the ones it can go back from.
---@protected
---@param trackID string The track.
---@param arrival TrainHead Where the locomotive arrives.
---@return Tile[]
function RunAround:getSemaphoresBehind(trackID, arrival)
    local trackInfo = self.schematic.index:getTrack(trackID)
    if not trackInfo then
        return {}
    end
    local ahead = self.schematic:getSemaphoreTileAhead(trackInfo, arrival)
    local tiles = {}
    for i, semaphore in ipairs(trackInfo.semaphores) do
        local tile = self.schematic.index:getSemaphore(semaphore.id)
        if tile and tile ~= ahead then
            table.insert(tiles, tile)
        end
    end
    return tiles
end

---Returns the first track of the given path other than the track of the train, or `nil` if there is none.
---@private
---@param path Path The path.
---@return string?
function RunAround:getFirstTrackOff(path)
    for i, node in ipairs(path) do
        if node.tile.trackID and node.tile.trackID ~= self.trackID then
            return node.tile.trackID
        end
    end
end

---Returns the IDs of the tracks of this schematic which have a shunting target, except the given ones, sorted.
---@private
---@param except table<string, true> The tracks to be skipped.
---@return string[]
function RunAround:getShuntingTracks(except)
    local tracks = {}
    for i, trackID in ipairs(_Utils.tableGetSortedKeys(self.schematic.index.tracks)) do
        if not except[trackID] and self.schematic.index:getTrack(trackID).shuntTarget then
            table.insert(tracks, trackID)
        end
    end
    return tracks
end

---Returns whether the given path goes through the given track.
---@private
---@param path Path The path.
---@param trackID string The track.
---@return boolean
function RunAround:pathGoesThrough(path, trackID)
    for i, node in ipairs(path) do
        if node.tile.trackID == trackID then
            return true
        end
    end
    return false
end

---Returns a new shunting move of the locomotive, from the given semaphore to the given track.
---@param start Tile The semaphore tile the route starts on.
---@param target string The track the locomotive goes to.
---@return RunAroundMove
local function newMove(start, target)
    return {start = start.semaphoreID, target = target, tracks = {}, passed = {}, routeSet = false, done = false}
end

---Returns the shunting path of the locomotive from the given semaphore to the given track, with the track occupancy taken into account,
---and where the locomotive arrives on that track. Returns `nil` if there is no such path.
---@private
---@param start Tile The semaphore tile to start from.
---@param trackID string The track to go to.
---@return Path?, TrainHead?
function RunAround:findMove(start, trackID)
    local target = self.schematic:getPathTarget(trackID, PathMode.SHUNT)
    local path = target and self:findPath(start, target)
    local arrival = path and self:getArrival(path, trackID)
    if arrival then
        return path, arrival
    end
end

---Returns the semaphore behind the locomotive arriving on the given track as given, from which it can go back to the train
---and come to the end of the train it has not been on, i.e. from the side the train has arrived from. Returns `nil` if there is none.
---@private
---@param trackID string The track the locomotive is on.
---@param arrival TrainHead Where the locomotive has arrived on that track.
---@param from string The track the train has arrived from.
---@return Tile?
function RunAround:findReturn(trackID, arrival, from)
    -- Checked by `:plan()`.
    local target = assert(self.schematic:getPathTarget(self.trackID, PathMode.SHUNT), "The track of the train must have a shunting target")
    for i, start in ipairs(self:getSemaphoresBehind(trackID, arrival)) do
        local path = self:findPath(start, target)
        if path and self:pathGoesThrough(path, from) then
            return start
        end
    end
end

---Returns the second and the third move of the locomotive arriving on the track X as given: the semaphore behind it on X,
---the track Y it goes to from there, and the semaphore behind it on Y, from which it goes back to the train (see `:findReturn()`).
---Returns `nil` if there are no such moves.
---@private
---@param x string The track X.
---@param arrivalX TrainHead Where the locomotive has arrived on X.
---@param from string The track the train has arrived from.
---@return Tile?, string?, Tile?
function RunAround:findWayBack(x, arrivalX, from)
    for i, y in ipairs(self:getShuntingTracks({[self.trackID] = true, [x] = true})) do
        for j, start2 in ipairs(self:getSemaphoresBehind(x, arrivalX)) do
            local _, arrivalY = self:findMove(start2, y)
            local start3 = arrivalY and self:findReturn(y, arrivalY, from)
            if start3 then
                return start2, y, start3
            end
        end
    end
end

---Plans the three moves of the locomotive. Returns `false` and the reason if the run-around is not possible right now.
---All three moves must be possible on the tracks free right now, and the last one must come to the train from the side it has arrived from.
---@return boolean, Message?
function RunAround:plan()
    local head = _Obj.trainTracker:getHead(self.timetableID)
    if not head or head.track ~= self.trackID or not head.tile or not head.from then
        return false, Message("runAround.directionUnknown")
    end
    local trackInfo = self.schematic.index:getTrack(self.trackID)
    if not trackInfo or not trackInfo.shuntTarget then
        return false, Message("runAround.noTarget")
    end
    local start1 = self.schematic:getSemaphoreTileAhead(trackInfo, head)
    if not start1 then
        return false, Message("runAround.noSemaphore")
    end
    for i, x in ipairs(self:getShuntingTracks({[self.trackID] = true})) do
        local path1, arrivalX = self:findMove(start1, x)
        local start2, y, start3 = nil, nil, nil
        if arrivalX then
            start2, y, start3 = self:findWayBack(x, arrivalX, head.from)
        end
        if start2 then
            assert(path1, "The path of the first move must exist")
            assert(y, "The track of the second move must exist")
            assert(start3, "The semaphore of the third move must exist")
            self.moves = {newMove(start1, x), newMove(start2, y), newMove(start3, self.trackID)}
            self.farEnd = self:getFirstTrackOff(path1)
            self:say(Message("runAround.planned", {first = x, second = y}))
            return true
        end
    end
    return false, Message("runAround.noWay")
end

---Starts the run-around. The driver uncouples the locomotive on their own, or is told to, see the class description.
function RunAround:start()
    assert(#self.moves == 3, "Plan the run-around first")
    self.state = "moving"
    self.move = 1
    if self.uncouple then
        local sent = self:sendCommand(self.trackID, "Shunt", 0, 0)
        if not sent then
            return
        end
    end
    self.routeAllowedAt = _Ticks + ROUTE_DELAY
    self:say(Message("runAround.started", {first = self.moves[1].target, second = self.moves[2].target}), NotificationColor.GREEN)
end

---Returns whether the run-around has finished.
---@return boolean
function RunAround:isDone()
    return self.state == "done"
end

---Advances the run-around. Called every second.
function RunAround:update()
    if self.state ~= "moving" then
        return
    end
    local move = self.moves[self.move]
    if not move.routeSet then
        if _Ticks >= self.routeAllowedAt then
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
        if self.move == #self.moves then
            self.state = "done"
            -- The train tracker has seen the locomotive coming back to its cars, i.e. going the other way than the train will leave.
            -- The train will leave from here through the end the locomotive is at now.
            _Obj.trainTracker:setHead(self.timetableID, _Obj:assertGetTrack(self.trackID), self.farEnd)
            self:say(Message("runAround.done"), NotificationColor.GREEN)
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
        self.routeAllowedAt = _Ticks + ROUTE_DELAY
    end
end

---Starts watching the given track of the route of the given move, to know when the locomotive has gone over it.
---The track is watched for being occupied, as a short track could be occupied for less time than between two updates.
---@protected
---@param move RunAroundMove The move.
---@param trackID string The track ID.
function RunAround:watch(move, trackID)
    local track = _Obj:getTrack(trackID)
    if not track or move.tracks[trackID] then
        return
    end
    move.tracks[trackID] = true
    if track.occupied then
        move.passed[trackID] = true
    end
    track:monitor("busy", RunAround.onTrackBusy, self, move, trackID)
end

---Executed when a watched track of the route of a move is occupied.
---@private
---@param move RunAroundMove The move.
---@param trackID string The track ID.
function RunAround:onTrackBusy(move, trackID)
    move.passed[trackID] = true
end

---Stops watching the tracks of the route of the given move.
---@protected
---@param move RunAroundMove The move.
function RunAround:stopWatching(move)
    for trackID, _ in pairs(move.tracks) do
        local track = _Obj:getTrack(trackID)
        if track then
            track:unmonitor("busy", self)
        end
    end
end

---Sends a command to the locomotive of the train, on the given track, and to no other vehicle (see `Track:findDriver()`).
---If it cannot be sent, e.g. as the locomotive is not there, the run-around stops, as its moves would go on without the locomotive.
---Returns whether it has been sent.
---@protected
---@param trackID string The track the locomotive is on.
---@param str string The command string.
---@param num1 number The first parameter.
---@param num2 number The second parameter.
---@return boolean
function RunAround:sendCommand(trackID, str, num1, num2)
    local sent, problem = _Obj:assertGetTrack(trackID):sendCommand(str, num1, num2, self.timetableID)
    if not sent then
        self:say(Message("runAround.cannotSend", {command = string.format("%s %s %s", str, num1, num2), problem = problem}), NotificationColor.RED)
        self:stop()
    end
    return sent
end

---Stops the run-around, e.g. when it is stopped by the player. The routes which have been set stay.
function RunAround:stop()
    if self.state == "moving" then
        self:stopWatching(self.moves[self.move])
    end
    self.state = "done"
end

---Sets the route of the given move, or as much of it as possible. The rest is tried again on the next update.
---@private
---@param move RunAroundMove The move.
function RunAround:setRoute(move)
    local startTile = self.schematic.index:getSemaphore(move.start)
    local target = self.schematic:getPathTarget(move.target, PathMode.SHUNT)
    local electric = _Obj.trainTracker:isElectric(self.timetableID) == true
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
        if self.move == #self.moves then
            -- Couple to the cars at the end of the route, and then wait as a train: the driver looks at the W4 of the station again,
            -- stops there and leaves at the departure time.
            -- The locomotive is where the previous move has taken it.
            local sent = self:sendCommand(self.moves[self.move - 1].target, "Shunt", -3, self:getCouplers())
            if not sent then
                return
            end
        end
        self:say(Message("runAround.move", {move = self.move, moves = #self.moves, target = move.target}))
    elseif dispatched > 0 then
        -- Continue from the semaphore where the dispatched part ends.
        move.start = route.itineraries[dispatched + 1].semaphore
    end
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

---Returns whether the locomotive has cleared the route of the given move: the target track is occupied, and all the other tracks of the route
---have been occupied and are free again, e.g. the switches it goes back through. The target track alone does not tell it,
---as on the last move the cars of the train keep it occupied all the time.
---@protected
---@param move RunAroundMove The move.
---@return boolean
function RunAround:isMoveDone(move)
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

return RunAround
