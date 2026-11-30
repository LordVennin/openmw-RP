-- What happened around the player lately (fights and deaths, reported by scripts/llm/actor.lua), and the
-- [Recently nearby] note that tells an NPC about what happened near them. No OpenMW APIs are used here except
-- through `when`, so this module can be tested outside the game.

local when = require('scripts.llm.when')

local M = {}

local MAX_KEPT = 40
local KEEP_SECONDS = 7 * 24 * 3600 -- game time
-- How far from the NPC an outdoor event can be, in game units (two exterior cells); indoors, only the same cell
M.NEAR = 2 * 8192
M.SHOWN = 5
M.SHOW_SECONDS = 3 * 24 * 3600

local function same(a, b)
    if not a or not b then
        return false
    end
    if a.player or b.player then
        return a.player == b.player
    end
    return a.id ~= nil and a.id == b.id
end

-- Whether an NPC or the player is involved: fights among creatures are left out
local function matters(event)
    local function person(who)
        return who and (who.player or not who.creature)
    end
    return person(event.actor) or person(event.target)
end

-- Adds an event from actor.lua to `list` (oldest first), dropping old ones. A kill replaces the report of the same
-- attacker attacking the same victim, so a fight that ends in a death is one line.
function M.add(list, event, now)
    if not matters(event) then
        return
    end
    if event.kind == 'killed' then
        for i = #list, 1, -1 do
            local other = list[i]
            if other.kind == 'attacked' and same(other.actor, event.actor) and same(other.target, event.target) then
                table.remove(list, i)
                break
            end
        end
    end
    list[#list + 1] = event
    while #list > MAX_KEPT or (list[1] and now - list[1].time > KEEP_SECONDS) do
        table.remove(list, 1)
    end
end

local function article(word)
    return (word:match('^[AEIOUaeiou]') and 'an ' or 'a ') .. word
end

local function nameOf(who)
    if who.player then
        return 'the stranger'
    end
    return who.creature and article(who.name) or who.name
end

local function line(event)
    local target = nameOf(event.target)
    if event.kind == 'killed' then
        return nameOf(event.actor) .. ' killed ' .. target
    elseif event.kind == 'attacked' then
        return nameOf(event.actor) .. ' attacked ' .. target
    end
    return (target:gsub('^%l', string.upper)) .. ' died'
end

local function isNear(event, place)
    if event.cell and event.cell == place.cell then
        return true
    end
    if not (event.exterior and place.exterior) then
        return false
    end
    local dx, dy = event.x - place.x, event.y - place.y
    return dx * dx + dy * dy <= M.NEAR * M.NEAR
end

-- [Recently nearby] note for an NPC, or nil
-- @param list the events, oldest first
-- @param npcName the NPC's name
-- @param place { cell = cell id, exterior = boolean, x, y } where the NPC is
-- @param now the game time
function M.note(list, npcName, place, now)
    local lines = {}
    for i = #list, 1, -1 do
        local event = list[i]
        if now - event.time > M.SHOW_SECONDS then
            break
        end
        if isNear(event, place) then
            table.insert(lines, 1, '- ' .. when.ago(event.time, now) .. ': ' .. line(event) .. '.')
            if #lines >= M.SHOWN then
                break
            end
        end
    end
    if #lines == 0 then
        return nil
    end
    return '[Recently nearby]\nWhat happened near here lately. ' .. npcName .. ' may have seen it or heard about '
        .. 'it, and reacts as a person of this place would.\n' .. table.concat(lines, '\n')
end

return M
