-- Simulation objects: tracks, semaphores, blockades, reloading without duplicates, file helpers.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local Severity = require("lua.core.Utils.LogSeverity")

_Com = T.noop()
-- Counts how many handlers have been created for each event name.
local eventHandlers = {}
local trainNames = {}
_API = {
	eventCreate = function(_, name, delay, randomDelay, handler)
		eventHandlers[name] = eventHandlers[name] or {}
		table.insert(eventHandlers[name], handler)
	end,
	eventExists = function() return true end,
	eventDispatch = function() end,
	eventDispatchIfExists = function() end,
	trainGetName = function(_, vehicle) return trainNames[vehicle] end,
	vehicleGetSceneryName = function() return nil end,
}
_Obj = {getSemaphore = function() return nil end, getTimetable = function() return nil end, onSubstituteSignalGone = function() end, trainTracker = {onVehicleEnter = function() end, onVehicleLeave = function() end, onTrackFreed = function() end}}
local Track = require("lua.Track")
local Semaphore = require("lua.Semaphore")
local Blockade = require("lua.Blockade")
local Objects = require("lua.Objects")

-------------------------------------------------- Tracks
T.test("vehicle counting and the timetable of the train on a track", function()
	for _, case in ipairs({{"ROJ55101", "ROJ55101"}, {"none", "none"}, {"rozklad", "none"}, {"Rozklad", "none"}, {"", "none"}}) do
		local track = Track("T1")
		local vehicle = {}
		trainNames[vehicle] = case[1]
		track:addVehicle(vehicle)
		assert(track:getTimetable() == case[2], string.format("%q gave %s", case[1], tostring(track:getTimetable())))
		track:addVehicle(vehicle)
		track:removeVehicle(vehicle)
		assert(track.vehicles[vehicle] == 1)
		track:removeVehicle(vehicle)
		assert(track.vehicles[vehicle] == nil and track:getTimetable() == nil)
	end
end)

T.test("the vehicles cleared when a track is freed are removed in the client too", function()
	-- The client's count of the axles of each vehicle on each track, as the messages leave it.
	local counts = {}
	local function count(trackID, vehicleID, delta)
		local key = trackID .. "/" .. vehicleID
		counts[key] = (counts[key] or 0) + delta
		if counts[key] == 0 then
			counts[key] = nil
		end
	end
	local com = _Com
	_Com = setmetatable({
		incTrackVehicle = function(_, trackID, vehicleID) count(trackID, vehicleID, 1) end,
		decTrackVehicle = function(_, trackID, vehicleID) count(trackID, vehicleID, -1) end,
	}, {__index = com})
	local track, other = Track("T1"), Track("T2")
	local loco, car = {}, {}
	for i = 1, 4 do
		track:addVehicle(loco)
	end
	track:addVehicle(car)
	track:addVehicle(car)
	track:removeVehicle(car)
	other:addVehicle(car)
	track:free()
	_Com = com
	assert(next(track.vehicles) == nil)
	-- Only the vehicle on the other track is left, as it is in the server.
	local left = {}
	for key, axles in pairs(counts) do
		table.insert(left, key .. "=" .. axles)
	end
	assert(#left == 1 and left[1] == "T2/" .. tostring(car) .. "=1", table.concat(left, ", "))
end)

T.test("every axle leaving a track is counted, and the last one leaves after the track is freed", function()
	-- A delayed event waits in the queue of the simulator, which drops the calls of an event already waiting there.
	local delays = {}
	local eventCreate = _API.eventCreate
	-- Stands in for the queue of the simulator, and is put back below.
	---@diagnostic disable-next-line: duplicate-set-field
	_API.eventCreate = function(_, name, delay, randomDelay, handler)
		delays[name] = delay
		eventCreate(_, name, delay, randomDelay, handler)
	end
	local track = Track("T3")
	_API.eventCreate = eventCreate
	assert(delays["t3:inc"] == 0 and delays["t3:dec"] == 0, "the axles of a train passing in the same frame would be lost")
	local errors = {}
	local log = _Log
	_Log = {write = function(text, severity)
		if severity == Severity.ERROR then
			table.insert(errors, text)
		end
	end}
	-- A train of two vehicles with two axles each passes the track, in the order the simulator sends the events.
	local loco, car = {}, {}
	track:addVehicle(loco)
	track.occupied = true
	track:addVehicle(loco)
	track:addVehicle(car)
	track:removeVehicle(loco)
	track:addVehicle(car)
	track:removeVehicle(loco)
	assert(track.vehicles[loco] == nil and track.vehicles[car] == 2)
	track:removeVehicle(car)
	track:free()
	track:removeVehicle(car)
	assert(next(track.vehicles) == nil)
	assert(#errors == 0, table.concat(errors, "\n"))
	-- A vehicle which is not counted leaving a track which is still occupied is a count gone wrong.
	track:addVehicle(loco)
	track.occupied = true
	track:removeVehicle(car)
	_Log = log
	assert(#errors == 1 and errors[1]:find("already 0 axles"), table.concat(errors, "\n"))
end)

T.test("_IsNoTimetableName", function()
	assert(_IsNoTimetableName(nil) and _IsNoTimetableName("") and _IsNoTimetableName("none") and _IsNoTimetableName("Rozklad"))
	assert(not _IsNoTimetableName("ROJ55101"))
end)

-------------------------------------------------- Semaphores
T.test("semaphore fields: empty short speeds become nil, type fields do not overwrite the class type", function()
	local s = Semaphore("A", {type = SemaphoreType.TM, shortSpeed = {}})
	assert(s.shortSpeed == nil)
	assert(s.semaphoreType == SemaphoreType.TM and s:get_type() == "Semaphore")
	assert(s:getStopSpeed() == 5)
	local s2 = Semaphore("B", {shortSpeed = {[0] = 40}})
	assert(s2.shortSpeed and s2.shortSpeed[0] == 40)
end)

T.test("reloading a semaphore does not create its events again", function()
	eventHandlers = {}
	local s = Semaphore("C", {})
	s:setData({})
	s:setData({})
	for name, handlers in pairs(eventHandlers) do
		assert(#handlers == 1, name .. " has " .. #handlers .. " handlers")
	end
	assert(eventHandlers["c_s1"] and eventHandlers["c_wyg_sz"] and eventHandlers["c_uszk"])
end)

T.test("shape semaphore: one Sz-expiry handler both unreserves and stops", function()
	eventHandlers = {}
	local s = Semaphore("D", {shape = true})
	assert(#eventHandlers["d_sygsz_wyg90"] == 1)
	local unreserved = false
	s.unreserveAllTracks = function() unreserved = true end
	s.speed = 7
	eventHandlers["d_sygsz_wyg90"][1]()
	assert(unreserved and s.speed == s:getStopSpeed())
end)

T.test("whether a semaphore can show only the substitute signal for a train going on is asked of the simulator once, and again after it is loaded again", function()
	local asked = {}
	-- F has only the substitute signal. H, like MMz_G4, can show s5 when the next semaphore shows a signal to stop, but Sz when it lets
	-- the train on, or when there is no next one, so it shows only Sz too. I can show a signal to go on when the next one does too.
	local supported = {f_s1 = true, f_sz1 = true, h_s1 = true, h_s5 = true, h_sz1 = true, i_s1 = true, i_s2 = true, i_s5 = true, i_sz1 = true}
	local eventExists = _API.eventExists
	_API.eventExists = function(_, name)
		asked[#asked + 1] = name
		return supported[name] == true
	end
	local s = Semaphore("F", {})
	assert(s:showsOnlySubstitute() == true)
	local count = #asked
	assert(s:showsOnlySubstitute() == true and #asked == count, "asked again")
	s:setData({})
	assert(s:showsOnlySubstitute() == true and #asked > count, "not asked again after loading")
	-- For a semaphore without the substitute signal, only it is asked about.
	local g = Semaphore("G", {})
	asked = {}
	assert(g:showsOnlySubstitute() == false and table.concat(asked, ",") == "g_sz1,g_sz", table.concat(asked, ","))
	assert(Semaphore("H", {}):showsOnlySubstitute() == true, "s5 is shown only when the next semaphore shows a signal to stop")
	assert(Semaphore("I", {}):showsOnlySubstitute() == false)
	_API.eventExists = eventExists
end)

T.test("a substitute signal going out frees its tracks in the order of their IDs and tells the dispatchers which ones", function()
	eventHandlers = {}
	local s = Semaphore("E", {})
	local freed, told = {}, nil
	for _, id in ipairs({"T3", "T1", "T2"}) do
		s:reserveTrack({id = id, unreserve = function() table.insert(freed, id) end})
	end
	local onGone = _Obj.onSubstituteSignalGone
	_Obj.onSubstituteSignalGone = function(_, semaphoreID, trackIDs) told = semaphoreID .. ":" .. table.concat(trackIDs, ",") end
	eventHandlers["e_wyg_sz"][1]()
	_Obj.onSubstituteSignalGone = onGone
	assert(table.concat(freed, ",") == "T1,T2,T3", table.concat(freed, ","))
	assert(told == "E:T1,T2,T3", tostring(told))
end)

-------------------------------------------------- Blockades and reloading
local function makeBlockade(id, track)
	return {type = "sbl", bidirectional = false, blocks = {{track = track}}}
end

T.test("a destroyed blockade no longer reacts to its tracks", function()
	local track = Track("BT1")
	local b = Blockade("B1", makeBlockade("B1", track))
	b:destroy()
	local occupied = 0
	b.occupyBlock = function() occupied = occupied + 1 end
	track:call("busy")
	assert(occupied == 0)
end)

T.test("reloading a blockade replaces it instead of adding a second one", function()
	local objects = Objects()
	local track = Track("BT2")
	local old = objects:addBlockade("B2", makeBlockade("B2", track))
	local new = objects:addBlockade("B2", makeBlockade("B2", track))
	assert(objects:getBlockade("B2") == new)
	-- Only the new blockade may mark its block as occupied when the track becomes busy.
	track:call("busy")
	assert(new.occupiedBlocks[1] == true, "the new blockade did not react")
	assert(old.occupiedBlocks[1] == nil, "the old blockade still reacts")
	assert(new.blockadeType == "sbl" and new:get_type() == "Blockade" and new.direction == BlockadeDirection.FORWARD)
end)

T.test("a closed one-way blockade is set off, and gets its only direction back once it is opened", function()
	local b = Blockade("B5", makeBlockade("B5", Track("BT6")))
	b:setClosed(true)
	assert(b.direction == BlockadeDirection.OFF, tostring(b.direction))
	b:setDirection(BlockadeDirection.FORWARD)
	assert(b.direction == BlockadeDirection.OFF, "not turned by hand while closed, as it is one-way")
	b:setClosed(false)
	assert(b.direction == BlockadeDirection.FORWARD, tostring(b.direction))
	-- A bidirectional one stays off once opened, until a train is let onto it.
	local data = makeBlockade("B6", Track("BT7"))
	data.bidirectional = true
	local both = Blockade("B6", data)
	both:setClosed(true)
	both:setClosed(false)
	assert(both.direction == BlockadeDirection.OFF, tostring(both.direction))
end)

T.test("a bidirectional blockade keeps its direction when it is generated again", function()
	local objects = Objects()
	local track = Track("BT3")
	local data = makeBlockade("B3", track)
	data.bidirectional = true
	objects:addBlockade("B3", data):setDirection(BlockadeDirection.BACKWARD)
	local new = objects:addBlockade("B3", makeBlockade("B3", track))
	assert(new.direction == BlockadeDirection.FORWARD, "a blockade which is no longer bidirectional starts forward")
	data = makeBlockade("B3", track)
	data.bidirectional = true
	objects:addBlockade("B3", data):setDirection(BlockadeDirection.BACKWARD)
	data = makeBlockade("B3", track)
	data.bidirectional = true
	assert(objects:addBlockade("B3", data).direction == BlockadeDirection.BACKWARD)
end)

T.test("a blockade generated again tells the client the direction it keeps, and its blocks go from the end backwards", function()
	local objects = Objects()
	local tracks = {Track("BT4"), Track("BT5")}
	local function data()
		return {type = "sbl", bidirectional = true, blocks = {{track = tracks[1]}, {track = tracks[2]}}}
	end
	objects:addBlockade("B4", data()):setDirection(BlockadeDirection.BACKWARD)
	local setBlockade = _Com.setBlockade
	local sent = nil
	_Com.setBlockade = function(_, id, direction) sent = id .. ":" .. tostring(direction) end
	local new = objects:addBlockade("B4", data())
	_Com.setBlockade = setBlockade
	assert(sent == "B4:" .. tostring(BlockadeDirection.BACKWARD), tostring(sent))
	local freed = {}
	new.freeBlock = function(_, i) table.insert(freed, i) end
	new:init()
	assert(table.concat(freed, ",") == "2,1", "from the end backwards: " .. table.concat(freed, ","))
end)

-------------------------------------------------- File helpers
T.test("saveFile/loadFile do not change the default io handles", function()
	local before_in, before_out = io.input(), io.output()
	local path = os.tmpname()
	_Utils.saveFile(path, "abc")
	local got = _Utils.loadFile(path)
	os.remove(path)
	assert(got == "abc" and io.input() == before_in and io.output() == before_out)
end)

T.finish()
