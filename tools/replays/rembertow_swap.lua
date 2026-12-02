-- Replays the moment from the session lk2dev@2026-12-01_11-22-13 when Rembertów chose the train to set the entry route for at exit Sul_N.
-- TMS119501 stands on track 4 of Sulejówek with its route towards Rembertów set, and EIE1151 runs past it on the main track,
-- its front having just entered 1582-1722 (not reported as occupied yet). The train coming first is EIE1151, but the scan used to
-- stop at TMS119501, so the routes of both trains were swapped (fixed in 8cdc733).
-- Usage, from the root of the repository: luajit tools/replays/rembertow_swap.lua <lk2dev.json> [--verbose]
local world = require("tools.lib.world")
local PathMode = require("lua.core.Enums.PathMode")

local path = arg[1]
if not path then
	io.stderr:write("Usage: luajit tools/replays/rembertow_swap.lua <lk2dev.json> [--verbose]\n")
	os.exit(1)
end
world.loadProject(path)

-- The timetables, from the `ttd` commands in log.txt.
world.addTimetable("TMS119501", "10:05", '{"stations":[{"name":"Mińsk Mazowiecki","km":0,"tracks":2,"speed":70},{"name":"Warszawa Wschodnia Towarowa","km":0,"travelTime":40}]}')
world.addTimetable("EIE1151", "09:10", '{"category":"EIC","name":"Korba","stations":[{"name":"Siedlce","track":"2","km":0,"tracks":2,"speed":160},{"name":"Warszawa Wschodnia","track":"4","km":0,"travelTime":40}]}')

-- TMS119501 on track 4 of Sulejówek, with its route towards Rembertów set.
world.occupy("Ml_It4", "TMS119501")
world.place("TMS119501", "Ml_It4", "Ml_Iz11")
local sul = _Obj:assertGetSchematic("Sul")
local itineraries = assert(sul:pathfind("Ml_It4", "A2-1922@LK2.2", PathMode.TRAIN, true), "No route for TMS119501 out of Sulejówek")
assert(sul:dispatchItineraries(itineraries), "Could not set the route for TMS119501 out of Sulejówek")

-- EIE1151 on the main track: its rear on 1722-1922, its front on 1582-1722.
world.occupy("1722-1922@LK2.2", "EIE1151")
world.addVehicle("1582-1722@LK2.2", "EIE1151")
world.place("EIE1151", "1582-1722@LK2.2", "1722-1922@LK2.2")

local rem = _Obj:assertGetSchematic("Rem")
local timetableID = rem.dispatcher:getApproachingTrainTimetableForExit(rem.index:assertGetExit("Sul_N"))
if arg[2] == "--verbose" then
	for i, line in ipairs(world.log) do
		print(line.text)
	end
end
print("The first train approaching Rembertów at exit Sul_N: " .. tostring(timetableID))
if timetableID ~= "EIE1151" then
	print("WRONG: expected EIE1151")
	os.exit(1)
end
print("OK")
