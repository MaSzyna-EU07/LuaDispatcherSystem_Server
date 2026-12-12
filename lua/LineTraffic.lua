local Class = require("lua.core.class")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local LineWaitReason = require("lua.core.Enums.LineWaitReason")
local Protocol = require("lua.core.Protocol")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")

---The traffic on the line tracks between the stations: which train the dispatchers let onto a blockade (see `Blockade`) and when.
---A line track takes the trains going one way at a time, so a train going the other way than its blockade is set turns it once it is free,
---and the trains waiting at both ends of a blockade take turns in batches. The blockades themselves only behave as the devices do.
---@class LineTraffic : Class
---@overload fun(): LineTraffic
local LineTraffic = Class:derive("LineTraffic")

---How many seconds a train waiting to go onto a blockade from its other end may wait while the trains of the same importance
---(see `Timetable:getPriority()`) going the way the blockade is set go on onto it, see `LineTraffic:letIn()`. Between trains of different
---importance, the more important one always goes first, however long the other one waits.
local WAIT_LIMIT = 10 * 60
---After how many seconds without being asked again a train is no longer taken for waiting, e.g. as it has got another plan.
---The dispatchers ask for their trains each time their stations tick, at least every half a minute.
local REQUEST_STALE_TIME = 90
---For how many seconds after a train has gone or waited to go the other way than the forward direction a blockade is taken for one used
---both ways, see `LineTraffic:isUsedBothWays()`.
local BOTH_WAYS_TIME = 30 * 60
---The texts of the reasons why a train is not let onto a blockade as far as the blockade goes (see `LineTraffic:getEntryProblem()`),
---for its dispatcher, with the ID of the blockade.
---@type table<LineWaitReason, string>
local ENTRY_PROBLEM_TEXTS = {
    [LineWaitReason.CLOSED] = "the track of blockade %s is closed",
    [LineWaitReason.ONE_WAY] = "blockade %s leads only the other way",
    [LineWaitReason.OTHER_WAY] = "a train goes the other way on blockade %s",
    [LineWaitReason.ROUTE_FROM_OTHER_END] = "a train from the other end has a route onto blockade %s",
}

---A train waiting to go onto a blockade: the way it goes, its importance (see `Timetable:getPriority()`) and its speed in km/h
---(see `Timetable:getMaxSpeed()`), when it has started waiting and when it has asked last, as `Time:getInt()`, whether it could go
---if it was let in (see `LineTraffic:noteRequest()`), and why it has not been let in, with the train or the station that reason names,
---if it is known (see `LineTraffic:letIn()`), for the client (see `LineTraffic:sendQueues()`).
---@alias LineTrafficRequest {direction: BlockadeDirection, priority: integer, speed: number, since: integer, asked: integer, ready: boolean, reason: LineWaitReason?, by: string?}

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
    ---The train let onto each blockade last, keyed by the blockade ID: the way it goes, its importance and its speed,
    ---see `:canFollow()`.
    ---@type table<string, {direction: BlockadeDirection, priority: integer, speed: number}>
    self.lastLetIn = {}
    ---The closed blockades, onto which no train is let, keyed by their IDs, see `:setClosed()`. Kept by the ID, so that a blockade stays
    ---closed when it is generated again.
    ---@type table<string, true>
    self.closed = {}
    ---The trains admitted onto the closed track of each blockade, keyed by the blockade ID and the timetable ID (see `:setAdmitted()`):
    ---whether the train has been let onto it, and whether it has been seen on it since.
    ---@type table<string, table<string, {letIn: boolean, entered: boolean}>>
    self.admissions = {}
    ---The text of the trains waiting to go onto each blockade the client has been told last, keyed by the blockade ID, see `:sendQueues()`.
    ---@type table<string, string>
    self.sentQueues = {}
end

---Returns whether the given blockade is closed, see `:setClosed()`.
---@param blockade Blockade The blockade.
---@return boolean
function LineTraffic:isClosed(blockade)
    return self.closed[blockade.id] == true
end

---Closes or opens the given blockade, and tells the client. A closed blockade is set off, with no direction. No train is let onto it unless it is
---admitted (see `:letIn()`), and the ways of the other trains do not lead onto it (see `MapPathfinder`). An opened blockade has no trains
---admitted onto it any longer, and a one-way one gets its only direction back, or, if a train is on it, once a train is let onto it.
---Whether it may be closed is checked by `Blockade:getClosingProblem()`.
---@param blockade Blockade The blockade.
---@param closed boolean Whether the track is to be closed.
function LineTraffic:setClosed(blockade, closed)
    if self:isClosed(blockade) == closed then
        return
    end
    self.closed[blockade.id] = closed or nil
    blockade:say(closed and "Closed" or "Opened", Severity.INFO)
    _Com:setBlockadeClosed(blockade.id, closed)
    if closed then
        blockade:setDirection(BlockadeDirection.OFF)
    else
        if not blockade.bidirectional then
            blockade:setDirection(BlockadeDirection.FORWARD)
        end
        self:clearAdmissions(blockade)
    end
end

---Sets the given blockade, generated again, off if it is closed, and tells the client, which knows it as a new one, that it is.
---@param blockade Blockade The blockade.
function LineTraffic:onBlockadeGenerated(blockade)
    if self:isClosed(blockade) then
        _Com:setBlockadeClosed(blockade.id, true)
        blockade:setDirection(BlockadeDirection.OFF)
    end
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
    _Com:setBlockadeAdmitted(blockade.id, self:getAdmitted(blockade))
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
    _Com:setBlockadeAdmitted(blockade.id, {})
end

---Ends the admissions of the trains which have left the closed track they have been admitted onto: let onto it, seen on it (the blockade
---not free), and the blockade free again. The client is told, and so it is of the trains waiting at the blockades (see `:sendQueues()`).
---Called every second.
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
                local message = Message("blockade.left", {train = timetableID, blockade = blockadeID})
                _Com:notify(message, NotificationColor.GREEN)
                self:setAdmitted(blockade, timetableID, false)
            end
        end
    end
    self:sendQueues()
end

---Tells the client the trains waiting to go onto each blockade whose queue has changed since it has been told last (see `Communication:setBlockadeQueue()`):
---the ready ones first, as only they keep the others waiting (see `:noteRequest()`), then the more important ones, and then the ones waiting longer,
---as they go (see `:letIn()`). The requests not asked for a while are forgotten, and a blockade nobody waits for any longer is told so once.
---@private
function LineTraffic:sendQueues()
    local ids = {}
    for id, _ in pairs(self.requests) do ids[id] = true end
    for id, _ in pairs(self.sentQueues) do ids[id] = true end
    for i, blockadeID in ipairs(_Utils.tableGetSortedKeys(ids)) do
        local requests = self.requests[blockadeID] or {}
        local timetableIDs = LineTraffic.dropStaleRequests(requests)
        table.sort(timetableIDs, function(a, b)
            local ra, rb = requests[a], requests[b]
            if ra.ready ~= rb.ready then
                return ra.ready
            end
            if ra.priority ~= rb.priority then
                return ra.priority > rb.priority
            end
            if ra.since ~= rb.since then
                return ra.since < rb.since
            end
            return a < b
        end)
        ---@type LineQueueEntry[]
        local entries = {}
        for j, timetableID in ipairs(timetableIDs) do
            local request = requests[timetableID]
            table.insert(entries, {timetableID = timetableID, direction = request.direction, ready = request.ready,
                since = Time({s = request.since}), reason = request.reason, by = request.by})
        end
        local text = Protocol.encodeLineQueue(entries)
        if text ~= (self.sentQueues[blockadeID] or "") then
            _Com:setBlockadeQueue(blockadeID, text)
        end
        self.sentQueues[blockadeID] = #entries > 0 and text or nil
        if not next(requests) then
            self.requests[blockadeID] = nil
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
---A train given by its timetable ID waits its turn among the trains waiting at both ends (see `:noteRequest()`): a more important train
---always goes first (see `:findBlockingRequest()`, `:findRival()`), and the trains of the same importance take turns in batches: the trains
---going the way the blockade is set go on onto it while no train from the other end has waited longer than `WAIT_LIMIT`, and then
---the blockade is turned for that one once it is free. A blockade set off is turned for the most important train, of them the one
---which has waited the longest.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the train goes, `FORWARD` or `BACKWARD`.
---@param timetableID string? The timetable ID of the train, to wait its turn.
---@param priority integer? The importance of the train, see `Timetable:getPriority()`.
---@param speed number? The speed of the train in km/h, see `Timetable:getMaxSpeed()`.
---@return boolean, string?
function LineTraffic:letIn(blockade, direction, timetableID, priority, speed)
    local admitted = timetableID ~= nil and self:isAdmitted(blockade, timetableID)
    local problem = self:getEntryProblem(blockade, direction, admitted)
    if problem == LineWaitReason.CLOSED then
        local waiting = timetableID and self:getRequests(blockade)[timetableID]
        if waiting then
            waiting.reason, waiting.by = LineWaitReason.CLOSED, nil
        end
        return false, ENTRY_PROBLEM_TEXTS[problem]:format(blockade.id)
    end
    local otherWay = LineTraffic.getOtherWay(direction)
    local request = timetableID and self:noteRequest(blockade, timetableID, direction, priority or 1, true, speed)
    local requests = self:getRequests(blockade)
    ---Notes why the train has not been let in, for the client, and returns the reason for its dispatcher.
    ---@param reason LineWaitReason
    ---@param by string?
    ---@param text string
    ---@return boolean, string
    local function refuse(reason, by, text)
        if request then
            request.reason, request.by = reason, by
        end
        return false, text
    end
    if problem then
        return refuse(problem, nil, ENTRY_PROBLEM_TEXTS[problem]:format(blockade.id))
    end
    if blockade.direction == direction then
        if request then
            local waitingID, reason = self:findBlockingRequest(blockade, otherWay, request)
            if waitingID then
                return refuse(LineWaitReason.TURN, waitingID, string.format("%s waits at the other end of blockade %s, %s", waitingID, blockade.id, reason))
            end
            requests[assert(timetableID)] = nil
        end
        self:noteLetIn(blockade, direction, timetableID, request)
        return true
    end
    if request then
        local rivalID = self:findRival(blockade, otherWay, request)
        if rivalID then
            return refuse(LineWaitReason.TURN, rivalID, string.format("%s goes onto blockade %s from the other end first", rivalID, blockade.id))
        end
        requests[assert(timetableID)] = nil
    end
    blockade:setDirection(direction)
    if direction == BlockadeDirection.BACKWARD then
        self.backwardUsed[blockade.id] = _CurrentTime:getInt()
    end
    self:noteLetIn(blockade, direction, timetableID, request)
    return true
end

---Returns the other way than the given one along a blockade.
---@param direction BlockadeDirection The way, `FORWARD` or `BACKWARD`.
---@return BlockadeDirection
function LineTraffic.getOtherWay(direction)
    return direction == BlockadeDirection.FORWARD and BlockadeDirection.BACKWARD or BlockadeDirection.FORWARD
end

---Returns whether a train could go onto the given blockade the given way now, as far as the blockade goes: it is not closed, and it is set
---that way, or it can be turned that way, as it can go both ways, it is free, and no route has been set onto it from its other end.
---Unlike `:letIn()`, nothing is noted, and the turns of the trains waiting are not taken into account.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the train goes.
---@return boolean
function LineTraffic:canEnter(blockade, direction)
    return self:getEntryProblem(blockade, direction) == nil
end

---Returns why a train could not go onto the given blockade the given way now, as far as the blockade goes (see `:canEnter()`), or `nil`
---if it could: e.g. why the way of a train up to the blockade is taken, by a train coming the other way along it.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the train goes.
---@param admitted boolean? Whether the train is admitted onto the track if it is closed, see `:setAdmitted()`.
---@return LineWaitReason?
function LineTraffic:getEntryProblem(blockade, direction, admitted)
    if self:isClosed(blockade) and not admitted then
        return LineWaitReason.CLOSED
    end
    if blockade.direction == direction then
        return nil
    end
    -- A one-way blockade set off, e.g. opened with a train on it, is set its only direction again for a train going that way.
    if not blockade.bidirectional and direction == BlockadeDirection.BACKWARD then
        return LineWaitReason.ONE_WAY
    elseif not blockade:isFree() then
        return LineWaitReason.OTHER_WAY
    elseif blockade:getEntryTrack(LineTraffic.getOtherWay(direction)).reserved then
        return LineWaitReason.ROUTE_FROM_OTHER_END
    end
    return nil
end

---Notes that the given train has been let onto the given blockade the given way: the train the next ones going that way follow
---(see `:canFollow()`), and, if it is admitted onto the closed track, that it has been let onto it (see `:update()`).
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the train goes.
---@param timetableID string? The timetable ID of the train.
---@param request LineTrafficRequest? Its request, with its importance and speed, if it is known.
function LineTraffic:noteLetIn(blockade, direction, timetableID, request)
    self.lastLetIn[blockade.id] = request and {direction = direction, priority = request.priority, speed = request.speed} or nil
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
---@param speed number? Its speed in km/h, see `Timetable:getMaxSpeed()`.
---@param reason LineWaitReason? Why it waits, if it is known before it is asked to be let in, e.g. why it is not ready, see `:letIn()`.
---@param by string? The train or the station the reason names.
---@return LineTrafficRequest
function LineTraffic:noteRequest(blockade, timetableID, direction, priority, ready, speed, reason, by)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    local request = requests[timetableID]
    if not request or request.direction ~= direction or now - request.asked > REQUEST_STALE_TIME or ready and not request.ready then
        request = {direction = direction, since = now}
        requests[timetableID] = request
    end
    request.priority, request.asked, request.ready, request.speed = priority, now, ready, speed or 0
    request.reason, request.by = reason, by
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

---Returns the timetable IDs of the trains waiting to go onto the given blockade the given way, which are ready (see `:noteRequest()`),
---in alphabetical order. The requests not asked for a while are forgotten.
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way.
---@return string[]
function LineTraffic:getReadyRequests(blockade, direction)
    local requests = self:getRequests(blockade)
    local ids = {}
    for i, id in ipairs(LineTraffic.dropStaleRequests(requests)) do
        local request = requests[id]
        if request.direction == direction and request.ready then
            table.insert(ids, id)
        end
    end
    return ids
end

---Forgets the given requests which have not been asked for for `REQUEST_STALE_TIME`, and returns the timetable IDs of the other ones,
---in alphabetical order.
---@private
---@param requests table<string, LineTrafficRequest> The requests of a blockade, keyed by the timetable ID.
---@return string[]
function LineTraffic.dropStaleRequests(requests)
    local now = _CurrentTime:getInt()
    local ids = {}
    for i, id in ipairs(_Utils.tableGetSortedKeys(requests)) do
        if now - requests[id].asked > REQUEST_STALE_TIME then
            requests[id] = nil
        else
            table.insert(ids, id)
        end
    end
    return ids
end

---Returns a train waiting to go onto the given blockade the given way, which keeps the given train from going onto it the other way,
---the way the blockade is set, and why, or `nil` if none does: a more important train always does, unless the given train follows
---a more important one at least as fast (see `:canFollow()`), and one of the same importance once it has waited longer than `WAIT_LIMIT`.
---A less important one never does, however long it waits. Of several, the most important one which has waited the longest is given.
---@private
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way the waiting trains go.
---@param request LineTrafficRequest The request of the given train.
---@return string?, string?
function LineTraffic:findBlockingRequest(blockade, direction, request)
    local now = _CurrentTime:getInt()
    local requests = self:getRequests(blockade)
    local follows = self:canFollow(blockade, request)
    local bestID, best = nil, nil
    for i, id in ipairs(self:getReadyRequests(blockade, direction)) do
        local waiting = requests[id]
        local blocks = waiting.priority > request.priority and not follows
            or waiting.priority == request.priority and now - waiting.since > WAIT_LIMIT
        if blocks and (not best or waiting.priority > best.priority or waiting.priority == best.priority and waiting.since < best.since) then
            bestID, best = id, waiting
        end
    end
    if not best then
        return nil
    end
    return bestID, best.priority > request.priority and "more important" or "longer than it may"
end

---Returns whether the given train may follow the train let onto the given blockade last (see `:noteLetIn()`), while a more important
---train waits at the other end: that train goes the same way, is more important than the given one, and still goes along the blockade
---(it is not free, or a route has been set onto it), and the given train is at least as fast, so that it does not hold that one up longer.
---@private
---@param blockade Blockade The blockade.
---@param request LineTrafficRequest The request of the given train.
---@return boolean
function LineTraffic:canFollow(blockade, request)
    local front = self.lastLetIn[blockade.id]
    if not front or front.direction ~= request.direction or front.priority <= request.priority or request.speed < front.speed then
        return false
    end
    return not blockade:isFree() or blockade:getEntryTrack(request.direction).reserved
end

---Returns a train waiting to go onto the given free blockade the given way, which goes first instead of the given train, which would turn
---the blockade: a more important one; of the same importance, one going the way the blockade is set, as long as the given train has not
---waited longer than `WAIT_LIMIT`, or, if the blockade is set off, one which has waited longer. Returns `nil` if the given train may go.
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
        if rival.priority > request.priority then
            return id
        elseif rival.priority == request.priority then
            if blockade.direction == direction then
                if now - request.since <= WAIT_LIMIT then
                    return id
                end
            elseif rival.since < request.since then
                return id
            end
        end
    end
    return nil
end

---Returns how many trains are on their way along the given blockade the given way: the trains on its tracks, if it is set that way,
---which meet the given condition, if one is given, and one more if a route has been set onto it from the end where a train going that way
---enters it, for a train which has not entered it yet.
---@param blockade Blockade The blockade.
---@param direction BlockadeDirection The way.
---@param counts (fun(timetableID: string): boolean)? Whether a train on the blockade is counted.
---@return integer
function LineTraffic:countTrainsOnWay(blockade, direction, counts)
    local trains = {}
    if blockade.direction == direction then
        for i, block in ipairs(blockade.blocks) do
            for j, id in ipairs(block.track:getTimetables()) do
                if not counts or counts(id) then
                    trains[id] = true
                end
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
