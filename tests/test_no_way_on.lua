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
		["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true},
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

T.test("a route over a semaphore which can show only the substitute signal is set up to it, and the rest when the train is in front of it", function()
	setup("TX")
	substituteOnly()
	local train = register()
	train:dispatch()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1", "resume from " .. tostring(train.steps[1].resumeSemaphore))
	assert(_Obj:assertGetTrack("T1").reserved and not _Obj:assertGetTrack("TW2").reserved, "the substitute signal is lit before the train is in front of it")
	-- The front of the train is on track 1, in front of S_E1.
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TW2").reserved, "the rest of the route is not set")
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	assert(semaphore.image == "sz1", tostring(semaphore.image))
	allEvents()
end)

T.test("a substitute signal which goes out before the train has passed it is lit again, and not after", function()
	setup("TX")
	substituteOnly()
	local train = register()
	train:dispatch()
	_Obj.trainTracker.heads.R1 = {track = "T1", from = "TW1"}
	train:dispatch()
	assert(train.step == 2)
	-- The signal goes out: the simulator frees the route from it, and shows stop.
	local semaphore = _Obj:assertGetSemaphore("S_E1")
	semaphore:unreserveAllTracks()
	semaphore:stop()
	_Obj:onSubstituteSignalGone("S_E1", {"TW2", "TX"})
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1" and not _Obj:assertGetTrack("TW2").reserved)
	assert(notifications[#notifications]:find("lit again", 1, true), notifications[#notifications])
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TW2").reserved, "it is not lit again")
	-- The train has passed it: nothing is set again.
	local tw2 = _Obj:assertGetTrack("TW2")
	tw2.vehicles[{timetable = "R1"}] = 1
	tw2.occupied = true
	semaphore:unreserveAllTracks()
	semaphore:stop()
	_Obj:onSubstituteSignalGone("S_E1", {"TW2", "TX"})
	assert(train.step == 2, "lit again after the train has passed it")
	allEvents()
end)

T.test("a substitute signal which goes out while the route out of the step is set only partially is lit again", function()
	setup("TX")
	substituteOnly()
	local train = register()
	-- The route is set up to S_E1, which can show only the substitute signal: the rest is set from there.
	train:dispatch()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_E1" and _Obj:assertGetTrack("T1").reserved)
	-- The signal of S_W goes out before the train has passed it, as if it had shown the substitute signal too.
	local semaphore = _Obj:assertGetSemaphore("S_W")
	semaphore:unreserveAllTracks()
	semaphore:stop()
	_Obj:onSubstituteSignalGone("S_W", {"TW1", "T1"})
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_W" and train.steps[1].relight == "S_W", tostring(train.steps[1].resumeSemaphore))
	train:dispatch()
	assert(_Obj:assertGetTrack("T1").reserved and train.steps[1].resumeSemaphore == "S_E1", "the route from S_W is not set again")
	allEvents()
end)

T.test("a substitute signal which goes out after routes out of later steps have been set is lit again, without going back in the plan", function()
	setup("TX")
	local train = register()
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TX").reserved, "the route through the station is set")
	-- As if the train stopped on track 1 without a wait, and the route out of it had been set already, from S_E1.
	local st = _Obj:assertGetSchematic("ST")
	table.insert(train.steps, 2, {tile = assert(st.index:getTrack("T1")).trainTarget})
	train.step = 3
	_Obj.setRoutes:note("S_E1", "IC1", st, 2)
	-- The signal of S_W goes out before the train has passed it.
	local semaphore = _Obj:assertGetSemaphore("S_W")
	semaphore:unreserveAllTracks()
	semaphore:stop()
	assert(not _Obj:assertGetTrack("T1").reserved and _Obj:assertGetTrack("TX").reserved)
	_Obj:onSubstituteSignalGone("S_W", {"TW1", "T1"})
	assert(train.step == 3 and train.pendingRelights.S_W == 1, "goes back in the plan")
	assert(notifications[#notifications]:find("lit again", 1, true), notifications[#notifications])
	train:dispatch()
	assert(_Obj:assertGetTrack("T1").reserved and not semaphore:isStop() and next(train.pendingRelights) == nil, "S_W is not lit again")
	assert(train.step == 3, "the plan has changed")
end)

T.finish()
