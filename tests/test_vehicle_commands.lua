-- Commands and timetables for a train on a track: they go only to the vehicle with the driver of that train.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local commands, written = {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	-- Only a vehicle with a driver has a name, as in the simulator: `"none"` without a timetable, `nil` for a car.
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	dynobjCommand = function(_, vehicle, values) table.insert(commands, vehicle.name .. ":" .. values.str) end,
	writeSimFile = function(_, path) table.insert(written, path) end,
}, {__index = function() return function() end end})
-- No station is on a schematic, so no way through the map is looked for (see `ServerTimetable:markReversals()`).
_MapIndex = {getSchematicForStation = function() return nil end}
_Com = T.noop()
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local TrainCommands = require("lua.Dispatcher.TrainCommands")

---Loads a station with the track T1, and puts the given vehicles on it.
local function setup(...)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 2, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T1"},
		["2,1"] = {id = "track-", trackID = "T1"},
	}})
	local track = _Obj:assertGetTrack("T1")
	for _, vehicle in ipairs({...}) do
		track:addVehicle(vehicle)
	end
	commands, written = {}, {}
	return track
end
---Returns a stand-in vehicle with the given fields, labelled by its name as the stand-ins of a replay are (see `tools/lib/session.lua`),
---so that the vehicles on a track come in the same order in each run (see `Track:getVehicles()`).
local function vehicle(fields)
	return setmetatable(fields, {__tostring = function(self) return self.name end})
end
local loco = vehicle({name = "loco", timetable = "none"})
local car = vehicle({name = "car"})
local other = vehicle({name = "other", timetable = "ROJ2"})

T.test("a command goes only to the driver of the only train with one on the track, not to the cars", function()
	local track = setup(loco, car)
	assert(TrainCommands.send(track, "Shunt", 0, 0) == true)
	assert(#commands == 1 and commands[1] == "loco:Shunt", table.concat(commands, ","))
end)

T.test("a command is not sent if more than one train with a driver is on the track, unless the train is given", function()
	local track = setup(loco, car, other)
	local sent, problem = TrainCommands.send(track, "Shunt", 0, 0)
	assert(not sent and #commands == 0)
	assert(problem and tostring(problem):find("there are 2 trains with a driver on track T1 (a train without a timetable, ROJ2)", 1, true), tostring(problem))
	assert(TrainCommands.send(track, "Shunt", 0, 0, "ROJ2") == true and #commands == 1 and commands[1] == "other:Shunt", table.concat(commands, ","))
end)

T.test("a command is not sent if there is no train with a driver, or the given train has none on the track", function()
	local track = setup(car)
	local sent, problem = TrainCommands.send(track, "Shunt", 0, 0)
	assert(not sent and tostring(problem) == "there is no train with a driver on track T1", tostring(problem))
	sent, problem = TrainCommands.send(track, "Shunt", 0, 0, "ROJ2")
	assert(not sent and tostring(problem) == "train ROJ2 has no driver on track T1" and #commands == 0, tostring(problem))
end)

T.test("a timetable is given only to the only train with a driver on the track, and not created otherwise", function()
	local data = {stations = {{name = "A", speed = 100}, {name = "B", travelTime = 10}}}
	local track = setup(loco, car, other)
	local sent, problem = TrainCommands.giveTimetable(track, "TMS1", data, "10:00")
	assert(not sent and problem and #commands == 0 and #written == 0)
	assert(_Obj:getTimetable("TMS1") == nil, "a timetable no train has got")
	track = setup(loco, car)
	assert(TrainCommands.giveTimetable(track, "TMS1", data, "10:00") == true and _Obj:getTimetable("TMS1") ~= nil and #written == 1)
	assert(#commands == 1 and commands[1] == "loco:Timetable:luascript/rj_tmp", table.concat(commands, ","))
	-- A vehicle given which has no driver any longer, e.g. as the driver of a multiple unit has gone to its other end.
	track = setup(loco, car)
	sent, problem = TrainCommands.giveTimetable(track, "TMS2", data, "10:00", car)
	assert(not sent and tostring(problem) == "the vehicle given on track T1 has no driver any longer", tostring(problem))
	assert(_Obj:getTimetable("TMS2") == nil and #commands == 0, "not created, nothing sent")
end)

T.test("a simulator which takes a timetable as text gets it so, without a file or a command", function()
	local given = {}
	_API.canSetTimetableText = function() return true end
	_API.vehicleSetTimetable = function(_, vehicle, text, speed, shift)
		table.insert(given, string.format("%s:%s:%s:%s", vehicle.name, text:match("numer poci%S+%s*|%s*(%S+)") or "?", speed, shift))
		return true
	end
	local data = {stations = {{name = "A", speed = 100}, {name = "B", travelTime = 10}}}
	local track = setup(loco, car)
	assert(TrainCommands.giveTimetable(track, "TMS2", data, "10:00") == true)
	-- A train going to its first station as a shunting move first, e.g. from a parking track.
	assert(TrainCommands.giveTimetable(track, "TMS3", data, "10:00", nil, true) == true)
	_API.canSetTimetableText, _API.vehicleSetTimetable = nil, nil
	assert(#given == 2 and given[1] == "loco:TMS2:0:0" and given[2] == "loco:TMS3:0.01:0", table.concat(given, ","))
	-- No file and no command, but the one telling the driver going shunting to wait for a signal, as they would pull up to whatever is ahead.
	assert(#written == 0 and #commands == 1 and commands[1] == "loco:Shunt", table.concat(commands, ","))
end)

T.test("the stations where the train changes its direction get their mark only when the timetable is given again before the train leaves", function()
	local texts = {}
	_API.canSetTimetableText = function() return true end
	---@diagnostic disable-next-line: duplicate-set-field
	_API.vehicleSetTimetable = function(_, vehicle, text, speed) table.insert(texts, {vehicle = vehicle.name, text = text, speed = speed}) return true end
	-- The locomotive runs around the train at A first, and the train changes its direction at B.
	local data = {stations = {{name = "A", speed = 100, stopTime = 5, runAround = true}, {name = "B", travelTime = 10, stopTime = 10}, {name = "C", travelTime = 10}}}
	local function marks(text) return select(2, text:gsub("po,@", "")) end
	-- The driver has the timetable already, as the simulator names the train by it.
	local driver = vehicle({name = "loco", timetable = "TME4"})
	local track = setup(driver, car)
	assert(TrainCommands.giveTimetable(track, "TME4", data, "10:00") == true)
	local timetable = _Obj:assertGetTimetable("TME4")
	timetable.reversalStations = {[2] = true}
	assert(marks(texts[1].text) == 1 and timetable:hasReversalsToGive(), "only the run-around at A: " .. texts[1].text)
	local given, why = TrainCommands.giveReversals(track, timetable)
	assert(given and #texts == 2 and texts[2].speed == 0, tostring(why))
	assert(marks(texts[2].text) == 1 and texts[2].text:find("B 2 10.15 |     ]\n[       |     |                              po,@", 1, true), texts[2].text)
	assert(not timetable:hasReversalsToGive() and timetable:hasRunAroundAt(2))
	-- A train coming into the scenery is not told to change the cab before it gets there.
	track = setup(driver, car)
	assert(TrainCommands.giveTimetable(track, "TME5", data, "10:00", nil, false, true) == true)
	assert(_Obj:assertGetTimetable("TME5").reversalsGiven)
	_API.canSetTimetableText, _API.vehicleSetTimetable = nil, nil
end)

T.test("a train given its timetable again stays in the cab its driver sits in, though the simulator puts the driver in the other one", function()
	-- As MaSzyna does (`TController::takeTimetableOrders()`): the direction is the sign of the speed times the direction to the origin
	-- of the scenery, here behind the front end of the vehicle; with the speed 0 always to the rear end.
	local speeds = {}
	local driver = vehicle({name = "loco", timetable = "TME6", cab = 0})
	_API.canSetTimetableText = function() return true end
	_API.canReadCabs = function() return true end
	_API.vehicleGetCabs = function(_, v) return true, true, v.cab end
	---@diagnostic disable-next-line: duplicate-set-field
	_API.vehicleSetTimetable = function(_, v, text, speed)
		table.insert(speeds, speed)
		v.cab = -speed > 0 and 0 or 1
		return true
	end
	local data = {stations = {{name = "A", speed = 100, stopTime = 5}, {name = "B", travelTime = 10}}}
	local track = setup(driver, car)
	-- A new timetable: the direction is found by the cab afterwards.
	assert(TrainCommands.giveTimetable(track, "TME6", data, "10:00") == true and driver.cab == 1 and #speeds == 1)
	-- Given again, standing: back to the front cab it sat in, with the speed the other way.
	local timetable = _Obj:assertGetTimetable("TME6")
	driver.cab, speeds = 0, {}
	assert(TrainCommands.giveRunAroundHere(track, timetable) == true)
	assert(driver.cab == 0 and table.concat(speeds, ",") == "0,0.1,-0.1", table.concat(speeds, ",") .. " cab " .. driver.cab)
	-- In the rear cab, the speed 0 keeps it.
	driver.cab, speeds = 1, {}
	assert(TrainCommands.giveReversals(track, timetable) == true and driver.cab == 1 and #speeds == 1)
	_API.canSetTimetableText, _API.vehicleSetTimetable, _API.canReadCabs, _API.vehicleGetCabs = nil, nil, nil, nil
end)

T.finish()
