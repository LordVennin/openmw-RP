-- Finds what vanilla Morrowind does when the player hands an item to an NPC, so items given during an AI
-- conversation advance quests the same way. Hundreds of dialogue lines take an item from the player in their
-- result script (`player->removeitem "x" 1`), usually together with `Journal <quest> <stage>`. When the player gives
-- item X to an NPC, the NPC's first line that removes X and passes its filters is used, and the engine runs that
-- line's own result script (openmw.llm.runResultScript), so the effects are vanilla's, from vanilla's interpreter.
-- Its `player->removeitem` for the handed-over item is stripped first: the mod has already moved the item.
-- The script text comes with a parse of the same script (`parseResultScript`), which keeps a safe subset of it:
-- journal entries, variables set without an owner (the NPC's own, or a global like FreedSlavesCounter), disposition changes (the speaker's and other NPCs'), item
-- rewards to the player and faction reputation. That subset is what the reply prompt is told, what the notices
-- list, and what is applied when the script cannot run: it contains `choice` or `goodbye`, or the engine refused.

local core = require('openmw.core')
local types = require('openmw.types')
local vfs = require('openmw.vfs')

local json = require('scripts.llm.json')
local knowledge = require('scripts.llm.knowledge')

local M = {}

-- Sanity limit only; vanilla values (e.g. Fargoth's +50) are used as they are
local MAX_DISPOSITION_CHANGE = 100

-- item id -> list of { info, record, type }, built on first use
local index = nil
-- Hand-written hooks from llm/quests/*.json, checked before the vanilla lines; loaded on first use
local overrides = nil

local function loadOverrides()
    overrides = {}
    for path in vfs.pathsWithPrefix('llm/quests') do
        if path:lower():match('%.json$') then
            local file = vfs.open(path)
            local content = file and file:read('*a')
            if file then
                file:close()
            end
            local ok, data = pcall(json.decode, content or '')
            if ok and type(data) == 'table' and type(data.hooks) == 'table' then
                for _, hook in ipairs(data.hooks) do
                    if type(hook.npc) == 'string' and type(hook.item) == 'string' then
                        overrides[#overrides + 1] = hook
                    end
                end
            else
                print('LLM: could not parse quest hooks ' .. path .. ': ' .. tostring(data))
            end
        end
    end
end

local function questStage(player, quest)
    local entry = types.Player.quests(player)[quest:lower()]
    return entry and entry.stage or 0
end

local function findOverride(npc, player, itemId)
    if not overrides then
        loadOverrides()
    end
    for _, hook in ipairs(overrides) do
        if hook.npc:lower() == npc.recordId:lower() and hook.item:lower() == itemId:lower()
            and (hook.transfer == nil or hook.transfer == 'player_to_npc') then
            local below = hook.requireQuestBelow
            if not below or questStage(player, below.quest) < below.stage then
                local effects = { locals = {}, increments = {}, others = {}, rewards = {}, factionRep = {}, text = nil }
                if type(hook.journal) == 'table' then
                    effects.journal = { quest = hook.journal.quest:lower(), stage = hook.journal.stage }
                end
                for name, value in pairs(type(hook.setLocal) == 'table' and hook.setLocal or {}) do
                    effects.locals[name:lower()] = value
                end
                if type(hook.disposition) == 'number' then
                    effects.disposition = math.max(-MAX_DISPOSITION_CHANGE, math.min(MAX_DISPOSITION_CHANGE, hook.disposition))
                end
                effects.note = hook.note
                return effects
            end
        end
    end
    return nil
end

-- Items a result script takes from the player: id -> count (true when the count is a script variable)
local function removedItems(script)
    local items = {}
    for line in (script:lower() .. '\n'):gmatch('([^\r\n]*)\r?\n') do
        local id, rest = line:match('^%s*player%s*%->%s*removeitem%s*,?%s*"?([^"%s,]+)"?%s*,?%s*(%S*)')
        if id then
            items[id] = tonumber(rest) or true
        end
    end
    return items
end

local function buildIndex()
    index = {}
    for _, dialogueType in ipairs({ 'topic', 'greeting' }) do
        for _, record in pairs(core.dialogue[dialogueType].records) do
            for _, info in ipairs(record.infos) do
                local script = info.resultScript
                if script and script:lower():find('removeitem', 1, true) then
                    for id, count in pairs(removedItems(script)) do
                        index[id] = index[id] or {}
                        table.insert(index[id], {
                            info = info,
                            record = record,
                            type = dialogueType,
                            required = type(count) == 'number' and count or nil,
                        })
                    end
                end
            end
        end
    end
end

-- Extracts the safe commands from a vanilla result script.
-- @return { journal = { quest, stage } or nil, locals = { name = number }, increments = { name = number },
--           disposition = number or nil,
--           others = { npc record id = disposition change }, rewards = list of { id, count },
--           factionRep = list of { amount, faction or nil for the speaker's faction } }
function M.parseResultScript(script)
    local effects = { locals = {}, increments = {}, others = {}, rewards = {}, factionRep = {} }
    for rawLine in (script .. '\n'):gmatch('([^\r\n]*)\r?\n') do
        local line = rawLine:gsub(';.*$', ''):gsub('^%s+', ''):gsub('%s+$', ''):lower()
        local quest, stage = line:match('^journal%s*,?%s*"?([%w_]+)"?%s*,?%s*(%-?%d+)$')
        if quest then
            effects.journal = { quest = quest, stage = tonumber(stage) }
        end
        -- Variables without an owner: no "object->" prefix and no "script.variable". The global script applies them
        -- to the speaker's own variable when their script declares it, otherwise to the global variable.
        local name, value = line:match('^set%s+([%w_]+)%s+to%s+(%-?%d+%.?%d*)$')
        if name then
            effects.locals[name] = tonumber(value)
        end
        -- Counters: set x to x + 1, set x to ( x - 2 )
        local counter, sign, step = line:match('^set%s+([%w_]+)%s+to%s+%(?%s*[%w_]+%s*([%+%-])%s*(%d+%.?%d*)%s*%)?$')
        if counter and line:match('^set%s+[%w_]+%s+to%s+%(?%s*([%w_]+)') == counter then
            effects.increments[counter] = (effects.increments[counter] or 0) + (sign == '-' and -1 or 1) * tonumber(step)
        end
        local delta = line:match('^moddisposition%s*,?%s*(%-?%d+)$')
        if delta then
            local n = tonumber(delta)
            effects.disposition = math.max(-MAX_DISPOSITION_CHANGE, math.min(MAX_DISPOSITION_CHANGE, n))
        end
        -- Another NPC's disposition, e.g. "arrille"->moddisposition 40
        local target, otherDelta = line:match('^"?([%w_%s\'%-]-)"?%s*%->%s*moddisposition%s*,?%s*(%-?%d+)$')
        if target and target ~= 'player' then
            effects.others[target] = math.max(-MAX_DISPOSITION_CHANGE, math.min(MAX_DISPOSITION_CHANGE, tonumber(otherDelta)))
        end
        -- Rewards: player->additem "gold_001" 100
        local rewardId, rewardCount = line:match('^player%s*%->%s*additem%s*,?%s*"?([^"%s,]+)"?%s*,?%s*(%d+)$')
        if rewardId then
            effects.rewards[#effects.rewards + 1] = { id = rewardId, count = tonumber(rewardCount) }
        end
        -- Faction reputation: ModPCFacRep 10 "Imperial Legion" (no faction means the speaker's)
        local amount, faction = line:match('^modpcfacrep%s*,?%s*(%-?%d+)%s*,?%s*"?([^"]*)"?$')
        if amount then
            effects.factionRep[#effects.factionRep + 1] = { amount = tonumber(amount), faction = faction ~= '' and faction or nil }
        end
    end
    return effects
end

-- The `"<id>" <count>` pairs of a removeitem command: a list of { id, from, to }, positions in `line` (already
-- lowercase) starting after the command itself. Returns nil when the line is not that plain shape.
local function removeItemPairs(line, from)
    local items = {}
    local pos = from
    while true do
        local idFrom, idTo, id = line:find('^"?([^"%s,]+)"?', pos)
        if not id then
            return items
        end
        local countFrom, countTo = line:find('^[^%s,;]+', line:match('^[%s,]*()', idTo + 1))
        if not countFrom then
            return nil
        end
        items[#items + 1] = { id = id, from = idFrom, to = countTo }
        pos = line:match('^[%s,]*()', countTo + 1)
    end
end

-- Drops the commands that take `itemId` from the player from a result script, so running it does not take the
-- handed-over item a second time: the mod has already moved it. Everything else stays, including the lines that
-- take other items and the other items of a line that takes several.
function M.stripRemoveItems(script, itemId)
    local wanted = itemId:lower()
    local out = {}
    for rawLine in (script .. '\n'):gmatch('([^\r\n]*)\r?\n') do
        -- positions are found in the lowercase line, which has the same bytes as the original
        local line = rawLine:lower()
        local commentAt = line:find(';', 1, true) or (#line + 1)
        local code = line:sub(1, commentAt - 1)
        local comment = commentAt > #line and '' or (' ' .. rawLine:sub(commentAt))
        local drop, kept = false, nil
        local from = code:match('^%s*player%s*,?%s*%->%s*,?%s*removeitem%s*,?%s*()')
        if from then
            local items = removeItemPairs(code, from)
            if not items then
                drop = code:find(wanted, 1, true) ~= nil
            else
                local parts, found = {}, false
                for _, item in ipairs(items) do
                    if item.id == wanted then
                        found = true
                    else
                        parts[#parts + 1] = rawLine:sub(item.from, item.to)
                    end
                end
                drop = found and #parts == 0
                if found and #parts > 0 then
                    kept = rawLine:sub(1, from - 1) .. table.concat(parts, ' ') .. comment
                end
            end
        end
        if not drop then
            out[#out + 1] = kept or rawLine
        end
    end
    return table.concat(out, '\n')
end

-- Whether the engine can run this script outside vanilla's response flow: a line that asks the player something
-- (`choice`) would put vanilla's choices next to the mod's own, and `goodbye` would end the conversation. Those
-- lines keep the parsed subset.
function M.canRun(script)
    for rawLine in (script .. '\n'):gmatch('([^\r\n]*)\r?\n') do
        local line = rawLine:lower():gsub('%s*;.*$', ''):gsub('^%s+', '')
        -- vanilla writes `Choice "a" 1`, `Choice, "a", 1` and `Choice: "a" 1`
        if line:match('^choice[%s,:]') or line:match('^goodbye%s*$') then
            return false
        end
    end
    return true
end

local function hasEffects(effects)
    return effects.journal ~= nil or effects.disposition ~= nil or next(effects.locals) ~= nil
        or next(effects.increments or {}) ~= nil
        or next(effects.others) ~= nil or #effects.rewards > 0 or #effects.factionRep > 0
end

-- @param npc the NPC receiving the item
-- @param player the player object
-- @param itemId record id of the item being given (before it moves, so "player has the item" conditions pass)
-- @param locals the NPC's mwscript variables, or nil
-- @param count how many are being given; lines that take more than that don't match
-- @return effects table with `text` (the matched vanilla line), `topic` and `script` (that line's result script,
--         ready to run in the engine; nil when it has to stay with the parsed subset), or nil
function M.find(npc, player, itemId, locals, count)
    local override = findOverride(npc, player, itemId)
    if override then
        return override
    end
    if not index then
        buildIndex()
    end
    local candidates = index[itemId:lower()]
    if not candidates then
        return nil
    end
    local ctx = knowledge.newContext(npc, player, locals, true)
    for _, candidate in ipairs(candidates) do
        local info = candidate.info
        local enough = not candidate.required or not count or count >= candidate.required
        local ok, passes = false, false
        if enough then
            ok, passes = pcall(knowledge.infoPasses, info, ctx)
        end
        if ok and passes then
            local effects = M.parseResultScript(info.resultScript)
            local stageReached = false
            if effects.journal then
                local quest = types.Player.quests(player)[effects.journal.quest]
                stageReached = quest ~= nil and quest.stage >= effects.journal.stage
            end
            if not stageReached and hasEffects(effects) then
                effects.text = info.text
                effects.topic = candidate.record.name
                if M.canRun(info.resultScript) then
                    effects.script = M.stripRemoveItems(info.resultScript, itemId)
                end
                return effects
            end
        end
    end
    return nil
end

-- How many of an item the NPC's matching vanilla handover line takes (e.g. Vodunius Nuccius: 100 gold), so the
-- amount offered can follow the quest instead of the model's guess.
-- @return the required count, or nil if no vanilla line for this NPC takes the item (or the amount is a variable)
function M.requiredCount(npc, player, itemId, locals)
    if not index then
        buildIndex()
    end
    local ctx = knowledge.newContext(npc, player, locals, true)
    for _, candidate in ipairs(index[itemId:lower()] or {}) do
        local ok, passes = pcall(knowledge.infoPasses, candidate.info, ctx)
        if ok and passes then
            local effects = M.parseResultScript(candidate.info.resultScript)
            local stageReached = false
            if effects.journal then
                local quest = types.Player.quests(player)[effects.journal.quest]
                stageReached = quest ~= nil and quest.stage >= effects.journal.stage
            end
            if not stageReached and hasEffects(effects) then
                return candidate.required
            end
        end
    end
    return nil
end

return M
