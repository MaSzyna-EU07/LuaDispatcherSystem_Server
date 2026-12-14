-- Overtaking: a slow train waits on a side track of a station to let a faster train behind it pass.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly (the decision, before any route is set).
---@diagnostic disable: invisible
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

local notifications = {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable or "none" end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local Overtaking = require("lua.Dispatcher.Overtaking")
local TrainWays = require("lua.core.TrainWays")

-- The trains go east: line LW, station ST, line LE (5 block sections), and the final station FIN.
-- The line LV leads to the exit W2 of the station, whose trains go through track 2.
-- LW:  [W]  L1  L1  L_1>  L2  L_2>  L3  [E]
-- LV:  [W]  K1  [E]
-- ST:   y=1: [W2] SB  SB  SB  W5  T2   T2   T2  S_E2> \
--       y=2: [W]  SA  S_W>  W1  W3  T1   T1   T1   T1  S_E1>  W2  W4  TX  [E]
--       y=3:                     \  T4   T4   T4  S_E4>  TW2  /
-- T1 = track 1 (main), T2 = track 2 (the through track of the trains between W2 and E), T4 = track 4 (side).
-- LE:  [W]  M_1>  M1  M_2>  M2 ... M_5>  M5  [E]
-- FIN: [W]  F_W>  F1  F1
local lineWest = {name = "Line West", shortcut = "LW", w = 8, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W"},
	["2,1"] = {id = "track-", trackID = "L1"},
	["3,1"] = {id = "track-", trackID = "L1"},
	["4,1"] = {id = "semaphore3", trackID = "L2", semaphoreID = "L_1"},
	["5,1"] = {id = "track-", trackID = "L2"},
	["6,1"] = {id = "semaphore3", trackID = "L3", semaphoreID = "L_2"},
	["7,1"] = {id = "track-", trackID = "L3"},
	["8,1"] = {id = "arrow3", trackID = "L3", warpID = "E", warp = "ST", warpTargetID = "W"},
}}
local station = {name = "Station", shortcut = "ST", w = 14, h = 3, tiles = {
	["1,1"] = {id = "arrow7", trackID = "SB", warpID = "W2", warp = "LV", warpTargetID = "E"},
	["2,1"] = {id = "track-", trackID = "SB"},
	["3,1"] = {id = "track-", trackID = "SB"},
	["4,1"] = {id = "track-", trackID = "SB"},
	["5,1"] = {id = "switchL3", trackID = "TW1", switchID = "W5", maxSpeedMinus = 40},
	["6,1"] = {id = "track-", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
	["8,1"] = {id = "track-", trackID = "T2"},
	["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E2", semaphoreAllowTrain = true},
	["10,1"] = {id = "curve7", trackID = "TW2"},
	["1,2"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
	["2,2"] = {id = "track-", trackID = "SA"},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
	["5,2"] = {id = "switchR7", trackID = "TW1", switchID = "W3", maxSpeedMinus = 40},
	["6,2"] = {id = "track-", trackID = "T1"},
	["7,2"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
	["8,2"] = {id = "track-", trackID = "T1"},
	["9,2"] = {id = "track-", trackID = "T1"},
	["10,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true},
	["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2", maxSpeedMinus = 40},
	["12,2"] = {id = "switchL3", trackID = "TW2", switchID = "W4", maxSpeedMinus = 40},
	["13,2"] = {id = "track-", trackID = "TX", trainTarget = true},
	["14,2"] = {id = "arrow3", trackID = "TX", warpID = "E", warp = "LE", warpTargetID = "W"},
	["6,3"] = {id = "curve3", trackID = "T4"},
	["7,3"] = {id = "track-", trackID = "T4"},
	["8,3"] = {id = "track-", trackID = "T4", trainTarget = true, stationName = "Station", stationTrack = "4"},
	["9,3"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E4", semaphoreAllowTrain = true},
	["10,3"] = {id = "track-", trackID = "TW2"},
	["11,3"] = {id = "curve2", trackID = "TW2"},
}}
local lineWest2 = {name = "Line West 2", shortcut = "LV", w = 3, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "K1", warpID = "W"},
	["2,1"] = {id = "track-", trackID = "K1"},
	["3,1"] = {id = "arrow3", trackID = "K1", warpID = "E", warp = "ST", warpTargetID = "W2"},
}}
local lineEast = {name = "Line East", shortcut = "LE", w = 12, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "M0", warpID = "W", warp = "ST", warpTargetID = "E"},
	["12,1"] = {id = "arrow3", trackID = "M5", warpID = "E", warp = "FIN", warpTargetID = "W"},
}}
for i = 1, 5 do
	lineEast.tiles[(i * 2) .. ",1"] = {id = "semaphore3", trackID = "M" .. i, semaphoreID = "M_" .. i}
	lineEast.tiles[(i * 2 + 1) .. ",1"] = {id = "track-", trackID = "M" .. i}
end
local final = {name = "Final", shortcut = "FIN", w = 4, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "F0", warpID = "W", warp = "LE", warpTargetID = "E"},
	["2,1"] = {id = "semaphore3", trackID = "F1", semaphoreID = "F_W", semaphoreAllowTrain = true},
	["3,1"] = {id = "track-", trackID = "F1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
	["4,1"] = {id = "track-", trackID = "F1"},
}}

---Loads the schematics and creates the slow train A (70 km/h) and the fast train B with the given speed, both going to Fin.
local function setup(fastSpeed, fastCategory)
	_CurrentTime = Time.hm(10, 0)
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, lineWest2, station, lineEast, final}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	_Obj:addTimetable("TMS1", {stations = {{name = "Origin", speed = 70}, {name = "Fin", travelTime = 30}}}, "10:00")
	_Obj:addTimetable("EIC1", {category = fastCategory or "EIC", stations = {{name = "Origin", speed = fastSpeed}, {name = "Fin", travelTime = 20}}}, "10:00")
	notifications = {}
end
---Returns whether the given numbers of kilometers are the same, but for the rounding of the sums.
local function near(a, b)
	return math.abs(a - b) < 1e-9
end
---Puts the front of a train on a track, having come from another one.
local function place(timetableID, track, from)
	_Obj.trainTracker.heads[timetableID] = {track = track, from = from}
end
---Registers the slow train A at the station, approaching through its exit W, and returns it, with the decision whether it waits made,
---as it is made right before its route into the station is set. Returns also whether it has been made.
local function registerSlow()
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("TMS1"))
	local train = st.dispatcher.trains.TMS1
	return train, train:decideOvertaking()
end

T.test("the ways are measured in kilometers, by the semaphores where the schematics have no length", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local st = _Obj:assertGetSchematic("ST")
	assert(st.index:getRoutingInfo("W", "E").semaphores == 2, "S_W and S_E1")
	local slow = assert(TrainWays.getWayThrough(_Obj:assertGetTimetable("TMS1"), st, "W", "E"))
	local fast = assert(TrainWays.getWayThrough(_Obj:assertGetTimetable("EIC1"), st, "W", "E"))
	local km = Overtaking.KM_PER_SEMAPHORE
	assert(near(slow.km, 2 * km) and near(fast.km, 3 * km), slow.km .. ", " .. fast.km)
	assert(near(Overtaking.getCommonWay(slow.after, fast.after), 5 * km), "the five block sections of LE, up to Fin which has one track")
end)

---Has the slow train come onto track 4 through the switches in front of it, as a train does: their track first, then track 4.
local function arriveOnSideTrack()
	_Obj:assertGetTrack("TW1"):busy()
	_Obj:assertGetTrack("T4"):busy()
	_Obj:assertGetTrack("TW1"):free()
end

T.test("a slow train waits on a side track for a fast train behind it, and goes on once it has left the station", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "4", "the side track is track 4: " .. #train.steps)
	assert(train.steps[2].hold.by == "EIC1")
	assert(#notifications == 1 and notifications[1]:find("EIC1"), tostring(notifications[1]))
	train:dispatch()
	assert(train.step == 2, "the route to the side track is set, the route out of it is not")
	assert(_Obj:assertGetTrack("T4").reserved and not _Obj:assertGetTrack("TX").reserved)
	-- The fast train is on the station.
	place("EIC1", "T1", "TW1")
	train:dispatch()
	assert(train.step == 2, "still on the station")
	-- The fast train has left the station: the slow one goes on.
	place("EIC1", "M2", "M1")
	arriveOnSideTrack()
	train:dispatch()
	assert(train.step == 3, "the route out is set")
end)

T.test("a slow train waits until the rear of the fast train has left the station too", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local train = registerSlow()
	train:dispatch()
	arriveOnSideTrack()
	-- The front of the fast train is on the line behind the station, and its wagons are still on the last track of the station.
	_Obj:assertGetTrack("M1").vehicles[{timetable = "EIC1"}] = 1
	_Obj:assertGetTrack("M1").occupied = true
	_Obj:assertGetTrack("M0").occupied = true
	_Obj:assertGetTrack("TX").occupied = true
	place("EIC1", "M1", "M0")
	train:dispatch()
	local hold = assert(train.steps[2].hold, "no hold for the fast train")
	assert(train.step == 2 and hold.by == "EIC1" and not hold.done.EIC1, "the rear of the fast train is still on the station")
	_Obj:assertGetTrack("TX").occupied = false
	train:dispatch()
	assert(hold.done.EIC1 and train.step == 3, "the route out is set")
end)

T.test("a train waits on a track which the trains going through the station do not use, unless it is the only one free and no other train needs it soon", function()
	setup(160)
	local through = _Obj:assertGetSchematic("ST").index:getThroughTracks()
	assert(through.T1 and through.T2 and not through.T4, "track 2 is on the way between W2 and E")
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	_Obj:assertGetTrack("T4").occupied = true
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "2", "track 4 is occupied")
end)

T.test("the decision waits until the slow train is near, and so does its route into the station", function()
	setup(160)
	-- Three semaphores away: L_1, L_2 and the entrance semaphore S_W.
	place("TMS1", "L1")
	place("EIC1", "L1")
	local train, decided = registerSlow()
	assert(not decided and not train.overtakingDecided, "decided too early")
	train:dispatch()
	assert(train.step == 1 and #train.steps == 2 and not _Obj:assertGetTrack("T1").reserved and not _Obj:assertGetTrack("T4").reserved, "a route is set before the decision")
	-- Near: the decision is made, and the route to the side track set.
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	train:dispatch()
	assert(train.overtakingDecided and train.steps[2].tile.stationTrack == "4" and train.steps[2].hold.by == "EIC1")
	assert(train.step == 2 and _Obj:assertGetTrack("T4").reserved)
end)

T.test("a train which certainly is not overtaken gets its route at once, however far it is", function()
	setup(50)
	place("TMS1", "L1")
	place("EIC1", "L1")
	local train, decided = registerSlow()
	assert(decided and #train.steps == 2, "the fast train is too slow to catch up")
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T1").reserved)
end)

T.test("a train does not wait on a main track which a train registered at the station will go over, and goes on", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	_Obj:assertGetTrack("T4").occupied = true
	-- A train coming through W2 goes through track 2.
	_Obj:addTimetable("ROJ2", {stations = {{name = "Origin", speed = 100}, {name = "Fin", travelTime = 10}}}, "10:00")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W2"), _Obj:assertGetTimetable("ROJ2"))
	local train = registerSlow()
	assert(#train.steps == 2 and not train.steps[1].hold, "waits although track 4 is taken and track 2 is needed")
end)

T.test("a train does not wait on a main track which a coming train needs within 15 minutes", function()
	for _, case in ipairs({{speed = 100, waits = false}, {speed = 5, waits = true}}) do
		setup(160)
		place("TMS1", "L3", "L2")
		place("EIC1", "L2", "L1")
		_Obj:assertGetTrack("T4").occupied = true
		-- A train on the line LV goes through track 2: at 5 km/h, it needs more than 15 minutes to come.
		_Obj:addTimetable("ROJ3", {stations = {{name = "Origin", speed = case.speed}, {name = "Fin", travelTime = 30}}}, "10:00")
		place("ROJ3", "K1")
		local way = TrainWays.getWayThrough(_Obj:assertGetTimetable("ROJ3"), _Obj:assertGetSchematic("ST"), "W2", "E")
		assert(way, "the train on LV goes through the station from W2")
		local train = registerSlow()
		local waits = #train.steps == 3 and train.steps[2].tile.stationTrack == "2"
		assert(waits == case.waits, string.format("%d km/h: waits on track 2: %s", case.speed, tostring(waits)))
	end
end)

T.test("trains which have not moved since they got their timetables are found by their vehicles, and their way gives the direction", function()
	setup(160)
	-- No front is known: the vehicles were on the tracks before the trains got their timetables.
	_Obj:assertGetTrack("L3").vehicles[{timetable = "TMS1"}] = 1
	_Obj:assertGetTrack("L2").vehicles[{timetable = "EIC1"}] = 1
	assert(_Obj.trainTracker:getHead("EIC1") == nil)
	local way = TrainWays.getWayThrough(_Obj:assertGetTimetable("EIC1"), _Obj:assertGetSchematic("ST"), "W", "E")
	assert(way and near(way.km, 3 * Overtaking.KM_PER_SEMAPHORE), "going east, as its way leads through the station: " .. tostring(way and way.km))
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].hold.by == "EIC1")
end)

T.test("a fast train late by more than the limit is not waited for any longer", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local train = registerSlow()
	local hold = assert(train.steps[2].hold, "no hold for the fast train")
	-- A minute after the limit, counted from when the fast train was expected to leave the station.
	_CurrentTime = Time.hm(0, 0) + (hold.expected + Overtaking.WAIT_LIMIT + 60)
	train.step = 2
	assert(train:isStepReady() == true)
	assert(hold.finished and hold.done.EIC1)
end)

T.test("a faster train coming through another exit is let through too, the slow one waiting in front of the station if its way to the side track crosses the way of the fast one", function()
	setup(160)
	place("TMS1", "L3", "L2")
	-- The fast train comes from the line LV, which joins the way of the slow train at the station: the way to track 4 goes over TW1 as its way does.
	place("EIC1", "K1")
	local train = registerSlow()
	assert(#train.steps == 2 and train.steps[1].hold and train.steps[1].hold.by == "EIC1", "no hold in front of the station: " .. #train.steps)
	assert(notifications[#notifications]:find("waits in front of Station", 1, true), notifications[#notifications])
	train:dispatch()
	assert(train.step == 1 and not _Obj:assertGetTrack("SA").reserved, "a route is set before the fast train has passed")
end)

T.test("a slow train goes to the side track if its way there does not cross the way of the fast train coming through another exit", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "K1")
	-- As if the way from W2 did not go over the switches of the way to track 4.
	_Obj:assertGetSchematic("ST").index.routingInfo.W2.E.tracks = {SB = true, T2 = true}
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "4" and train.steps[2].hold.by == "EIC1", "steps: " .. #train.steps)
end)

T.test("a slow train waits in front of the station if no side track is free, when the fast train comes through another exit", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "K1")
	_Obj:assertGetTrack("T4").occupied = true
	_Obj:assertGetTrack("T2").occupied = true
	local train = registerSlow()
	assert(#train.steps == 2 and train.steps[1].hold and train.steps[1].hold.by == "EIC1", "steps: " .. #train.steps)
end)

---Creates the fast train ROJ5 (160 km/h) standing on track 2 of the station, where it stops for the given number of minutes
---since 9:55, and registers it at the station.
local function registerStanding(stopMinutes)
	local timetable = _Obj:addTimetable("ROJ5", {category = "ROJ", stations = {
		{name = "Origin", speed = 160}, {name = "Station", travelTime = 5, stopTime = stopMinutes, track = "2"}, {name = "Fin", travelTime = 10},
	}}, "9:50")
	timetable:setStopProgress(1, Time.hm(9, 50), Time.hm(9, 50))
	timetable:setStopProgress(2, Time.hm(9, 55), nil)
	timetable:setCurrentStation(2)
	local track = _Obj:assertGetTrack("T2")
	track.vehicles[{timetable = "ROJ5"}] = 1
	track.occupied = true
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(assert(st.index:getTrack("T2")).tiles[1], timetable)
	return st.dispatcher.trains.ROJ5
end

T.test("a train does not wait for a train which waits for it", function()
	setup(50)
	place("TMS1", "L3", "L2")
	local standing = registerStanding(7)
	-- The standing train waits to let the slow one pass, e.g. as it is faster by its speed only, by chance.
	standing.steps[1].hold = {exitOut = "E", by = "TMS1", done = {}}
	local train = registerSlow()
	for i, step in ipairs(train.steps) do
		assert(not (step.hold and step.hold.by == "ROJ5"), "waits for ROJ5")
	end
end)

T.test("a faster train standing on the station is let through if it leaves soon enough, and is waited for until it has left", function()
	setup(50)
	place("TMS1", "L3", "L2")
	-- It leaves at 10:02: the slow train would hold it up.
	local standing = registerStanding(7)
	local way = assert(standing:getWayOut("E"), "no way out of the standing train")
	assert(near(way.km, Overtaking.KM_PER_SEMAPHORE) and way.tracks.T2 and way.tracks.TX and not way.tracks.TW1, "its way out goes over track 2")
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "4" and train.steps[2].hold.by == "ROJ5", "steps: " .. #train.steps)
	train:dispatch()
	arriveOnSideTrack()
	train:dispatch()
	assert(train.step == 2, "the standing train has not left yet")
	-- It has left the station.
	_Obj:assertGetTrack("T2").vehicles = {}
	_Obj:assertGetTrack("T2").occupied = false
	place("ROJ5", "M2", "M1")
	train:dispatch()
	assert(train.step == 3, "the route out is set")
end)

T.test("the semaphores a train on the station or in front of it has to pass to leave it are counted along its plan", function()
	setup(50)
	place("TMS1", "L3", "L2")
	local train = registerSlow()
	assert(#train.steps == 2, "the slow train goes through")
	-- In front of the station: the entrance semaphore S_W and the exit semaphore S_E1, as in the routing information.
	assert(train:countSemaphoresAhead() == 2 and _Obj:assertGetSchematic("ST").index:getRoutingInfo("W", "E").semaphores == 2, tostring(train:countSemaphoresAhead()))
	-- On track 2: only the exit semaphore S_E2.
	local standing = registerStanding(7)
	assert(standing:countSemaphoresAhead() == 1, tostring(standing:countSemaphoresAhead()))
	-- A plan whose route cannot be found counts as one semaphore.
	_Obj:assertGetSchematic("ST").pathfind = function() return nil end
	assert(train:countSemaphoresAhead() == 1)
end)

T.test("a faster train standing on the station is not let through if it leaves much later than the slow train could", function()
	setup(50)
	place("TMS1", "L3", "L2")
	-- It leaves at 10:25.
	registerStanding(30)
	local train = registerSlow()
	assert(#train.steps == 2 and not train.steps[1].hold, "steps: " .. #train.steps)
end)

T.test("a slow train waits in front of the station for a faster train standing on it, if no side track is free", function()
	setup(50)
	place("TMS1", "L3", "L2")
	registerStanding(7)
	_Obj:assertGetTrack("T4").occupied = true
	local train = registerSlow()
	assert(#train.steps == 2 and train.steps[1].hold and train.steps[1].hold.by == "ROJ5", "steps: " .. #train.steps)
end)

T.test("a slow train waits on another side track if the one picked is taken before it comes, or goes on if there is none", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "4", "track 4 first")
	-- Another train takes track 4 before the route to it is set.
	_Obj:assertGetTrack("T4").occupied = true
	train:dispatch()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "2" and train.steps[2].hold.by == "EIC1", "track 2 instead")
	assert(train.step == 2 and _Obj:assertGetTrack("T2").reserved, "the route to track 2 is not set")
	-- Both are taken before the route is set: the fast train comes behind the slow one, which goes on, not to hold it up in front of the station.
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	train = registerSlow()
	_Obj:assertGetTrack("T4").occupied = true
	_Obj:assertGetTrack("T2").occupied = true
	train:dispatch()
	assert(#train.steps == 2 and not train.steps[1].hold and train.step == 2, "steps: " .. #train.steps .. ", step " .. train.step)
	assert(notifications[#notifications]:find("no side track is free", 1, true), notifications[#notifications])
end)

T.test("a slow train waits in front of the station if its side track is taken before it comes, when the fast train comes through another exit", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "K1")
	-- As if the way from W2 did not go over the switches of the way to track 4.
	_Obj:assertGetSchematic("ST").index.routingInfo.W2.E.tracks = {SB = true, T2 = true}
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].tile.stationTrack == "4", "track 4 first")
	_Obj:assertGetTrack("T4").occupied = true
	train:dispatch()
	assert(#train.steps == 2 and train.steps[1].hold and train.steps[1].hold.by == "EIC1" and train.step == 1, "steps: " .. #train.steps)
	assert(not _Obj:assertGetTrack("SA").reserved, "a route is set before the fast train has passed")
end)

T.test("a train behind is let through if it would come within 2 block sections of the slow one, not only if it would catch up", function()
	-- With 75 km/h, the fast train is only a little faster, and would not catch up before Fin, but it would come within 2 block sections.
	setup(75)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local candidates = Overtaking.getCandidates(_Obj:assertGetTimetable("TMS1"), _Obj:assertGetSchematic("ST"), "E", 2 * Overtaking.KM_PER_SEMAPHORE)
	assert(#candidates == 1 and candidates[1].advantage > Overtaking.MARGIN, "advantage " .. tostring(candidates[1] and candidates[1].advantage))
	local train = registerSlow()
	assert(#train.steps == 3 and train.steps[2].hold.by == "EIC1")
end)

T.test("the length of a line schematic is taken instead of its block sections", function()
	setup(160)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local function measure()
		local st = _Obj:assertGetSchematic("ST")
		local slow = assert(TrainWays.getWayThrough(_Obj:assertGetTimetable("TMS1"), st, "W", "E"))
		local fast = assert(TrainWays.getWayThrough(_Obj:assertGetTimetable("EIC1"), st, "W", "E"))
		local candidates = Overtaking.getCandidates(_Obj:assertGetTimetable("TMS1"), st, "E", slow.km)
		return Overtaking.getCommonWay(slow.after, fast.after), assert(candidates[1]).advantage
	end
	local common, before = measure()
	assert(near(common, 5 * Overtaking.KM_PER_SEMAPHORE), "the five block sections of LE: " .. common)
	-- LE is 20 km long: each train needs longer on it, the slow one (70 km/h) more than the fast one (160 km/h).
	local long = _Utils.copyTable(lineEast)
	long.length = 20
	_Obj:assertGetSchematic("LE"):reload(long)
	local longCommon, after = measure()
	local expected = (20 - common) * (3600 / 70 - 3600 / 160)
	assert(longCommon == 20 and math.abs(after - before - expected) < 1e-6, string.format("%s km, %s s more instead of %s s", longCommon, after - before, expected))
end)

T.test("a train behind which cannot catch up, or is not more important and hardly faster, is not let through", function()
	setup(50)
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	local train = registerSlow()
	assert(#train.steps == 2 and not train.steps[1].hold, "the fast train is too slow")
	-- A train of the same priority, only 7% faster, is not let through, although it would catch up.
	setup(75)
	_Obj:assertGetTimetable("TMS1").category = "EIC"
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	assert(#registerSlow().steps == 2, "same priority")
	-- One much faster is, as a fast freight train behind a slow one.
	setup(160)
	_Obj:assertGetTimetable("TMS1").category = "EIC"
	place("TMS1", "L3", "L2")
	place("EIC1", "L2", "L1")
	assert(#registerSlow().steps == 3, "same priority, more than twice as fast")
end)

T.test("a train not more important is let through with a chance growing with how much faster it is", function()
	setup(160)
	local slow, fast = _Obj:assertGetTimetable("TMS1"), _Obj:assertGetTimetable("EIC1")
	local function chance(speed, category)
		fast.stations[1].speed = speed
		fast.category = category
		return Overtaking.getCandidateChance(slow, fast)
	end
	local function near(a, b) return math.abs(a - b) < 1e-9 end
	-- The slow train, a regional one (R), goes 70 km/h; the one behind it is a regional one too, an express one (EIC), more important,
	-- or, with the slow one an express one, a regional one, less important.
	slow.category = "R"
	assert(chance(77, "R") == 0 and chance(80, "R") == 0, "10% and 14% faster")
	assert(near(chance(84, "R"), 0.5) and chance(90, "R") == 1 and chance(105, "R") == 1, "20%, 29% and 50% faster")
	assert(chance(50, "EIC") == 1, "more important, even slower")
	slow.category = "EIC"
	assert(near(chance(105, "R"), Overtaking.LESS_IMPORTANT_CHANCE) and near(chance(84, "R"), Overtaking.LESS_IMPORTANT_CHANCE / 2), "less important")
	assert(chance(77, "R") == 0, "less important and hardly faster")
end)

T.test("whether a train with a chance is let through is drawn once for the two trains at the station", function()
	setup(84)
	_Obj:assertGetTimetable("TMS1").category = "EIC"
	_Obj:assertGetTimetable("EIC1").category = "EIC"
	local random = _Random
	local draws = {}
	for _, value in ipairs({0.4, 0.6}) do
		_Random = {derive = function(_, ...)
			table.insert(draws, table.concat({...}, " "))
			return {float = function() return value end}
		end}
		local slow, fast, st = _Obj:assertGetTimetable("TMS1"), _Obj:assertGetTimetable("EIC1"), _Obj:assertGetSchematic("ST")
		-- 20% faster: a chance of a half.
		assert(Overtaking.isCandidate(slow, fast, st) == (value < 0.5), "drawn " .. value)
	end
	_Random = random
	assert(draws[1] == "overtaking_candidate TMS1 ST EIC1", tostring(draws[1]))
end)

T.test("an uncertain case is decided at random, more likely to wait the bigger the advantage", function()
	-- With 60 km/h, the advantage is about -23 s, as the slow train has to be 2 block sections ahead:
	-- the train waits with the probability of about 0.31.
	local random = _Random
	for _, case in ipairs({{0.2, true}, {0.5, false}}) do
		setup(60)
		local keys
		_Random = {derive = function(_, ...)
			keys = table.concat({...}, " ")
			return {float = function() return case[1] end}
		end}
		place("TMS1", "L3", "L2")
		place("EIC1", "L2", "L1")
		local train = registerSlow()
		assert((#train.steps == 3) == case[2], "random " .. case[1])
		assert(keys == "overtaking TMS1 ST EIC1", keys)
	end
	_Random = random
end)

T.finish()
