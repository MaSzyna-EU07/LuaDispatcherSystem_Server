-- The platform boards of the station tracks (`PlatformBoards`): the next passenger train stopping on the track, put on the models of the boards
-- as the texture of the script `tablica_pti`.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
local Tile = require("lua.core.Tile")
local PlatformBoards = require("lua.Traffic.PlatformBoards")

local textures = {}
local canSet = true
_API = setmetatable({
	eventExists = function() return true end,
	canSetModelTexture = function() return canSet end,
	modelSetTexture = function(_, model, index, texture) table.insert(textures, {model = model, index = index, texture = texture}) end,
}, {__index = function() return function() end end})
_Com = setmetatable({}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
_MapIndex = require("lua.core.MapIndex")()

-- Station Warszawa Rembertów with its tracks 1 and 2, track 2 at platform 1 with two boards.
local tiles = {
	["1,1"] = {id = "track-", trackID = "T1", stationName = "Warszawa Rembertów", stationTrack = "1"},
	["1,2"] = {id = "track-", trackID = "T2", stationName = "Warszawa Rembertów", stationTrack = "2", stationPlatform = "1", stationBoards = "pti_2a, pti_2b"},
	["2,2"] = {id = "track-", trackID = "T2"},
}

local function setUp()
	_Obj = Objects()
	_Obj:addSchematic("Rem"):reload({name = "Rembertów", shortcut = "Rem", w = 2, h = 2, tiles = tiles})
	_MapIndex:generate(_Obj:getSchematics())
	textures = {}
	canSet = true
	_Ticks = 0
	_CurrentTime = Time.hm(10, 0)
end

---Adds the timetable of a train from Warszawa Wschodnia through Rembertów (on the given track, stopping 1 minute at 10:20) and Sulejówek
---to Mińsk Mazowiecki, starting at 10:10.
local function addTrain(id, category, track, name)
	return _Obj:addTimetable(id, {category = category, name = name, stations = {
		{name = "Warszawa Wschodnia", stopTime = 0},
		{name = "Warszawa Wawer", travelTime = 5},
		{name = "Warszawa Rembertów", travelTime = 5, stopTime = 1, track = track},
		{name = "Sulejówek", travelTime = 5, stopTime = 1},
		{name = "Mińsk Mazowiecki", travelTime = 10},
	}}, "10:10")
end

---Updates the boards at the given time, and returns the texture put on the first board then, if any.
local function update(h, m)
	_CurrentTime = Time.hm(h, m)
	_Ticks = _Ticks + PlatformBoards.INTERVAL
	textures = {}
	_Obj:update()
	return textures[1] and textures[1].texture
end

T.test("the boards of a track are read from its tiles, and kept in the project", function()
	setUp()
	local tile = Tile(_Obj:assertGetSchematic("Rem"), 1, 1)
	tile:deserialize({id = "track-", stationBoards = "pti_2a, pti_2b"})
	assert(#tile.stationBoards == 2 and tile.stationBoards[1] == "pti_2a" and tile.stationBoards[2] == "pti_2b")
	assert(tile:serialize().stationBoards == tile.stationBoards)
	local boards = _Obj:assertGetSchematic("Rem").index.stations["Warszawa Rembertów"].boards
	assert(boards["2"] and #boards["2"] == 2 and boards["1"] == nil)
end)

T.test("a board without a train shows its platform and track, once", function()
	setUp()
	assert(update(10, 0) == "make:scripts/tablica_pti?peron=1&tor=2", tostring(textures[1] and textures[1].texture))
	assert(#textures == 2 and textures[1].model == "pti_2a" and textures[2].model == "pti_2b" and textures[1].index == 1)
	assert(update(10, 1) == nil, "nothing changed: no new texture")
end)

T.test("the next passenger train stopping on the track is shown from 15 minutes before its arrival until it has left", function()
	setUp()
	local timetable = addTrain("EIE1026", "IC", "2", "Podlasie")
	update(10, 0)
	assert(update(10, 4) == nil, "too early")
	local shown = update(10, 5)
	assert(shown == "make:scripts/tablica_pti?peron=1&tor=2&do=Mińsk_Mazowiecki&przez=Sulejówek&godzina=10:21&numer=IC_1026&nazwa=Podlasie", tostring(shown))
	timetable:setStopProgress(3, Time.hm(10, 20), nil)
	assert(update(10, 20) == nil, "standing there")
	timetable:setStopProgress(3, Time.hm(10, 20), Time.hm(10, 21))
	assert(update(10, 21) == "make:scripts/tablica_pti?peron=1&tor=2", "left")
end)

T.test("a train on another track, a freight train and no simulator support show nothing", function()
	setUp()
	addTrain("EIE1026", "IC", "1")
	addTrain("TME109503", nil, "2")
	assert(update(10, 15) == "make:scripts/tablica_pti?peron=1&tor=2")
	setUp()
	canSet = false
	addTrain("EIE1026", "IC", "2")
	assert(update(10, 15) == nil)
end)

T.test("the track the dispatcher has planned the train onto counts, not the one of its timetable", function()
	setUp()
	local timetable = addTrain("ROJ11899", "SKM", "1")
	local schematic = _Obj:assertGetSchematic("Rem")
	schematic.dispatcher.trains.ROJ11899 = {steps = {{tile = {stationTrack = "2"}, entry = timetable.stations[3]}}}
	local shown = update(10, 15)
	assert(shown and shown:find("numer=SKM_11899", 1, true), tostring(shown))
	schematic.dispatcher.trains.ROJ11899 = nil
end)

T.test("the delay seen at the last station counts, and grows while the train is late", function()
	setUp()
	local timetable = addTrain("EIE1026", "IC", "2")
	timetable:setStopProgress(1, nil, Time.hm(10, 17))
	local shown = update(10, 18)
	assert(shown and shown:find("godzina=10:21&numer=IC_1026&opoznienie=7", 1, true), tostring(shown))
	-- Not seen since: at 10:30 it is 10 minutes late at Rembertów.
	shown = update(10, 30)
	assert(shown and shown:find("opoznienie=10", 1, true), tostring(shown))
	-- Less than 5 minutes is not shown.
	setUp()
	timetable = addTrain("EIE1026", "IC", "2")
	timetable:setStopProgress(1, nil, Time.hm(10, 13))
	shown = update(10, 14)
	assert(shown and not shown:find("opoznienie", 1, true), tostring(shown))
end)

T.test("the boards are updated at once when a timetable is added, e.g. when they are loaded at the start", function()
	setUp()
	update(10, 0)
	addTrain("EIE1026", "IC", "2")
	_CurrentTime = Time.hm(10, 5)
	_Ticks = _Ticks + 1
	textures = {}
	_Obj:update()
	assert(textures[1] and textures[1].texture:find("numer=IC_1026", 1, true), tostring(textures[1] and textures[1].texture))
	textures = {}
	_Ticks = _Ticks + 1
	_Obj:update()
	assert(#textures == 0, "nothing new: not before the next interval")
end)

T.test("a train which has not left its first station on the map in time is late, not shown on time", function()
	setUp()
	-- From Sulejówek (on the map here) at 10:00 to Rembertów at 10:30; at 10:20 it still stands at Sulejówek, 20 minutes late, so it is
	-- not due at Rembertów before 10:50: not shown yet, as it would be at 10:30.
	_MapIndex.stationSchematics["Sulejówek"] = _Obj:assertGetSchematic("Rem")
	local timetable = _Obj:addTimetable("ROJ10890", {category = "SKM", stations = {
		{name = "Sulejówek", stopTime = 0},
		{name = "Warszawa Rembertów", travelTime = 30, track = "2"},
	}}, "10:00")
	assert(timetable:getDelay(2, Time.hm(10, 20):getInt()) == 1200)
	local shown = update(10, 20)
	assert(shown == "make:scripts/tablica_pti?peron=1&tor=2", tostring(shown))
	-- Gone at 10:21 (21 minutes late): shown with its delay.
	timetable:setStopProgress(1, nil, Time.hm(10, 21))
	shown = update(10, 36)
	assert(shown and shown:find("godzina=10:30&numer=SKM_10890&opoznienie=21", 1, true), tostring(shown))
	_MapIndex.stationSchematics["Sulejówek"] = nil
end)

T.test("a station beyond the scenery which the train has not been seen at does not make it late", function()
	setUp()
	-- Warszawa Wschodnia is not on the map: the train is not seen there, so its departure at 10:10 does not count at 10:15.
	local timetable = addTrain("EIE1026", "IC", "2")
	assert(timetable:getDelay(3, Time.hm(10, 15):getInt()) == 0)
	assert(timetable:getDelay(3, Time.hm(10, 23):getInt()) == 180, "late at Rembertów itself")
end)

T.test("a train ending on the track is shown as coming from its first station until 3 minutes after its arrival", function()
	setUp()
	local timetable = _Obj:addTimetable("ROJ10890", {category = "SKM", stations = {
		{name = "Sulejówek Miłosna", stopTime = 0},
		{name = "Sulejówek", travelTime = 2, stopTime = 1},
		{name = "Warszawa Wesoła", travelTime = 2, stopTime = 1},
		{name = "Warszawa Rembertów", travelTime = 4, track = "2"},
	}}, "10:00")
	local shown = update(10, 0)
	assert(shown == "make:scripts/tablica_pti?peron=1&tor=2&do=Sulejówek_Miłosna&przez=Sulejówek,_Warszawa_Wesoła&godzina=10:10&numer=SKM_10890&koniec=1", tostring(shown))
	timetable:setStopProgress(4, Time.hm(10, 11), nil)
	assert(update(10, 13) == nil, "still shown")
	assert(update(10, 14) == "make:scripts/tablica_pti?peron=1&tor=2", "cleared")
end)

T.test("a train without stops between has no list of them", function()
	setUp()
	_Obj:addTimetable("EIE1050", {category = "EIC", name = "Korba", stations = {
		{name = "Warszawa Rembertów", stopTime = 1, track = "2"},
		{name = "Siedlce", travelTime = 60},
	}}, "10:10")
	local shown = update(10, 0)
	-- It departs at its start: the stopping time of the first station does not count.
	assert(shown == "make:scripts/tablica_pti?peron=1&tor=2&do=Siedlce&godzina=10:10&numer=EIC_1050&nazwa=Korba", tostring(shown))
end)

T.test("the characters which would break the texture name are left out", function()
	assert(PlatformBoards.encode("A & B = C? | D") == "A__B__C__D")
end)
T.finish()
