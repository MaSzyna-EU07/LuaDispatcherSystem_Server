-- A trainset the simulator places only in its next update (`spawn_trainset` of MaSzyna `staging`): the commands after the one
-- which has spawned it wait for the next read of the commands, e.g. its timetable, which needs the train on its track.
-- An older simulator places the trainset in the call, and the commands go on at once.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")

-- Station ST with its track 2 (T2).
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 2, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
		["2,1"] = {id = "track-", trackID = "T2"},
	}},
}}
local projectPath = os.tmpname() .. ".json"
local file = assert(io.open(projectPath, "wb"))
file:write(json.encode(project))
file:close()

local live = session.startLive(projectPath, "test", 1)
live.tick()
local SPAWN = "st trainset none t2 0 0 node -1 0 loco dynamic pkp\\sm42_v1 6D-550 6DA2 0 headdriver 3 0 enddynamic endtrainset"
local function timetable(id)
	return string.format('ttd T2 %s 10:20 {"stations":[{"name":"Station","track":"2","speed":70},{"name":"Fin","travelTime":10}]}', id)
end
---Returns the lines the server has written to the log of the simulator since the given count of them, joined.
local function logSince(count)
	return table.concat(live.sim.logLines, "\n", count + 1)
end
---Puts the vehicle on track T2, as the simulator does when it places the trainset.
local function place(vehicle)
	live.setName(vehicle, "none")
	live.fire("t2:inc", vehicle)
	live.fire("t2:busy", vehicle)
end

T.test("the commands after a trainset placed later wait for the next read, and then find the train", function()
	local from = #live.sim.logLines
	live.command(SPAWN)
	live.command(timetable("TMS1"))
	live.tick()
	local text = logSince(from)
	assert(text:find("the commands after it wait for the next read", 1, true), text)
	assert(not text:find("TMS1", 1, true), "the timetable has not been given yet")
	-- The simulator places the trainset in its next update, before the next read.
	place("loco")
	from = #live.sim.logLines
	live.tick()
	text = logSince(from)
	assert(text:find("ttd T2 TMS1", 1, true) and not text:find("not given", 1, true), text)
	assert(_Obj:getTimetable("TMS1") ~= nil, "the train has got its timetable")
end)

T.test("the commands after a trainset placed in the call go on at once", function()
	live.onSpawn = function() place("loco2") end
	local from = #live.sim.logLines
	live.command(SPAWN:gsub(" loco ", " loco2 "))
	live.command(timetable("TMS2"))
	live.tick()
	live.onSpawn = nil
	local text = logSince(from)
	-- The command is taken in the same read (the timetable itself is not given, as the train of the first case stands on T2 too).
	assert(not text:find("commands wait", 1, true) and text:find("Processing command: `ttd T2 TMS2", 1, true), text)
end)

T.finish()
