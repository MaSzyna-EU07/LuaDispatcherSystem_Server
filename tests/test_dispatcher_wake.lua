-- The dispatcher of a station reacts to what happens a few seconds later, instead of waiting for its regular tick (`Dispatcher:wake()`).
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
_CurrentTime = Time.hm(10, 0)
_API = setmetatable({trainGetName = function(_, vehicle) return vehicle.timetable end}, {__index = function() return function() end end})
_Com = T.noop()
local regular = {}
function _CreateLoopEvent(name, func) regular[name] = func end
function _CreateCallback() end
local Objects = require("lua.Objects")
local Dispatcher = require("lua.Dispatcher.Dispatcher")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
_MapIndex = require("lua.core.MapIndex")()

-- Two stations next to each other, each with one track and a semaphore: ST with T1, and OT with T2.
local function tiles(trackID, semaphoreID)
	return {
		["1,1"] = {id = "track-", trackID = trackID},
		["2,1"] = {id = "track-", trackID = trackID, trainTarget = true},
		["3,1"] = {id = "semaphore3", trackID = trackID .. "W", semaphoreID = semaphoreID, semaphoreAllowTrain = true},
		["4,1"] = {id = "track-", trackID = trackID .. "W"},
	}
end

local MIN, MAX = Dispatcher.WAKE_DELAY[1], Dispatcher.WAKE_DELAY[2]
-- When each station has ticked, as `_Ticks`.
local ticked = {}
local st, ot

---Sets up the stations, whose ticks are only noted.
local function setUp()
	_Ticks = 100
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 4, h = 1, tiles = tiles("T1", "S1")})
	_Obj:addSchematic("OT"):reload({name = "Other", shortcut = "OT", w = 4, h = 1, tiles = tiles("T2", "S2")})
	_MapIndex:generate(_Obj:getSchematics())
	st, ot = _Obj:assertGetSchematic("ST").dispatcher, _Obj:assertGetSchematic("OT").dispatcher
	ticked = {}
	for name, dispatcher in pairs({ST = st, OT = ot}) do
		ticked[name] = {}
		local tick = dispatcher.tick
		dispatcher.tick = function(self)
			table.insert(ticked[name], _Ticks)
			tick(self)
		end
	end
end

---Lets the given number of seconds pass.
local function wait(seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		for i, dispatcher in ipairs(_Obj:getDispatchers()) do
			dispatcher:update()
		end
	end
end

---Returns a stand-in for a train of a dispatcher with the given status, which stays as it is.
local function train(reason, trackID)
	local result = {status = {reason = reason, since = 0}, step = 1, steps = {{tile = {trackID = trackID}}}, timetable = {getPriority = function() return 1 end},
		dispatch = function() end, updatePresence = function() end, getRemovalReason = function() end, getPriorityTime = function() return 0 end}
	result.isExpectedOn = DispatcherTrain.isExpectedOn
	return result
end

---Asserts that ST has ticked once, `MIN` to `MAX` seconds after the given moment, and OT has not.
local function assertTicked(since, what)
	assert(#ticked.ST == 1, string.format("%s: %d ticks", what, #ticked.ST))
	local delay = ticked.ST[1] - since
	assert(delay >= MIN and delay <= MAX, string.format("%s: after %d s", what, delay))
	assert(#ticked.OT == 0, what .. ": the other station has nothing to do with it")
end

T.test("the dispatcher ticks a few seconds after a track has become free, if a train of the station waits for a track or a route", function()
	setUp()
	st.trains.R1, ot.trains.R2 = train(TrainWaitReason.NO_ROUTE), train(TrainWaitReason.NO_ROUTE)
	local track = _Obj:assertGetTrack("T1")
	track:busy()
	wait(20)
	assert(#ticked.ST == 0, "nothing has become free")
	track:free()
	wait(60)
	assertTicked(120, "a track freed")
end)

T.test("a track which has become free does not wake the dispatcher if no train waits for one", function()
	for i, reason in ipairs({TrainWaitReason.ROUTES_SET, TrainWaitReason.DEPARTURE, TrainWaitReason.PARKED}) do
		setUp()
		st.trains.R1 = train(reason)
		_Obj:assertGetTrack("T1"):busy()
		_Obj:assertGetTrack("T1"):free()
		wait(60)
		assert(#ticked.ST == 0, "reason " .. reason)
	end
	setUp()
	_Obj:assertGetTrack("T1"):free()
	wait(60)
	assert(#ticked.ST == 0, "no train at all")
end)

T.test("a route released and a track no longer held wake the dispatcher as a free track does, but not a track released under a train", function()
	setUp()
	st.trains.R1 = train(TrainWaitReason.TRACK_TAKEN)
	local track = _Obj:assertGetTrack("T1")
	track:reserve()
	track:unreserve()
	wait(60)
	assertTicked(100, "a route released")
	setUp()
	st.trains.R1 = train(TrainWaitReason.TRACK_TAKEN)
	assert(_Obj.trackHolds:hold("T1", TrackHoldHolder.PARKING, "R9", TrackHoldReason.PARKING))
	wait(20)
	assert(#ticked.ST == 0)
	_Obj.trackHolds:release("T1", TrackHoldHolder.PARKING, "R9")
	wait(60)
	assertTicked(120, "a hold released")
	setUp()
	st.trains.R1 = train(TrainWaitReason.TRACK_TAKEN)
	track = _Obj:assertGetTrack("T1")
	track:busy()
	track:unreserve()
	wait(60)
	assert(#ticked.ST == 0, "still occupied")
end)

T.test("what happens before the earlier tick is seen by that one tick, and a regular tick meanwhile makes it needless", function()
	setUp()
	st.trains.R1 = train(TrainWaitReason.NO_ROUTE)
	local track = _Obj:assertGetTrack("T1")
	track:free()
	wait(MIN - 1)
	track:free()
	track:free()
	wait(60)
	assertTicked(100, "three tracks freed")
	setUp()
	st.trains.R1 = train(TrainWaitReason.NO_ROUTE)
	_Obj:assertGetTrack("T1"):free()
	wait(1)
	st:tick()
	wait(60)
	assert(#ticked.ST == 1 and ticked.ST[1] == 101, "only the regular one: " .. table.concat(ticked.ST, ","))
end)

T.test("a train arriving where it has been waited for wakes the dispatcher, and another train or track does not", function()
	setUp()
	st.trains.R1 = train(TrainWaitReason.ARRIVING, "T1")
	_Obj.trainTracker:onFrontEntered("R2", "T1")
	_Obj.trainTracker:onFrontEntered("R1", "T1W")
	wait(60)
	assert(#ticked.ST == 0, "not R1 on T1")
	_Obj.trainTracker:onFrontEntered("R1", "T1")
	wait(60)
	assertTicked(160, "arrived")
	setUp()
	st.trains.R1 = train(TrainWaitReason.DEPARTURE, "T1")
	_Obj.trainTracker:onFrontEntered("R1", "T1")
	wait(60)
	assert(#ticked.ST == 0, "it is there already")
end)

T.test("the dispatcher ticks once the driver of a train has changed the cab", function()
	setUp()
	st.trains.R1 = train(TrainWaitReason.CAB_CHANGE)
	local changedAt = 150
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getCabChangeLeft = function() return changedAt > _Ticks and changedAt - _Ticks or nil end
	st:tick()
	ticked.ST = {}
	wait(100)
	assertTicked(150, "the cab changed")
end)

T.test("moves which have finished wake the dispatcher of their station, and the ones going on do not", function()
	setUp()
	local done = false
	local job = {schematic = _Obj:assertGetSchematic("ST"), update = function() end, isDone = function() return done end, releaseHolds = function() end}
	for i, replan in ipairs({true, false}) do
		done, ticked.ST = false, {}
		local jobs = {R1 = job}
		_Obj:updateJobs(jobs, replan)
		wait(20)
		assert(#ticked.ST == 0, "going on")
		done = true
		local since = _Ticks
		_Obj:updateJobs(jobs, replan)
		wait(20)
		assertTicked(since, "finished")
	end
end)

T.test("a train taken back in its plan, as its route has been cut, wakes the dispatcher", function()
	setUp()
	local cut = setmetatable({schematic = _Obj:assertGetSchematic("ST"), step = 3, steps = {{}, {}, {}}, pendingRoutes = {}}, {__index = DispatcherTrain})
	cut:takeBackTo("S1", 1)
	assert(cut.pendingRoutes.S1 == 1)
	wait(60)
	assertTicked(100, "cut")
end)

T.test("the delay is a different one each time, and the same one when the session is replayed", function()
	local function delays()
		setUp()
		local result, different = {}, {}
		for i = 1, 40 do
			_Ticks, st.wakeAt = 100 * i, nil
			st:wake()
			local delay = st.wakeAt - _Ticks
			assert(delay >= MIN and delay <= MAX, tostring(delay))
			table.insert(result, delay)
			different[delay] = true
		end
		return table.concat(result, ","), _Utils.tableCountKeys(different)
	end
	local first, count = delays()
	assert(count == MAX - MIN + 1, "all of them: " .. count)
	assert(first == (delays()))
end)

T.test("with the waking turned off, the dispatcher ticks only regularly", function()
	setUp()
	st.trains.R1 = train(TrainWaitReason.NO_ROUTE)
	Dispatcher.WAKES = false
	_Obj:assertGetTrack("T1"):free()
	Dispatcher.WAKES = true
	wait(60)
	assert(#ticked.ST == 0)
end)

T.finish()
