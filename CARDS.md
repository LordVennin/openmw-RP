# Task: write character cards for Morrowind NPCs

The card system is finished. This task is to write the content: one JSON card per important NPC. Read `PLAN.md` first (`CLAUDE.md` says so), especially "Character content" in the checklist and the paragraphs on `cards.lua` and `generated.lua`. You don't need to change any code; if you think the system needs a change, say so instead of making it.

## How cards work

- **One file per NPC:** `files/data/llm/cards/<record id>.json`. The record id is the NPC's editor id in lower case, spaces included, for example `fargoth.json`, `sellus gravius.json` and `hrisskar flat-foot.json`. The engine finds the card from the NPC the player is talking to (`files/data/scripts/llm/cards.lua`). If the name is wrong, the card silently never loads.
- **Format:** SillyTavern V2 (`"spec": "chara_card_v2"`, fields under `data`). V1 flat cards also load. See `files/data/llm/cards/fargoth.json`, but note that it was written before the current system and restates facts the engine already adds (see below). Rewrite it first, as the model for the rest.
- **Macros:** `{{char}}` and `{{user}}` are substituted. Refer to the player as "the stranger" or `{{user}}`, never by a name, race or class: the player can be anyone.
- **Every field is optional.** A missing field is filled from game data (`generated.lua`, `M.build`).
- **Installing:** `files/data/CMakeLists.txt` globs `llm/cards/*.json` with `CONFIGURE_DEPENDS`, so a new file needs no CMake edit. Rebuilding copies it to `build/resources/vfs/llm/cards/`.

## What the engine already gives the model (do not repeat it in a card)

The card text is added after a facts line the engine builds from the record, which is always correct:

- name, sex, race, class, and the cell the NPC is in;
- factions and ranks. Secret factions (Blades, Dark Brotherhood, Twin Lamps, Talos Cult, Sixth House, vampire clans) are described as secrets the NPC denies, unless the player is a member in good standing (`factionModes` in `generated.lua`);
- services offered (trader, trainer, spells, travel and so on).

Every turn the prompt also carries:

- the scene: place, time of day, date and weather;
- the NPC's disposition;
- the vanilla greeting the NPC just said;
- vanilla topic answers for topics that come up (`knowledge.lua`);
- lorebook entries triggered by keywords (`files/data/llm/lore/*.json`);
- directions to nearby doors and NPCs;
- fights and deaths nearby;
- the NPC's own memory of past conversations with the player (`player.lua` `histories`), including how long ago they last talked.

So a card must **not** state race, sex, class, faction, rank, services or the NPC's location, and it does not hold any conversation history. Cards are read-only; context lives in the save.

## What a card should contain

Only what the game can't know:

- **`description`**: who they are as a person, their background, what they do day to day, and their relationships with named NPCs nearby (correct names and roles). Include any secrets and how they guard them, and what they want or fear. Write in third person using `{{char}}`.
- **`personality`**: a short list of traits plus how they talk (register, verbal tics, words they use). It isn't truncated, so keep it to 2–4 sentences.
- **`scenario`**: optional. The default is "<name> is in <place> when a stranger approaches to talk." Only write one when the NPC has a standing situation, such as Fargoth meeting new arrivals. Don't assume where they are standing, because NPCs move and the place is already in the scene.
- **`mes_example`**: 2–3 short `<START>` exchanges that show the voice and how they dodge their secrets. This is the most effective field for small models.
- **`first_mes`**: usually leave it empty. The vanilla greeting is used when there is one, and `first_mes` is only a fallback.
- **`system_prompt`** and **`post_history_instructions`**: leave empty unless there is a strong reason. A card's `system_prompt` replaces the mod's default system prompt entirely.

## Size

The card gets a token budget (`budget.lua`: at least 1200 tokens on the smallest setting). The description gets 70% of it, including the engine's facts line, and `mes_example` gets 20%; anything longer is cut off. Aim for a **description of 150–300 words** and a `mes_example` of about 100 words. Shorter and sharper is better than long: the target models are 4B–16B.

## Accuracy

Cards must match vanilla Morrowind (Morrowind.esm, Tribunal.esm and Bloodmoon.esm). The model is also given the NPC's vanilla dialogue, so a card that contradicts it produces confused replies.

- Get names, sexes and relationships right. Earlier models made errors like calling Arrille (a male Altmer) a woman and a "fence".
- Don't give an NPC knowledge of quest outcomes or of main-quest secrets they wouldn't have at the start of the game. Where a quest changes them, describe their state at the start and what they react to.
- Don't invent places, items or people. Keep to what exists in the game.
- Don't put world lore in cards (the Tribunal, the Great Houses, towns). That belongs in the lorebook, so every NPC shares it. If a card needs lore that is missing, add a lorebook entry instead, in a new or existing file in `files/data/llm/lore/` (SillyTavern World Info format; see `vvardenfell_basics.json`).

Writing lorebook entries:

- Give every entry a one-line `extensions.summary`: the common knowledge, what anyone would say in passing. The `content` is the full entry, used when the entry is the subject of the conversation. Most turns only get summaries, so they matter most.
- Keep `content` to about 60–100 words. Three full entries share about 350 tokens at 8K.
- Knowledge only some NPCs would have (a house's internal politics, a guild's secrets) goes under `extensions.knownBy`, e.g. `{"factions": ["telvanni"], "cells": ["Sadrith Mora"]}`. Everyone else only gets the summary, so keep secrets out of it.
- Use SillyTavern's secondary keys for words with two meanings (Vivec the god and the city).
- Set `preventRecursion` on entries that list many other places (a town and its travel stops), and `excludeRecursion` on broad entries (Vvardenfell, the Empire) that many entries mention.
- Keys are whole words in any case: add the forms people say ("Balmora", "Odai").
- Don't write routes or travel times between towns into lore: the `[Travel]` note works them out from the game's cells and travel services. Routes live in `files/data/llm/travel/vanilla.json`, regenerated with `python3 -I tests/llm/tools/esmtravel.py files/data/llm/travel/vanilla.json Morrowind.esm Tribunal.esm Bloodmoon.esm`.

To check record ids and vanilla dialogue:

- The game data is in `/mnt/33e78872-df73-4175-8bbe-3cc652b3d15b/Morrowind/Data Files`.
- `python3 -I tests/llm/tools/esmdial.py <file.esm> "<topic>" [npc id ...]` dumps a topic's lines and the named NPC records.
- In-game, clicking an NPC with the console open shows its id.

## Order of work

1. Rewrite `fargoth.json` to the rules above and have the user try it in-game before going further.
2. Seyda Neen: Sellus Gravius, Arrille, Elone, Hrisskar Flat-Foot, then the rest of the village.
3. Balmora's quest givers and faction leaders: Caius Cosades, Nine-Toes, the guild stewards, Hasphat Antabolis and others.
4. Then whoever the user asks for.

Check each file with `python3 -m json.tool <file> > /dev/null`. Commit in small batches (one town at a time), with the commit message saying which NPCs were added. Don't add cards to `PLAN.md` one by one; tick or update the "Character content" item when a town is done.
