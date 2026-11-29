-- Map Index: finding the schematic and the station of a track, which can be on more than one schematic.
local T = dofile("tests/helper.lua")
local MapIndex = require("lua.MapIndex")

-- The tracks `D1` and `ItA` are where the station Kotuń meets the line to Siedlce: they are on both schematics,
-- but `D1` belongs to the station, and `ItA` has a shunting target, only on the line schematic, which comes second in the list.
local schematics = {
	Kot = {index = {stations = {["Kotuń"] = true}, getTrack = function(_, id)
		return ({Kot_It1 = {stationID = "Kotuń", shuntTarget = {}}, D1 = {}, ItA = {}})[id]
	end}},
	["Kot-Sdl"] = {index = {stations = {}, getTrack = function(_, id)
		return ({D1 = {stationID = "Kotuń"}, ItA = {shuntTarget = {}}, line = {}})[id]
	end}},
}
_Obj = {
	getSchematicList = function() return {"Kot", "Kot-Sdl"} end,
	assertGetSchematic = function(_, id) return assert(schematics[id]) end,
}
local index = MapIndex()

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

T.finish()
