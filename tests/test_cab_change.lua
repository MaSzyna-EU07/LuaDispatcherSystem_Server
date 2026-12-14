-- A train whose way out of its stop starts behind it: its driver changes the cab first, and the route is set once the driver has had the time.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
-- Whether the next station has a place to wait on is tested in `test_waiting_room_ahead.lua`.
---@diagnostic disable-next-line: duplicate-set-field, invisible
DispatcherTrain.findWaitingRoomAhead = function() return nil end
local TrainTracker = require("lua.TrainTracker")

-- Station X with track 1 (st1), the way out (exitE) starting from S_back, behind the train, which faces S_ahead.
local routes, commands, reversed, canReverse, canLead, withinVehicle, head
local function tile(trackID)
	return {trackID = trackID, getLocation = function() return trackID end, getTrack = function() return {getTimetable = function() return "R1" end} end, isSceneryEnd = function() return false end}
end
local st1, exitE = tile("st1"), tile("exitE")
exitE.warpID = "E"
local schematic = {
	shortcut = "TEST",
	index = {
		stations = {X = {tracks = {["1"] = st1}, platforms = {}}},
		getTrack = function(_, id) return {stationID = id == "st1" and "X" or nil} end,
		semaphoresBeforeEntrance = {},
	},
	pathfind = function(_, from, to) return {{semaphore = "S_back", route = from .. "->" .. to, speed = 100, trackList = {"behind"}, tracks = {behind = true}}} end,
	-- Going one way (dir 1) the train faces S_ahead, going the other way (dir 2) S_back.
	getPathStartTilesForTrain = function(_, trackID, info, mode, h, allowReverse)
		local ahead, behind = "S_ahead", "S_back"
		if h.dir == 2 then
			ahead, behind = behind, ahead
		end
		return allowReverse and {{semaphoreID = ahead}, {semaphoreID = behind}} or {{semaphoreID = ahead}}
	end,
	setRoute = function(_, route)
		local itineraries = route.itineraries
		for _, it in ipairs(itineraries) do table.insert(routes, it.route) end
		return true, #itineraries
	end,
	doesPathExist = function() return true end,
}
T.routeSchematic(schematic)
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end}
_Obj = {
	trainTracker = {
		getHead = function() return head end,
		isOnTrack = function() return true end,
		getChange = function() return 0 end,
		hasFrontEnteredSince = function() return false end,
		isElectric = function() return nil end,
		canReverse = function() return canReverse end,
		canLead = function() return canLead end,
		changesCabWithinVehicle = function() return withinVehicle end,
		cabChanges = {},
		startCabChange = TrainTracker.startCabChange,
		getCabChangeTime = TrainTracker.getCabChangeTime,
		isPrepared = function() return false end,
		getCabChangeLeft = TrainTracker.getCabChangeLeft,
		hasStood = function() return true end,
		reverseHead = function()
			reversed = reversed + 1
			head = {track = head.track, from = "after", dir = 2, tile = st1}
		end,
	},
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end, setRoutes = require("lua.Dispatcher.SetRoutes")(),
	getSemaphore = function() return nil end,
	assertGetTrack = function(_, id) return {id = id} end,
}
_Com = {notify = function() end}
---@diagnostic disable-next-line: duplicate-set-field
require("lua.Dispatcher.TrainCommands").send = function(track, str, n1, n2, timetableID)
	table.insert(commands, string.format("%s:%s %d %d:%s", track.id, str, n1, n2, timetableID))
	return true
end
DispatcherTrain.getExitTile = function() return exitE end

---Returns train R1 standing on track 1 of X, its stop there from 10:00 to 10:15, about to leave through exitE.
local function newTrain()
	routes, commands, reversed, canReverse, canLead, withinVehicle = {}, {}, 0, true, nil, true
	_Obj.trainTracker.cabChanges = {}
	head = {track = "st1", from = "before", dir = 1, tile = st1}
	_CurrentTime, _Ticks = Time.hm(10, 0), 0
	local entry = {name = "X", track = "1", arrival = Time.hm(10, 0), departure = Time.hm(10, 15)}
	local train = DispatcherTrain(schematic, {id = "R1", stations = {{name = "A", departure = Time.hm(9, 50)}, entry, {name = "B", arrival = Time.hm(10, 40)}}})
	train.steps = {{tile = st1, entry = entry}, {tile = exitE}}
	train.overtakingDecided = true
	return train
end

T.test("the driver of a locomotive changes the cab, which takes a minute, before the route behind the train is set", function()
	local train = newTrain()
	train:dispatch()
	assert(#commands == 1 and commands[1] == "st1:Change_direction 0 0:R1", table.concat(commands, ","))
	assert(#routes == 0, "no route while the driver changes the cab")
	_CurrentTime, _Ticks = Time.hms(10, 0, 50), 50
	train:dispatch()
	assert(#routes == 0 and #commands == 1 and reversed == 0)
	_CurrentTime, _Ticks = Time.hm(10, 1), 60
	train:dispatch()
	assert(reversed == 1, "the front is turned around, as the tracker has not seen it")
	assert(#routes == 0, "the route out of a stop waits for the departure")
	_CurrentTime, _Ticks = Time.hm(10, 14), 14 * 60
	train:dispatch()
	assert(routes[1] == "st1->exitE" and #commands == 1, table.concat(routes, ","))
end)

T.test("going to the cab of another vehicle takes three minutes, and a front turned around by the tracker is not turned again", function()
	local train = newTrain()
	withinVehicle = false
	train:dispatch()
	_CurrentTime, _Ticks = Time.hm(10, 2), 120
	train:dispatch()
	assert(#routes == 0 and reversed == 0, "still changing")
	-- The tracker has seen the driver in the other cab, and turned the front around.
	head = {track = "st1", from = "after", dir = 2, tile = st1}
	_CurrentTime, _Ticks = Time.hm(10, 3), 180
	train:dispatch()
	assert(reversed == 0, "not turned again")
end)

T.test("a train which cannot go the other way may not change its direction at its stop, and one whose cabs are not known as before", function()
	local train = newTrain()
	canReverse = false
	assert(train:canReverseOn("st1") == false)
	canReverse = nil
	assert(train:canReverseOn("st1") == true)
	train:dispatch()
	assert(#commands == 0, "no cab change when the cabs are not known")
end)

T.test("a cab change started before, for a train standing the wrong way, is waited for without telling the driver again", function()
	local train = newTrain()
	_Obj.trainTracker:startCabChange("R1")
	_CurrentTime, _Ticks = Time.hms(10, 0, 30), 30
	train:dispatch()
	assert(#commands == 0 and #routes == 0, table.concat(commands, ","))
end)

T.test("a train pushed by its locomotive, whose way starts in front of it, has the locomotive run around it, without a cab change", function()
	local train = newTrain()
	-- The way out starts in front of the train, but its locomotive is at its rear end, with the cab towards the way.
	head = {track = "st1", from = "before", dir = 2, tile = st1}
	canLead = false
	local started = {}
	_MapIndex.getStationForTrack = function(_, id) return id == "st1" and "X" or nil end
	_Obj.startRunAround = function(_, track, quiet)
		table.insert(started, string.format("%s %s", track.id, tostring(quiet)))
		return true
	end
	local timetable = train.timetable
	timetable.currentStation = 2
	timetable.hasStation = function(_, station) return station == "X" end
	train:dispatch()
	assert(train.runAroundOn == "st1" and #routes == 0, "not to be run around: " .. table.concat(routes, ","))
	-- The driver changes the direction on their own when told to uncouple the locomotive with the cars in front (see `RunAround:plan()`).
	assert(#started == 1 and started[1] == "st1 false" and #commands == 0, table.concat(started, "; ") .. " / " .. table.concat(commands, ","))
	assert(train.status.reason == require("lua.core.Enums.TrainWaitReason").RUN_AROUND, "status " .. tostring(train.status.reason))
	_CurrentTime, _Ticks = Time.hm(10, 2), 120
	train:dispatch()
	assert(#started == 1 and #routes == 0, "started again")
	_MapIndex.getStationForTrack = nil
	_Obj.startRunAround = nil
end)

T.test("a train which no cab leads the other way, whose way starts behind it, has its locomotive run around it instead of a cab change", function()
	-- E.g. at the station where it has turned around to its next timetable: the dispatcher decides on the run-around, not the timetable.
	local train = newTrain()
	canReverse = false
	local started = {}
	_MapIndex.getStationForTrack = function(_, id) return id == "st1" and "X" or nil end
	_Obj.startRunAround = function(_, track, quiet)
		table.insert(started, string.format("%s %s", track.id, tostring(quiet)))
		return true
	end
	local timetable = train.timetable
	timetable.currentStation = 2
	---@diagnostic disable-next-line: duplicate-set-field
	timetable.hasStation = function(_, station) return station == "X" end
	train:dispatch()
	assert(train.runAroundOn == "st1" and #started == 1 and started[1] == "st1 false", table.concat(started, "; "))
	assert(#commands == 0 and #routes == 0, "no cab change, no route: " .. table.concat(commands, ","))
	-- Where it may not be run around, e.g. at a station of its timetable it has left, it waits, still with no cab change.
	train = newTrain()
	canReverse = false
	started = {}
	train.timetable.currentStation = 3
	train.timetable.hasStation = function(_, station) return station == "X" end
	train:dispatch()
	assert(train.runAroundOn == nil and #started == 0 and #commands == 0 and #routes == 0, table.concat(commands, ","))
	assert(train.status.reason == require("lua.core.Enums.TrainWaitReason").CAB_PROBLEM, "status " .. tostring(train.status.reason))
	_MapIndex.getStationForTrack = nil
	_Obj.startRunAround = nil
end)

T.finish()
