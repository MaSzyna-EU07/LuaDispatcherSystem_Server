-- Replaying a session: a session recorded without the simulator, with a train going through a station, is replayed
-- by tools/replays/session.lua in another process, which must find no difference.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")

-- The trains go east: line LW, station ST, line LE.
-- LW:  [W]  L1  L1  L_1>  L2  L_2>  L3  [E]
-- ST:   y=1:                      /T2   T2   T2  S_E2> \
--       y=2: [W]  SA  S_W>  W1  TW1  W3   T1   T1   T1  S_E1>  W2  TX  [E]
-- LE:  [W]  M1  M1  [E]
local project = {version = 6, stations = {
	LW = {name = "Line West", shortcut = "LW", w = 8, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W"},
		["2,1"] = {id = "track-", trackID = "L1"},
		["3,1"] = {id = "track-", trackID = "L1"},
		["4,1"] = {id = "semaphore3", trackID = "L2", semaphoreID = "L_1"},
		["5,1"] = {id = "track-", trackID = "L2"},
		["6,1"] = {id = "semaphore3", trackID = "L3", semaphoreID = "L_2"},
		["7,1"] = {id = "track-", trackID = "L3"},
		["8,1"] = {id = "arrow3", trackID = "L3", warpID = "E", warp = "ST", warpTargetID = "W"},
	}},
	ST = {name = "Station", shortcut = "ST", w = 13, h = 2, tiles = {
		["1,2"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
		["2,2"] = {id = "track-", trackID = "SA"},
		["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1", maxSpeedMinus = 40},
		["5,2"] = {id = "track-", trackID = "TW1"},
		["6,2"] = {id = "track-", trackID = "T1"},
		["7,2"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["8,2"] = {id = "track-", trackID = "T1"},
		["9,2"] = {id = "track-", trackID = "T1"},
		["10,2"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E1", semaphoreAllowTrain = true},
		["11,2"] = {id = "switchR3", trackID = "TW2", switchID = "W2", maxSpeedMinus = 40},
		["12,2"] = {id = "track-", trackID = "TX", trainTarget = true},
		["13,2"] = {id = "arrow3", trackID = "TX", warpID = "E", warp = "LE", warpTargetID = "W"},
		["5,1"] = {id = "curve6", trackID = "TW1"},
		["6,1"] = {id = "track-", trackID = "T2"},
		["7,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
		["8,1"] = {id = "track-", trackID = "T2"},
		["9,1"] = {id = "semaphore3", trackID = "TW2", semaphoreID = "S_E2", semaphoreAllowTrain = true},
		["10,1"] = {id = "curve7", trackID = "TW2"},
	}},
	LE = {name = "Line East", shortcut = "LE", w = 4, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "M1", warpID = "W", warp = "ST", warpTargetID = "E"},
		["2,1"] = {id = "track-", trackID = "M1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
		["3,1"] = {id = "track-", trackID = "M1"},
		["4,1"] = {id = "arrow3", trackID = "M1", warpID = "E"},
	}},
}}

---Writes a file. The server does not write files while it is driven by the script, see `session.startLive()`.
local function writeFile(path, data)
	local file = assert(io.open(path, "wb"))
	file:write(data)
	file:close()
end
local projectPath = os.tmpname() .. ".json"
local dslPath = os.tmpname() .. "-test@replay.dsl"
writeFile(projectPath, json.encode(project))

-- Record: the locomotive of IC1 with a wagon comes along the line, gets its timetable, and goes through the station.
local live = session.startLive(projectPath, "test", 42)
local function enter(trackID, vehicle, first)
	live.fire(trackID:lower() .. ":inc", vehicle)
	if first then
		live.fire(trackID:lower() .. ":busy", vehicle)
	end
end
local function leave(trackID, vehicle, last)
	if last then
		live.fire(trackID:lower() .. ":free", vehicle)
	end
	live.fire(trackID:lower() .. ":dec", vehicle)
end
live.tick()
enter("L1", "loco", true)
enter("L1", "wagon")
live.command('ttd L1 IC1 10:00 {"category":"IC","stations":[{"name":"Origin","speed":120},{"name":"Station","track":"1","travelTime":3,"stopTime":1},{"name":"Fin","travelTime":5}]}')
live.tick()
live.setName("loco", "IC1")
live.tick()
-- Wagons are spawned on track 2, whose events the simulator fires while it spawns them, and they get a timetable by the next command.
live.onSpawn = function(trainset)
	enter("T2", "wagon2", true)
	enter("T2", "wagon2")
end
live.command("st trainset none t2 0 0 node -1 0 w1 dynamic pkp\\gags_v2 GAGS01 401KA 0 nobody 3 0 enddynamic endtrainset")
live.command('ttd T2 TMS1 10:20 {"stations":[{"name":"Station","track":"2","speed":70},{"name":"Fin","travelTime":10}]}')
live.tick()
live.onSpawn = nil
-- The project is changed during the session, a track added to the station, and the station is loaded again.
project.stations.ST.tiles["1,1"] = {id = "track-", trackID = "SB"}
writeFile(projectPath, json.encode(project))
live.command("r ST")
live.tick()
local route = {"L1", "L2", "L3", "SA", "TW1", "T1", "TW2", "TX", "M1"}
for i = 2, #route do
	live.setTime(10, i)
	enter(route[i], "loco", true)
	leave(route[i - 1], "loco")
	live.tick()
	enter(route[i], "wagon")
	leave(route[i - 1], "wagon", true)
	live.tick()
	live.tick()
end
local data = live.getLog()
writeFile(dslPath, data)
-- The project file lives on after the session, e.g. it is changed again: the replay takes it from the log file.
writeFile(projectPath, "not the project any more")

local function replay(path)
	local pipe = assert(io.popen(string.format('luajit tools/replays/session.lua "%s" 2>&1', path)))
	local text = pipe:read("*a")
	pipe:close()
	return text
end

T.test("the recorded session has the inputs: events and their ends, answers of the simulator, the commands and the seed", function()
	local dsl = require("tools.lib.dsl")
	local Op = require("lua.core.Protocol").Op
	local counts = {}
	for i, message in ipairs(dsl.parse(data)) do
		counts[message.op] = (counts[message.op] or 0) + 1
	end
	assert((counts[Op.SIM_EVENT] or 0) > 50 and counts[Op.SIM_EVENT_END] == counts[Op.SIM_EVENT], "events: " .. tostring(counts[Op.SIM_EVENT]))
	assert(counts[Op.SCENERY_SCRIPT_RESUMED] == 1 and counts[Op.CLIENT_COMMAND] == 4 and counts[Op.SET_RANDOM_SEED] == 1)
	assert(counts[Op.SIM_PROJECT_FILE] == 2, "the project file, when the server has started and when the station has been loaded again")
	assert((counts[Op.SIM_VEHICLE_NAME] or 0) >= 3, "the names of the locomotive (none, then IC1) and of the wagon")
	assert((counts[Op.SIM_MEMCELL_VALUE] or 0) >= #route - 1 and (counts[Op.SET_SIM_TIME] or 0) >= #route - 1)
	assert((counts[Op.DISPATCH_SIM_EVENT] or 0) > 0, "the server has set signals")
end)

T.test("the events fired while a trainset is spawned nest in the event of the command, which goes on with the next command", function()
	local dsl = require("tools.lib.dsl")
	local Op = require("lua.core.Protocol").Op
	local root, events = session.buildTree(dsl.parse(data), true)
	local found = false
	for i, node in ipairs(events) do
		local commands, nested = {}, {}
		for j, item in ipairs(node.items) do
			if item.message and item.message.op == Op.CLIENT_COMMAND then
				table.insert(commands, j)
			elseif item.node then
				table.insert(nested, j)
			end
		end
		if node.event == "tick_com" and #commands == 2 then
			found = true
			assert(#nested >= 2, "the events of track 2 nest in the event of the commands")
			assert(nested[1] > commands[1] and nested[#nested] < commands[2], "the second command comes after the nested events, in the same event")
		end
	end
	assert(found, "no event has both commands")
end)

T.test("the replay of the session is the same as the session", function()
	local text = replay(dslPath)
	assert(text:find("The replay is the same as the session.", 1, true), text)
end)

T.test("a log file which ends while an event is handled is compared up to its end", function()
	-- The server saves the file while it handles an event, so the end of the last event is never saved.
	assert(data:byte(#data) == 0x46, "the session ends with the end of an event")
	local path = os.tmpname() .. "-test@cut.dsl"
	writeFile(path, data:sub(1, -2))
	local text = replay(path)
	os.remove(path)
	assert(text:find("The replay is the same as the session.", 1, true), text)
end)

T.test("a difference is found, at the right event", function()
	-- The session with the first signal set to another speed, as if the server had decided otherwise there.
	local dsl = require("tools.lib.dsl")
	local Op = require("lua.core.Protocol").Op
	local messages = dsl.parse(data)
	local changed = nil
	for i, message in ipairs(messages) do
		if message.op == Op.SET_SEMAPHORE then
			changed = message
			break
		end
	end
	assert(changed, "no signal has been set")
	-- SET_SEMAPHORE: the opcode, the ID (2 bytes), and then the speed.
	local at = changed.pos + 3
	local speed = data:byte(at)
	local tampered = data:sub(1, at - 1) .. string.char(speed == 0 and 10 or 0) .. data:sub(at + 1)
	local path = os.tmpname() .. "-test@tampered.dsl"
	writeFile(path, tampered)
	local text = replay(path)
	os.remove(path)
	-- The event the changed message is in.
	local index = nil
	local root, events = session.buildTree(messages, true)
	for i, node in ipairs(events) do
		for j, item in ipairs(node.items) do
			if item.message == changed then index = node.index end
		end
	end
	assert(index, "the changed message is in no event")
	assert(text:find("First difference at event " .. index .. " ", 1, true), "expected event " .. index .. ":\n" .. text)
	assert(text:find("The replay differs from the session.", 1, true))
end)

os.remove(projectPath)
os.remove(dslPath)

T.finish()
