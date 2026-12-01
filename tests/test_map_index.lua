-- Map Index: finding the schematic and the station of a track, which can be on more than one schematic.
local T = dofile("tests/helper.lua")
_Log = {write = function() end}
local MapIndex = require("lua.MapIndex")

-- The tracks `D1` and `ItA` are where the station Kotuń meets the line to Siedlce: they are on both schematics,
-- but `D1` belongs to the station, and `ItA` has a shunting target, only on the line schematic, which comes second in the list.
local schematics = {
	Kot = {index = {
		stations = {["Kotuń"] = {}}, boundaries = {}, exits = {},
		tracks = {Kot_It1 = {stationID = "Kotuń", shuntTarget = {}}, D1 = {}, ItA = {}},
	}},
	["Kot-Sdl"] = {index = {
		stations = {}, boundaries = {}, exits = {},
		tracks = {D1 = {stationID = "Kotuń"}, ItA = {shuntTarget = {}}, line = {}},
	}},
}
local list = {"Kot", "Kot-Sdl"}
_Obj = {
	getSchematicList = function() return list end,
	assertGetSchematic = function(_, id) return assert(schematics[id]) end,
}
local index = MapIndex()
index:generate()

T.test("the shunting schematic of a track is the one where it has a shunting target", function()
	assert(index:getShuntingSchematicForTrack("Kot_It1") == schematics.Kot)
	assert(index:getShuntingSchematicForTrack("ItA") == schematics["Kot-Sdl"], "the track has a shunting target only on the second schematic")
	assert(index:getShuntingSchematicForTrack("D1") == nil)
	assert(index:getShuntingSchematicForTrack("nowhere") == nil)
end)

T.test("the station of a track is found on any schematic it is on", function()
	assert(index:getStationForTrack("Kot_It1") == "Kotuń")
	assert(index:getStationForTrack("D1") == "Kotuń", "the track belongs to the station only on the second schematic")
	assert(index:getStationForTrack("line") == nil)
	assert(index:getStationForTrack("nowhere") == nil)
end)

T.test("the schematic of a station", function()
	assert(index:getSchematicForStation("Kotuń") == schematics.Kot)
	assert(index:getSchematicForStation("Siedlce") == nil)
end)

T.test("the index is not recalculated until it is generated again, and then nothing old is left", function()
	-- The station Kotuń is moved to the line schematic, e.g. after a reload.
	schematics.Kot.index.stations = {}
	schematics.Kot.index.tracks = {}
	schematics["Kot-Sdl"].index.stations = {["Kotuń"] = {}}
	assert(index:getSchematicForStation("Kotuń") == schematics.Kot and index:getStationForTrack("Kot_It1") == "Kotuń")
	index:generate()
	assert(index:getSchematicForStation("Kotuń") == schematics["Kot-Sdl"] and index:getStationForTrack("Kot_It1") == nil)
	-- A schematic which has not been indexed yet is skipped.
	list = {"Kot", "New"}
	schematics.New = {}
	index:generate()
	assert(index:getSchematicForStation("Kotuń") == nil and index:getStationForTrack("D1") == nil)
end)

T.finish()
