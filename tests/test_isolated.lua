-- A train standing within one track (one isolated circuit) is told its direction by the isolated circuits past the ends of its consist
-- (`dynobj_getnextisolated`), from either side, and the client is told once if neither is found.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")

-- Three lines going east: T1 T2 T3, U1 U2 U3, V1 V2 V3, and W1 W2 ending past W2.
local tiles = {}
for row, prefix in ipairs({"T", "U", "V"}) do
	for x = 1, 3 do
		tiles[x .. "," .. row] = {id = "track-", trackID = prefix .. x}
	end
end
tiles["1,4"] = {id = "track-", trackID = "W1"}
tiles["2,4"] = {id = "track-", trackID = "W2"}
local project = {version = 6, stations = {ST = {name = "Station", shortcut = "ST", w = 3, h = 4, tiles = tiles}}}
local projectPath = os.tmpname() .. ".json"
local file = assert(io.open(projectPath, "wb"))
file:write(json.encode(project))
file:close()

local notifications = {}
local live = session.startLive(projectPath, "test", 1)
live.sim.tellConsists()
live.sim.tellCabs()
live.sim.tellIsolated()
live.sim.tellTrackLengths()
local notify = _Com.notify
---@diagnostic disable-next-line: duplicate-set-field
_Com.notify = function(self, text, color)
	table.insert(notifications, tostring(text))
	notify(self, text, color)
end
live.tick()
local tracker = _Obj.trainTracker

---Places the train of the given number on the given track: its locomotive, with the driver in the front cab, and a car behind it,
---loco(0 1)-(0 car 1), with the given isolated circuits past the front of the locomotive and the rear of the car.
local function placeTrain(id, trackID, ahead, behind)
	local loco, car = id .. "loco", id .. "car"
	live.setName(loco, id)
	live.setName(car, false)
	live.setVehicleData(loco, 16, "DieselEngine")
	live.setVehicleData(car, 20, "None")
	live.setCabs(loco, true, true, 0)
	live.setCabs(car, false, false, nil)
	live.couple(loco, 1, car, 0, 3)
	live.couple(loco, 0)
	live.couple(car, 1)
	live.setNextIsolated(loco, 0, ahead)
	live.setNextIsolated(car, 1, behind)
	for _, vehicle in ipairs({loco, car}) do
		live.fire(trackID:lower() .. ":inc", vehicle)
	end
	live.fire(trackID:lower() .. ":busy", loco)
	live.tick()
end
local function headOf(id)
	local head = tracker:getHead(id)
	return head and (tostring(head.track) .. " from " .. tostring(head.from)) or "none"
end

T.test("the circuit past the rear end of the train tells where it has come from", function()
	placeTrain("A1", "T2", "T3", "T1")
	assert(headOf("A1") == "T2 from T1", headOf("A1"))
end)

T.test("the circuit past the front end alone tells the way too", function()
	placeTrain("B1", "U2", "U3", nil)
	assert(headOf("B1") == "U2 from U1", headOf("B1"))
end)

T.test("a train with no circuit past either end is not given a direction, and the client is told once", function()
	placeTrain("C1", "V2", nil, nil)
	local head = tracker:getHead("C1")
	assert(not (head and head.from), headOf("C1"))
	tracker:getHead("C1")
	live.tick()
	local told = 0
	for _, text in ipairs(notifications) do
		if text:find("C1", 1, true) and text:find("direction cannot be told", 1, true) then
			told = told + 1
		end
	end
	assert(told == 1, "told " .. told .. " times")
end)

T.test("a train going from the end of the tracks to the circuit past its front end is not reported", function()
	-- D1 stands on W2 facing west, towards W1, with nothing past its rear end.
	placeTrain("D1", "W2", "W1", nil)
	local head = tracker:getHead("D1")
	assert(not (head and head.from), "no track it has come from: " .. headOf("D1"))
	for _, text in ipairs(notifications) do
		assert(not text:find("D1", 1, true), text)
	end
end)

T.test("the length of an isolated circuit is asked for once, and written to the session", function()
	-- The simulator keeps the names of the isolated circuits in lowercase.
	live.setTrackLength("t1", 123.5)
	assert(_MapIndex:getTrackLength("T1") == 123.5)
	assert(_MapIndex:getTrackLength("T1") == 123.5, "asked again")
	local logPath = os.tmpname() .. ".dsl"
	local out = assert(io.open(logPath, "wb"))
	out:write(live.getLog())
	out:close()
	local written = 0
	for i, message in ipairs((require("tools.lib.dsl").read(logPath))) do
		if message.op == require("lua.core.Protocol").Op.SIM_ISOLATED_LENGTH and message[1] == "t1" then
			written = written + 1
		end
	end
	assert(written == 1, "written " .. written .. " times")
end)

T.test("the replay of the session reads the circuits too, and is the same", function()
	local dslPath = os.tmpname() .. "-test@isolated.dsl"
	local out = assert(io.open(dslPath, "wb"))
	out:write(live.getLog())
	out:close()
	local pipe = assert(io.popen(string.format('luajit tools/replays/session.lua "%s" 2>&1', dslPath)))
	local text = pipe:read("*a")
	pipe:close()
	assert(text:find("differing: 0", 1, true), text)
end)

T.finish()
