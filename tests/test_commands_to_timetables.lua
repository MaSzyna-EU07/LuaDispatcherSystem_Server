-- The block of commands pasted at the start of a session turned into the skeleton of the file of the timetables (`tools/commands_to_timetables.lua`).
local T = dofile("tests/helper.lua")
local converter = dofile("tools/commands_to_timetables.lua")

local BLOCK = [[
# The shunting locomotive, and the train R1 on its track.
trainset none t_shunt 0 0
node -1 0 sm42 dynamic x y 0 headdriver 3 0 enddynamic
endtrainset
st trainset rozklad t_r1 0 0 node -1 0 en57 dynamic x y 0 headdriver 3 0 enddynamic endtrainset
ttd A_It1 R1 09:40 {"category":"R","stations":[{"name":"A"},{"name":"B","travelTime":10}]}
ttd A_It2 R3 9:50 {"stations":[{"name":"A"},{"name":"B","travelTime":10}]}
spe Nmo E_N T5 10:00 {"stations":[{"name":"C"},{"name":"B","travelTime":30}]}
st trainset rozklad x 0 0 node -1 0 st44 dynamic x y 0 headdriver 3 0 enddynamic endtrainset
bc Rem-Sul 1
]]

T.test("each timetable gets a circulation of it alone, with the trainset given before it or right after its entry, and the others stand apart", function()
	local data = converter.convert(converter.readCommands(BLOCK))
	assert(data.version == 1 and data.timetables.R1.start == "09:40" and data.timetables.R1.category == "R" and data.timetables.T5.start == "10:00")
	local c = data.circulations
	assert(#c == 3 and c[1].id == "R1" and c[1].start.track == "A_It1" and c[1].start.trainset:find("en57", 1, true) and c[1].timetables[1] == "R1")
	assert(c[2].start.track == "A_It2" and c[2].start.trainset == nil, "its train stands there already")
	assert(c[3].start.sceneryEnd == "Nmo E_N" and c[3].start.trainset:find("st44", 1, true))
	assert(#data.trainsets == 1 and data.trainsets[1]:find("^trainset none t_shunt") and data.trainsets[1]:find("endtrainset$"), tostring(data.trainsets[1]))
end)

T.finish()
