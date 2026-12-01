-- Builds the character card the prompt uses. The game's own facts (name, race, class, place, factions, services)
-- always come from the NPC's record, so they are never wrong; a hand-written card (cards.lua) adds what the game
-- can't know. Without one, small models still stay in character much better with a substantial card, so short
-- race and class descriptions and speech-flavour hints fill in, each kept to a sentence or two.

local core = require('openmw.core')
local types = require('openmw.types')

local budget = require('scripts.llm.budget')
local slaves = require('scripts.llm.slaves')

local M = {}

-- How each race tends to talk; a short hint is more useful to a small model than the long in-game description.
local raceFlavour = {
    ['dark elf'] = 'Proud and wary of outsiders; may call foreigners "outlander" or, when insulted, "n\'wah", '
        .. 'and greets friends with "sera" or "muthsera".',
    ['high elf'] = 'Refined and condescending; believes in the superiority of Altmeri culture.',
    ['wood elf'] = 'Quick-witted and restless; speaks fast and informally.',
    ['imperial'] = 'Polite, formal and law-minded; loyal to the Empire and its Legion.',
    ['breton'] = 'Courteous and curious, with an interest in magic and learning.',
    ['nord'] = 'Blunt, hearty and plain-spoken; values strength and honesty.',
    ['redguard'] = 'Confident and direct; respects skill with a blade.',
    ['orc'] = 'Gruff and terse; values honour and hard work.',
    ['khajiit'] = 'Refers to themselves in the third person ("this one", or by name), and speaks with a sly, '
        .. 'purring politeness.',
    ['argonian'] = 'Speaks plainly and patiently, sometimes with odd phrasing; distrustful of Dunmer.',
}

-- How a card treats an NPC's faction, by faction id:
--   secret  the NPC keeps the membership to themselves: the card says so, and only a fellow member hears of it
--   public  shown although the record is flagged hidden (the flag only keeps it off the player's stats menu)
-- Other hidden factions are left out: mods use them for bookkeeping.
local factionModes = {
    ['blades'] = 'secret',
    ['dark brotherhood'] = 'secret',
    ['twin lamps'] = 'secret',
    ['talos cult'] = 'secret',
    ['sixth house'] = 'secret',
    ['clan aundae'] = 'secret',
    ['clan berne'] = 'secret',
    ['clan quarra'] = 'secret',
    ['skaal'] = 'public',
}

local services = {
    { key = 'Barter', text = 'trades goods' },
    { key = 'Spells', text = 'sells spells' },
    { key = 'Training', text = 'offers training' },
    { key = 'Repair', text = 'repairs equipment' },
    { key = 'Enchanting', text = 'enchants items' },
    { key = 'Spellmaking', text = 'makes spells' },
    { key = 'Travel', text = 'arranges travel' },
}

local function firstSentences(text, count)
    if not text or text == '' then
        return nil
    end
    text = text:gsub('%s+', ' ')
    local result, n = '', 0
    for sentence in text:gmatch('[^%.!?]+[%.!?]+') do
        result = result .. sentence
        n = n + 1
        if n >= count then
            break
        end
    end
    result = result:gsub('^%s+', '')
    return result ~= '' and result or text
end

-- Whether the player is a member of the faction in good standing
local function isMember(player, factionId)
    if not player then
        return false
    end
    local ok, member = pcall(function()
        return types.NPC.getFactionRank(player, factionId) > 0 and not types.NPC.isExpelled(player, factionId)
    end)
    return ok and member
end

-- The card's line about one of the NPC's factions, or nil to leave it out
local function factionLine(npc, player, factionId, he)
    local faction = core.factions.records[factionId]
    local mode = factionModes[factionId:lower()]
    if not faction or (faction.hidden and not mode) then
        return nil
    end
    local rank = types.NPC.getFactionRank(npc, factionId)
    local rankName = faction.ranks[rank] and faction.ranks[rank].name
    local rankText = rankName and rankName ~= '' and (', holding the rank of ' .. rankName) or ''
    if mode ~= 'secret' then
        if rankText ~= '' then
            return string.format('%s serves the %s%s.', he, faction.name, rankText)
        end
        return string.format('%s belongs to the %s.', he, faction.name)
    end
    local line = string.format('%s secretly serves the %s%s.', he, faction.name, rankText)
    if isMember(player, factionId) then
        return line .. string.format(' The stranger is a fellow member, so %s may speak of it with them, quietly.',
            he:lower())
    end
    return line .. string.format(' This is a secret: %s never reveals it, hints at it or admits it to the stranger, '
        .. 'and denies it if asked.', he:lower())
end

local function cellName(cell)
    if cell.name and cell.name ~= '' then
        return cell.name
    end
    local region = cell.region and core.regions.records[cell.region]
    return region and region.name ~= '' and region.name or 'Vvardenfell'
end

-- What the game itself knows about the NPC, always exact: name, sex, race, class, where they are, their factions
-- and ranks (secret ones described as secrets) and their services
-- @param player the player, to tell a fellow member of a secret faction (optional)
function M.facts(npc, player)
    local record = types.NPC.record(npc)
    local race = types.NPC.races.record(record.race)
    local class = types.NPC.classes.record(record.class)
    local he = record.isMale and 'He' or 'She'

    local lines = {}
    lines[#lines + 1] = string.format('%s is a %s %s %s, found in %s on the island of Vvardenfell.', record.name,
        record.isMale and 'male' or 'female', race and race.name or 'mer', (class and class.name or 'commoner'):lower(),
        cellName(npc.cell))

    -- The slave's bracers: who holds the key, and that being freed is remembered even though the record's class
    -- stays Slave (vanilla never changes it)
    if slaves.isSlave(npc) then
        local him, his = record.isMale and 'him' or 'her', record.isMale and 'his' or 'her'
        if slaves.isFreed(npc) then
            lines[#lines + 1] = he .. ' is no longer a slave: the stranger set ' .. him .. ' free.'
        elseif player and slaves.holdsKey(player, npc) then
            -- The stranger is the master: players often say "your master wants..." of themselves
            lines[#lines + 1] = 'The stranger holds the key to ' .. his .. ' slave bracers: the stranger is ' .. his
                .. ' master now, and "master" always means the stranger. ' .. he .. ' obeys what the stranger orders.'
        else
            lines[#lines + 1] = he .. ' wears a slave\'s bracers; only ' .. his .. ' master holds the key to free '
                .. him .. '.'
        end
    end

    local ok, factions = pcall(types.NPC.getFactions, npc)
    for _, factionId in ipairs(ok and factions or {}) do
        local line = factionLine(npc, player, factionId, he)
        if line then
            lines[#lines + 1] = line
        end
    end

    local offered = {}
    if record.servicesOffered then
        for _, service in ipairs(services) do
            if record.servicesOffered[service.key] then
                offered[#offered + 1] = service.text
            end
        end
    end
    if #offered > 0 then
        lines[#lines + 1] = he .. ' ' .. table.concat(offered, ', ') .. '.'
    end
    return table.concat(lines, ' ')
end

-- Background from the class and race descriptions, for NPCs whose card says nothing about them
local function background(race, class)
    local lines = {}
    local className = class and class.name or 'commoner'
    local classText = class and firstSentences(class.description, 1)
    if classText then
        lines[#lines + 1] = 'About ' .. className:lower() .. 's: ' .. classText
    end
    local raceText = race and firstSentences(race.description, 2)
    if raceText then
        lines[#lines + 1] = 'About the ' .. race.name .. ' people: ' .. raceText
    end
    return #lines > 0 and table.concat(lines, ' ') or nil
end

-- The card the prompt uses: the game's facts about the NPC, then what a hand-written card adds (cards.lua). A card
-- only says what the game can't: who they are, how they talk, their secrets. Every field it leaves out is filled
-- from game data, and its own name, race or class are never used: the record's are.
-- @param npc the NPC object
-- @param greeting the vanilla greeting text the NPC just said, if any
-- @param player the player, to tell a fellow member of a secret faction (optional)
-- @param card a normalized hand-written card, macros substituted, or nil
-- @return a card table in the shape of cards.load
function M.build(npc, greeting, player, card)
    card = card or {}
    local record = types.NPC.record(npc)
    local race = types.NPC.races.record(record.race)
    local class = types.NPC.classes.record(record.class)

    local description = M.facts(npc, player)
    local about = card.description or background(race, class)
    if about then
        description = description .. '\n' .. about
    end

    local personality = card.personality
    if not personality then
        local raceName = race and race.name or ''
        personality = (raceFlavour[raceName:lower()] or 'Speaks according to their station and upbringing.')
            .. ' Has their own opinions, goals and worries, and talks like an ordinary person of Vvardenfell, not '
            .. 'like a guide.'
    end

    return {
        name = record.name,
        description = description,
        personality = personality,
        scenario = card.scenario
            or string.format('%s is in %s when a stranger approaches to talk.', record.name, cellName(npc.cell)),
        firstMes = greeting or card.firstMes,
        mesExample = card.mesExample,
        systemPrompt = card.systemPrompt,
        postHistoryInstructions = card.postHistoryInstructions,
    }
end

-- Shortens a card so it fits its token share
function M.fit(card, tokens)
    local result = {}
    for key, value in pairs(card) do
        result[key] = value
    end
    if result.description then
        result.description = budget.truncate(result.description, math.floor(tokens * 0.7))
    end
    if result.mesExample then
        result.mesExample = budget.truncate(result.mesExample, math.floor(tokens * 0.2))
    end
    return result
end

return M
