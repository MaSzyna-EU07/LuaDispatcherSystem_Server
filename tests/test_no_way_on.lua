-- A train which cannot go on from a schematic, e.g. as the exit it should leave through has no track ID, waits on a side track
-- of the station instead of in front of it, and goes on once the schematic is fixed and loaded again.
-- A train whose way out of the station is taken for now comes in up to the exit semaphore and waits there.
local T = dofile("tests/helper.lua")
-- This file stands in for parts of the index of the station to give it a second side track.
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
local Speed = require("lua.core.Enums.Speed")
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
local PathMode = require("lua.core.Enums.PathMode")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
local MapIndex = require("lua.core.MapIndex")

-- The train goes east: line LW, station ST, line LE, and the final station FIN.
-- LW:  [W]  L1  L1  L_1>  L2  L_2>  L3  [E]
-- ST:   y=1: [W]  SA  S_W>  W1  T1   T1   T1   T1  S_E1>  W2  TX  [E]
--       y=2:                  \  T4   T4   T4  S_E4>  TW2 /
--       y=3:                                                   TD (an isolated track of the station Dead)
-- T1 = track 1 (the through track), T4 = track 4 (side).
-- LE:  [W]  M1  [E]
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
---Returns the data of the station, with its exit E having the given track ID.
local function stationData(exitTrackID)
	return {name = "Station", shortcut = "ST", w = 12, h = 3, tiles = {
		["1,1"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
		["2,1"] = {id = "track-", trackID = "SA"},
		["3,1"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["4,1"] = {id = "switchR7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
		["5,1"] = {id = "track-", trackID = "T1"},
		["6,1"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["7,1"] = {id = "track-", trackID = "T1"},
		["8,1"] = {id = "track-", trackID = "T1"},
		["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true, semaphoreAllowSz = true},
		["10,1"] = {id = "switchL3", trackID = "TW2", switchID = "W2", maxSpeedMinus = 40},
		["11,1"] = {id = "track-", trackID = "TX", trainTarget = true},
		["12,1"] = {id = "arrow3", trackID = exitTrackID, warpID = "E", warp = "LE", warpTargetID = "W"},
		["5,2"] = {id = "curve3", trackID = "T4"},
		["6,2"] = {id = "track-", trackID = "T4"},
		["7,2"] = {id = "track-", trackID = "T4", trainTarget = true, stationName = "Station", stationTrack = "4"},
		["8,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E4", semaphoreAllowTrain = true},
		["9,2"] = {id = "curve2", trackID = "TW2"},
		["11,3"] = {id = "track-", trackID = "TD", trainTarget = true, stationName = "Dead", stationTrack = "1"},
	}}
end
local lineEast = {name = "Line East", shortcut = "LE", w = 3, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "M1", warpID = "W", warp = "ST", warpTargetID = "E"},
	["2,1"] = {id = "track-", trackID = "M1"},
	["3,1"] = {id = "arrow3", trackID = "M1", warpID = "E", warp = "FIN", warpTargetID = "W"},
}}
local final = {name = "Final", shortcut = "FIN", w = 4, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "F0", warpID = "W", warp = "LE", warpTargetID = "E"},
	["2,1"] = {id = "semaphore3", trackID = "F1", semaphoreID = "F_W", semaphoreAllowTrain = true},
	["3,1"] = {id = "track-", trackID = "F1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
	["4,1"] = {id = "track-", trackID = "F1"},
}}

---Loads the schematics, the exit E of the station with the given track ID, and creates the train R1 going to the given station.
local function setup(exitTrackID, destination)
	_CurrentTime = Time.hm(10, 0)
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, stationData(exitTrackID), lineEast, final}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	_Obj:addTimetable("R1", {stations = {{name = "Origin", speed = 80}, {name = destination or "Fin", travelTime = 20}}}, "10:00")
	_Obj.trainTracker.heads.R1 = {track = "L3", from = "L2"}
	notifications = {}
end
---Registers the train at the station, approaching through its exit W, and returns it.
local function register()
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("R1"))
	return st.dispatcher.trains.R1
end
---Returns the station tracks of the plan of the given train, e.g. `"W,4"` for the exit W and track 4.
local function stepNames(train)
	local names = {}
	for i, step in ipairs(train.steps) do
		table.insert(names, step.tile.stationTrack or step.tile.warpID or step.tile.trackID)
	end
	return table.concat(names, ",")
end

T.test("the station is laid out as the test expects", function()
	setup("TX")
	local st = _Obj:assertGetSchematic("ST")
	local through = st.index:getThroughTracks()
	assert(through.T1 and not through.T4, "track 1 is the through track")
	assert(stepNames(register()) == "W,E", "a train which can go on goes through: " .. stepNames(register()))
end)

T.test("a train whose exit has no track ID waits on a side track, and the client is told why", function()
	setup(nil)
	local train = register()
	assert(stepNames(train) == "W,4", stepNames(train))
	assert(train.steps[2].park, "the side track is where it stays")
	assert(#notifications == 1 and notifications[1]:find("cannot go on from ST", 1, true) and notifications[1]:find("track 4", 1, true), tostring(notifications[1]))
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T4").reserved, "the route to the side track is set")
end)

T.test("a train which cannot go on waits in front of the station if no side track is free, and never on the through track", function()
	setup(nil)
	_Obj:assertGetTrack("T4").occupied = true
	local train = register()
	assert(stepNames(train) == "W", stepNames(train))
	assert(#notifications == 1 and notifications[1]:find("no side track is free", 1, true), tostring(notifications[1]))
end)

T.test("a train which cannot go on does not go to the through track when its side track has been taken since the plan was made", function()
	setup(nil)
	local train = register()
	assert(stepNames(train) == "W,4")
	_Obj:assertGetTrack("T4").occupied = true
	train:dispatch()
	assert(train.step == 1 and not _Obj:assertGetTrack("T1").reserved, "the train waits rather than go to the through track")
end)

T.test("a side track without a platform is taken before a nearer one with a platform, which is taken only if no other is free", function()
	setup(nil)
	local st = _Obj:assertGetSchematic("ST")
	-- Track 4 has a platform, and a farther side track 5 has none.
	local station = st.index.stations.Station
	local t5 = {trackID = "T5", stationName = "Station", stationTrack = "5", getTrack = function() return nil end, getLocation = function() return "T5" end}
	station.tracks["5"] = t5
	station.platforms["4"] = "1"
	local doesPathExist, getTrackDistance = st.doesPathExist, st.index.getTrackDistance
	st.doesPathExist = function(self, tiles, mode) return tiles[2] == t5 or doesPathExist(self, tiles, mode) end
	st.index.getTrackDistance = function(self, a, b) return b == "T5" and 100 or getTrackDistance(self, a, b) end
	local train = register()
	assert(stepNames(train) == "W,5", stepNames(train))
	-- With track 5 taken, the train takes the track with a platform, and the client is told so.
	st.dispatcher.trains = {}
	notifications = {}
	t5.getTrack = function() return {reserved = true} end
	train = register()
	assert(stepNames(train) == "W,4", stepNames(train))
	assert(notifications[1]:find("at platform 1", 1, true), notifications[1])
end)

T.test("a train which cannot reach any track of its final station waits on a side track", function()
	setup("TX", "Dead")
	local train = register()
	assert(stepNames(train) == "W,4", stepNames(train))
	assert(notifications[1] and notifications[1]:find("final station Dead", 1, true), tostring(notifications[1]))
end)

T.test("a train which could go on only the other way is told it can run around its train", function()
	setup("TX")
	-- The train stands on track 4 heading west, back towards the exit W, while its way to Fin leads east.
	local t4 = _Obj:assertGetTrack("T4")
	t4.vehicles[{timetable = "R1"}] = 1
	t4.occupied = true
	_Obj.trainTracker.heads.R1 = {track = "T4", from = "TW2"}
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	local train = assert(st.dispatcher.trains.R1, "the train standing on track 4 is not registered")
	assert(#train.steps == 1, stepNames(train))
	local text = notifications[#notifications]
	assert(text and text:find("has to change direction here", 1, true) and text:find("`ob T4`", 1, true), tostring(text))
end)

T.test("a train with a locomotive which could go on only the other way gets it run around itself, tried again until it starts", function()
	setup("TX")
	-- As above, but the train cannot be driven from its rear end.
	local t4 = _Obj:assertGetTrack("T4")
	t4.vehicles[{timetable = "R1"}] = 1
	t4.occupied = true
	_Obj.trainTracker.heads.R1 = {track = "T4", from = "TW2"}
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return false end
	local calls, started = {}, false
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.startRunAround = function(_, track, givenStanding, quiet)
		table.insert(calls, string.format("%s %s %s", track.id, tostring(givenStanding), tostring(quiet)))
		return started
	end
	_Ticks = 0
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	local train = assert(st.dispatcher.trains.R1, "the train standing on track 4 is not registered")
	assert(train.runAroundOn == "T4" and not train.cannotGoOn, "not to be run around")
	for _, text in ipairs(notifications) do
		assert(not text:find("has to change direction here", 1, true), text)
	end
	train:dispatch()
	-- The station is not in its timetable: the locomotive is uncoupled by a command, and the client is told why it has not started.
	assert(#calls == 1 and calls[1] == "T4 true false", table.concat(calls, "; "))
	assert(train.status.reason == TrainWaitReason.RUN_AROUND and not _Obj:assertGetTrack("TW1").reserved and not _Obj:assertGetTrack("TW2").reserved, "the train must wait for the run-around")
	_Ticks = 29
	train:dispatch()
	assert(#calls == 1, "tried again too early")
	_Ticks = 30
	started = true
	train:dispatch()
	assert(#calls == 2 and calls[2] == "T4 true true", table.concat(calls, "; "))
	_Ticks = 60
	train:dispatch()
	assert(#calls == 2, "started again")
end)

T.test("a train whose front sticks out of its track past the semaphore, with none in front of it, is told so", function()
	setup(nil)
	-- The train stands on track 1 heading east, with its front past S_E1, on the switch W2.
	for _, trackID in ipairs({"T1", "TW2"}) do
		local track = _Obj:assertGetTrack(trackID)
		track.vehicles[{timetable = "R1"}] = 1
		track.occupied = true
	end
	_Obj.trainTracker.heads.R1 = {track = "TW2", from = "T1"}
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	local train = assert(st.dispatcher.trains.R1, "the train is not registered")
	local text = notifications[#notifications]
	assert(text and text:find("its front stands on TW2, past a semaphore", 1, true), tostring(text))
	-- With its front in front of S_E1, it is not: its way out is not found for another reason.
	setup(nil)
	local t1 = _Obj:assertGetTrack("T1")
	t1.vehicles[{timetable = "R1"}] = 1
	t1.occupied = true
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	assert(st.dispatcher.trains.R1, "the train is not registered")
	text = notifications[#notifications]
	assert(text and not text:find("past a semaphore", 1, true) and text:find("cannot go on", 1, true), tostring(text))
end)

T.test("a train standing on a side track goes on once the schematic is fixed and loaded again", function()
	setup(nil)
	local train = register()
	train:dispatch()
	-- The train has come to the side track.
	local t4 = _Obj:assertGetTrack("T4")
	t4.vehicles[{timetable = "R1"}] = 1
	t4.occupied = true
	_Obj.trainTracker.heads.R1 = {track = "T4", from = "TW1"}
	for _, trackID in ipairs({"SA", "TW1", "T4"}) do
		_Obj:assertGetTrack(trackID).reserved = false
	end
	-- The exit is fixed in the editor and the station loaded again: its dispatcher forgets the plans made for the old schematic.
	local st = _Obj:assertGetSchematic("ST")
	st:reload(stationData("TX"))
	assert(next(st.dispatcher.trains) == nil, "the plans are forgotten")
	st.dispatcher:tick()
	local again = assert(st.dispatcher.trains.R1, "the train standing on the side track is registered again")
	-- The plan starts from the front of the train on track 4.
	assert(stepNames(again) == "T4,E", stepNames(again))
	assert(_Obj:assertGetTrack("TX").reserved, "the route out is set")
end)

T.test("a train whose way out of the station is taken comes in up to the exit semaphore, and goes on once it is free", function()
	setup("TX")
	local train = register()
	-- The train in front is behind the exit semaphore.
	_Obj:assertGetTrack("TX").occupied = true
	train:dispatch()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1", "resume from " .. tostring(train.steps[1].resumeSemaphore))
	assert(_Obj:assertGetTrack("T1").reserved and not _Obj:assertGetTrack("TW2").reserved, "the route into the station is set, the one out is not")
	_Obj:assertGetTrack("TX").occupied = false
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TW2").reserved, "the rest of the route is set")
end)

T.test("a train whose way into the station is taken is not let in", function()
	setup("TX")
	local train = register()
	_Obj:assertGetTrack("TW1").occupied = true
	_Obj:assertGetTrack("TX").occupied = true
	notifications = {}
	train:dispatch()
	assert(train.step == 1 and not train.steps[1].resumeSemaphore and not _Obj:assertGetTrack("SA").reserved, "a route is set")
	assert(#notifications == 0, "the client is told about a route which is not even tried: " .. tostring(notifications[1]))
end)

---Lets every semaphore show every signal again, see `substituteOnly()`.
local function allEvents()
	_API.eventExists = function() return true end
end

---Makes the exit semaphore S_E1 able to show only stop and the substitute signal, as if the scenery had no other events for it.
local function substituteOnly()
	_API.eventExists = function(_, name)
		if name:find("^s_e1_") then
			return name == "s_e1_s1" or name == "s_e1_sz1"
		end
		return true
	end
end

---Runs the given command of the client, its notifications noted as the ones of `_Com`.
local function runCommand(command)
	local com = require("lua.Communication.Communication")()
	com.notify = function(_, text) table.insert(notifications, tostring(text)) end
	com:doCommand(command)
end

---Returns the key of the holder of the given track, or `"-"` if it is not held, and whether it is held for the way past a substitute signal.
local function holdOf(trackID)
	local hold = _Obj:getTrackHold(trackID)
	return hold and TrackHold.getKey(hold.holder, hold.id) or "-", hold ~= nil and hold.reason == TrackHoldReason.SUBSTITUTE
end

---A vehicle of the given train, R1 if not given, enters the given track, which becomes occupied, and the track is returned.
local function enter(trackID, timetableID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[{timetable = timetableID or "R1"}] = 1
	track:busy()
	return track
end

---Sets the train R1 going over S_E1, which can show only the substitute signal, with its front in front of it, and returns the train.
local function inFrontOfSubstitute()
	setup("TX")
	substituteOnly()
	local train = register()
	train:dispatch()
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	train:dispatch()
	return train
end

T.test("a route over a semaphore which can show only the substitute signal is set up to it, and the way past it is held when the train is in front of it", function()
	setup("TX")
	substituteOnly()
	local train = register()
	train:dispatch()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1", "resume from " .. tostring(train.steps[1].resumeSemaphore))
	assert(_Obj:assertGetTrack("T1").reserved and not _Obj:assertGetTrack("TW2").reserved and holdOf("TW2") == "-", "the substitute signal is lit before the train is in front of it")
	-- The front of the train is on track 1, in front of S_E1.
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	train:dispatch()
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	assert(train.step == 2 and semaphore.image == "sz1" and semaphore.speed == Speed.SZ and semaphore.w26 == nil, tostring(semaphore.image))
	-- No route is set past the substitute signal: its tracks are held for the train instead.
	for _, trackID in ipairs({"TW2", "TX"}) do
		local key, substitute = holdOf(trackID)
		assert(not _Obj:assertGetTrack(trackID).reserved and key == "0:R1" and substitute and _Obj:isOnRoute(_Obj:assertGetTrack(trackID)), trackID .. " " .. key)
	end
	assert(_Obj.substituteWays:getSwitchLock("W2") == "S_E1" and not _Obj.substituteWays:getSwitchLock("W1"), "the switch of the way is not locked")
	allEvents()
end)

T.test("nothing else is set over the way past a substitute signal, and its switch is not thrown, not even by hand", function()
	inFrontOfSubstitute()
	local st = _Obj:assertGetSchematic("ST")
	local route = assert(st:pathfindTiles(assert(st.index:getSemaphore("S_E4")), assert(st:getPathTarget("TX", PathMode.TRAIN)), PathMode.TRAIN, true))
	local texts = {}
	for _, problem in ipairs(route:getProblems()) do
		table.insert(texts, tostring(problem.text))
	end
	local text = table.concat(texts, "; ")
	assert(text:find("TW2", 1, true) and text:find("W2", 1, true) and #texts >= 3, text)
	local switch = _Obj:assertGetSwitch("W2")
	local state = switch.state
	runCommand("j W2 " .. (state and "-" or "+"))
	assert(switch.state == state and notifications[#notifications]:find("W2", 1, true), notifications[#notifications])
	allEvents()
end)

T.test("a substitute signal which goes out before the way past it is entered is lit again without going back in the plan, and not after", function()
	local train = inFrontOfSubstitute()
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	local events = {}
	rawset(_API, "eventDispatch", function(_, name) table.insert(events, name) end)
	-- The signal goes out: a light semaphore keeps its image, as the simulator shows stop by itself. It is lit again after a while.
	_Obj:onSubstituteSignalGone("S_E1")
	assert(notifications[#notifications]:find("lit again", 1, true), notifications[#notifications])
	assert(train.step == 2 and holdOf("TW2") == "0:R1", "the way is not held")
	_CurrentTime = Time.hms(10, 0, 9)
	_Obj.substituteWays:update()
	assert(not table.concat(events, ","):find("s_e1_sz1", 1, true), "lit again at once")
	_CurrentTime = Time.hms(10, 0, 40)
	_Obj.substituteWays:update()
	assert(table.concat(events, ","):find("s_e1_sz1", 1, true), table.concat(events, ","))
	-- A shape semaphore shows its stop signal: it is lit again with the same signal.
	events = {}
	semaphore:stop()
	assert(semaphore:isStop())
	_Obj:onSubstituteSignalGone("S_E1")
	_CurrentTime = Time.hms(10, 1, 20)
	_Obj.substituteWays:update()
	assert(semaphore.image == "sz1" and semaphore.speed == Speed.SZ and not semaphore:isStop(), tostring(semaphore.image))
	assert(train.step == 2, "the plan has changed")
	-- The train has passed it: it is not lit again, and the route is forgotten.
	enter("TW2")
	local count = #notifications
	_Obj:onSubstituteSignalGone("S_E1")
	assert(#notifications == count and not _Obj.substituteWays:get("S_E1").relightAt, "lit again after the train has passed it")
	assert(_Obj.setRoutes:getTrain("S_E1") == nil, "the route is not forgotten")
	rawset(_API, "eventDispatch", nil)
	allEvents()
end)

T.test("the way past a substitute signal is released track by track behind the train, and its last track once the train is on it", function()
	inFrontOfSubstitute()
	-- The way leads out of the station onto the line track M1.
	assert(holdOf("M1") == "0:R1" and _Obj:isOnRoute(_Obj:assertGetTrack("M1")), "the line track is not held")
	local tw2, tx = enter("TW2"), enter("TX")
	assert(holdOf("TW2") == "0:R1" and holdOf("TX") == "0:R1" and holdOf("M1") == "0:R1")
	enter("M1")
	assert(holdOf("M1") == "-", "the last track is held while the train is on it")
	tw2:free()
	assert(holdOf("TW2") == "-" and holdOf("TX") == "0:R1" and not _Obj.substituteWays:getSwitchLock("W2"), "the switch is locked behind the train")
	tx:free()
	assert(holdOf("TX") == "-" and not _Obj.substituteWays:get("S_E1"), "the way is still held")
	allEvents()
end)

T.test("a track of the way past a substitute signal which the simulator does not see is released once the train has passed it", function()
	inFrontOfSubstitute()
	-- The front of the train on a track which is not on the way, while the way has not been gone over: nothing is released.
	_Obj.trainTracker.heads.R1 = {track = "T4", from = "TW1"}
	_Obj:assertGetTrack("T4"):busy()
	_Obj:assertGetTrack("T4"):free()
	assert(holdOf("TW2") == "0:R1" and holdOf("TX") == "0:R1" and holdOf("M1") == "0:R1", "released before the train has gone over the way")
	-- TW2 is not seen: it is released once the train is on TX, as it is not occupied.
	enter("TX")
	assert(holdOf("TW2") == "-" and holdOf("TX") == "0:R1" and holdOf("M1") == "0:R1", holdOf("TW2"))
	-- Neither is the line track M1: it is released once the front of the train is on a track after the way.
	_Obj.trainTracker.heads.R1 = {track = "F1", from = "F0"}
	_Obj:assertGetTrack("F1"):busy()
	assert(holdOf("M1") == "-" and holdOf("TX") == "0:R1", "the line track is still held")
	allEvents()
end)

T.test("another move running onto the way past a substitute signal does not enter it: the way stays held, and its signal is lit again", function()
	inFrontOfSubstitute()
	local events = {}
	rawset(_API, "eventDispatch", function(_, name) table.insert(events, name) end)
	-- A shunting move runs onto TX and back.
	local tx = enter("TX", "SM42")
	assert(holdOf("TW2") == "0:R1" and holdOf("TX") == "0:R1" and holdOf("M1") == "0:R1" and not _Obj.substituteWays.isEntered(assert(_Obj.substituteWays:get("S_E1"))), "entered by another move")
	tx:free()
	assert(holdOf("TX") == "0:R1", "released behind another move")
	_Obj:onSubstituteSignalGone("S_E1")
	_CurrentTime = Time.hms(10, 1, 0)
	_Obj.substituteWays:update()
	assert(table.concat(events, ","):find("s_e1_sz1", 1, true), "not lit again: " .. table.concat(events, ","))
	-- A track another move stands on while the train goes over it is released once it is left.
	tx = enter("TX", "SM42")
	enter("TW2")
	enter("M1")
	assert(holdOf("TX") == "0:R1", "released under another move")
	tx:free()
	assert(holdOf("TX") == "-", "still held behind the train")
	rawset(_API, "eventDispatch", nil)
	allEvents()
end)

T.test("the substitute signal lit by hand for the train in front of the semaphore goes over an occupied track, and the train takes it as its route", function()
	setup("TX")
	allEvents()
	local train = register()
	enter("TX", "X")
	train:dispatch()
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	train:dispatch()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1", "the route has been set over the occupied track")
	runCommand("sz ST 9 1 11 1")
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	assert(semaphore.image == "sz1" and semaphore.speed == Speed.SZ and semaphore.w26 == nil, tostring(semaphore.image))
	assert(holdOf("TW2") == "0:R1" and holdOf("TX") == "0:R1" and not _Obj:assertGetTrack("TW2").reserved, holdOf("TX"))
	assert(train.step == 2 and _Obj.setRoutes:getTrain("S_E1") == train, "the train does not take it as its route")
	assert(notifications[#notifications]:find("R1", 1, true), notifications[#notifications])
	-- It goes out before the train has passed it: it is lit again for the train.
	_Obj:onSubstituteSignalGone("S_E1")
	assert(_Obj.substituteWays:get("S_E1").relightAt, "not to be lit again")
end)

T.test("the substitute signal lit by hand to where the train in front of the semaphore does not go, or with no train, is held for the dispatcher", function()
	setup("TX")
	allEvents()
	local train = register()
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	-- Only up to the switch, not to the exit of the train.
	runCommand("sz ST 9 1 10 1")
	assert(holdOf("TW2") == "3:dyspozytor" and train.step == 1, holdOf("TW2"))
	setup("TX")
	allEvents()
	runCommand("sz ST 9 1 11 1")
	assert(holdOf("TW2") == "3:dyspozytor" and holdOf("TX") == "3:dyspozytor" and _Obj:assertGetSemaphore("S_E1").image == "sz1", holdOf("TX"))
end)

T.test("the substitute signal lit by hand keeps off a reserved track, a switch which cannot be thrown, and a semaphore which cannot show it", function()
	setup("TX")
	allEvents()
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	-- A reserved track.
	_Obj:assertGetTrack("TX"):reserve(_Obj:assertGetSemaphore("S_E4"))
	runCommand("sz ST 9 1 11 1")
	assert(semaphore:isStop() and holdOf("TW2") == "-" and notifications[#notifications]:find("TX", 1, true), notifications[#notifications])
	_Obj:assertGetTrack("TX"):unreserve()
	-- The switch W2 under an occupied track, lying the other way: it cannot be thrown, so there is no way.
	local st = _Obj:assertGetSchematic("ST")
	local needed = assert(st:pathfindSubstitute(st:assertGetTile(9, 1), st:assertGetTile(11, 1), "3:dyspozytor")).itineraries[1].switches.W2
	local switch = _Obj:assertGetSwitch("W2")
	switch.state = not needed
	enter("TW2", "X")
	runCommand("sz ST 9 1 11 1")
	assert(semaphore:isStop() and holdOf("TX") == "-" and switch.state ~= needed, notifications[#notifications])
	-- Lying the right way, it is gone over.
	switch.state = needed
	runCommand("sz ST 9 1 11 1")
	assert(semaphore.image == "sz1" and holdOf("TW2") == "3:dyspozytor", tostring(semaphore.image))
	-- A semaphore which cannot show Sz.
	setup("TX")
	rawset(_API, "eventExists", function(_, name) return not name:find("^s_e1_sz") end)
	runCommand("sz ST 9 1 11 1")
	assert(_Obj:assertGetSemaphore("S_E1"):isStop() and notifications[#notifications]:find("S_E1", 1, true), notifications[#notifications])
	allEvents()
end)

T.test("a way past a substitute signal set by hand is held for the dispatcher, released when the signal goes out before it is entered, and by `su`", function()
	setup("TX")
	substituteOnly()
	local st = _Obj:assertGetSchematic("ST")
	local function setByHand()
		_Obj:assertGetSemaphore("S_E1"):stop()
		local route = assert(st:pathfindTiles(assert(st.index:getSemaphore("S_E1")), assert(st:getPathTarget("TX", PathMode.TRAIN)), PathMode.TRAIN))
		assert(st:setRoute(route, "TX"))
		assert(holdOf("TW2") == "3:dyspozytor" and holdOf("TX") == "3:dyspozytor", holdOf("TW2"))
	end
	setByHand()
	local count = #notifications
	_Obj:onSubstituteSignalGone("S_E1")
	assert(holdOf("TW2") == "-" and holdOf("TX") == "-" and #notifications == count, "lit again")
	setByHand()
	runCommand("su S_E1")
	assert(holdOf("TW2") == "-" and holdOf("TX") == "-" and _Obj:assertGetSemaphore("S_E1"):isStop())
	allEvents()
end)

T.finish()
