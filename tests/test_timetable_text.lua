-- A simulator which takes a timetable as text (`dynobj_settimetable`): the server gives it so, without the file and the command
-- `Timetable`, the log file holds it (`SEND_VEHICLE_TIMETABLE`), and the replay of the session takes the timetables as text too.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")
local dsl = require("tools.lib.dsl")
local Op = require("lua.core.Protocol").Op

-- Station ST with its track 2 (T2).
local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 2, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T2", trainTarget = true, stationName = "Station", stationTrack = "2"},
		["2,1"] = {id = "track-", trackID = "T2"},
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
live.sim.takeTimetableText()
local taken = {}
local setTimetable = live.sim.module.dynobj_settimetable
live.sim.module.dynobj_settimetable = function(vehicle, text, speed, shift)
	table.insert(taken, {vehicle = tostring(vehicle), text = text, speed = speed, shift = shift})
	-- As in the simulator, the driver takes the timetable at once.
	live.setName(tostring(vehicle), "TMS1")
	return setTimetable(vehicle, text, speed, shift)
end
live.tick()
live.setName("loco", "none")
live.fire("t2:inc", "loco")
live.fire("t2:busy", "loco")
live.command('ttd T2 TMS1 10:20 {"stations":[{"name":"Station","track":"2","speed":70},{"name":"Fin","travelTime":10}]}')
live.tick()
live.tick()
local data = live.getLog()

T.test("the timetable is given as text, and written so in the log file", function()
	assert(#taken == 1 and taken[1].vehicle == "loco" and taken[1].text:find("TMS1", 1, true) and taken[1].speed == 0 and taken[1].shift == 0)
	local counts = {}
	for i, message in ipairs(dsl.parse(data)) do
		counts[message.op] = (counts[message.op] or 0) + 1
	end
	assert(counts[Op.SEND_VEHICLE_TIMETABLE] == 1, "the timetable as text")
	assert(counts[Op.WRITE_SIM_FILE] == nil and counts[Op.SEND_VEHICLE_COMMAND] == nil, "no file and no command")
end)

T.test("the replay of the session takes the timetables as text too, and is the same", function()
	local dslPath = os.tmpname() .. "-test@text.dsl"
	writeFile(dslPath, data)
	local pipe = assert(io.popen(string.format('luajit tools/replays/session.lua "%s" 2>&1', dslPath)))
	local text = pipe:read("*a")
	pipe:close()
	assert(text:find("differing: 0", 1, true), text)
end)

T.finish()
