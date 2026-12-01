-- Whether an ordered theft is noticed. Pickpocketing is ported from MWMechanics::Pickpocket
-- (apps/openmw/mwmechanics/pickpocket.cpp), with the ordered NPC in the thief's place. Vanilla's sneak check for
-- other witnesses isn't open to Lua, so `noticed` approximates it. Pure functions: callers pass stats, GMSTs and the
-- dice roll.

local M = {}

-- Vanilla values from Morrowind.esm, used when a GMST can't be read
M.DEFAULT_GMST = {
    iPickMinChance = 5,
    iPickMaxChance = 75,
    fPickPocketMod = 0.3,
    fFatigueBase = 1.25,
    fFatigueMult = 0.5,
}

-- CreatureStats::getFatigueTerm
local function fatigueTerm(stats, g)
    local max = stats.fatigueMax or 0
    local normalised = math.floor(max) == 0 and 1 or math.max(0, (stats.fatigueCurrent or 0) / max)
    return g.fFatigueBase - g.fFatigueMult * (1 - normalised)
end

-- Pickpocket::getChanceModifier
-- @param stats { agility, luck, sneak, fatigueCurrent, fatigueMax }
function M.chanceModifier(stats, add, g)
    return ((add or 0) + 0.2 * stats.agility + 0.1 * stats.luck + stats.sneak) * fatigueTerm(stats, g)
end

-- The highest roll (0-99) at which Pickpocket::pick still goes unnoticed: the chance of success is this + 1 in 100
-- @param thief, victim stats as for chanceModifier
-- @param value the stolen stack's value
function M.threshold(thief, victim, value, gmst)
    local g = gmst or M.DEFAULT_GMST
    local valueTerm = 10 * g.fPickPocketMod * value
    local x = M.chanceModifier(thief, 0, g)
    local y = M.chanceModifier(victim, valueTerm, g)
    local t = 2 * x - y
    local minimum = thief.sneak / g.iPickMinChance
    -- C++ int() truncates toward zero
    local function trunc(v)
        return v >= 0 and math.floor(v) or math.ceil(v)
    end
    if t < minimum then
        return trunc(minimum)
    end
    return trunc(math.min(g.iPickMaxChance, t))
end

-- Which of a victim's things gives the thief the best chance: the highest threshold; between equal chances the most
-- valuable; worthless things only if nothing else is there
-- @param items list of { value, ... }
-- @return the chosen entry, or nil if the list is empty
function M.easiest(thief, victim, items, gmst)
    local best, bestThreshold
    for _, item in ipairs(items) do
        local threshold = M.threshold(thief, victim, item.value, gmst)
        local better
        if not best then
            better = true
        elseif (item.value > 0) ~= (best.value > 0) then
            better = item.value > 0
        elseif threshold ~= bestThreshold then
            better = threshold > bestThreshold
        else
            better = item.value > best.value
        end
        if better then
            best, bestThreshold = item, threshold
        end
    end
    return best
end

-- Pickpocket::pick: whether the victim notices the thief taking `value` worth of their things
-- @param thief, victim stats as for chanceModifier
-- @param value the stolen stack's value
-- @param roll 0-99
function M.detected(thief, victim, value, roll, gmst)
    return roll > M.threshold(thief, victim, value, gmst)
end

-- Whether a witness with a clear line of sight notices the act: Sneak makes it likelier to go unnoticed, and much
-- likelier behind the witness's back
-- @param sneak the acting NPC's Sneak skill
-- @param facingAway whether the witness faces away from them
-- @param roll 0-99
function M.noticed(sneak, facingAway, roll)
    local unnoticed = math.min(90, math.max(0, sneak) / 2 + (facingAway and 40 or 0))
    return roll >= unnoticed
end

return M
