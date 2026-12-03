-- Replays how the vehicles of a session moved over the tracks, from its log file (.dsl), through the tracks and the train tracker
-- of this server, and prints what the tracker has found: where the front of each train is, and which tracks each train takes.
-- Compare the output before and after a change of the tracker or of the counting of the axles (see "Tools" in README.md).
-- Usage, from the root of the repository: luajit tools/replays/tracking.lua <project.json> <file.dsl> > before.txt
--
-- Only the vehicles, the occupancy of the tracks and the switches are replayed; nothing is dispatched. A vehicle tells the timetable it had
-- in the session. The log file holds the axles which have left the tracks as the server counted them then, so a session
-- recorded with an older way of counting replays that way.
local world = require("tools.lib.world")
local dsl = require("tools.lib.dsl")
local Protocol = require("lua.core.Protocol")

local projectPath, dslPath = arg[1], arg[2]
if not projectPath or not dslPath then
	io.stderr:write("Usage: luajit tools/replays/tracking.lua <project.json> <file.dsl>\n")
	os.exit(1)
end
world.loadProject(projectPath)
local Op = Protocol.Op
local messages, version = dsl.read(dslPath)

-- The vehicles by their names in the log file. Each one is a table which stands in for a vehicle of the simulator,
-- holding its timetable (see `_API` in `tools/lib/world.lua`).
---@type table<string, any>
local vehicles = {}
local function getVehicle(name)
	vehicles[name] = vehicles[name] or {}
	return vehicles[name]
end

local out = {}
local logged = 0
-- The lines of the train tracker written since the last call.
local function takeTrackerLines()
	for i = logged + 1, #world.log do
		local text = world.log[i].text
		if text:find("[TRAIN TRACKER]", 1, true) then
			table.insert(out, string.format("%5d %s", _Ticks, text))
		end
	end
	logged = #world.log
end

-- The tracks taken by each train, printed when they change.
local lastTracks = {}
local function takeTrainTracks()
	local tracker = _Obj.trainTracker
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(tracker.heads)) do
		local text = table.concat(tracker:getTracks(timetableID), " ")
		if text ~= (lastTracks[timetableID] or "") then
			table.insert(out, string.format("%5d %s: tracks %s", _Ticks, timetableID, text ~= "" and text or "-"))
			lastTracks[timetableID] = text
		end
	end
end

local unknownTracks = {}
local function getTrack(name)
	local track = name and _Obj:getTrack(name)
	if name and not track and not unknownTracks[name] then
		unknownTracks[name] = true
		io.stderr:write("The track " .. name .. " is not in the project\n")
	end
	return track
end

for i, message in ipairs(messages) do
	local op = message.op
	if op == Op.NEXT_TICK then
		takeTrainTracks()
		_Ticks = _Ticks + 1
	elseif op == Op.SET_VEHICLE_TIMETABLE and message[1] then
		getVehicle(message[1]).timetable = message[2]
	elseif op == Op.INC_TRACK_VEHICLE and message[2] then
		local track = getTrack(message[1])
		local vehicle = getVehicle(message[2])
		-- The server tells the timetable of a vehicle right after counting it, but it knew it already when counting it.
		local nextMessage = messages[i + 1]
		if nextMessage and nextMessage.op == Op.SET_VEHICLE_TIMETABLE and nextMessage[1] == message[2] then
			vehicle.timetable = nextMessage[2]
		end
		if track then
			track:addVehicle(vehicle)
		end
	elseif op == Op.DEC_TRACK_VEHICLE and message[2] then
		local track = getTrack(message[1])
		if track then
			track:removeVehicle(getVehicle(message[2]))
		end
	elseif op == Op.SET_SWITCH then
		-- The tracker follows the switches as they are set, see `TrainTracker:getTracks()`.
		local switch = message[1] and _Obj:getSwitch(message[1])
		if switch then
			switch.state = Protocol.decodeSwitchState(message[2], version)
		end
	elseif op == Op.SET_TRACK then
		local track = getTrack(message[1])
		local occupied = Protocol.decodeTrackState(message[2])
		if track and track.occupied ~= occupied then
			track.occupied = occupied
			if not occupied then
				-- As `Track:free()` does, which has sent the axles still counted as having left before this.
				track:clearVehicles()
			end
		end
	end
	takeTrackerLines()
end
takeTrainTracks()
print(table.concat(out, "\n"))
