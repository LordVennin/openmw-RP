-- Joining a faction and advancing in rank through conversation. Vanilla does both through dialogue topics whose lines
-- hold all the rules: "join the Mages Guild" checks expulsion, membership, other Great Houses and the first rank's
-- requirements, then offers its oath as choices and runs PCJoinFaction (with extras like the Legion's cuirass);
-- "Advancement" checks skills, duties, reputation, quest progress and who may promote, then runs PCRaiseRank.
-- So these actions don't reimplement anything: asking to join or advance opens that vanilla topic, exactly as
-- clicking it in the topic list does, and vanilla answers.
--   join     (intent) the NPC recruits for a faction: one of their "join …" topics
--   advance  (intent) the NPC has an answer for "Advancement"

local core = require('openmw.core')
local llm = require('openmw.llm')

local M = {}

M.ADVANCEMENT = 'advancement'

-- Topics named "join …" whose lines run PCJoinFaction, found once: list of { id, name, label }. Joins that are part
-- of a quest under other topic names (the Blades, the Ashlanders' initiation rite) are left to their quests.
local joinTopics = nil

function M.findJoinTopics(records)
    local found = {}
    for _, record in pairs(records) do
        local name = record.name or ''
        if name:lower():find('^join ') then
            for _, info in ipairs(record.infos or {}) do
                if info.resultScript and info.resultScript:lower():find('pcjoinfaction') then
                    -- "join the Mages Guild" -> "Mages Guild", "join House Hlaalu" -> "House Hlaalu"
                    local label = name:gsub('^[Jj]oin%s+', ''):gsub('^[Tt]he%s+', '')
                    found[#found + 1] = { id = record.id, name = name, label = label }
                    break
                end
            end
        end
    end
    table.sort(found, function(a, b)
        return a.label < b.label
    end)
    return found
end

local function allJoinTopics()
    if not joinTopics then
        joinTopics = M.findJoinTopics(core.dialogue.topic.records)
    end
    return joinTopics
end

-- What this NPC can do for the player, by vanilla's actor-known topics: { joinTopics = list, canAdvance = bool }.
-- Only valid while their dialogue is open.
function M.forNpc()
    local ids = { M.ADVANCEMENT }
    for _, topic in ipairs(allJoinTopics()) do
        ids[#ids + 1] = topic.id
    end
    local ok, known = pcall(llm.actorKnowsTopics, ids)
    if not ok then
        print('LLM faction topics: ' .. tostring(known))
        return { joinTopics = {}, canAdvance = false }
    end
    local available = {}
    for _, topic in ipairs(allJoinTopics()) do
        if known[topic.id] then
            available[#available + 1] = topic
        end
    end
    return { joinTopics = available, canAdvance = known[M.ADVANCEMENT] == true }
end

local function labels(ctx)
    local list = {}
    for _, topic in ipairs(ctx.joinTopics) do
        list[#list + 1] = topic.label
    end
    return table.concat(list, ', ')
end

M.intents = {
    {
        name = 'join',
        params = { 'faction' },
        describe = function(ctx)
            return ctx.playerName .. ' asks ' .. ctx.npcName .. ' to join a faction or become a member (' .. labels(ctx)
                .. '). Asking what a faction is or does is none.'
        end,
        noneWords = { 'join' },
        available = function(ctx)
            return ctx.joinTopics ~= nil and #ctx.joinTopics > 0
        end,
        parse = function(ctx, answer)
            for _, topic in ipairs(ctx.joinTopics) do
                if topic.label == answer.faction then
                    return { topic = topic }
                end
            end
            -- With a single faction, the model's choice of name doesn't matter
            if #ctx.joinTopics == 1 then
                return { topic = ctx.joinTopics[1] }
            end
            return nil
        end,
        run = function(game, turn, params)
            game.activateTopic(turn, params.topic.id)
            return 'done'
        end,
    },
    {
        name = 'advance',
        describe = function(ctx)
            return ctx.playerName .. ' asks ' .. ctx.npcName .. ' for a promotion, the next rank, or whether they are '
                .. 'ready to advance.'
        end,
        noneWords = { 'rank' },
        available = function(ctx)
            return ctx.canAdvance == true
        end,
        run = function(game, turn)
            game.activateTopic(turn, M.ADVANCEMENT)
            return 'done'
        end,
    },
}

return M
