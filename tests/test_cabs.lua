-- The driver's cabs (`dynobj_getcabs`): the cab the driver sits in tells the direction of a train, a train goes the other way only where a cab
-- leads it, and its driver changes the cab before the route behind it is set.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")

-- Tracks T1, T2, T3 going east.
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 3, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T1"},
		["2,1"] = {id = "track-", trackID = "T2"},
		["3,1"] = {id = "track-", trackID = "T3"},
	}},
}}
local projectPath = os.tmpname() .. ".json"
local file = assert(io.open(projectPath, "wb"))
file:write(json.encode(project))
file:close()

local live = session.startLive(projectPath, "test", 1)
live.sim.tellConsists()
live.sim.tellCabs()
live.tick()
local tracker = _Obj.trainTracker
local function names(id)
	local list = {}
	for _, entry in ipairs(tracker:getConsist(id) or {}) do
		table.insert(list, tostring(entry.vehicle) .. (entry.reversed and "<" or ""))
	end
	return table.concat(list, ",")
end
local function place(trackID, vehicle)
	live.fire(trackID:lower() .. ":inc", vehicle)
	live.fire(trackID:lower() .. ":busy", vehicle)
end

-- A unit of two cars, b turned the other way: a(0 1)-(1 b 0), each with a cab at its front end, the driver in the cab of a.
-- a stands on T2 and b on T1.
live.setName("a", "EMU1")
live.setName("b", false)
live.setVehicleData("a", 20, "ElectricSeriesMotor")
live.setVehicleData("b", 20, "None")
live.setCabs("a", true, false, 0)
live.setCabs("b", true, false, nil)
live.couple("a", 1, "b", 1, 31)
live.couple("a", 0)
live.couple("b", 0)
place("T2", "a")
place("T1", "b")
live.tick()

T.test("the direction of a standing train is found by the cab of its driver, and its consist starts at the front", function()
	local head = assert(tracker:getHead("EMU1"))
	assert(head.track == "T2" and head.from == "T1", tostring(head.track) .. " from " .. tostring(head.from))
	assert(names("EMU1") == "a,b<", names("EMU1"))
end)

T.test("a unit with a cab at its rear end can go the other way, its driver going to another vehicle", function()
	assert(tracker:canReverse("EMU1") == true)
	assert(tracker:changesCabWithinVehicle("EMU1") == false)
end)

T.test("the driver gone to the cab at the other end turns the front of the train around, and the consist follows it", function()
	-- The driver has gone to the cab of b.
	live.setName("a", false)
	live.setName("b", "EMU1")
	live.setCabs("a", true, false, nil)
	live.setCabs("b", true, false, 0)
	live.tick()
	assert(names("EMU1") == "b,a<", names("EMU1"))
	local head = assert(tracker:getHead("EMU1"))
	assert(head.track == "T1" and head.from == "T2", tostring(head.track) .. " from " .. tostring(head.from))
end)

-- A locomotive hauling a car without a cab, then pushing it: l(0 1)-(0 c 1), the driver in the front cab of l.
live.setName("l", "TMS1")
live.setName("c", false)
live.setVehicleData("l", 16, "DieselEngine")
live.setVehicleData("c", 20, "None")
live.setCabs("l", true, true, 0)
live.setCabs("c", false, false, nil)
live.couple("l", 1, "c", 0, 3)
live.couple("l", 0)
live.couple("c", 1)
place("T3", "l")
live.fire("t2:inc", "c")
live.tick()

T.test("a train with a car without a cab at its rear end cannot go the other way", function()
	assert(names("TMS1") == "l,c", names("TMS1"))
	assert(tracker:canReverse("TMS1") == false)
end)

T.test("a passenger car with the cabs of its views at its rear end cannot lead the train the other way, but a control car can", function()
	-- The car c has cabs as its .mmd defines them for the views of the passengers, but no drive, and no control in its coupling.
	live.setCabs("c", true, true, nil)
	live.couple("l", 1, "c", 0, 115)
	live.tick()
	assert(names("TMS1") == "l,c", names("TMS1"))
	assert(tracker:canReverse("TMS1") == false, "a passenger car: the locomotive runs around")
	-- Coupled with the control: a control car.
	live.couple("l", 1, "c", 0, 115 + 4)
	live.tick()
	assert(tracker:canReverse("TMS1") == true, "a control car")
	live.setCabs("c", false, false, nil)
	live.couple("l", 1, "c", 0, 3)
	live.tick()
end)

T.test("a locomotive at the rear end of its train leads it the other way, its driver changing the cab within it", function()
	live.setCabs("l", true, true, 1)
	live.tick()
	assert(names("TMS1") == "c<,l<", names("TMS1"))
	local head = assert(tracker:getHead("TMS1"))
	assert(head.track == "T2" and head.from == "T3", "the front turned around: " .. tostring(head.track) .. " from " .. tostring(head.from))
	assert(tracker:canReverse("TMS1") == true and tracker:changesCabWithinVehicle("TMS1") == true)
end)

T.test("a train which has moved the other way before its cab change is seen keeps the front it has moved to", function()
	-- The driver goes back to the front cab, and the train has gone east already before its consist is read again.
	live.setCabs("l", true, true, 0)
	tracker:setHead("TMS1", _Obj:assertGetTrack("T3"), "T2")
	live.tick()
	local head = assert(tracker:getHead("TMS1"))
	assert(head.track == "T3" and head.from == "T2", "not turned around again: " .. tostring(head.track) .. " from " .. tostring(head.from))
	assert(names("TMS1") == "l,c", names("TMS1"))
end)

T.test("a train whose front has moved the other way, read before its cab change is seen, is not turned around again", function()
	-- The train goes west already, its consist read again before the driver is seen in the rear cab.
	tracker:setHead("TMS1", _Obj:assertGetTrack("T2"), "T3")
	live.tick()
	assert(names("TMS1") == "l,c", names("TMS1"))
	live.setCabs("l", true, true, 1)
	live.tick()
	assert(names("TMS1") == "c<,l<", names("TMS1"))
	local head = assert(tracker:getHead("TMS1"))
	assert(head.track == "T2" and head.from == "T3", "not turned around again: " .. tostring(head.track) .. " from " .. tostring(head.from))
end)

T.finish()
