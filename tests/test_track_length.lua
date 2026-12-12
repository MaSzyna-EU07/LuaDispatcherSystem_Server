-- The lengths of the trains and the tracks: a train stops on a track of its station it fits on, the tracks given in the editor or told
-- by the simulator, and goes to wait for a faster train only on a track it fits on.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

-- The lengths of the isolated circuits the simulator tells, if it tells them (`simLengths` set).
local simLengths = nil
local notifications = {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	canReadTrackLength = function() return simLengths ~= nil end,
	isolatedGetLength = function(_, name) return assert(simLengths)[name] end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.MapIndex")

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


---Loads the schematics, with the usable lengths of tracks 1 and 2 given in the editor (`nil` for none), and creates the train IC1
---going to Fin, stopping on track 1 of the station if `stops` is set, of the given length in meters (`nil` if not known).
local function setup(length1, length2, trainLength, stops)
	_CurrentTime = Time.hm(10, 0)
	station.tiles["7,2"].trackLength = length1
	station.tiles["7,1"].trackLength = length2
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, station, lineEast}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate()
	-- Only what the plan of the train tells, not the reloaded schematics.
	notifications = {}
	local stations = {{name = "Origin", speed = 160}}
	if stops then
		table.insert(stations, {name = "Station", track = "1", travelTime = 5, stopTime = 1})
	end
	table.insert(stations, {name = "Fin", travelTime = 10})
	_Obj:addTimetable("IC1", {category = "IC", stations = stations}, "10:00")
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.getLength = function() return trainLength end
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("IC1"))
	return st.dispatcher.trains.IC1, st
end
---Returns the station track the train stops on by its plan.
local function stopTrack(train)
	for i, step in ipairs(train.steps) do
		if step.entry then
			return step.tile.stationTrack
		end
	end
end

T.test("the length of a track given in the editor is taken, and else the one the simulator tells", function()
	setup(350, nil, nil, false)
	assert(_MapIndex:getTrackLength("T1") == 350)
	assert(_MapIndex:getTrackLength("T2") == nil, "the simulator does not tell it")
	-- The simulator keeps the names of the isolated circuits in lowercase.
	simLengths = {t1 = 999, t2 = 420}
	setup(350, nil, nil, false)
	assert(_MapIndex:getTrackLength("T1") == 350, "the editor first")
	assert(_MapIndex:getTrackLength("T2") == 420)
	simLengths = nil
end)

T.test("the tracks of a schematic without an isolated circuit in the simulator are found, if it tells it", function()
	setup(350, nil, nil, false)
	assert(#_MapIndex:findTracksWithoutSimCircuit("ST") == 0, "the simulator does not tell it")
	simLengths = {sa = 100, tw1 = 50, t1w = 20, t1 = 999, tw2 = 50, tx = 80, ts = 60}
	setup(350, nil, nil, false)
	local missing = _MapIndex:findTracksWithoutSimCircuit("ST")
	assert(table.concat(missing, ",") == "T2", table.concat(missing, ","))
	assert(_MapIndex:hasSimCircuit("T1") == true and _MapIndex:hasSimCircuit("T2") == false)
	assert(_MapIndex:getTrackLength("T2") == nil)
	assert(#_MapIndex:findTracksWithoutSimCircuit("XX") == 0, "no such schematic")
	simLengths = nil
end)

T.test("a train stops on another track of its station if it does not fit on the one of its timetable, and the client is told", function()
	local train = setup(200, 500, 300, true)
	assert(stopTrack(train) == "2", tostring(stopTrack(train)))
	assert(notifications[1] == "Train IC1 (300 m) does not fit on track 1 of Station (200 m), and goes to track 2", tostring(notifications[1]))
end)

T.test("a train which fits on no track stops on the one of its timetable, and the client is told", function()
	local train = setup(200, 250, 300, true)
	assert(stopTrack(train) == "1", tostring(stopTrack(train)))
	assert(notifications[1] == "Train IC1 (300 m) fits on no track of Station, and stops on track 1 (200 m)", tostring(notifications[1]))
end)

T.test("a train fits with 10 m to spare, and one of an unknown length fits anywhere", function()
	local train = setup(310, 500, 300, true)
	assert(stopTrack(train) == "1" and #notifications == 0, tostring(notifications[1]))
	train = setup(309, 500, 300, true)
	assert(stopTrack(train) == "2")
	train = setup(200, 500, nil, true)
	assert(stopTrack(train) == "1" and #notifications == 0)
end)

T.test("a train waits for a faster one only on a side track it fits on", function()
	local train, st = setup(nil, 200, 300, false)
	local from, to = st.index:assertGetExit("W"), st.index:assertGetExit("E")
	---@diagnostic disable-next-line: invisible
	assert(train:getSideTrackTile(from, to) == nil, "track 2 is too short")
	train, st = setup(nil, 500, 300, false)
	---@diagnostic disable-next-line: invisible
	local tile = train:getSideTrackTile(st.index:assertGetExit("W"), st.index:assertGetExit("E"))
	assert(tile and tile.stationTrack == "2", tostring(tile and tile.stationTrack))
end)

T.finish()
