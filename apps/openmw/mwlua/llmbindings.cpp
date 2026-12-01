#include "llmbindings.hpp"

#include <algorithm>
#include <chrono>
#include <stdexcept>
#include <string>
#include <string_view>
#include <tuple>

#include <components/esm3/loaddial.hpp>
#include <components/interpreter/defines.hpp>
#include <components/lua/asyncpackage.hpp>
#include <components/lua/luastate.hpp>
#include <components/settings/values.hpp>

#include "../mwbase/dialoguemanager.hpp"
#include "../mwbase/environment.hpp"
#include "../mwdialogue/filter.hpp"
#include "../mwmechanics/actorutil.hpp"
#include "../mwmechanics/creaturestats.hpp"
#include "../mwmechanics/npcstats.hpp"
#include "../mwscript/interpretercontext.hpp"
#include "../mwworld/class.hpp"
#include "../mwworld/esmstore.hpp"
#include "../mwworld/inventorystore.hpp"
#include "../mwbase/windowmanager.hpp"
#include "../mwgui/dialogue.hpp"
#include "../mwgui/mode.hpp"

#include "context.hpp"
#include "luamanagerimp.hpp"
#include "object.hpp"

namespace MWLua
{
    namespace
    {
        constexpr double sDefaultTimeoutSeconds = 120;
        constexpr double sMinTimeoutSeconds = 1;
        constexpr double sMaxTimeoutSeconds = 600;

        LlmClient::Endpoint parseEndpoint(std::string_view name)
        {
            if (name == "chat")
                return LlmClient::Endpoint::ChatCompletions;
            if (name == "completion")
                return LlmClient::Endpoint::Completion;
            throw std::runtime_error("Unknown LLM endpoint '" + std::string(name) + "', expected 'chat' or 'completion'");
        }
    }

    sol::table initLlmPackage(const Context& context)
    {
        sol::state_view lua = context.sol();
        sol::table api(lua, sol::create);
        api["ping"] = []() -> std::string { return "pong"; };

        // The Lua state comes in as sol::this_state: a captured sol::state_view would hold a registry reference that is
        // released while Lua closes at exit, which crashes
        api["request"] = [context](sol::this_state state, std::string body, const sol::table& callback,
                             const sol::optional<sol::table>& options) -> std::tuple<sol::object, sol::object> {
            double timeout = sDefaultTimeoutSeconds;
            LlmClient::Endpoint endpoint = LlmClient::Endpoint::ChatCompletions;
            // stream = async:callback(function(payloads) ... end): read the reply as server-sent events
            std::optional<LuaUtil::Callback> onChunk;
            if (options.has_value())
            {
                timeout = options->get_or("timeout", sDefaultTimeoutSeconds);
                if (sol::optional<std::string_view> name = (*options)["endpoint"])
                    endpoint = parseEndpoint(*name);
                if (sol::optional<sol::table> stream = (*options)["stream"])
                    onChunk = LuaUtil::Callback::fromLua(*stream);
            }
            timeout = std::clamp(timeout, sMinTimeoutSeconds, sMaxTimeoutSeconds);

            std::optional<int> id = context.mLuaManager->llmClient().request(endpoint, std::move(body),
                LuaUtil::Callback::fromLua(callback), std::chrono::seconds(static_cast<int>(timeout)), std::move(onChunk));
            if (!id.has_value())
                return { sol::nil, sol::make_object(state, "too many pending requests") };
            return { sol::make_object(state, *id), sol::nil };
        };

        api["cancel"] = [context](int id) { return context.mLuaManager->llmClient().cancel(id); };

        api["serverStatus"] = [context](sol::this_state state) {
            sol::table result(state, sol::create);
            const LlmServer* server = context.mLuaManager->llmServer();
            if (server == nullptr)
            {
                result["state"] = "disabled";
                result["contextSize"] = Settings::llm().mContextSize.get();
                return result;
            }
            LlmServer::Status status = server->status();
            result["state"] = LlmServer::stateName(status.mState);
            result["contextSize"] = status.mContextSize;
            if (!status.mModel.empty())
                result["model"] = std::move(status.mModel);
            if (!status.mDevice.empty())
                result["device"] = std::move(status.mDevice);
            if (!status.mError.empty())
                result["error"] = std::move(status.mError);
            // The remote server, for hints; as written in the setting if it could not be parsed
            const std::string& url = Settings::llm().mServerUrl;
            if (url.find_first_not_of(" \t") != std::string::npos)
            {
                const LLM::ServerAddress address = server->address();
                result["address"] = address.mHost != "127.0.0.1" ? address.origin() + address.mBasePath : url;
            }
            return result;
        };

        // Seconds to wait for a reply ([LLM] reply timeout) and for a check ([LLM] check timeout)
        api["timeouts"] = [](sol::this_state state) {
            sol::table result(state, sol::create);
            result["reply"] = Settings::llm().mReplyTimeout.get();
            result["check"] = Settings::llm().mCheckTimeout.get();
            return result;
        };

        // Dialogue window integration. GUI changes are queued to run on the main thread.
        api["setDialogueInput"] = [context](const sol::table& options) {
            const bool visible = options.get_or("visible", true);
            const bool enabled = options.get_or("enabled", true);
            std::string hint = options.get_or<std::string>("hint", {});
            std::string recallLabel = options.get_or<std::string>("recallLabel", {});
            context.mLuaManager->addAction(
                [visible, enabled, hint = std::move(hint), recallLabel = std::move(recallLabel)] {
                    MWBase::Environment::get().getWindowManager()->getDialogueWindow()->setTextInput(
                        visible, enabled, hint, recallLabel);
                },
                "setDialogueInputAction");
        };

        api["setDialogueChoices"] = [context](const sol::optional<sol::table>& list) {
            std::vector<std::pair<std::string, std::string>> choices;
            if (list.has_value())
            {
                for (size_t i = 1; i <= list->size(); ++i)
                {
                    sol::object value = (*list)[i];
                    if (!value.is<sol::table>())
                        continue;
                    sol::table choice = value.as<sol::table>();
                    choices.emplace_back(choice.get_or<std::string>("id", {}), choice.get_or<std::string>("label", {}));
                }
            }
            context.mLuaManager->addAction(
                [choices = std::move(choices)]() mutable {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        windowManager->getDialogueWindow()->setLuaChoices(std::move(choices));
                },
                "setDialogueChoicesAction");
        };

        // Vanilla's service refusal for an actor: what DialogueManager::checkServiceRefused would answer when the player
        // asks for `service` (MWBase::DialogueManager::ServiceType: 1 barter, 2 repair, 3 spells, 4 training, 5 travel,
        // 6 spellmaking, 7 enchanting). Like vanilla, the refusals for any service are checked first. Returns the
        // refusal line, or nil if the actor would provide the service. Doesn't run the line's result script.
        api["serviceRefusal"] = [](const Object& actor, int service) -> sol::optional<std::string> {
            const MWWorld::Ptr ptr = actor.ptr();
            if (!ptr.getClass().isActor())
                return sol::nullopt;
            const ESM::Dialogue* dialogue
                = MWBase::Environment::get().getESMStore()->get<ESM::Dialogue>().search(
                    ESM::RefId::stringRefId("Service Refusal"));
            if (!dialogue)
                return sol::nullopt;
            const bool talkedTo = ptr.getClass().getCreatureStats(ptr).hasTalkedToPlayer();
            for (int choice : { -1, service })
            {
                MWDialogue::Filter filter(ptr, choice, talkedTo);
                const std::vector<MWDialogue::Filter::Response> infos = filter.list(*dialogue, false, false, true);
                if (!infos.empty())
                {
                    MWScript::InterpreterContext interpreterContext(&ptr.getRefData().getLocals(), ptr);
                    return Interpreter::fixDefinesDialog(infos[0].second->mResponse, interpreterContext);
                }
            }
            return sol::nullopt;
        };

        // A response that grows while the NPC's reply streams in: the first call adds it to the dialogue history,
        // later calls replace its text, until endDialogueResponse()
        api["setDialogueResponse"] = [context](std::string text) {
            context.mLuaManager->addAction(
                [text = std::move(text)] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        windowManager->getDialogueWindow()->setLiveResponse(text);
                },
                "setDialogueResponseAction");
        };

        api["endDialogueResponse"] = [context]() {
            context.mLuaManager->addAction(
                [] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        windowManager->getDialogueWindow()->endLiveResponse();
                },
                "endDialogueResponseAction");
        };

        // Vanilla's topic learning for text the NPC said (an AI reply): topics named in it that the NPC in the open
        // dialogue has an answer for become known, as with vanilla responses
        api["addTopicsFromText"] = [context](std::string text) {
            context.mLuaManager->addAction(
                [text = std::move(text)] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (!windowManager->containsMode(MWGui::GM_Dialogue))
                        return;
                    MWBase::Environment::get().getDialogueManager()->addTopicsFromText(text);
                    windowManager->getDialogueWindow()->refreshTopics();
                },
                "addTopicsFromTextAction");
        };

        // Whether the player knows a topic, the gate vanilla puts on lines written for one NPC: a topic can only be
        // asked about once it's known
        api["isTopicKnown"] = [](std::string_view topicId) {
            return MWBase::Environment::get().getDialogueManager()->isTopicKnown(ESM::RefId::deserializeText(topicId));
        };

        // An NPC who refuses to talk to the player until a game time (core.getGameTime() seconds): activating them
        // shows `message` instead of opening the dialogue window. nil untilGameTime lifts it.
        api["setTalkRefusal"] = [context](const Object& npc, sol::optional<double> untilGameTime,
                                    sol::optional<std::string> message) {
            ESM::RefNum refNum = npc.ptr().getCellRef().getRefNum();
            LuaManager* manager = context.mLuaManager;
            manager->addAction(
                [manager, refNum, untilGameTime, message = message.value_or(std::string())] {
                    if (untilGameTime.has_value())
                        manager->setTalkRefusal(refNum, *untilGameTime, message);
                    else
                        manager->clearTalkRefusal(refNum);
                },
                "setTalkRefusalAction");
        };

        // Which of a list of topic ids the NPC in the open dialogue has an answer for (vanilla's actor-known topics):
        // returns a set, { [topicId] = true }
        api["actorKnowsTopics"] = [](sol::this_state state, const sol::table& topicIds) {
            std::vector<std::string> ids;
            std::vector<ESM::RefId> refIds;
            for (std::size_t i = 1; i <= topicIds.size(); ++i)
            {
                ids.push_back(topicIds.get<std::string>(i));
                refIds.push_back(ESM::RefId::deserializeText(ids.back()));
            }
            const std::vector<bool> known = MWBase::Environment::get().getDialogueManager()->actorKnowsTopics(refIds);
            sol::table result(state, sol::create);
            for (std::size_t i = 0; i < ids.size(); ++i)
                if (known[i])
                    result[ids[i]] = true;
            return result;
        };

        // Asks the NPC in the open dialogue about a topic, as clicking it does: vanilla shows its response and choices
        // and runs the line's result script (joining a faction, a promotion...). The topic becomes known.
        api["activateTopic"] = [context](std::string topicId) {
            context.mLuaManager->addAction(
                [topicId = std::move(topicId)] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (!windowManager->containsMode(MWGui::GM_Dialogue))
                        return;
                    MWBase::Environment::get().getDialogueManager()->addTopic(ESM::RefId::deserializeText(topicId));
                    windowManager->getDialogueWindow()->activateTopic(topicId);
                },
                "activateTopicAction");
        };

        // Runs a dialogue result script (the MWScript a vanilla dialogue line carries) with the NPC as the speaker,
        // as vanilla does after showing that line: journal entries, the NPC's own script variables, rewards. The
        // interpreter changes the world, so it runs on the main thread; `callback` (an async:callback) gets whether
        // it ran. Scripts that ask the player something (`choice`) or end the conversation (`goodbye`) are left to
        // vanilla's own flow: outside it they would mix vanilla's choices into the mod's own or close the window.
        api["runResultScript"] = [context](const Object& npc, std::string script,
                                     const sol::optional<sol::table>& callback) {
            Object actor = npc;
            std::optional<LuaUtil::Callback> cb;
            if (callback.has_value())
                cb = LuaUtil::Callback::fromLua(*callback);
            context.mLuaManager->addAction(
                [context, actor, script = std::move(script), cb = std::move(cb)] {
                    bool ok = false;
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        ok = MWBase::Environment::get().getDialogueManager()->runResultScript(
                            script, actor.ptrOrEmpty());
                    // Queued, not called here: the callback goes on with the turn (events, setDialogueBusy), and a
                    // delayed action can't create another one
                    if (cb)
                        context.mLuaManager->queueCallback(
                            *cb, sol::main_object(context.mLua->unsafeState(), sol::in_place, ok));
                },
                "runResultScriptAction");
        };

        // Lets an NPC put on the best of what they carry, as vanilla does when armor or clothing is added to them
        // (InventoryStore::add). Lua's moveInto adds items without it, so a shirt handed over in an AI conversation
        // would stay in their pack. Not for the player, creatures or werewolves, as in vanilla.
        api["autoEquip"] = [context](const Object& npc) {
            Object actor = npc;
            context.mLuaManager->addAction(
                [actor] {
                    const MWWorld::Ptr ptr = actor.ptrOrEmpty();
                    if (ptr.isEmpty() || ptr == MWMechanics::getPlayer() || !ptr.getClass().isNpc()
                        || ptr.getClass().getNpcStats(ptr).isWerewolf())
                        return;
                    ptr.getClass().getInventoryStore(ptr).autoEquip();
                },
                "autoEquipAction");
        };

        // Whether vanilla dialogue is waiting for the player to pick a choice
        api["isInChoice"] = [] { return MWBase::Environment::get().getDialogueManager()->isInChoice(); };

        api["setDialogueBusy"] = [context](bool busy) {
            context.mLuaManager->addAction(
                [busy] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        windowManager->getDialogueWindow()->setLuaBusy(busy);
                },
                "setDialogueBusyAction");
        };

        api["addDialogueResponse"] = [context](std::string text, const sol::optional<sol::table>& options) {
            std::string title;
            if (options.has_value())
                title = options->get_or<std::string>("title", {});
            context.mLuaManager->addAction(
                [text = std::move(text), title = std::move(title)] {
                    MWBase::WindowManager* windowManager = MWBase::Environment::get().getWindowManager();
                    if (windowManager->containsMode(MWGui::GM_Dialogue))
                        windowManager->getDialogueWindow()->addResponse(title, text);
                },
                "addDialogueResponseAction");
        };

        return LuaUtil::makeReadOnly(api);
    }
}
