-- The tracks a train takes, up to its rear: following the switches, what has come after the train, a locomotive going back.
local T = dofile("tests/helper.lua")
_TileDB = require("lua.core.TileDatabase")()
require("lua.main_utils")
local Time = require("lua.core.Time")
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")

_CurrentTime = Time.hm(10, 0)
_Ticks = 0
_Com = T.noop()
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end

-- A station from the west to the east: SA, the switch TW1 to track 1 (through the switch T1W) or track 2,
-- the siding TS from T1W, and TW2 joining both tracks to TX.
--       T2  T2  T2  TW2 TW2
--   SA SA TW1 TW1 TW1 T1W T1 T1 T1 TW2 TW2 TX TX
--                           TS TS
local station = {name = "Station", shortcut = "ST", w = 13, h = 3, tiles = {
	["1,2"] = {id = "track-", trackID = "SA"},
	["2,2"] = {id = "track-", trackID = "SA"},
	["3,2"] = {id = "track-", trackID = "TW1"},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1"},
	["5,2"] = {id = "track-", trackID = "TW1"},
	["6,2"] = {id = "switchR7", trackID = "T1W", switchID = "W3"},
	["7,2"] = {id = "track-", trackID = "T1"},
	["8,2"] = {id = "track-", trackID = "T1"},
	["9,2"] = {id = "track-", trackID = "T1"},
	["10,2"] = {id = "track-", trackID = "TW2"},
	["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2"},
	["12,2"] = {id = "track-", trackID = "TX"},
	["13,2"] = {id = "track-", trackID = "TX"},
	["5,1"] = {id = "curve6", trackID = "TW1"},
	["6,1"] = {id = "track-", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2"},
	["8,1"] = {id = "track-", trackID = "T2"},
	["9,1"] = {id = "track-", trackID = "TW2"},
	["10,1"] = {id = "curve7", trackID = "TW2"},
	["7,3"] = {id = "curve3", trackID = "TS"},
	["8,3"] = {id = "buffer7", trackID = "TS"},
}}

local function setup()
	_Obj = Objects()
	_MapIndex = MapIndex()
	_Obj:addSchematic("ST"):reload(station)
	_MapIndex:generate(_Obj:getSchematics())
	_Ticks = 0
end
---Returns a stand-in for a vehicle of the simulator: a table where the server takes a vehicle, which it only keeps and passes on.
---@param t table The fields of the vehicle, e.g. its timetable.
---@return TDynamicObject*
local function vehicle(t)
	return t --[[@as TDynamicObject*]]
end
local function track(trackID)
	return _Obj:assertGetTrack(trackID)
end
---An axle of a vehicle enters a track, as the simulator tells it, which then reports the track as occupied.
local function enter(trackID, vehicle)
	track(trackID):addVehicle(vehicle)
	track(trackID).occupied = true
end
---The last axle of a vehicle leaves a track which other vehicles still occupy.
local function leave(trackID, vehicle)
	while track(trackID).vehicles[vehicle] do
		track(trackID):removeVehicle(vehicle)
	end
end
---The last vehicle leaves a track: the simulator frees it before the last axle leaves.
local function free(trackID)
	track(trackID):free()
end
local function tracks(timetableID)
	return table.concat(_Obj.trainTracker:getTracks(timetableID), " ")
end
local function setSwitch(switchID, state)
	_Obj:assertGetSwitch(switchID).state = state
end

---R1 comes in from the west towards track 1: its locomotive with two wagons behind it.
local function comeIn()
	local loco, car1, car2 = vehicle({timetable = "R1"}), vehicle({}), vehicle({})
	setSwitch("W1", true)
	setSwitch("W3", true)
	for i, trackID in ipairs({"SA", "TW1", "T1W", "T1"}) do
		_Ticks = _Ticks + 1
		enter(trackID, loco)
		if i > 1 then
			local behind = ({"SA", "TW1", "T1W"})[i - 1]
			enter(behind, car1)
			if i > 2 then
				enter(({"SA", "TW1"})[i - 2], car2)
			end
		end
	end
	-- The locomotive is on T1 only, the first wagon on T1W, the second one on TW1. SA is behind them.
	leave("SA", loco); leave("TW1", loco); leave("T1W", loco)
	leave("SA", car1); leave("TW1", car1)
	free("SA")
	return loco, car1, car2
end

T.test("a train takes the tracks from its front to its rear", function()
	setup()
	comeIn()
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	assert(_Obj.trainTracker:getRear("R1") == "TW1")
	local names = _Obj.trainTracker:getTrainsOnTrack(track("TW1"))
	assert(#names == 1 and names[1] == "R1", table.concat(names, ","))
	assert(_Obj.trainTracker:isOnSchematic("R1", _Obj:assertGetSchematic("ST")))
end)

T.test("wagons on the other branch of a switch are not a part of the train", function()
	setup()
	comeIn()
	-- Wagons stand on the siding next to the switch which the rear of R1 is on.
	enter("TS", {})
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	assert(#_Obj.trainTracker:getTrainsOnTrack(track("TS")) == 0)
end)

T.test("what stands in front of a train is not its part", function()
	setup()
	comeIn()
	enter("TW2", {})
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	assert(#_Obj.trainTracker:getTrainsOnTrack(track("TW2")) == 0)
end)

T.test("the rear moves up as the train goes on, and what comes after it is not its part", function()
	setup()
	local loco, car1, car2 = comeIn()
	leave("TW1", car2)
	free("TW1")
	assert(tracks("R1") == "T1 T1W", tracks("R1"))
	enter("T1", car1); enter("T1", car2)
	leave("T1W", car2)
	free("T1W")
	assert(tracks("R1") == "T1", tracks("R1"))
	-- Wagons pushed in from the west the same way, which R1 has left whole.
	enter("TW1", {})
	enter("T1W", {})
	assert(tracks("R1") == "T1", tracks("R1"))
	assert(#_Obj.trainTracker:getTrainsOnTrack(track("T1W")) == 0)
end)

T.test("a locomotive going away from its wagons leaves them behind", function()
	setup()
	local loco = comeIn()
	-- The locomotive goes on to TW2 alone, and T1 is left with nothing of the train on it, so the wagons are cut off.
	_Ticks = _Ticks + 1
	enter("TW2", loco)
	free("T1")
	assert(tracks("R1") == "TW2", tracks("R1"))
	assert(#_Obj.trainTracker:getTrainsOnTrack(track("T1W")) == 0)
end)

T.test("a locomotive going back onto the track behind its front moves the front back", function()
	setup()
	local loco = vehicle({timetable = "R2"})
	setSwitch("W1", true)
	_Ticks = 1
	enter("SA", loco)
	_Ticks = 2
	enter("TW1", loco)
	local head = assert(_Obj.trainTracker:getHead("R2"), "no front of " .. "R2")
	assert(head.track == "TW1" and head.from == "SA")
	-- It stops across both tracks and goes back: it leaves TW1, which is freed before its last axle leaves.
	free("TW1")
	track("TW1"):removeVehicle(loco)
	head = assert(_Obj.trainTracker:getHead("R2"), "no front of " .. "R2")
	assert(head.track == "SA" and head.from == "TW1", head.track .. " from " .. tostring(head.from))
	-- The same when another vehicle keeps the track occupied.
	_Ticks = 3
	enter("TW1", loco)
	enter("TW1", {})
	leave("TW1", loco)
	head = assert(_Obj.trainTracker:getHead("R2"), "no front of " .. "R2")
	assert(head.track == "SA" and head.from == "TW1", head.track .. " from " .. tostring(head.from))
end)

T.test("a train pushed by its locomotive takes the tracks of its wagons in front of the locomotive", function()
	setup()
	local loco, car1, car2 = comeIn()
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	-- The locomotive pushes its wagons back to the west: they go first, and it follows them onto T1W.
	enter("SA", car2)
	leave("TW1", car2)
	enter("TW1", car1)
	leave("T1W", car1)
	_Ticks = _Ticks + 1
	enter("T1W", loco)
	leave("T1", loco)
	free("T1")
	local head = assert(_Obj.trainTracker:getHead("R1"), "no front of " .. "R1")
	assert(head.track == "T1W" and head.from == "T1", head.track .. " from " .. tostring(head.from))
	assert(tracks("R1") == "SA TW1 T1W", tracks("R1"))
	assert(_Obj.trainTracker:getRear("R1") == "T1W")
	local names = _Obj.trainTracker:getTrainsOnTrack(track("SA"))
	assert(#names == 1 and names[1] == "R1", table.concat(names, ","))
end)

T.test("wagons left behind by the locomotive are forgotten, and it takes them only once it hauls them again", function()
	setup()
	local loco = comeIn()
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	-- The locomotive goes on to TW2 alone.
	_Ticks = _Ticks + 1
	enter("TW2", loco)
	free("T1")
	track("T1"):removeVehicle(loco)
	assert(tracks("R1") == "TW2", tracks("R1"))
	-- It comes back to the wagons, which are in front of it now.
	_Ticks = _Ticks + 1
	enter("T1", loco)
	free("TW2")
	track("TW2"):removeVehicle(loco)
	assert(tracks("R1") == "T1", tracks("R1"))
end)

T.test("the vehicles further on the track of the locomotive are not taken for its consist", function()
	setup()
	local wagon = {}
	enter("T1", wagon)
	local loco = vehicle({timetable = "R5"})
	setSwitch("W1", true)
	setSwitch("W3", true)
	for i, trackID in ipairs({"TW1", "T1W", "T1"}) do
		_Ticks = i
		enter(trackID, loco)
	end
	tracks("R5")
	local consist = _Obj.trainTracker.consists.R5 or {}
	assert(consist[wagon] == nil, "a wagon standing on the track the train has come onto is not its part")
end)

T.test("a train whose locomotive is between the track circuits keeps its tracks until the locomotive enters the next one", function()
	setup()
	local loco, car1 = comeIn()
	-- The first wagon comes onto track 1 behind the locomotive, which goes on onto a stretch in no track circuit.
	enter("T1", car1)
	leave("T1", loco)
	assert(tracks("R1") == "T1 T1W TW1", tracks("R1"))
	assert(_Obj.trainTracker:isOnSchematic("R1", _Obj:assertGetSchematic("ST")))
	-- It enters the next track circuit, which is now the front.
	_Ticks = _Ticks + 1
	enter("TW2", loco)
	local head = assert(_Obj.trainTracker:getHead("R1"), "no front of " .. "R1")
	assert(head.track == "TW2" and head.from == "T1", head.track .. " from " .. tostring(head.from))
	assert(tracks("R1") == "TW2 T1 T1W TW1", tracks("R1"))
end)

T.test("a locomotive alone on the track of the front which goes between the track circuits takes no track until it enters one", function()
	setup()
	local loco = vehicle({timetable = "R4"})
	setSwitch("W1", true)
	_Ticks = 1
	enter("SA", loco)
	_Ticks = 2
	enter("TW1", loco)
	leave("SA", loco)
	free("SA")
	-- It leaves the track of the front, which is freed, as nothing else of it is there.
	free("TW1")
	track("TW1"):removeVehicle(loco)
	assert(tracks("R4") == "", tracks("R4"))
	-- It enters a track circuit again, and it is found there.
	enter("T2", loco)
	assert(tracks("R4") == "T2", tracks("R4"))
end)

T.test("a train whose direction is not known takes the occupied tracks around it, but not around its front", function()
	setup()
	local loco = vehicle({timetable = "R3"})
	-- Placed across T1W and T1 when the scenery starts, so its front is on T1, the last one, but its direction is not known.
	enter("T1W", loco)
	enter("T1", loco)
	enter("TW1", {})
	enter("TW2", {})
	local head = assert(_Obj.trainTracker:getHead("R3"), "no front of " .. "R3")
	assert(head.track == "T1" and head.from == nil)
	-- The wagons on TW2 may be in front of it as well as behind it.
	assert(tracks("R3") == "T1 T1W TW1", tracks("R3"))
	assert(tracks("NOBODY") == "")
end)

T.finish()
