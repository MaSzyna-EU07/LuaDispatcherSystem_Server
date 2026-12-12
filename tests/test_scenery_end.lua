-- The ends of the scenery: a train whose final station is not on the map leaves through the end of the scenery behind which the next
-- station of its timetable lies, onto the track which ends with a portal, where it leaves the simulation.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

local logs = {}
_Log = {write = function(text, severity) table.insert(logs, {text = text, severity = severity}) end}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
-- The notifications are logged by the real `Communication:notify()`, which writes to the stub of the log above.
local Communication = require("lua.Communication.Communication")
_Com = setmetatable({notify = Communication.notify, sendText = function() end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local TrainWays = require("lua.core.TrainWays")
local Severity = require("lua.core.Utils.LogSeverity")

-- The trains go east: line LW, then station ST, which ends the scenery on the east, the tracks behind it ending with portals.
-- LW:  [W]  L1  L1  L_1>  L2  L_2>  L3  [E]
-- ST:   y=1:                      /T2   T2   T2  S_E2> \
--       y=2: [W]  SA  S_W>  W1  TW1  T1W  T1   T1   T1  S_E1>  W2  TX  [E]       E: the end of the scenery, towards Far and Farther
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

---Returns the data of the station, with the given parameters of the end of the scenery E.
---@param endData table? The parameters of E, added to its tile. `false` removes a parameter, as `nil` cannot be put in the table.
local function station(endData)
	local tiles = {
		["1,2"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
		["2,2"] = {id = "track-", trackID = "SA"},
		["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
		["5,2"] = {id = "track-", trackID = "TW1"},
		["6,2"] = {id = "track-", trackID = "T1W"},
		["7,2"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["8,2"] = {id = "track-", trackID = "T1"},
		["9,2"] = {id = "track-", trackID = "T1"},
		["10,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true},
		["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2", maxSpeedMinus = 40},
		["12,2"] = {id = "track-", trackID = "TX", trainTarget = true},
		["13,2"] = {id = "arrow3", trackID = "TX", warpID = "E", sceneryEnd = true, sceneryEndStations = {"Far", "Farther"}, sceneryEndOut = true},
		["5,1"] = {id = "curve6", trackID = "TW1"},
		["6,1"] = {id = "track-", trackID = "T2"},
		["7,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
		["8,1"] = {id = "track-", trackID = "T2"},
		["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E2", semaphoreAllowTrain = true},
		["10,1"] = {id = "curve7", trackID = "TW2"},
	}
	for k, v in pairs(endData or {}) do
		if v == false then
			tiles["13,2"][k] = nil
		else
			tiles["13,2"][k] = v
		end
	end
	return {name = "Station", shortcut = "ST", w = 13, h = 3, tiles = tiles}
end

---Loads the schematics, with the given parameters of the end of the scenery E, and creates the train IC1 with the given stations
---after its first one, Origin, which is not on the map either.
---@param stations string[] The names of the stations.
---@param endData table? The parameters of E.
local function load(stations, endData)
	_CurrentTime = Time.hm(10, 0)
	logs = {}
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, station(endData)}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	local entries = {{name = "Origin", speed = 160}}
	for i, name in ipairs(stations) do
		table.insert(entries, {name = name, travelTime = 5})
	end
	_Obj:addTimetable("IC1", {category = "IC", stations = entries}, "10:00")
	return _Obj:assertGetTimetable("IC1")
end

---Registers IC1 at the station, approaching through the exit W, and returns it.
local function register()
	_Obj.trainTracker.heads.IC1 = {track = "L3", from = "L2"}
	local st = _Obj:assertGetSchematic("ST")
	st.dispatcher:registerTrain(st.index:assertGetExit("W"), _Obj:assertGetTimetable("IC1"))
	return assert(st.dispatcher.trains.IC1)
end

---Returns whether anything with the given text has been logged with the given severity.
local function logged(text, severity)
	for i, entry in ipairs(logs) do
		if entry.text:find(text, 1, true) and (not severity or entry.severity == severity) then
			return true
		end
	end
	return false
end

T.test("a train whose final station is behind an end of the scenery leaves through it, the signal announcing no limit behind it", function()
	load({"Far"})
	local train = register()
	local last = train.steps[#train.steps]
	assert(last.tile.warpID == "E", "the plan ends at the end of the scenery: " .. tostring(last.tile.warpID))
	train:dispatch()
	assert(train.step == #train.steps and _Obj:assertGetTrack("TX").reserved, "dispatched out")
	assert(_Obj:assertGetSemaphore("S_E1").next == math.huge, tostring(_Obj:assertGetSemaphore("S_E1").next))
end)

T.test("the signal of a route out of the scenery announces the speed behind its end, if it is given", function()
	load({"Far"}, {sceneryEndSpeed = 40})
	local train = register()
	train:dispatch()
	assert(_Obj:assertGetSemaphore("S_E1").next == 40, tostring(_Obj:assertGetSemaphore("S_E1").next))
end)

T.test("the end is the one behind which the first station after the last one on the map lies, and an end only into the scenery is not used", function()
	local timetable = load({"Station", "Nowhere", "Farther", "Far"})
	local schematic, exits = _MapIndex:getSceneryEnd(timetable)
	assert(schematic and schematic.shortcut == "ST" and exits and table.concat(exits, ",") == "E", "Farther is behind E only: " .. table.concat(exits or {}, ","))
	-- An end letting the trains only into the scenery.
	load({"Far"}, {sceneryEndOut = false})
	local train = register()
	assert(#train.steps == 1 or not train.steps[#train.steps].tile.warpID, "no way out")
	assert(logged("nor an end of the scenery towards it", Severity.ERROR))
end)

T.test("a train whose final station is neither on the map nor behind an end has no way out", function()
	local timetable = load({"Nowhere"})
	assert(TrainWays.getTarget(timetable) == nil)
	local train = register()
	assert(#train.steps == 1 or not train.steps[#train.steps].tile.warpID, "no way out")
	assert(logged("neither its final station Nowhere nor an end of the scenery towards it is on the map", Severity.ERROR), "told why")
end)

T.test("a train which cannot get to the end of the scenery is told so, e.g. as an exit on the way has no track ID", function()
	-- E has no track ID: no way leads through it.
	load({"Far"}, {trackID = false})
	register()
	assert(logged("its way to the end of the scenery on ST cannot be found (an exit on the way may have no track ID)", Severity.ERROR))
end)

T.test("the way through the schematics leads out of the scenery, and the train on its way to the end is not taken for one going the wrong way", function()
	local timetable = load({"Far"})
	local path = assert(TrainWays.getMapPath(timetable, _Obj:assertGetSchematic("LW"), "W"))
	assert(#path == 2 and path[1].exitOut == "E" and path[2].schematic.shortcut == "ST" and path[2].exitIn == "W" and path[2].exitOut == "E",
		"through ST out of the scenery")
	local st = _Obj:assertGetSchematic("ST")
	local tile = st.index:getTrack("T1").tiles[1]
	-- East is direction 3 on the schematic.
	assert(TrainWays.leadsOnFrom(timetable, {tile = tile, dir = 3}), "towards E")
	assert(not TrainWays.leadsOnFrom(timetable, {tile = tile, dir = 7}), "away from E")
end)

T.test("a train which has left through the end of the scenery is removed without an error, and forgotten", function()
	load({"Far"})
	local train = register()
	train:dispatch()
	assert(train.step == #train.steps)
	-- The train has gone through the station and the portal: none of its vehicles is on the map.
	train.entered = true
	_Obj.trainTracker.heads.IC1 = {track = "TX", from = "TW2"}
	local st = _Obj:assertGetSchematic("ST")
	logs = {}
	st.dispatcher:removeGoneTrains({})
	assert(st.dispatcher.trains.IC1 == nil, "removed")
	assert(logged("it has left the scenery through exit E", Severity.INFO), "told so")
	assert(_Obj.trainTracker.heads.IC1 == nil, "forgotten")
end)

T.test("nothing is looked for behind an end of the scenery, and that is not reported", function()
	load({"Far"})
	local st = _Obj:assertGetSchematic("ST")
	logs = {}
	assert(st.dispatcher:getApproachingTrainTimetableForExit(st.index:assertGetExit("E")) == nil)
	assert(not logged("not checked"), "not reported")
end)

T.test("an exit leading nowhere which is not an end of the scenery, and an end letting no train out nor in, are reported", function()
	load({"Far"}, {sceneryEnd = false})
	assert(logged("Exit E at ST(13, 2) leads to no schematic", Severity.ERROR))
	-- Neither is allowed, as for a new end until it is set.
	load({"Far"}, {sceneryEndOut = false})
	assert(logged("lets no train out nor in", Severity.ERROR))
	load({"Far"}, {sceneryEndStations = false})
	assert(logged("has no stations behind it", Severity.ERROR))
	-- No ID, as for an arrow just drawn: the end is not used at all.
	load({"Far"}, {warpID = false})
	assert(logged("End of the scenery at ST(13, 2) has no ID: it is not used, so no train leaves the scenery through it", Severity.ERROR))
end)

T.finish()
