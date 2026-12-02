-- Loads a project as the simulator does and prints the indexes of all its schematics, the blockades, the next semaphores,
-- the order in which the objects have been added and the log, to compare them before and after a change (see "Tools" in README.md).
-- Usage, from the root of the repository: luajit tools/snapshot_index.lua <project.json> [--full] > before.txt
-- Without `--full`, the diagnostic lines of the pathfinder (`At ...:` and `... reduces speed from ...`) are left out of the log.
local world = require("tools.lib.world")

local path = arg[1]
local full = arg[2] == "--full"
if not path then
	io.stderr:write("Usage: luajit tools/snapshot_index.lua <project.json> [--full]\n")
	os.exit(1)
end

local order = {}
for i, method in ipairs({"addTrack", "addSwitch", "addSemaphore", "addStation", "addBlockade", "addSchematic"}) do
	local original = _Obj[method] --[[@as function]]
	_Obj[method] = function(self, id, ...)
		table.insert(order, method .. " " .. tostring(id))
		return original(self, id, ...)
	end
end
world.loadProject(path, true)

local out = {}
local function w(...) table.insert(out, table.concat({...}, " ")) end
local function loc(tile) return tile and tile:getLocation() or "-" end
local function ids(list, f) local r = {} for i, v in ipairs(list or {}) do r[i] = f and f(v) or tostring(v) end return table.concat(r, ",") end
local function keys(t) return table.concat(_Utils.tableGetSortedKeys(t or {}), ",") end
local function id(o) return o.id end

for i, name in ipairs(_Utils.tableGetSortedKeys(_Obj.schematics)) do
	local index = _Obj:assertGetSchematic(name).index
	w("SCHEMATIC", name, tostring(index.hasControllableSemaphores))
	for j, trackID in ipairs(_Utils.tableGetSortedKeys(index.tracks)) do
		local d = index.tracks[trackID]
		w(" track", trackID, ids(d.tiles, loc), "train=" .. loc(d.trainTarget), "shunt=" .. loc(d.shuntTarget), "station=" .. tostring(d.stationID), "sem=" .. ids(d.semaphores, id))
	end
	for j, kind in ipairs({"switches", "semaphores", "exits"}) do
		for k, objID in ipairs(_Utils.tableGetSortedKeys(index[kind])) do
			w(" " .. kind, objID, loc(index[kind][objID]))
		end
	end
	for j, stationID in ipairs(_Utils.tableGetSortedKeys(index.stations)) do
		local d = index.stations[stationID]
		local tracks = {}
		for k, t in ipairs(_Utils.tableGetSortedKeys(d.tracks)) do
			table.insert(tracks, t .. "@" .. loc(d.tracks[t]) .. "/" .. tostring(d.platforms[t]))
		end
		w(" station", stationID, table.concat(tracks, ","))
	end
	for j, neighbor in ipairs(_Utils.tableGetSortedKeys(index.neighborSchematics)) do
		w(" neighbor", neighbor, table.concat(index.neighborSchematics[neighbor].exits, ","))
	end
	for j, exitID in ipairs(_Utils.tableGetSortedKeys(index.exitsToEntranceSemaphores)) do
		w(" entrance", exitID, index.exitsToEntranceSemaphores[exitID], tostring(index.semaphoresBeforeEntrance[exitID]))
	end
	for j, a in ipairs(_Utils.tableGetSortedKeys(index.routingInfo)) do
		for k, b in ipairs(_Utils.tableGetSortedKeys(index.routingInfo[a])) do
			local r = index.routingInfo[a][b]
			w(" route", a, b, tostring(r.traversable), tostring(r.semaphores), keys(r.tracks))
		end
	end
	for j, a in ipairs(_Utils.tableGetSortedKeys(index.boundaries)) do
		for k, b in ipairs(_Utils.tableGetSortedKeys(index.boundaries[a])) do
			local bd = index.boundaries[a][b]
			w(" boundary", a, b, loc(bd.tile), tostring(bd.dir))
		end
	end
	for j, blockadeID in ipairs(_Utils.tableGetSortedKeys(index.blockades)) do
		local d = index.blockades[blockadeID]
		w(" blockade", blockadeID, ids(d.tracks, id), ids(d.semaphores, id), ids(d.semaphoresN, id))
	end
end
for i, blockadeID in ipairs(_Obj:getBlockadeList()) do
	local b = _Obj:assertGetBlockade(blockadeID)
	local blocks = {}
	for j, block in ipairs(b.blocks) do
		table.insert(blocks, (block.track and block.track.id or "-") .. "/" .. (block.semaphore and block.semaphore.id or "-") .. "/" .. (block.semaphoreN and block.semaphoreN.id or "-"))
	end
	w("BLOCKADE", blockadeID, tostring(b.bidirectional), table.concat(blocks, ","))
end
for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(_Obj.semaphores)) do
	local s = _Obj.semaphores[semaphoreID]
	w("SEMAPHORE", semaphoreID, tostring(s.nextDefault), tostring(s.nextFromData))
end
w("ORDER")
for i, line in ipairs(order) do w(line) end
w("LOG")
for i, line in ipairs(world.log) do
	if full or (not line.text:find("^At .*: ") and not line.text:find("reduces speed from")) then
		w(tostring(line.severity) .. " " .. line.text)
	end
end
print(table.concat(out, "\n"))
