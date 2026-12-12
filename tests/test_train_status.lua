-- The statuses of the trains shown by the client (`SET_TRAIN_STATUS`): what the dispatcher of a schematic does with each train,
-- or why the train does not get its next route there, told when it changes, and that the train is gone when the dispatcher leaves it.
local T = dofile("tests/helper.lua")
---@diagnostic disable: invisible
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
local TrainWaitReason = require("lua.core.Enums.TrainWaitReason")
local Message = require("lua.core.Message")
_CurrentTime = Time.hm(10, 0)

-- The statuses told to the client, in their order.
local sent = {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
_Com = setmetatable({
	setTrainStatus = function(_, timetableID, schematic, entered, status)
		table.insert(sent, {timetableID = timetableID, schematic = schematic, entered = entered, status = status})
	end,
}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")

-- The trains go east, from the line LW into station ST, onto track 1 or 2, and out onto the line LE.
-- LW:  [W]  L1  [E]
-- ST:   y=1:                      /T2   T2   T2  S_E2> \
--       y=2: [W]  SA  S_W>  W1  TW1  TW1  T1   T1   T1  S_E1>  W2  TX  [E]
-- LE:  [W]  M1  [E]
local lineWest = {name = "Line West", shortcut = "LW", w = 3, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W"},
	["2,1"] = {id = "track-", trackID = "L1"},
	["3,1"] = {id = "arrow3", trackID = "L1", warpID = "E", warp = "ST", warpTargetID = "W"},
}}
local station = {name = "Station", shortcut = "ST", w = 13, h = 2, tiles = {
	["1,2"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
	["2,2"] = {id = "track-", trackID = "SA"},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
	["5,2"] = {id = "track-", trackID = "TW1"},
	["6,2"] = {id = "track-", trackID = "TW1"},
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
}}
local lineEast = {name = "Line East", shortcut = "LE", w = 3, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "M1", warpID = "W", warp = "ST", warpTargetID = "E"},
	["2,1"] = {id = "track-", trackID = "M1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
	["3,1"] = {id = "arrow3", trackID = "M1", warpID = "E"},
}}

---Loads the schematics, creates the train R1 going to Fin and stopping on track 1 of the station from 10:05 to 10:06, registers it there,
---approaching through the exit W, and returns it with the dispatcher of the station.
local function setup()
	_CurrentTime = Time.hm(10, 0)
	sent = {}
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({lineWest, station, lineEast}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	_Obj:addTimetable("R1", {category = "R", stations = {{name = "Origin", speed = 100}, {name = "Station", track = "1", travelTime = 5, stopTime = 1}, {name = "Fin", travelTime = 10}}}, "10:00")
	_Obj.trainTracker.heads.R1 = {track = "L1", from = nil}
	local dispatcher = _Obj:assertGetSchematic("ST").dispatcher
	dispatcher:registerTrain(_Obj:assertGetSchematic("ST").index:assertGetExit("W"), _Obj:assertGetTimetable("R1"))
	return dispatcher.trains.R1, dispatcher
end

T.test("a train coming to its stop waits for its arrival, and for its departure there", function()
	local train, dispatcher = setup()
	train:dispatch()
	assert(train.status and train.status.reason == TrainWaitReason.ARRIVING and train.status.by == "Station", tostring(train.status and train.status.reason))
	-- R1 stands on track 1.
	local track1 = _Obj:assertGetTrack("T1")
	track1.vehicles[{timetable = "R1"}] = 1
	track1:busy()
	train.entered = true
	train:dispatch()
	assert(train.status.reason == TrainWaitReason.DEPARTURE and train.status.time == Time.hm(10, 6), tostring(train.status.reason))
end)

T.test("a train whose station track is taken waits for it, if no other one may be taken", function()
	local train = setup()
	-- X1 stands on track 1, and track 2 is taken too.
	_Obj:assertGetTrack("T1").vehicles[{timetable = "X1"}] = 1
	_Obj:assertGetTrack("T1"):busy()
	_Obj:assertGetTrack("T2").vehicles[{timetable = "X2"}] = 1
	_Obj:assertGetTrack("T2"):busy()
	train:dispatch()
	assert(train.status and train.status.reason == TrainWaitReason.TRACK_TAKEN and train.status.by == "Station, tor 1", tostring(train.status and train.status.reason))
end)

T.test("a train which cannot go on from the schematic tells why once it has reached the end of its plan", function()
	local train = setup()
	train.steps = {train.steps[1]}
	train:planParking(Message("plan.noWayOut"))
	train:dispatch()
	assert(train.status and train.status.reason == TrainWaitReason.CANNOT_GO_ON and tostring(train.status.by) == "its way out of this schematic cannot be found",
		tostring(train.status and train.status.reason))
end)

T.test("a status is told when it changes, keeps the time since when it has been so, and the train is told gone when it is removed", function()
	local train, dispatcher = setup()
	train:dispatch()
	dispatcher:sendStatuses()
	assert(#sent == 1 and sent[1].timetableID == "R1" and sent[1].schematic == "ST" and sent[1].entered == false)
	assert(sent[1].status.reason == TrainWaitReason.ARRIVING and sent[1].status.since == Time.hm(10, 0):getInt())
	_CurrentTime = Time.hm(10, 2)
	train:dispatch()
	dispatcher:sendStatuses()
	assert(#sent == 1 and train.status.since == Time.hm(10, 0):getInt(), "the same status, since 10:00")
	dispatcher:removeTrain("R1")
	dispatcher:sendStatuses()
	assert(#sent == 2 and sent[2].timetableID == "R1" and sent[2].status == nil, "gone")
	dispatcher:sendStatuses()
	assert(#sent == 2, "told once")
end)

T.finish()
