-- Plans a run-around for every track of every schematic of a project and every direction a train can arrive on it from,
-- and prints the moves or the reason why it cannot be done, to compare them before and after a change (see "Tools" in README.md).
-- Usage, from the root of the repository: luajit tools/snapshot_runarounds.lua <project.json> > before.txt
local world = require("tools.lib.world")
local RunAround = require("lua.RunAround")

local path = arg[1]
if not path then
	io.stderr:write("Usage: luajit tools/snapshot_runarounds.lua <project.json>\n")
	os.exit(1)
end
world.loadProject(path)

local count, planned = 0, 0
for i, name in ipairs(_Utils.tableGetSortedKeys(_Obj.schematics)) do
	local schematic = _Obj:assertGetSchematic(name)
	local index = schematic.index
	for j, trackID in ipairs(_Utils.tableGetSortedKeys(index.tracks)) do
		for k, from in ipairs(_Utils.tableGetSortedKeys(index.boundaries[trackID] or {})) do
			world.place("T1", trackID, from)
			local runAround = RunAround(schematic, trackID, "T1")
			local ok, reason = runAround:plan()
			count = count + 1
			local text
			if ok then
				planned = planned + 1
				local moves = {}
				for l, move in ipairs(runAround.moves) do
					table.insert(moves, move.start .. ">" .. move.target)
				end
				text = table.concat(moves, " ") .. " farEnd=" .. tostring(runAround.farEnd)
			else
				text = "no: " .. tostring(reason)
			end
			print(name, trackID, "from " .. from, text)
		end
	end
end
print("total", count, "planned", planned)
