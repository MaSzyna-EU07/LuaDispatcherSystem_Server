-- A route cut or taken by another train: when a train enters a track of a route set for another one, which has not passed its semaphore yet,
-- e.g. a train rolling back onto the track the other one was to stop on, or passes its semaphore along it, the route is set again once its way is free.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

local notifications = {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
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


---Loads the schematics, creates the train IC1 going to Fin and stopping on track 1 of the station, or, if so given, going through
---the station without a stop there, registers it there, approaching through the exit W, and returns it.
local function setup(through)
	_CurrentTime = Time.hm(10, 0)
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, station, lineEast}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	notifications = {}
	local stations = {{name = "Origin", speed = 160}, {name = "Station", track = "1", travelTime = 5, stopTime = 1}, {name = "Fin", travelTime = 10}}
	if through then
		table.remove(stations, 2)
	end
	_Obj:addTimetable("IC1", {category = "IC", stations = stations}, "10:00")
	_Obj.trainTracker.heads.IC1 = {track = "L3", from = "L2"}
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("IC1"))
	return st.dispatcher.trains.IC1
end

T.test("a route cut by another train before the train has passed its semaphore is set again once the track is free", function()
	local train = setup()
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TW1").reserved and _Obj:assertGetTrack("T1").reserved, "the route into track 1 is set")
	-- X1 rolls back onto track 1.
	local track1 = _Obj:assertGetTrack("T1")
	track1.vehicles[{timetable = "X1"}] = 1
	track1:busy()
	assert(_Obj:assertGetSemaphore("S_W"):isStop(), "the semaphore shows its stop signal")
	assert(not _Obj:assertGetTrack("TW1").reserved, "the rest of the route is unreserved")
	assert(train.step == 1, "back in the plan")
	assert(notifications[#notifications]:find("has been cut, as another train has entered T1", 1, true), tostring(notifications[#notifications]))
	-- X1 has gone.
	track1.vehicles = {}
	track1:free()
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T1").reserved, "set again")
end)

T.test("a route taken by another train passing its semaphore is set again for the train it was set for, once its way is free", function()
	local train = setup()
	train:dispatch()
	assert(train.step == 2)
	-- X1, turned around in front of IC1, passes S_W along the route of IC1.
	local tw1 = _Obj:assertGetTrack("TW1")
	tw1.vehicles[{timetable = "X1"}] = 1
	tw1:busy()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_W", "back in the plan")
	assert(_Obj:assertGetTrack("T1").reserved, "the rest of the route stays for X1")
	assert(notifications[#notifications] == "Train X1 has taken the route from S_W set for train IC1: it is set again for IC1 once its way is free", tostring(notifications[#notifications]))
	-- X1 has gone through the station.
	tw1.vehicles = {}
	for i, trackID in ipairs({"TW1", "T1W", "T1"}) do
		_Obj:assertGetTrack(trackID):free()
	end
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("T1").reserved, "set again")
end)

T.test("a train in front taking a route through the station semaphore by semaphore makes it set again from the first one", function()
	local train = setup(true)
	train:dispatch()
	assert(train.step == 2 and _Obj:assertGetTrack("TX").reserved, "the route through the station, from S_W and S_E1, is set")
	-- X1 passes S_W, and then S_E1, along the route of IC1.
	local tw1, tw2 = _Obj:assertGetTrack("TW1"), _Obj:assertGetTrack("TW2")
	tw1.vehicles[{timetable = "X1"}] = 1
	tw1:busy()
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "S_W")
	tw2.vehicles[{timetable = "X1"}] = 1
	tw2:busy()
	assert(train.steps[1].resumeSemaphore == "S_W", "it goes on from S_W, not from S_E1: " .. tostring(train.steps[1].resumeSemaphore))
	-- X1 has gone through the station and the line behind it.
	for i, trackID in ipairs({"TW1", "T1W", "T1", "T2", "TW2", "TX", "M1"}) do
		local track = _Obj:assertGetTrack(trackID)
		track.vehicles = {}
		track:free()
	end
	train:dispatch()
	assert(train.step == 2 and tw1.reserved and tw2.reserved, "set again from S_W through S_E1")
end)

T.test("a route is not set again when the train itself goes along it", function()
	local train = setup()
	train:dispatch()
	-- IC1 passes S_W: its first track, then track 1.
	_Obj:assertGetTrack("TW1").vehicles[{timetable = "IC1"}] = 1
	_Obj:assertGetTrack("TW1"):busy()
	_Obj:assertGetTrack("T1"):busy()
	assert(train.step == 2, "not cut")
	for i, text in ipairs(notifications) do
		assert(not text:find("has been cut", 1, true), text)
	end
end)

T.test("a route the train has passed is forgotten, so that a substitute signal going out there later does not take the train back", function()
	local train = setup()
	train:dispatch()
	assert(_Obj.setRoutes:getStep("S_W", "IC1", _Obj:assertGetSchematic("ST")) == 1, "set for IC1")
	-- IC1 passes S_W.
	local tw1 = _Obj:assertGetTrack("TW1")
	tw1.vehicles[{timetable = "IC1"}] = 1
	tw1:busy()
	assert(_Obj.setRoutes:getStep("S_W", "IC1", _Obj:assertGetSchematic("ST")) == nil, "passed, and forgotten")
	-- IC1 has gone on, and the substitute signal of S_W goes out, e.g. after a route by hand.
	tw1.vehicles = {}
	tw1:free()
	_Obj:onSubstituteSignalGone("S_W")
	assert(train.step == 2 and not train.steps[1].resumeSemaphore, "not taken back")
end)

T.test("the routes of a train are forgotten when its dispatcher no longer leads it", function()
	local train = setup()
	train:dispatch()
	local st = _Obj:assertGetSchematic("ST")
	assert(#_Obj.setRoutes:getSemaphoresOf("IC1", st) == 1)
	st.dispatcher:removeTrain("IC1")
	assert(#_Obj.setRoutes:getSemaphoresOf("IC1", st) == 0)
end)

T.test("a route of an electric train is set again only under the overhead line", function()
	local before = station.tiles["7,2"].electrified
	station.tiles["7,2"].electrified = false
	local train = setup()
	station.tiles["7,2"].electrified = before
	local electric = true
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.isElectric = function() return electric end
	-- The route into track 1, which has no overhead line, is to be set again.
	train.steps[2] = {tile = _Obj:assertGetSchematic("ST"):assertGetTile(7, 2)}
	train.pendingRoutes = {S_W = 1}
	---@diagnostic disable-next-line: invisible
	train:setPendingRoutes()
	assert(train.pendingRoutes.S_W == 1 and not _Obj:assertGetTrack("T1").reserved, "an electric train is not led onto track 1")
	electric = false
	---@diagnostic disable-next-line: invisible
	train:setPendingRoutes()
	assert(train.pendingRoutes.S_W == nil and _Obj:assertGetTrack("T1").reserved, "another train is")
end)

T.finish()
