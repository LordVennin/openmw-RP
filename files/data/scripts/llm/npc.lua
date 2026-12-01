-- Attached to an NPC (CUSTOM script) the first time an AI conversation needs something only a script on the NPC can
-- do:
--   * changing their AI ratings: Fight and Flee, which is what vanilla Taunt and Intimidate do; the engine's own AI
--     then decides whether the NPC attacks;
--   * carrying out an order (scripts/llm/actions/orders.lua): attacking someone, or walking to something, stealing
--     it and bringing it back to the player.
-- No engine event fires when an AI package ends, so an order is followed by polling. While on an order the NPC keeps
-- a Follow package on the player under the Combat or Travel one: the engine then counts them as siding with the
-- player, so they never report the player's crime themselves, and once the Travel package ends they walk back.

local core = require('openmw.core')
local I = require('openmw.interfaces')
local nearby = require('openmw.nearby')
local self = require('openmw.self')
local types = require('openmw.types')
local util = require('openmw.util')

local orders = require('scripts.llm.orders')
local pickpocket = require('scripts.llm.pickpocket')

local POLL_SECONDS = 0.25
local WITNESS_SECONDS = 1
local REACH = 160 -- close enough to take something
local TRAVEL_DONE_REACH = 300 -- the Travel package ends a little short of its point
local RETRAVEL_DISTANCE = 150 -- a pickpocket's victim walked this far: follow them
local HANDOVER_REACH = 250
local STEAL_TIMEOUT = 45
local ATTACK_TIMEOUT = 90
local RETURN_TIMEOUT = 120
local EYE = util.vector3(0, 0, 110)

-- The order being carried out, or nil:
-- { kind, player, target, creature, loot, exclude, tempFollow, stage, elapsed, sinceWitness, thirdSeen, travelPos,
--   travelTries, carried }
local order = nil
local pollTimer = 0

local function modify(stat, delta)
    if delta and delta ~= 0 then
        stat.base = math.max(0, math.min(100, stat.base + delta))
    end
end

local function modifiedOf(value)
    return value and value.modified or 0
end

-- What vanilla's pickpocket and sneak checks read
local function sneakStats(actor)
    local fatigue = types.Actor.stats.dynamic.fatigue(actor)
    return {
        agility = modifiedOf(types.Actor.stats.attributes.agility(actor)),
        luck = modifiedOf(types.Actor.stats.attributes.luck(actor)),
        sneak = types.NPC.objectIsInstance(actor) and modifiedOf(types.NPC.stats.skills.sneak(actor)) or 0,
        fatigueCurrent = fatigue.current,
        fatigueMax = fatigue.base + fatigue.modifier,
    }
end

local function gmst(name, fallback)
    local ok, value = pcall(core.getGMST, name)
    return ok and value or fallback
end

local function roll()
    return math.random(0, 99)
end

-- Whether `witness` sees this NPC now: a living NPC in alarm range, not the player or one of their companions, with
-- a clear line of sight, who notices (scripts/llm/pickpocket.lua noticed)
local function sees(witness, exclude)
    if not witness:isValid() or witness.id == self.id or exclude[witness.id]
        or not types.NPC.objectIsInstance(witness) or types.Actor.isDead(witness) then
        return false
    end
    local toSelf = self.position - witness.position
    if toSelf:length() > gmst('fAlarmRadius', 2000) then
        return false
    end
    local ray = nearby.castRay(witness.position + EYE, self.position + EYE, {
        collisionType = nearby.COLLISION_TYPE.World + nearby.COLLISION_TYPE.HeightMap + nearby.COLLISION_TYPE.Door,
        ignore = witness,
    })
    if ray.hit then
        return false
    end
    local forward = witness.rotation:apply(util.vector3(0, 1, 0))
    return pickpocket.noticed(sneakStats(self).sneak, forward:dot(toSelf) < 0, roll())
end

-- The first witness, other than those in `exclude` and the player; `prefer` is checked first (the owner)
local function findWitness(exclude, prefer)
    if prefer and sees(prefer, exclude) then
        return prefer
    end
    for _, actor in ipairs(nearby.actors) do
        if actor ~= prefer and not types.Player.objectIsInstance(actor) and sees(actor, exclude) then
            return actor
        end
    end
    return nil
end

local function exclusions(extra)
    local exclude = {}
    for id in pairs(order.exclude or {}) do
        exclude[id] = true
    end
    exclude[self.id] = true
    if extra then
        exclude[extra.id] = true
    end
    return exclude
end

local function travelTo(position)
    order.travelPos = position
    I.AI.removePackages('Travel')
    I.AI.startPackage({ type = 'Travel', destPosition = position, cancelOther = false })
end

local function finish()
    if order and order.tempFollow then
        I.AI.removePackages('Follow')
    end
    I.AI.removePackages('Travel')
    order = nil
end

local function fail(reason)
    core.sendGlobalEvent('LLMOrderFailed', {
        npc = self.object, player = order.player, kind = order.kind, reason = reason,
        targetName = order.targetName,
        lootName = order.loot and (order.loot.pick and order.loot.name or ('the ' .. order.loot.name)),
    })
    if order.kind == 'attack' then
        I.AI.removePackages('Combat')
    end
    finish()
end

local function start(data)
    order = {
        kind = data.kind,
        player = data.player,
        target = data.target,
        targetName = data.targetName,
        creature = data.creature,
        loot = data.loot,
        exclude = data.exclude or {},
        tempFollow = data.tempFollow,
        stage = data.kind == 'attack' and 'fighting' or 'going',
        elapsed = 0,
        sinceWitness = 0,
        travelTries = 0,
    }
    if order.tempFollow then
        I.AI.startPackage({ type = 'Follow', target = order.player, cancelOther = false })
    end
    if order.kind == 'attack' then
        I.AI.startPackage({ type = 'Combat', target = order.target, cancelOther = false })
    else
        local object = order.loot.object
        if not object or not object:isValid() then
            fail('it is gone')
            return
        end
        travelTo(object.position)
    end
end

local function inCombatWith(target)
    for _, t in ipairs(I.AI.getTargets('Combat')) do
        if t == target then
            return true
        end
    end
    return false
end

local function attackDone(outcome)
    I.AI.removePackages('Combat')
    core.sendGlobalEvent('LLMOrderAttackDone', {
        npc = self.object, player = order.player, victim = order.target, targetName = order.targetName,
        creature = order.creature, outcome = outcome, thirdSeen = order.thirdSeen == true,
    })
    finish()
end

local function stepAttack(dt)
    local victim = order.target
    if not victim or not victim:isValid() then
        attackDone('stopped')
        return
    end
    -- Third parties who see the fight; the victim always knows who attacked them
    order.sinceWitness = order.sinceWitness + dt
    if not order.thirdSeen and order.sinceWitness >= WITNESS_SECONDS then
        order.sinceWitness = 0
        order.thirdSeen = findWitness(exclusions(victim)) ~= nil
    end
    if types.Actor.isDead(victim) then
        attackDone('killed')
    elseif not inCombatWith(victim) then
        attackDone('stopped')
    elseif order.elapsed > ATTACK_TIMEOUT then
        attackDone('gaveUp')
    end
end

local function pickpocketGmst()
    return {
        iPickMinChance = gmst('iPickMinChance', 5),
        iPickMaxChance = gmst('iPickMaxChance', 75),
        fPickPocketMod = gmst('fPickPocketMod', 0.3),
        fFatigueBase = gmst('fFatigueBase', 1.25),
        fFatigueMult = gmst('fFatigueMult', 0.5),
    }
end

local function valueOf(item)
    local ok, record = pcall(item.type.record, item)
    return ok and record and record.value or 0
end

-- "Something from their pockets": of what the victim carries but doesn't wear (of the asked kind, if any), the thing
-- the thief is likeliest to get away with (scripts/llm/pickpocket.lua easiest). Fills in loot.recordId and name;
-- false if there is nothing to take.
local function choosePocketItem(loot)
    local victim = loot.object
    local worn = {}
    local okEquip, equipment = pcall(types.Actor.getEquipment, victim)
    for _, item in pairs(okEquip and equipment or {}) do
        worn[item.id] = true
    end
    local items = {}
    for _, item in ipairs(types.Actor.inventory(victim):getAll()) do
        if not worn[item.id] and (not loot.kind or orders.itemKind(item) == loot.kind) then
            items[#items + 1] = { item = item, value = valueOf(item) }
        end
    end
    local chosen = pickpocket.easiest(sneakStats(self), sneakStats(victim), items, pickpocketGmst())
    if not chosen then
        return false
    end
    loot.recordId = chosen.item.recordId:lower()
    loot.name = orders.nameOf(chosen.item)
    return true
end

local function act()
    I.AI.removePackages('Travel')
    local loot = order.loot
    local owner = loot.owner and loot.owner:isValid() and loot.owner or nil
    local caught = false
    local witness
    if loot.pick and not choosePocketItem(loot) then
        fail(loot.kind and ('they had no ' .. loot.kind .. ' to take') or 'there was nothing to take')
        return
    end
    if loot.source == 'pocket' then
        -- The victim's own check is vanilla's pickpocket roll; others need to see it
        local item = types.Actor.inventory(loot.object):find(loot.recordId)
        local value = item and valueOf(item) or 0
        caught = pickpocket.detected(sneakStats(self), sneakStats(loot.object), value, roll(), pickpocketGmst())
        witness = caught and loot.object or findWitness(exclusions(loot.object))
    else
        witness = findWitness(exclusions(), owner)
    end
    order.stage = 'taking'
    core.sendGlobalEvent('LLMOrderSteal', {
        npc = self.object, player = order.player, loot = loot, caught = caught, witness = witness,
    })
end

local function stepSteal()
    local object = order.loot.object
    if not object or not object:isValid() or (order.loot.source == 'pocket' and types.Actor.isDead(object)) then
        fail('it is gone')
        return
    end
    local distance = (object.position - self.position):length()
    if distance <= REACH then
        act()
        return
    end
    if order.elapsed > STEAL_TIMEOUT then
        fail('they could not get to it')
        return
    end
    local active = I.AI.getActivePackage()
    local travelling = active and active.type == 'Travel'
    if order.loot.source == 'pocket' and (object.position - order.travelPos):length() > RETRAVEL_DISTANCE then
        travelTo(object.position)
    elseif not travelling then
        if distance <= TRAVEL_DONE_REACH then
            act()
        elseif order.travelTries < 2 then
            order.travelTries = order.travelTries + 1
            travelTo(object.position)
        else
            fail('they could not get to it')
        end
    end
end

local function stepReturn()
    local player = order.player
    local close = player:isValid() and player.cell == self.cell
        and (player.position - self.position):length() <= HANDOVER_REACH
    if close or order.elapsed > RETURN_TIMEOUT then
        core.sendGlobalEvent('LLMOrderHandover', {
            npc = self.object, player = player, carried = order.carried, loot = order.loot,
        })
        finish()
    end
end

local function step(dt)
    order.elapsed = order.elapsed + dt
    if types.Actor.isDead(self) then
        order = nil
        return
    end
    local player = order.player
    if order.stage ~= 'returning' and (not player:isValid() or player.cell ~= self.cell) then
        fail('the stranger left')
        return
    end
    if order.stage == 'fighting' then
        stepAttack(dt)
    elseif order.stage == 'going' then
        stepSteal()
    elseif order.stage == 'returning' then
        stepReturn()
    end
end

return {
    engineHandlers = {
        onUpdate = function(dt)
            if not order or dt <= 0 then
                return
            end
            pollTimer = pollTimer + dt
            if pollTimer >= POLL_SECONDS then
                local elapsed = pollTimer
                pollTimer = 0
                step(elapsed)
            end
        end,
        onSave = function()
            return { order = order }
        end,
        onLoad = function(data)
            order = data and data.order or nil
        end,
    },
    eventHandlers = {
        LLMModAI = function(data)
            modify(types.Actor.stats.ai.fight(self), data.fight)
            modify(types.Actor.stats.ai.flee(self), data.flee)
        end,
        LLMRunOrder = function(data)
            if order then
                finish()
            end
            start(data)
        end,
        -- The global script took the item (or the NPC was caught): bring it back to the player
        LLMOrderCarry = function(data)
            if not order or order.stage ~= 'taking' then
                return
            end
            if data.ok then
                order.carried = data.carried
                order.stage = 'returning'
                order.elapsed = 0
            else
                finish()
            end
        end,
    },
}
