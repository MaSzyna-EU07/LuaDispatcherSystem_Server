-- The queues of the blockades shown by the client (`SET_BLOCKADE_QUEUE`): the trains waiting to go onto each blockade, in the order they go,
-- with why each one has not been let in, told when a queue changes.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
local Time = require("lua.core.Time")
local Protocol = require("lua.core.Protocol")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local LineWaitReason = require("lua.core.Enums.LineWaitReason")
local LineTraffic = require("lua.Dispatcher.LineTraffic")
_Log = {write = function() end}
local FORWARD, BACKWARD, OFF = BlockadeDirection.FORWARD, BlockadeDirection.BACKWARD, BlockadeDirection.OFF

-- The queues told to the client, in their order, as the blockade ID and the trains.
local sent = {}
_Com = {setBlockadeQueue = function(_, id, text) table.insert(sent, {id = id, entries = Protocol.decodeLineQueue(text)}) end}
_Obj = {getBlockade = function() return nil end, isOnRoute = function(_, track) return track.reserved == true end}

---Returns the blockade B, set forward, free, leading both ways, with no route set onto it from either end.
local function blockade()
	local reserved = {[FORWARD] = false, [BACKWARD] = false}
	local b = {id = "B", direction = FORWARD, bidirectional = true, free = true, reserved = reserved}
	function b:isFree() return self.free end
	function b:getEntryTrack(direction) return {reserved = reserved[direction]} end
	function b:setDirection(direction) self.direction = direction end
	return b
end

---Returns the trains of the last queue told, as their IDs, their reasons and the trains or stations named, e.g. `"R1:0:IC1"`.
local function last()
	local parts = {}
	for i, entry in ipairs(sent[#sent].entries) do
		table.insert(parts, string.format("%s:%s:%s", entry.timetableID, tostring(entry.reason), tostring(entry.by)))
	end
	return table.concat(parts, ",")
end

T.test("each refusal of a train tells the client why", function()
	_CurrentTime, sent = Time.hm(10, 0), {}
	local traffic, b = LineTraffic(), blockade()
	b.free = false
	assert(traffic:letIn(b, BACKWARD, "R1", 2) == false)
	traffic:update()
	assert(#sent == 1 and sent[1].id == "B" and last() == "R1:2:nil", last())
	b.free, b.reserved[FORWARD] = true, true
	traffic:letIn(b, BACKWARD, "R1", 2)
	traffic:update()
	assert(last() == "R1:3:nil", last())
	b.reserved[FORWARD], b.bidirectional = false, false
	traffic:letIn(b, BACKWARD, "R1", 2)
	traffic:update()
	assert(last() == "R1:4:nil", last())
	b.bidirectional, traffic.closed.B = true, true
	traffic:letIn(b, BACKWARD, "R1", 2)
	traffic:update()
	assert(last() == "R1:1:nil", last())
	-- A more important train waits at the other end: R1 waits its turn.
	traffic.closed.B = nil
	traffic:noteRequest(b, "IC1", FORWARD, 3, true)
	traffic:letIn(b, BACKWARD, "R1", 2)
	traffic:update()
	assert(last() == "IC1:nil:nil,R1:0:IC1", last())
end)

T.test("a train not ready tells the station it waits for, and the ready ones go first, the more important first, then the longer waiting", function()
	_CurrentTime, sent = Time.hm(10, 0), {}
	local traffic, b = LineTraffic(), blockade()
	traffic:noteRequest(b, "TM1", FORWARD, 1, false, 60, LineWaitReason.NO_ROOM_AHEAD, "Rembertów")
	traffic:noteRequest(b, "R2", FORWARD, 2, true)
	_CurrentTime = Time.hm(10, 1)
	traffic:noteRequest(b, "R1", BACKWARD, 2, true, 100, LineWaitReason.WAY_TAKEN)
	traffic:noteRequest(b, "IC1", BACKWARD, 3, true)
	traffic:update()
	assert(last() == "IC1:nil:nil,R2:nil:nil,R1:7:nil,TM1:6:Rembertów", last())
	local tm1 = sent[1].entries[4]
	assert(tm1.direction == FORWARD and not tm1.ready and tm1.since == Time.hm(10, 0))
end)

T.test("a queue is told only when it changes, and once more when nobody waits any longer", function()
	_CurrentTime, sent = Time.hm(10, 0), {}
	local traffic, b = LineTraffic(), blockade()
	traffic:noteRequest(b, "R1", FORWARD, 2, true)
	traffic:update()
	traffic:noteRequest(b, "R1", FORWARD, 2, true)
	traffic:update()
	assert(#sent == 1, "the same queue")
	-- R1 is let in.
	assert(traffic:letIn(b, FORWARD, "R1", 2))
	traffic:update()
	assert(#sent == 2 and #sent[2].entries == 0, "empty")
	traffic:update()
	assert(#sent == 2, "told once")
	-- A train which has not asked for a while is forgotten.
	traffic:noteRequest(b, "R2", FORWARD, 2, true)
	traffic:update()
	_CurrentTime = Time.hm(10, 5)
	traffic:update()
	assert(#sent == 4 and #sent[4].entries == 0, tostring(#sent))
end)

T.test("why a train could not go onto a blockade is told without noting anything, as for a train whose way up to it is taken", function()
	local traffic, b = LineTraffic(), blockade()
	assert(traffic:getEntryProblem(b, FORWARD) == nil and traffic:getEntryProblem(b, BACKWARD) == nil, "set its way, or free")
	b.free = false
	assert(traffic:getEntryProblem(b, BACKWARD) == LineWaitReason.OTHER_WAY and traffic:getEntryProblem(b, FORWARD) == nil)
	b.free, b.reserved[FORWARD] = true, true
	assert(traffic:getEntryProblem(b, BACKWARD) == LineWaitReason.ROUTE_FROM_OTHER_END)
	b.bidirectional = false
	assert(traffic:getEntryProblem(b, BACKWARD) == LineWaitReason.ONE_WAY)
	traffic.closed.B = true
	assert(traffic:getEntryProblem(b, FORWARD) == LineWaitReason.CLOSED)
end)

T.test("a one-way blockade left off, e.g. opened with a train on it, is set its only direction again for the next train going that way", function()
	local traffic, b = LineTraffic(), blockade()
	b.bidirectional, b.direction = false, OFF
	assert(traffic:getEntryProblem(b, BACKWARD) == LineWaitReason.ONE_WAY)
	b.free = false
	assert(traffic:getEntryProblem(b, FORWARD) == LineWaitReason.OTHER_WAY, "the train still on it")
	b.free = true
	assert(traffic:letIn(b, FORWARD, "R1", 2) == true and b.direction == FORWARD, tostring(b.direction))
end)

T.finish()
