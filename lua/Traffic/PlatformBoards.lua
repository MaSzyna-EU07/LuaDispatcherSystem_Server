local Class = require("lua.core.class")
local ServerTimetable = require("lua.Traffic.ServerTimetable")

---The platform boards of the station tracks: models of the scenery (`Tile.stationBoards`) which show the next passenger train stopping on their
---track, drawn by the script `tablica_pti` of the simulator, put on them as a texture event would (see `API:modelSetTexture()`).
---
---A board shows the train from `SHOW_BEFORE` before its arrival (its departure at its first station), delay included, until it has left;
---a train ending there until `ARRIVED_SHOWN` after its arrival, as coming from its first station. The track is the one the dispatcher has
---planned the train onto (see `TrainStep`), e.g. another one than in the timetable when that one is taken, or else the one of the timetable.
---Freight trains are not shown. A board without a train shows only its platform and track. A board gets a new texture only when what it
---shows changes.
---@class PlatformBoards : Class
---@overload fun(): PlatformBoards
local PlatformBoards = Class:derive("PlatformBoards")

---The script of the simulator which draws the boards, and the replaceable skin of the models it goes on.
PlatformBoards.SCRIPT = "make:scripts/tablica_pti"
PlatformBoards.SKIN = 1
---How many seconds before the arrival of a train its board shows it.
PlatformBoards.SHOW_BEFORE = 15 * 60
---How many seconds after the arrival at its final station a train ending there is still shown.
PlatformBoards.ARRIVED_SHOWN = 3 * 60
---The least delay shown on a board, in minutes.
PlatformBoards.DELAY_SHOWN = 5
---How often the boards are updated, in seconds; also at once when a timetable has been added or removed, e.g. when they are loaded at the start.
PlatformBoards.INTERVAL = 60

---Creates the boards, none showing anything yet.
function PlatformBoards:new()
	---The texture each board shows, keyed by the name of its model.
	---@type table<string, string>
	self.shown = {}
	---How many timetables there were at the last update.
	---@type integer?
	self.timetableCount = nil
end

---Updates the boards, every `INTERVAL` seconds or when the number of timetables has changed, if the simulator can put the textures
---(see `API:canSetModelTexture()`). Called every second.
function PlatformBoards:update()
	local count = #_Obj:getTimetableList()
	if (_Ticks % PlatformBoards.INTERVAL ~= 0 and count == self.timetableCount) or not _API:canSetModelTexture() then
		return
	end
	self.timetableCount = count
	for i, schematic in ipairs(_Obj:getSchematics()) do
		for j, station in ipairs(_Utils.tableGetSortedKeys(schematic.index.stations)) do
			local data = schematic.index.stations[station]
			for k, track in ipairs(_Utils.tableGetSortedKeys(data.boards)) do
				self:show(data.boards[track], PlatformBoards.getTexture(station, track, data.platforms[track]))
			end
		end
	end
end

---Puts the given texture on the given boards which do not show it yet.
---@private
---@param models string[] The names of the models of the boards.
---@param texture string The texture.
function PlatformBoards:show(models, texture)
	for i, model in ipairs(models) do
		if self.shown[model] ~= texture then
			self.shown[model] = texture
			_API:modelSetTexture(model, PlatformBoards.SKIN, texture)
		end
	end
end

---Returns the texture of the boards of the given track of the given station: the next train stopping there, see `PlatformBoards.findTrain()`.
---@param station string The station name.
---@param track string The number of the track.
---@param platform string? The number of its platform.
---@return string
function PlatformBoards.getTexture(station, track, platform)
	local values = {peron = platform or "", tor = track}
	local timetable, index, delay = PlatformBoards.findTrain(station, track)
	if timetable and index and delay then
		local entry = timetable.stations[index]
		local final = index == #timetable.stations
		-- The stops between, in the order of the run: from the first station for a train ending there.
		local via = {}
		local from, to = index + 1, #timetable.stations - 1
		if final then
			from, to = 2, index - 1
		end
		for i = from, to do
			if ServerTimetable.isStop(timetable.stations[i]) then
				table.insert(via, timetable.stations[i].name)
			end
		end
		values["do"] = final and timetable.stations[1].name or timetable:getFinalStationName()
		values.przez = #via > 0 and table.concat(via, ", ") or nil
		local time = final and entry.arrival or entry.departure
		assert(time, "a stop found by `findStop()` has a time")
		values.godzina = PlatformBoards.formatTime(time)
		values.numer = PlatformBoards.getNumber(timetable)
		values.nazwa = timetable.name
		values.opoznienie = delay >= PlatformBoards.DELAY_SHOWN and tostring(delay) or nil
		values.koniec = final and "1" or nil
	end
	local parts = {}
	for i, key in ipairs({"peron", "tor", "do", "przez", "godzina", "numer", "nazwa", "opoznienie", "koniec"}) do
		if values[key] then
			table.insert(parts, key .. "=" .. PlatformBoards.encode(values[key]))
		end
	end
	return PlatformBoards.SCRIPT .. "?" .. table.concat(parts, "&")
end

---Returns the next passenger train stopping on the given track of the given station, which is to be shown now: its timetable, the index
---of the station in it and its delay in minutes. The one expected first, delay included, if there are more of them.
---@param station string The station name.
---@param track string The number of the track.
---@return ServerTimetable?, integer?, integer?
function PlatformBoards.findTrain(station, track)
	local now = _CurrentTime:getInt()
	local best, bestIndex, bestDelay, bestTime = nil, nil, nil, nil
	for i, id in ipairs(_Obj:getTimetableList()) do
		local timetable = _Obj:assertGetTimetable(id)
		if timetable:getPriority() >= 2 then
			local index = PlatformBoards.findStop(timetable, station) or 0
			local entry = timetable.stations[index]
			local time = entry and (entry.arrival or entry.departure)
			if entry and time and PlatformBoards.getTrack(timetable, index) == track then
				local delay = PlatformBoards.getDelay(timetable, index, now)
				local expected = time:getInt() + delay * 60
				local shown = now >= expected - PlatformBoards.SHOW_BEFORE
				if entry.arrivalAct and index == #timetable.stations then
					shown = now < entry.arrivalAct:getInt() + PlatformBoards.ARRIVED_SHOWN
				end
				if shown and (not bestTime or expected < bestTime) then
					best, bestIndex, bestDelay, bestTime = timetable, index, delay, expected
				end
			end
		end
	end
	return best, bestIndex, bestDelay
end

---Returns the index of the given station in the given timetable, where the train stops (or starts) and which it has not left yet,
---or `nil` if there is none.
---@param timetable ServerTimetable The timetable.
---@param station string The station name.
---@return integer?
function PlatformBoards.findStop(timetable, station)
	for i, entry in ipairs(timetable.stations) do
		if entry.name == station and not entry.departureAct and (i == 1 or ServerTimetable.isStop(entry)) then
			return i
		end
	end
	return nil
end

---Returns the track the train of the given timetable stops on at its station of the given index: the one it goes to from its parking track
---instead of its own one, to start from there (see `Parking:getOtherStationTrack()`), the one its dispatcher has planned it onto,
---or else the one of its timetable.
---@param timetable ServerTimetable The timetable.
---@param index integer The index of the station.
---@return string?
function PlatformBoards.getTrack(timetable, index)
	local entry = timetable.stations[index]
	local parking = index == 1 and _Obj:getParking(timetable.id)
	local otherTrack = parking and parking:getOtherStationTrack()
	if otherTrack then
		return otherTrack
	end
	local schematic = _MapIndex:getSchematicForStation(entry.name)
	local train = schematic and schematic.dispatcher and schematic.dispatcher.trains[timetable.id]
	if train then
		for i, step in ipairs(train.steps) do
			if step.entry == entry and step.tile.stationTrack then
				return step.tile.stationTrack
			end
		end
	end
	return entry.track
end

---Returns the delay of the train of the given timetable at its station of the given index, in whole minutes, see `ServerTimetable:getDelay()`.
---@param timetable ServerTimetable The timetable.
---@param index integer The index of the station.
---@param now integer The current time, as `Time:getInt()`.
---@return integer
function PlatformBoards.getDelay(timetable, index, now)
	return math.floor(timetable:getDelay(index, now) / 60)
end

---Returns the number of the train for its board: its category and the digits of its timetable ID, e.g. `IC 1026` for `EIE1026`, or the ID
---if its category is not known.
---@param timetable ServerTimetable The timetable.
---@return string
function PlatformBoards.getNumber(timetable)
	local digits = timetable.id:match("%d+$")
	if timetable.category and digits then
		return timetable.category .. " " .. digits
	end
	return timetable.id
end

---Returns the given time as the board shows it, e.g. `4:39`.
---@param time Time The time.
---@return string
function PlatformBoards.formatTime(time)
	return string.format("%d:%02d", time.h, time.m)
end

---Returns the given value as it goes into the texture name: without the characters which would split it (`&`, `=`, `?`) or cut the name
---(`|`), and with the spaces as `_`, which the script turns back into spaces.
---@param value string The value.
---@return string
function PlatformBoards.encode(value)
	return (value:gsub("[&=?|]", ""):gsub(" ", "_"))
end

return PlatformBoards
