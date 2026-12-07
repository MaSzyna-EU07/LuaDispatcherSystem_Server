-- The consist of a train starts at its front in the direction it goes, when that is known: a locomotive pushing its car has the car first.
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
live.tick()
-- The locomotive of TMS2 with its car coupled to its rear end: loco(0 1)-(0 car 1).
live.setName("loco", "TMS2")
live.setName("car", false)
live.setVehicleData("loco", 14, "DieselEngine")
live.setVehicleData("car", 20, "None")
live.couple("loco", 1, "car", 0, 3)
live.couple("loco", 0)
live.couple("car", 1)
local tracker = _Obj.trainTracker
local function names()
	local list = {}
	for _, entry in ipairs(tracker:getConsist("TMS2") or {}) do
		table.insert(list, tostring(entry.vehicle) .. (entry.reversed and "<" or ""))
	end
	return table.concat(list, ",")
end

T.test("without the direction of the train, the consist starts in front of the driver's vehicle", function()
	live.fire("t2:inc", "loco")
	live.fire("t2:busy", "loco")
	live.fire("t2:inc", "car")
	live.tick()
	assert(names() == "loco,car", names())
end)

T.test("a locomotive pushing its car east has the car first, both turned towards the front of the train", function()
	-- The car goes on to T3, and the locomotive comes back to T2 from T1, so the train is known to go east.
	live.fire("t3:inc", "car")
	live.fire("t3:busy", "car")
	live.fire("t2:dec", "car")
	live.fire("t1:inc", "loco")
	live.fire("t1:busy", "loco")
	live.fire("t2:dec", "loco")
	live.fire("t2:free", "loco")
	live.fire("t2:inc", "loco")
	live.fire("t2:busy", "loco")
	live.fire("t1:dec", "loco")
	live.fire("t1:free", "loco")
	live.tick()
	local head = assert(tracker:getHead("TMS2"))
	assert(head.track == "T2" and head.from == "T1", tostring(head.track) .. " from " .. tostring(head.from))
	assert(names() == "car<,loco<", names())
end)

T.finish()
