local Class = require("lua.core.class")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")

---The traffic on the line tracks between the stations: which train the dispatchers let onto a blockade (see `Blockade`) and when.
---A line track takes the trains going one way at a time, so a train going the other way than its blockade is set turns it once it is free,
---and the trains waiting at both ends of a blockade take turns in batches. The blockades themselves only behave as the devices do.
---@class LineTraffic : Class
---@overload fun(): LineTraffic
local LineTraffic = Class:derive("LineTraffic")

---How many seconds a train waiting to go onto a blockade from its other end may wait while the trains going the way the blockade is set
---go on onto it, see `LineTraffic:letIn()`: when it is of the same importance as the train which would go next
---(see `Timetable:getPriority()`), more important, or less important.
local WAIT_LIMIT_SAME = 10 * 60
local WAIT_LIMIT_MORE_IMPORTANT = 5 * 60
local WAIT_LIMIT_LESS_IMPORTANT = 15 * 60
---After how many seconds without being asked again a train is no longer taken for waiting, e.g. as it has got another plan.
---The dispatchers ask for their trains each time their stations tick, at least every half a minute.
local REQUEST_STALE_TIME = 90
---For how many seconds after a train has gone or waited to go the other way than the forward direction a blockade is taken for one used
---both ways, see `LineTraffic:isUsedBothWays()`.
local BOTH_WAYS_TIME = 30 * 60

---A train waiting to go onto a blockade: the way it goes, its importance (see `Timetable:getPriority()`), when it has started waiting
---and when it has asked last, as `Time:getInt()`, and whether it could go if it was let in (see `LineTraffic:noteRequest()`).
---@alias LineTrafficRequest {direction: BlockadeDirection, priority: integer, since: integer, asked: integer, ready: boolean}

---Creates the traffic on the line tracks, with no train waiting.
function LineTraffic:new()
    ---The trains waiting to go onto each blockade, keyed by the blockade ID and the timetable ID, see `:noteRequest()`.
    ---Kept by the ID, so that they stay when the blockade is generated again.
    ---@type table<string, table<string, LineTrafficRequest>>
    self.requests = {}
    ---When each blockade has last been turned the other way than forward for a train, or a train has last asked to go onto it so,
    ---as `Time:getInt()`, keyed by the blockade ID, see `:isUsedBothWays()`.
    ---@type table<string, integer>
    self.backwardUsed = {}
    ---The trains admitted onto the closed track of each blockade, keyed by the blockade ID and the timetable ID (see `:setAdmitted()`):
    ---whether the train has been let onto it, and whether it has been seen on it since.
    ---@type table<string, table<string, {letIn: boolean, entered: boolean}>>
    self.admissions = {}
end

---Admits the given train onto the closed track of the given blockade, as a work train, or takes the admission back, and tells the client
---which trains are admitted. An admitted train is let onto the track (see `:letIn()`) and its way may lead onto it (see `MapPathfinder`),
---and a route by hand may lead onto it while any train is admitted (see `Itinerary:getLineProblem()`). The admission ends when the train
---has left the track (see `:update()`), or when the track is opened (see `:clearAdmissions()`).
---@param blockade Blockade The blockade.
---@param timetableID string The timetable ID of the train.
---@param admitted boolean Whether the train is admitted.
function LineTraffic:setAdmitted(blockade, timetableID, admitted)
    self.admissions[blockade.id] = self.admissions[blockade.id] or {}
    self.admissions[blockade.id][timetableID] = admitted and {letIn = false, entered = false} or nil
    _Com.setBlockadeAdmitted(blockade.id, self:getAdmitted(blockade))
end

---Returns whether the given train is admitted onto the closed track of the given blockade, see `:setAdmitted()`.
---@param blockade Blockade The blockade.
---@param timetableID string The timetable ID of the train.
---@return boolean
function LineTraffic:isAdmitted(blockade, timetableID)
    local admissions = self.admissions[blockade.id]
    return admissions ~= nil and admissions[timetableID] ~= nil
end

---Returns the timetable IDs of the trains admitted onto the closed track of the given blockade, in alphabetical order.
---@param blockade Blockade The blockade.
---@return string[]
function LineTraffic:getAdmitted(blockade)
    return _Utils.tableGetSortedKeys(self.admissions[blockade.id] or {})
end

---Takes back the admissions of all trains onto the track of the given blockade, e.g. as it is opened, and tells the client.
---@param blockade Blockade The blockade.
function LineTraffic:clearAdmissions(blockade)
    if not self.admissions[blockade.id] then
        return
    end
    self.admissions[blockade.id] = nil
    _Com.setBlockadeAdmitted(blockade.id, {})
end

---Ends the admissions of the trains which have left the closed track they have been admitted onto: let onto it, seen on it (the blockade
---not free), and the blockade free again. The client is told. Called every second.
function LineTraffic:update()
    for i, blockadeID in ipairs(_Utils.tableGetSortedKeys(self.admissions)) do
        local blockade = _Obj:getBlockade(blockadeID)
        local admissions = self.admissions[blockadeID]
        for j, timetableID in ipairs(_Utils.tableGetSortedKeys(admissions)) do
            local admission = admissions[timetableID]
            if not blockade then
                admissions[timetableID] = nil
            elseif admission.letIn and not blockade:isFree() then
                admission.entered = true
            elseif admission.entered and blockade:isFree() then
                local text = string.format("Train %s has left the closed track of blockade %s, and is no longer admitted onto it", timetableID, blockadeID)
                _Log.write(text, Severity.INFO)
                _Com.notify(text, NotificationColor.GREEN)
                self:setAdmitted(blockade, timetableID, false)
            end
        end
    end
end

---Returns the trains waiting to go onto the given blockade, keyed by the timetable ID.
---@private
---@param blockade Blockade The blockade.
---@return table<string, LineTrafficRequest>
function LineTraffic:getRequests(blockade)
    self.requests[blockade.id] = self.requests[blockade.id] or {}
    return self.requests[blockade.id]
end

---Returns whether a train going the given way may be let onto the given blockade now, and why not if it may not.
---It may if the blockade is set in its direction, as a train in front goes the same way (the block signals keep them apart).
---Otherwise the blockade is turned for it, if it can go both ways, it is free, and no route has been set onto it from its other end
---(see `Blockade:getEntryTrack()`): a train from there has not entered it yet, but it is on its way. No train is let onto a closed track.
---A train given by its timetable ID waits its turn among the trains waiting at both ends (see `:noteRequest()`), in batches: the trains
---going the way the blockade is set go on onto it while no train from the other end has waited longer than it may (see `getWaitLimit()`),
---and then the blockade is turned for that one once it is free. A blockade set off is turned for the train which has waited the longest.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the train goes, `FORWARD` or `BACKWARD`.
---@param timetableID string? The timetable ID of the train, to wait its turn.
---@param priority integer? The importance of the train, see `Timetable:getPriority()`.
---@return boolean, string?
function LineTraffic:letIn(blockade, direction, timetableID, priority)
    local admitted = timetableID ~= nil and self:isAdmitted(blockade, timetableID)
    if blockade.closed and not admitted then
        return false, string.format("the track of blockade %s is closed", blockade.id)
    end
    local otherWay = direction == BlockadeDirection.FORWARD and BlockadeDirection.BACKWARD or BlockadeDirection.FORWARD
    local request = timetableID and self:noteRequest(blockade, timetableID, direction, priority or 1, true)
    local requests = self:getRequests(blockade)
    if blockade.direction == direction then
        if request then
            local waitingID, overdue = self:findMostOverdue(blockade, otherWay, request.priority)
            if waitingID and overdue > 0 then
                return false, string.format("%s waits at the other end of blockade %s longer than it may", waitingID, blockade.id)
            end
            requests[assert(timetableID)] = nil
        end
        self:noteLetIn(blockade, timetableID)
        return true
    end
    if not blockade.bidirectional then
        return false, string.format("blockade %s leads only the other way", blockade.id)
    end
    if not blockade:isFree() then
        return false, string.format("a train goes the other way on blockade %s", blockade.id)
    end
    if blockade:getEntryTrack(otherWay).reserved then
        return false, string.format("a train from the other end has a route onto blockade %s", blockade.id)
    end
    if request then
        local rivalID = self:findRival(blockade, otherWay, request)
        if rivalID then
            return false, string.format("%s goes onto blockade %s from the other end first", rivalID, blockade.id)
        end
        requests[assert(timetableID)] = nil
    end
    blockade:setDirection(direction)
    if direction == BlockadeDirection.BACKWARD then
        self.backwardUsed[blockade.id] = _CurrentTime:getInt()
    end
    self:noteLetIn(blockade, timetableID)
    return true
end

---Notes that the given train, if it is admitted onto the closed track of the given blockade, has been let onto it, see `:update()`.
---@private
---@param blockade Blockade The blockade.
---@param timetableID string? The timetable ID of the train.
function LineTraffic:noteLetIn(blockade, timetableID)
    local admissions = self.admissions[blockade.id]
    local admission = admissions and timetableID and admissions[timetableID]
    if admission then
        admission.letIn = true
    end
end

---Notes that the given train waits to go onto the given blockade the given way, and returns its request. It has waited since it has asked
---to go this way being ready, unless it has not asked for a while (see `REQUEST_STALE_TIME`). A train which could not go even if it was
---let in, e.g. as the station at the other end has no track for it, is not ready: it does not keep the other trains waiting, and its waiting
---starts when it is ready.
---@param blockade Blockade The blockade.
---@param timetableID string The timetable ID of the train.
---@param direction BlockadeDirection The way it goes.
---@param priority integer Its importance, see `Timetable:getPriority()`.
---@param ready boolean Whether it could go if it was let in.
---@return LineTrafficRequest
function LineTraffic:noteRequest(blockade, timetableID, direction, priority, ready)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    local request = requests[timetableID]
    if not request or request.direction ~= direction or now - request.asked > REQUEST_STALE_TIME or ready and not request.ready then
        request = {direction = direction, since = now}
        requests[timetableID] = request
    end
    request.priority, request.asked, request.ready = priority, now, ready
    if direction == BlockadeDirection.BACKWARD then
        self.backwardUsed[blockade.id] = now
    end
    return request
end

---Returns whether the given blockade is used both ways now, so that the trains at its ends may wait for each other: it is set the other way
---than forward (the way of its generator, the usual way of a track of a double-track line), or a train has gone or waited to go
---that way within `BOTH_WAYS_TIME`, e.g. as the other track of the line is closed, or as it is a single-track line.
---@param blockade Blockade The blockade.
---@return boolean
function LineTraffic:isUsedBothWays(blockade)
    if blockade.direction ~= BlockadeDirection.FORWARD then
        return true
    end
    local used = self.backwardUsed[blockade.id]
    return used ~= nil and _CurrentTime:getInt() - used <= BOTH_WAYS_TIME
end

---Returns how many seconds the given waiting train may wait while a train of the given importance goes onto the blockade the other way.
---@param request LineTrafficRequest The waiting train.
---@param otherPriority integer The importance of the other train.
---@return integer
local function getWaitLimit(request, otherPriority)
    if request.priority > otherPriority then
        return WAIT_LIMIT_MORE_IMPORTANT
    elseif request.priority < otherPriority then
        return WAIT_LIMIT_LESS_IMPORTANT
    end
    return WAIT_LIMIT_SAME
end

---Returns the timetable IDs of the trains waiting to go onto the given blockade the given way, which are ready (see `:noteRequest()`),
---in alphabetical order. The requests not asked for a while are forgotten.
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way.
---@return string[]
function LineTraffic:getReadyRequests(blockade, direction)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    local ids = {}
    for i, id in ipairs(_Utils.tableGetSortedKeys(requests)) do
        local request = requests[id]
        if now - request.asked > REQUEST_STALE_TIME then
            requests[id] = nil
        elseif request.direction == direction and request.ready then
            table.insert(ids, id)
        end
    end
    return ids
end

---Returns the train waiting to go onto the given blockade the given way which has waited the most beyond its limit (see `getWaitLimit()`)
---while a train of the given importance would go the other way, and by how many seconds, or `nil` if no ready train waits.
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the waiting trains go.
---@param otherPriority integer The importance of the train which would go the other way.
---@return string?, integer?
function LineTraffic:findMostOverdue(blockade, direction, otherPriority)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    local bestID, bestOverdue = nil, nil
    for i, id in ipairs(self:getReadyRequests(blockade, direction)) do
        local request = requests[id]
        local overdue = now - request.since - getWaitLimit(request, otherPriority)
        if not bestOverdue or overdue > bestOverdue then
            bestID, bestOverdue = id, overdue
        end
    end
    return bestID, bestOverdue
end

---Returns a train waiting to go onto the given free blockade the given way, which goes first instead of the given train, which would turn
---the blockade: one going the way the blockade is set, as long as the given train has not waited longer than it may while that one goes
---(see `getWaitLimit()`), or, if the blockade is set off, one which has waited longer. Returns `nil` if the given train may go.
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the other trains go.
---@param request LineTrafficRequest The request of the given train.
---@return string?
function LineTraffic:findRival(blockade, direction, request)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    for i, id in ipairs(self:getReadyRequests(blockade, direction)) do
        local rival = requests[id]
        if blockade.direction == direction then
            if now - request.since <= getWaitLimit(request, rival.priority) then
                return id
            end
        elseif rival.since < request.since then
            return id
        end
    end
    return nil
end

---Returns how many trains are on their way along the given blockade the given way: the trains on its tracks, if it is set that way,
---and one more if a route has been set onto it from the end where a train going that way enters it, for a train which has not entered it yet.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way.
---@return integer
function LineTraffic:countTrainsOnWay(blockade, direction)
    local trains = {}
    if blockade.direction == direction then
        for i, block in ipairs(blockade.blocks) do
            for j, id in ipairs(block.track:getTimetables()) do
                trains[id] = true
            end
        end
    end
    local count = _Utils.tableCountKeys(trains)
    if blockade:getEntryTrack(direction).reserved then
        count = count + 1
    end
    return count
end

return LineTraffic
