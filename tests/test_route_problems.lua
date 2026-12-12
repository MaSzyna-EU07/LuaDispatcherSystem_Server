-- What keeps a route asked for by hand from being set: the client is told the obstacles, or their number if there are more than three,
-- and they are highlighted on the schematic.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
-- `main.lua` sets up the real logger when loaded; keep the test output quiet.
local realPrint = print
print = function() end
require("lua.main")
print = realPrint
_Log = {write = function() end}
-- The vehicle `loco` has the driver of ROJ1.
_API = setmetatable({trainGetName = function(_, vehicle) return vehicle == "loco" and "ROJ1" or "none" end}, {__index = function() return function() end end})
local com = require("lua.Communication.Communication")()
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local Protocol = require("lua.core.Protocol")

local notifications, highlights = {}, {}
_Com = T.noop()
---@diagnostic disable-next-line: duplicate-set-field
_Com.notify = function(_, text) table.insert(notifications, tostring(text)) end
---@diagnostic disable-next-line: duplicate-set-field
_Com.highlightTile = function(_, schematicID, x, y, type) table.insert(highlights, string.format("%s %d,%d %d", schematicID, x, y, type)) end
---@diagnostic disable-next-line: duplicate-set-field
com.notify = _Com.notify

-- Station ST: the semaphore S_A, and the tracks T1 to T5 after it, track 1 of the station on T5:
-- ST: T0 | S_A T1 | T1 | T2 | T3 | T4 | T5 (Station 1)
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 7, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T0"},
		["2,1"] = {id = "semaphore3", trackID = "T1", semaphoreID = "S_A", semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "T1"},
		["4,1"] = {id = "track-", trackID = "T2"},
		["5,1"] = {id = "track-", trackID = "T3"},
		["6,1"] = {id = "track-", trackID = "T4"},
		["7,1"] = {id = "track-", trackID = "T5", trainTarget = true, stationName = "Station", stationTrack = "1"},
	}},
}}
_Filename = "test.lua"
_Utils.loadFile = function() return json.encode(project) end
---Loads the project again, with all tracks free.
local function load()
	_Obj = Objects()
	_MapIndex = MapIndex()
	_LoadSchematics()
	notifications, highlights = {}, {}
end
---Asks for the train route from S_A to track 1 of the station, as the client does with a click.
local function askForRoute()
	com:doCommand("pm ST 2 1 7 1 t")
end

T.test("a free route is set, and nothing is told", function()
	load()
	askForRoute()
	assert(#notifications == 0, notifications[1])
	assert(_Obj:assertGetTrack("T3").reserved)
end)

T.test("an occupied track is named with the train on it, and highlighted on the tiles of the route", function()
	load()
	---@diagnostic disable-next-line: param-type-mismatch
	_Obj:assertGetTrack("T3"):addVehicle("loco")
	_Obj:assertGetTrack("T3"):busy()
	askForRoute()
	assert(notifications[1] == "Route from S_A to T5 not set: track T3 is occupied by ROJ1", tostring(notifications[1]))
	assert(#highlights == 1 and highlights[1] == "ST 5,1 " .. Protocol.HighlightType.PROBLEM, table.concat(highlights, ", "))
	assert(not _Obj:assertGetTrack("T1").reserved, "nothing set")
end)

T.test("up to three obstacles are named, and more are only counted, all of them highlighted", function()
	load()
	_Obj:assertGetTrack("T2"):busy()
	_Obj:assertGetTrack("T3"):reserve()
	askForRoute()
	assert(notifications[1] == "Route from S_A to T5 not set: track T2 is occupied; track T3 is reserved", tostring(notifications[1]))
	load()
	for i, trackID in ipairs({"T1", "T2", "T3", "T4"}) do
		_Obj:assertGetTrack(trackID):busy()
	end
	askForRoute()
	assert(notifications[1] == "Route from S_A to T5 not set: 4 obstacles, shown on the schematic", tostring(notifications[1]))
	assert(#highlights >= 4, table.concat(highlights, ", "))
end)

T.test("a semaphore which does not show a stop signal keeps a free route from being set", function()
	load()
	-- As if a signal had been given by hand.
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj:assertGetSemaphore("S_A").isStop = function() return false end
	askForRoute()
	assert(notifications[1] == "Route from S_A to T5 not set: semaphore S_A does not show a stop signal", tostring(notifications[1]))
	assert(highlights[1] == "ST 2,1 " .. Protocol.HighlightType.PROBLEM, table.concat(highlights, ", "))
end)

T.test("a route which does not lead anywhere in its mode is reported so", function()
	load()
	com:doCommand("pm ST 2 1 1 1 t")
	assert(notifications[1] == "No train route leads from S_A to T0", tostring(notifications[1]))
	assert(#highlights == 0)
end)

T.finish()
