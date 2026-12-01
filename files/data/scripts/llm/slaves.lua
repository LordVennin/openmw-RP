-- Slaves: vanilla marks them with the Slave class, and each slave pen has its own key to the bracers of everyone
-- held there (key_hlormarenslaves_01 and the like). The vanilla "go free" topic is what names those keys: its
-- question lines carry an Item condition on the key of their place, and its answer lines carry the result script
-- that frees the speaker (slaveStatus to 3, FreedSlavesCounter, disposition). The mod reads the same lines rather
-- than hard-coding them, so a slave obeys the stranger who holds their pen's key, and only that stranger.
-- Whether a slave is freed is remembered by the global script (its own set, kept in the save, plus what the NPC's
-- own slaveStatus variable says, which also catches slaves freed through vanilla's own dialogue window) and is
-- mirrored here from the LLMLocals events.

local core = require('openmw.core')
local types = require('openmw.types')

local knowledge = require('scripts.llm.knowledge')

local M = {}

local SLAVE_CLASS = 'slave'

-- record id -> true, mirrored from the global script's freed set
local freedIds = {}

-- Called by the player script with the freed record ids from each LLMLocals event
function M.syncFreed(ids)
    freedIds = {}
    for _, id in ipairs(ids or {}) do
        freedIds[id:lower()] = true
    end
end

function M.isSlave(npc)
    local ok, record = pcall(types.NPC.record, npc)
    return ok and record ~= nil and record.class ~= nil and record.class:lower() == SLAVE_CLASS
end

function M.isFreed(npc)
    return freedIds[npc.recordId:lower()] == true
end

-- A "go free" line is for this NPC when it names them, or when it is written for their class and for the cell
-- they are in (vanilla writes the pen lines with a player-cell filter, and the player talks to slaves where they
-- stand)
local function isForNpc(info, npc)
    if info.filterActorId then
        return info.filterActorId:lower() == npc.recordId:lower()
    end
    if not info.filterActorClass or info.filterActorClass:lower() ~= SLAVE_CLASS then
        return false
    end
    if not info.filterPlayerCell then
        return true
    end
    local cellName = npc.cell and npc.cell.name or ''
    return cellName:lower():sub(1, #info.filterPlayerCell) == info.filterPlayerCell:lower()
end

-- npc record id -> key item ids. A line names its pen by the cell the NPC stands in, so the keys are learned in the
-- pen and kept, also in the save: a slave led out of the pen still obeys the key after a reload. Morrowind never
-- reuses an NPC record, so the record id is enough. Empty answers are not kept, so they are asked again in the pen.
local keysCache = {}

-- Whether a "go free" question line offers to unlock the bracers. Lines that name a key without offering it
-- (Tel Aruhn's "No, there is no escape. You'll have to talk to the slavemaster.") free no one.
local function offersUnlock(info)
    local script = info.resultScript
    if not script then
        return false
    end
    for rawLine in (script .. '\n'):gmatch('([^\r\n]*)\r?\n') do
        local line = rawLine:lower():gsub('%s*;.*$', ''):gsub('^%s+', '')
        if line:match('^choice[%s,:]') then
            return true
        end
    end
    return false
end

-- The keys that free this NPC: the items the matching "go free" lines ask the player to carry before offering to
-- unlock the bracers. Empty for slaves vanilla never offers a key to (Molag Mar's, Tel Aruhn's).
function M.keysFor(npc)
    local cacheKey = npc.recordId:lower()
    local cached = keysCache[cacheKey]
    if cached then
        return cached
    end
    local keys, seen = {}, {}
    local topic = core.dialogue.topic.records['go free']
    if topic then
        local T = core.dialogue.CONDITION_TYPE
        for _, info in ipairs(topic.infos) do
            if isForNpc(info, npc) and offersUnlock(info) then
                for _, condition in ipairs(info.conditions or {}) do
                    local id = condition.recordId and condition.recordId:lower()
                    if id and condition.type == T.Item and not seen[id] then
                        seen[id] = true
                        keys[#keys + 1] = id
                    end
                end
            end
        end
    end
    if #keys > 0 then
        keysCache[cacheKey] = keys
    end
    return keys
end

-- The learned keys, for the player script's save
function M.savedKeys()
    return keysCache
end

function M.loadKeys(saved)
    keysCache = {}
    for id, keys in pairs(type(saved) == 'table' and saved or {}) do
        if type(keys) == 'table' and #keys > 0 then
            keysCache[id] = keys
        end
    end
end

-- Whether the player carries the key to this slave's bracers, as vanilla's "You have the key" lines test it
function M.holdsKey(player, npc)
    for _, id in ipairs(M.keysFor(npc)) do
        local ok, count = pcall(function()
            return types.Actor.inventory(player):countOf(id)
        end)
        if ok and count and count > 0 then
            return true
        end
    end
    return false
end

-- The vanilla line that frees this NPC: the "go free" answer whose result script sets slaveStatus to 3. A line
-- written for this NPC beats one written for their class. Choice conditions are ignored, as in the lorebook: the
-- freedom line is what the player picks out of the choice the question line opens.
-- @param locals the NPC's mwscript variables, or nil
-- @return the dialogue info, or nil
function M.freedomLine(npc, player, locals)
    local topic = core.dialogue.topic.records['go free']
    if not topic then
        return nil
    end
    local ctx = knowledge.newContext(npc, player, locals, true)
    local byActor, byClass = nil, nil
    for _, info in ipairs(topic.infos) do
        local script = info.resultScript
        if script and script:lower():find('slavestatus%s+to%s+3') and isForNpc(info, npc) then
            local ok, passes = pcall(knowledge.infoPasses, info, ctx)
            if ok and passes then
                if info.filterActorId then
                    byActor = byActor or info
                else
                    byClass = byClass or info
                end
            end
        end
    end
    return byActor or byClass
end

-- What the action checks and the card want to know at once: nil unless this NPC is a slave
function M.status(npc, player)
    if not M.isSlave(npc) then
        return nil
    end
    return { holdsKey = M.holdsKey(player, npc), freed = M.isFreed(npc) }
end

return M
