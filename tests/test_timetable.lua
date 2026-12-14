-- Timetables: the shared core class, the server class and placing the start time on the right simulation day.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Com = T.noop()
local Time = require("lua.core.Time")
local Timetable = require("lua.core.Timetable")
local State = require("lua.core.Enums.TimetableStopState")
local ServerTimetable = require("lua.Traffic.ServerTimetable")

local stateNames = {[State.PENDING] = "PENDING", [State.CURRENT] = "CURRENT", [State.SERVED] = "SERVED", [State.SKIPPED] = "SKIPPED"}
local function states(t)
	local r = {}
	for i = 1, #t.stations do r[i] = stateNames[t:getStopState(i)] end
	return table.concat(r, " ")
end

T.test("empty timetable", function()
	local t = Timetable("X1")
	assert(not t:hasStations() and not t:isFinished() and t.currentStation == 1)
end)

T.test("stop states through a journey", function()
	local t = Timetable("X1")
	t:setHeader("ROJ", nil, "L1")
	for i, name in ipairs({"A", "B", "C", "D"}) do t:setStop(i, {name = name}) end
	assert(t:getFirstStationName() == "A" and t:getFinalStationName() == "D")
	assert(states(t) == "CURRENT PENDING PENDING PENDING", "before departure: " .. states(t))
	t:setStopProgress(1, nil, Time.hm(10, 0)); t:setCurrentStation(2)
	assert(states(t) == "SERVED PENDING PENDING PENDING", "heading to B: " .. states(t))
	t:setStopProgress(2, Time.hm(10, 5), nil)
	assert(states(t) == "SERVED CURRENT PENDING PENDING", "at B: " .. states(t))
	t:setStopProgress(2, Time.hm(10, 5), Time.hm(10, 6)); t:setCurrentStation(4); t:setStopProgress(4, Time.hm(10, 20), nil)
	assert(states(t) == "SERVED SERVED SKIPPED CURRENT", "final: " .. states(t))
	assert(t:isFinished())
end)

T.test("new header resets stops and progress; unknown stop progress is ignored", function()
	local t = Timetable("X1")
	t:setHeader("ROJ"); t:setStop(1, {name = "A"}); t:setCurrentStation(1)
	t:setStopProgress(9, Time.hm(1, 1), nil)
	assert(#t.stations == 1)
	t:setHeader("ROJ")
	assert(not t:hasStations() and t.currentStation == 1)
end)

T.test("priority comes from the category, or the first letter of the number if the category is not known", function()
	local function priority(id, category)
		local t = Timetable(id)
		t:setHeader(category)
		return t:getPriority()
	end
	assert(priority("X1", "EIC") == 3 and priority("X1", "tlk") == 3 and priority("X1", "OS") == 2)
	assert(priority("EIE1151", nil) == 3 and priority("ROJ1", "XYZ") == 2 and priority("TMS1", nil) == 1)
	assert(Timetable("ROJ1"):isRegional() and not Timetable("EIE1151"):isRegional() and not Timetable("TMS1"):isRegional(), "the regional trains")
end)

T.test("maximum speed is the last one up to the current station, else the next one, else a default", function()
	local t = Timetable("TMS1")
	for i, speed in ipairs({70, false, 90, false}) do t:setStop(i, {name = "S" .. i, speed = speed or nil}) end
	t:setCurrentStation(2)
	assert(t:getMaxSpeed() == 70)
	t:setCurrentStation(4)
	assert(t:getMaxSpeed() == 90)
	t.stations[1].speed = nil
	t:setCurrentStation(2)
	assert(t:getMaxSpeed() == 90, "the next one")
	assert(Timetable("TMS2"):getMaxSpeed() == Timetable.DEFAULT_SPEEDS[1] and Timetable("EIC1"):getMaxSpeed() == Timetable.DEFAULT_SPEEDS[3])
	assert(t:getRunningTime(45) == 1800, "45 km at 90 km/h")
end)

T.test("stopping time counts the stations not left yet, and only the time left at the current one", function()
	local t = Timetable("X1")
	t:setStop(1, {name = "A", arrival = Time.hm(10, 0), departure = Time.hm(10, 2), departureAct = Time.hm(10, 2)})
	t:setStop(2, {name = "B", arrival = Time.hm(10, 10), departure = Time.hm(10, 15), arrivalAct = Time.hm(10, 10)})
	t:setStop(3, {name = "C", arrival = Time.hm(10, 20), departure = Time.hm(10, 23)})
	t:setStop(4, {name = "D", arrival = Time.hm(10, 30)})
	local all = {A = true, B = true, C = true, D = true}
	assert(t:getStoppingTime(all, Time.hm(10, 12)) == 3 * 60 + 3 * 60, "2 minutes left at B, 3 at C")
	assert(t:getStoppingTime({C = true}, Time.hm(10, 12)) == 3 * 60)
	assert(t:getStoppingTime(all, Time.hm(10, 16)) == 3 * 60, "late at B")
end)

T.test("ServerTimetable builds the stops and inherits the core methods", function()
	-- Before the time is first read from the simulator.
	---@diagnostic disable-next-line: assign-type-mismatch
	_CurrentTime = nil
	local st = ServerTimetable("ROJ1", {category = "ROJ", stations = {{name = "Siedlce", stopTime = 1}, {name = "Kotuń", travelTime = 5}}}, "10:30")
	assert(getmetatable(ServerTimetable) == Timetable and st.getStopState == Timetable.getStopState)
	assert(st:getFinalStationName() == "Kotuń" and st.category == "ROJ")
	assert(st.stations[1].arrival == Time.hm(10, 30) and st.stations[1].departure == Time.hm(10, 31))
	assert(st.stations[2].arrival == Time.hm(10, 36) and st.stations[2].departure == nil)
	assert(st:generateSimText():find("Siedlce", 1, true))
end)

T.test("the stations where the way of the train leads back are marked with @ in the timetable for the simulator", function()
	_CurrentTime = Time.hm(10, 0)
	local TrainWays = require("lua.core.TrainWays")
	local getReversalStops = TrainWays.getReversalStops
	---@diagnostic disable-next-line: duplicate-set-field
	TrainWays.getReversalStops = function() return {[2] = true} end
	local st = ServerTimetable("TME3", {stations = {{name = "A", stopTime = 1}, {name = "B", travelTime = 5, stopTime = 10}, {name = "A", travelTime = 5}}}, "10:30")
	assert(not st:generateSimText():find("@", 1, true) and not st:hasRunAroundAt(2), "not before they are found")
	st:markReversals()
	TrainWays.getReversalStops = getReversalStops
	assert(not st:generateSimText():find("@", 1, true) and not st:hasRunAroundAt(2) and st:hasReversalsToGive(), "not before they are given")
	st.reversalsGiven = true
	local _, marks = st:generateSimText():gsub("po,@", "")
	assert(marks == 1 and st:hasRunAroundAt(2) and not st:hasRunAroundAt(1) and not st:hasReversalsToGive(), st:generateSimText())
	st.markedFrom = 3
	assert(not st:generateSimText():find("@", 1, true) and st:hasRunAroundAt(2), "none before the first station with its mark")
end)

T.test("timetable issued after midnight has its times on day 1", function()
	_CurrentTime = Time.dhms(1, 0, 10, 0)
	local st = ServerTimetable("ROJ2", {stations = {{name = "A", stopTime = 1}, {name = "B", travelTime = 5}}}, "00:40")
	assert(st.stations[1].arrival.d == 1 and st.stations[1].arrival.h == 0 and st.stations[1].arrival.m == 40)
	_CurrentTime = Time.dhms(1, 0, 46, 0)
	assert((_CurrentTime - st.stations[2].arrival):getInt() == 0, "arriving on time must give no delay")
end)

T.finish()
