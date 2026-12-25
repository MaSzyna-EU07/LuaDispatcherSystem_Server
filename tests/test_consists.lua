-- A simulator which tells the couplers, the lengths and the kinds of drive of the vehicles (`dynobj_getcoupler` and the rest):
-- the server knows the consist of a train in its order, its length and whether it is electric, finds the train of a car standing alone
-- on a track, tells the client the consist, and the session is replayed the same.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")
local dsl = require("tools.lib.dsl")
local Protocol = require("lua.core.Protocol")
local PathMode = require("lua.core.Enums.PathMode")
local Op = Protocol.Op

-- Station ST, going east: T1, then S_A into T2, which has no overhead line, then T3.
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 4, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T1"},
		["2,1"] = {id = "semaphore3", trackID = "T2", semaphoreID = "S_A", semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "T2", electrified = false},
		["4,1"] = {id = "track-", trackID = "T3", trainTarget = true},
	}},
}}
local function writeFile(path, data)
	local file = assert(io.open(path, "wb"))
	file:write(data)
	file:close()
end
local projectPath = os.tmpname() .. ".json"
writeFile(projectPath, json.encode(project))

local live = session.startLive(projectPath, "test", 1)
live.sim.tellConsists()
live.tick()
-- The locomotive with the driver of TMS1 and two cars, the second one turned the other way: loco(0 1)-(0 car1 1)-(1 car2 0).
live.setName("loco", "TMS1")
live.setName("car1", false)
live.setName("car2", false)
live.setVehicleData("loco", 16.5, "ElectricSeriesMotor")
live.setVehicleData("car1", 24.5, "None")
live.setVehicleData("car2", 24.5, "None")
live.couple("loco", 1, "car1", 0, 99)
live.couple("car1", 1, "car2", 1, 115)
live.couple("loco", 0)
live.couple("car2", 0)
for _, vehicle in ipairs({"loco", "car1", "car2"}) do
	live.fire("t2:inc", vehicle)
end
live.fire("t2:busy", "loco")
live.tick()

local tracker = _Obj.trainTracker
local function names(consist)
	local list = {}
	for _, entry in ipairs(consist or {}) do
		table.insert(list, tostring(entry.vehicle) .. (entry.reversed and "<" or ""))
	end
	return table.concat(list, ",")
end

T.test("the consist is read from the couplers in its order, with the vehicles turned the other way, its length and its drive", function()
	assert(names(tracker:getConsist("TMS1")) == "loco,car1,car2<", names(tracker:getConsist("TMS1")))
	assert(tracker:getLength("TMS1") == 65.5, tostring(tracker:getLength("TMS1")))
	assert(tracker:isElectric("TMS1") == true)
	assert(tracker:getDriverCouplings("TMS1") == 99)
end)

T.test("a train whose driver has dropped its name after the end of its timetable is still known by them, until they get another one", function()
	live.setName("loco", "none")
	_Ticks = _Ticks + 1
	assert(names(tracker:getConsist("TMS1")) == "loco,car1,car2<" and tracker:getLength("TMS1") == 65.5 and tracker:isElectric("TMS1"), names(tracker:getConsist("TMS1")))
	-- The tracks are not followed without the name, but the driver is still asked whether they stand.
	local api = _API
	_API = setmetatable({canReadVelocity = function() return true end, vehicleIsStanding = function() return true end}, {__index = api})
	local getTracks = tracker.getTracks
	tracker.getTracks = function() return {} end
	local stood, driver = tracker:hasStood("TMS1", "T3", 0), tracker:findNamelessDriver("TMS1")
	tracker.getTracks = getTracks
	_API = api
	tracker.standing = {}
	assert(stood and tostring(driver) == "loco", tostring(driver))
	-- The driver goes to the other end of the train.
	live.setName("loco", false)
	live.setName("car2", "none")
	_Ticks = _Ticks + 1
	assert(tracker:getLength("TMS1") == 65.5, tostring(tracker:getLength("TMS1")))
	live.setName("car2", false)
	live.setName("loco", "TMS2")
	_Ticks = _Ticks + 1
	assert(tracker:getConsist("TMS1") == nil and tracker:getLength("TMS1") == nil)
	live.setName("loco", "TMS1")
	_Ticks = _Ticks + 1
	assert(tracker:getLength("TMS1") == 65.5)
end)

T.test("a train asked about by its dispatcher alone has stood, however long the time between two ticks of the dispatcher is", function()
	-- The longest time between two ticks, as the dispatcher asks the simulator for.
	local createLoopEvent, createCallback = _CreateLoopEvent, _CreateCallback
	local longest = nil
	---@diagnostic disable-next-line: duplicate-set-field
	_CreateLoopEvent = function(_, _, delay, randomDelay) longest = delay + (randomDelay or 0) end
	---@diagnostic disable-next-line: duplicate-set-field
	_CreateCallback = function() end
	require("lua.Dispatcher.Dispatcher")({shortcut = "X"})
	_CreateLoopEvent, _CreateCallback = createLoopEvent, createCallback
	assert(longest and longest >= 5, tostring(longest))
	local api, ticks, standing = _API, _Ticks, true
	_API = setmetatable({canReadVelocity = function() return true end, vehicleIsStanding = function() return standing end}, {__index = api})
	local function ask(after)
		_Ticks = _Ticks + after
		return tracker:hasStood("TMS1", nil, 5)
	end
	local first, second = ask(0), ask(longest)
	standing = false
	local moving = ask(1)
	standing = true
	local stopped, stood = ask(1), ask(5)
	-- Not asked for long: it may have gone somewhere meanwhile.
	local forgotten = ask(10 * longest)
	_API, _Ticks = api, ticks
	tracker.standing = {}
	assert(not first and second, "stood between two ticks of the dispatcher")
	assert(not moving and not stopped and stood, "counted anew after it has moved")
	assert(not forgotten, "counted anew after a long time without a question")
end)

T.test("an electric train gets no route over a track without the overhead line", function()
	local station = _Obj:assertGetSchematic("ST")
	assert(station:pathfind("T1", "T3", PathMode.TRAIN, true) ~= nil, "a train which is not electric")
	assert(station:pathfind("T1", "T3", PathMode.TRAIN, true, nil, nil, true) == nil, "an electric train")
	-- Planned the same way, so that no plan leads where its route cannot go.
	assert(not station:canReach("T1", "T3", PathMode.TRAIN, true, nil, nil, true), "an electric train cannot reach it")
	assert(station:canReach("T1", "T3", PathMode.TRAIN, true), "a train which is not electric can")
	local tiles = {station.index:getTrack("T1").tiles[1], station.index:getTrack("T3").tiles[1]}
	assert(not station:doesPathExist(tiles, PathMode.TRAIN, nil, nil, true) and station:doesPathExist(tiles, PathMode.TRAIN))
end)

T.test("a car standing alone on a track is known to be a part of its train by the couplers", function()
	live.fire("t3:inc", "car2")
	live.fire("t3:busy", "car2")
	live.fire("t2:dec", "car2")
	assert(table.concat(tracker:getTrainsOnTrack(_Obj:assertGetTrack("T3")), ",") == "TMS1")
end)

T.test("the couplings left while the locomotive is being uncoupled do not count", function()
	-- The air pipe and the rest are off already, the coupler is not yet.
	live.couple("loco", 1, "car1", 0, 1)
	live.tick()
	assert(names(tracker:getConsist("TMS1")) == "loco,car1,car2<", names(tracker:getConsist("TMS1")))
	assert(tracker:getDriverCouplings("TMS1") == 99, tostring(tracker:getDriverCouplings("TMS1")))
end)

T.test("the couplings of the locomotive are remembered after it has been uncoupled", function()
	live.couple("loco", 1)
	live.tick()
	assert(names(tracker:getConsist("TMS1")) == "loco", names(tracker:getConsist("TMS1")))
	assert(tracker:getDriverCouplings("TMS1") == 99)
	assert(tracker:getLength("TMS1") == 16.5)
end)

local data = live.getLog()

T.test("the couplings of a locomotive coupled again count anew, also when they are fewer than before", function()
	live.couple("loco", 1, "car1", 0, 1)
	live.tick()
	assert(tracker:getDriverCouplings("TMS1") == 1, tostring(tracker:getDriverCouplings("TMS1")))
	live.couple("loco", 1, "car1", 0, 3)
	live.tick()
	assert(tracker:getDriverCouplings("TMS1") == 3, "the air pipe is coupled after the coupler: " .. tostring(tracker:getDriverCouplings("TMS1")))
end)

T.test("the log file holds the answers of the simulator and the consists told to the client", function()
	local counts, consists = {}, {}
	for i, message in ipairs(dsl.parse(data)) do
		counts[message.op] = (counts[message.op] or 0) + 1
		if message.op == Op.SET_TRAIN_CONSIST then
			table.insert(consists, message[2] .. "/" .. message[3])
		end
	end
	assert(counts[Op.SIM_VEHICLE_DATA] == 3, "the data of each vehicle once: " .. tostring(counts[Op.SIM_VEHICLE_DATA]))
	assert((counts[Op.SIM_VEHICLE_COUPLER] or 0) >= 4, "the couplers")
	assert(consists[1] == "1,2,-3/65.5" and consists[#consists] == "1/16.5", table.concat(consists, " "))
end)

T.test("the replay of the session reads the couplers too, and is the same", function()
	local dslPath = os.tmpname() .. "-test@consists.dsl"
	writeFile(dslPath, data)
	local pipe = assert(io.popen(string.format('luajit tools/replays/session.lua "%s" 2>&1', dslPath)))
	local text = pipe:read("*a")
	pipe:close()
	assert(text:find("differing: 0", 1, true), text)
end)

T.finish()
