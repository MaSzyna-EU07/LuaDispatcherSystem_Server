-- The Pc2 signal: a train which passes a semaphore whose route leads onto the track of the opposite direction (W24) shows Pc2 at its head,
-- and Pc1 again once it has passed the entrance semaphore of a station, each after a random delay of up to 30 seconds.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)

local commands = {}
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, string.format("%s %s %d %d", vehicle.timetable, values.str, values.num1, values.num2)) end,
}, {__index = function() return function() end end})
_Com = setmetatable({}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local PathMode = require("lua.core.Enums.PathMode")
local TrainLights = require("lua.Dispatcher.TrainLights")

-- The trains go east, from station A onto the track of the opposite direction of the line LT, and into station B.
-- A:  T0  S_G>  T1  S_A>  LT(W24)  [E]          S_G: a group semaphore of station A
-- B:  [W]  LT  S_B>  T2                         S_B: the entrance semaphore of station B
---Returns the data of station A, with the tile of the line marked with W24 or not.
local function stationA(w24)
	return {name = "A", shortcut = "A", w = 6, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T0", trainTarget = true},
		["2,1"] = {id = "semaphore3", trackID = "T1", semaphoreID = "S_G", semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "A", stationTrack = "1"},
		["4,1"] = {id = "semaphore3", trackID = "LT", semaphoreID = "S_A", semaphoreAllowTrain = true},
		["5,1"] = {id = "track-", trackID = "LT", trainTarget = true, targetW24 = w24 or nil},
		["6,1"] = {id = "arrow3", trackID = "LT", warpID = "E", warp = "B", warpTargetID = "W"},
	}}
end
local stationB = {name = "B", shortcut = "B", w = 4, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "LT", warpID = "W", warp = "A", warpTargetID = "E"},
	["2,1"] = {id = "track-", trackID = "LT"},
	["3,1"] = {id = "semaphore3", trackID = "T2", semaphoreID = "S_B", semaphoreAllowTrain = true},
	["4,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "B", stationTrack = "1"},
}}

---The vehicle with the driver of IC1.
local driver = {timetable = "IC1"}

---Loads the schematics, with the line marked with W24 or not.
local function load(w24)
	_Obj = Objects()
	_MapIndex = MapIndex()
	for _, data in ipairs({stationA(w24), stationB}) do
		_Obj:addSchematic(data.shortcut):reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return driver end
	commands = {}
end

---Sets the route on the given schematic from the given track to the other given one, as by hand.
local function setRoute(shortcut, from, to)
	local schematic = _Obj:assertGetSchematic(shortcut)
	schematic:setRoute(assert(schematic:pathfind(from, to, PathMode.TRAIN)))
end

---Makes IC1 enter the given track, the first track of a route.
local function enter(trackID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles[driver] = 1
	track:busy()
end

---Runs the loop of the server for the given number of seconds.
local function wait(seconds)
	for i = 1, seconds do
		_Obj.trainLights:update()
	end
end

---Returns the delay of the given change of the head lights of IC1, the first one being 1, as the server draws it.
local function delay(change)
	return _Random:derive("pc2", "IC1", change):int(0, TrainLights.MAX_DELAY)
end

T.test("a train passing the semaphore of a route onto the track of the opposite direction shows Pc2 after its delay, also on a route set by hand", function()
	load(true)
	setRoute("A", "T1", "LT")
	enter("LT")
	wait(delay(1))
	assert(#commands == 0, "not before its delay: " .. table.concat(commands, ", "))
	wait(1)
	assert(#commands == 1 and commands[1] == "IC1 SetLights 22 -1", table.concat(commands, ", "))
	assert(_Obj.trainLights.lit.IC1)
end)

T.test("a route onto the track of its own direction changes nothing", function()
	load(false)
	setRoute("A", "T1", "LT")
	enter("LT")
	wait(TrainLights.MAX_DELAY + 1)
	assert(#commands == 0, table.concat(commands, ", "))
end)

T.test("the train shows Pc1 again once it has passed the entrance semaphore of a station, not a group semaphore", function()
	load(true)
	_Obj.trainLights.lit.IC1 = true
	setRoute("A", "T0", "T1")
	enter("T1")
	wait(TrainLights.MAX_DELAY + 1)
	assert(#commands == 0, "a group semaphore: " .. table.concat(commands, ", "))
	setRoute("B", "LT", "T2")
	enter("T2")
	wait(delay(1) + 1)
	assert(#commands == 1 and commands[1] == "IC1 SetLights -1 -1", table.concat(commands, ", "))
	assert(not _Obj.trainLights.lit.IC1)
end)

T.test("a change waiting for its delay is dropped by the opposite one", function()
	load(true)
	setRoute("A", "T1", "LT")
	enter("LT")
	assert(_Obj.trainLights:willShowPc2("IC1"))
	-- IC1 passes the entrance semaphore of B before its driver has switched the lights.
	setRoute("B", "LT", "T2")
	enter("T2")
	assert(not _Obj.trainLights:willShowPc2("IC1"))
	wait(TrainLights.MAX_DELAY + 1)
	assert(#commands == 0, table.concat(commands, ", "))
end)

T.test("a train whose driver is not found keeps what it shows", function()
	load(true)
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.findDriverVehicle = function() return nil end
	setRoute("A", "T1", "LT")
	enter("LT")
	wait(TrainLights.MAX_DELAY + 1)
	assert(#commands == 0 and not _Obj.trainLights.lit.IC1)
end)

T.finish()
