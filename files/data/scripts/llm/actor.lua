-- On every NPC and creature: reports fights and deaths to the player script, so NPCs nearby can know what happened
-- around them (scripts/llm/happenings.lua). Nothing runs between events: the engine calls the hit handler when this
-- actor is hit and sends Died when it dies, and only active actors (around the player) have running scripts.

local core = require('openmw.core')
local I = require('openmw.interfaces')
local nearby = require('openmw.nearby')
local self = require('openmw.self')
local types = require('openmw.types')

-- A fight is one event: the same attacker hitting again within this many seconds is not reported again
local REPEAT_SECONDS = 60
-- A death right after a hit is a kill by that attacker
local KILL_SECONDS = 30

local lastAttacker, lastHitAt
local reportedAt = {} -- attacker id -> simulation time of the last report

local function describe(actor)
    if actor.type == types.Player then
        return { player = true }
    end
    local ok, record = pcall(actor.type.record, actor)
    return {
        name = ok and record and record.name or actor.recordId,
        creature = actor.type == types.Creature,
        id = actor.id,
    }
end

local function report(kind, attacker)
    local player = nearby.players[1]
    if not player then
        return
    end
    local cell = self.cell
    player:sendEvent('LLMHappened', {
        kind = kind,
        actor = attacker and describe(attacker) or nil,
        target = describe(self.object),
        time = core.getGameTime(),
        cell = cell and cell.id or nil,
        exterior = cell and cell.isExterior or false,
        x = self.position.x,
        y = self.position.y,
    })
end

local function onHit(attack)
    local attacker = attack.attacker
    if not attacker or not attack.successful or attacker.id == self.object.id then
        return
    end
    local now = core.getSimulationTime()
    lastAttacker, lastHitAt = attacker, now
    local last = reportedAt[attacker.id]
    reportedAt[attacker.id] = now
    if not last or now - last > REPEAT_SECONDS then
        report('attacked', attacker)
    end
end

-- Registered once the actor is active, when every interface on it exists whatever the script order
local registered = false

return {
    engineHandlers = {
        onActive = function()
            if not registered and I.Combat then
                I.Combat.addOnHitHandler(onHit)
                registered = true
            end
        end,
    },
    eventHandlers = {
        Died = function()
            local killer = lastAttacker and lastHitAt and core.getSimulationTime() - lastHitAt <= KILL_SECONDS
                and lastAttacker or nil
            report(killer and 'killed' or 'died', killer)
        end,
    },
}
