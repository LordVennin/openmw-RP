-- Lorebook in SillyTavern's World Info format: every llm/lore/*.json file in any data folder is loaded, so mods
-- can add lore and files can be edited in SillyTavern's World Info editor.
--
-- Choosing what goes in, with a small budget:
-- - Scored, not just ordered. An entry is scored by where its key was found: the player's line counts most, then
--   the NPC's last line, then older turns (fading with age, so an entry stays in for a few turns after it was
--   named and "how long does that take?" still knows the place), then the current place and region. `order`
--   only breaks ties.
-- - Two lengths. An entry's `extensions.summary` is a one-line version. Entries named in the conversation's last
--   exchange go in in full; background ones (the current place, older turns, entries named inside other entries)
--   go in as their summary, so several cost what one full entry did. Without a summary, the content is used.
-- - Who knows it. `extensions.knownBy` limits the full content to NPCs with one of the listed factions, races,
--   classes, regions or cells (e.g. Telvanni politics); others only get the summary, as common knowledge, or
--   nothing if there is none.
-- - Secondary keys, as SillyTavern's `selective` + `selectiveLogic` (0 AND ANY, 1 NOT ALL, 2 NOT ANY, 3 AND ALL),
--   checked against everything scanned: "Vivec" with "city" or "canton" is the city, without them the god.
-- - One level of recursion: keys named in the full entries that went in add those entries' summaries (two at
--   most, by order). Broad entries (Vvardenfell, the Empire) should set excludeRecursion, or every entry pulls
--   them in.
--   SillyTavern's `preventRecursion` (this entry's text names no others) and `excludeRecursion` (others' text
--   doesn't bring this one) are honoured; a town entry listing its strider stops sets preventRecursion.
-- - Constant entries always go in, in full.
-- Keys match whole words, any case.

local vfs = require('openmw.vfs')

local budget = require('scripts.llm.budget')
local json = require('scripts.llm.json')

local M = {}

-- Scores of the places a key can be found in (see M.scan)
M.WEIGHTS = { player = 10, npc = 7, place = 3, recursion = 1 }
-- An entry scoring at least this goes in full; below, its summary
local FULL_SCORE = 6
-- Older turns, newest first: the exchange before the last one, and the one before that
local EARLIER_WEIGHTS = { 5, 4, 3, 2 }
-- At most this many entries come in by recursion
local MAX_RECURSION = 2

-- The player asking about where they are: the current place's entries go in full
local herePatterns = {
    '%f[%a]this town%f[%A]', '%f[%a]this village%f[%A]', '%f[%a]this city%f[%A]', '%f[%a]this place%f[%A]',
    '%f[%a]around here%f[%A]', '%f[%a]this area%f[%A]', '%f[%a]this region%f[%A]', '%f[%a]where am i%f[%A]',
    '%f[%a]where are we%f[%A]', '%f[%a]what is here%f[%A]', '%f[%a]what\'s here%f[%A]', '%f[%a]live here%f[%A]',
}

local entries = nil

local function escapePattern(s)
    return (s:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%0'))
end

local function readFile(path)
    local file = vfs.open(path)
    if not file then
        return nil
    end
    local content = file:read('*a')
    file:close()
    return content
end

local function keyList(raw)
    local keys = {}
    for _, key in ipairs(type(raw) == 'table' and raw or {}) do
        if type(key) == 'string' and key:find('%S') then
            keys[#keys + 1] = key:lower()
        end
    end
    return keys
end

-- knownBy: { factions = {...}, races = {...}, classes = {...}, regions = {...}, cells = {...} }, ids or names,
-- any case; cells match by prefix, so "Sadrith Mora" covers its interiors
local function knownByList(raw)
    if type(raw) ~= 'table' then
        return nil
    end
    local list = {}
    local any = false
    for _, field in ipairs({ 'factions', 'races', 'classes', 'regions', 'cells' }) do
        local values = keyList(raw[field])
        if #values > 0 then
            list[field] = values
            any = true
        end
    end
    return any and list or nil
end

local function oneLine(text)
    return (text:gsub('%s+', ' '):gsub('^ ', ''):gsub(' $', ''))
end

-- Normalizes one World Info entry; returns nil for disabled or empty ones
local function normalize(raw, source)
    if type(raw) ~= 'table' or raw.disable or type(raw.content) ~= 'string' or not raw.content:find('%S') then
        return nil
    end
    local keys = keyList(raw.key)
    if #keys == 0 and not raw.constant then
        return nil
    end
    local ext = type(raw.extensions) == 'table' and raw.extensions or {}
    local summary = type(ext.summary) == 'string' and ext.summary:find('%S') and oneLine(ext.summary) or nil
    local secondary = keyList(raw.keysecondary)
    return {
        keys = keys,
        secondary = (raw.selective and #secondary > 0) and secondary or nil,
        logic = tonumber(raw.selectiveLogic) or 0,
        content = oneLine(raw.content),
        summary = summary,
        knownBy = knownByList(ext.knownBy),
        constant = raw.constant == true,
        preventRecursion = raw.preventRecursion == true,
        excludeRecursion = raw.excludeRecursion == true,
        order = tonumber(raw.order) or 100,
        name = raw.comment or keys[1] or source,
    }
end

function M.load()
    entries = {}
    for path in vfs.pathsWithPrefix('llm/lore') do
        if path:lower():match('%.json$') then
            local content = readFile(path)
            local ok, data = pcall(json.decode, content or '')
            if ok and type(data) == 'table' and type(data.entries) == 'table' then
                for _, raw in pairs(data.entries) do
                    local entry = normalize(raw, path)
                    if entry then
                        entries[#entries + 1] = entry
                    end
                end
            else
                print('LLM: could not parse lorebook ' .. path .. ': ' .. tostring(data))
            end
        end
    end
    table.sort(entries, function(a, b)
        if a.order ~= b.order then
            return a.order > b.order
        end
        return a.name < b.name
    end)
    return entries
end

local function mentions(text, key)
    return text:find('%f[%w]' .. escapePattern(key) .. '%f[%W]') ~= nil
end

local function mentionsAny(text, keys)
    for _, key in ipairs(keys) do
        if mentions(text, key) then
            return true
        end
    end
    return false
end

-- SillyTavern's secondary key logic, against everything scanned
local function secondaryPasses(entry, all)
    if not entry.secondary then
        return true
    end
    local found = 0
    for _, key in ipairs(entry.secondary) do
        if mentions(all, key) then
            found = found + 1
        end
    end
    if entry.logic == 1 then -- NOT ALL
        return found < #entry.secondary
    elseif entry.logic == 2 then -- NOT ANY
        return found == 0
    elseif entry.logic == 3 then -- AND ALL
        return found == #entry.secondary
    end
    return found > 0 -- AND ANY
end

local function inList(list, value)
    if not list or not value or value == '' then
        return false
    end
    value = value:lower()
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

-- Whether the NPC described by `knower` may know the entry's full content
local function knows(entry, knower)
    local rule = entry.knownBy
    if not rule then
        return true
    end
    if not knower then
        return false
    end
    for _, faction in ipairs(knower.factions or {}) do
        if inList(rule.factions, faction) then
            return true
        end
    end
    if inList(rule.races, knower.race) or inList(rule.races, knower.raceName)
        or inList(rule.classes, knower.class) or inList(rule.classes, knower.className)
        or inList(rule.regions, knower.region) or inList(rule.regions, knower.regionName) then
        return true
    end
    local cell = (knower.cell or ''):lower()
    for _, prefix in ipairs(rule.cells or {}) do
        if cell:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

-- The texts to look for keys in, with their weights.
-- @param userText the player's line
-- @param npcLine the NPC's last line (or greeting)
-- @param earlier older turn texts, newest first, not counting the two above
-- @param place the current cell and region names
function M.scan(userText, npcLine, earlier, place)
    local list = {
        { text = userText or '', weight = M.WEIGHTS.player },
        { text = npcLine or '', weight = M.WEIGHTS.npc },
    }
    local here = false
    local lowerUser = (userText or ''):lower()
    for _, pattern in ipairs(herePatterns) do
        if lowerUser:find(pattern) then
            here = true
            break
        end
    end
    for i, text in ipairs(earlier or {}) do
        -- Two turns (the player's and the NPC's) per exchange
        local weight = EARLIER_WEIGHTS[math.floor((i + 1) / 2)]
        if not weight then
            break
        end
        list[#list + 1] = { text = text or '', weight = weight }
    end
    list[#list + 1] = { text = place or '', weight = here and FULL_SCORE + 1 or M.WEIGHTS.place }
    return list
end

-- Scores every entry against the scanned texts; returns the triggered ones, best first
local function score(scanList, all)
    local hits = {}
    for _, entry in ipairs(entries) do
        local best = entry.constant and 1000 or 0
        if not entry.constant then
            for _, source in ipairs(scanList) do
                if source.weight > best and mentionsAny(source.text, entry.keys) then
                    best = source.weight
                end
            end
        end
        if best > 0 and secondaryPasses(entry, all) then
            hits[#hits + 1] = { entry = entry, score = best }
        end
    end
    -- Stable: entries are already sorted by order, then name
    for i, hit in ipairs(hits) do
        hit.index = i
    end
    table.sort(hits, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        return a.index < b.index
    end)
    return hits
end

-- The text an entry would add at this score, and whether it is the full content
local function textFor(entry, hitScore, knower)
    local full = knows(entry, knower)
    if full and (entry.constant or hitScore >= FULL_SCORE or not entry.summary) then
        return entry.content, true
    end
    if entry.summary then
        return entry.summary, false
    end
    return nil
end

-- @param scanList from M.scan (plain strings are also accepted, scored as the player's line)
-- @param limits table from budget.fromContextSize
-- @param knower optional { factions = {ids}, race, raceName, class, className, region, regionName, cell }, from
--   M.knower; without it, entries with knownBy only give their summary
-- @return the "[Lore]" note, or nil
function M.build(scanList, limits, knower)
    if not entries then
        M.load()
    end
    local list = {}
    for _, source in ipairs(scanList) do
        if type(source) == 'string' then
            list[#list + 1] = { text = source:lower(), weight = M.WEIGHTS.player }
        else
            list[#list + 1] = { text = (source.text or ''):lower(), weight = source.weight or M.WEIGHTS.player }
        end
    end
    local texts = {}
    for _, source in ipairs(list) do
        texts[#texts + 1] = source.text
    end
    local all = table.concat(texts, '\n')

    local parts, used, fullCount = {}, 0, 0
    local taken = {}
    local maxFull = limits.maxLoreEntries
    local maxParts = limits.maxLoreEntries + 3
    local function add(entry, hitScore)
        if #parts >= maxParts or taken[entry] then
            return false
        end
        local text, full = textFor(entry, hitScore, knower)
        if full and not entry.constant and fullCount >= maxFull then
            -- Out of room for full entries: the summary still fits the idea
            text, full = entry.summary, false
        end
        if text and used + budget.estimateTokens(text) > limits.loreTokens and full and entry.summary then
            text, full = entry.summary, false
        end
        if not text or used + budget.estimateTokens(text) > limits.loreTokens then
            return false
        end
        parts[#parts + 1] = '- ' .. text
        used = used + budget.estimateTokens(text)
        taken[entry] = true
        if full and not entry.constant then
            fullCount = fullCount + 1
        end
        return full
    end

    local fullTexts = {}
    for _, hit in ipairs(score(list, all)) do
        if add(hit.entry, hit.score) and not hit.entry.preventRecursion then
            fullTexts[#fullTexts + 1] = hit.entry.content:lower()
        end
    end
    -- One level of recursion: entries named in the full ones, as summaries
    if #fullTexts > 0 then
        local named = score({ { text = table.concat(fullTexts, '\n'), weight = M.WEIGHTS.recursion } }, all)
        local added = 0
        for _, hit in ipairs(named) do
            if added >= MAX_RECURSION then
                break
            end
            if hit.entry.summary and not hit.entry.constant and not hit.entry.excludeRecursion then
                local before = #parts
                add(hit.entry, hit.score)
                if #parts > before then
                    added = added + 1
                end
            end
        end
    end
    if #parts == 0 then
        return nil
    end
    return '[Lore]\n' .. table.concat(parts, '\n')
end

-- Who the NPC is, for knownBy: faction ids, race, class, region and cell
function M.knower(npc, types, regions)
    local record = types.NPC.record(npc)
    local knower = { factions = {}, race = record.race, class = record.class }
    local okRace, race = pcall(types.NPC.races.record, record.race)
    knower.raceName = okRace and race and race.name or nil
    local okClass, class = pcall(types.NPC.classes.record, record.class)
    knower.className = okClass and class and class.name or nil
    local ok, factions = pcall(types.NPC.getFactions, npc)
    for _, id in ipairs(ok and factions or {}) do
        -- Expelled members keep what they learned
        knower.factions[#knower.factions + 1] = id
    end
    local cell = npc.cell
    if cell then
        knower.cell = cell.name
        if cell.region then
            knower.region = cell.region
            local region = regions and regions.records[cell.region]
            knower.regionName = region and region.name or nil
        end
    end
    return knower
end

return M
