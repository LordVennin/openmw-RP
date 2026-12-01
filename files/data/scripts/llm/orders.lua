-- Orders: a follower, a slave whose key the player holds, or an NPC who admires the player can be talked into attacking
-- someone nearby or stealing something for the player. The game decides whether they agree (decide, from facts, so it
-- can be tested); the model only voices it. Charm doesn't count: the liking a Charm spell adds is taken off first.
-- What the NPC then does is carried out when the dialogue window closes (scripts/llm/npc.lua, scripts/llm/global.lua),
-- and the player takes the blame if anyone sees it.

local core = require('openmw.core')
local types = require('openmw.types')

local followers = require('scripts.llm.followers')
local slaves = require('scripts.llm.slaves')

local M = {}

M.ATTACK = 'attack'
M.STEAL = 'steal'

-- Disposition needed to agree, before the class lean
M.FOLLOWER_DISPOSITION = 70
M.ADMIRER_DISPOSITION = 85
-- Classes used to this kind of work need less; classes sworn against it refuse
M.ROGUE_LEAN = 15

local rogueClasses = { 'thief', 'assassin', 'agent', 'nightblade', 'warrior', 'barbarian', 'smuggler', 'scout',
    'acrobat', 'bard' }
local principledClasses = { 'guard', 'priest', 'healer', 'pilgrim', 'monk', 'crusader', 'savant', 'knight' }

local function classIn(classId, list)
    local id = (classId or ''):lower()
    for _, name in ipairs(list) do
        if id:find(name, 1, true) then
            return true
        end
    end
    return false
end

function M.isRogue(classId)
    return classIn(classId, rogueClasses)
end

function M.isPrincipled(classId)
    return classIn(classId, principledClasses)
end

-- The disposition an NPC needs to agree
-- @param follower whether they already travel with the player
function M.needed(follower, classId)
    local base = follower and M.FOLLOWER_DISPOSITION or M.ADMIRER_DISPOSITION
    if M.isRogue(classId) then
        base = base - M.ROGUE_LEAN
    end
    return base
end

-- The decision, from facts only (no game API, so it can be tested)
-- @param kind M.ATTACK or M.STEAL
-- @param facts { slaveKey, questControlled, essential, follower, disposition, classId,
--                targetEssential, targetCompanion, targetCreature, targetGuard, targetSameFaction, ownItem }
-- @return { agrees = bool, reason = string }
function M.decide(kind, facts)
    -- What no one will do, whoever asks: these protect quests and the NPC's own people
    if facts.ownItem then
        return { agrees = false, reason = 'own' }
    elseif kind == M.ATTACK and facts.targetEssential then
        return { agrees = false, reason = 'targetEssential' }
    elseif kind == M.ATTACK and facts.targetCompanion then
        return { agrees = false, reason = 'companion' }
    elseif facts.slaveKey then
        -- The key outranks everything else, as it does for following (scripts/llm/followers.lua)
        return { agrees = true, reason = 'slave' }
    elseif facts.questControlled or facts.essential then
        return { agrees = false, reason = 'busy' }
    end
    local needed = M.needed(facts.follower, facts.classId)
    -- A wild beast is no crime: anyone who likes the stranger enough to follow them will fight it
    if kind == M.ATTACK and facts.targetCreature then
        if facts.follower or facts.disposition >= M.FOLLOWER_DISPOSITION then
            return { agrees = true, reason = 'beast' }
        end
        return { agrees = false, reason = 'unwilling' }
    end
    if facts.targetGuard then
        return { agrees = false, reason = 'guard' }
    elseif facts.targetSameFaction then
        return { agrees = false, reason = 'loyal' }
    elseif M.isPrincipled(facts.classId) then
        return { agrees = false, reason = 'principled' }
    elseif facts.disposition >= needed then
        return { agrees = true, reason = facts.follower and 'follower' or 'admires' }
    end
    return { agrees = false, reason = 'unwilling' }
end

-- Lines for the reply's [What just happened]: the game decided, the model voices it
M.REASONS = {
    own = '%s points out that it is already theirs: there is nothing to steal.',
    targetEssential = '%s refuses: harming %s is out of the question.',
    companion = '%s refuses to turn on %s, who travels with the stranger too.',
    slave = '%s obeys: the stranger holds the key to their bracers.',
    busy = "%s can't: they have their own business to attend to right now.",
    beast = '%s agrees to deal with %s.',
    guard = "%s refuses: they won't cross the guards.",
    loyal = '%s refuses: %s is one of their own.',
    principled = '%s refuses: it goes against everything they stand for.',
    follower = '%s agrees to do it for the stranger.',
    admires = '%s agrees: they would do a great deal for the stranger.',
    unwilling = "%s refuses: they don't like or trust the stranger enough for that.",
}

-- The liking a Charm spell adds (CreatureStats' disposition includes it), or 0
function M.charmMagnitude(npc)
    local ok, effect = pcall(function()
        return types.Actor.activeEffects(npc):getEffect(core.magic.EFFECT_TYPE.Charm)
    end)
    return ok and effect and effect.magnitude or 0
end

-- The disposition without Charm
function M.disposition(npc, player)
    local ok, disposition = pcall(types.NPC.getDisposition, npc, player)
    if not ok or not disposition then
        return 0
    end
    return math.max(0, disposition - M.charmMagnitude(npc))
end

local function isFollower(state)
    return state == 'following' or state == 'waiting'
end

local function slaveKey(npc, player)
    return slaves.isSlave(npc) and not slaves.isFreed(npc) and slaves.holdsKey(player, npc)
end

-- Whether this NPC could be ordered at all, so the action checks only offer attack and steal when they could agree:
-- a follower, a slave whose key the player holds, or an admirer
function M.orderable(npc, player, followerState)
    if isFollower(followerState) or slaveKey(npc, player) then
        return true
    end
    local ok, record = pcall(types.NPC.record, npc)
    local classId = ok and record and record.class or ''
    return M.disposition(npc, player) >= M.needed(false, classId)
end

local function inFaction(actor, factionId)
    if not factionId or factionId == '' then
        return false
    end
    local ok, factions = pcall(types.NPC.getFactions, actor)
    for _, id in ipairs(ok and factions or {}) do
        if id:lower() == factionId:lower() then
            return true
        end
    end
    return false
end

local function primaryFaction(npc)
    local ok, record = pcall(types.NPC.record, npc)
    return ok and record and record.primaryFaction ~= '' and record.primaryFaction or nil
end

-- Gathers the facts and decides
-- @param target for an attack, the target candidate { object, creature }; for a theft, the loot candidate
--        { ownerId, ownerFaction, owner (object or nil) }
-- @param followerIds npc id -> true for the player's other followers
function M.decideFor(kind, npc, player, target, followerState, followerIds)
    local record = types.NPC.record(npc)
    local facts = {
        slaveKey = slaveKey(npc, player),
        questControlled = followers.isQuestControlled(npc),
        essential = record.isEssential == true,
        follower = isFollower(followerState),
        disposition = M.disposition(npc, player),
        classId = record.class,
    }
    local faction = primaryFaction(npc)
    if kind == M.ATTACK then
        local victim = target.object
        if target.creature then
            facts.targetCreature = true
        else
            local ok, victimRecord = pcall(types.NPC.record, victim)
            facts.targetEssential = ok and victimRecord and victimRecord.isEssential == true
            facts.targetGuard = ok and victimRecord and (victimRecord.class or ''):lower():find('guard', 1, true) ~= nil
            facts.targetSameFaction = inFaction(victim, faction)
        end
        facts.targetCompanion = followerIds and followerIds[victim.id] == true
    else
        facts.ownItem = target.ownerId ~= nil and target.ownerId == npc.recordId:lower()
        facts.targetSameFaction = (faction ~= nil and target.ownerFaction == faction:lower())
            or (target.owner ~= nil and inFaction(target.owner, faction))
        local owner = target.owner
        if owner and types.NPC.objectIsInstance(owner) then
            local ok, ownerRecord = pcall(types.NPC.record, owner)
            facts.targetGuard = ok and ownerRecord and (ownerRecord.class or ''):lower():find('guard', 1, true) ~= nil
        end
    end
    return M.decide(kind, facts)
end

-- The display name of an object, or its record id
function M.nameOf(object)
    local ok, record = pcall(function()
        return object.type.record(object)
    end)
    return ok and record and record.name and record.name ~= '' and record.name or object.recordId
end

-- People and creatures the NPC could be told to attack: alive, near them, not the player and not themselves
-- @return list of { object, name, creature }
function M.attackTargets(npc, player, radius)
    local nearby = require('openmw.nearby') -- local and player scripts only
    local list = {}
    for _, actor in ipairs(nearby.actors) do
        if actor:isValid() and actor.id ~= npc.id and actor.id ~= player.id and actor.cell == npc.cell
            and not types.Actor.isDead(actor) and (actor.position - npc.position):length() <= radius then
            list[#list + 1] = {
                object = actor,
                name = M.nameOf(actor),
                creature = not types.NPC.objectIsInstance(actor),
            }
        end
    end
    return list
end

local function ownerOf(object)
    local ok, owner = pcall(function()
        return object.owner
    end)
    if not ok or not owner then
        return nil, nil
    end
    local id = owner.recordId and owner.recordId:lower() or nil
    local faction = owner.factionId and owner.factionId:lower() or nil
    return id, faction
end

local function activeNpc(recordId, list)
    if not recordId then
        return nil
    end
    for _, actor in ipairs(list) do
        if actor.recordId:lower() == recordId and types.NPC.objectIsInstance(actor) then
            return actor
        end
    end
    return nil
end

local function isLocked(object)
    local ok, locked = pcall(types.Lockable.isLocked, object)
    return ok and locked == true
end

-- What kind of thing an item is, for orders like "steal his ring" (actions/check.lua KIND_WORDS), or nil
function M.itemKind(item)
    if item.recordId:lower() == 'gold_001' then
        return 'gold'
    end
    local ok, kind = pcall(function()
        if types.Clothing.objectIsInstance(item) then
            local t = types.Clothing.record(item).type
            return (t == types.Clothing.TYPE.Ring and 'ring') or (t == types.Clothing.TYPE.Amulet and 'amulet') or nil
        elseif types.Potion.objectIsInstance(item) then
            return 'potion'
        elseif types.Book.objectIsInstance(item) then
            return types.Book.record(item).isScroll and 'scroll' or 'book'
        elseif types.Miscellaneous.objectIsInstance(item) then
            return types.Miscellaneous.record(item).isKey and 'key' or nil
        elseif types.Weapon.objectIsInstance(item) then
            return 'weapon'
        elseif types.Ingredient.objectIsInstance(item) then
            return 'ingredient'
        end
        return nil
    end)
    return ok and kind or nil
end

-- Things the NPC could be told to steal: items lying around, items in unlocked containers, and what other people
-- carry but don't wear. The player's own things are left out. Each person also gets one entry for their pockets as
-- a whole (`pick`), since the player can't know what they carry: the thief picks what to take once there
-- (scripts/llm/npc.lua).
-- @return list of { recordId, name, count, source = 'world'|'container'|'pocket', object (the item in the world, the
--         container or the person), where (words for the prompt), ownerId, ownerFaction, owner (object or nil) }
function M.lootSources(npc, player, radius)
    local nearby = require('openmw.nearby') -- local and player scripts only
    local list = {}
    local function near(object)
        return object:isValid() and object.cell == npc.cell and (object.position - npc.position):length() <= radius
    end
    local actors = nearby.actors
    for _, item in ipairs(nearby.items) do
        if near(item) then
            local ownerId, ownerFaction = ownerOf(item)
            list[#list + 1] = {
                recordId = item.recordId:lower(), name = M.nameOf(item), count = item.count, source = 'world',
                object = item, where = 'lying nearby', ownerId = ownerId, ownerFaction = ownerFaction,
                owner = activeNpc(ownerId, actors),
            }
        end
    end
    for _, container in ipairs(nearby.containers) do
        if near(container) and not isLocked(container) then
            local ok, inventory = pcall(types.Container.inventory, container)
            if ok and inventory and inventory:isResolved() then
                local ownerId, ownerFaction = ownerOf(container)
                local where = 'in a ' .. M.nameOf(container):lower()
                for _, item in ipairs(inventory:getAll()) do
                    list[#list + 1] = {
                        recordId = item.recordId:lower(), name = M.nameOf(item), count = item.count,
                        source = 'container', object = container, where = where, ownerId = ownerId,
                        ownerFaction = ownerFaction, owner = activeNpc(ownerId, actors),
                    }
                end
            end
        end
    end
    for _, actor in ipairs(actors) do
        if near(actor) and actor.id ~= npc.id and actor.id ~= player.id and types.NPC.objectIsInstance(actor)
            and not types.Actor.isDead(actor) then
            local worn = {}
            local okEquip, equipment = pcall(types.Actor.getEquipment, actor)
            for _, item in pairs(okEquip and equipment or {}) do
                worn[item.id] = true
            end
            local person = M.nameOf(actor)
            local where = 'carried by ' .. person
            local kinds = {}
            for _, item in ipairs(types.Actor.inventory(actor):getAll()) do
                if not worn[item.id] then
                    local kind = M.itemKind(item)
                    if kind then
                        kinds[kind] = true
                    end
                    list[#list + 1] = {
                        recordId = item.recordId:lower(), name = M.nameOf(item), count = item.count, source = 'pocket',
                        object = actor, where = where, ownerId = actor.recordId:lower(), owner = actor, kind = kind,
                    }
                end
            end
            list[#list + 1] = {
                pick = true, personName = person, name = 'something from ' .. person .. "'s pockets", source = 'pocket',
                object = actor, where = where, ownerId = actor.recordId:lower(), owner = actor, kinds = kinds,
            }
        end
    end
    return list
end

return M
