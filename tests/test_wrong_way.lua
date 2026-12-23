-- A train standing the wrong way where no dispatcher leads it, e.g. on a line, going away from the station it should go to:
-- its driver gets `Change_direction` if a cab leads it the other way, otherwise the client is told.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")

-- Line LW leads east to station ST, and line LE behind it to the final station Fin. The exit W of LW leads nowhere.
-- LW:  [W]  L1  L_1>  L2  L2  L_2>  L3  [E]  ->  ST:  [W]  SA  S_W>  T1(Station 1)  S_E>  TX  [E]  ->  LE:  [W]  M1(Fin 1)  [E]
local project = {version = 6, stations = {
	LW = {name = "Line West", shortcut = "LW", w = 7, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W"},
		["2,1"] = {id = "semaphore3", trackID = "L2", semaphoreID = "L_1"},
		["3,1"] = {id = "track-", trackID = "L2"},
		["4,1"] = {id = "track-", trackID = "L2"},
		["5,1"] = {id = "semaphore3", trackID = "L3", semaphoreID = "L_2"},
		["6,1"] = {id = "track-", trackID = "L3"},
		["7,1"] = {id = "arrow3", trackID = "L3", warpID = "E", warp = "ST", warpTargetID = "W"},
	}},
	ST = {name = "Station", shortcut = "ST", w = 6, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "SA", warpID = "W", warp = "LW", warpTargetID = "E"},
		["2,1"] = {id = "semaphore3", trackID = "T1", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["4,1"] = {id = "semaphore3", trackID = "TX", semaphoreID = "S_E", semaphoreAllowTrain = true},
		["5,1"] = {id = "track-", trackID = "TX", trainTarget = true},
		["6,1"] = {id = "arrow3", trackID = "TX", warpID = "E", warp = "LE", warpTargetID = "W"},
	}},
	LE = {name = "Line East", shortcut = "LE", w = 3, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "M1", warpID = "W", warp = "ST", warpTargetID = "E"},
		["2,1"] = {id = "track-", trackID = "M1", trainTarget = true, stationName = "Fin", stationTrack = "1"},
		["3,1"] = {id = "arrow3", trackID = "M1", warpID = "E"},
	}},
}}
local projectPath = os.tmpname() .. ".json"
local file = assert(io.open(projectPath, "wb"))
file:write(json.encode(project))
file:close()

local live = session.startLive(projectPath, "test", 1)
live.sim.tellConsists()
live.sim.tellCabs()
live.sim.tellIsolated()
local commands, notifications = {}, {}
local putValues = live.sim.module.dynobj_putvalues
live.sim.module.dynobj_putvalues = function(vehicle, values)
	table.insert(commands, tostring(vehicle) .. ":" .. values.str)
	putValues(vehicle, values)
end
local notify = _Com.notify
---@diagnostic disable-next-line: duplicate-set-field
_Com.notify = function(self, text, color)
	table.insert(notifications, tostring(text))
	notify(self, text, color)
end
live.tick()
-- TMS1 on L2, pushing its car west, away from the station: c(1)-(0 l), the driver in the front cab of l, which faces west.
-- As in the simulator, the train is placed without a timetable, and gets it afterwards.
live.setName("l", "none")
live.setName("c", false)
live.setVehicleData("l", 16, "DieselEngine")
live.setVehicleData("c", 20, "None")
live.setCabs("l", true, true, 0)
live.setCabs("c", false, false, nil)
live.couple("l", 0, "c", 1, 3)
live.couple("l", 1)
live.couple("c", 0)
live.setNextIsolated("c", 0, "L1")
live.setNextIsolated("l", 1, "L3")
for _, vehicle in ipairs({"l", "c"}) do
	live.fire("l2:inc", vehicle)
end
live.fire("l2:busy", "l")
live.tick()
_Obj:addTimetable("TMS1", {stations = {{name = "Station", speed = 70}, {name = "Fin", travelTime = 10}}}, "10:00")
live.setName("l", "TMS1")
live.tick()
live.tick()

T.test("a train standing the wrong way on a line, whose rear end a cab leads, gets its driver to change the cab", function()
	local head = assert(_Obj.trainTracker:getHead("TMS1"))
	assert(head.track == "L2" and head.from == "L3", "going west: " .. tostring(head.track) .. " from " .. tostring(head.from))
	assert(#commands == 1 and commands[1] == "l:Change_direction", table.concat(commands, ","))
	assert(_Obj.trainTracker:getCabChangeLeft("TMS1"), "the cab change is known, so that a dispatcher does not tell the driver again")
	live.tick()
	assert(#commands == 1, "checked once for the place of its front")
end)

T.test("the scan of the exit takes a train whose driver changes the cab for an approaching one, so that the train behind it gets no route", function()
	-- TMS1 goes away from the exit W of ST now, and its driver changes the cab to come back.
	local st = _Obj:assertGetSchematic("ST")
	assert(_Obj.trainTracker:getCabChangeLeft("TMS1"), "changing the cab")
	assert(st.dispatcher:getApproachingTrainTimetableForExit(st.index:assertGetExit("W")) == "TMS1")
end)

T.test("a train standing the wrong way without a cab to lead it the other way is reported", function()
	_Obj.wrongWayTrains.checked["TMS1"] = nil
	_Obj.trainTracker.cabChanges["TMS1"] = nil
	-- The dispatcher of ST leads TMS1 by now, as it was coming through the exit while its driver was changing the cab.
	_Obj:assertGetSchematic("ST").dispatcher:removeTrain("TMS1")
	local canReverse = _Obj.trainTracker.canReverse
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return false end
	_Obj.wrongWayTrains:update()
	_Obj.trainTracker.canReverse = canReverse
	assert(#commands == 1, table.concat(commands, ","))
	assert(notifications[#notifications]:find("no driver's cab leads it the other way", 1, true), notifications[#notifications])
end)

T.test("a train placed at the start of its circulation, standing the wrong way, changes the cab at once, without telling the client", function()
	_Obj.wrongWayTrains.checked["TMS1"] = nil
	_Obj.trainTracker.cabChanges["TMS1"] = nil
	_Obj.trainTracker:setPrepared("TMS1")
	local count, sent = #notifications, #commands
	_Obj.wrongWayTrains:update()
	assert(#commands == sent + 1 and commands[#commands] == "l:Change_direction", table.concat(commands, ","))
	assert(#notifications == count, tostring(notifications[#notifications]))
	-- Not over by the time: only once the tracker sees the driver in the other cab, as the front would be turned around twice otherwise.
	assert((_Obj.trainTracker:getCabChangeLeft("TMS1") or 0) > 5, "changing the cab")
	local head = _Obj.trainTracker.heads["TMS1"]
	local from = head.from
	head.from = "L1"
	assert(_Obj.trainTracker:getCabChangeLeft("TMS1") == nil and _Obj.trainTracker.heads["TMS1"].from == "L1", "over, the front not turned around again")
	head.from = from
	_Obj.trainTracker.prepared["TMS1"] = nil
	table.remove(commands)
end)

T.test("a train standing the wrong way without a cab to lead it the other way on a track of a station is left to the dispatcher there", function()
	-- Its locomotive is run around it there, see `DispatcherTrain:changeCabIfNeeded()`.
	_Obj.wrongWayTrains.checked["TMS1"] = nil
	local count = #notifications
	local canReverse, getStation = _Obj.trainTracker.canReverse, _MapIndex.getStationForTrack
	---@diagnostic disable-next-line: duplicate-set-field
	_Obj.trainTracker.canReverse = function() return false end
	---@diagnostic disable-next-line: duplicate-set-field
	_MapIndex.getStationForTrack = function(_, id) return id == "L2" and "Station" or nil end
	_Obj.wrongWayTrains:update()
	_Obj.trainTracker.canReverse, _MapIndex.getStationForTrack = canReverse, getStation
	assert(#commands == 1 and #notifications == count, tostring(notifications[#notifications]))
end)

T.test("a train is not checked while its driver changes the cab", function()
	_Obj.wrongWayTrains.checked["TMS1"] = nil
	_Obj.trainTracker:startCabChange("TMS1")
	_Obj.wrongWayTrains:update()
	assert(#commands == 1, table.concat(commands, ","))
	assert(_Obj.wrongWayTrains.checked["TMS1"] == nil)
end)

T.test("a train given its timetable again is checked again, and a cab change under way is forgotten", function()
	_Obj.wrongWayTrains.checked["TMS1"] = "checked"
	_Obj.trainTracker:startCabChange("TMS1")
	_Obj.trainTracker.directionUnknownTold["TMS1"] = true
	_Obj:addTimetable("TMS1", {stations = {{name = "A"}, {name = "B", travelTime = 10}}}, "10:00")
	assert(_Obj.wrongWayTrains.checked["TMS1"] == nil, "checked again")
	assert(_Obj.trainTracker:getCabChangeLeft("TMS1") == nil and not _Obj.trainTracker.directionUnknownTold["TMS1"])
end)

T.test("a train whose cab change is seen only when the dispatcher registers it gets its plan from the end it goes from now", function()
	-- TMS3 on T1 of ST, with its driver in the cab facing west: (0 l3 1)-(0 c3).
	live.setName("l3", "TMS3")
	live.setName("c3", false)
	live.setVehicleData("l3", 16, "DieselEngine")
	live.setVehicleData("c3", 20, "None")
	live.setCabs("l3", true, true, 0)
	live.setCabs("c3", false, false, nil)
	live.couple("l3", 1, "c3", 0, 3)
	live.couple("l3", 0)
	live.couple("c3", 1)
	live.setNextIsolated("l3", 0, "SA")
	live.setNextIsolated("c3", 1, "TX")
	for _, vehicle in ipairs({"l3", "c3"}) do
		live.fire("t1:inc", vehicle)
	end
	live.fire("t1:busy", "l3")
	_Obj:addTimetable("TMS3", {stations = {{name = "Station", speed = 70}, {name = "Fin", travelTime = 10}}}, "10:00")
	local st = _Obj:assertGetSchematic("ST")
	local head = assert(_Obj.trainTracker:getHead("TMS3"))
	assert(_Obj.trainTracker:getConsist("TMS3") and head.from == "TX", "going west: from " .. tostring(head.from))
	-- The driver is in the other cab now, which nobody has looked at yet.
	st.dispatcher:removeTrain("TMS3")
	live.setCabs("l3", true, true, 1)
	_Ticks = _Ticks + 1
	st.dispatcher:registerTrain(assert(st.index:getTrack("T1")).tiles[1], _Obj:assertGetTimetable("TMS3"), true)
	head = assert(_Obj.trainTracker:getHead("TMS3"))
	assert(head.from == "SA", "going east: from " .. tostring(head.from))
	local first = st.dispatcher.trains["TMS3"].steps[1].tile
	assert(first == head.tile, "the plan starts from " .. first:getLocation())
end)

T.finish()
