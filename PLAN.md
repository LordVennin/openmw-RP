# OpenMW LLM Roleplay Fork

Oct 11, 2026 · @Vennin

## Feasibility

Yes, this is feasible, and a fork is the right call. OpenMW's Lua scripts run in a sandbox with no access to the operating system ([OpenMW Lua docs](https://openmw-improved-docs.readthedocs.io/en/latest/reference/lua-scripting/overview.html)). That means no sockets and no HTTP, so a plain Lua mod can't reach llama.cpp.

The network call is the only part that needs engine changes. Everything else can be ordinary Lua on top.

## Architecture

The design keeps the C++ fork to one small async HTTP binding and puts everything else in a hot-reloadable Lua mod.

```
Character cards (V2 JSON) --\
                             +--> Lua mod (prompt builder, actions, memory)
Game state (race, faction) --/            ^
                                          |
Chat window (Lua UI) <--> Lua mod <--> openmw.llm (C++ fork patch, async) <--> llama-server (OpenAI-compatible HTTP)
```

Requests flow left to right and streamed replies flow back; only `openmw.llm` lives in C++.

**Keep the C++ patch tiny.** Add one async HTTP binding to the Lua API, such as an `openmw.llm` or `openmw.http` package. It POSTs a JSON body to a local URL and delivers the response, ideally as streamed token chunks, through a callback or event. It must be non-blocking: replies take seconds, and a blocking call freezes the game. Run requests on a worker thread and hand results back on the main thread.

A small patch is the most important design decision. OpenMW moves fast (0.50/0.51 are current), and a fork that touches 30 files is painful to rebase. One module added in `apps/openmw/mwlua/` stays maintainable.

**llama.cpp side.** Use `llama-server`, which exposes an OpenAI-compatible HTTP API. The binding then also works with KoboldCpp, Ollama, LM Studio, or a remote API.

**Character cards in Lua.** SillyTavern cards (the V2 `chara_card_v2` spec) are JSON with fields like `name`, `description`, `personality`, `scenario`, `first_mes`, `mes_example`, `system_prompt`, and an optional `character_book` lorebook. PNG cards store that JSON base64-encoded in a `tEXt` chunk named `chara`.

- Extract cards to JSON ahead of time and ship them in a data folder.
- Map each card to an NPC by record ID.
- Runtime PNG parsing would need more engine work, since Lua reads files only through the VFS.

**Prompt order.** Send the system prompt first, then the card's greeting (`first_mes`) as an assistant message, then the alternating conversation turns, always ending with the user's message.

**Instruct templates, not the embedded chat template.** Phase 3's prompt builder formats the prompt itself with SillyTavern-style instruct templates and sends it to llama-server's raw text-completion endpoint (`openmw.llm.request(body, cb, { endpoint = 'completion' })`), with the template's sequences as stop strings. It does not rely on the chat template embedded in the model file.
- **Why:** the roleplay fine-tune produces broken, repetitive output through `/v1/chat/completions`, but works through text completion when driven the way SillyTavern does it.
- **Gemma 4 sequences:** `<|turn>system`, `<|turn>user` and `<|turn>model`, each turn closed with `<turn|>`. Stop on `<turn|>` and `<|turn>`.
- **Templates are data:** templates live in Lua data, so supporting another model family means adding a template, not changing C++.

**No emojis or other glyphs the game fonts can't draw.** OpenMW renders text with its own font system, so emojis (and any character missing from the game font) don't display. Handle this in two places:
- **Prompt:** tell the model in the system prompt not to use emojis.
- **Reply sanitizer:** strip unsupported characters in Lua before text reaches the chat window. Models still emit emojis now and then, so the sanitizer is the real guarantee.

Phase 2 testing confirmed that emojis come through `openmw.llm` and json.lua intact as UTF-8; they just can't be drawn.

**Game state goes into the prompt.** This is what makes it feel like Morrowind rather than a chatbot in costume. The Lua API exposes the NPC's race, class, faction and rank, disposition, current cell, time of day, and the player's reputation and some quest state. Inject that into the system prompt each turn. A keyword-triggered lorebook covering the Tribunal, Great Houses, Sixth House and so on does the rest.

**UI.** The vanilla dialogue window is C++/MyGUI and hard to extend. A separate Lua UI chat window with a text input is much easier. Open it from an added topic like "Let's talk," or a hotkey while looking at an NPC.

## Hard parts

Chat alone is straightforward; letting the model change the game is where most of the effort goes.

- **Game actions.** Having an NPC change disposition, give an item, refuse service, or attack needs structured output (tags or JSON) that Lua parses and validates. Small local models are unreliable at this, so use a whitelist and sanity checks.
- **Memory.** Per-NPC history grows fast. Keep rolling summaries and store them with the save via `onSave`/`onLoad`.
- **Canon consistency.** The model will invent quests or talk about dead NPCs as if alive. Feeding real quest and journal state into the prompt helps, but expect some drift.
- **Latency and hardware.** Morrowind is light, so sharing a GPU with a 7–13B model is fine on most setups. Stream tokens into the window so it never feels dead.
- **License.** OpenMW is GPLv3, so the fork stays GPL.

## Using Claude Code

Make "build unmodified OpenMW from source" phase zero: the codebase is large C++ (CMake, OpenSceneGraph, MyGUI, LuaJIT via sol2), and getting it to build is often the biggest early hurdle, especially on Windows.

- [x] Phase 0: get a clean build of unmodified OpenMW running.
- [x] Phase 1: have Claude Code map how an existing Lua package is registered in `apps/openmw/mwlua/`, then add a trivial `openmw.llm.ping()` to prove the plumbing.
- [x] Phase 2: add the async HTTP request (a header-only library like cpp-httplib keeps dependencies simple) and test it from the Lua console.
- [x] Phase 2.5: bundle llama-server in CMake; the game auto-launches it. Also add user-facing context settings: one context size feeds both llama-server's `-c` and the mod's prompt budget (`scripts/llm/budget.lua`). Also a setting for how long an NPC refuses to talk after ending a conversation (off, short, or the current 24h/72h).
- [x] Phase 3: write the Lua mod: card loader, prompt builder, chat window. Built as a text input inside the vanilla dialogue window (see below).
- [x] Phase 3.5: launcher AI tab: GPU detection, model download, settings (see below).
- [x] Phase 4: add game actions, memory, and the lorebook.
  - [x] item and gold exchange, confirmed with dialogue choices
  - [x] quest effects and rewards taken from vanilla handover dialogue
  - [x] starter lorebook
  - [x] persuasion by conversation (admire, intimidate, taunt) with vanilla's formula and the player's stats
  - [x] followers: follow, wait, go home
  - [x] rolling memory summaries
  - [x] other actions (attack, ending the conversation)
  - [x] running vanilla result scripts faithfully (needs an engine binding to execute MWScript)
- [x] Phase 5: sturdier actions before more character content (see below):
  - [x] the dialogue window can't be closed while the NPC is answering
  - [x] action registry: one module per action
  - [x] NPC services through conversation, asked for by the player or offered by the NPC
  - [x] vanilla service gates (guild membership and rank, refusals) checked by the engine
  - [x] streaming replies, as an option in the settings (off by default)
  - [x] bribes
  - [x] learning topics from AI replies (vanilla's rule, run by the engine)
  - [x] directions to real places and people in the area
  - [x] joining factions and advancing in rank (vanilla's own topics)
  - [x] slaves: a Slave-class NPC obeys the stranger carrying their pen's key, and the free intent frees them with vanilla's own line (slaveStatus, FreedSlavesCounter, disposition)
  - [x] orders: a follower, a slave whose key the player holds, or an admirer can be talked into attacking someone nearby or stealing something (lying out, in a container, or from someone's pocket); carried out when the window closes, and the player takes the blame if anyone sees it. Not yet tried in game.
- [ ] Character content: more cards and lore.
  - [x] card system: cards add to the game's facts instead of replacing them, any field optional; cards and lore files are installed without being listed
  - [x] secret memberships stay secret: generated cards describe the Blades, Dark Brotherhood, Twin Lamps, Talos Cult, Sixth House and vampire clans as secrets the NPC denies, unless the player is a fellow member in good standing (`factionModes` in `generated.lua`). The record's hidden flag only keeps a faction off the player's stats menu, so it no longer decides: Skaal is shown, other hidden factions (mod bookkeeping) are left out.
  - [x] Seyda Neen: a card for every vanilla NPC (Fargoth, Sellus Gravius, Socucius Ergalla, Arrille, Elone, Hrisskar Flat-Foot, and the rest of the village). Cards are named by the NPC's editor id, which for the chargen staff is not their display name (`chargen captain`, `chargen class`, `chargen door guard`) and for Fine-Mouth is `fine_mouth`. The six NPCs with no vanilla dialogue (Adraria Vandacia, Draren Thiralas, Erene Llenim, Teleri Helvi, Teruise Girvayne, Ganciele Douar) now have written personalities, each chosen and grounded with the user.
  - [x] Balmora: a card for every talkable vanilla NPC in the town and its interiors — 91 cards, from Caius Cosades, Ranis Athrys, Nileno Dorvayn and Eydis Fire-Eye down to the cornerclub crowds, grounded in each NPC's personal vanilla dialogue (dumped per-NPC from the ESMs). The generic `hlaalu guard` and `hlaalu guard_outside` are skipped, as are the corpses of Ralen Hlaalo, Methas Hlaalu and the `balyn omavel-dead` variant. The NPCs with no personal dialogue (only rumors or stock lines) now have written personalities, chosen one at a time with the user and grounded in whatever vanilla gives (a mention in another NPC's lines, a scripted greeting, a guild role).
  - [ ] world lore before more cards:
    - [x] the lorebook's selection (see "Lorebook" below)
    - [x] directions between towns from game data (see "Travel" below). Not yet tried in game.
    - [ ] entries for every settlement, region and faction, checked against the game data
      - [x] settlements (`llm/lore/settlements.json`, 32 entries): every town, village, Telvanni tower, Ashlander camp and stronghold of Vvardenfell, the Legion forts as one entry, Solstheim's four places and Mournhold. Each is written from the game's own lines about the place (the town's topic as locals, scouts and savants tell it) and its cells and NPC records, as it stands at the start of the game: Raven Rock is still only a site, and nothing of quest outcomes. No routes; the `[Travel]` note has those. "Vivec" alone stays the god: the city needs a second word (city, canton, quarter, travel words) or the player standing in it. Not yet tried in game.
      - [x] regions (`llm/lore/regions.json`, 12 entries): Vvardenfell's nine regions, foyadas, the two seas, and Solstheim's lands as one entry, from the game's own region topics. Where those disagree with the map (they put Molag Mar and Dagon Fel on Azura's Coast), the cells' regions win. Region entries neither pull in other entries nor are pulled in by them. Not yet tried in game.
      - [ ] factions
    - Mournhold has no route on purpose: it is reached by the Tribunal questline's teleport, which nobody on the island knows about. Its lore entry says it is on the mainland and that no one on Vvardenfell can say how to get there.

Phases 2.5 and 3.5 come from [DISTRIBUTION.md](DISTRIBUTION.md), which covers bundling llama-server and the launcher AI tab.

After phase 2, everything else is Lua with hot reloading, which iterates much faster than rebuilding C++.

## Phase 3: AI dialogue in the dialogue window

The player talks to any NPC in their own words from the vanilla dialogue window. The NPC's reply appears in the history like a normal response, with topic links.

**Engine (small C++ changes):**
- The dialogue window has a hidden single-line text input (`openmw_dialogue_window.layout`, `mwgui/dialogue.cpp`).
- Pressing Enter sends the `DialogueTextInput` event (`{ actor, text }`) to player scripts.
- `openmw.llm.setDialogueInput{ visible, enabled, hint }` and `openmw.llm.addDialogueResponse(text, { title })` drive the window from Lua.

**Mod** (built-in: `files/data/scripts/llm/`, registered in `builtin.omwscripts`; settings page "AI Dialogue"):
- **`player.lua`** ties it together. It keeps a per-NPC history, saved with the game: the last 20 exchanges for each of the 30 most recent NPCs. Vanilla greetings and clicked topics become context. `I.LLMDialogue.lastPrompt()` shows the last prompt sent.
- **`cards.lua`** loads SillyTavern V1/V2 cards from `llm/cards/<record id>.json` in any data folder, looked up from the NPC being talked to (e.g. `llm/cards/caius cosades.json`); a mod adds or overrides a card by shipping that file. **`generated.lua`** builds the card the prompt uses: the game's facts always come from the record (name, sex, race, class, place, factions and ranks with secret ones kept secret, services), and a hand-written card only adds what the game can't know (background, personality, speech, secrets, relationships). Every field a card leaves out is filled from game data: race and class descriptions for the background, race flavour for the personality, the current place for the scenario. The card's own name is ignored. `files/data/CMakeLists.txt` picks up every file in `llm/cards/` and `llm/lore/`.
- **Context is not stored in cards.** Cards are read-only. What an NPC remembers is per save game, in `player.lua`'s `histories`, keyed by the NPC's object id: the vanilla greeting, the turns (the last 20 are saved), events such as items changing hands (the last 5), and the rolling summary (`memory.lua`). The 30 most recently talked-to NPCs are kept in the save. Shared world knowledge goes in the lorebook (`llm/lore/*.json`), not in cards.
- **`prompt.lua`** + **`templates.lua`** build the prompt from an instruct template, with SillyTavern's samplers and stop strings.
- **`scene.lua`** builds the `[Scene]` note: place, time, weather, both characters, nearby people, doors and things. It is capped, in words, and rebuilt for every request.
- **`lorebook.lua`** loads SillyTavern World Info files from `llm/lore/*.json`; see "Lorebook" below for how entries are chosen.
- **`knowledge.lua`** builds a lorebook from vanilla dialogue. When a topic is mentioned, the NPC's vanilla answer is added, using the first line whose filters and conditions pass. Lines gated on script variables or death counts are skipped.
- **`budget.lua`** derives every limit from one context size.
- **`sanitize.lua`** strips characters the game font can't draw, and leaked special tokens.

## Phase 4 so far: items, quests and lore

**Item exchange:** nothing changes hands without the player's click.
1. **Before the NPC replies:** if the player's line, their previous line or the NPC's last line mentions something they carry, a short check asks the model to quote the words in the player's line that hand it over. So "It's yours?" right after naming the ring still counts. The decision comes from the quote, which must really appear in the line. Small models quote reliably but get a final yes/no wrong.
2. **Confirmation:** a hit shows vanilla-style dialogue choices ("Give X" / "Keep it").
3. **Applying it:** `scripts/llm/global.lua` moves the item, and the reply is written knowing what happened.
4. **When nothing moved:** the reply gets an `[Items]` note: the stranger still has X, and the NPC may ask or reach for it but not take it. In a live test of 8 replies to "It's yours?" from Fargoth, about 6 narrated grabbing the ring without the note and none with it.
5. **After the reply:** a second check looks for the NPC giving something ("Accept X" / "Refuse") or taking one of the player's items anyway ("Hand over X" / "Keep it"). Keeping it is remembered, so the next reply knows the NPC doesn't have it.

**Quest effects without per-quest code:** `handover.lua` finds the NPC's vanilla dialogue line whose result script takes the given item from the player. 440 such lines exist in Morrowind.esm. The engine runs that line's own script with the NPC as the speaker (`openmw.llm.runResultScript`, a thin binding over the dialogue manager's own `executeScript`), so the effects are vanilla's, from vanilla's interpreter: journal entries, the NPC's script variables, disposition, rewards, faction reputation, and what the first version dropped (`AddTopic`, `PCRaiseRank`, `SetFight`, global variables, `if` blocks). The line's `player->removeitem` for the handed-over item is stripped from the text first, since the mod has already moved it, and the turn waits for the script and the NPC's fresh variables before the reply. A script that asks the player something (`choice`) or says `goodbye` would answer into the mod's own choices or close the window, so those lines, and any line whose script the engine cannot run, fall back to a parsed subset of it:
- journal entries;
- variables set without an owner (`set x to 5`, `set x to x + 1`): the NPC's own if their script declares it, otherwise the global (e.g. `FreedSlavesCounter`);
- disposition, the NPC's own and other NPCs' (deferred until that NPC is loaded);
- item rewards;
- faction reputation.

The parsed values are also what the reply prompt and the notices are told, whichever of the two ran.

If the player doesn't name an amount, the quest's required amount is offered (e.g. Vodunius Nuccius's 100 drakes). The vanilla reaction line and rewards are given to the model, so the reply plays them out. Optional `llm/quests/*.json` hooks can override auto-detection.

**Intent check:** one check before each reply classifies the player's line as give, admire, intimidate, taunt, follow, wait, dismiss or none. It uses the same evidence-quote method, and got 28/28 live test lines right, including negatives like "should I follow the road north?".

**Persuasion:** `persuasion.lua` is a line-for-line port of `MechanicsManager::getPersuasionDispositionChange`, using the player's and NPC's Speechcraft, Personality, Luck, Reputation, Level and fatigue, and the game's GMSTs. Like vanilla:
- the change is temporary while talking, and only the permanent part remains when the window closes (a successful threat makes the NPC cooperative now and resentful later);
- Speechcraft trains on success and failure;
- the same approach used more than twice in one conversation has no effect.

The model is told the outcome in words, never numbers, and only the bar shows the change.

**Followers:** whether an NPC agrees is decided by `followers.lua`, in this order:
1. **NPCs moved by quests refuse:** their own script, or their vanilla dialogue, calls AiFollow/AiEscort/AiTravel.
2. **Essential NPCs refuse.**
3. **Coerced or outranked NPCs agree even if they dislike the player:** a successful threat in this conversation, or the player outranks them in their faction.
4. **NPCs who like the player agree:** disposition 70, or 85 for NPCs with a job.

The reply comes first, then "Take X along" / "Never mind". `global.lua` keeps a saved follower registry:
- following uses a Follow package, so the NPC goes through doors and fights alongside the player;
- "wait" stands them still;
- "go home" teleports them home once the player has left the cell.

Notices mark each change.

**Knowledge:** an NPC's own topic and their personal topics are always known, alongside mentioned topics, within one shared budget. Lines written for this NPC alone (secrets, confessions) only reach the model once the player knows the topic (`openmw.llm.isTopicKnown`), as in vanilla, where such a line can only be heard by clicking a learned topic. Foryn Gilnith no longer confesses before the tax-murder quest; general lines for a topic are still used. `Local` conditions are evaluated from a snapshot of the NPC's script variables.

**Hostility and ending the conversation:** Taunt and Intimidate change the NPC's Fight and Flee as in vanilla, through `npc.lua`, a CUSTOM script attached to the NPC (Fight can only be written by a script on the NPC itself). After each attempt, Lua computes the engine's fight term (`getFightTerm`): at 100 or more the NPC attacks, and from 80 they threaten the player. The model is told which, and can't start a fight on its own. Fights are the game's: after a taunt, the note tells the model to answer with words and the NPC's own small gestures, never touching, grabbing or striking the stranger or describing what they do. Other replies are unaffected. An attacking NPC gets "a few furious words only". In a live test of 8 replies to a taunt that ends in an attack, the old wording had the NPC grab the stranger by the collar; the new one kept every reply to words and clenched fists. The chat ends:
- when the NPC attacks (the engine AI takes over once the window closes);
- when disposition falls to 20 or less;
- when an upset NPC's reply walks away (an evidence check, plus detection of actions like *walks away*).

Ending the talk is not certain: before each reply from an upset NPC, and when disposition falls to 20, the player's way with words is rolled. The chance is vanilla's persuasion rating1 (Speechcraft, Personality, Luck, Reputation) against the NPC's, plus 50, kept between 5% and 95% (`persuasion.patienceChance`). On success the model is told the NPC is angry but still willing to talk, and they don't walk off this turn. Attacks are unaffected.

The player then sees a notice and a single Goodbye choice. The NPC refuses to talk for 24 game hours (72 after an attack), saved with the game. The engine enforces it (`openmw.llm.setTalkRefusal`, checked in `Npc::activate` where vanilla would start a conversation). Activating the NPC shows "X refuses to talk to you." in a vanilla message box, as "in combat" does, and the dialogue window never opens. Looting, pickpocketing and combat are unaffected. The list is cleared with the game, and the script sets it again after a load.

**Time:** every turn is stamped with its game time and the conversation it belongs to, and each NPC's history remembers when the last conversation ended (`player.lua`, saved). The first player line of each later conversation starts with "[A later conversation, the evening of 16 Last Seed]", in the history and in the prompt, so the model can tell old talk from new, and a `[Last conversation]` note says how long ago it was ("Arrille last talked with the stranger 2 days ago, in the evening of 14 Last Seed"); `when.lua` words it by the calendar ("yesterday" for last night). Memory summaries see the same headings and are asked to keep when things happened. The scene note already gives the current time and weather. Turns saved before this have no date and get none.

**What happened nearby** (`actor.lua` on every NPC and creature, `happenings.lua`): fights and deaths around the player are reported as they happen, with no polling. The engine already calls a hit handler on each victim (`I.Combat.addOnHitHandler`) and sends `Died` to an actor that dies; only actors around the player have running scripts, so this costs nothing between events. A fight is one event (the same attacker isn't reported again within 60 s), a death within 30 s of a hit is a kill by that attacker, and a kill replaces the attack it ended. Fights among creatures are left out. The player script keeps the last 40 events of the last week, in the save. Before each reply, up to 5 from the last 3 game days near the NPC (indoors the same cell, outdoors within two cells) go into a `[Recently nearby]` note: "- 2 hours ago: Hrisskar Flat-Foot attacked the stranger." Not reported: spell damage (the engine doesn't raise a hit for it, so a spell kill reads as "died"), and crimes such as theft.

**Memory:** when a window closes on a history longer than 16 turns, everything but the last 8 turns is summarized in the background, merged with any earlier summary. The summary is saved, given to the model as `[What X remembers]` within its own budget share, and shown first in Recall.

## Phase 5: actions

**Closing mid-reply:** while the turn waits for the server or the global script, Goodbye and Escape can't close the dialogue window, as vanilla does during a dialogue choice. This uses `openmw.llm.setDialogueBusy`. Requests time out (60 s for checks, 120 s for the reply), so a dead server can't trap the player.

**The action registry** (`scripts/llm/actions/`): each action is one module (`give`, `persuade`, `follow`, `service`). A module declares entries for two checks:
- **intents:** what the player does in their line, decided before the reply;
- **proposals:** what the NPC offers in their reply, decided afterwards.

Each entry says when it's possible, its one-line description, the answer fields it needs and how it runs. `registry.lua` builds each check's prompt and JSON schema from the entries possible this turn. For example:
- `wait` is offered only to a follower;
- `give` only when the player mentions something they carry;
- `service` only to NPCs with services.

Fewer options make the classifier more accurate. `player.lua` gives actions a small API (`game`): choices before or after the reply, the global-script round trip, notes for the reply, and history events. Declining a choice is told to the model. Adding an action means adding a module and listing it in the registry.

**Services:** asking to trade, train, travel, buy spells, make spells, enchant or repair opens the vanilla window (`I.UI.addMode(mode, {target = npc})`) after a "Barter" / "Not now" choice, as clicking the service topic does.
- **Offered services:** only those the NPC really offers (`servicesOffered`, travel destinations).
- **Refusals:** the engine's own dialogue filter evaluates vanilla's "Service Refusal" dialogue (`openmw.llm.serviceRefusal`, the same check as clicking the service topic), so every vanilla gate applies: guild membership and rank, expulsion, disposition, bounty and quest state. A refusing NPC plays out vanilla's refusal line instead, and no window can be opened, whether the player asked or the NPC offered.
- **NPC offers:** the after-reply check also catches the NPC offering a service, in the same request as the item check. It only runs when the reply mentions items or service words.
- **Live test:** 30 of 32 player lines and NPC replies were classified right (`tests/llm/live_actions.sh`). The two misses are borderline: "Where can I buy armor around here?" to a trader offers Barter, and "Who taught you to fight like that?" counts as flattery.

**Bribes:** offering gold for favour, help or silence works like vanilla's Bribe buttons. A model can't reliably tell a bribe from a gift, so the player decides: any gold handover with no vanilla quest behind it shows "Give 50 Gold" / "Bribe with 50 Gold" / "Keep it", with the model's guess first. Gold a quest asks for only gets Give / Keep. On "Bribe", `persuasion.lua` rolls vanilla's bribe formula (rating3 with Mercantile, the bribe GMSTs). Vanilla only has 10, 100 and 1000 gold, so other amounts get a bonus interpolated on a log scale; the three vanilla amounts give exactly vanilla's result.
- **Bribes can fail:** the gold moves only on success, and a failed bribe lowers disposition.
- **Changes:** disposition changes like the other persuasion types (temporary while talking, then the permanent part), and Speechcraft trains.
- **The reply:** the model is told whether the NPC accepted.
- **Live test:** with "keep this between us" bribe lines and "the gold you asked for" give lines, 36 of 38 player lines were classified right (the two old borderline misses).

**Learning topics:** after each AI reply, `openmw.llm.addTopicsFromText` runs the engine's own `DialogueManager::addTopicsFromText`. Topics named in the reply that this NPC has a vanilla answer for become known, and the topic list and links refresh, as with vanilla responses. The model can't invent topics; naming a topic only teaches it if the NPC really knows it.

**Directions** (`scripts/llm/directions.lua`): when the player asks the way ("where", "how do I get", "find"...), the doors in the active cells (by destination, e.g. "Seyda Neen, Arrille's Tradehouse") and the living NPCs whose names match the question go into a `[Directions]` note. Each gets a compass direction and a town-scale distance from the NPC, for example "Arrille's Tradehouse: the door is a short walk away to the north-west". Generic words like "house" alone don't match a place. Each match also names the nearest other building within 30 m as a real landmark, and the model is told not to invent others: it once sent the player "past the well" in Seyda Neen, which has none. At most 3 matches are listed. Places outside the area are still covered by vanilla topic answers and the lorebook.

**Lorebook** (`scripts/llm/lorebook.lua`): entries are chosen by score, so a small budget (3 full entries and ~350 tokens at 8K) goes to what the conversation is about.
- **Scores:** where a key was found. The player's line counts most (10), then the NPC's last line (7), then the four exchanges before (5 to 2, so a place named a few turns ago stays in and "how long does that take?" still knows where), then the current cell and region (3). `order` breaks ties.
- **Full or summary:** each entry can have a one-line `extensions.summary`. Entries scoring 6 or more (named in the last exchange) go in full, the rest as their summary, so the current town and older topics cost a line each. The player asking about where they are ("this town", "around here", "where am I") brings the current place in full. Past the full-entry cap, entries fall back to their summary.
- **Who knows it:** `extensions.knownBy` (`factions`, `races`, `classes`, `regions`, `cells` by prefix) limits the full text to those NPCs; others get the summary as common knowledge, or nothing. `lorebook.knower` reads the NPC's record.
- **SillyTavern's own fields:** secondary keys with `selective` and `selectiveLogic` (AND ANY, NOT ALL, NOT ANY, AND ALL), checked against everything scanned, so "Vivec" with "city" or "canton" can be the city and without them the god. `constant` entries always go in. One level of recursion adds the summaries of up to 2 entries named in the full ones; `preventRecursion` (a town listing its strider stops) and `excludeRecursion` (broad entries like Vvardenfell or the Empire) keep it from filling the budget.
- Tests: `tests/llm/test_lorebook.lua`.

**Travel** (`scripts/llm/places.lua`): when the player asks the way, how far, or about travel ("how do I get to Ald'ruhn?", "can I take a strider to Vivec?") and names a town outside the current one, a `[Travel]` note says where it lies and how to get there. A follow-up that names no place ("how long will that take?") uses the player's previous line.
- **Places:** the named exterior cells, grouped by the name before the comma ("Vivec, Foreign Quarter" is Vivec). The global script reads them from the cell records once per session (`LLMGetPlaces`, no cell is loaded), so mods' towns count. Names match without apostrophes or hyphens; the game's "Ald-ruhn" is shown as Ald'ruhn.
- **Where it lies:** compass direction and a rough time on foot as the crow flies (a cell is about half an hour's walk at the game's time scale), from the NPC's position, or for an interior from its town or its door out.
- **Routes:** `llm/travel/*.json`, generated from the three ESMs by `tests/llm/tools/esmtravel.py` (36 routes: striders, boats including Solstheim's, guild guides, gondolas); a mod adds its own file. Travel NPCs in the loaded cells are read from their records (`travelDestinations`) and replace the file's routes of their kind from here.
- **Planning:** up to three rides, starting here or at a town with transport within a few hours' walk, ending at the stop nearest the target, then walking. A ride costs 2.5 cells of walking plus a little for its length, so short rides aren't suggested and of equal ways the one by nearer towns wins (Seyda Neen to Ald'ruhn by way of Balmora, Pelagiad to Tel Branora by walking to Vivec for a boat). Ties are broken in a fixed order.
- The note ends by listing the transport here and telling the model not to invent roads, landmarks or other ways to travel. Water crossings aren't detected (terrain height would load distant land at runtime); the boats cover them.
- Tests: `tests/llm/test_places.lua`, with the real places and routes.

**Vanilla topic clicks** become "Tell me about X" turns in the AI history. Clicking a topic again moves its answer to the end instead of repeating it, so repeated clicks don't fill the history budget or push the conversation out.

**Joining factions and advancing** (`scripts/llm/actions/faction.lua`): vanilla keeps every rule in dialogue lines.
- **"join the Mages Guild":** checks expulsion, membership, other Great Houses and the first rank's requirements, then offers its oath and runs `PCJoinFaction` with any extras.
- **"Advancement":** checks skills, duties, reputation, quest progress and who may promote, then runs `PCRaiseRank`.

So asking to join or advance opens that vanilla topic in the window (`openmw.llm.activateTopic`, the same path as clicking it), and vanilla answers instead of the AI.
- **Which NPCs offer it:** only NPCs with an answer for the topic, by the engine's actor-known topics (`openmw.llm.actorKnowsTopics`, one pass for all candidates).
- **Which topics count:** the join topics are those named "join …" whose lines run `PCJoinFaction`; quest joins like the Blades are left to their quests.
- **During vanilla's choices:** the AI text box waits (`openmw.llm.isInChoice`).
- **Live test:** all 7 join, advance and none lines were classified right (43 of 45 overall).

**Streaming replies** (the Stream Replies setting, off by default): the reply request asks llama-server to stream, and `llm.request(..., { stream = callback })` reads the server-sent events on the worker thread. Each frame, the callback gets the new event payloads, always before the request's final callback. The reply grows in the dialogue window through `llm.setDialogueResponse`, at most every 0.1 s. Each update is sanitized like the final reply, so speaker names and special tokens never flash on screen. The finished, trimmed reply then replaces it. Only the reply streams; the action checks are short JSON answers. If the server fails midway, the partial text stays visible but isn't remembered.

**Slaves** (`scripts/llm/slaves.lua`, `scripts/llm/actions/free.lua`): vanilla marks slaves by class and locks each pen with its own key (`key_hlormarenslaves_01` and the like), and the "go free" topic names both: its question lines carry an `Item` condition on the key of their place, and its answer lines carry the result script that frees the speaker. The mod reads those lines rather than hard-coding them. Only question lines that offer the unlock `Choice` count, so Tel Aruhn's ("No, there is no escape") give no key. A line names its pen by the cell the slave stands in, so each slave's keys are learned in the pen and kept in the player script's save; a slave led away still obeys after a reload.
- **Obedience:** a Slave-class NPC whose key the player carries agrees to follow for the reason `slave`, whatever their disposition - before quest control and essential too, on purpose: `slaveScript` itself moves slaves with `AIFollow`, so every slave would otherwise count as quest-controlled, and vanilla lets the master command them regardless. The model is told twice, so it takes orders instead of asking: the card says the key-holder is "theirs to command: he obeys what the stranger orders", and the `follow` intent's line in the action check adds that the braced NPC "will obey the order".
- **Freeing:** the `free` intent, offered only while the player holds the key and the NPC is not yet freed, is confirmed with "Set X free" / "Never mind" before the reply (it cannot be undone, like a handover) and then runs the matching vanilla freedom line's result script through `openmw.llm.runResultScript`: `slaveStatus`, the `FreedSlavesCounter` the Twin Lamps watch, disposition and any extras (Eleedal-Lei takes back his own key) are vanilla's own. A script the engine cannot run (cattle of the Slave class declare no `slaveStatus`) falls back to the parsed subset.
- **Afterwards:** the freed slave stops obeying the key, and the card says "He is no longer a slave: the stranger set him free." The record's class stays Slave (vanilla never changes it, and OpenMW Lua cannot override a static record). The freed set is kept in the save; slaves freed through vanilla's own window are picked up from their `slaveStatus` variable.

**Orders** (`scripts/llm/orders.lua`, `scripts/llm/actions/orders.lua`, `scripts/llm/pickpocket.lua`, `scripts/llm/npc.lua`): the `attack` and `steal` intents are only offered when the NPC could agree (`orders.orderable`) and the player named a target or a thing nearby (`check.targetCandidates`, `check.lootCandidates`; the classifier picks it from an enum, like items).
- **Who agrees** (`orders.decide`, from facts): no one attacks an essential person or a fellow companion, or steals what is their own. A slave whose key the player holds obeys. Quest-controlled and essential NPCs are busy. Any follower fights a wild creature. Nobody crosses a guard or robs their own faction, and guards, priests, healers and the like refuse. Otherwise a follower needs disposition 70 and an admirer 85, 15 less for rogue classes (thief, assassin, agent...). The liking a Charm spell adds is taken off first.
- **Carrying it out:** the reply comes first, then "Send X" / "Never mind". Orders wait until the dialogue window closes (the game is paused while it's open), then the global script adds `npc.lua` to the NPC. It keeps a Follow package on the player underneath the Combat or Travel package, so the engine counts the NPC as siding with the player (they never report the player themselves), and when a Travel package ends they walk back by themselves. There is no "package finished" event, so `npc.lua` polls.
- **Stealing:** walk to the thing, take it, bring it back, and the global script hands it to the player. Pickpocketing uses vanilla's `Pickpocket::pick` with the NPC as thief (`pickpocket.lua`). The player can't know what anyone carries, so naming only the person offers "something from X's pockets", or "some ring" when the line names a kind of thing they carry (`check.KIND_WORDS`); "pick his pocket" works when only one person is near. Once there, the thief takes what they are likeliest to get away with (`pickpocket.easiest`: best chance, then the most valuable, worthless things last). Gold is capped at 1000. Locked and unresolved containers and worn items are left out. `moveInto` clears ownership, so the item is not marked stolen.
- **Blame:** the engine only knows the player as an offender, so the crime goes on the player, and only when someone saw it. Lua has no sneak check, so a witness is a living NPC in `fAlarmRadius` with a clear `castRay` who passes a Sneak roll (`pickpocket.noticed`, easier behind their back).
  - Owned theft seen by the owner: Theft, or Pickpocket for a pocket, with the owner as the aware victim.
  - Seen by someone else: Theft in that witness's name, because the engine checks witnesses around the player, who may be far away.
  - Attack: a surviving NPC victim reports Assault when the fight ends. A killing is Murder only if a third party saw it. Creatures are no crime.
- **Memory:** the outcome goes into the NPC's [Recent events], and the player gets a notice.

## Phase 2.5: the bundled server

**Build:** `cmake/LlamaServer.cmake` builds llama.cpp `b11559` as a separate project (`ExternalProject`) and copies `llama-server`, its libraries and backend plug-ins to a `llama/` folder next to `openmw`. Backends are plug-ins (`GGML_BACKEND_DL`): one build carries CPU (every instruction-set variant), plus CUDA if a CUDA compiler is found and Vulkan if Vulkan and `glslc` are found. Options:
- `OPENMW_BUNDLE_LLAMA_SERVER` (ON);
- `OPENMW_LLAMA_CUDA` and `OPENMW_LLAMA_VULKAN` (AUTO, ON or OFF);
- `OPENMW_LLAMA_CUDA_ARCHITECTURES` (`native`; a list for releases);
- `OPENMW_LLAMA_SOURCE_DIR` (build from a local checkout instead of downloading).

**Start-up** (`apps/openmw/mwlua/llmserver.cpp`): a monitor thread started with the game.
1. If a server already answers on `[LLM] port`, it is used ("external").
2. Otherwise, with `server autostart` on, it finds the model (`[LLM] model`, or the first `.gguf` in the models folder) and the device. `auto` runs `llama-server --list-devices` and takes the first CUDA, ROCm, Vulkan or Metal device, else the CPU. Only one device is passed, so the same GPU is never used twice through two backends.
3. It starts llama-server hidden on the first free port from `[LLM] port`, polls `/health` until the model is loaded, and reads the real context size from `/props`.
4. The server is stopped when the game exits. If the game crashes, Linux stops it through `PR_SET_PDEATHSIG` and Windows through a kill-on-close job object.

**Lua:** `openmw.llm.serverStatus()` returns `state` (`starting`, `ready`, `external`, `disabled`, `noModel` or `failed`), `contextSize`, `model`, `device` and `error`. The prompt budget uses the server's context size, so it always matches `-c`. Until the server is ready, the text box is disabled with a hint and enables itself.

**Settings for players:** `[LLM]` in `settings.cfg`, edited in the launcher's AI Dialogue tab (Phase 3.5); the server can only be configured before it starts. In game, AI Dialogue → General → Refusal Duration sets how long an NPC refuses to talk after ending a conversation.

The Windows build compiles and passes OpenMW's tests in CI (GitHub Actions), with the CPU and Vulkan backends (the Vulkan SDK is installed for the build); the Windows process code is not yet tested on a real machine. On macOS the bundled server is off by default (`OPENMW_BUNDLE_LLAMA_SERVER`): inside the app bundle its libraries would need relinking for packaging, so Mac players use a server they start themselves.

## Phase 3.5: the launcher's AI Dialogue tab

`apps/launcher/aipage.cpp`, with three sub-tabs that fit the launcher's default window. The device, model and server logic it shares with the game is in `components/llm/server.cpp`, so the Test button runs exactly what the game runs.

**Model tab**
- **Use:** the installed models (every `.gguf` in the models folder), or Browse… for another file. The chosen one is saved as `[LLM] model`.
- **Folder:** where models are kept, with Open and Change… (`[LLM] models folder`). By default it is a visible `models` folder next to the game, or the user data folder if the game's folder isn't writable.
- **Download list:** `files/launcher/llm-models.json` (Gemma4-12B-RP Q6_K, Q4_K_M, IQ4_XS and Q3_K_M, plus Rocinante XL as an alternative), marked Fits / Tight / Too large / Recommended for the selected GPU. Downloads come from Hugging Face with progress, speed and time left. They can be cancelled and resume where they stopped, and are checked against the SHA256 before being installed.

**Performance tab**
- **Run on:** Automatic, CPU, or a device found by `llama-server --list-devices` (`[LLM] device`).
- **Context size**, with a video memory estimate.
- **GPU layers:** Auto (the default) uses llama.cpp's `--fit` to put as many layers on the GPU as fit while keeping **Keep free for the game** (`[LLM] vram reserve`, default 3 GB) free. The rest run on the CPU. A number sets the layers by hand; the model's layer count is read from its GGUF metadata.
- **Port, start with the game, extra arguments.**
- **Test:** starts the server on a spare port, asks for one sentence, and reports the load time, tokens per second and how many layers ran on the GPU.

**Server tab** (a server on another computer)
- **Address** (`[LLM] server url`, e.g. `http://192.168.1.50:8080`): the game then starts no server of its own and sends every request there. A path after the address is kept, for a server behind a reverse proxy. `https://` is refused for now: the game's HTTP client is built without OpenSSL.
- **API key** (`[LLM] api key`): sent as `Authorization: Bearer` with every request, `/health` and `/props` included. It matches llama-server's `--api-key`.
- **Wait for a reply / a check** (`[LLM] reply timeout`, default 120 s, and `check timeout`, default 60 s): for large or remote models. Lua reads them with `openmw.llm.timeouts()`.
- **llama-swap** (one address, several models, picked by the model named in each request) answers the game's requests with 404, since they name none. Its pass-through route works as is: `http://host:8080/upstream/<model id>`. Tested with a 65536-context Gemma behind it: health, `/props`, `/completion` with `json_schema`, and streaming.
- **Test:** reads `/props` (model, context size), asks for one sentence, and reports the speed. It says which failed: no answer, still loading, or the key refused.

In game, `LlmServer` watches the remote server (`/health` every 10 s while it answers, every 3 s while it doesn't): the text box says "Can't reach the AI server at …" until it answers, and its model and context size are re-read from `/props` each time it comes back. A refused key (401 from `/props`) is reported in the text box. The address type and parser (`LLM::ServerAddress`, `parseServerUrl`) are in `components/llm/server.cpp`, shared with the launcher.

Hosted APIs (OpenAI-compatible services) are not supported yet: every request uses llama.cpp's `/completion` with a prompt the mod formats itself and llama.cpp's `json_schema`, while those services only take chat messages on `/v1/chat/completions`. Supporting them needs a chat-messages mode for the prompt builders and the checks, plus HTTPS.

**Instruct template:** the in-game setting defaults to Automatic, picked from the model's file name (`templates.forModel`). For a hand-run server, the name comes from its `/props`.

**Measured on the RTX 4090** with Gemma Q6_K:

| Setting | Load time | Speed | Layers on GPU |
|---|---|---|---|
| CUDA | 3 s | 68 tokens/s | all 49 |
| Vulkan | 7 s | 63 tokens/s | all 49 |
| Auto with 16 GB kept free (like an 8 GB card) | | 9 tokens/s | 28 of 49 |
| CPU only | | about 2 minutes per reply | none |

**Tests:** the Lua test harness and suites live in the git-ignored `tests/llm/` (`tests/llm/run.sh`), with `tests/llm/uipreview/` rendering the tab's layout offscreen.

## Dev setup

llama.cpp is built with CUDA in `~/llm/llama.cpp`, outside this repo, and runs on an RTX 4090 (24 GB).

**Models** (in `~/llm/models/`):

| File | Source | Template | Notes |
|---|---|---|---|
| `Gemma4-12B-RP.i1-Q6_K.gguf` (9.8 GB) | [mradermacher](https://huggingface.co/mradermacher/Gemma4-12B-RP-i1-GGUF) | Gemma 4 | **Default for development.** |
| `gemma-4-12b-marvin-gutenberg-rp-v2.Q6_K.gguf` (9.8 GB) | [mradermacher](https://huggingface.co/mradermacher/gemma-4-12b-marvin-gutenberg-rp-v2-GGUF) | Gemma 4 | Good alternative. |
| `TheDrummer_Rocinante-XL-16B-v1-Q5_K_M.gguf` (11.7 GB) | [bartowski](https://huggingface.co/bartowski/TheDrummer_Rocinante-XL-16B-v1-GGUF) | Metharme or Mistral Tekken | Mistral Nemo based; richest prose. |
| `gemma-4-12b-it-Q6_K.gguf` (9.8 GB) | [unsloth](https://huggingface.co/unsloth/gemma-4-12b-it-GGUF) | Gemma 4 | Base model. |
| `gemma-4-12b-it-roleplay-sft-epoch2-bf16.Q6_K.gguf` (9.8 GB) | [mradermacher](https://huggingface.co/mradermacher/gemma-4-12b-it-roleplay-sft-epoch2-bf16-GGUF) | Gemma 4 | **Broken on this llama.cpp build:** gibberish even through SillyTavern, though it works in oobabooga. Don't use. |

**The game starts the server itself** (Phase 2.5). The build puts `llama-server` and its backend plug-ins in `build/llama/`, and the game starts it from there with the model chosen in the launcher, from `build/models/` (the dev models are symlinked there). Settings are in the `[LLM]` section of `settings.cfg`. The server's output goes to `~/.config/openmw/llama-server.log`.

**Hand-run server**, for testing models outside the game. The game uses it instead of starting its own while it runs on the `[LLM] port` (8080):

```
~/llm/llama.cpp/build/bin/llama-server -m ~/llm/models/Gemma4-12B-RP.i1-Q6_K.gguf -ngl 99 -c 8192 --jinja --port 8080
```

The mod uses the text-completion endpoint `/completion`. Set **AI Dialogue → Advanced → Instruct Template** to match the model: Gemma 4 for the Gemma models; Metharme or Mistral Tekken for Rocinante.

**Model comparison** (Oct 12, 2026). Every model got the same prompt built by the mod: Fargoth's card, the scene and knowledge notes, the vanilla greeting, two turns of the ring conversation, then "what can you offer me for this ring?". Each model ran five fixed seeds with the mod's samplers.
- **Gemma4-12B-RP:** 5/5 clean; the most grounded in the card (Sellus Gravius, Elone, Arrille's tradehouse, glances at the lighthouse); concise; always stops on its own.
- **marvin-gutenberg-rp-v2:** 5/5 clean, very in character.
- **Rocinante XL 16B:** 5/5 clean in both formats; the richest prose. It makes factual slips (Arrille as a woman and a "fence", "gold crowns") and writes long, so 4/5 replies hit the 170-token limit. It would want a higher reply length, and Phase 4's lorebook.
- **Base Gemma 4:** 5/5 clean but generic.
- **The first roleplay fine-tune:** 0/5, gibberish. That upload is the problem, not Gemma 4 fine-tunes in general.

**Gemma 4 needs an empty thought block before each reply** (`<|channel>thought\n<channel|>`, the `replyPrefix` in `scripts/llm/templates.lua`). Without it, replies are full of misspellings and nonsense words.

**Base model on the chat endpoint:** Gemma 4 thinks by default. Unless a `/v1/chat/completions` request includes `"chat_template_kwargs": {"enable_thinking": false}`, it can spend the whole token budget reasoning and return an empty `content`.

**SillyTavern against llama-server:** set DRY's sequence breakers to a non-empty list (for example `["\n", ":", "\"", "*"]`). llama-server rejects an empty list.

**VRAM:** with a 9.8 GB model and an 8K context, the GPU used about 13.4 GB of 24 GB in total, including about 2 GB already used by the desktop. That leaves about 10 GB for Morrowind. Rocinante Q5_K_M uses about 2 GB more.
