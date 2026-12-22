local Class = require("lua.core.class")
local json = require("lua.core.json")
local Severity = require("lua.core.Utils.LogSeverity")
local PathMode = require("lua.core.Enums.PathMode")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local Protocol = require("lua.core.Protocol")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local LogFileWriter = require("lua.Communication.LogFileWriter")
local CommandFileReader = require("lua.Communication.CommandFileReader")
local TrainCommands = require("lua.Dispatcher.TrainCommands")
local SwitchLocks = require("lua.Dispatcher.SwitchLocks")
local TimetableFile = require("lua.core.TimetableFile")

---The communication with the client: the log file of the session, which the client reads (see `Protocol`), with the outputs of the server
---and the inputs and the outputs of the simulator, and the commands of the client, read from the command file.
---@class Communication : Class
---@overload fun(): Communication
local Communication = Class:derive("Communication")

---The IDs of the objects of one kind in the log file, keyed by their names, e.g. `ids.tracks.sta1_iz2.id`.
---@alias ComIDTable table<string, {id: integer}>

---@alias CommandParameterType "string"|"number"|"integer"|"speed"|"next"|"switchState"|"pathMode"|"blockadeDirection"|"enum"|"json"|"track"|"switch"|"semaphore"|"schematic"|"blockade"

---Describes a single command parameter.
--- - `name` is used in error messages and in the command usage.
--- - If `optional` is set, the parameter can be omitted and `default` is used instead. Optional parameters must come after the required ones.
--- - If `greedy` is set, the parameter takes the rest of the command, spaces included. Only the last parameter can be greedy.
--- - `values` maps the accepted raw values to the parsed ones. Used only by the `"enum"` type.
---@alias CommandParameterManifest {name: string, type: CommandParameterType, optional: boolean?, default: any?, greedy: boolean?, values: table<string, any>?}

---Describes a single command. `execute` is called with the communication object and the parsed parameters, in order.
---@alias CommandManifest {description: string, parameters: CommandParameterManifest[], execute: fun(com: Communication, ...)}

---Sets the route asked for by hand, or tells the client what keeps it from being set (see `Schematic:reportRouteProblems()`).
---If no route is free, the best one, as if no track was occupied or reserved, tells what is in the way; if there is none either,
---no route leads there in the given mode. Called by the commands, which are in this file.
---@package
---@param schematic Schematic The schematic of the route.
---@param from string What the route starts from, e.g. the track or the semaphore, for the client.
---@param to string What the route leads to, e.g. the track ID, for the client.
---@param mode PathMode Whether it is a train or a shunting route.
---@param find fun(ignoreOccupied: boolean): Route? Finds the route.
function Communication:setRouteByHand(schematic, from, to, mode, find)
	local route = find(false)
	if route then
		schematic:setRoute(route, to)
		return
	end
	local best = find(true)
	if best then
		schematic:reportRouteProblems(best:getStartSemaphore() or from, to, best:getProblems())
		return
	end
	local message = Message(mode == PathMode.SHUNT and "route.noShuntRoute" or "route.noTrainRoute", {from = from, to = to})
	self:notify(message, NotificationColor.RED, Severity.INFO)
end

---All commands which can be sent to the server, keyed by the command name.
---A command is a single line, with the name and the parameters separated by spaces.
---@type table<string, CommandManifest>
local COM_COMMANDS = {
	s = {
		description = "Sets a semaphore. Speed `1` means Vmax. If `next` is a semaphore ID, it should be prefixed with a `:` character, like `s MMz_A 1 :MMz_X`.",
		parameters = {
			{name = "semaphore", type = "semaphore"},
			{name = "speed", type = "speed"},
			{name = "next", type = "next", optional = true},
			{name = "w24", type = "enum", values = {w24 = true}, optional = true, default = false}
		},
		---@param semaphore Semaphore The semaphore to be set.
		---@param speed number The speed to be displayed.
		---@param next Semaphore|number? The next semaphore or the speed on it. If not specified, the semaphore's default is used.
		---@param w24 boolean Whether the W24 sign should be displayed.
		execute = function(com, semaphore, speed, next, w24)
			semaphore:setW24(w24)
			semaphore:setSpeed(speed, next)
		end
	},
	su = {
		description = "Stops a semaphore and unreserves all tracks it has claimed.",
		parameters = {
			{name = "semaphore", type = "semaphore"}
		},
		---@param semaphore Semaphore The semaphore to be stopped.
		execute = function(com, semaphore)
			semaphore:stop()
			semaphore:unreserveAllTracks()
			_Obj.substituteWays:cancel(semaphore.id)
		end
	},
	j = {
		description = "Sets a switch, unless it is locked: its track is reserved for a route, occupied, or held for a move (but by hand), see `SwitchLocks`.",
		parameters = {
			{name = "switch", type = "switch"},
			{name = "+|-", type = "switchState"}
		},
		---@param switch Switch The switch to be set.
		---@param state boolean `true` for `+`, `false` for `-`.
		execute = function(com, switch, state)
			-- A switch locked by a route, a vehicle or a move stays as it is (see `SwitchLocks`).
			local lock = switch.state ~= state and SwitchLocks.getLock(switch.id)
			if lock then
				com:notify(lock, NotificationColor.ORANGE)
				return
			end
			local success = switch:setState(state)
			if not success then
				com:notify(Message("command.switchForced", {switch = switch.id}), NotificationColor.ORANGE)
			end
		end
	},
	ju = {
		description = "Unforces a switch.",
		parameters = {
			{name = "switch", type = "switch"}
		},
		---@param switch Switch The switch to be unforced.
		execute = function(com, switch)
			switch:setForced(false)
		end
	},
	t = {
		description = "Sets a track state.",
		parameters = {
			{name = "track", type = "track"},
			-- The values are names of the `Track` methods to be called.
			{name = "free|busy|res", type = "enum", values = {free = "free", busy = "busy", res = "reserve"}}
		},
		---@param track Track The track to be set.
		---@param method "free"|"busy"|"reserve" The name of the `Track` method to be called.
		execute = function(com, track, method)
			track[method](track)
		end
	},
	tr = {
		description = "Reserves a track, optionally for a semaphore.",
		parameters = {
			{name = "track", type = "track"},
			{name = "semaphore", type = "semaphore", optional = true}
		},
		---@param track Track The track to be reserved.
		---@param semaphore Semaphore? The semaphore the track should be reserved for, if any.
		execute = function(com, track, semaphore)
			track:reserve(semaphore)
		end
	},
	tc = {
		description = "Sends a command to the driver of the train on a track, if it is the only train with a driver there.",
		parameters = {
			{name = "track", type = "track"},
			{name = "str", type = "string"},
			{name = "num1", type = "number", optional = true, default = 0},
			{name = "num2", type = "number", optional = true, default = 0}
		},
		---@param track Track The track the train is on.
		---@param str string The command string.
		---@param num1 number The first number.
		---@param num2 number The second number.
		execute = function(com, track, str, num1, num2)
			local sent, problem = TrainCommands.send(track, str, num1, num2)
			if not sent then
				com:notify(Message("command.notSent", {command = str, problem = problem}), NotificationColor.RED)
			end
		end
	},
	ob = {
		description = "Runs the locomotive of the train standing on a track around its train, to its other end.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is standing on.
		execute = function(com, track)
			_Obj:startRunAround(track)
		end
	},
	obx = {
		description = "Stops the run-around of the train standing on a track. The routes set for it stay.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train has been standing on.
		execute = function(com, track)
			_Obj:stopRunAround(track)
		end
	},
	mn = {
		description = "Makes the shunting locomotive standing on the first track take the cars, all of them (`w` or nothing), the given number of the ones nearest to it, or as many as fit on the target track (`z`), from the second track to the third one, coupling them to the cars there, and go back: `t` - freight cars, `o` - passenger cars; `k` - in pieces, if they fit on no head track.",
		parameters = {
			{name = "locomotive track", type = "track"},
			{name = "cars track", type = "track"},
			{name = "target track", type = "track"},
			{name = "t|o", type = "enum", values = {t = false, o = true}, optional = true, default = false},
			{name = "count|w|z", type = "string", optional = true},
			{name = "k", type = "enum", values = {k = true}, optional = true, default = false}
		},
		---@param track Track The track the locomotive stands on.
		---@param from Track The track the cars stand on.
		---@param to Track The track the cars are taken to.
		---@param passenger boolean Whether the cars are passenger cars.
		---@param countText string? How many cars are taken, `z` for as many as fit, or `w` or `nil` for all of them.
		---@param pieces boolean Whether they may be taken in pieces.
		execute = function(com, track, from, to, passenger, countText, pieces)
			local fill = countText == "z"
			if countText == "w" then
				countText = nil
			end
			local count = (countText and not fill) and tonumber(countText) or nil
			if countText and not fill and not (count and count >= 1 and count % 1 == 0) then
				com:notify(Message("shunting.notStarted", {track = track.id, problem = Message("shunting.program.badCount")}), NotificationColor.RED)
				return
			end
			_Obj:startShunting(track, from, to, passenger, count, {fill = fill, pieces = pieces})
		end
	},
	tz = {
		description = "Holds a track by hand, without a route: no train or shunting goes over it or stops on it until it is released (`tzx`).",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track.
		execute = function(com, track)
			_Obj:holdTrackByHand(track)
		end
	},
	tzx = {
		description = "Releases the hold of a track, by hand or for a move, e.g. the target track of a shunting, which then stops.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track.
		execute = function(com, track)
			_Obj:releaseTrackByHand(track)
		end
	},
	mpx = {
		description = "Skips the shunting of the train standing on a track with its own locomotive at its stop (see `TrainShunting`), or what is left of it: the train may leave. The routes set for it stay.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train stands on.
		execute = function(com, track)
			_Obj:skipTrainShunting(track)
		end
	},
	mnx = {
		description = "Stops the shunting of the locomotive on a track, or which takes cars from or to it. The routes set for it stay.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track.
		execute = function(com, track)
			_Obj:stopShunting(track)
		end
	},
	mnp = {
		description = "Controls the shunting program of a track: its home track, a track of its current task, or a track its locomotive is on: `w` - resumes the paused program from its task, `p` - skips the task of the paused program, `x` - stops the program.",
		parameters = {
			{name = "track", type = "track"},
			{name = "w|p|x", type = "enum", values = {w = "resume", p = "skip", x = "stop"}}
		},
		---@param track Track The track.
		---@param action "resume"|"skip"|"stop" What to do.
		execute = function(com, track, action)
			_Obj:controlShuntingProgram(track, action)
		end
	},
	mnpp = {
		description = "Controls the shunting program of the given ID, as `mnp` does: `w` - resumes the paused program from its task, `p` - skips the task of the paused program, `x` - stops the program.",
		parameters = {
			{name = "w|p|x", type = "enum", values = {w = "resume", p = "skip", x = "stop"}},
			{name = "program", type = "string", greedy = true}
		},
		---@param action "resume"|"skip"|"stop" What to do.
		---@param id string The ID of the program.
		execute = function(com, action, id)
			_Obj:controlShuntingProgramByID(id, action)
		end
	},
	mnpg = {
		description = "Starts the shunting program of the given ID from the given task, in any state, stopping its task going on, whose routes set stay.",
		parameters = {
			{name = "task", type = "integer"},
			{name = "program", type = "string", greedy = true}
		},
		---@param task integer The task to start from.
		---@param id string The ID of the program.
		execute = function(com, task, id)
			_Obj:startShuntingProgram(id, task)
		end
	},
	mnr = {
		description = "Loads the shunting programs of the file of the timetables again: the changed ones take their new tasks, once their task going on has finished, the removed ones stop, and the new ones start. The timetables and the circulations stay.",
		parameters = {},
		execute = function(com)
			_Obj.circulations:reloadShunting()
		end
	},
	b = {
		description = "Switches the blockade direction: `p` - forward, `n` - backward, `x` - off.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "p|n|x", type = "blockadeDirection", optional = true, default = BlockadeDirection.OFF}
		},
		---@param blockade Blockade The blockade to be switched.
		---@param direction BlockadeDirection The new direction.
		execute = function(com, blockade, direction)
			blockade:setDirection(direction)
		end
	},
	bca = {
		description = "Admits a train onto the closed track of a blockade (`1`), e.g. a work train, so that it is let onto it, or takes the admission back (`0`). The admission ends when the train has left the track.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "train", type = "string"},
			{name = "1|0", type = "enum", values = {["1"] = true, ["0"] = false}, optional = true, default = true},
		},
		---@param blockade Blockade The blockade whose closed track the train is admitted onto.
		---@param timetableID string The timetable ID of the train.
		---@param admitted boolean Whether to admit the train.
		execute = function(com, blockade, timetableID, admitted)
			_Obj:setBlockadeAdmitted(blockade, timetableID, admitted)
		end
	},
	bc = {
		description = "Closes the track of a blockade (`1`), so that no train is let onto it and the trains take the other track, or opens it (`0`). Only an empty track can be closed.",
		parameters = {
			{name = "blockade", type = "blockade"},
			{name = "1|0", type = "enum", values = {["1"] = true, ["0"] = false}, optional = true, default = true},
		},
		---@param blockade Blockade The blockade whose track is to be closed or opened.
		---@param closed boolean Whether to close the track.
		execute = function(com, blockade, closed)
			_Obj:setBlockadeClosed(blockade, closed)
		end
	},
	p = {
		description = "Pathfinds and dispatches a route between two tracks: `t` - train, `s` - shunting.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "track1", type = "string"},
			{name = "track2", type = "string"},
			{name = "t|s", type = "pathMode", optional = true, default = PathMode.TRAIN}
		},
		---@param schematic Schematic The schematic to pathfind on.
		---@param track1 string The ID of the track to pathfind from.
		---@param track2 string The ID of the track to pathfind to.
		---@param mode PathMode Whether to display a train or a shunting signal.
		execute = function(com, schematic, track1, track2, mode)
			com:setRouteByHand(schematic, track1, track2, mode, function(ignoreOccupied)
				return schematic:pathfind(track1, track2, mode, ignoreOccupied)
			end)
		end
	},
	pm = {
		description = "Pathfinds and dispatches a route between two tiles given by their coordinates: `t` - train, `s` - shunting.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "x1", type = "integer"},
			{name = "y1", type = "integer"},
			{name = "x2", type = "integer"},
			{name = "y2", type = "integer"},
			{name = "t|s", type = "pathMode", optional = true, default = PathMode.TRAIN}
		},
		---@param schematic Schematic The schematic to pathfind on.
		---@param x1 integer The X coordinate of the tile to pathfind from. Must be a semaphore tile.
		---@param y1 integer The Y coordinate of the tile to pathfind from.
		---@param x2 integer The X coordinate of the tile to pathfind to.
		---@param y2 integer The Y coordinate of the tile to pathfind to.
		---@param mode PathMode Whether to display a train or a shunting signal.
		execute = function(com, schematic, x1, y1, x2, y2, mode)
			local tile1, tile2 = schematic:assertGetTile(x1, y1), schematic:assertGetTile(x2, y2)
			com:setRouteByHand(schematic, tile1.semaphoreID or tile1:getLocation(), tile2.trackID or tile2:getLocation(), mode, function(ignoreOccupied)
				return schematic:pathfindTiles(tile1, tile2, mode, ignoreOccupied)
			end)
		end
	},
	sz = {
		description = "Lights the substitute signal on a semaphore by hand, for the way to a tile, both given by their coordinates.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "x1", type = "integer"},
			{name = "y1", type = "integer"},
			{name = "x2", type = "integer"},
			{name = "y2", type = "integer"}
		},
		---@param schematic Schematic The schematic of the semaphore.
		---@param x1 integer The X coordinate of the tile of the semaphore.
		---@param y1 integer The Y coordinate of the tile of the semaphore.
		---@param x2 integer The X coordinate of the tile the way leads to.
		---@param y2 integer The Y coordinate of the tile the way leads to.
		execute = function(com, schematic, x1, y1, x2, y2)
			schematic:lightSubstituteByHand(schematic:assertGetTile(x1, y1), schematic:assertGetTile(x2, y2))
		end
	},
	r = {
		description = "Reloads all schematics, or only the specified one.",
		parameters = {
			-- Not a `schematic`, because a new schematic which does not exist yet can be loaded too.
			{name = "schematic", type = "string", optional = true}
		},
		---@param schematicID string? The shortcut of the schematic to be (re)loaded. If not specified, all schematics are reloaded.
		execute = function(com, schematicID)
			_LoadSchematics(schematicID)
		end
	},
	e = {
		description = "Dispatches an event.",
		parameters = {
			{name = "event", type = "string"}
		},
		---@param event string The name of the event to be dispatched.
		execute = function(com, event)
			_API:eventDispatch(event)
		end
	},
	st = {
		description = "Spawns a trainset. Right after `spe`, the trainset is the one of the train coming in, put on the tracks at its time instead.",
		parameters = {
			{name = "trainset", type = "string", greedy = true}
		},
		---@param trainset string The trainset entry to be parsed and spawned.
		execute = function(com, trainset)
			local taken = _Obj.entrySchedule:takeTrainset(trainset)
			if taken then
				return
			end
			local placed = _API:spawnTrainset(trainset)
			com.spawnPending = not placed
		end
	},
	spe = {
		description = "Plans a train coming into the scenery through an end of it: the server puts it on the tracks behind that end at its time and gives it the timetable, in stringified JSON as for `ttd`. The trainset of the train must come right after, as for `st`.",
		parameters = {
			{name = "schematic", type = "schematic"},
			{name = "end", type = "string"},
			{name = "number", type = "string"},
			{name = "time", type = "string"},
			{name = "data", type = "json", greedy = true}
		},
		---@param schematic Schematic The schematic of the end of the scenery.
		---@param exitID string The ID of the end of the scenery.
		---@param number string The full train number, e.g. `"ROJ55101"`.
		---@param time string The starting timetable time, e.g. `"10:30"`.
		---@param data table The timetable data.
		execute = function(com, schematic, exitID, number, time, data)
			com:warnMissingStations(number, data)
			local entry, problem = _Obj.entrySchedule:plan(schematic, exitID, number, time, data)
			if not entry then
				_Obj.entrySchedule:rejectTrainset()
				com:notify(Message("entry.notPlannedOf", {train = number, problem = problem}), NotificationColor.RED)
			end
		end
	},
	spl = {
		description = "Lists the trains planned to come into the scenery through its ends, see `spe`.",
		parameters = {},
		execute = function(com)
			com:notify(_Obj.entrySchedule:describe() or Message("entry.nonePlanned"), NotificationColor.GREEN)
		end
	},
	tt = {
		description = "Creates a notification specifying what timetable the train on the given track has.",
		parameters = {
			{name = "track", type = "track"}
		},
		---@param track Track The track the train is on.
		execute = function(com, track)
			-- Also the train whose wagons, which do not tell their train, are on the track.
			local names = _Obj.trainTracker:getTrainsOnTrack(track)
			if #names == 0 then
				com:notify(Message("command.noTimetable"), NotificationColor.RED)
			elseif #names == 1 then
				com:notify(Message("command.timetable", {name = names[1]}), NotificationColor.GREEN)
			else
				com:notify(Message("command.timetables", {names = table.concat(names, ", ")}), NotificationColor.GREEN)
			end
		end
	},
	seed = {
		description = "Shows the seed of the random decisions of the session, or sets a new one, e.g. to repeat a session.",
		parameters = {
			{name = "seed", type = "integer", optional = true}
		},
		---@param seed integer? The new seed. If not specified, the current one is only shown.
		execute = function(com, seed)
			if seed then
				_SetRandomSeed(seed)
			end
			com:notify(Message("command.seed", {seed = _Random:getSeed()}), NotificationColor.GREEN)
		end
	},
	ttd = {
		description = "Generates a timetable and gives it to the train on the given track, if it is the only train with a driver there. Timetable data is in stringified JSON.",
		parameters = {
			{name = "track", type = "track"},
			{name = "number", type = "string"},
			{name = "time", type = "string"},
			{name = "data", type = "json", greedy = true}
		},
		---@param track Track The track the train is on.
		---@param number string The full train number, e.g. `"ROJ55101"`.
		---@param time string The starting timetable time, e.g. `"10:30"`.
		---@param data table The timetable data.
		execute = function(com, track, number, time, data)
			com:warnMissingStations(number, data)
			local sent, problem = TrainCommands.giveTimetable(track, number, data, time)
			if not sent then
				com:notify(Message("command.timetableNotGiven", {train = number, problem = problem}), NotificationColor.RED)
			end
		end
	}
}

-- Settings that should be changeable by the player!
local COM_IO_INTERVAL = 0.25

---The parsers of the parameters of the commands, by their types (see `CommandParameterManifest`): each one returns the value of the given
---raw text, or `nil` if it is not valid. The ones of the objects throw an error if the object does not exist.
---@type table<string, fun(raw: string, manifest: CommandParameterManifest): any?>
local PARAMETER_PARSERS = {
	string = function(raw) return raw end,
	number = function(raw) return tonumber(raw) end,
	integer = function(raw)
		local n = tonumber(raw)
		return n and math.floor(n)
	end,
	speed = function(raw) return Protocol.Command.decodeSpeed(raw) end,
	-- The next speed, or the next semaphore.
	next = function(raw)
		local next = Protocol.Command.decodeNext(raw)
		if type(next) == "string" then
			return _Obj:assertGetSemaphore(next)
		end
		return next
	end,
	switchState = function(raw) return Protocol.Command.decodeSwitchState(raw) end,
	pathMode = function(raw) return Protocol.Command.decodePathMode(raw) end,
	blockadeDirection = function(raw) return Protocol.Command.decodeBlockadeDirection(raw) end,
	enum = function(raw, manifest) return manifest.values[raw] end,
	json = function(raw)
		local success, data = pcall(json.decode, raw)
		return success and data or nil
	end,
	track = function(raw) return _Obj:assertGetTrack(raw) end,
	switch = function(raw) return _Obj:assertGetSwitch(raw) end,
	semaphore = function(raw) return _Obj:assertGetSemaphore(raw) end,
	schematic = function(raw) return _Obj:assertGetSchematic(raw) end,
	blockade = function(raw) return _Obj:assertGetBlockade(raw) end,
}

---The opcodes which register the objects of each kind in the log file, keyed as `Communication.ids`. The objects of the kinds `adHoc`
---are registered when they are first sent, as the server does not know them all ahead, e.g. the vehicles. The other ones must have been
---registered by their `init*` function before they are sent.
---@type table<string, {op: integer, adHoc: boolean?}>
local ID_KINDS = {
	schematics = {op = Protocol.Op.INIT_SCHEMATIC},
	tracks = {op = Protocol.Op.INIT_TRACK},
	switches = {op = Protocol.Op.INIT_SWITCH},
	semaphores = {op = Protocol.Op.INIT_SEMAPHORE},
	blockades = {op = Protocol.Op.INIT_BLOCKADE},
	vehicles = {op = Protocol.Op.INIT_VEHICLE, adHoc = true},
	timetables = {op = Protocol.Op.INIT_TIMETABLE, adHoc = true},
	events = {op = Protocol.Op.INIT_SIM_EVENT, adHoc = true},
}

---Creates the communication, with no log file started yet (see `:init()`).
function Communication:new()
	---The commands of the last read which wait for the next one, as they came after a command which has spawned a trainset that the simulator
	---has not placed yet (see `API:spawnTrainset()`), joined by newline characters. `nil` if none wait.
	---@type string?
	self.waitingCommands = nil
	---Set by a command which has spawned a trainset that the simulator places only later: the commands after it wait for the next read,
	---e.g. a timetable for that train, which needs the train on its track.
	self.spawnPending = false
	---The log file of the session, which this communication writes the messages to, see `LogFileWriter`.
	self.logFile = LogFileWriter()
	---The command file, which this communication reads the commands of the client from, see `CommandFileReader`.
	self.commandFile = CommandFileReader()
	---The IDs of the objects in the log file, by their kinds, see `ComIDTable`.
	---@type table<string, ComIDTable>
	self.ids = {schematics = {}, tracks = {}, switches = {}, semaphores = {}, blockades = {}, vehicles = {}, timetables = {}, events = {}}
	---The last timetable name sent for each vehicle, so that `setVehicleTimetable` is only sent when it changes.
	---@type table<string, string|false>
	self.vehicleTimetables = {}
	---The consist and the length last written for each train, as one text, keyed by its timetable ID, see `Communication:setTrainConsist()`.
	---@type table<string, string>
	self.trainConsists = {}
	---How many objects of each kind have been registered, keyed as `ids`: the ID of the next one is one more.
	---@type table<string, integer>
	self.counters = {}
	---Whether the log file has been started (see `Communication:init()`). The inputs and the outputs of the simulator are written only after that,
	---as nothing may come before the header.
	self.initialized = false
end

---Starts the log file of the session of the given scenario (see `LogFileWriter:start()`) with its header, clears the command file,
---and starts reading the commands and saving the log file regularly.
---@param scenario string The name of the scenario.
function Communication:init(scenario)
	self.logFile:start(scenario)
	self:sendHeader()
	self.commandFile:clear()
	_CreateLoopEvent("tick_com", function() self:tick() end, COM_IO_INTERVAL)
end

---Starts the log file: sends its header and the version of the protocol.
function Communication:sendHeader()
	self:sendBytes(Protocol.HEADER)
	self:sendBytes(Protocol.VERSION)
	self.initialized = true
end

---Sends some bytes. A list of bytes is expected, not the raw byte value.
---Each one must be a whole number from 0 to 255, and none may be missing: anything else is an error of the server, raised before any of them
---is sent, as a byte left out or cut down would put the client out of step with the rest of the log file. A missing last one cannot be told
---from a shorter list, so an optional value is checked by its caller, e.g. `:setSemaphore()`.
---@param bytes integer[] List of bytes to be sent.
function Communication:sendBytes(bytes)
	local count = table.maxn(bytes)
	for i = 1, count do
		local n = bytes[i]
		if type(n) ~= "number" or n < 0 or n > 255 or n % 1 ~= 0 then
			error(string.format("Illegal byte %s at %s of %s in `Communication:sendBytes()`", tostring(n), i, count))
		end
	end
	for i = 1, count do
		self:send(string.char(bytes[i]))
	end
end

---Sends a text message in bytes, alongside a null terminator byte.
---@param text string Text to be sent to the log file.
function Communication:sendText(text)
	self:send(text .. string.char(0x00))
end

---Sends a raw string of bytes to the contents of the log file, see `LogFileWriter:write()`.
---@param str string Raw string to be added.
function Communication:send(str)
	self.logFile:write(str)
end

---Reads the commands of the client and saves the log file (see `LogFileWriter:save()`). Called every `COM_IO_INTERVAL` seconds.
function Communication:tick()
	self:readCommands()
	self.logFile:save()
end

---Reads the commands which have come to the command file (see `CommandFileReader:read()`) and executes them, after the commands of the last
---read which wait (see `:doCommands()`). These are executed also when no new commands have come.
function Communication:readCommands()
	self:doCommands(self.commandFile:read())
end

---Processes multiple commands, separated by newline characters, after the commands of the last read which wait.
---The commands after one which has spawned a trainset that the simulator places only in its next update wait for the next read.
---@param commands string? The commands, or `nil` if there are no new ones.
function Communication:doCommands(commands)
	local all = {}
	for i, text in ipairs({self.waitingCommands or "", commands or ""}) do
		if text ~= "" then
			table.insert(all, text)
		end
	end
	self.waitingCommands = nil
	if #all == 0 then
		return
	end
	local lines = _Utils.strSplit(table.concat(all, "\n"), "\n")
	for i, line in ipairs(lines) do
		local success, result = pcall(function() self:doCommand(line) end)
		if not success then
			self:notify(Message("command.invalid", {command = line, problem = tostring(result)}), NotificationColor.RED)
		end
		if self.spawnPending then
			self.spawnPending = false
			-- Written also when no command comes after it, as a replay gives the commands which have waited only in the read they have run in.
			_Log.write("[COMMUNICATION] The trainset is placed by the simulator in its next update, so the commands after it wait for the next read", Severity.INFO)
			if i < #lines then
				self.waitingCommands = table.concat(lines, "\n", i + 1)
			end
			return
		end
	end
end

---Executes a single command. Throws an error if the command is unknown or its parameters are invalid.
---@param command string The command, with the name and the parameters separated by spaces.
function Communication:doCommand(command)
	-- Ignore trailing whitespace, including `\r` from Windows line endings.
	command = command:gsub("%s+$", "")
	if command == "" then
		return
	end
	_Log.write("[COMMUNICATION] Processing command: `" .. command .. "`", Severity.INFO)
	self:recordClientCommand(command)
	local operands = _Utils.strSplit(command, " ")
	local name = operands[1]
	local manifest = COM_COMMANDS[name]
	if not manifest then
		error("Unrecognized command: " .. tostring(name), 0)
	end
	local parameters = self:parseParameters(name, operands)
	_Obj.entrySchedule:onCommand(name)
	manifest.execute(self, unpack(parameters, 1, #manifest.parameters))
end

---Parses the parameters of the given command.
---Returns the parsed parameters in order. Omitted optional parameters get their default values, which can be `nil`.
---Throws an error if a required parameter is missing, a parameter is invalid or there are too many parameters.
---@param name string The command name. It must exist in the command table.
---@param operands string[] The command split by spaces. The first element is the command name.
---@return any[]
function Communication:parseParameters(name, operands)
	local manifests = COM_COMMANDS[name].parameters
	local parameters = {}
	for i, manifest in ipairs(manifests) do
		local raw = operands[i + 1]
		if manifest.greedy and raw then
			-- Take the rest of the command.
			raw = table.concat(operands, " ", i + 1)
		end
		if not raw or raw == "" then
			if not manifest.optional then
				error(string.format("Missing parameter `%s`. Usage: %s", manifest.name, self:getCommandUsage(name)), 0)
			end
			parameters[i] = manifest.default
		else
			local value = self:parseParameter(manifest, raw)
			if value == nil then
				error(string.format("Invalid value `%s` for parameter `%s` (expected %s). Usage: %s", raw, manifest.name, manifest.type, self:getCommandUsage(name)), 0)
			end
			parameters[i] = value
		end
	end
	local lastManifest = manifests[#manifests]
	if #operands - 1 > #manifests and not (lastManifest and lastManifest.greedy) then
		error(string.format("Too many parameters. Usage: %s", self:getCommandUsage(name)), 0)
	end
	return parameters
end

---Parses a command parameter, see `PARAMETER_PARSERS`.
---Returns `nil` if the raw value is not valid for this parameter.
---Object parameters (tracks, semaphores, etc.) throw an error if the object does not exist.
---@param manifest CommandParameterManifest The parameter manifest.
---@param raw string The raw string to be parsed.
---@return any?
function Communication:parseParameter(manifest, raw)
	local parser = assert(PARAMETER_PARSERS[manifest.type], string.format("Unknown parameter type `%s`", tostring(manifest.type)))
	return parser(raw, manifest)
end

---Returns the usage of the given command, for example `s <semaphore> <speed> [next] [w24]`.
---Required parameters are in angle brackets, optional ones are in square brackets. Greedy parameters end with `...`.
---@param name string The command name. It must exist in the command table.
---@return string
function Communication:getCommandUsage(name)
	local usage = name
	for i, manifest in ipairs(COM_COMMANDS[name].parameters) do
		local text = manifest.name .. (manifest.greedy and "..." or "")
		usage = usage .. " " .. (manifest.optional and ("[" .. text .. "]") or ("<" .. text .. ">"))
	end
	return usage
end

---A part of a message to the log file (see `Communication:sendMessage()`): bytes, or a text, sent with its null terminator.
---@alias ComMessagePart integer[]|string

---Sends a message to the log file: its opcode, and then its parts in order.
---The IDs of the objects in it are to be found (see `:getID()`) before it is sent, as finding one may register its object first.
---@param op integer The opcode, see `Protocol.Op`.
---@param parts ComMessagePart[]? The parts.
function Communication:sendMessage(op, parts)
	self:sendBytes({op})
	if parts then
		for i, part in ipairs(parts) do
			if type(part) == "string" then
				self:sendText(part)
			else
				self:sendBytes(part)
			end
		end
	end
end

---Writes an input or an output of the simulator to the log file, as `:sendMessage()`, but only once the log file has been started
---(see `Communication.initialized`), as nothing may come before its header. A recorder which finds the IDs of objects (see `:getID()`)
---checks that itself before finding them, as an object would be registered before the header.
---@param op integer The opcode, see `Protocol.Op`.
---@param parts ComMessagePart[]? The parts.
function Communication:record(op, parts)
	if self.initialized then
		self:sendMessage(op, parts)
	end
end

---Returns the number of the object of the given kind with the given name in the log file, or `nil` if it is not registered.
---An object of a kind registered when it is first sent (see `ID_KINDS`) is registered first, if needed.
---@param kind string The kind, a key of `Communication.ids`, e.g. `"tracks"`.
---@param name string The name of the object.
---@return integer?
function Communication:getNumber(kind, name)
	if not self.ids[kind][name] and ID_KINDS[kind].adHoc then
		self:initObject(kind, name)
	end
	local object = self.ids[kind][name]
	return object and object.id
end

---Returns the two bytes of the ID of the object of the given kind with the given name (see `:getNumber()`), or `Protocol.NO_ID` for no object.
---An object which must have been registered and is not is logged as an error, and sent as no object.
---@param kind string The kind, a key of `Communication.ids`, e.g. `"tracks"`.
---@param name string? The name of the object, or `nil` for none.
---@return integer[]
function Communication:getID(kind, name)
	if not name then
		return Protocol.NO_ID
	end
	local number = self:getNumber(kind, name)
	if not number then
		_Log.write("[COMMUNICATION] Tried to access a nonexistent ID: " .. tostring(name), Severity.ERROR)
		return Protocol.NO_ID
	end
	return Protocol.intToBytes(number, 2)
end

---Registers a new object of the given kind in the log file: it gets the next number of its kind, and the client is told its name.
---Each kind has its own numbers, of 2 bytes, so that there can be 65,535 objects of each kind.
---@param kind string The kind, a key of `Communication.ids`, e.g. `"tracks"`.
---@param name string The object name to be registered.
---@param parts ComMessagePart[]? What is sent after the name, e.g. the type of a semaphore.
function Communication:initObject(kind, name, parts)
	self.counters[kind] = (self.counters[kind] or 0) + 1
	self.ids[kind][name] = {id = self.counters[kind]}
	local message = {name}
	if parts then
		for i, part in ipairs(parts) do
			table.insert(message, part)
		end
	end
	self:sendMessage(ID_KINDS[kind].op, message)
end

function Communication:initSchematic(name)
	self:initObject("schematics", name)
end

function Communication:initTrack(name)
	self:initObject("tracks", name)
end

function Communication:initSwitch(name)
	self:initObject("switches", name)
end

---Registers a semaphore of the given type.
---@param name string The semaphore ID.
---@param type SemaphoreType The type.
function Communication:initSemaphore(name, type)
	self:initObject("semaphores", name, {{Protocol.encodeEnum(SemaphoreType, type)}})
end

function Communication:initBlockade(name)
	self:initObject("blockades", name)
end

function Communication:initVehicle(name)
	self:initObject("vehicles", name)
end

---Registers a timetable by its name (train number), unless it has already been registered.
---A timetable which is issued again under the same name keeps its ID.
---@param name string The timetable name, e.g. `"ROJ55101"`.
function Communication:initTimetable(name)
	self:getNumber("timetables", name)
end

---Sends the state of a track. See `Protocol.encodeTrackState()`.
---@param id string The track ID.
---@param occupied boolean Whether a vehicle is on the track.
---@param reserved boolean Whether a route is set over the track.
function Communication:setTrack(id, occupied, reserved)
	self:sendMessage(Protocol.Op.SET_TRACK, {self:getID("tracks", id), {Protocol.encodeTrackState(occupied, reserved)}})
end

---Sends the switch state. See `Protocol.encodeSwitchState()`.
---@param id string The switch ID.
---@param state boolean `true` for "+", `false` for "-".
---@param forced boolean Whether the switch is forced ("rozprucie").
function Communication:setSwitch(id, state, forced)
	self:sendMessage(Protocol.Op.SET_SWITCH, {self:getID("switches", id), {Protocol.encodeSwitchState(state, forced)}})
end

---Sends the state of a semaphore: its displayed speed and next speed, and its image.
---@param id string The semaphore ID.
---@param speed integer The displayed speed.
---@param nextSpeed integer? The displayed speed on the next semaphore.
---@param image string The image.
function Communication:setSemaphore(id, speed, nextSpeed, image)
	local imageByte = assert(Protocol.IMAGES[image], string.format("Semaphore %s: no image %s in the protocol", id, tostring(image)))
	self:sendMessage(Protocol.Op.SET_SEMAPHORE, {self:getID("semaphores", id), {Protocol.encodeSpeed(speed), Protocol.encodeSpeed(nextSpeed), imageByte}})
end

---Sends the signs a semaphore shows besides its image to the client, see `Protocol.encodeSemaphoreSigns()`.
---@param id string The semaphore ID.
---@param w24 boolean Whether it shows W24.
---@param w26 boolean? The tracks its W26 shows: `true` for the suburban ones, `false` for the long-distance ones, `nil` when it is off.
function Communication:setSemaphoreSigns(id, w24, w26)
	self:sendMessage(Protocol.Op.SET_SEMAPHORE_SIGNS, {self:getID("semaphores", id), {Protocol.encodeSemaphoreSigns(w24, w26)}})
end

---Sends the direction of a blockade.
---@param id string The blockade ID.
---@param direction BlockadeDirection The direction.
function Communication:setBlockade(id, direction)
	self:sendMessage(Protocol.Op.SET_BLOCKADE, {self:getID("blockades", id), {Protocol.encodeEnum(BlockadeDirection, direction)}})
end

---Sends the trains admitted onto the closed track of a blockade, see `LineTraffic:setAdmitted()`.
---@param id string The blockade ID.
---@param timetableIDs string[] The timetable IDs of the trains, in alphabetical order.
function Communication:setBlockadeAdmitted(id, timetableIDs)
	self:sendMessage(Protocol.Op.SET_BLOCKADE_ADMITTED, {self:getID("blockades", id), table.concat(timetableIDs, ",")})
end

---Sends the trains waiting to go onto a blockade, and why, see `LineTraffic:sendQueues()`.
---@param id string The blockade ID.
---@param text string The trains, see `Protocol.encodeLineQueue()`.
function Communication:setBlockadeQueue(id, text)
	self:sendMessage(Protocol.Op.SET_BLOCKADE_QUEUE, {self:getID("blockades", id), text})
end

---Sends whether the track of a blockade is closed, see `LineTraffic:setClosed()`.
---@param id string The blockade ID.
---@param closed boolean Whether the track is closed.
function Communication:setBlockadeClosed(id, closed)
	self:sendMessage(Protocol.Op.SET_BLOCKADE_CLOSED, {self:getID("blockades", id), {Protocol.encodeFlag(closed)}})
end

---Sends the hold of a track by the dispatcher (see `TrackHold`), or that it has been released.
---@param id string The track ID.
---@param hold TrackHold? The hold, or `nil` once it has been released.
function Communication:setTrackHold(id, hold)
	local holder = hold and Protocol.encodeEnum(TrackHoldHolder, hold.holder)
	local reason = hold and Protocol.encodeEnum(TrackHoldReason, hold.reason)
	self:sendMessage(Protocol.Op.SET_TRACK_HOLD, {self:getID("tracks", id), {Protocol.encodeOptionalEnum(holder)}, hold and hold.id or "", {Protocol.encodeOptionalEnum(reason)}})
end

function Communication:setTrackReservation(id, semaphoreID)
	self:sendMessage(Protocol.Op.SET_TRACK_RESERVATION, {self:getID("tracks", id), self:getID("semaphores", semaphoreID)})
end

---Sends that a vehicle has entered a track. The vehicle is registered first, if needed.
---@param id string The track ID.
---@param vehicleID string The vehicle ID.
function Communication:incTrackVehicle(id, vehicleID)
	local vehicle = self:getID("vehicles", vehicleID)
	self:sendMessage(Protocol.Op.INC_TRACK_VEHICLE, {self:getID("tracks", id), vehicle})
end

function Communication:decTrackVehicle(id, vehicleID)
	self:sendMessage(Protocol.Op.DEC_TRACK_VEHICLE, {self:getID("tracks", id), self:getID("vehicles", vehicleID)})
end

---Converts a time into a list of three bytes, see `Protocol.encodeTime()`. A time which does not fit is logged and sent as no time.
---@param time Time? The time to be converted.
---@return [integer, integer, integer]
function Communication:timeToBytes(time)
	local n, outOfRange = Protocol.encodeTime(time)
	if outOfRange then
		_Log.write("[COMMUNICATION] Time out of range: " .. tostring(time), Severity.ERROR)
	end
	return Protocol.intToBytes(n, 3)
end

---(Re)creates a timetable on the client side, with `stopCount` empty stops. Any previous stops of this timetable are removed.
---Registers the timetable if necessary. The stops should be sent with `self:setTimetableStop()` afterwards.
---@param id string The timetable name (train number).
---@param category string? The train category.
---@param name string? The train name.
---@param line string? The train line.
---@param stopCount integer The number of stops in this timetable.
function Communication:setTimetable(id, category, name, line, stopCount)
	local timetable = self:getID("timetables", id)
	self:sendMessage(Protocol.Op.SET_TIMETABLE, {
		timetable, Protocol.encodeOptionalText(category), Protocol.encodeOptionalText(name), Protocol.encodeOptionalText(line), {stopCount},
	})
end

---Sends the planned data of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param entry TimetableEntry The stop data.
function Communication:setTimetableStop(id, index, entry)
	self:sendMessage(Protocol.Op.SET_TIMETABLE_STOP, {
		self:getID("timetables", id), {index}, entry.name, Protocol.encodeOptionalText(entry.track),
		self:timeToBytes(entry.arrival), self:timeToBytes(entry.departure), {Protocol.encodeOptionalByte(entry.speed)},
		Protocol.encodeOptionalText(entry.km and tostring(entry.km)), {Protocol.encodeOptionalByte(entry.tracks)},
	})
end

---Sends the actual arrival and departure times of a single timetable stop.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
---@param arrivalAct Time? The actual arrival time, if the train has arrived.
---@param departureAct Time? The actual departure time, if the train has departed.
function Communication:setTimetableStopProgress(id, index, arrivalAct, departureAct)
	self:sendMessage(Protocol.Op.SET_TIMETABLE_STOP_PROGRESS, {self:getID("timetables", id), {index}, self:timeToBytes(arrivalAct), self:timeToBytes(departureAct)})
end

---Sends the index of the stop the train is currently at or heading to.
---@param id string The timetable name (train number).
---@param index integer The stop index, starting from 1.
function Communication:setTimetableCurrentStop(id, index)
	self:sendMessage(Protocol.Op.SET_TIMETABLE_CURRENT_STOP, {self:getID("timetables", id), {index}})
end

---Tells the client which timetable the given vehicle has. Only sent when it changes.
---If the server does not know the timetable's data (e.g. it comes from the scenario file), only its name is registered.
---@param vehicleID string The vehicle ID.
---@param timetableID string? The timetable name (train number), or `nil` if the vehicle has no timetable.
function Communication:setVehicleTimetable(vehicleID, timetableID)
	if self.vehicleTimetables[vehicleID] == (timetableID or false) then
		return
	end
	self.vehicleTimetables[vehicleID] = timetableID or false
	local timetable = self:getID("timetables", timetableID)
	self:sendMessage(Protocol.Op.SET_VEHICLE_TIMETABLE, {self:getID("vehicles", vehicleID), timetable})
end

---Marks the passing of a tick of the main loop, once per second.
function Communication:nextTick()
	self:sendMessage(Protocol.Op.NEXT_TICK)
end

function Communication:print(message)
	self:sendMessage(Protocol.Op.PRINT, {message})
end

---Shows the given message in the client, in the given color: in Polish if it is a `Message`, and writes it to the log in English, once,
---so that the callers do not write it themselves.
---@param message string|Message The message.
---@param color NotificationColor? The color, green by default.
---@param severity LogSeverity? The severity it is logged with: by default an error for a red one, and an information otherwise.
function Communication:notify(message, color, severity)
	-- The client is told in Polish, and the log is in English (see `Message`).
	self:sendMessage(Protocol.Op.NOTIFY, {{Protocol.encodeNotificationColor(color or NotificationColor.GREEN)}, Message.toText(message, "pl")})
	_Log.write("[COMMUNICATION] Notification: " .. tostring(message), severity or (color == NotificationColor.RED and Severity.ERROR or Severity.INFO))
end

---Warns the client about each station of the map which the train of the given timetable, received from it (e.g. by `ttd`), passes between
---two stops of its timetable, but which its timetable does not have (see `TimetableFile.findMissingStations()`). The timetable is taken
---as it is: a warning only.
---@param number string The number of the timetable.
---@param data table The timetable data.
function Communication:warnMissingStations(number, data)
	if type(data) ~= "table" or not _MapIndex then
		return
	end
	for i, problem in ipairs(TimetableFile.findMissingStations(number, data, _MapIndex)) do
		self:notify(problem, NotificationColor.ORANGE, Severity.WARNING)
	end
end

function Communication:highlightTile(schematicID, x, y, type)
	self:sendMessage(Protocol.Op.HIGHLIGHT_TILE, {self:getID("schematics", schematicID), {x, y, type}})
end

---Sends the seed of the random decisions of the session (see `_Random`).
---@param seed integer The seed.
function Communication:setRandomSeed(seed)
	self:sendMessage(Protocol.Op.SET_RANDOM_SEED, {tostring(seed)})
end

---Sends the simulation time, when it changes.
---@param time Time The time.
function Communication:setSimTime(time)
	self:sendMessage(Protocol.Op.SET_SIM_TIME, {self:timeToBytes(time)})
end

--------------------------------------------------------------------------------------------
-- The inputs and the outputs of the simulator, to replay a session (see `Protocol` and `API`).

---Returns the ID of the given vehicle, registering it first if needed, or `Protocol.NO_ID` for no vehicle, see `:getID()`.
---@param vehicle TDynamicObject*? The vehicle.
---@return integer[]
---@private
function Communication:getVehicleID(vehicle)
	return self:getID("vehicles", vehicle and tostring(vehicle))
end

---Returns the parts of the given values of a memory cell or of a command for a vehicle: the text and the two numbers, each one if present.
---@param values MemcellValues The values.
---@return ComMessagePart[]
---@private
function Communication.getValueParts(values)
	return {Protocol.encodeOptionalText(values.str), Protocol.encodeOptionalNumber(values.num1), Protocol.encodeOptionalNumber(values.num2)}
end

---Writes that an event has called the server, before it is handled.
---@param name string The event name.
---@param activator TDynamicObject*? The vehicle which has launched it, if any.
---@param fromScenery boolean Whether the event has been created by the code of the scenery, not of the server.
function Communication:recordSimEvent(name, activator, fromScenery)
	if not self.initialized then return end
	local eventID, vehicleID = self:getID("events", name), self:getVehicleID(activator)
	self:sendMessage(Protocol.Op.SIM_EVENT, {eventID, vehicleID, {Protocol.encodeFlag(fromScenery)}})
end

---Writes that the handling of the last event which has called the server (see `self:recordSimEvent()`) has ended.
function Communication:recordSimEventEnd()
	self:record(Protocol.Op.SIM_EVENT_END)
end

---Writes the project file the server has loaded.
---@param path string The path to the project file.
---@param contents string? Its contents, or `nil` if it could not be read.
function Communication:recordSimProjectFile(path, contents)
	self:record(Protocol.Op.SIM_PROJECT_FILE, {path, Protocol.encodeOptionalText(contents)})
end

---Writes that the server calls the callbacks of the given name which the code of the scenery has set, and so the code of the scenery runs
---until `self:recordSceneryCallbackEnd()`.
---@param name string The callback name.
function Communication:recordSceneryCallback(name)
	self:record(Protocol.Op.SCENERY_CALLBACK, {name})
end

---Writes that the callbacks of the code of the scenery (see `self:recordSceneryCallback()`) have ended.
function Communication:recordSceneryCallbackEnd()
	self:record(Protocol.Op.SCENERY_CALLBACK_END)
end

---Writes that the code of the scenery goes on after it has started the server, until the next event.
function Communication:recordSceneryScriptResumed()
	self:record(Protocol.Op.SCENERY_SCRIPT_RESUMED)
end

---Writes a command which is executed.
---@param command string The command.
function Communication:recordClientCommand(command)
	self:record(Protocol.Op.CLIENT_COMMAND, {command})
end

---Writes the timetable name the simulator has given for a vehicle, when it differs from the last one written.
---@param vehicle TDynamicObject* The vehicle.
---@param name string? The name, or `nil` for none.
function Communication:recordSimVehicleName(vehicle, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_NAME, {vehicleID, Protocol.encodeOptionalText(name)})
end

---Writes the name in the scenery the simulator has given for a vehicle, see `SessionRecorder:onVehicleSceneryName()`.
---@param vehicle TDynamicObject* The vehicle.
---@param name string The name.
function Communication:recordSimVehicleSceneryName(vehicle, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_SCENERY_NAME, {vehicleID, name})
end

---Writes the length and the kind of drive the simulator has given for a vehicle, see `SessionRecorder:onVehicleData()`.
---@param vehicle TDynamicObject* The vehicle.
---@param length number? The length.
---@param engineType string? The kind of drive.
function Communication:recordSimVehicleData(vehicle, length, engineType)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_DATA, {vehicleID, Protocol.encodeOptionalNumber(length), Protocol.encodeOptionalText(engineType)})
end

---Writes what the simulator has said to stand at an end of a vehicle, see `SessionRecorder:onVehicleCoupler()`.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param other TDynamicObject*? The vehicle touching that end.
---@param otherEnd integer? The end of that vehicle facing it.
---@param couplings integer? What the coupling joins.
function Communication:recordSimVehicleCoupler(vehicle, vehicleEnd, other, otherEnd, couplings)
	if not self.initialized then return end
	local vehicleID, otherID = self:getVehicleID(vehicle), self:getVehicleID(other)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_COUPLER, {vehicleID, {vehicleEnd}, otherID, {otherEnd or 0}, Protocol.encodeOptionalNumber(couplings)})
end

---Writes the cabs the simulator has given for a vehicle, see `SessionRecorder:onVehicleCabs()`: a byte of the cabs (bit 1 the front one,
---bit 2 the rear one) and a byte of the cab the driver sits in (`0` none, `1` the front one, `2` the rear one).
---@param vehicle TDynamicObject* The vehicle.
---@param front boolean Whether it has a cab at its front end.
---@param rear boolean Whether it has a cab at its rear end.
---@param occupied integer? The end of the cab its driver sits in.
function Communication:recordSimVehicleCabs(vehicle, front, rear, occupied)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_CABS, {vehicleID, {Protocol.encodeFlag(front) + 2 * Protocol.encodeFlag(rear), occupied and occupied + 1 or 0}})
end

---Writes whether a vehicle stands, see `SessionRecorder:onVehicleStanding()`: a byte, `1` if it stands.
---@param vehicle TDynamicObject* The vehicle.
---@param standing boolean Whether it stands.
function Communication:recordSimVehicleStanding(vehicle, standing)
	if not self.initialized then return end
	self:sendMessage(Protocol.Op.SIM_VEHICLE_STANDING, {self:getVehicleID(vehicle), {Protocol.encodeFlag(standing)}})
end

---Writes the isolated circuit the simulator has said to be past an end of a vehicle, see `SessionRecorder:onVehicleNextIsolated()`.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param name string? The name of the circuit, `nil` for none.
function Communication:recordSimVehicleNextIsolated(vehicle, vehicleEnd, name)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SIM_VEHICLE_NEXT_ISOLATED, {vehicleID, {vehicleEnd}, Protocol.encodeOptionalText(name)})
end

---Writes the length of an isolated circuit the simulator has given, see `SessionRecorder:onIsolatedLength()`.
---@param name string The name of the isolated circuit.
---@param length number? The length in meters, `nil` for none.
function Communication:recordSimIsolatedLength(name, length)
	self:record(Protocol.Op.SIM_ISOLATED_LENGTH, {name, Protocol.encodeOptionalNumber(length)})
end

---Writes the vehicles of the consist of the given train in their order, and its length, when they differ from the last ones written.
---@param timetableID string The timetable ID of the train.
---@param vehicles {vehicle: TDynamicObject*, reversed: boolean}[] The vehicles, from one end of the train to the other.
---@param length number? The length of the train in meters, if known.
function Communication:setTrainConsist(timetableID, vehicles, length)
	local entries = {}
	for i, entry in ipairs(vehicles) do
		table.insert(entries, {id = assert(self:getNumber("vehicles", tostring(entry.vehicle))), reversed = entry.reversed})
	end
	local text, lengthText = Protocol.encodeConsist(entries), Protocol.encodeOptionalNumber(length)
	if self.trainConsists[timetableID] == text .. "\0" .. lengthText then
		return
	end
	if #entries == 0 and not self.trainConsists[timetableID] then
		-- No consist has been told for the train, so there is none to forget.
		return
	end
	self.trainConsists[timetableID] = text .. "\0" .. lengthText
	local timetable = self:getID("timetables", timetableID)
	self:sendMessage(Protocol.Op.SET_TRAIN_CONSIST, {timetable, text, lengthText})
end

---Sends what the dispatcher of a schematic does with a train, or why the train waits there, see `Dispatcher:sendStatuses()`.
---@param timetableID string The timetable ID of the train.
---@param schematic string The shortcut of the schematic.
---@param entered boolean Whether the train has been on the schematic.
---@param status TrainStatus? The status, or `nil` if the train is no longer handled there.
function Communication:setTrainStatus(timetableID, schematic, entered, status)
	local timetable = self:getID("timetables", timetableID)
	self:sendMessage(Protocol.Op.SET_TRAIN_STATUS, {
		timetable, schematic, {Protocol.encodeFlag(entered), Protocol.encodeOptionalEnum(status and status.reason)},
		-- E.g. why the train cannot go on, in Polish (see `Message`).
		status and status.by and Message.toText(status.by, "pl") or "",
		self:timeToBytes(status and status.time), self:timeToBytes(status and Time({s = status.since})),
	})
end

---Tells the client the state of a shunting program, and what it waits for, see `ShuntingProgram:getStatus()`.
---@param id string The ID of the program.
---@param locomotive string The name of its locomotive in the scenery.
---@param status ShuntingStatus The state.
function Communication:setShuntingProgram(id, locomotive, status)
	self:sendMessage(Protocol.Op.SET_SHUNTING_PROGRAM, {
		id, locomotive, {
			status.state, math.min(status.index, 255), math.min(status.count, 255), Protocol.encodeOptionalEnum(status.reason),
			Protocol.encodeShuntingFlags(status.pending, status.removing),
		},
		-- The track or the train named, or the problem, in Polish.
		status.by or "",
		self:timeToBytes(status.time and Time({s = status.time})), self:timeToBytes(Time({s = status.since})),
	})
end

---Tells the client the tasks of a shunting program, as the server does them: the JSON of the program, see `TimetableFile.encodeShuntingProgram()`,
---or nothing once it has been removed.
---@param id string The ID of the program.
---@param json string? Its JSON, or `nil` once it has been removed.
function Communication:setShuntingTasks(id, json)
	self:sendMessage(Protocol.Op.SET_SHUNTING_TASKS, {id, json or ""})
end

---Writes the values the simulator has given for a memory cell, when they differ from the last ones written.
---@param name string The memory cell name.
---@param values MemcellValues The values.
function Communication:recordSimMemcellValue(name, values)
	local parts = Communication.getValueParts(values)
	table.insert(parts, 1, name)
	self:record(Protocol.Op.SIM_MEMCELL_VALUE, parts)
end

---Writes whether the simulator has an event of the given name, when it differs from the last answer written.
---@param name string The event name.
---@param exists boolean Whether it exists.
function Communication:recordSimEventExists(name, exists)
	self:record(Protocol.Op.SIM_EVENT_EXISTS, {name, {Protocol.encodeFlag(exists)}})
end

---Writes that the server has dispatched an event of the simulator.
---@param name string The event name.
---@param activator TDynamicObject*? The vehicle it has been dispatched as, if any.
---@param delay number? The delay.
function Communication:recordDispatchSimEvent(name, activator, delay)
	if not self.initialized then return end
	local eventID, vehicleID = self:getID("events", name), self:getVehicleID(activator)
	self:sendMessage(Protocol.Op.DISPATCH_SIM_EVENT, {eventID, vehicleID, Protocol.encodeOptionalNumber(delay)})
end

---Writes that the server has sent a command to a vehicle.
---@param vehicle TDynamicObject* The vehicle.
---@param values MemcellValues The command.
function Communication:recordSendVehicleCommand(vehicle, values)
	if not self.initialized then return end
	local parts = Communication.getValueParts(values)
	table.insert(parts, 1, self:getVehicleID(vehicle))
	self:sendMessage(Protocol.Op.SEND_VEHICLE_COMMAND, parts)
end

---Writes that the server has given a vehicle a timetable as text, see `API:vehicleSetTimetable()`.
---@param vehicle TDynamicObject* The vehicle.
---@param text string The timetable.
---@param speed number The first value of the command `Timetable`.
---@param shift number The second value of the command `Timetable`.
function Communication:recordSendVehicleTimetable(vehicle, text, speed, shift)
	if not self.initialized then return end
	local vehicleID = self:getVehicleID(vehicle)
	self:sendMessage(Protocol.Op.SEND_VEHICLE_TIMETABLE, {vehicleID, text, Protocol.encodeOptionalNumber(speed), Protocol.encodeOptionalNumber(shift)})
end

---Writes that the server has put values into a memory cell.
---@param name string The memory cell name.
---@param values MemcellValues The values.
function Communication:recordUpdateSimMemcell(name, values)
	local parts = Communication.getValueParts(values)
	table.insert(parts, 1, name)
	self:record(Protocol.Op.UPDATE_SIM_MEMCELL, parts)
end

---Writes that the server has put a texture on a model of the scenery.
---@param model string The name of the model.
---@param index integer The number of the replaceable skin, 1 to 4.
---@param texture string The texture.
function Communication:recordSetSimModelTexture(model, index, texture)
	self:record(Protocol.Op.SET_SIM_MODEL_TEXTURE, {model, {index}, texture})
end

---Writes that the server has written a file for the simulator to read.
---@param path string The path to the file.
---@param contents string The contents of the file.
function Communication:recordWriteSimFile(path, contents)
	self:record(Protocol.Op.WRITE_SIM_FILE, {path, contents})
end

---Writes that the server has spawned a trainset.
---@param trainset string The trainset entry.
function Communication:recordSpawnTrainset(trainset)
	self:record(Protocol.Op.SPAWN_TRAINSET, {trainset})
end

return Communication
