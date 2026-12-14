-- Overtaking which goes on working when things change: the side track to wait on is taken before the train comes, and a train
-- which does not stop at the station is not put on a track it could leave only by changing its direction.
local T = dofile("tests/helper.lua")
-- This file checks private functions directly.
---@diagnostic disable: invisible
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 0)
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
local notifications = {}
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local PathMode = require("lua.core.Enums.PathMode")

--  ST:  [W]  SA  <S_5W  S_W>  T5(track 5)  T5  S_5E>  TX  [E]
-- Track 5 can be left eastwards, going on, or westwards, changing the direction.
local station = {name = "Station", shortcut = "ST", w = 8, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "SA", warpID = "W", trainTarget = true},
	["2,1"] = {id = "semaphore7", trackID = "SA", semaphoreID = "S_5W", semaphoreAllowTrain = true},
	["3,1"] = {id = "semaphore3", trackID = "T5", semaphoreID = "S_W", semaphoreAllowTrain = true},
	["4,1"] = {id = "track-", trackID = "T5", trainTarget = true, stationName = "Station", stationTrack = "5"},
	["5,1"] = {id = "track-", trackID = "T5"},
	["6,1"] = {id = "semaphore3", trackID = "TX", semaphoreID = "S_5E", semaphoreAllowTrain = true},
	["7,1"] = {id = "track-", trackID = "TX"},
	["8,1"] = {id = "arrow3", trackID = "TX", warpID = "E", trainTarget = true},
}}

T.test("a train coming to a track can go on from it only forward, as it does not stop there to change its direction", function()
	_Obj = Objects()
	-- No station is on a schematic of the map, so no way through it is looked for (see `ServerTimetable:markReversals()`).
	_MapIndex = {getSchematicForStation = function() return nil end}
	local st = _Obj:addSchematic("ST")
	st:reload(station)
	_Obj:addTimetable("R1", {stations = {{name = "Origin", speed = 100}, {name = "Fin", travelTime = 20}}}, "10:00")
	local train = DispatcherTrain(st, _Obj:assertGetTimetable("R1"))
	local w, e = st.index:assertGetExit("W"), st.index:assertGetExit("E")
	local track5 = assert(assert(st.index:getTrack("T5")).trainTarget)
	assert(st:doesPathExist({track5, w}, PathMode.TRAIN), "track 5 can be left westwards, changing the direction")
	assert(train:canGoOnForward(w, track5, e), "coming from the west, it goes on eastwards")
	assert(not train:canGoOnForward(w, track5, w), "coming from the west, it would have to change its direction to go back")
end)

T.finish()
