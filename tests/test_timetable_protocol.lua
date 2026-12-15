-- Timetable protocol: the exact bytes of the timetable messages (opcodes 0xF7, 0x30-0x34).
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
_Com = require("lua.Communication.Communication")()
local Timetable = require("lua.Traffic.ServerTimetable")

local out = ""
_Com.send = function(_, s) out = out .. s end
local function take()
	local t = {}
	for i = 1, #out do
		local c = out:byte(i)
		table.insert(t, string.format("%02X", c))
	end
	out = ""
	return table.concat(t, " ")
end
-- Builds the expected dump: numbers are bytes, strings are text with a null terminator.
local function exp(...)
	local t = {}
	for _, v in ipairs({...}) do
		if type(v) == "number" then
			table.insert(t, string.format("%02X", v))
		else
			for i = 1, #v do
				local c = v:byte(i)
				table.insert(t, string.format("%02X", c))
			end
			table.insert(t, "00")
		end
	end
	return table.concat(t, " ")
end

local function check(name, got, expected)
	T.test(name, function()
		assert(got == expected, "expected: " .. expected .. "\n       got:      " .. got)
	end)
end
local function bytes(t) return table.concat({string.format("%02X %02X %02X", t[1], t[2], t[3])}) end

-- Time encoding
check("time nil", bytes(_Com:timeToBytes(nil)), "FF FF FF")
check("time 10:30", bytes(_Com:timeToBytes(Time.hm(10, 30))), "00 93 A8")
check("time day 1 00:00", bytes(_Com:timeToBytes(Time.dhms(1, 0, 0, 0))), "01 51 80")
check("time fraction dropped", bytes(_Com:timeToBytes(Time.hms(0, 0, 5.9))), "00 00 05")
check("time negative", bytes(_Com:timeToBytes(Time.dhms(-1, 0, 0, 0))), "FF FF FF")

-- Timetable creation
local data = {category = "ROJ", stations = {
	{name = "Siedlce", track = "1", stopTime = 1},
	{name = "Kotuń", travelTime = 5, km = 12.345, speed = 100, tracks = 1},
}}
local tt = Timetable("ROJ1", data, "10:30")
check("new timetable", take(), exp(
	0xF7, "ROJ1",
	0x30, 0x00, 0x01, "ROJ", "", "", 0x02,
	0x31, 0x00, 0x01, 0x01, "Siedlce", "1", 0x00, 0x93, 0xA8, 0x00, 0x93, 0xA8, 0x00, "", 0x00,
	0x31, 0x00, 0x01, 0x02, "Kotuń", "", 0x00, 0x94, 0xD4, 0xFF, 0xFF, 0xFF, 0x64, "12.345", 0x01,
	0x33, 0x00, 0x01, 0x01
))

-- Progress
local stationTracks = {st_kotun = "Kotuń"}
_Obj = {
	getSchematicList = function() return {"S"} end,
	assertGetSchematic = function() return {index = {getTrack = function(_, id) return stationTracks[id] and {stationID = stationTracks[id]} or {} end}} end,
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end,
}
-- The line tracks are not on the schematic of the stations.
_MapIndex = {getSchematicForStation = function() return {index = {getTrack = function() return nil end}} end, getStationForTrack = function(_, id) return stationTracks[id] end}
_CurrentTime = Time.hm(10, 32)
tt:onFrontEntered("line1") -- leaves the first station
check("departure from the first stop", take(), exp(0x32, 0x00, 0x01, 0x01, 0xFF, 0xFF, 0xFF, 0x00, 0x94, 0x20, 0x33, 0x00, 0x01, 0x02))
tt:onFrontEntered("line2") -- nothing changes
check("no changes, nothing sent", take(), "")
_CurrentTime = Time.hm(10, 37)
tt:onFrontEntered("st_kotun") -- arrives at the final stop
check("arrival at the final stop", take(), exp(0x32, 0x00, 0x01, 0x02, 0x00, 0x95, 0x4C, 0xFF, 0xFF, 0xFF))

-- Re-issued timetable keeps its ID and resets the stops
Timetable("ROJ1", data, "11:00")
local reissued = take()
check("re-issued timetable is not registered again", reissued:sub(1, 8), "30 00 01")

-- Vehicle timetable
_Com:initVehicle("veh1")
take()
_Com:setVehicleTimetable("veh1", "ROJ1")
check("vehicle gets a known timetable", take(), exp(0x34, 0x00, 0x01, 0x00, 0x01))
_Com:setVehicleTimetable("veh1", "ROJ1")
check("same timetable is not sent again", take(), "")
_Com:setVehicleTimetable("veh1", "SCN7")
check("unknown timetable is registered by name", take(), exp(0xF7, "SCN7", 0x34, 0x00, 0x01, 0x00, 0x02))
_Com:setVehicleTimetable("veh1", nil)
check("vehicle without a timetable", take(), exp(0x34, 0x00, 0x01, 0x00, 0x00))

T.finish()
