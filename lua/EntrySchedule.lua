local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")
local TrainWays = require("lua.TrainWays")
local Message = require("lua.core.Message")
local TrainCommands = require("lua.TrainCommands")

---How much earlier than its running time from the end of the scenery to its first station on the map a train is put on the tracks,
---in seconds, as the way from the portal to that end and the start of the train are not counted.
local SPAWN_MARGIN = 2 * 60
---How long before the entry of a train through an end of the scenery used both ways (a single track) the trains going out through it
---get no way out any longer, in seconds, see `EntrySchedule:getEntryDue()`.
local ENTRY_HEADWAY = 10 * 60
---How long the server waits for the driver of a train put on the tracks to come onto the track of its end of the scenery, in seconds.
local SPAWN_TIMEOUT = 2 * 60

---The plan of the trains which come into the scenery through its ends: the server puts each of them on the tracks behind its end
---(see `Tile.sceneryEndSpawnTrack`) at its time (see `EntrySchedule.getSpawnTime()`), and gives it its timetable once its driver is on the
---track of that end. The dispatcher of that end then leads it in, as any train approaching an exit (see `Dispatcher:tick()`).
---The plan is made with the commands `spe` and `st` (see `Communication`), and is not kept when the server starts again.
---@class EntrySchedule : Class
---@overload fun(): EntrySchedule
local EntrySchedule = Class:derive("EntrySchedule")

EntrySchedule.SPAWN_TIMEOUT = SPAWN_TIMEOUT

---The entry of a train into the scenery through an end of it.
---`state` tells how far it has got: `"trainset"` while its vehicles are still to be given (the trainset after the command `spe`),
---`"planned"` while it waits for its time, `"spawned"` once its trainset has been put on the tracks, until its driver is on the track of the end.
---@class SceneryEntry
---@field timetableID string The timetable ID of the train.
---@field schematic Schematic The schematic of the end of the scenery.
---@field exitID string The ID of the end of the scenery on that schematic.
---@field data table The timetable data, as for the command `ttd`.
---@field startTime string The starting time of the timetable, e.g. `"10:30"`.
---@field time Time When the train is put on the tracks, known once its trainset has been given (the time of the command until then).
---@field state "trainset"|"planned"|"spawned"
---@field name string? The timetable name of the trainset, from its header, e.g. `"rozklad"`.
---@field velocity string? The velocity of the trainset, from its header.
---@field vehicles string? The rest of the trainset: its vehicles, up to `endtrainset`.
---@field reversed boolean? Whether the trainset is to be put on the tracks the other way (`reversed` after its header).
---@field vehicleNames table<string, true>? The names of its vehicles.
---@field spawnedAt Time? When the trainset has been put on the tracks.
---@field waitReported string? Why the train, whose time has come, waits to be put on the tracks, as last written to the log, see `:update()`.

---Creates an empty plan.
function EntrySchedule:new()
    ---The entries, in the order they have been planned.
    ---@type SceneryEntry[]
    self.entries = {}
    ---Set when the command `spe` has not planned its entry: the trainset of that entry, which comes right after it, is not spawned either
    ---(see `:takeTrainset()`).
    self.trainsetRejected = false
end

---Returns the tile of the end of the scenery of the given entry, or `nil` if it is gone, e.g. after the schematic has been changed.
---@param entry SceneryEntry The entry.
---@return Tile?
function EntrySchedule.getEndTile(entry)
    local tile = entry.schematic.index:getExit(entry.exitID)
    return tile and tile:isSceneryEnd() and tile or nil
end

---Returns when a train coming in through the given end of the scenery is to be put on the tracks: its running time from that end to its first
---station on the map, at its timetable speed (see `TrainWays.getNodeLength()`), and `SPAWN_MARGIN` more, before its arrival there
---(or departure, if it does not stop). A train with no station on the map is put on the tracks at its departure from the last station of its
---timetable behind that end. Returns the current time if neither is known.
---@param timetable Timetable The timetable of the train.
---@param schematic Schematic The schematic of the end of the scenery.
---@param exitID string The ID of the end of the scenery.
---@return Time
function EntrySchedule.getSpawnTime(timetable, schematic, exitID)
    local tile = assert(schematic.index:getExit(exitID))
    local behind = {}
    for i, station in ipairs(tile.sceneryEndStations or {}) do
        behind[station] = true
    end
    local lastBehind = nil
    for i, entry in ipairs(timetable.stations) do
        local target = _MapIndex:getSchematicForStation(entry.name)
        local time = entry.arrival or entry.departure
        if target and time then
            local km = 0
            if target ~= schematic then
                local pathfinder = MapPathfinder(schematic, target)
                pathfinder:setTrain(timetable)
                pathfinder:setInboundExit(exitID)
                for j, node in ipairs(pathfinder:findPath() or {}) do
                    km = km + (TrainWays.getNodeLength(node) or 0)
                end
            end
            return time - timetable:getRunningTime(km) - SPAWN_MARGIN
        end
        if behind[entry.name] then
            lastBehind = entry
        end
    end
    return lastBehind and (lastBehind.departure or lastBehind.arrival) or _CurrentTime
end

---Returns the given end of the scenery if the trains can be put behind it and come in, or `nil` and why not: also when a circulation starting
---there is read, see `Circulations:checkStart()`.
---@param schematic Schematic The schematic of the end of the scenery.
---@param exitID string The ID of the end of the scenery.
---@return Tile?, Message?
function EntrySchedule.checkEnd(schematic, exitID)
    local tile = schematic.index:getExit(exitID)
    local values = {exit = exitID, schematic = schematic.shortcut}
    if not tile or not tile:isSceneryEnd() then
        return nil, Message("entry.notSceneryEnd", values)
    end
    if not tile.sceneryEndIn then
        return nil, Message("entry.noTrainIn", values)
    end
    if not tile.trackID then
        return nil, Message("entry.noTrackID", values)
    end
    if not tile.sceneryEndSpawnTrack then
        return nil, Message("entry.noSpawnTrack", values)
    end
    return tile
end

---Plans the entry of the given train through the given end of the scenery, with the given timetable. The vehicles of the train are given
---next, see `:setTrainset()`: only then is the entry planned, and its timetable issued. Returns the entry, or `nil` and why it cannot be planned.
---@param schematic Schematic The schematic of the end of the scenery.
---@param exitID string The ID of the end of the scenery.
---@param timetableID string The timetable ID of the train.
---@param startTime string The starting time of its timetable, e.g. `"10:30"`.
---@param data table The timetable data.
---@return SceneryEntry?, Message?
function EntrySchedule:plan(schematic, exitID, timetableID, startTime, data)
    local tile, problem = EntrySchedule.checkEnd(schematic, exitID)
    if not tile then
        return nil, problem
    end
    for i, other in ipairs(self.entries) do
        if other.timetableID == timetableID and other.state == "spawned" then
            return nil, Message("entry.alreadySpawned", {train = timetableID})
        end
    end
    ---@type SceneryEntry
    local entry = {
        timetableID = timetableID, schematic = schematic, exitID = exitID, data = data, startTime = startTime,
        time = _CurrentTime, state = "trainset",
    }
    table.insert(self.entries, entry)
    return entry
end

---Returns the entry planned last whose vehicles are still to be given, see `:setTrainset()`, or `nil` if there is none.
---@return SceneryEntry?
function EntrySchedule:getPending()
    for i = #self.entries, 1, -1 do
        if self.entries[i].state == "trainset" then
            return self.entries[i]
        end
    end
    return nil
end

---Gives the vehicles of the entry planned last (see `:getPending()`): the trainset, as for the command `st`, e.g.
---`trainset rozklad t1 150 0.1 node -1 0 ... enddynamic endtrainset`. Its track and offset are replaced by the ones of the end of the
---scenery, see `Tile.sceneryEndSpawnTrack`. The entry is planned then: it replaces an entry of that train which has not been put on the tracks
---yet, its timetable is issued (see `Objects:addTimetable()`), so that the client shows the train, and its time is known
---(see `EntrySchedule.getSpawnTime()`). Returns the entry, or `nil` and why the trainset cannot be taken: nothing is planned nor issued then.
---@param trainset string The trainset.
---@return SceneryEntry?, Message?
function EntrySchedule:setTrainset(trainset)
    local entry = self:getPending()
    if not entry then
        return nil, Message("entry.noPending")
    end
    local tokens = _Utils.strSplit(_Utils.strTrim(trainset), " ")
    local words = {}
    for i, token in ipairs(tokens) do
        if token ~= "" then
            table.insert(words, token)
        end
    end
    if words[1] ~= "trainset" or #words < 6 or words[#words] ~= "endtrainset" then
        return nil, Message("entry.badTrainset")
    end
    local names = {}
    for i, word in ipairs(words) do
        if word == "node" and words[i + 3] then
            names[words[i + 3]] = true
        end
    end
    if next(names) == nil then
        return nil, Message("entry.noVehicles")
    end
    entry.name, entry.velocity = words[2], words[5]
    -- `reversed` after the header turns the train the other way, as the end of the scenery may too (see `:spawn()`).
    entry.reversed = words[6] == "reversed"
    entry.vehicles = table.concat(words, " ", entry.reversed and 7 or 6)
    entry.vehicleNames = names
    for i = #self.entries, 1, -1 do
        local other = self.entries[i]
        if other ~= entry and other.timetableID == entry.timetableID then
            table.remove(self.entries, i)
        end
    end
    local timetable = _Obj:addTimetable(entry.timetableID, entry.data, entry.startTime)
    entry.time = EntrySchedule.getSpawnTime(timetable, entry.schematic, entry.exitID)
    entry.state = "planned"
    return entry
end

---Notes that the command `spe` has not planned its entry, so that its trainset, which comes right after it, is not spawned
---(see `:takeTrainset()`).
function EntrySchedule:rejectTrainset()
    self.trainsetRejected = true
end

---Takes the trainset of the command `st` for the entry planned by the command `spe` right before it, if there is one (see `:setTrainset()`),
---and tells the client whether the entry is planned. The trainset of an entry not planned is dropped (see `:rejectTrainset()`).
---Returns whether the trainset has been taken or dropped, so that it is not spawned now.
---@param trainset string The trainset.
---@return boolean
function EntrySchedule:takeTrainset(trainset)
    if self.trainsetRejected then
        self.trainsetRejected = false
        _Log.write("[COMMUNICATION] The trainset of the entry not planned is not spawned", Severity.INFO)
        return true
    end
    if not self:getPending() then
        return false
    end
    local entry, problem = self:setTrainset(trainset)
    if not entry then
        self:dropPending()
        _Com:notify(Message("entry.notPlanned", {problem = problem}), NotificationColor.RED)
        return true
    end
    local message = Message("entry.planned", {train = entry.timetableID, exit = entry.exitID, schematic = entry.schematic.shortcut, time = entry.time:str()})
    _Com:notify(message, NotificationColor.GREEN)
    return true
end

---Executed before each command of the client: the trainset of an entry planned by the command `spe` comes right after it, as the command `st`.
---Another command instead of it drops that entry, which is not planned without its trainset, and the client is told.
---@param name string The name of the command.
function EntrySchedule:onCommand(name)
    if name == "st" then
        return
    end
    self.trainsetRejected = false
    local entry = self:dropPending()
    if entry then
        _Com:notify(Message("entry.trainsetMissing", {train = entry.timetableID}), NotificationColor.RED)
    end
end

---Forgets the entry planned last whose vehicles have not been given, as another command has come instead of its trainset.
---Returns it, or `nil` if there is none.
---@return SceneryEntry?
function EntrySchedule:dropPending()
    for i = #self.entries, 1, -1 do
        if self.entries[i].state == "trainset" then
            return table.remove(self.entries, i)
        end
    end
    return nil
end

---Returns why the track of the end of the scenery of the given entry is not free for its train to be put behind it, or `nil` if it is:
---no vehicle is on it, no route is set onto it, e.g. for a train going out, and no other train has been put on the tracks behind that end
---and not come onto it yet.
---@private
---@param entry SceneryEntry The entry.
---@return string?
function EntrySchedule:getEndProblem(entry)
    local tile = EntrySchedule.getEndTile(entry)
    local track = tile and tile:getTrack()
    if not track then
        return "its end of the scenery has no track"
    end
    if not _Utils.tableIsEmpty(track.vehicles) then
        return string.format("track %s of its end of the scenery is occupied", track.id)
    end
    if track.reserved then
        return string.format("a route is set onto track %s of its end of the scenery", track.id)
    end
    for i, other in ipairs(self.entries) do
        if other ~= entry and other.state == "spawned" and other.schematic == entry.schematic and other.exitID == entry.exitID then
            return string.format("train %s, put on the tracks behind its end of the scenery, has not come onto track %s yet", other.timetableID, track.id)
        end
    end
    return nil
end

---Puts the train of the given entry on the tracks behind its end of the scenery.
---@private
---@param entry SceneryEntry The entry.
---@param tile Tile The end of the scenery.
function EntrySchedule:spawn(entry, tile)
    local header = string.format("trainset %s %s %s %s", entry.name, tile.sceneryEndSpawnTrack, tostring(tile.sceneryEndSpawnOffset or 0), entry.velocity)
    -- Turned the other way by the end of the scenery or by the trainset, but not by both.
    local reversed = (tile.sceneryEndSpawnReversed == true) ~= (entry.reversed == true)
    local trainset = header .. (reversed and " reversed " or " ") .. entry.vehicles
    _Log.write(string.format("Putting train %s on the tracks behind end of the scenery %s of %s", entry.timetableID, entry.exitID, entry.schematic.shortcut), Severity.INFO)
    _API:spawnTrainset(trainset)
    entry.state, entry.spawnedAt = "spawned", _CurrentTime
end

---Gives the train of the given entry, put on the tracks, its timetable, once its driver is on the track of its end of the scenery: a vehicle
---of the trainset of the entry (see `SceneryEntry.vehicleNames`). Returns whether the entry is done: the timetable has been given, or not
---taken by the simulator, or the driver has not come within `SPAWN_TIMEOUT`, e.g. as the trainset has been put outside that track.
---@private
---@param entry SceneryEntry The entry.
---@param tile Tile The end of the scenery.
---@return boolean
function EntrySchedule:giveTimetable(entry, tile)
    local track = tile:getTrack()
    local driver = track and TrainCommands.findDriver(track)
    if track and driver and assert(entry.vehicleNames)[_API:vehicleGetSceneryName(driver) or ""] then
        local given, problem = TrainCommands.giveTimetable(track, entry.timetableID, entry.data, entry.startTime, driver)
        local values = {train = entry.timetableID, exit = entry.exitID, schematic = entry.schematic.shortcut, problem = problem}
        local message = Message(given and "entry.cameIn" or "entry.timetableNotTaken", values)
        _Com:notify(message, given and NotificationColor.GREEN or NotificationColor.RED)
        return true
    end
    if _CurrentTime:getInt() - assert(entry.spawnedAt):getInt() >= SPAWN_TIMEOUT then
        local message = Message("entry.driverNotOnTrack", {train = entry.timetableID, spawn = tostring(tile.sceneryEndSpawnTrack), track = tostring(tile.trackID),
            exit = entry.exitID, schematic = entry.schematic.shortcut})
        _Com:notify(message, NotificationColor.RED)
        return true
    end
    return false
end

---Returns the entries which have their vehicles, in the order they are put on the tracks: by their time, then by their timetable IDs.
---@private
---@return SceneryEntry[]
function EntrySchedule:getOrdered()
    local list = {}
    for i, entry in ipairs(self.entries) do
        if entry.state ~= "trainset" then
            table.insert(list, entry)
        end
    end
    table.sort(list, function(a, b)
        if a.time:getInt() ~= b.time:getInt() then
            return a.time:getInt() < b.time:getInt()
        end
        return a.timetableID < b.timetableID
    end)
    return list
end

---Puts the trains whose time has come on the tracks, if their ends of the scenery are free (see `:getEndProblem()`), and gives the trains put
---on the tracks their timetables (see `:giveTimetable()`). Why a train whose time has come waits is written to the log each time it changes.
---Called every second.
function EntrySchedule:update()
    for i, entry in ipairs(self:getOrdered()) do
        local tile = EntrySchedule.getEndTile(entry)
        local done = false
        if not tile then
            _Log.write(string.format("End of the scenery %s of %s of train %s is gone, the entry is dropped", entry.exitID, entry.schematic.shortcut, entry.timetableID), Severity.ERROR)
            done = true
        elseif entry.state == "planned" and _CurrentTime:getInt() >= entry.time:getInt() then
            local problem = self:getEndProblem(entry)
            if not problem then
                self:spawn(entry, tile)
            elseif problem ~= entry.waitReported then
                entry.waitReported = problem
                _Log.write(string.format("Train %s is not put on the tracks yet: %s", entry.timetableID, problem), Severity.INFO)
            end
        elseif entry.state == "spawned" then
            done = self:giveTimetable(entry, tile)
        end
        if done then
            for j = #self.entries, 1, -1 do
                if self.entries[j] == entry then
                    table.remove(self.entries, j)
                end
            end
        end
    end
end

---Returns the entry of a train through the given end of the scenery which is due within `ENTRY_HEADWAY`, or overdue, as it waits for the
---end to be free, so that no train goes out through it meanwhile, if it is used both ways (a single track). Returns `nil` if none is due.
---@param tile Tile The end of the scenery.
---@return SceneryEntry?
function EntrySchedule:getEntryDue(tile)
    for i, entry in ipairs(self:getOrdered()) do
        if entry.schematic == tile.schematic and entry.exitID == tile.warpID and entry.time:getInt() - _CurrentTime:getInt() <= ENTRY_HEADWAY then
            return entry
        end
    end
    return nil
end

---Returns the planned entries, one per line, e.g. `ROJ123: Dzw E_N at 10:12 (planned)`, or `nil` if there are none.
---@return Message?
function EntrySchedule:describe()
    local lines = {}
    for i, entry in ipairs(self:getOrdered()) do
        table.insert(lines, Message("entry.line", {train = entry.timetableID, schematic = entry.schematic.shortcut, exit = entry.exitID,
            time = entry.time:str(), state = Message("entry.state." .. entry.state)}))
    end
    return #lines > 0 and Message.list(lines, "\n") or nil
end

return EntrySchedule
