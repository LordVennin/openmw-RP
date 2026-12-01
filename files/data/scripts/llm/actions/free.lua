-- Freeing a slave: the player holds the key to their bracers and says the word. The engine runs the vanilla
-- "go free" answer's own result script (openmw.llm.runResultScript), so the freeing is vanilla's, from vanilla's
-- interpreter: the slaveStatus variable, the FreedSlavesCounter the Twin Lamps watch, the NPC's warmer feelings,
-- and anything else that line does (Eleedal-Lei takes back his own key). Afterwards the NPC is no one's slave:
-- they stop obeying the key, and the card says so. Like a real master's word, it needs no confirmation.

local async = require('openmw.async')
local llm = require('openmw.llm')
local types = require('openmw.types')

local handover = require('scripts.llm.handover')
local slaves = require('scripts.llm.slaves')

local M = {}

-- The freeing has happened: let the global script remember it (its freed set, and the parsed effects when the
-- engine could not run the script), then tell the model before the reply
local function settle(game, turn, effects, scriptRan)
    game.globalRequest(turn, 'LLMFree', {
        player = game.player,
        npc = turn.npc,
        effects = effects,
        scriptRan = scriptRan,
    }, function(result)
        local ok, record = pcall(types.NPC.record, turn.npc)
        local him = (not ok or record.isMale) and 'him' or 'her'
        game.happened(turn, string.format('%s is no longer a slave: the stranger has set %s free.', turn.npcName,
            him))
        game.historyEvent(turn.npc, string.format('%s was set free by the stranger.', turn.npcName))
        game.continueTurn(turn)
    end)
end

local function free(game, turn)
    local line = slaves.freedomLine(turn.npc, game.player, game.locals(turn.npc))
    if not line then
        -- No vanilla line frees this NPC: nothing to run, and the stranger hears why
        game.happened(turn, string.format('%s wears no bracer the stranger\'s key can unlock.', turn.npcName))
        return
    end
    local script = line.resultScript
    local effects = handover.parseResultScript(script)
    if not handover.canRun(script) then
        settle(game, turn, effects, false)
        return 'paused'
    end
    llm.runResultScript(turn.npc, script, async:callback(function(ok)
        settle(game, turn, effects, ok)
    end))
    return 'paused'
end

M.intents = {
    {
        name = 'free',
        describe = function(ctx)
            return ctx.playerName .. ' sets ' .. ctx.npcName .. ' free from slavery, declaring them no longer a slave'
        end,
        noneWords = { 'free' },
        available = function(ctx)
            return ctx.slave ~= nil and ctx.slave.holdsKey == true and not ctx.slave.freed
        end,
        run = free,
    },
}

return M
