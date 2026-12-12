-- Wagons, which do not tell their train (only a vehicle with a driver does, see `API:trainGetName()`):
-- a train is found by them on the tracks of its stop, of a station it is to take, and of the schematic it leaves.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly (DispatcherTrain:isTrackTaken()).
---@diagnostic disable: invisible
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
---Puts a vehicle on a track: of the given train if it has a driver, or a wagon if no train is given.
local function occupy(trackID, timetableID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[{timetable = timetableID}] = 1
	track.occupied = true
end
local function free(trackID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles = {}
	track.occupied = false
end
---Registers IC1 at the station, approaching through its exit W, and returns it.
local function register()
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("IC1"))
	return st.dispatcher.trains.IC1
end

T.test("a train whose locomotive has stopped past its station track, with only wagons on it, has arrived", function()
	setup(true)
	local train = register()
	train.step = 2
	assert(train.steps[2].tile.trackID == "T1")
	occupy("T1", nil)
	occupy("TW2", "IC1")
	place("IC1", "TW2", "T1")
	_CurrentTime = Time.hm(10, 6)
	local ready, reason = train:isStepReady()
	assert(ready, tostring(reason))
end)

T.test("a train has arrived on its station track although an axle of another train is still counted there", function()
	setup(true)
	local train = register()
	train.step = 2
	occupy("T1", "IC1")
	occupy("T1", "A0") -- a name before IC1 in the alphabetical order
	place("IC1", "T1", "TW1")
	place("A0", "M1", "TX")
	_CurrentTime = Time.hm(10, 6)
	local ready, reason = train:isStepReady()
	assert(ready, tostring(reason))
end)

T.test("a track with only the wagons of the train is not taken for it, a track with unknown wagons is", function()
	setup(true)
	local train = register()
	local st = _Obj:assertGetSchematic("ST")
	occupy("T1", nil)
	occupy("TW2", "IC1")
	place("IC1", "TW2", "T1")
	assert(not train:isTrackTaken(st:assertGetTile(7, 2)), "the wagons of IC1 on track 1")
	occupy("T2", nil)
	assert(train:isTrackTaken(st:assertGetTile(7, 1)), "wagons of no known train on track 2")
end)

T.test("a train is on the schematic until its last wagon has left it", function()
	setup()
	local train = register()
	-- The locomotive is on the next line, the last wagon still on the exit track of the station.
	occupy("TX", nil)
	occupy("M1", "IC1")
	place("IC1", "M1", "TX")
	assert(train:isOnSchematic(), "a wagon is still there")
	free("TX")
	assert(not train:isOnSchematic(), "all wagons have left")
end)

T.finish()
