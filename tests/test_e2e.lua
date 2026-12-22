-- End-to-end test of the timetable, switch and semaphore messages: this server writes the bytes, the client's real parser reads them.
-- Needs the client repository: set `CLIENT_PATH` to it, e.g. `CLIENT_PATH=../KolejarzTest2 luajit tests/run.lua`.
local T = dofile("tests/helper.lua")
local SERVER, CLIENT = ".", os.getenv("CLIENT_PATH")
if not CLIENT or not io.open(CLIENT .. "/Communication/Communication.lua", "r") then
	print("  SKIP: set CLIENT_PATH to the client repository to run this test")
	os.exit(0)
end
-- Client modules first: both repositories have modules of the same name, e.g. `Objects`.
package.path = CLIENT .. "/?.lua;" .. package.path
local Time = require("lua.core.Time")
local Protocol = require("lua.core.Protocol")

local serverCom = dofile(SERVER .. "/lua/Communication/Communication.lua")()
local clientCom = dofile(CLIENT .. "/Communication/Communication.lua")()
-- The client's `Objects`, which LuaLS takes for the server's, as both are called so.
---@diagnostic disable-next-line: different-requires
local Objects = require("Objects")
local State = require("lua.core.Enums.TimetableStopState")

local stream = ""
serverCom.send = function(_, s) stream = stream .. s end

-- Shared mocks: the server's timetable needs schematics, the client needs vehicles.
local vehicles = {}
local stationTracks = {st_kotun = "Kotuń"}
local serverObj = {
	getSchematicList = function() return {"S"} end,
	assertGetSchematic = function() return {index = {getTrack = function(_, id) return stationTracks[id] and {stationID = stationTracks[id]} or {} end}} end,
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end,
}
-- Typed as a table, so that LuaLS does not check it against the server's `Objects`.
local clientObj = Objects() --[[@as table]]
_Obj = serverObj
-- The line tracks are not on the schematic of the stations.
_MapIndex = {getSchematicForStation = function() return {index = {getTrack = function() return nil end}} end, getStationForTrack = function(_, id) return stationTracks[id] end}
local status = nil
_UI = {bottomPane = {setStatus = function(_, text) status = text end, setTime = function() end}}

local function check(name, condition)
	T.test(name, function() assert(condition) end)
end

local function feed(bytes)
	clientCom.readData = {step = "validate", byteCounter = 0}
	for i = 1, #bytes do clientCom:readByte(bytes:sub(i, i)) end
end

-------------------------------------------------- Server side
_Com = serverCom
serverCom:sendHeader()
serverCom:setRandomSeed(12345)
serverCom:setSimTime(Time.dhms(1, 9, 5, 0))
-- The messages for replaying a session, which the client only reads.
serverCom:recordSimEvent("loop", nil, false)
serverCom:recordSimEventEnd()
serverCom:recordSimProjectFile("scenery/luascript/test.json", '{"version": 6, "stations": {}}')
serverCom:recordSceneryScriptResumed()
serverCom:recordClientCommand("s SA 1")
serverCom:recordSimVehicleName("veh0", "ROJ1")
serverCom:recordSimMemcellValue("__simulation.time", {num1 = 9, num2 = 5})
serverCom:recordSimEventExists("sa_s1", true)
serverCom:recordDispatchSimEvent("sa_s1", "veh0", 0.001)
serverCom:recordSendVehicleCommand("veh0", {str = "Shunt", num1 = -3, num2 = 3})
serverCom:recordUpdateSimMemcell("cell", {str = "x"})
serverCom:recordSpawnTrainset("trainset none t1 0 0\nendtrainset")
serverCom:initSemaphore("SA", 0)
serverCom:initSemaphore("SB", 0)
serverCom:setSemaphore("SA", math.huge, nil, "s2")
serverCom:setSemaphore("SB", -1, 40, "s1")
serverCom:setSemaphoreSigns("SA", true, true)
serverCom:setSemaphoreSigns("SB", false, false)
serverCom:initSwitch("J1")
serverCom:initSwitch("J2")
serverCom:setSwitch("J1", true, false)
serverCom:setSwitch("J2", false, true)
serverCom:initVehicle("veh1")
serverCom:initVehicle("veh2")
local Timetable = dofile(SERVER .. "/lua/Traffic/ServerTimetable.lua")
local data = {category = "ROJ", stations = {
	{name = "Siedlce", track = "1", stopTime = 1},
	{name = "Kotuń", travelTime = 5, km = 12.345, speed = 100, tracks = 1},
}}
Timetable("ROJ1", data, "10:30")
local timetable = Timetable("ROJ1", data, "10:30") -- issued again: must reset, not duplicate
_CurrentTime = Time.hm(10, 32)
timetable:onFrontEntered("line1")
_CurrentTime = Time.hm(10, 37)
timetable:onFrontEntered("st_kotun")
serverCom:setVehicleTimetable("veh1", "ROJ1")
serverCom:setVehicleTimetable("veh2", "SCN7") -- timetable known only by name
-- The consist of SCN7 is told, and then forgotten, as its vehicles go on under another number; nothing is told for one never known.
serverCom:setTrainConsist("SCN7", {{vehicle = "veh2", reversed = false}}, 20)
serverCom:setTrainConsist("SCN7", {}, nil)
serverCom:setTrainConsist("NONE1", {}, nil)
serverCom:initBlockade("BL")
serverCom:setBlockadeQueue("BL", "ROJ1,1,0,34800,6,Warszawa Rembertów")
serverCom:setTrainStatus("ROJ1", "Rem", true, {reason = 8, by = "Warszawa Rembertów t4", since = Time.hm(10, 49):getInt()})
local Message = require("lua.core.Message")
serverCom:notify(Message("return.goesBack", {train = "ROJ1", number = "ROJ0", time = "10:30"}))
serverCom:setTrainStatus("ROJ0", "Rem", true, {reason = 16, by = Message("plan.noWayOut"), since = Time.hm(10, 50):getInt()})
serverCom:setShuntingTasks("Rem 1", require("lua.core.TimetableFile").encodeShuntingProgram({id = "Rem 1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}}))
serverCom:setShuntingProgram("Rem 1", "SM42-550", {state = 2, index = 1, count = 1, reason = 10, by = "pociąg R1 odjechał", since = Time.hm(9, 5):getInt(), pending = true, removing = false})
serverCom:setShuntingTasks("P2", "{}")
serverCom:setShuntingTasks("P2", nil)
serverCom:nextTick()

-------------------------------------------------- Client side
_Obj = clientObj
feed(stream)
vehicles = clientObj.vehicles:getItems()
check("stream fully parsed (back in the function step)", clientCom.readData.step == "function")
check("the seed and the time of day 1", clientCom.randomSeed == "12345" and clientCom.time == Time.dhms(1, 9, 5, 0))
check("semaphore speeds: Vmax without a next speed, dimmed with 40 next", clientObj:getSemaphore("SA").speed == math.huge and clientObj:getSemaphore("SA").next == nil and clientObj:getSemaphore("SB"):isDim() and clientObj:getSemaphore("SB").next == 40)
check("semaphore signs: W24 and W26 of the suburban tracks on SA, W26 of the long-distance ones on SB", clientObj:getSemaphore("SA").w24 == true and clientObj:getSemaphore("SA").w26 == true and clientObj:getSemaphore("SB").w24 == false and clientObj:getSemaphore("SB").w26 == false)
check("the trains waiting to go onto a blockade, with why they wait", clientObj:getBlockade("BL") ~= nil and #clientObj:getBlockade("BL").queue == 1
	and clientObj:getBlockade("BL").queue[1].timetableID == "ROJ1" and clientObj:getBlockade("BL").queue[1].by == "Warszawa Rembertów")
check("a consist forgotten is gone, and nothing is told for a train never known", clientObj.trainConsists.SCN7 == nil and clientObj:getTimetable("NONE1") == nil)
check("a message is told to the client in Polish", stream:find("Pociąg ROJ1 wraca jako ROJ0 o 10:30", 1, true) ~= nil and not stream:find("goes back as", 1, true))
check("a shunting program with its tasks and its state, and one removed", clientObj.shuntingPrograms["Rem 1"] ~= nil and clientObj.shuntingPrograms["Rem 1"].data.tasks[1].to == "B"
	and clientObj.shuntingPrograms["Rem 1"].status.state == 2 and clientObj.shuntingPrograms["Rem 1"].status.by == "pociąg R1 odjechał"
	and clientObj.shuntingPrograms["Rem 1"].status.pending and not clientObj.shuntingPrograms["Rem 1"].status.removing and clientObj.shuntingPrograms["Rem 1"].status.time == nil and clientObj.shuntingPrograms["Rem 1"].status.since == Time.hm(9, 5) and clientObj.shuntingPrograms.P2 == nil)
check("why a train cannot go on is told in Polish", clientObj.trainStatuses.ROJ0 ~= nil and clientObj.trainStatuses.ROJ0.Rem.by == "nie znaleziono drogi wyjazdu z tego schematu")
check("the status of a train on a schematic", clientObj.trainStatuses.ROJ1 ~= nil and clientObj.trainStatuses.ROJ1.Rem ~= nil
	and clientObj.trainStatuses.ROJ1.Rem.reason == 8 and clientObj.trainStatuses.ROJ1.Rem.entered and clientObj.trainStatuses.ROJ1.Rem.since == Time.hm(10, 49))
check("switch states: J1 in \"+\", J2 forced in \"-\"", clientObj:getSwitch("J1").state == true and not clientObj:getSwitch("J1").forced and clientObj:getSwitch("J2").state == false and clientObj:getSwitch("J2").forced)
local train = clientObj:getTimetable("ROJ1")
check("timetable ROJ1 exists and is a core Timetable", train ~= nil and train.getStopState ~= nil)
check("header", train.category == "ROJ" and train.name == nil and train.line == nil)
check("re-issued timetable has 2 stations, not 4", #train.stations == 2)
local s1, s2 = train.stations[1], train.stations[2]
-- The stopping time of the first station does not count: the train departs at the start.
check("stop 1 planned data", s1.name == "Siedlce" and s1.track == "1" and s1.arrival == Time.hm(10, 30) and s1.departure == Time.hm(10, 30) and s1.speed == nil and s1.km == nil and s1.tracks == nil)
check("stop 2 planned data (UTF-8 name, km, speed, tracks, no departure)", s2.name == "Kotuń" and s2.track == nil and s2.arrival == Time.hm(10, 35) and s2.departure == nil and s2.speed == 100 and s2.km == 12.345 and s2.tracks == 1)
check("stop 1 progress: departed at 10:32", s1.arrivalAct == nil and s1.departureAct == Time.hm(10, 32))
check("stop 2 progress: arrived at 10:37", s2.arrivalAct == Time.hm(10, 37) and s2.departureAct == nil)
check("current stop is 2", train.currentStation == 2)
check("first/final station", train:getFirstStationName() == "Siedlce" and train:getFinalStationName() == "Kotuń")
check("stop states: served, current (final station)", train:getStopState(1) == State.SERVED and train:getStopState(2) == State.CURRENT)
check("stops at a station", #clientObj:getStationStops("Kotuń") == 1 and #clientObj:getStationStops("Mrozy") == 0)
check("vehicle 1 has timetable ROJ1", vehicles.veh1.timetableID == "ROJ1" and vehicles.veh1:getTimetable() == train)
check("vehicle 2 has a name-only timetable", vehicles.veh2.timetableID == "SCN7" and not vehicles.veh2:getTimetable():hasStations())
check("name-only timetable is not listed for any station", #clientObj:getStationStops("Siedlce") == 1)

-- Times past midnight and on later days survive the round trip.
stream = ""
serverCom:setTimetableStopProgress("ROJ1", 1, Time.dhms(1, 0, 15, 30), nil)
clientCom.readData.step = "function"
for i = 1, #stream do clientCom:readByte(stream:sub(i, i)) end
check("time on day 1 survives the round trip", train.stations[1].arrivalAct == Time.dhms(1, 0, 15, 30))

-------------------------------------------------- Versions
clientObj:clear()
status = nil
feed(string.char(0x70, 0xA0, 0xE0, 0x07, 0x05, 0x00, 0x00, 0xFF, 0xFF))
-- The status of a connection is shown by `com.updateStatus()` once a portion of the file has been read, which `feed()` does not do.
check("older server (5.0) is accepted", clientCom.readData.step == "function" and status ~= "Błąd! (Wersja)")
-- A minor version newer than the one of this code.
feed(string.char(0x70, 0xA0, 0xE0, 0x07, 0x05, Protocol.VERSION[2] + 1, 0x00, 0xFF, 0xF7, 0x41, 0x00))
check("newer server (5.x+1) is rejected and further bytes are ignored", clientCom.readData.step == "unsupported" and status == "Błąd! (Wersja)" and clientObj:getTimetable("A") == nil)
feed(string.char(0x70, 0xA0, 0xE0, 0x07, 0x06, 0x00, 0x00, 0xFF))
check("different major version (6.0) is rejected", clientCom.readData.step == "unsupported")

T.finish()
