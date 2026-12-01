-- Orders: asking a follower, a slave whose key the player holds, or an admirer to attack someone nearby or to steal
-- something for the player. scripts/llm/orders.lua decides whether they agree; the reply comes first, then the player
-- confirms with "Send X" / "Never mind". The order is carried out when the dialogue window closes
-- (scripts/llm/npc.lua on the NPC, scripts/llm/global.lua for the items and the crimes).

local orders = require('scripts.llm.orders')

local M = {}

local function find(list, id)
    for _, c in ipairs(list or {}) do
        if c.id == id then
            return c
        end
    end
    return nil
end

local function happenedLine(decision, npcName, otherName)
    local line = orders.REASONS[decision.reason] or orders.REASONS.unwilling
    return string.format(line, npcName, otherName or 'them')
end

-- @param kind orders.ATTACK or orders.STEAL
-- @param candidate the target (attack) or the loot (steal) the player named
local function order(game, turn, kind, candidate)
    local ok, decision = pcall(orders.decideFor, kind, turn.npc, game.player, candidate,
        game.followerState(turn.npc), game.followerIds())
    if not ok then
        print('LLM order decision: ' .. tostring(decision))
        return
    end
    local otherName = kind == orders.ATTACK and candidate.name or (candidate.owner and orders.nameOf(candidate.owner))
    game.happened(turn, happenedLine(decision, turn.npcName, otherName))
    if not decision.agrees then
        return
    end
    local what
    if kind == orders.ATTACK then
        what = 'attack ' .. candidate.name
    else
        -- Nobody owns it: fetching it is no theft
        local verb = (candidate.ownerId or candidate.ownerFaction) and 'steal' or 'fetch'
        if candidate.pick then
            -- Their pockets as a whole: what exactly is decided there
            what = 'steal ' .. candidate.name
        else
            what = verb .. ' the ' .. candidate.name .. ' (' .. candidate.where .. ')'
        end
    end
    game.happened(turn, string.format('%s will %s once the stranger lets them go; it has not happened yet.',
        turn.npcName, what))
    game.choices(turn, 'after', {
        { id = 'yes', label = game.l10n('orderChoice', { name = turn.npcName }) },
        { id = 'no', label = game.l10n('neverMindChoice') },
    }, function(choiceId)
        if choiceId == 'yes' then
            game.queueOrder({
                kind = kind,
                npc = turn.npc,
                npcName = turn.npcName,
                target = kind == orders.ATTACK and candidate.object or nil,
                targetName = kind == orders.ATTACK and candidate.name or nil,
                creature = kind == orders.ATTACK and candidate.creature or nil,
                -- The owner goes too: the global script reports a theft only of what someone owns
                loot = kind == orders.STEAL and {
                    recordId = candidate.recordId,
                    name = candidate.name,
                    source = candidate.source,
                    object = candidate.object,
                    where = candidate.where,
                    owner = candidate.owner,
                    ownerId = candidate.ownerId,
                    ownerFaction = candidate.ownerFaction,
                    -- Their pockets as a whole: the thief picks the thing they are likeliest to get away with
                    pick = candidate.pick,
                    kind = candidate.kind,
                    personName = candidate.personName,
                } or nil,
            })
            game.notice('orderNotice', { name = turn.npcName })
            game.historyEvent(turn.npc, string.format('The stranger told %s to %s, and %s agreed.', turn.npcName, what,
                turn.npcName))
        else
            game.historyEvent(turn.npc, string.format('%s agreed to %s for the stranger, but the stranger called it off.',
                turn.npcName, what))
        end
        game.finishTurn()
    end)
end

M.intents = {
    {
        name = 'attack',
        params = { 'target' },
        describe = function(ctx)
            return ctx.playerName .. ' asks or orders ' .. ctx.npcName .. ' to attack, kill, hurt or fight one of the '
                .. 'people or creatures nearby. Threatening ' .. ctx.npcName .. ' themselves, or only talking about '
                .. 'someone, is none.'
        end,
        noneWords = { 'kill', 'attack' },
        available = function(ctx)
            return ctx.orderable == true and #(ctx.targets or {}) > 0
        end,
        parse = function(ctx, answer)
            local target = find(ctx.targets, answer.target)
            return target and { target = target } or nil
        end,
        run = function(game, turn, params)
            order(game, turn, orders.ATTACK, params.target)
        end,
    },
    {
        name = 'steal',
        params = { 'loot' },
        describe = function(ctx)
            return ctx.playerName .. ' asks or orders ' .. ctx.npcName .. ' to steal, take, grab, pick up, fetch or '
                .. 'pickpocket one of the things nearby for them. Asking ' .. ctx.npcName .. ' to hand over their own '
                .. 'things is none.'
        end,
        noneWords = { 'take', 'steal', 'get' },
        available = function(ctx)
            return ctx.orderable == true and #(ctx.loot or {}) > 0
        end,
        parse = function(ctx, answer)
            local loot = find(ctx.loot, answer.loot)
            return loot and { loot = loot } or nil
        end,
        run = function(game, turn, params)
            order(game, turn, orders.STEAL, params.loot)
        end,
    },
}

return M
