local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local Speed = require("lua.core.Enums.Speed")
local BlockadeDirection = require("lua.core.Enums.BlockadeDirection")

-- Represents a blockade (C, Eap or Eac (SBL)) between two stations.
---@class Blockade : Class
---@overload fun(id: string, data: BlockadeData): Blockade
local Blockade = Class:derive("Blockade")

---@alias BlockadeBlockData {track: Track, semaphore: Semaphore?, semaphoreN: Semaphore?}
---@alias BlockadeData {type: "sbl", bidirectional: boolean, blocks: BlockadeBlockData[]}

---Creates a new Blockade.
---@param id string The blockade ID.
---@param data BlockadeData The blockade data.
function Blockade:new(id, data)
	_Com.initBlockade(id)

	_Log.write("Creating blockade: " .. id, Severity.INFO)
    self.id = id
    self.blockadeType = data.type -- Not `type`, as that would overwrite the class type field.
    self.bidirectional = data.bidirectional
    self.direction = BlockadeDirection.FORWARD
    ---Whether the track of this blockade is closed, so that no train is let onto it, see `:setClosed()`.
    self.closed = false
    ---@type table<integer, true>
    self.occupiedBlocks = {}
    ---@type BlockadeBlockData[]
    self.blocks = data.blocks
    for i, block in ipairs(data.blocks) do
        -- Initialize each block by setting up callbacks.
        block.track:monitor("busy", self.occupyBlock, self, i)
        block.track:monitor("free", self.freeBlock, self, i)
    end
	_Log.write("Created blockade: " .. id, Severity.SUCCESS)
    _Log.write("Blocks:", Severity.INFO)
    for i, block in ipairs(self.blocks) do
        _Log.write(string.format("- %s: track %s, sem %s, semN %s", i, block.track, block.semaphore, block.semaphoreN), Severity.INFO)
    end
end

---Detaches this blockade from its tracks, so that it no longer controls the semaphores.
---Must be called before this blockade is replaced by a new one (e.g. when reloading the schematic).
function Blockade:destroy()
    for i, block in ipairs(self.blocks) do
        block.track:unmonitor("busy", self)
        block.track:unmonitor("free", self)
    end
    _Log.write("Destroyed blockade: " .. self.id, Severity.INFO)
end

---Initializes the blockade state, see `:updateBlocks()`.
function Blockade:init()
	_Log.write("Initializing blockade: " .. self.id, Severity.INFO)
    self:updateBlocks()
	_Log.write("Initialized blockade: " .. self.id, Severity.SUCCESS)
end

---Marks each block of this blockade as occupied or free, as its track is, so that its semaphores show the signals of the direction.
---The blocks are gone through from the first one for the forward direction, and from the last one otherwise: when dimming
---the semaphores back to front, the semaphore behind schedules itself to show S5 just before it is dimmed itself, and in the events
---of MaSzyna, S5 - unlike the dimming (`_uszk`) - has a small delay, so the semaphore would show S5 after all.
---@private
function Blockade:updateBlocks()
    local count = #self.blocks
    for i = 1, count do
        local n = self.direction == BlockadeDirection.FORWARD and i or count + 1 - i
        if self.blocks[n].track.occupied then
            self:occupyBlock(n)
        else
            self:freeBlock(n)
        end
    end
end

---Sends an information about this blockade to the log.
---@param text string The message.
---@param severity LogSeverity? Severity.
function Blockade:say(text, severity)
	_Log.write("Blockade(" .. tostring(self.id) .. "): " .. text, severity)
end

---Marks the n-th block in this blockade as occupied.
---@param n integer The block index to be occupied.
function Blockade:occupyBlock(n)
    self:say("Block " .. n .. " : occupied", Severity.INFO)
    self.occupiedBlocks[n] = true
    self:setBlockSignals(n, Speed.STOP)
end

---Marks the n-th block in this blockade as freed.
---@param n integer The block index to be freed.
function Blockade:freeBlock(n)
    self:say("Block " .. n .. " : freed", Severity.INFO)
    self.occupiedBlocks[n] = nil
    self:setBlockSignals(n, math.huge)
end

---Sets the semaphores of the n-th block in this blockade to the given speed, in the directions the blockade lets the trains go.
---In the other directions, they are dimmed, except the semaphores at the ends of the blockade.
---@private
---@param n integer The block index.
---@param speed number The speed: `Speed.STOP` for an occupied block, `math.huge` for a free one.
function Blockade:setBlockSignals(n, speed)
    if self.direction == BlockadeDirection.FORWARD then
        self:setSemaphoreForBlock(n, speed, n == 1 and speed or Speed.DIM)
    elseif self.direction == BlockadeDirection.BACKWARD then
        self:setSemaphoreForBlock(n, n == #self.blocks and speed or Speed.DIM, speed)
    elseif self.direction == BlockadeDirection.OFF then
        self:setSemaphoreForBlock(n, n == #self.blocks and speed or Speed.DIM, n == 1 and speed or Speed.DIM)
    end
end

---Sets the speed for the semaphore for the `n`-th block of this blockade.
---@private
---@param n integer The block index.
---@param speed Speed? The speed for the semaphore.
---@param speedN Speed? The speed for the semaphore in the opposite direction.
function Blockade:setSemaphoreForBlock(n, speed, speedN)
    if n < 1 or n > #self.blocks then
        self:say(string.format("Attempt to get block %s out of %s", n, #self.blocks), Severity.ERROR)
        return
    end
    if speed and self.blocks[n].semaphore then
        self.blocks[n].semaphore:setSpeed(speed)
    end
    if speedN and self.blocks[n].semaphoreN then
        self.blocks[n].semaphoreN:setSpeed(speedN)
    end
end

---Returns whether all blocks are free in this blockade.
---@return boolean
function Blockade:isFree()
    return _Utils.tableIsEmpty(self.occupiedBlocks)
end

---Sets the direction on this blockade.
---@param direction BlockadeDirection The new blockade direction.
function Blockade:setDirection(direction)
    -- Can only switch direction if the blockade has this possibility and is free.
    if not self.bidirectional or not self:isFree() or self.direction == direction then
        return
    end
    self:say("Switching direction to " .. (direction == BlockadeDirection.BACKWARD and "N" or (direction == BlockadeDirection.FORWARD and "P" or "-")), Severity.INFO)
    self.direction = direction
    self:refreshSim()
    self:updateBlocks()
end

---Returns the track of the block section at the end of this blockade where a train going the given way enters it: the first one
---for the forward direction, the last one otherwise.
---@param direction BlockadeDirection The way the train goes, `FORWARD` or `BACKWARD`.
---@return Track
function Blockade:getEntryTrack(direction)
    return direction == BlockadeDirection.FORWARD and self.blocks[1].track or self.blocks[#self.blocks].track
end

---Returns whether a train going the given way may be let onto this blockade now, and why not if it may not.
---It may if the blockade is set in its direction, as a train in front goes the same way (the block signals keep them apart).
---Otherwise the direction is changed for it, if the blockade can go both ways, it is free, and no route has been set onto it
---from its other end (see `:getEntryTrack()`): a train from there has not entered it yet, but it is on its way.
---@param direction BlockadeDirection The way the train goes, `FORWARD` or `BACKWARD`.
---@return boolean, string?
function Blockade:letIn(direction)
    if self.closed then
        return false, string.format("the track of blockade %s is closed", self.id)
    end
    if self.direction == direction then
        return true
    end
    if not self.bidirectional then
        return false, string.format("blockade %s leads only the other way", self.id)
    end
    if not self:isFree() then
        return false, string.format("a train goes the other way on blockade %s", self.id)
    end
    local otherWay = direction == BlockadeDirection.FORWARD and BlockadeDirection.BACKWARD or BlockadeDirection.FORWARD
    if self:getEntryTrack(otherWay).reserved then
        return false, string.format("a train from the other end has a route onto blockade %s", self.id)
    end
    self:setDirection(direction)
    return true
end

---Returns why the track of this blockade cannot be closed now, or `nil` if it can: only an empty track is closed, with no train on it
---and no route set onto it from either end (see `:getEntryTrack()`).
---@return string?
function Blockade:getClosingProblem()
    if not self:isFree() then
        return "a train is on it"
    end
    for i, direction in ipairs({BlockadeDirection.FORWARD, BlockadeDirection.BACKWARD}) do
        local track = self:getEntryTrack(direction)
        if track.reserved then
            return string.format("a route has been set onto it, to %s", track.id)
        end
    end
    return nil
end

---Closes or opens the track of this blockade, and tells the client. No train is let onto a closed track (see `:letIn()`), and the ways
---of the trains do not lead onto it (see `MapPathfinder`). Whether it may be closed is checked by `:getClosingProblem()`.
---@param closed boolean Whether the track is to be closed.
function Blockade:setClosed(closed)
    if self.closed == closed then
        return
    end
    self:say(closed and "Closed" or "Opened", Severity.INFO)
    self.closed = closed
    _Com.setBlockadeClosed(self.id, closed)
end

---Sends the current blockade state to the log.
function Blockade:refreshSim()
	_Com.setBlockade(self.id, self.direction)
end

return Blockade