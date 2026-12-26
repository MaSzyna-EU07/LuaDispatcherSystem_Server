local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Timetable = require("lua.core.Timetable")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local TrainWays = require("lua.core.TrainWays")
local TimetableFile = require("lua.core.TimetableFile")
local Parking = require("lua.Shunting.Parking")
local EntrySchedule = require("lua.Traffic.EntrySchedule")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local ShuntingProgram = require("lua.Shunting.ShuntingProgram")
local Pathfinder = require("lua.core.Pathfinder.Pathfinder")
local PathMode = require("lua.core.Enums.PathMode")

---The timetables of the project and the circulations of the trains, known ahead, from the file next to the project, e.g.
---`lk2dev_timetables.json`: each train goes through the timetables of its circulation one after another. A circulation starts when
---the session starts (see `:update()`), from the timetable going on or coming next then, and each timetable finished gives the train the next one
---(see `ReturnTimetables.getNext()`), at its time from the file.
---
---The file: `{"version": 1, "timetables": {<number>: <timetable>}, "circulations": [<circulation>]}`. A timetable is the data of the command `ttd`,
---with its start: `"09:40"`, or `"06:10+1"` for the given number of days after the first timetable of its circulation. Without the days,
---a timetable starts on the first day it can after the arrival of the timetable before it.
---A circulation: `{"id": "EN57-1", "start": <start>, "timetables": [<number>, ...]}`, where the start is the track the train stands on,
---`{"track": "WWO_It5"}`, also with its trainset, `{"track": ..., "trainset": "trainset ... endtrainset"}`, which the server puts on the tracks
---then, or an end of the scenery it comes in through, `{"sceneryEnd": "Nmo E_N", "trainset": ...}` (see `EntrySchedule`).
---The file may also have `"trainsets"`: the trainsets of no circulation, e.g. of a shunting locomotive, put on the tracks when the session starts,
---and `"shunting"`: the shunting programs (see `ShuntingProgram`).
---A circulation may be of a locomotive or of a group of cars only (`"part"`, see `TimetableFile.PARTS`): a timetable whose cars go on to another
---timetable than its locomotive has the locomotive changed after it (see `:getExchange()`, `LocoChange`). A timetable may have several circulations
---of cars, each of a group: where some go on with the locomotive, or end with it, and the others do not, the train is split (see `ReturnTimetables:splitCars()`),
---also at a station on its way, where the next timetable of a group starts (see `:getSplitOnTheWay()`, `TrainShunting`). A group waiting
---for a train is taken by it with its own locomotive (see `:getJoin()`): at its first station, or at a station on its way, where the timetable
---of the group before ends; the groups from several trains or starts one after another, each at the end of the train it can be left from
---(see `TimetableFile.orderJoins()`).
---The cars of a circulation starting on a track, and the ones left by their locomotive, wait there for the locomotive of their next timetable
---(see `:getWaitingCars()`), or for the train taking them.
---@class Circulations : Class
---@overload fun(): Circulations
local Circulations = Class:derive("Circulations")

---After how many seconds without a train on the track of the start of a circulation the client is told, see `:update()`.
local START_WAIT_LIMIT = 2 * 60

---@alias CirculationStart {track: string?, sceneryEnd: string?, trainset: string?}
---@alias Circulation {id: string, start: CirculationStart, timetables: string[], parking: number?, carrier: string?, part: string?, vehicles: string[]?}
---@alias CirculationTimes {start: Time, arrival: Time, departure: Time?}[]
---How the train of a timetable is split once it has finished it, see `Circulations:getExchange()`.
---@alias CirculationExchange {next: LocoChangeNext?, carsNext: string?, circulation: string, carrier: string?, alone: boolean?, split: {vehicles: string[]?}?, cars: CirculationCars?}
---The cars the locomotive leaves: from how many minutes of a layover they are parked, 0 for never, their carrier, if they have one in common,
---and when their next timetable starts, if they have one, see `Circulations:getCarsLeft()`.
---@alias CirculationCars {parking: number, carrier: string?, start: Time?}

---Creates the register, with no timetables.
function Circulations:new()
	---The data of each timetable of the file, keyed by its number.
	---@type table<string, table>
	self.timetables = {}
	---The circulations of the file which are not disabled, in its order.
	---@type Circulation[]
	self.circulations = {}
	---The circulation of each timetable and its place there, keyed by the number of the timetable: of the whole train, or of its locomotive,
	---whose driver drives the train.
	---@type table<string, {circulation: Circulation, index: integer}>
	self.byTimetable = {}
	---The circulations of the groups of cars of each timetable which has them (see `TimetableFile.PARTS`), and their places there, keyed by the number
	---of the timetable.
	---@type table<string, {circulation: Circulation, index: integer}[]>
	self.carsByTimetable = {}
	---The tracks the cars wait on for the locomotive or the train of their next timetable, keyed by its number, then by the station
	---(`"?"` if not known), and then by where they come from (see `TimetableFile.getOrigin()`), see `:getWaitingCars()`.
	---@type table<string, table<string, table<string, string>>>
	self.waitingCars = {}
	---The tracks the waiting cars have been parked from by their locomotive (see `LocoChange`), keyed by the parking tracks they wait on.
	---@type table<string, string>
	self.carsParkedFrom = {}
	---The times of the timetables of each circulation, keyed by its ID, once found, see `:getTimes()`.
	---@type table<string, CirculationTimes>
	self.times = {}
	---How each circulation has been started, keyed by its ID, see `:update()`: the timetable it starts with, whether its trainset
	---has been put on the tracks, since when it has been waited for, whether the client has been told it does not come, and whether it has started.
	---@type table<string, {index: integer, spawned: boolean, waitingSince: integer?, told: boolean, done: boolean}>
	self.starts = {}
	---The trainsets of no circulation, put on the tracks when the session starts, see `:update()`.
	---@type string[]
	self.trainsets = {}
	---Whether those trainsets have been put on the tracks.
	self.trainsetsSpawned = false
	---The data of the shunting programs of the file, and the programs, in its order, see `ShuntingProgram`.
	---@type table[]
	self.shunting = {}
	---@type ShuntingProgram[]
	self.shuntingPrograms = {}
	---The path of the project file the file has been loaded for, so that its shunting programs can be loaded again (see `:reloadShunting()`).
	---@type string?
	self.projectPath = nil
end

---Returns the path of the file of the timetables of the given project file, e.g. `scenery/luascript/lk2dev_timetables.json`.
---@param projectPath string The path of the project file, e.g. `scenery/luascript/lk2dev.json`.
---@return string
function Circulations.getPath(projectPath)
	return (projectPath:gsub("%.json$", "")) .. "_timetables.json"
end

---Reads the start of a timetable, see `TimetableFile.parseStart()`.
Circulations.parseStart = TimetableFile.parseStart

---Returns how long the given timetable takes, see `TimetableFile.getDuration()`.
Circulations.getDuration = TimetableFile.getDuration

---Loads the file of the timetables of the given project file, if there is one, and checks it (see `:check()`). The client is told
---what is wrong with it, and how many timetables and circulations it has. The file is written to the log of the session too, so that
---the session can be replayed (see `SessionRecorder:onProjectFile()`).
---@param projectPath string The path of the project file.
function Circulations:load(projectPath)
	local path = Circulations.getPath(projectPath)
	local text = _Recorder:onProjectFile(path, _Utils.loadFile(path))
	self:new()
	self.projectPath = projectPath
	if not text then
		_Log.write("No timetables file: " .. path, Severity.INFO)
		return
	end
	local success, data = pcall(_Utils.decodeJson, text, path)
	if not success or type(data) ~= "table" then
		_Com:notify(Message("circulations.badFile", {file = path, problem = tostring(data)}), NotificationColor.RED)
		return
	end
	self:setData(data)
	local problems = self:check()
	for i, problem in ipairs(problems) do
		_Com:notify(problem, NotificationColor.RED)
	end
	local message = Message("circulations.loaded", {timetables = _Utils.tableCountKeys(self.timetables), circulations = #self.circulations})
	_Com:notify(message, NotificationColor.GREEN, Severity.SUCCESS)
end

---Takes the timetables, the circulations which are not disabled (see `TimetableFile.isDisabled()`), the trainsets and the shunting programs
---of the given data of the file.
---@param data table The data of the file.
function Circulations:setData(data)
	self.timetables = _Utils.asTable(data.timetables)
	-- A disabled circulation is as if it was not there: not checked, not started, and giving no next timetables.
	self.circulations = TimetableFile.getEnabledCirculations(data)
	self.trainsets = _Utils.asTable(data.trainsets)
	self.shunting = _Utils.asTable(data.shunting)
	self.shuntingPrograms = {}
	for i, program in ipairs(self.shunting) do
		local created = ShuntingProgram(_Utils.asTable(program))
		created:sendTasks()
		table.insert(self.shuntingPrograms, created)
	end
	self.byTimetable, self.carsByTimetable = {}, {}
	for i, circulation in ipairs(self.circulations) do
		local cars = TimetableFile.getPart(circulation) == "cars"
		for j, number in ipairs(_Utils.asTable(circulation.timetables)) do
			if cars then
				self.carsByTimetable[number] = self.carsByTimetable[number] or {}
				table.insert(self.carsByTimetable[number], {circulation = circulation, index = j})
			else
				self.byTimetable[number] = self.byTimetable[number] or {circulation = circulation, index = j}
			end
		end
	end
end

---Returns what is wrong with the timetables, the circulations and the shunting programs, see `TimetableFile.check()`, and on the map: the final
---station of each timetable or an end of the scenery towards it is on the map (see `TrainWays.getTarget()`), with a way there through the map
---(see `Circulations.checkMapWay()`), no timetable leaves out a station
---of the map its train passes (see `TimetableFile.findMissingStations()`), the start of each circulation is a track
---which exists, or an end of the scenery letting the trains in, with the track behind it, and the tracks of each task of a shunting program
---have shunting targets on one schematic.
---@return Message[]
function Circulations:check()
	return TimetableFile.check({timetables = self.timetables, circulations = self.circulations, shunting = self.shunting, trainsets = self.trainsets}, {
		mapIndex = _MapIndex,
		getShuntingSchematic = function(trackID)
			return _MapIndex:getShuntingSchematicForTrack(trackID)
		end,
		getStationForTrack = function(trackID)
			return _MapIndex:getStationForTrack(trackID)
		end,
		checkTimetable = function(number, data)
			if not TrainWays.getTarget(Circulations.preview(number, data)) then
				return Message("circulations.notOnMap", {train = number, station = tostring(data.stations[#data.stations].name)})
			end
			return Circulations.checkMapWay(number, data)
		end,
		checkStart = function(start, problem)
			self:checkStart(start, problem)
		end,
	})
end

---Tells the given function what is wrong on the map with the given start of a circulation, see `:check()`.
---@private
---@param start CirculationStart The start of the circulation.
---@param problem fun(message: Message) Takes a problem.
function Circulations:checkStart(start, problem)
	if start.track then
		if not _Obj:getTrack(start.track) then
			problem(Message("circulations.unknownTrack", {track = tostring(start.track)}))
		end
	elseif start.sceneryEnd then
		local schematic, exitID = Circulations.getSceneryEnd(start.sceneryEnd)
		local tile, endProblem = nil, nil
		if schematic and exitID then
			-- As when the entry is planned, see `EntrySchedule:plan()`.
			tile, endProblem = EntrySchedule.checkEnd(schematic, exitID)
		end
		if not tile then
			problem(endProblem or Message("circulations.unknownSceneryEnd", {["end"] = tostring(start.sceneryEnd)}))
		end
	end
end

---Returns the schematic and the exit ID of the end of the scenery given as `"<schematic> <exit>"`, e.g. `"Nmo E_N"`, or `nil` if there is
---no such schematic. Whether the exit is an end the trains can come in through is checked by `EntrySchedule.checkEnd()`.
---@private
---@param text string The end of the scenery.
---@return Schematic?, string?
function Circulations.getSceneryEnd(text)
	local shortcut, exitID = tostring(text):match("^(%S+)%s+(%S+)$")
	local schematic = shortcut and _Obj:getSchematic(shortcut)
	if not schematic then
		return nil
	end
	return schematic, exitID
end

---Returns what is wrong with the way of the given timetable through the map, whose target is on it (see `TrainWays.getTarget()`): there is
---none from its first station on the map (see `TrainWays.getMapPath()`), e.g. as an exit on the way has no track ID, so that its train would
---stay there. Returns `nil` if there is a way, or no station of the timetable is on the map, so that where it comes in is not known.
---@param number string The number of the timetable.
---@param data table The timetable data.
---@return Message?
function Circulations.checkMapWay(number, data)
	if data.stations then
		for i, station in ipairs(data.stations) do
			local schematic = _MapIndex:getSchematicForStation(station.name)
			if schematic then
				if not TrainWays.getMapPath(Circulations.preview(number, data), schematic, nil) then
					return Message("circulations.noMapWay", {train = number, station = tostring(station.name)})
				end
				return nil
			end
		end
	end
	return nil
end

---Returns the given timetable of the file as a timetable of CORE, not issued, for planning: e.g. its way (see `TrainWays.getTarget()`).
---Its times start at midnight: they only tell where the train stops, which is where it may change its direction (see `MapWaypoint.stops`).
---@param number string The number of the timetable.
---@param data table The timetable data.
---@return Timetable
function Circulations.preview(number, data)
	local preview = Timetable(number)
	preview:setHeader(data.category, data.name, data.line)
	for i, entry in ipairs(TimetableFile.getEntries(data, Time.hm(0, 0))) do
		preview:setStop(i, entry)
	end
	return preview
end

---Returns the times of the timetables of the given circulation, see `TimetableFile.findTimes()`, or `nil` if a timetable of it is not in the file
---or has no valid start.
---@private
---@param circulation Circulation The circulation.
---@param now Time? The current time.
---@return CirculationTimes?
function Circulations:findTimes(circulation, now)
	return TimetableFile.findTimes(self.timetables, _Utils.asTable(circulation.timetables), now)
end

---Returns the times of the timetables of the given circulation (see `:findTimes()`), found once, from the current time.
---@param circulation Circulation The circulation.
---@return CirculationTimes?
function Circulations:getTimes(circulation)
	local id = tostring(circulation.id)
	self.times[id] = self.times[id] or self:findTimes(circulation, _CurrentTime)
	return self.times[id]
end

---Returns the timetable which comes after the given one in its circulation: its number, its data, when it starts, and the circulation,
---or `nil` if there is none.
---@param timetableID string The number of the timetable.
---With the parking of the circulation (see `TimetableFile.PARKING_DEFAULT`) and its carrier, if they are given.
---@return {number: string, data: table, start: Time, circulation: string, parking: number?, carrier: string?}?
function Circulations:getNext(timetableID)
	local place = self.byTimetable[timetableID]
	local number = place and place.circulation.timetables[place.index + 1]
	local times = place and self:getTimes(place.circulation)
	if not number or not times or not self.timetables[number] then
		return nil
	end
	local circulation = place.circulation
	return {number = number, data = self.timetables[number], start = times[place.index + 1].start, circulation = tostring(circulation.id),
		parking = tonumber(circulation.parking), carrier = circulation.carrier}
end

---Returns the circulation which the given timetable is the last one of, with its parking (see `TimetableFile.PARKING_DEFAULT`) and its carrier,
---if they are given, or `nil` if it is not the last one of a circulation.
---@param timetableID string The number of the timetable.
---@return {circulation: string, parking: number?, carrier: string?}?
function Circulations:getEnd(timetableID)
	local place = self.byTimetable[timetableID]
	if not place or place.index ~= #_Utils.asTable(place.circulation.timetables) then
		return nil
	end
	local circulation = place.circulation
	return {circulation = tostring(circulation.id), parking = tonumber(circulation.parking), carrier = circulation.carrier}
end

---Returns whether the given timetable has a circulation of its cars (see `TimetableFile.PARTS`) in its train at its first station: its train is made
---of them and of a locomotive of another circulation. Groups joining it on the way only (see `TimetableFile.findJoinStation()`) do not count.
---@param timetableID string The number of the timetable.
---@return boolean
function Circulations:hasCars(timetableID)
	for i, group in ipairs(self:getGroups(timetableID)) do
		if not TimetableFile.findGroupJoin(self.timetables, timetableID, group) then
			return true
		end
	end
	return false
end

---Returns how the train of the given timetable is split once it has finished it: its locomotive goes on to another timetable than its cars,
---or one of them has none (see `LocoChange`), or only some groups of the cars stay with the locomotive (`split`, see `TimetableFile.splitGroups()`):
---they go on to its next timetable, or have none, as it, and are parked with it.
---Returns the next timetable of the locomotive, if it has one (see `:getNext()`), with whether it has cars (see `:hasCars()`), the next timetable
---of the cars it leaves, if they have one, and the circulation of the locomotive. A locomotive which has come alone (`alone`), with no circulation
---of cars, is changed too when its next timetable has cars: it goes to them. A split gives the names of the vehicles of the groups staying
---with the locomotive, in lower case, or none if they are not known (see `TimetableFile.getGroupVehicles()`).
---Returns `nil` if the train is not split: it has no circulation of its locomotive, all go on to the same timetable, or all end there,
---so that the whole train is parked (see `:getEnd()`), a locomotive alone goes on alone, or the groups left behind would go on to different
---timetables, which the check of the file tells (see `TimetableFile.checkGroups()`): the train then goes on whole.
---@param timetableID string The number of the timetable.
---@return CirculationExchange?
function Circulations:getExchange(timetableID)
	local places = self.carsByTimetable[timetableID]
	local place = self.byTimetable[timetableID]
	if not place or TimetableFile.getPart(place.circulation) ~= "locomotive" then
		return nil
	end
	local next = self:getNext(timetableID)
	if not places then
		if not next or not self:hasCars(next.number) then
			return nil
		end
		local locoNext = {number = next.number, data = next.data, start = next.start, cars = true}
		return {next = locoNext, circulation = tostring(place.circulation.id), carrier = place.circulation.carrier, alone = true}
	end
	local _, atEnd = TimetableFile.findSplits(self.timetables, timetableID, next and next.number, self:getGroups(timetableID))
	local going, staying, carsNext = atEnd.going, atEnd.staying, atEnd.stayingNext
	if #staying == 0 or atEnd.mixed or (not next and not carsNext) then
		return nil
	end
	local locoNext = next and {number = next.number, data = next.data, start = next.start, cars = self:hasCars(next.number)} or nil
	local exchange = {next = locoNext, carsNext = carsNext, circulation = tostring(place.circulation.id), carrier = place.circulation.carrier}
	if #going > 0 then
		exchange.split = {vehicles = Circulations.getVehicles(going)}
	else
		exchange.cars = self:getCarsLeft(timetableID, staying)
	end
	return exchange
end

---Returns what the parking of the given groups of cars, left by the locomotive of the given finished timetable, needs: the longest layover
---one of them is parked from (see `TimetableFile.PARKING_DEFAULT`), or 0 if one is never parked, their carrier, or `nil` if they do not have
---the same one, so that only a parking track of nobody may take them, and when their next timetable starts.
---@private
---@param timetableID string The number of the finished timetable.
---@param staying Circulation[] The circulations of the groups, see `TimetableFile.findSplits()`.
---@return CirculationCars
function Circulations:getCarsLeft(timetableID, staying)
	local cars = {parking = 0, carrier = staying[1].carrier, start = nil}
	local never = false
	for i, circulation in ipairs(staying) do
		local parking = tonumber(circulation.parking) or TimetableFile.PARKING_DEFAULT
		never = never or parking <= 0
		cars.parking = math.max(cars.parking, parking)
		if circulation.carrier ~= cars.carrier then
			cars.carrier = nil
		end
	end
	if never then
		cars.parking = 0
	end
	for i, place in ipairs(self.carsByTimetable[timetableID]) do
		if place.circulation == staying[1] then
			local times = self:getTimes(place.circulation)
			local next = times and times[place.index + 1]
			cars.start = next and next.start or nil
		end
	end
	return cars
end

---Returns whether the locomotive of the given timetable comes alone to the cars left by the train of the other given one (see `LocoChange`),
---and not a train with its own locomotive which they join (see `:getJoin()`).
---@param timetableID string The number of the timetable.
---@param previousID string The number of the timetable the cars have come with.
---@return boolean
function Circulations:comesAloneTo(timetableID, previousID)
	return self:getFirstOrigin(timetableID) == TimetableFile.getTimetableOrigin(previousID)
end

---Returns the groups of cars of the given timetable, each with its next and its previous timetable, if it has them, or else the station
---of the track it starts on, and where it comes from, see `TimetableFile.findSplits()`, `TimetableFile.getOrigin()`.
---@private
---@param timetableID string The number of the timetable.
---@return {circulation: Circulation, next: string?, previous: string?, startStation: string?, origin: string}[]
function Circulations:getGroups(timetableID)
	local groups = {}
	local locomotive = self.byTimetable[timetableID]
	local function getStation(trackID) return _MapIndex:getStationForTrack(trackID) end
	if self.carsByTimetable[timetableID] then
		for i, place in ipairs(self.carsByTimetable[timetableID]) do
			local timetables = place.circulation.timetables
			table.insert(groups, {circulation = place.circulation, next = timetables[place.index + 1], previous = timetables[place.index - 1],
				startStation = TimetableFile.getGroupStartStation(place.circulation, place.index, locomotive, getStation),
				origin = TimetableFile.getOrigin(place.circulation, place.index)})
		end
	end
	return groups
end

---Returns the station where the train of the given timetable takes groups of cars waiting for it at its station of the given index,
---with its own locomotive (see `TrainShunting`), and where they come from, in the order they are taken, and at which end of the train the ones
---from each of these places are put, if it matters (see `TimetableFile.orderJoins()`): on the way, where the timetable of a group before ends
---(see `TimetableFile.findJoinStation()`), or at its first station, from elsewhere than the locomotive, but the ones it comes to alone
---(see `TimetableFile.findStartJoins()`). Returns `nil` if none joins there.
---@param timetableID string The number of the timetable.
---@param index integer The index of the station.
---@return string?, string[], table<string, TimetableJoinPlace>
function Circulations:getJoin(timetableID, index)
	local place = self.byTimetable[timetableID]
	local data = self.timetables[timetableID]
	if not place or not data or TimetableFile.getPart(place.circulation) ~= "locomotive" then
		return nil, {}, {}
	end
	local groups = self:getGroups(timetableID)
	local station = data.stations[index] and data.stations[index].name
	local locoNext = place.circulation.timetables[place.index + 1]
	local joining = {}
	if index == 1 then
		joining = TimetableFile.findStartJoins(self.timetables, timetableID, TimetableFile.getOrigin(place.circulation, place.index), groups, locoNext)
	else
		for i, group in ipairs(groups) do
			if TimetableFile.findGroupJoin(self.timetables, timetableID, group) == index then
				table.insert(joining, group)
			end
		end
	end
	if #joining == 0 or not station then
		return nil, {}, {}
	end
	local timetable = _Obj:getTimetable(timetableID) --[[@as ServerTimetable?]]
	local origins, places = TimetableFile.orderJoins(self.timetables, timetableID, index, locoNext, groups, joining, function(i)
		return timetable ~= nil and timetable:turnsAt(i)
	end)
	return station, origins, places
end

---Returns the track the given timetable starts from at its first station, or `nil` if it gives none, or the map does not have it.
---@param timetableID string The number of the timetable.
---@return string?
function Circulations:getStartTrack(timetableID)
	local data = self.timetables[timetableID]
	local first = data and data.stations[1]
	local schematic = first and first.track and _MapIndex:getSchematicForStation(first.name)
	local tile = schematic and schematic.index:getStationTile(first.name, tostring(first.track))
	return tile and tile.trackID or nil
end

---Returns the track the given timetable starts from (see `:getStartTrack()`) if a group of cars joining its train there (see `:getJoin()`) is to wait
---on it: the timetable of the group before ends there, or the group starts there. The train, standing on another track, backs to the group then
---(see `TrainShunting`), so it is not parked before. Returns `nil` otherwise.
---@param timetableID string The number of the timetable.
---@return string?
function Circulations:getStartTrackWithCars(timetableID)
	local place = self.byTimetable[timetableID]
	local track = self:getStartTrack(timetableID)
	if not place or not track or TimetableFile.getPart(place.circulation) ~= "locomotive" then
		return nil
	end
	local first = self.timetables[timetableID].stations[1]
	local joins = TimetableFile.findStartJoins(self.timetables, timetableID, TimetableFile.getOrigin(place.circulation, place.index), self:getGroups(timetableID),
		place.circulation.timetables[place.index + 1])
	for i, group in ipairs(joins) do
		local previous = group.previous and self.timetables[group.previous]
		local last = previous and previous.stations[#previous.stations]
		if last and last.name == first.name and tostring(last.track) == tostring(first.track) or not previous and group.circulation.start.track == track then
			return track
		end
	end
	return nil
end

---Returns where the cars the locomotive of the given timetable comes to alone at its first station come from (see `TimetableFile.findStartJoins()`),
---or `nil` if it brings some itself, or has no circulation.
---@private
---@param timetableID string The number of the timetable.
---@return string?
function Circulations:getFirstOrigin(timetableID)
	local place = self.byTimetable[timetableID]
	if not place or TimetableFile.getPart(place.circulation) ~= "locomotive" then
		return nil
	end
	local locoNext = place.circulation.timetables[place.index + 1]
	local _, first = TimetableFile.findStartJoins(self.timetables, timetableID, TimetableFile.getOrigin(place.circulation, place.index),
		self:getGroups(timetableID), locoNext)
	return first
end

---Returns the names of the vehicles of the given groups of cars, one after another, in lower case as the simulator gives them,
---or `nil` if those of a group are not known (see `TimetableFile.getGroupVehicles()`).
---@param groups Circulation[] The circulations of the groups.
---@return string[]?
function Circulations.getVehicles(groups)
	local vehicles = {}
	for i, circulation in ipairs(groups) do
		local names = TimetableFile.getGroupVehicles(circulation)
		if #names == 0 then
			return nil
		end
		for j, name in ipairs(names) do
			table.insert(vehicles, name:lower())
		end
	end
	return vehicles
end

---Returns how the train of the given timetable leaves groups of its cars at the given station of it, on its way (see `TimetableFile.findSplits()`):
---the names of the vehicles of the groups going on in the train, which the locomotive keeps (see `Circulations.getVehicles()`), or `nil`
---if they are not known, and the next timetable of the groups left there. Returns `nil` if no group is left there, or the ones left
---would go on to different timetables, which the check of the file tells: the train then goes on whole.
---@param timetableID string The number of the timetable.
---@param index integer The index of the station.
---@return {vehicles: string[]?, carsNext: string}?
function Circulations:getSplitOnTheWay(timetableID, index)
	local place = self.byTimetable[timetableID]
	if not place or TimetableFile.getPart(place.circulation) ~= "locomotive" then
		return nil
	end
	local splits = TimetableFile.findSplits(self.timetables, timetableID, nil, self:getGroups(timetableID))
	for i, split in ipairs(splits) do
		if split.index == index and not split.mixed and split.stayingNext then
			return {vehicles = #split.going > 0 and Circulations.getVehicles(split.going) or {}, carsNext = split.stayingNext}
		end
	end
	return nil
end

---Returns the exit of the given schematic the train of the given timetable, standing on the given track, leaves through on its way out
---of the scenery (see `TrainWays.getMapPath()`): the first exit of the way, or another one to the same schematic next to it which the train
---can get to from there, either way, whether the tracks are occupied or not (e.g. by the train it has been left by, standing in front of it).
---Returns `nil` if there is no such way.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param number string The number of the timetable.
---@param data table The timetable data.
---@return Tile?
function Circulations.findExitFrom(schematic, trackID, number, data)
	local path = TrainWays.getMapPath(Circulations.preview(number, data), schematic, nil)
	local first = path and path[1] and path[1].exitOut and schematic.index:getExit(path[1].exitOut)
	if not first then
		return nil
	end
	local candidates = {first}
	for i, exitID in ipairs(_Utils.tableGetSortedKeys(schematic.index.exits)) do
		local tile = schematic.index:getExit(exitID)
		if tile and tile ~= first and tile.warp ~= nil and tile.warp == first.warp then
			table.insert(candidates, tile)
		end
	end
	for i, tile in ipairs(candidates) do
		if Circulations.findWayOut(schematic, trackID, tile) then
			return tile
		end
	end
	return nil
end

---Returns the track next to the given one a train standing there goes onto on its way to the given exit, whether the tracks are occupied or not:
---from a semaphore of that track, never coming back to it. Returns `nil` if there is no such way.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param exitTile Tile The exit.
---@return string?
function Circulations.findWayOut(schematic, trackID, exitTile)
	local track = schematic.index:getTrack(trackID)
	if not track then
		return nil
	end
	for i, semaphoreID in ipairs(track.semaphoreIDs) do
		local semaphore = schematic.index:getSemaphore(semaphoreID)
		local pathfinder = semaphore and Pathfinder(semaphore, exitTile)
		if pathfinder then
			pathfinder:setMode(PathMode.TRAIN)
			pathfinder:setIgnoreOccupied(true)
		end
		local path = pathfinder and pathfinder:findPath()
		-- The first track off it, and none of it after that.
		local off, back = nil, false
		if path then
			for j, node in ipairs(path) do
				local id = node.tile.trackID
				if id and id ~= trackID then
					off = off or id
				elseif id == trackID and off then
					back = true
				end
			end
		end
		if off and not back then
			return off
		end
		if path and not off then
			-- The exit is on the track itself.
			return trackID
		end
	end
	return nil
end

---Returns whether a train can go from the given semaphore to the given exit, whether the tracks are occupied or not.
---@param start Tile The semaphore.
---@param exitTile Tile The exit.
---@return boolean
function Circulations.canReach(start, exitTile)
	local pathfinder = Pathfinder(start, exitTile)
	pathfinder:setMode(PathMode.TRAIN)
	pathfinder:setIgnoreOccupied(true)
	return pathfinder:findPath() ~= nil
end

---Returns whether the train of the given timetable, standing on the given track in front of the given semaphore, leaves the station through it:
---its way out of the scenery (see `Circulations.findExitFrom()`) goes on from there, so that it does not go back the way it has come.
---@param schematic Schematic The schematic.
---@param trackID string The track.
---@param start Tile The semaphore.
---@param number string The number of the timetable.
---@param data table The timetable data.
---@return boolean
function Circulations.leavesThrough(schematic, trackID, start, number, data)
	local exitTile = Circulations.findExitFrom(schematic, trackID, number, data)
	return exitTile ~= nil and Circulations.canReach(start, exitTile)
end

---Returns the circulation of the other part of the trains (see `TimetableFile.PARTS`) which starts together with the given one, with the given
---timetable, on the same track: the locomotive coupled to the cars there, as one trainset, which needs no locomotive change to start.
---Returns `nil` if there is none, e.g. for a circulation of the whole train.
---@param circulation Circulation The circulation.
---@param number string The number of the timetable it starts with.
---@return Circulation?
function Circulations:getStartPartner(circulation, number)
	local part = TimetableFile.getPart(circulation)
	local track = _Utils.asTable(circulation.start).track
	local candidates = {}
	if part == "locomotive" then
		if self.carsByTimetable[number] then
			for i, place in ipairs(self.carsByTimetable[number]) do
				table.insert(candidates, place)
			end
		end
	elseif part == "cars" then
		table.insert(candidates, self.byTimetable[number])
	end
	for i, place in ipairs(candidates) do
		local other = place.circulation
		if other ~= circulation and TimetableFile.getPart(other) and track and _Utils.asTable(other.start).track == track then
			return other
		end
	end
	return nil
end

---Notes that the cars of the given timetable, coming from the given place (see `TimetableFile.getOrigin()`), wait on the given track
---for its locomotive (see `LocoChange`), or for its train taking them (see `:getJoin()`), at the station of that track. If a shunting takes them
---to another track meanwhile, they wait there, see `:onShuntingEnded()`.
---@param timetableID string The number of the timetable.
---@param trackID string The track.
---@param origin string Where they come from.
---@param parkedFrom string? The track their locomotive has parked them from, if it has, see `:getCarsParkedFrom()`.
function Circulations:setCarsWaiting(timetableID, trackID, origin, parkedFrom)
	local waiting = self.waitingCars[timetableID] or {}
	self.waitingCars[timetableID] = waiting
	local station = _MapIndex:getStationForTrack(trackID) or "?"
	waiting[station] = waiting[station] or {}
	waiting[station][origin] = trackID
	self.carsParkedFrom[trackID] = parkedFrom
end

---Returns the track the cars waiting on the given parking track have been parked from by their locomotive (see `LocoChange`), or `nil`
---if they have not been: they have been left there, or have started there.
---@param trackID string The track.
---@return string?
function Circulations:getCarsParkedFrom(trackID)
	return self.carsParkedFrom[trackID]
end

---Returns the cars of the given timetable waiting at the given station, or at its first one, by where they come from, and the key of the station
---they are kept by: the cars on a track of no station known count at any. Where they come from is the given place, or else the one the locomotive
---comes to alone at the first station (see `:getFirstOrigin()`), or else any of them. Returns `nil` if they do not wait there.
---@private
---@param timetableID string The number of the timetable.
---@param station string? The station, if not the first one.
---@param origin string? Where they come from, if known.
---@return string?, string?
function Circulations:findWaiting(timetableID, station, origin)
	local waiting = self.waitingCars[timetableID]
	if not waiting then
		return nil
	end
	local data = self.timetables[timetableID]
	station = station or (data and data.stations and data.stations[1] and data.stations[1].name)
	origin = origin or self:getFirstOrigin(timetableID)
	for i, key in ipairs({station or "?", "?"}) do
		local atStation = waiting[key]
		if atStation and origin and atStation[origin] then
			return key, origin
		elseif atStation and not origin and next(atStation) then
			return key, _Utils.tableGetSortedKeys(atStation)[1]
		end
	end
	return nil
end

---Returns the track the cars of the given timetable wait on at the given station, or at its first one, for its locomotive or its train,
---or `nil` if they do not wait there yet (see `:findWaiting()`), or are just being shunted to another track (see `:areShunted()`).
---@param timetableID string The number of the timetable.
---@param station string? The station, if not the first one.
---@param origin string? Where they come from (see `TimetableFile.getOrigin()`), if known.
---@return string?
function Circulations:getWaitingCars(timetableID, station, origin)
	local key, found = self:findWaiting(timetableID, station, origin)
	if not key or not found then
		return nil
	end
	local trackID = self.waitingCars[timetableID][key][found]
	if self:areShunted(timetableID, found, trackID) then
		return nil
	end
	return trackID
end

---Returns the names of the cars of the given timetable coming from the given place (see `TimetableFile.getOrigin()`), of all their groups,
---in lower case, or `nil` if they are not known (see `Circulations.getVehicles()`).
---@private
---@param timetableID string The number of the timetable.
---@param origin string Where they come from.
---@return string[]?
function Circulations:getVehiclesFrom(timetableID, origin)
	local groups = {}
	for i, place in ipairs(self.carsByTimetable[timetableID] or {}) do
		if TimetableFile.getOrigin(place.circulation, place.index) == origin then
			table.insert(groups, place.circulation)
		end
	end
	return #groups > 0 and Circulations.getVehicles(groups) or nil
end

---Returns whether the given cars waiting on the given track are being taken from there by a shunting going on (see `ShuntingTask`): until it has
---left the track, any of them may be; after that, the ones which do not stand there any more, or whose names are not known.
---@private
---@param timetableID string The number of their timetable.
---@param origin string Where they come from.
---@param trackID string The track they wait on.
---@return boolean
function Circulations:areShunted(timetableID, origin, trackID)
	local task = _Obj:findShuntingFrom(trackID)
	if not task then
		return false
	end
	local holder, id = task:getHolder()
	local hold = _Obj:getTrackHold(task.from)
	if hold and hold.holder == holder and hold.id == id then
		return true
	end
	local vehicles = self:getVehiclesFrom(timetableID, origin)
	local track = vehicles and _Obj:getTrack(trackID)
	return not vehicles or not track or not _HasVehicles(track:getVehicles(), vehicles)
end

---Returns whether the cars of the given timetable coming from the given place are coupled to its train already, by the names of the vehicles
---of its consist, e.g. brought to it by a shunting locomotive. If the names or the consist are not known, they are taken not to be.
---@param timetableID string The number of the timetable.
---@param origin string Where they come from, see `TimetableFile.getOrigin()`.
---@return boolean
function Circulations:areInTrain(timetableID, origin)
	local vehicles = self:getVehiclesFrom(timetableID, origin)
	local consist = vehicles and _Obj.trainTracker:getConsist(timetableID)
	if not vehicles or not consist then
		return false
	end
	local coupled = {}
	for i, entry in ipairs(consist) do
		table.insert(coupled, entry.vehicle)
	end
	return _HasVehicles(coupled, vehicles)
end

---Finds the waiting cars again once a shunting has ended, done or not (see `ShuntingTask`), as it may have taken them to another track, by the names
---of their vehicles: the ones standing on another track now wait there, for the same station, and the ones coupled to their train wait no more.
---If their names are not known, the ones from the track the shunting has left empty are on its target track, if it has been done.
---The client is told where they wait now, or that they do not stand together on any track.
---@param from string The track the shunting has taken the cars from.
---@param to string The track it has taken them to.
---@param succeeded boolean Whether it has been done.
function Circulations:onShuntingEnded(from, to, succeeded)
	local fromTrack = _Obj:getTrack(from)
	local left = fromTrack ~= nil and not fromTrack.occupied
	for i, timetableID in ipairs(_Utils.tableGetSortedKeys(self.waitingCars)) do
		local waiting = self.waitingCars[timetableID]
		for j, key in ipairs(_Utils.tableGetSortedKeys(waiting)) do
			for k, origin in ipairs(_Utils.tableGetSortedKeys(waiting[key])) do
				local trackID = waiting[key][origin]
				local wasThere = trackID:lower() == from:lower()
				local vehicles = self:getVehiclesFrom(timetableID, origin)
				local found = nil
				if vehicles then
					found = _Obj:findTrackWith(vehicles)
				elseif wasThere and left and succeeded then
					found = to
				end
				if self:areInTrain(timetableID, origin) then
					self:removeWaiting(timetableID, key, origin)
				elseif found and found:lower() ~= trackID:lower() then
					self:moveWaiting(timetableID, key, origin, found)
					_Com:notify(Message("circulations.carsMoved", {train = timetableID, track = found, from = trackID}), NotificationColor.GREEN)
				elseif not found and wasThere and (vehicles or left) then
					_Com:notify(Message("circulations.carsNotTogether", {train = timetableID, track = trackID}), NotificationColor.ORANGE)
				end
			end
		end
	end
end

---Notes that the given waiting cars wait on the given track now. Taken to a parking track, they are taken for parked from the track they have
---been on, or the one they have been parked from before (see `:getCarsParkedFrom()`).
---@private
---@param timetableID string The number of their timetable.
---@param key string The key of the station they wait at.
---@param origin string Where they come from.
---@param trackID string The track.
function Circulations:moveWaiting(timetableID, key, origin, trackID)
	local atStation = self.waitingCars[timetableID][key]
	local before = atStation[origin]
	local parkedFrom = self.carsParkedFrom[before] or (not Circulations.isParkingTrack(before) and before or nil)
	atStation[origin] = trackID
	self:forgetParkedFrom(before)
	if Circulations.isParkingTrack(trackID) then
		self.carsParkedFrom[trackID] = parkedFrom
	end
end

---Returns whether the given track is a parking track (the property "Tor postojowy") on the schematic of its shunting target.
---@private
---@param trackID string The track.
---@return boolean
function Circulations.isParkingTrack(trackID)
	local schematic = _MapIndex:getShuntingSchematicForTrack(trackID)
	local trackInfo = schematic and schematic.index:getTrack(trackID)
	return trackInfo ~= nil and trackInfo.parking ~= nil and trackInfo.parking ~= false
end

---Forgets the track the cars on the given one have been parked from, once no cars wait there any more.
---@private
---@param trackID string The track.
function Circulations:forgetParkedFrom(trackID)
	for timetableID, waiting in pairs(self.waitingCars) do
		for key, atStation in pairs(waiting) do
			for origin, other in pairs(atStation) do
				if other == trackID then
					return
				end
			end
		end
	end
	self.carsParkedFrom[trackID] = nil
end

---Notes that the locomotive or the train of the given timetable has taken its cars at the given station, or at its first one, see `:findWaiting()`.
---@param timetableID string The number of the timetable.
---@param station string? The station, if not the first one.
---@param origin string? Where they come from (see `TimetableFile.getOrigin()`), if known.
function Circulations:takeCars(timetableID, station, origin)
	local key, found = self:findWaiting(timetableID, station, origin)
	if not key or not found then
		return
	end
	self:removeWaiting(timetableID, key, found)
end

---Forgets the given waiting cars, which have been taken.
---@private
---@param timetableID string The number of their timetable.
---@param key string The key of the station they wait at.
---@param origin string Where they come from.
function Circulations:removeWaiting(timetableID, key, origin)
	local waiting = self.waitingCars[timetableID]
	local trackID = waiting[key][origin]
	waiting[key][origin] = nil
	self:forgetParkedFrom(trackID)
	if next(waiting[key]) == nil then
		waiting[key] = nil
	end
	if next(waiting) == nil then
		self.waitingCars[timetableID] = nil
	end
end

---Returns the name of a train standing on the given track other than the given one, or `nil` if there is none: cars have no driver, and so
---no name, e.g. the ones waiting there for the locomotive or the train taking them, which may come only once the train which has left them
---there has gone.
---@param trackID string The track.
---@param except string? The train which does not count, if any.
---@return string?
function Circulations.findTrainOn(trackID, except)
	local track = _Obj:getTrack(trackID)
	if track then
		for i, name in ipairs(track:getTimetables()) do
			if name ~= except then
				return name
			end
		end
	end
	return nil
end

---Returns the timetable the given circulation starts with in the session: the first one not finished by now, and of them, for a train standing
---on a track, the first one starting at the station of that track (see `MapIndex:getStationForTrack()`), or, for a group of cars, the first one
---it is left at that station on the way of (see `TimetableFile.findLeaveStation()`): it stands there in that train, which has not left yet.
---Returns `nil` if all are finished.
---@private
---@param circulation Circulation The circulation.
---@param times CirculationTimes The times of its timetables.
---@return integer?
function Circulations:pickStart(circulation, times)
	local now = _CurrentTime:getInt()
	local station = circulation.start.track and _MapIndex:getStationForTrack(circulation.start.track)
	local cars = TimetableFile.getPart(circulation) == "cars"
	local first = nil
	for i, number in ipairs(circulation.timetables) do
		if (times[i].departure or times[i].arrival):getInt() > now then
			first = first or i
			local data = self.timetables[number]
			local nextNumber, previousNumber = circulation.timetables[i + 1], circulation.timetables[i - 1]
			local leave = cars and nextNumber and TimetableFile.findLeaveStation(data, self.timetables[nextNumber])
			local join = cars and TimetableFile.findJoinStation(previousNumber and self.timetables[previousNumber], data, not previousNumber and station or nil)
			if not station or data.stations[1].name == station or (leave and data.stations[leave].name == station)
				or (join and data.stations[join].name == station) then
				return i
			end
		end
	end
	return first
end

---Starts the circulations once the session runs: from the timetable going on or coming next (see `:pickStart()`). A train coming in through
---an end of the scenery is planned to (see `EntrySchedule:plan()`). The trainset of a train on a track is put on the tracks, and the train
---standing there gets its timetable, once its driver is found there (see `TrainCommands.giveTimetable()`). The client is told once if no train comes there
---within `START_WAIT_LIMIT` seconds. The trainsets of no circulation are put on the tracks at first, and the shunting programs are advanced
---last (see `ShuntingProgram:update()`). Called every second.
function Circulations:update()
	if not _CurrentTime then
		return
	end
	if not self.trainsetsSpawned then
		self.trainsetsSpawned = true
		for i, trainset in ipairs(self.trainsets) do
			_API:spawnTrainset(trainset)
		end
	end
	for i, circulation in ipairs(self.circulations) do
		local id = tostring(circulation.id)
		local times = type(circulation.start) == "table" and self:getTimes(circulation) or nil
		local state = self.starts[id]
		if times and not state then
			local index = self:pickStart(circulation, times)
			state = {index = index or 0, spawned = false, told = false, done = index == nil}
			self.starts[id] = state
		end
		if times and state and not state.done then
			self:startCirculation(circulation, state, times)
		end
	end
	for i = #self.shuntingPrograms, 1, -1 do
		local program = self.shuntingPrograms[i]
		program:update()
		if program.removed then
			table.remove(self.shuntingPrograms, i)
		end
	end
end

---Loads the shunting programs of the file again, during the session, e.g. after they have been changed in the client: a program of the same ID
---which has not changed goes on, a changed one takes its new data (see `ShuntingProgram:reload()`), a removed one is stopped
---(see `ShuntingProgram:remove()`), and a new one starts. The timetables and the circulations stay as they have been loaded. The client is told
---what is wrong with the programs, and nothing changes if the file cannot be read.
function Circulations:reloadShunting()
	if not self.projectPath then
		_Com:notify(Message("shunting.program.notReloaded", {problem = "no project"}), NotificationColor.RED)
		return
	end
	local path = Circulations.getPath(self.projectPath)
	local text = _Recorder:onProjectFile(path, _Utils.loadFile(path))
	if not text then
		_Com:notify(Message("shunting.program.notReloaded", {problem = "no file " .. path}), NotificationColor.RED)
		return
	end
	local success, data = pcall(_Utils.decodeJson, text, path)
	if not success or type(data) ~= "table" then
		_Com:notify(Message("shunting.program.notReloaded", {problem = tostring(data)}), NotificationColor.RED)
		return
	end
	local shunting = _Utils.asTable(data.shunting)
	local problems = {}
	TimetableFile.checkShunting(shunting, function(trackID)
		return _MapIndex:getShuntingSchematicForTrack(trackID)
	end, problems, self.timetables, function(trackID)
		return _MapIndex:getStationForTrack(trackID)
	end)
	for i, problem in ipairs(problems) do
		_Com:notify(problem, NotificationColor.RED)
	end
	local old, seen, programs = {}, {}, {}
	for i, program in ipairs(self.shuntingPrograms) do
		old[program.id] = program
	end
	for i, entry in ipairs(shunting) do
		entry = _Utils.asTable(entry)
		local id = tostring(entry.id)
		local program = not seen[id] and old[id] or nil
		if program then
			program:reload(entry)
		else
			program = ShuntingProgram(entry)
			program:sendTasks()
			program:say(Message("shunting.program.added"), NotificationColor.GREEN)
		end
		seen[id] = true
		table.insert(programs, program)
	end
	for i, program in ipairs(self.shuntingPrograms) do
		if not seen[program.id] and program:remove() then
			table.insert(programs, program)
		end
	end
	self.shunting, self.shuntingPrograms = shunting, programs
	_Com:notify(Message("shunting.program.reloaded", {count = #shunting}), NotificationColor.GREEN, Severity.SUCCESS)
end

---Returns the shunting program of the given ID, or `nil` if there is none.
---@param id string The ID of the program.
---@return ShuntingProgram?
function Circulations:getShuntingProgram(id)
	for i, program in ipairs(self.shuntingPrograms) do
		if program.id == id and not program.removing then
			return program
		end
	end
	return nil
end

---Returns the shunting program which the given train waits for before its departure (see `ShuntingProgram:holdsTrain()`), or `nil`.
---@param timetableID string The timetable ID of the train.
---@return ShuntingProgram?
function Circulations:findShuntingHold(timetableID)
	for i, program in ipairs(self.shuntingPrograms) do
		if program:holdsTrain(timetableID) then
			return program
		end
	end
	return nil
end

---Returns the shunting program which has the given track (see `ShuntingProgram:hasTrack()`), or `nil`.
---@param track Track The track.
---@return ShuntingProgram?
function Circulations:findShuntingProgram(track)
	for i, program in ipairs(self.shuntingPrograms) do
		if program:hasTrack(track) then
			return program
		end
	end
	return nil
end

---Returns whether a shunting program has a task with the cars of the given train after its arrival, not done yet (see `ShuntingProgram`).
---@param timetableID string The timetable ID of the train.
---@return boolean
function Circulations:hasArrivalTask(timetableID)
	for i, program in ipairs(self.shuntingPrograms) do
		if program:takesCarsOf(timetableID) then
			return true
		end
	end
	return false
end

---Starts the given circulation, or goes on waiting for its train, see `:update()`.
---@private
---@param circulation Circulation The circulation.
---@param state {index: integer, spawned: boolean, waitingSince: integer?, told: boolean, done: boolean} How it has been started.
---@param times CirculationTimes The times of its timetables.
function Circulations:startCirculation(circulation, state, times)
	local id = tostring(circulation.id)
	local number = circulation.timetables[state.index]
	local data = self.timetables[number]
	local start = times[state.index].start
	if circulation.start.sceneryEnd then
		state.done = true
		local schematic, exitID = Circulations.getSceneryEnd(circulation.start.sceneryEnd)
		local entry, problem = nil, nil
		if schematic and exitID then
			entry, problem = _Obj.entrySchedule:plan(schematic, exitID, number, start, data)
		else
			problem = Message("circulations.unknownSceneryEnd", {["end"] = tostring(circulation.start.sceneryEnd)})
		end
		if entry then
			entry, problem = _Obj.entrySchedule:setTrainset(circulation.start.trainset)
		end
		if not entry then
			_Obj.entrySchedule:dropPending()
			_Com:notify(Message("circulations.problem", {circulation = id, problem = Message("entry.notPlannedOf", {train = number, problem = problem})}), NotificationColor.RED)
		end
		return
	end
	if circulation.start.trainset and not state.spawned then
		state.spawned = true
		_API:spawnTrainset(circulation.start.trainset)
		return
	end
	local part = TimetableFile.getPart(circulation)
	if part == "cars" then
		-- No driver: the cars wait there for the locomotive of their timetable, unless it starts coupled to them, see `:getStartPartner()`.
		state.done = true
		if not self:getStartPartner(circulation, number) then
			self:setCarsWaiting(number, circulation.start.track, TimetableFile.getOrigin(circulation, state.index))
			_Com:notify(Message("circulations.carsWait", {circulation = id, train = number, track = tostring(circulation.start.track)}), NotificationColor.GREEN)
		end
		return
	end
	local track = _Obj:getTrack(circulation.start.track)
	local driver = track and TrainCommands.findDriver(track)
	if not track or not driver then
		state.waitingSince = state.waitingSince or _CurrentTime:getInt()
		if not state.told and _CurrentTime:getInt() - state.waitingSince >= START_WAIT_LIMIT then
			state.told = true
			_Com:notify(Message("circulations.problem", {circulation = id, problem = Message("circulations.noTrainOnTrack", {track = tostring(circulation.start.track)})}), NotificationColor.RED)
		end
		return
	end
	state.done = true
	-- A locomotive starting coupled to its cars (see `:getStartPartner()`) gets its timetable as the train of a whole circulation does.
	if part == "locomotive" and self:hasCars(number) and not self:getStartPartner(circulation, number) then
		-- It comes to the cars of its timetable before its start, see `LocoChange`.
		local next = {number = number, data = data, start = start, cars = true}
		local started, problem = _Obj:startLocoWaiting(track, driver, id, next, circulation.carrier)
		local message = started and Message("circulations.started", {circulation = id, train = number, time = start:str()})
			or Message("circulations.problem", {circulation = id, problem = problem or Message("runAround.noShuntTarget")})
		_Com:notify(message, started and NotificationColor.GREEN or NotificationColor.RED)
		return
	end
	-- A train standing on a parking track is taken for parked there: its driver goes shunting, and keeps to the shunting signals,
	-- until the train is back at the platform.
	local platform = self:getStartPlatform(id, track, data)
	local given, problem = TrainCommands.giveTimetable(track, number, data, start, driver, platform ~= nil)
	if given and state.spawned then
		-- Placed by the server just now: its crew has prepared it, and changes the cab at once if it stands the wrong way.
		_Obj.trainTracker:setPrepared(number)
	end
	local message = given and Message("circulations.started", {circulation = id, train = number, time = start:str()})
		or Message("circulations.problem", {circulation = id, problem = Message("command.timetableNotGiven", {train = number, problem = problem})})
	_Com:notify(message, given and NotificationColor.GREEN or NotificationColor.RED)
	if given and platform then
		_Obj:startParked(track, number, platform, start)
	end
end

---Returns the track a train of the given circulation starting on the given track goes to before it departs, if it starts on a parking track
---(see `Tile.parkingTrack`), or on a locomotive track (see `Tile.locoTrack`), e.g. a locomotive going alone, see `Objects:startParked()`:
---the track of its first station of its timetable, or else any one of that station, see `Parking.findPlatform()`. Returns `nil` for another
---track, for one of the first station which the timetable does not tell to leave, e.g. track 3 of a freight train departing from there,
---as it departs from where it stands, and if there is none, which the client is told.
---@private
---@param id string The ID of the circulation.
---@param track Track The track of its start.
---@param data table The data of the timetable.
---@return string?
function Circulations:getStartPlatform(id, track, data)
	local schematic = _MapIndex:getShuntingSchematicForTrack(track.id)
	local trackInfo = schematic and schematic.index:getTrack(track.id)
	if not schematic or not trackInfo or not (trackInfo.parking or trackInfo.loco) then
		return nil
	end
	local first = data.stations[1]
	if Parking.departsFrom(schematic, track.id, first) then
		return nil
	end
	local platform = Parking.findPlatform(schematic, first.name, first.track)
	if not platform then
		_Com:notify(Message("circulations.problem", {circulation = id, problem = Message("circulations.noPlatform", {track = track.id, station = first.name})}), NotificationColor.RED)
	end
	return platform
end

return Circulations
