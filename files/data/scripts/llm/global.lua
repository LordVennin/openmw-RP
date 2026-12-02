-- Global half of AI dialogue: applies validated item exchanges, quest effects, persuasion and followers, which
-- player scripts can't do, and reads NPCs' mwscript variables and the global variables for the dialogue filters.

local I = require('openmw.interfaces')
local types = require('openmw.types')
local world = require('openmw.world')

local MAX_ITEM_COUNT = 10
local MAX_GOLD = 1000
local MAX_DISPOSITION_CHANGE = 100
local MAX_REWARD_COUNT = 5000
local GOLD_ID = 'gold_001'

-- Disposition changes for NPCs that weren't loaded when they were earned (e.g. Arrille, who is inside his
-- tradehouse while the player talks to Fargoth outside): npc record id -> { player = object, delta = number }.
-- Applied when the NPC becomes active; saved with the game.
local deferred = {}

local function clampDisposition(delta)
    return math.max(-MAX_DISPOSITION_CHANGE, math.min(MAX_DISPOSITION_CHANGE, delta))
end

-- NPCs following the player because of an AI conversation: npc id -> { npc, player, state, home, reason }.
-- state is 'following', 'waiting' or 'goingHome'; home is { cellName, position } where they were recruited.
-- Saved with the game.
local followers = {}
local followerCheckTimer = 0

-- Slaves the mod has seen freed (by an AI conversation or by vanilla's own "go free" dialogue): npc record id ->
-- true. The NPC's own slaveStatus variable is the real memory for slaves whose script declares it; this set also
-- covers those who have no such variable (cattle of the Slave class), and answers before the first snapshot.
-- Saved with the game.
local freed = {}

local function freedList()
    local ids = {}
    for id in pairs(freed) do
        ids[#ids + 1] = id
    end
    return ids
end

local function homeOf(npc)
    local cell = npc.cell
    return { cellName = cell.isExterior and '' or cell.name, position = npc.position }
end

local function startFollowing(data)
    local npc, player = data.npc, data.player
    local entry = followers[npc.id] or { npc = npc, home = homeOf(npc) }
    entry.player = player
    entry.state = 'following'
    entry.reason = data.reason or entry.reason
    followers[npc.id] = entry
    npc:sendEvent('RemoveAIPackages', 'Wander')
    npc:sendEvent('StartAIPackage', { type = 'Follow', target = player })
end

local function wait(data)
    local entry = followers[data.npc.id]
    if not entry then
        return
    end
    entry.state = 'waiting'
    data.npc:sendEvent('RemoveAIPackages', 'Follow')
    data.npc:sendEvent('StartAIPackage', { type = 'Wander', distance = 0 })
end

local function dismiss(data)
    local entry = followers[data.npc.id]
    if not entry then
        return
    end
    entry.state = 'goingHome'
    data.npc:sendEvent('RemoveAIPackages', 'Follow')
end

-- Dismissed followers are sent home once the player is elsewhere, so it never happens in sight
local function updateFollowers(dt)
    followerCheckTimer = followerCheckTimer + dt
    if followerCheckTimer < 1 then
        return
    end
    followerCheckTimer = 0
    for id, entry in pairs(followers) do
        local npc = entry.npc
        if not npc:isValid() or types.Actor.isDead(npc) then
            followers[id] = nil
        elseif entry.state == 'goingHome' and entry.player:isValid() and npc.cell ~= entry.player.cell then
            npc:teleport(entry.home.cellName, entry.home.position)
            npc:sendEvent('RemoveAIPackages', 'Wander')
            followers[id] = nil
            print('LLM followers: sent ' .. npc.recordId .. ' home')
        end
    end
end

local function applyDeferred(actor)
    local pending = deferred[actor.recordId:lower()]
    if pending and types.NPC.objectIsInstance(actor) and pending.player and pending.player:isValid() then
        types.NPC.modifyBaseDisposition(actor, pending.player, clampDisposition(pending.delta))
        deferred[actor.recordId:lower()] = nil
        print(string.format('LLM handover: applied deferred disposition %+d to %s', pending.delta, actor.recordId))
    end
end

local function itemName(recordId, inventory, object)
    local item = object or (inventory and inventory:find(recordId))
    if item then
        local ok, record = pcall(item.type.record, item)
        if ok and record and record.name then
            return record.name
        end
    end
    return recordId
end

-- The stacks of `recordId` an actor can hand over, and how many items they hold: what they carry, then, with
-- `takeWorn`, what they wear or hold
local function givableStacks(actor, recordId, takeWorn)
    local worn = {}
    local ok, equipment = pcall(types.Actor.getEquipment, actor)
    for _, item in pairs(ok and equipment or {}) do
        worn[item.id] = true
    end
    local stacks, wornStacks, total = {}, {}, 0
    for _, stack in ipairs(types.Actor.inventory(actor):findAll(recordId)) do
        if not worn[stack.id] then
            stacks[#stacks + 1] = stack
            total = total + stack.count
        elseif takeWorn then
            wornStacks[#wornStacks + 1] = stack
        end
    end
    for _, stack in ipairs(wornStacks) do
        stacks[#stacks + 1] = stack
        total = total + stack.count
    end
    return stacks, total
end

-- Moves `count` items with `recordId` between two actors' inventories, across stacks. What `from` wears goes only
-- with `takeWorn`, and last.
local function moveItems(from, to, recordId, count, takeWorn)
    local stacks, total = givableStacks(from, recordId, takeWorn)
    if total < count then
        return false
    end
    local destination = types.Actor.inventory(to)
    local remaining = count
    for _, stack in ipairs(stacks) do
        if remaining <= 0 then
            break
        end
        local n = math.min(stack.count, remaining)
        local part = n < stack.count and stack:split(n) or stack
        part:moveInto(destination)
        remaining = remaining - n
    end
    return true
end

local function localVariables(npc)
    local ok, script = pcall(world.mwscript.getLocalScript, npc)
    if not ok or not script then
        return nil
    end
    local vars = {}
    for name, value in pairs(script.variables) do
        vars[name:lower()] = value
    end
    return vars
end

local function globalVariables(player)
    local ok, store = pcall(world.mwscript.getGlobalVariables, player)
    if not ok or not store then
        return nil
    end
    local vars = {}
    for name, value in pairs(store) do
        vars[name:lower()] = value
    end
    return vars
end

-- The NPC's variables and the global ones, for the player script's dialogue filters
local function sendVariables(player, npc)
    local vars = localVariables(npc)
    -- A slave whose own slaveStatus says freed is freed, whoever set them free (vanilla's window included)
    if vars and vars.slavestatus == 3 then
        freed[npc.recordId:lower()] = true
    end
    player:sendEvent('LLMLocals', {
        npc = npc, vars = vars, globals = globalVariables(player), freed = freedList(),
    })
end

-- A variable a result script changes without naming its owner (`set x to ...`): like vanilla, the speaker's own
-- variable if their script declares one, otherwise the global. `change(current) -> new` gives the new value.
-- @return 'local', 'global', or nil when neither exists
local function changeVariable(player, npc, name, change)
    local ok, script = pcall(world.mwscript.getLocalScript, npc)
    if ok and script then
        local found, current = pcall(function()
            return script.variables[name]
        end)
        if found and current ~= nil and pcall(function()
            script.variables[name] = change(current)
        end) then
            return 'local'
        end
    end
    local okStore, store = pcall(world.mwscript.getGlobalVariables, player)
    if okStore and store then
        local found, current = pcall(function()
            return store[name]
        end)
        if found and current ~= nil and pcall(function()
            store[name] = change(current)
        end) then
            return 'global'
        end
    end
    return nil
end

local function applyEffects(player, npc, effects)
    local applied = {}
    if effects.journal then
        local quest = types.Player.quests(player)[effects.journal.quest]
        if quest and quest.stage < effects.journal.stage then
            quest:addJournalEntry(effects.journal.stage, npc)
            applied.journal = true
        end
    end
    -- `set x to 5` and `set x to x + 1` (e.g. FreedSlavesCounter, ThreadsWebspinner)
    local function record(where)
        if where == 'local' then
            applied.locals = true
        elseif where == 'global' then
            applied.globals = true
        end
    end
    for name, value in pairs(effects.locals or {}) do
        record(changeVariable(player, npc, name, function()
            return value
        end))
    end
    for name, delta in pairs(effects.increments or {}) do
        record(changeVariable(player, npc, name, function(current)
            return current + delta
        end))
    end
    if effects.disposition then
        local delta = clampDisposition(effects.disposition)
        types.NPC.modifyBaseDisposition(npc, player, delta)
        applied.disposition = delta
    end
    -- Other NPCs' disposition: now if they are loaded, otherwise when they next become active
    for recordId, delta in pairs(effects.others or {}) do
        local id = recordId:lower()
        local current = deferred[id]
        deferred[id] = { player = player, delta = (current and current.delta or 0) + delta }
        for _, actor in ipairs(world.activeActors) do
            if actor.recordId:lower() == id then
                applyDeferred(actor)
                break
            end
        end
        applied.others = true
    end
    -- Item rewards from the vanilla script
    applied.rewards = {}
    for _, reward in ipairs(effects.rewards or {}) do
        local count = math.min(reward.count or 1, MAX_REWARD_COUNT)
        local ok, item = pcall(world.createObject, reward.id, count)
        if ok and item then
            local name = itemName(reward.id, nil, item)
            item:moveInto(types.Actor.inventory(player))
            applied.rewards[#applied.rewards + 1] = { name = name, count = count }
        else
            print('LLM handover: could not create reward ' .. tostring(reward.id))
        end
    end
    -- Faction reputation; without a faction name it's the speaker's own faction
    for _, change in ipairs(effects.factionRep or {}) do
        local faction = change.faction
        if not faction then
            local ok, record = pcall(types.NPC.record, npc)
            faction = ok and record and record.primaryFaction or nil
        end
        if faction and faction ~= '' then
            local ok = pcall(function()
                local current = types.NPC.getFactionReputation(player, faction)
                types.NPC.setFactionReputation(player, faction, current + change.amount)
            end)
            if ok then
                applied.factionRep = true
            end
        end
    end
    return applied
end

-- Orders (scripts/llm/actions/orders.lua): the NPC carries them out (scripts/llm/npc.lua); here the items move and the
-- crimes are reported. The engine only knows the player as an offender, which is the rule: the player takes the blame
-- for an order, but only when someone saw it done.

local function nameOf(object)
    if not object then
        return 'someone'
    end
    local ok, record = pcall(function()
        return object.type.record(object)
    end)
    return ok and record and record.name or object.recordId
end

local function orderResult(player, npc, memory, notice, args)
    player:sendEvent('LLMOrderResult', { npc = npc, memory = memory, notice = notice, args = args })
end

-- @param kind a types.Player.OFFENSE_TYPE name
-- @param victim the NPC who knows about it (they report it whatever the distance), or nil
local function reportCrime(player, kind, victim, options)
    if victim and not types.NPC.objectIsInstance(victim) then
        victim = nil
    end
    local ok, result = pcall(I.Crimes.commitCrime, player, {
        type = types.Player.OFFENSE_TYPE[kind],
        victim = victim,
        victimAware = victim ~= nil,
        arg = options and options.arg or nil,
        faction = options and options.faction or nil,
    })
    if not ok then
        print('LLM orders: could not report ' .. kind .. ': ' .. tostring(result))
    end
    print(string.format('LLM orders: %s reported (victim %s, seen %s)', kind, victim and victim.recordId or 'none',
        tostring(ok and result and result.wasCrimeSeen)))
end

local function onOrder(data)
    local npc = data.npc
    if not npc or not npc:isValid() or types.Actor.isDead(npc) then
        return
    end
    if not npc:hasScript('scripts/llm/npc.lua') then
        npc:addScript('scripts/llm/npc.lua')
    end
    -- The player's companions never count as witnesses against them
    local exclude = {}
    for id in pairs(data.followers or {}) do
        exclude[id] = true
    end
    for id in pairs(followers) do
        exclude[id] = true
    end
    npc:sendEvent('LLMRunOrder', {
        kind = data.kind,
        player = data.player,
        target = data.target,
        targetName = data.targetName,
        creature = data.creature,
        loot = data.loot,
        exclude = exclude,
        tempFollow = not data.wasFollowing,
    })
    print(string.format('LLM orders: %s sets out to %s', types.NPC.record(npc).name, data.kind))
end

-- The item the order is after, where it still is: { item, count } or nil
local function findLoot(loot)
    local source = loot.object
    if not source or not source:isValid() then
        return nil
    end
    if loot.source == 'world' then
        if source.count > 0 then
            return { item = source, count = source.count }
        end
        return nil
    end
    local inventory, worn = nil, {}
    if loot.source == 'container' then
        inventory = types.Container.inventory(source)
    else
        inventory = types.Actor.inventory(source)
        local ok, equipment = pcall(types.Actor.getEquipment, source)
        for _, item in pairs(ok and equipment or {}) do
            worn[item.id] = true
        end
    end
    for _, item in ipairs(inventory:findAll(loot.recordId)) do
        if not worn[item.id] then
            local count = loot.recordId == GOLD_ID and math.min(item.count, MAX_GOLD) or 1
            return { item = item, count = count }
        end
    end
    return nil
end

local function itemValue(item, count)
    local ok, record = pcall(item.type.record, item)
    return (ok and record and record.value or 0) * count
end

local function onOrderSteal(data)
    local player, npc, loot = data.player, data.npc, data.loot
    local npcName = nameOf(npc)
    if data.caught then
        reportCrime(player, 'Pickpocket', loot.object)
        npc:sendEvent('LLMOrderCarry', { ok = false })
        orderResult(player, npc, string.format("%s tried to pick %s's pocket for the stranger, and was caught.", npcName,
            nameOf(loot.object)), 'orderCaught', { name = npcName, victim = nameOf(loot.object) })
        return
    end
    local found = findLoot(loot)
    if not found then
        npc:sendEvent('LLMOrderCarry', { ok = false })
        orderResult(player, npc, string.format('%s went to steal the %s for the stranger, but it was gone.', npcName,
            loot.name), 'orderFailed', { name = npcName, reason = 'it was gone' })
        return
    end
    local value = itemValue(found.item, found.count)
    local part = found.count < found.item.count and found.item:split(found.count) or found.item
    part:moveInto(types.Actor.inventory(npc))
    -- A crime only if it belonged to someone and someone saw it. The owner reports it as the victim; anyone else who
    -- saw it reports it as theft in their own name, since the engine checks witnesses around the player, who may be
    -- far away.
    local witness = data.witness
    local owned = loot.source == 'pocket' or loot.ownerId ~= nil or loot.ownerFaction ~= nil
    local seen = witness ~= nil and owned
    print(string.format('LLM orders: %s took the %s (%s, owner %s, witness %s)', npcName, loot.name, loot.source,
        tostring(loot.ownerId or loot.ownerFaction), witness and witness.recordId or 'none'))
    if seen then
        local byOwner = witness == loot.owner or witness == loot.object
        local kind = (loot.source == 'pocket' and byOwner) and 'Pickpocket' or 'Theft'
        reportCrime(player, kind, byOwner and (loot.owner or loot.object) or witness, {
            arg = value,
            faction = loot.ownerFaction,
        })
    end
    npc:sendEvent('LLMOrderCarry', {
        ok = true,
        carried = { recordId = loot.recordId, count = found.count, name = loot.name, seen = seen,
            witnessName = seen and nameOf(witness) or nil },
    })
end

local function onOrderHandover(data)
    local player, npc, carried = data.player, data.npc, data.carried
    local npcName = nameOf(npc)
    if not carried or not npc:isValid() or types.Actor.isDead(npc)
        or not moveItems(npc, player, carried.recordId, carried.count) then
        return
    end
    local memory = string.format('%s stole the %s for the stranger and handed it over.', npcName, carried.name)
    if carried.seen then
        memory = string.format('%s stole the %s for the stranger and handed it over, but %s saw it.', npcName,
            carried.name, carried.witnessName or 'someone')
    end
    orderResult(player, npc, memory, carried.seen and 'orderStolenSeen' or 'orderStolen',
        { name = npcName, item = carried.name })
end

local function onOrderAttackDone(data)
    local player, npc, victim = data.player, data.npc, data.victim
    local npcName = nameOf(npc)
    local targetName = data.targetName or nameOf(victim)
    local isNpc = victim and victim:isValid() and types.NPC.objectIsInstance(victim)
    if data.outcome == 'killed' then
        -- Murder needs a witness: the victim can't tell anyone
        if isNpc and data.thirdSeen then
            reportCrime(player, 'Murder', nil)
        end
        orderResult(player, npc, string.format("%s killed %s on the stranger's orders.", npcName, targetName),
            'orderKilled', { name = npcName, target = targetName })
        return
    end
    -- Still alive: the victim knows who sent the attacker
    if isNpc and not types.Actor.isDead(victim) then
        reportCrime(player, 'Assault', victim)
    end
    orderResult(player, npc, string.format("%s attacked %s on the stranger's orders.", npcName, targetName),
        'orderAttacked', { name = npcName, target = targetName })
end

local function onOrderFailed(data)
    local npcName = nameOf(data.npc)
    local what = data.kind == 'attack' and ('attack ' .. (data.targetName or 'someone'))
        or ('steal ' .. (data.lootName or 'something'))
    orderResult(data.player, data.npc, string.format('%s set out to %s for the stranger, but %s.', npcName, what,
        data.reason), 'orderFailed', { name = npcName, reason = data.reason })
end

-- Whether the player may take what this NPC wears, as vanilla's companion share allows: someone following the player
-- through the mod, or a vanilla companion (their script's `companion` variable is 1). Otherwise gear a follower put
-- on could only be had back by killing them. scripts/llm/player.lua sharesGear offers the same items.
local function sharesGear(npc)
    local entry = followers[npc.id]
    if entry and (entry.state == 'following' or entry.state == 'waiting') then
        return true
    end
    local vars = localVariables(npc)
    return vars ~= nil and vars.companion == 1
end

local function onApplyTransfer(data)
    local player, npc = data.player, data.npc
    local result = { transfer = data.transfer, item = data.item, count = data.count, ok = false }
    local cap = data.item == GOLD_ID and MAX_GOLD or MAX_ITEM_COUNT
    local count = math.min(math.floor(tonumber(data.count) or 0), cap)
    local from, to = player, npc
    if data.transfer == 'npc_to_player' then
        from, to = npc, player
    end
    if count <= 0 or not npc:isValid() or types.Actor.isDead(npc) then
        result.error = 'invalid request'
    else
        result.name = itemName(data.item, types.Actor.inventory(from))
        if moveItems(from, to, data.item, count, from == npc and sharesGear(npc)) then
            result.ok = true
            result.count = count
            if data.effects then
                if data.effects.script then
                    -- The player script runs the vanilla line's own script through the engine
                    -- (openmw.llm.runResultScript) and comes back with LLMHandoverDone; the parsed subset is only
                    -- the fallback for when that fails, so nothing is applied here.
                    result.script = data.effects.script
                    result.applied = { rewards = {} }
                else
                    result.applied = applyEffects(player, npc, data.effects)
                    print(string.format('LLM handover: %s gave %s to %s; vanilla line "%s" -> journal=%s locals=%s '
                        .. 'globals=%s disposition=%s others=%s rewards=%d factionRep=%s', types.NPC.record(player).name, data.item,
                        types.NPC.record(npc).name, tostring(data.effects.text), tostring(result.applied.journal),
                        tostring(result.applied.locals), tostring(result.applied.globals),
                        tostring(result.applied.disposition),
                        tostring(result.applied.others), #result.applied.rewards, tostring(result.applied.factionRep)))
                end
            end
        else
            result.error = 'not enough items'
        end
    end
    player:sendEvent('LLMTransferApplied', result)
    sendVariables(player, npc)
end

-- Named places for directions between towns (scripts/llm/places.lua): the named exterior cells grouped by the name
-- before the comma, with their centre in cells and how many interiors share the name. Read from the cell records
-- once per session; no cell is loaded.
local places = nil

local function gatherPlaces()
    local byName, order, interiors = {}, {}, {}
    for _, cell in ipairs(world.cells) do
        local name = (cell.name or ''):match('^([^,]+)')
        name = name and name:gsub('%s+$', '')
        if name and name ~= '' then
            if cell.isExterior then
                local key = name:lower()
                local place = byName[key]
                if not place then
                    place = { name = name, sx = 0, sy = 0, cells = 0 }
                    byName[key] = place
                    order[#order + 1] = key
                end
                place.sx = place.sx + cell.gridX + 0.5
                place.sy = place.sy + cell.gridY + 0.5
                place.cells = place.cells + 1
            else
                interiors[name:lower()] = (interiors[name:lower()] or 0) + 1
            end
        end
    end
    local list = {}
    for _, key in ipairs(order) do
        local place = byName[key]
        list[#list + 1] = { name = place.name, x = place.sx / place.cells, y = place.sy / place.cells,
            cells = place.cells, interiors = interiors[key] or 0 }
    end
    return list
end

return {
    engineHandlers = {
        onActorActive = applyDeferred,
        onUpdate = updateFollowers,
        onSave = function()
            return { version = 2, deferred = deferred, followers = followers, freed = freed }
        end,
        onLoad = function(data)
            deferred = (data and data.deferred) or {}
            followers = (data and data.version == 2 and data.followers) or {}
            freed = (data and data.version == 2 and data.freed) or {}
        end,
    },
    eventHandlers = {
        LLMApplyTransfer = onApplyTransfer,
        -- The player script is done with a handover's vanilla result script: it ran, so the world already has
        -- everything that line does and only the NPC's fresh script variables are asked for; it failed, so the
        -- parsed subset is applied instead. The locals go first: the player script continues its turn on
        -- LLMTransferApplied, and the reply is built from those variables.
        LLMHandoverDone = function(data)
            local applied = { rewards = {} }
            if not data.scriptRan and data.effects then
                applied = applyEffects(data.player, data.npc, data.effects)
            end
            print(string.format('LLM handover: result script %s for %s', data.scriptRan and 'ran' or 'failed',
                types.NPC.record(data.npc).name))
            sendVariables(data.player, data.npc)
            data.player:sendEvent('LLMTransferApplied', { ok = true, applied = applied })
        end,
        -- The player freed a slave in an AI conversation: the player script has already run the vanilla freedom
        -- line's result script through the engine; when that failed (a Slave-class NPC whose script has no
        -- slaveStatus, e.g. cattle), the parsed subset is applied instead. The freed set is the mod's own memory.
        LLMFree = function(data)
            local applied = { rewards = {} }
            if not data.scriptRan and data.effects then
                applied = applyEffects(data.player, data.npc, data.effects)
            end
            freed[data.npc.recordId:lower()] = true
            print(string.format('LLM slaves: %s set free (result script %s)', types.NPC.record(data.npc).name,
                data.scriptRan and 'ran' or 'failed'))
            sendVariables(data.player, data.npc)
            data.player:sendEvent('LLMTransferApplied', { ok = true, applied = applied })
        end,
        LLMGetLocals = function(data)
            sendVariables(data.player, data.npc)
        end,
        LLMSetLocals = function(data)
            applyEffects(data.player, data.npc, { locals = data.locals })
        end,
        -- Persuasion: a temporary change during the conversation, then the final value when it ends
        LLMModDisposition = function(data)
            types.NPC.modifyBaseDisposition(data.npc, data.player, clampDisposition(data.delta))
        end,
        LLMSetBaseDisposition = function(data)
            types.NPC.setBaseDisposition(data.npc, data.player, math.max(0, math.min(100, data.value)))
        end,
        -- Fight/Flee changes from persuasion, applied by a script on the NPC itself
        LLMModAI = function(data)
            local npc = data.npc
            if not npc:isValid() then
                return
            end
            if not npc:hasScript('scripts/llm/npc.lua') then
                npc:addScript('scripts/llm/npc.lua')
            end
            npc:sendEvent('LLMModAI', { fight = data.fight, flee = data.flee })
        end,
        LLMFollow = startFollowing,
        LLMOrder = onOrder,
        LLMOrderSteal = onOrderSteal,
        LLMOrderHandover = onOrderHandover,
        LLMOrderAttackDone = onOrderAttackDone,
        LLMOrderFailed = onOrderFailed,
        LLMWait = wait,
        LLMDismiss = dismiss,
        LLMGetPlaces = function(data)
            if not places then
                local ok, list = pcall(gatherPlaces)
                if not ok then
                    print('LLM places: ' .. tostring(list))
                end
                places = ok and list or {}
            end
            data.player:sendEvent('LLMPlaces', { places = places })
        end,
        LLMGetFollowers = function(data)
            local list = {}
            for _, entry in pairs(followers) do
                list[#list + 1] = { npc = entry.npc, state = entry.state, reason = entry.reason }
            end
            data.player:sendEvent('LLMFollowers', { followers = list })
        end,
    },
}
