-- Worse ways: a train takes another station track or a slower route only when it is near and the best way will not be cleared soon.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

_API = setmetatable({
	eventExists = function() return true end,
	-- Like the simulator, only a vehicle with a driver has the name of its train.
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
_Com = setmetatable({}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local TrainWays = require("lua.core.TrainWays")

-- The trains go east: line LW, station ST, line LE.
-- LW:  [W]  L1  L1  L_1>  L2  L_2>  L3  [E]
-- ST:   y=1:                      /T2   T2   T2  S_E2> \
--       y=2: [W]  SA  S_W>  W1  TW1  W3   T1   T1   T1  S_E1>  W2  TX  [E]       T1 = track 1 (main), T2 = track 2 (40 km/h)
--       y=3:                               \ TS   TS|                             TS = a siding off track 1, behind the switch W3 (track T1W)
-- LE:  [W]  M1  [E]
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
local station = {name = "Station", shortcut = "ST", w = 13, h = 3, tiles = {
	["1,2"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
	["2,2"] = {id = "track-", trackID = "SA"},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
	["5,2"] = {id = "track-", trackID = "TW1"},
	["6,2"] = {id = "switchR7", trackID = "T1W", switchID = "W3", maxSpeedMinus = 40},
	["7,2"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
	["8,2"] = {id = "track-", trackID = "T1"},
	["9,2"] = {id = "track-", trackID = "T1"},
	["10,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true},
	["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2", maxSpeedMinus = 40},
	["12,2"] = {id = "track-", trackID = "TX", trainTarget = true},
	["13,2"] = {id = "arrow3", trackID = "TX", warpID = "E", warp = "LE", warpTargetID = "W"},
	["5,1"] = {id = "curve6", trackID = "TW1"},
	["6,1"] = {id = "track-", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
	["8,1"] = {id = "track-", trackID = "T2"},
	["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E2", semaphoreAllowTrain = true},
	["10,1"] = {id = "curve7", trackID = "TW2"},
	["7,3"] = {id = "curve3", trackID = "TS"},
	["8,3"] = {id = "buffer7", trackID = "TS"},
}}
local lineEast = {name = "Line East", shortcut = "LE", w = 3, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "M1", warpID = "W", warp = "ST", warpTargetID = "E"},
	["2,1"] = {id = "track-", trackID = "M1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
	["3,1"] = {id = "arrow3", trackID = "M1", warpID = "E"},
}}

---Loads the schematics and creates the train IC1 going to Fin, through the station or stopping on its track 1.
local function setup(stops)
	_CurrentTime = Time.hm(10, 0)
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, station, lineEast}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	local stations = {{name = "Origin", speed = 160}}
	if stops then
		table.insert(stations, {name = "Station", track = "1", travelTime = 5, stopTime = 1})
	end
	table.insert(stations, {name = "Fin", travelTime = 10})
	_Obj:addTimetable("IC1", {category = "IC", stations = stations}, "10:00")
end
---Puts the front of a train on a track, having come from another one.
local function place(timetableID, track, from)
	_Obj.trainTracker.heads[timetableID] = {track = track, from = from}
end
---Puts a vehicle of another train on a track, or a vehicle without a driver if no train is given.
local function occupy(trackID, timetableID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[{timetable = timetableID}] = 1
	track.occupied = true
end
---Registers IC1 at the station, approaching through its exit W, dispatches it and returns it.
local function dispatch()
	local st = _Obj:assertGetSchematic("ST")
	if not st.dispatcher.trains.IC1 then
		st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("IC1"))
	end
	local train = st.dispatcher.trains.IC1
	train:dispatch()
	return train
end

T.test("the distance to the entrance semaphore is counted without it", function()
	setup()
	local st = _Obj:assertGetSchematic("ST")
	for _, case in ipairs({{"L1", 2}, {"L2", 1}, {"L3", 0}}) do
		place("IC1", case[1], nil)
		local distance = TrainWays.getDistanceToEntrance(_Obj:assertGetTimetable("IC1"), st, "W")
		assert(distance == case[2], case[1] .. ": " .. tostring(distance))
	end
end)

T.test("a passing train waits for the best route while a train passes through it, but not longer than the limit", function()
	setup()
	place("IC1", "L3", "L2")
	-- A train on track 1 with its front already on the next line.
	occupy("T1", "X1")
	place("X1", "M1", "TX")
	local train = dispatch()
	assert(train.step == 1 and not _Obj:assertGetTrack("T2").reserved, "waits for track 1")
	_CurrentTime = Time.hm(10, 1) + 1
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T2").reserved, "goes through track 2 after the limit")
end)

T.test("a passing train takes a slower route at once if a train stands on the best one", function()
	setup()
	place("IC1", "L3", "L2")
	occupy("T1", "X1")
	place("X1", "T1", "TW1")
	local train = dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T2").reserved)
end)

T.test("a passing train waits while only the rear of another train is on the best route", function()
	setup()
	place("IC1", "L3", "L2")
	-- X1 leaves track 1 to the east: its wagons are still on track 1 and the switch, and its locomotive is behind the switch.
	occupy("T1", nil)
	occupy("TW2", nil)
	occupy("TX", "X1")
	place("X1", "TX", "TW2")
	local train = dispatch()
	assert(train.step == 1 and not _Obj:assertGetTrack("T2").reserved, "waits for track 1")
end)

T.test("a passing train takes a slower route at once if wagons without a train stand on the best one", function()
	setup()
	place("IC1", "L3", "L2")
	occupy("T1", nil)
	local train = dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T2").reserved)
end)

T.test("a train far away waits for its station track, and takes another one when it is near", function()
	setup(true)
	occupy("T1", "X1")
	place("X1", "T1", "TW1")
	local train = dispatch()
	assert(train.step == 1 and train.steps[2].tile.stationTrack == "1", "the train is nowhere to be found")
	place("IC1", "L1", nil)
	train:dispatch()
	assert(train.step == 1 and train.steps[2].tile.stationTrack == "1", "3 semaphores away")
	place("IC1", "L2", "L1")
	train:dispatch()
	assert(train.step == 2 and train.steps[2].tile.stationTrack == "2", "2 semaphores away")
end)

T.finish()
