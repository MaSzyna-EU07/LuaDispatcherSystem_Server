-- Departures: a locomotive moving away from its train does not mark one, the departure time is when the front has left the station track.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")

_Com = T.noop()
_API = setmetatable({}, {__index = function() return function() end end})
local Track = require("lua.Devices.Track")
local ServerTimetable = require("lua.Traffic.ServerTimetable")

-- Station X on schematic ST: platform track pX, the switches sw and a siding sd. Line schematic LN: tracks l1 and l2,
-- with two stops W1 (track w1) and W2 (track w2). Station Y on schematic SY: platform track pY.
local schematicTracks = {
	ST = {pX = "X", sw = false, sd = false},
	LN = {l1 = false, l2 = false, w1 = "W1", w2 = "W2"},
	SY = {pY = "Y"},
}
local schematics = {}
for id, trackList in pairs(schematicTracks) do
	schematics[id] = {index = {getTrack = function(_, trackID)
		local station = trackList[trackID]
		if station == nil then return nil end
		return {stationID = station or nil}
	end}}
end
local stationSchematics = {X = "ST", W1 = "LN", W2 = "LN", Y = "SY"}
local tracks, timetables = {}, {}
_Obj = {
	getSchematicList = function() return {"LN", "ST", "SY"} end,
	assertGetSchematic = function(_, id) return schematics[id] end,
	getTrack = function(_, id) return tracks[id] end,
	getTimetable = function(_, id) return timetables[id] end,
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end,
	trainTracker = T.noop(),
	onTrackBusy = function() end, onTrackFree = function() end,
}
-- A track belongs to the station of the first schematic in the list where it belongs to one.
_MapIndex = {
	getSchematicForStation = function(_, name) return schematics[stationSchematics[name]] end,
	getStationForTrack = function(_, trackID)
		for _, id in ipairs(_Obj:getSchematicList()) do
			if schematicTracks[id][trackID] then
				return schematicTracks[id][trackID]
			end
		end
	end,
}

local function reset()
	for _, trackList in pairs(schematicTracks) do
		for id in pairs(trackList) do tracks[id] = Track(id) end
	end
end
---Creates a timetable through the given stations, each with a 5 minute stop.
local function timetable(id, stations)
	_CurrentTime = Time.hm(10, 0)
	local data = {category = "ROJ", stations = {}}
	for i, name in ipairs(stations) do
		table.insert(data.stations, {name = name, travelTime = i > 1 and 10 or nil, stopTime = 5})
	end
	local t = ServerTimetable(id, data, "10:00")
	timetables[id] = t
	return t
end
---The front of the train enters the given track at the given time.
local function enter(t, trackID, h, m)
	_CurrentTime = Time.hm(h, m)
	tracks[trackID].occupied = true
	t:onFrontEntered(trackID)
end
---The given track is freed at the given time.
local function free(trackID, h, m)
	_CurrentTime = Time.hm(h, m)
	tracks[trackID]:free()
end
local function departure(t, i) return t.stations[i].departureAct and t.stations[i].departureAct:str() or "-" end

T.test("a locomotive change does not mark a departure, the actual departure keeps its time", function()
	reset()
	local t = timetable("R1", {"X", "Y"})
	enter(t, "pX", 10, 0)
	-- The locomotive moves away to the siding, and even to the line, while the cars stay at the platform.
	enter(t, "sw", 10, 2)
	enter(t, "sd", 10, 3)
	enter(t, "l1", 10, 4)
	assert(departure(t, 1) == "-" and t.currentStation == 1, "no departure while the cars are at the platform")
	-- It comes back to the train: the arrival stays.
	enter(t, "sw", 10, 6)
	enter(t, "pX", 10, 7)
	assert(t.departureCandidate == nil and t.stations[1].arrivalAct == Time.hm(10, 0))
	-- The train departs, and its rear leaves the platform after its front has left the station: a long train.
	enter(t, "sw", 10, 10)
	free("pX", 10, 11)
	enter(t, "l1", 10, 12)
	assert(departure(t, 1) == "10:10" and t.currentStation == 2, departure(t, 1))
end)

T.test("a long train: the departure is confirmed once its rear has left the platform", function()
	reset()
	local t = timetable("R2", {"X", "Y"})
	enter(t, "pX", 10, 0)
	enter(t, "sw", 10, 5)
	enter(t, "l1", 10, 6)
	assert(departure(t, 1) == "-")
	free("pX", 10, 7)
	assert(departure(t, 1) == "10:05" and t.currentStation == 2, departure(t, 1))
end)

T.test("another train entering the platform after the rear has left does not hold the departure", function()
	reset()
	local t = timetable("R3", {"X", "Y"})
	enter(t, "pX", 10, 0)
	enter(t, "sw", 10, 5)
	free("pX", 10, 6)
	tracks.pX.occupied = true -- another train
	enter(t, "l1", 10, 7)
	assert(departure(t, 1) == "10:05", departure(t, 1))
end)

T.test("a split train: arriving at the next station confirms the departure", function()
	reset()
	local t = timetable("R4", {"X", "Y"})
	enter(t, "pX", 10, 0)
	enter(t, "sw", 10, 5)
	enter(t, "l1", 10, 6)
	-- Some cars stay at the platform for good.
	enter(t, "pY", 10, 15)
	assert(departure(t, 1) == "10:05" and t.currentStation == 2 and t.stations[2].arrivalAct == Time.hm(10, 15))
	assert(t.departureCandidate == nil)
end)

T.test("two stops on one schematic: arriving at the next one confirms the departure", function()
	reset()
	local t = timetable("R5", {"W1", "W2"})
	enter(t, "w1", 10, 0)
	enter(t, "l1", 10, 5)
	free("w1", 10, 6)
	assert(departure(t, 1) == "-", "the front is still on the schematic of the stop")
	enter(t, "w2", 10, 9)
	assert(departure(t, 1) == "10:05" and t.stations[2].arrivalAct == Time.hm(10, 9))
end)

T.test("the first station of a train placed there departs as usual", function()
	reset()
	local t = timetable("R6", {"X", "Y"})
	-- No track of the station is known: the train has not entered one.
	enter(t, "sw", 10, 5)
	enter(t, "l1", 10, 6)
	assert(departure(t, 1) == "10:05", departure(t, 1))
end)

T.test("a timetable issued again ignores the departure of the old one", function()
	reset()
	local old = timetable("R7", {"X", "Y"})
	enter(old, "pX", 10, 0)
	enter(old, "sw", 10, 5)
	enter(old, "l1", 10, 6)
	timetable("R7", {"X", "Y"})
	free("pX", 10, 7)
	assert(departure(old, 1) == "-")
end)

T.test("a timetable issued again stops the old one from listening to the freed track", function()
	reset()
	local old = timetable("R9", {"X", "Y"})
	enter(old, "pX", 10, 0)
	enter(old, "sw", 10, 5)
	enter(old, "l1", 10, 6)
	timetable("R9", {"X", "Y"})
	free("pX", 10, 7)
	local listening = 0
	for _, entry in ipairs(tracks.pX.monitoring.actions.free or {}) do
		if entry.params[1] == old then
			listening = listening + 1
		end
	end
	assert(listening == 0, "the old timetable still listens")
end)

T.test("other listeners of the freed track are still called", function()
	reset()
	local t = timetable("R8", {"X", "Y"})
	local called = 0
	enter(t, "pX", 10, 0)
	enter(t, "sw", 10, 5)
	enter(t, "l1", 10, 6)
	tracks.pX:monitor("free", function() called = called + 1 end)
	free("pX", 10, 7)
	assert(departure(t, 1) == "10:05" and called == 1, "listeners after the one unsubscribing must not be skipped")
end)

T.finish()
