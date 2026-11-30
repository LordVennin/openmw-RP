-- Items and gold changing hands. Nothing moves without the player's click:
--   give       (intent) the player hands the NPC something. The player confirms ("Give X" / "Keep it") before the
--              reply; the handover is applied first, with vanilla quest effects and rewards (scripts/llm/handover.lua),
--              so the reply can react to it.
--   give_item  (proposal) the NPC hands the player something in their reply; the player accepts or refuses.
--   take_item  (proposal) the NPC takes one of the player's items in their reply (*grabs the ring*); the reply can't
--              move it, so the player hands it over or keeps it.
-- Only items actually in the giver's inventory and mentioned in the exchange can be named by the model.

local async = require('openmw.async')
local llm = require('openmw.llm')
local types = require('openmw.types')

local handover = require('scripts.llm.handover')
local check = require('scripts.llm.actions.check')

local M = {}

local function itemLabel(name, count)
    return count > 1 and (count .. ' ' .. name) or name
end
M.itemLabel = itemLabel

local numberWords = { 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten', 'twenty', 'thirty',
    'forty', 'fifty', 'sixty', 'seventy', 'eighty', 'ninety', 'hundred', 'thousand' }

-- Whether the player named an amount themselves ("20 gold", "fifty drakes")
function M.namesAmount(text)
    local lower = text:lower()
    if lower:find('%d') then
        return true
    end
    for _, word in ipairs(numberWords) do
        if lower:find('%f[%a]' .. word .. '%f[%A]') then
            return true
        end
    end
    return false
end

-- When the player gives an NPC something a vanilla quest line asks for, use the quest's amount (e.g. Vodunius
-- Nuccius's 100 drakes) instead of the model's guess, as long as the player has that many and didn't name an
-- amount of their own.
local function useQuestAmount(game, turn, transfer, candidates)
    if transfer.transfer ~= check.PLAYER_GIVES or M.namesAmount(turn.userText) then
        return
    end
    local ok, required = pcall(handover.requiredCount, turn.npc, game.player, transfer.item, game.locals(turn.npc))
    if not ok or not required then
        return
    end
    for _, c in ipairs(candidates) do
        if c.id == transfer.item and c.playerCount >= required then
            transfer.count = required
            return
        end
    end
end

-- The rewards a vanilla script gave the player, for the notices and the reply prompt: the script moved them
-- itself, so this only describes what it does.
local function rewardLabels(rewards)
    local labels = {}
    for _, reward in ipairs(rewards or {}) do
        local name = reward.id
        local ok, record = pcall(function()
            return types.Item.record(reward.id)
        end)
        if ok and record and record.name then
            name = record.name
        end
        labels[#labels + 1] = { name = name, count = reward.count }
    end
    return labels
end

-- What an exchange leaves behind once it is settled: the notices, and what the NPC remembers from now on
local function report(game, turn, options, result, effects, done)
    local label = itemLabel(result.name, result.count)
    game.notice(result.transfer == check.PLAYER_GIVES and 'itemRemoved' or 'itemAdded', { item = label })
    -- No journal notice here: the engine shows "Your journal has been updated" itself when an entry is added
    local rewards = {}
    for _, reward in ipairs(result.applied and result.applied.rewards or {}) do
        local rewardLabel = itemLabel(reward.name, reward.count)
        rewards[#rewards + 1] = rewardLabel
        game.notice('itemAdded', { item = rewardLabel })
    end
    local event
    if options.event then
        event = options.event
    elseif effects and effects.note then
        event = effects.note
    elseif result.transfer == check.PLAYER_GIVES then
        event = string.format('The stranger gave %s %s.', turn.npcName, label)
    else
        event = string.format('%s gave the stranger %s.', turn.npcName, label)
    end
    if #rewards > 0 then
        event = event .. string.format(' %s rewarded the stranger with %s.', turn.npcName, table.concat(rewards, ', '))
    end
    game.historyEvent(turn.npc, event)
    done(result, label, rewards, effects)
end

-- Runs the matched vanilla line's result script in the engine, with the NPC as the speaker, and settles the
-- handover once it is over: the script did everything itself when it ran, so the parsed subset is not applied
-- too; when it did not, the global script applies that subset instead. Either way the turn waits for the NPC's
-- fresh script variables, so the reply is written with what the script changed.
local function runResultScript(game, turn, options, result, effects, done)
    llm.runResultScript(turn.npc, result.script, async:callback(function(ok)
        game.globalRequest(turn, 'LLMHandoverDone', {
            player = game.player,
            npc = turn.npc,
            effects = effects,
            scriptRan = ok,
        }, function(finish)
            result.applied = finish.applied
            if ok then
                result.applied.rewards = rewardLabels(effects.rewards)
            end
            report(game, turn, options, result, effects, done)
        end)
    end))
end

-- Moves the item through the global script, with vanilla quest effects when the player gives, then calls
-- done(result, label, rewards, effects) once it has happened (result.ok false if it failed).
-- @param options { event = history event instead of the default, noQuestEffects = true } (optional)
local function applyTransfer(game, turn, transfer, done, options)
    options = options or {}
    local effects = nil
    if transfer.transfer == check.PLAYER_GIVES and not options.noQuestEffects then
        local ok, found = pcall(handover.find, turn.npc, game.player, transfer.item, game.locals(turn.npc),
            transfer.count)
        effects = ok and found or nil
        if not ok then
            print('LLM handover lookup: ' .. tostring(found))
        end
    end
    game.globalRequest(turn, 'LLMApplyTransfer', {
        player = game.player,
        npc = turn.npc,
        transfer = transfer.transfer,
        item = transfer.item,
        count = transfer.count,
        effects = effects,
    }, function(result)
        if not result.ok then
            print('LLM transfer failed: ' .. tostring(result.error))
            done(result)
            return
        end
        -- What changed hands this turn, so the reply isn't told the player still holds it
        turn.moved = turn.moved or {}
        turn.moved[transfer.item] = true
        if result.script then
            runResultScript(game, turn, options, result, effects, done)
            return
        end
        report(game, turn, options, result, effects, done)
    end)
end

M.applyTransfer = applyTransfer

-- Whether giving this item to the NPC is part of a vanilla quest (a handover line in their dialogue)
local function isQuestHandover(game, turn, transfer)
    local ok, found = pcall(handover.find, turn.npc, game.player, transfer.item, game.locals(turn.npc), transfer.count)
    return ok and found ~= nil
end

-- A plain gift: apply it, and tell the model what happened (with vanilla's reaction) before the reply
local function giveNow(game, turn, transfer)
    applyTransfer(game, turn, transfer, function(result, given, rewards, effects)
        if result.ok then
            -- This turn's exchange is settled: no after-reply checks
            turn.settled = true
            game.happened(turn, string.format('The stranger has just handed %s %s.', turn.npcName, given))
            if effects and effects.text then
                game.happened(turn, string.format('In the original story, %s reacts like this: "%s"', turn.npcName,
                    game.expand(effects.text, turn.npc)))
            end
            if #rewards > 0 then
                game.happened(turn, string.format('%s has given the stranger a reward: %s.', turn.npcName,
                    table.concat(rewards, ', ')))
            end
        end
        game.continueTurn(turn)
    end)
end

-- The player hands something over (the give and bribe intents): the player chooses before the reply. Gold with no
-- quest behind it can also be offered as a bribe, so the player decides, not the model: "Give 50 Gold",
-- "Bribe with 50 Gold", "Keep it", with the one the model guessed first.
-- @param asBribe true if the model took the line as a bribe
function M.offer(game, turn, params, asBribe)
    local transfer = params.transfer
    useQuestAmount(game, turn, transfer, params.candidates or {})
    local label = itemLabel(transfer.name or transfer.item, transfer.count)
    local giveOption = { id = 'give', label = game.l10n('giveChoice', { item = label }) }
    local choices = { giveOption }
    if transfer.item == check.GOLD_ID and not isQuestHandover(game, turn, transfer) then
        local bribeOption = { id = 'bribe', label = game.l10n('bribeChoice', { item = label }) }
        choices = asBribe and { bribeOption, giveOption } or { giveOption, bribeOption }
    end
    choices[#choices + 1] = { id = 'no', label = game.l10n('keepChoice') }
    game.choices(turn, 'before', choices, function(choiceId)
        if choiceId == 'give' then
            giveNow(game, turn, transfer)
        elseif choiceId == 'bribe' then
            -- Loaded here: persuade.lua requires this module
            require('scripts.llm.actions.persuade').bribe(game, turn, transfer, label)
        else
            game.happened(turn, string.format('The stranger offered %s %s, but then thought better of it and kept it.',
                turn.npcName, label))
            game.continueTurn(turn)
        end
    end)
    return 'paused'
end

-- The NPC gives, in their reply: the player accepts or refuses
local function accept(game, turn, params)
    local transfer = params.transfer
    local label = itemLabel(transfer.name or transfer.item, transfer.count)
    game.choices(turn, 'after', {
        { id = 'yes', label = game.l10n('acceptChoice', { item = label }) },
        { id = 'no', label = game.l10n('refuseChoice') },
    }, function(choiceId)
        if choiceId ~= 'yes' then
            game.historyEvent(turn.npc, string.format('%s offered the stranger %s, but the stranger refused it.',
                turn.npcName, label))
            game.finishTurn()
            return
        end
        applyTransfer(game, turn, transfer, function()
            game.finishTurn()
        end)
    end)
end

-- The NPC takes or accepts one of the player's items in their reply ("*he grabs the ring*"): the reply can't move
-- it, so the player decides. Handing it over is a normal handover, vanilla quest effects included; keeping it is
-- remembered, so the next reply knows the player still has it.
local function take(game, turn, params)
    local transfer = params.transfer
    useQuestAmount(game, turn, transfer, params.candidates or {})
    local label = itemLabel(transfer.name or transfer.item, transfer.count)
    game.choices(turn, 'after', {
        { id = 'yes', label = game.l10n('handOverChoice', { item = label }) },
        { id = 'no', label = game.l10n('keepChoice') },
    }, function(choiceId)
        if choiceId ~= 'yes' then
            game.historyEvent(turn.npc, string.format('%s reached for %s, but the stranger kept it. %s does not have it.',
                turn.npcName, label, turn.npcName))
            game.finishTurn()
            return
        end
        applyTransfer(game, turn, transfer, function()
            game.finishTurn()
        end)
    end)
end

M.intents = {
    {
        name = 'give',
        params = { 'item', 'count' },
        describe = function(ctx)
            return ctx.playerName .. ' hands one of their items or gold to ' .. ctx.npcName .. ' now ("here, take it", '
                .. '"have some gold", "here is the money you asked for", "it\'s yours"), including paying a price or a '
                .. 'debt, and giving back something ' .. ctx.npcName .. ' lost, even when asked as a question ("It\'s '
                .. 'yours, isn\'t it?"). The item may have been named earlier in the conversation. Only showing it or '
                .. 'asking about it is none. Gold handed over to buy favour, help or silence is bribe, not give.'
        end,
        available = function(ctx)
            return #ctx.candidates > 0
        end,
        parse = function(ctx, answer)
            local transfer = check.transfer(answer, ctx.candidates, check.PLAYER_GIVES)
            return transfer and { transfer = transfer, candidates = ctx.candidates } or nil
        end,
        run = function(game, turn, params)
            return M.offer(game, turn, params, false)
        end,
    },
}

M.proposals = {
    {
        name = 'give_item',
        params = { 'item', 'count' },
        describe = function(ctx)
            return ctx.npcName .. ' gives one of their own items or gold to ' .. ctx.playerName .. ' now, for example '
                .. 'paying ' .. ctx.playerName .. ' or handing over a reward. ' .. ctx.playerName .. ' giving something, '
                .. ctx.npcName .. ' holding out a hand to receive, asking for money, saying they have none, promises '
                .. 'and refusals do not count.'
        end,
        available = function(ctx)
            return check.anyCarried(ctx.candidates, 'npcCount')
        end,
        parse = function(ctx, answer)
            local transfer = check.transfer(answer, ctx.candidates, check.NPC_GIVES)
            return transfer and { transfer = transfer } or nil
        end,
        run = accept,
    },
    {
        name = 'take_item',
        params = { 'item', 'count' },
        describe = function(ctx)
            return ctx.npcName .. ' takes, grabs or accepts one of ' .. ctx.playerName .. '\'s items or gold now, as if '
                .. 'it changed hands (*takes the ring*, *snatches the purse*, "I\'ll keep this, thank you"). Only items '
                .. ctx.playerName .. ' carries count. Asking for something, holding out a hand, refusing it, and '
                .. ctx.npcName .. ' giving something do not count.'
        end,
        available = function(ctx)
            return check.anyCarried(ctx.candidates, 'playerCount')
        end,
        parse = function(ctx, answer)
            local transfer = check.transfer(answer, ctx.candidates, check.PLAYER_GIVES)
            return transfer and { transfer = transfer, candidates = ctx.candidates } or nil
        end,
        run = take,
    },
}

return M
