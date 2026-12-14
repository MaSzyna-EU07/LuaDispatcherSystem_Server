-- A simulator which puts textures on the models of the scenery (`model_settexture_n`), as a texture event does: the server asks it through
-- `_API`, the log file holds it (`SET_SIM_MODEL_TEXTURE`), and the replay of the session reads it.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
local session = require("tools.lib.session")
local dsl = require("tools.lib.dsl")
local Op = require("lua.core.Protocol").Op

local project = {version = 6, stations = {
	ST = {name = "Station", shortcut = "ST", w = 1, h = 1, tiles = {["1,1"] = {id = "track-", trackID = "T1"}}},
}}
local projectPath = os.tmpname() .. ".json"
local file = assert(io.open(projectPath, "wb"))
file:write(json.encode(project))
file:close()

local live = session.startLive(projectPath, "test", 1)
local before = _API:canSetModelTexture()
live.sim.setModelTextures()
local put = {}
local setTexture = live.sim.module.model_settexture_n
live.sim.module.model_settexture_n = function(model, index, texture)
	table.insert(put, {model = model, index = index, texture = texture})
	return setTexture(model, index, texture)
end
live.tick()
_API:modelSetTexture("tablica_st", 2, "scripts/led?text=EIE1026")
live.tick()
local data = live.getLog()

T.test("only a simulator with model_settexture_n can put the textures", function()
	assert(before == false and _API:canSetModelTexture())
end)

T.test("the texture is put on the model, and written so in the log file", function()
	assert(#put == 1 and put[1].model == "tablica_st" and put[1].index == 2 and put[1].texture == "scripts/led?text=EIE1026")
	local written = {}
	for i, message in ipairs(dsl.parse(data)) do
		if message.op == Op.SET_SIM_MODEL_TEXTURE then
			table.insert(written, message)
		end
	end
	assert(#written == 1 and written[1][1] == "tablica_st" and written[1][2] == 2 and written[1][3] == "scripts/led?text=EIE1026",
		written[1] and table.concat({tostring(written[1][1]), tostring(written[1][2]), tostring(written[1][3])}, " "))
end)

T.test("the replay of the session reads the log file with the texture", function()
	local dslPath = os.tmpname() .. "-test@texture.dsl"
	local out = assert(io.open(dslPath, "wb"))
	out:write(data)
	out:close()
	local pipe = assert(io.popen(string.format('luajit tools/replays/session.lua "%s" 2>&1', dslPath)))
	local text = pipe:read("*a")
	pipe:close()
	assert(text:find("differing: 0", 1, true), text)
end)
