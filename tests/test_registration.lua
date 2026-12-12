-- Registering an approaching train: only a train whose way leads into the schematic through the exit it has been seen at.
-- A train which has not moved yet may go either way, so the scan of an exit takes it for an approaching one.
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
---Puts a vehicle of the given train on a track, without its direction being known.
local function occupy(trackID, timetableID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[{timetable = timetableID}] = 1
	track.occupied = true
end

T.test("a train whose way does not lead into the schematic through an exit is not registered there", function()
	setup()
	-- IC1 goes to Fin on the line east of the station: seen at the exit E, it is going away from the station.
	occupy("M1", "IC1")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	assert(st.dispatcher.trains.IC1 == nil)
end)

T.test("a train whose way leads into the schematic through an exit is registered there", function()
	setup()
	occupy("L2", "IC1")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	assert(st.dispatcher.trains.IC1 and st.dispatcher.trains.IC1.approachExit == "W")
end)

T.test("a train which ends its run on the schematic is registered there", function()
	setup()
	_Obj:addTimetable("IC2", {category = "IC", stations = {{name = "Origin", speed = 160}, {name = "Station", track = "1", travelTime = 5}}}, "10:00")
	occupy("M1", "IC2")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	assert(st.dispatcher.trains.IC2 and st.dispatcher.trains.IC2.approachExit == "E")
end)

T.test("a train on a track whose switch is set the other way is not taken for one coming through the exit", function()
	setup()
	local st, le = _Obj:assertGetSchematic("ST"), _Obj:assertGetSchematic("LE")
	-- The scan of the exit W of the line LE looks into the station: through W2 onto track 2, as the route of another train is set there,
	-- and to TW1 through its curve, onto W1 from its leg to track 2. X1 stands on TW1, whose switch W1 leads to track 1 or 2.
	local w1, w2 = st:assertGetTile(4, 2), st:assertGetTile(11, 2)
	for _, state in ipairs({true, false}) do
		_Obj:assertGetSwitch("W2").state = state
		if w2:hasTraversibleTrackInDirection(8) then
			break
		end
	end
	assert(w2:hasTraversibleTrackInDirection(8), "W2 leads to track 2")
	_Obj:assertGetTrack("TW2").reserved = true
	occupy("TW1", "X1")
	_Obj.trainTracker.heads.X1 = {track = "TW1", from = "SA"}
	-- W1 leads to track 1: X1 goes there, and not out through E.
	_Obj:assertGetSwitch("W1").state = not _Obj:assertGetSwitch("W1").state
	if w1:hasTraversibleTrackInDirection(2) then
		_Obj:assertGetSwitch("W1").state = not _Obj:assertGetSwitch("W1").state
	end
	assert(not w1:hasTraversibleTrackInDirection(2))
	local exitW = le.index:assertGetExit("W")
	assert(le.dispatcher:getApproachingTrainTimetableForExit(exitW) == nil, tostring(le.dispatcher:getApproachingTrainTimetableForExit(exitW)))
	-- W1 leads to track 2: X1 comes towards the exit.
	_Obj:assertGetSwitch("W1").state = not _Obj:assertGetSwitch("W1").state
	assert(le.dispatcher:getApproachingTrainTimetableForExit(exitW) == "X1")
end)

---Puts the front of a train on a track, having come from another one.
local function place(timetableID, track, from)
	_Obj.trainTracker.heads[timetableID] = {track = track, from = from}
end
local function free(trackID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles = {}
	track.occupied = false
end
---Registers IC1 coming from the west, and then hides it behind X1, which is closer to the station, so that the scan of the exit sees X1.
---Returns the dispatcher of the station.
local function hideBehindAnotherTrain()
	setup()
	occupy("L2", "IC1")
	place("IC1", "L2", "L1")
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:tick()
	assert(st.dispatcher.trains.IC1, "registered while seen")
	-- No route is held for it, so only being out of sight matters here: a train with a route set stays anyway.
	_Obj.setRoutes:forgetTrain(st, "IC1")
	st.dispatcher.trains.IC1.step = 1
	occupy("L3", "X1")
	place("X1", "L3", "L2")
	return st.dispatcher
end

T.test("a train hidden behind another one stays registered while its way leads in through the exit", function()
	local dispatcher = hideBehindAnotherTrain()
	_CurrentTime = Time.hm(10, 5)
	dispatcher:tick()
	assert(dispatcher.trains.IC1, "out of sight for 5 minutes, but still coming")
	assert(#dispatcher.trains.IC1:getSemaphoresStillSet() == 0, "it stays because it is coming, not because of a route set for it")
end)

T.test("a train out of sight is removed after a while if its vehicles are gone", function()
	local dispatcher = hideBehindAnotherTrain()
	free("L2")
	_CurrentTime = Time.hm(10, 5)
	dispatcher:tick()
	assert(dispatcher.trains.IC1 == nil)
end)

T.test("a train out of sight is removed after a while if its front is not known", function()
	local dispatcher = hideBehindAnotherTrain()
	_Obj.trainTracker.heads.IC1 = nil
	_CurrentTime = Time.hm(10, 5)
	dispatcher:tick()
	assert(dispatcher.trains.IC1 == nil)
end)

T.test("a train behind another one gets the route from the exit only once it is the first train there", function()
	setup()
	-- IC1 is registered while it is seen, but its route cannot be set yet, as both tracks of the station are taken.
	occupy("L2", "IC1")
	place("IC1", "L2", "L1")
	occupy("T1", nil)
	occupy("T2", nil)
	local dispatcher = _Obj:assertGetSchematic("ST").dispatcher
	dispatcher:tick()
	local train = assert(dispatcher.trains.IC1)
	assert(train.step == 1)
	-- X1 comes in front of it, and the station is free now. The route would be taken by X1.
	occupy("L3", "X1")
	place("X1", "L3", "L2")
	free("T1")
	free("T2")
	dispatcher:tick()
	assert(train.step == 1 and not _Obj:assertGetTrack("T1").reserved and not _Obj:assertGetTrack("T2").reserved, "X1 is in front of IC1")
	-- X1 has gone in, and IC1 is the first train at the exit.
	free("L3")
	dispatcher:tick()
	assert(train.step == 2, "IC1 is the first train now")
end)

T.finish()
