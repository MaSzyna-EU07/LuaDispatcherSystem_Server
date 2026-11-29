-- Semaphore messages to the client: the speed encoding of protocol 5.3, and speed changes which do not change the image.
local T = dofile("tests/helper.lua")
require("lua.main_enums")
require("lua.main_utils")
local Speed = require("lua.core.Enums.Speed")

local events, sent = {}, {}
_API = setmetatable({
	eventExists = function() return true end,
	eventDispatch = function(_, name) table.insert(events, name) end,
}, {__index = function() return function() end end})
_Com = setmetatable({setSemaphore = function(id, speed, nextSpeed, image) table.insert(sent, {id = id, speed = speed, nextSpeed = nextSpeed, image = image}) end}, {__index = function() return function() end end})
_Obj = {getSemaphore = function() return nil end}
local com = require("lua.main_communication")
local Semaphore = require("lua.Semaphore")

T.test("both speeds are encoded the same way", function()
	assert(com.speedToByte(0) == 0x00 and com.speedToByte(Speed.MS2) == 0x06 and com.speedToByte(40) == 40 and com.speedToByte(250) == 250)
	assert(com.speedToByte(math.huge) == 0xFE, "Vmax")
	assert(com.speedToByte(Speed.DIM) == 0xFD, "dimmed")
	assert(com.speedToByte(nil) == 0xFF, "none")
	assert(not pcall(com.speedToByte, 300), "out of range")
end)

T.test("a speed change without an image change reaches the client, but not the simulator", function()
	-- A dimmed shape signal shows the same image as a stop signal.
	local semaphore = Semaphore("A", {shape = true})
	semaphore:dim()
	events, sent = {}, {}
	semaphore:stop()
	assert(semaphore.image == "sr1")
	assert(#events == 0, "nothing must be sent to the simulator: " .. table.concat(events, ","))
	assert(#sent == 1 and sent[1].speed == Speed.STOP, "the client must get the new speed")
	-- Nothing changes: nothing is sent.
	sent = {}
	semaphore:setSpeed(Speed.STOP)
	assert(#sent == 0)
end)

T.test("an image change is sent to both", function()
	local semaphore = Semaphore("B", {})
	events, sent = {}, {}
	semaphore:setSpeed(math.huge, math.huge)
	assert(#events > 0 and #sent == 1 and sent[1].speed == math.huge and sent[1].nextSpeed == math.huge)
end)

T.finish()
