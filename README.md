# Guildweaver

Guildweaver is a guild operating layer for World of Warcraft: Forever. It is being built as a generic addon that guilds can pair with external services for quests, progression, rewards, roster data, and synchronization.

Holdfast is the first guild using Guildweaver, but Guildweaver itself is intentionally guild-agnostic.

## Current milestone

The first milestone establishes a reliable addon foundation:

- WoW Forever Interface 16001
- Lua 5.1-compatible code
- SavedVariables through `GuildweaverDB`
- automatic character snapshots during normal play
- automatic final snapshot on `/reload`, logout, or UI shutdown before SavedVariables are flushed
- background bridge sync with no manual export step
- `/gw` and `/guildweaver` slash commands
- a minimap launcher and an in-game dashboard (see [Interface](#interface))
- persisted window, HUD and launcher positions
- Lua syntax and lint checks in GitHub Actions

## Commands

- `/gw` toggles the Guildweaver dashboard
- `/gw settings` opens the dashboard on Settings
- `/gw guide` opens the dungeon journal on the dungeon you are in (or where it was)
- `/gw minimap` shows or hides the minimap button
- `/gw version` prints the current addon version
- `/gw snapshot` captures a diagnostic snapshot; normal synchronization does not require it
- `/gw inventory` rescans your bags and prints the inventory telemetry revision
- `/gw sync` (or `/gw capture`) records a checkpoint and reloads the UI so WoW writes it to disk for the bridge now
- `/gw fishing` prints the fishing casts and catches recorded this session and where the last catch came from
- `/gw perf` prints capture counts, timings, worst frames, work-queue state and tooltip-scan counts for this session; `/gw perf reset` clears them
- `/gw loot` shows the wishlist the website sent for this character and the loot alert settings; `/gw loot test` (or `test boe`) previews an alert; `/gw loot wishlist|boe|sound|toast on|off`, `/gw loot sound soft|bell|coin` and `/gw loot threshold <gold>` change them; `/gw loot probe` prints which loot APIs this client has; `/gw loot scan` reads the Encounter Journal's loot for the current dungeon
- `/gw reset` resets the window position
- `/gw help` prints command help

## Interface

**Minimap button.** The Guildweaver emblem on the minimap edge. Click opens or closes the dashboard; double-click opens it on Settings (a single click waits out the double-click window, so a double-click never opens and closes the window first); right-click shows quick actions (open, show or hide the dungeon HUD, start or stop a timed farming run, Sync & data, Settings, hide the button); drag moves it around the minimap. Its angle and visibility are saved. `/gw` always works, with or without it.

**Dashboard.** One window with a sidebar: **Overview** (a card per module), **Dungeons** (a dungeon journal: a card per dungeon, the client's own dungeon maps with boss pins, boss portraits, mechanics with spell icons, each boss's loot as a grid of item icons with your wishlist marked, quests, your runs, and the open run's clock with Start/Pause/Resume and End run; from the website's Dungeon Atlas, see `docs/dungeon-guide.md`), **Farming** (start or stop a timed run, elapsed time and gathers, this session's fishing), **Sync & Data** (what is waiting for the bridge, Sync now, and an Advanced section with the diagnostic commands) and **Settings**. It opens at 1050 x 700, resizes from its corner grip and remembers its size, position and last view, closes with Escape, and is built the first time it is opened. While open it updates live numbers once a second; closed it costs nothing. Guild Quests is left out of this release (`MainFrame.QUESTS_ENABLED = false`); the quest log and the quest sync behind it are unchanged and come back by flipping that flag.

**Settings** are grouped by module: the minimap button and window position; the dungeon HUD (show in dungeons, collapse in combat, lock position, default view, size, reset position); loot alerts (wishlist, valuable BoE, the value they start at, the chime); and **Record combat logs for Combat Lab** (see [Combat logging](#combat-logging)). Guildweaver's own data collection has no switch: hiding the HUD or any window never stops recording.

The look (blue-black panels, hairline borders, antique gold accents) and the controls live in `UI/Theme.lua` and `UI/Widgets.lua`, shared by every window, the HUD and the launcher. The dashboard and the menu sit on a soft "raised paper" shadow: a Gaussian falloff (`Media/Shadow.tga`, one 32x32 feathered corner, mirrored and stretched into a nine-slice) nudged 3 px down, reaching 12 px above, 16 px to the sides and 26 px below, at 32% alpha above and 55% below. The window and sidebar carry a faint tiled stone grain (`Media/Grain.tga`) at 5-7% alpha. Everything is plain frames and textures with no secure templates and no protected calls. `docs/ui-acceptance.md` is the in-game visual checklist.

## Loot alerts

When a Need/Greed roll starts, Guildweaver looks at the item once and, if it matters to this character, says so: a soft glow around the game's own roll frame, the item on a small strip under the dungeon HUD (which glows too), and one chime.

| Category | Colour | When |
| --- | --- | --- |
| Wishlist | purple | The item is on this character's gear wishlist (built on the website: Dungeon runs → Loot & wishlist) |
| Valuable BoE | gold | The roll says the item does not bind on pickup, and the website's Auction House data gives it a credible, fresh value on this character's own market at or above your threshold (10g by default) |
| Potential upgrade | blue | Reserved. Nothing raises it yet: whether an item is an upgrade depends on the build |

Wishlist beats Valuable BoE beats Potential upgrade. A wanted BoE glows purple and still shows its estimated value. The estimate is an asking price from the website, not a sale, and is shown with its age.

**One engine.** `Systems/LootAlerts.lua` evaluates an item against a list of rules and returns one alert: every matching reason, the primary one, its colour category, any value, and whether to chime. Presenters (`UI/LootAlertUI.lua`) only read the alert. Colours are in `Theme.alerts` and nowhere else; a new category is one `Register` call and one colour.

**What it never does.** It never rolls, passes or clicks anything, never calls a protected function, and never touches the game's roll frame: the glow is drawn on Guildweaver's own frame placed behind and around it, takes no mouse input and lies outside its edges. When that frame cannot be found (another loot addon replaced it), the Guildweaver notice and the chime still work. An alert means "look at this", never "this is yours".

**Where the data comes from.** The bridge writes `Data/BridgeLoot.generated.lua` (wishlists per character and a short valuable-BoE list per auction house). WoW reads it at login or `/reload` only, so a wishlist edit on the website shows up in game after the next `/reload`. The file is checked field by field and copied into SavedVariables; a missing, damaged or older file changes nothing and the last good copy keeps working offline. The logged-in character is matched by the addon's own id for it, else by name and realm.

**Wishlist drops are announced wherever they are seen**, once per drop: in a corpse's loot window (also when the corpse cannot be identified, as inside dungeons), in a Need/Greed roll, or only in the game's loot line when someone else in the group received it ("Wishlist drop · Looted by a group member"; never a name). A line for an item that a window, a roll or an earlier line already announced within 10 minutes stays quiet. When the game says this character received a wishlisted item (any "You receive loot/item" line, not only a won roll) it stops alerting until the website's next list; a new file only clears marks made before the website's data (`generatedAt`), so an item won just before a `/reload` does not alert again. Another character's wishlist never alerts: the character is matched by the add-on's id, else name and realm (a website entry without a realm must still be in the same region), else, with no realm in the game, full name within the region.

**Wishlist file contract** read from `GW.BridgeLoot` (schemaVersion 1): `digest`, `revision`, `generatedAt`, `characters[]` (`id`, `name`, `realm`, `region`, `aliases`, optional `marketKey`, `wishlist = { revision, updatedAt, items }`; items `itemId`, `itemKey`, `priority`, optional `note`, `name`, `qualityId`, `source`) and `boe`. Contract 2 adds, all optional: `contractVersion`, `writtenAt`, and per item `instanceId` and up to three `sources` (`instanceId`, `dungeon`, `boss`, `kind`, `confidence`, `npcId`); malformed sources are dropped without refusing the item. Files without them load as before.

**`/gw dungeon status`** (or `/gw dungeon check`) answers, on request only, whether dungeon collection is working this session: the instance and wing the open run recognised (instance ID, difficulty, run ID, atlas match), bosses killed and the last encounter event (started, killed or wiped), loot records queued by kind (corpses by atlas role boss/rare/other, unattributed `dungeon_loot` windows and chat lines, rolls, loot lines parsed), uncommon or better items seen that our bundled atlas does not list for that creature or dungeon ("new to our data"; unattributed ones are checked against the instance only), items still waiting for their details, the `/gw wishlist` status, what waits in the outbound queue by type, what the cap pushed out unsent this login, what the bridge's acknowledgement file confirmed at login (and the last login it confirmed anything), the release gate, and the last capture errors. Its counters are in memory, kept as records are queued; nothing is polled, scanned, saved (except the last acknowledgement time, local metadata) or sent.

**`/gw wishlist`** prints where the wishlist came from (revision, age of the website data, when the bridge wrote the file, when it loaded), this character's item count and how many were received since, and the items wanted in the instance you are in (by the website's `instanceId`/`sources` and the guide's loot lists). **`/gw wishlist test`** shows the real notice and chime for one of this character's own wishlist items (one wanted here first); nothing is recorded or marked.

**Settings** (Settings → Loot alerts): wishlist alerts, valuable BoE alerts, the BoE value they start at, and the chime. The HUD's mode is never changed and the dashboard is never opened by an alert. With the HUD off screen the notice appears as a small toast near the top of the screen (`/gw loot toast off` leaves only the chime).

**What it reports.** Each roll becomes one `loot_roll` event: the item, the dungeon, and `outcome: offered`. It becomes `won` only when the game's own "You receive loot" line for that item follows; choosing Need is not winning. It becomes `not_won` when the game's "<player> won: [item]" line names someone else (the name itself is never kept). The creature is named only when this client saw the item on exactly one corpse just before (`context.attribution = "loot_window_single_source"`, with the atlas `role` of that creature); otherwise `context.attribution = "unattributed"`. `context.encounter` is only what ended last and how long ago, never a source. The corpse's loot window stays its own `mob_loot` observation and bag changes their own inventory stream: an offer, a win and owning are never merged. An item seen only in a roll frame gets its item definition from the roll's link, like any looted item.

**Encounter Journal.** `/gw loot probe` lists which loot APIs the client has. Where the journal exists, `/gw loot scan` (in a dungeon, out of combat, journal window closed) reads each boss's loot list a step at a time on the work queue and sends one `loot_catalog_snapshot`, marked complete only if every item resolved. Scans are manual until the probe has been confirmed in the Forever client.

## Synchronization

Guildweaver is designed so players do not need to export data manually. The addon continuously updates its in-memory outbound SavedVariables state as character data changes. WoW only writes SavedVariables to disk during `/reload` and logout; the Guildweaver Bridge then notices the new revisions and sends them to the paired Holdfast service automatically. Guildweaver never reloads the UI on its own (earlier versions reloaded once after login); use `/gw sync` to write to disk immediately.

## Combat logging

Combat Lab works from WoW's own combat log files (`Logs/WoWCombatLog-*.txt`), which the Guildweaver Bridge reads on your computer. Addons cannot read combat events on Forever, so the add-on never does; it only makes sure the client writes the file. Logging is off in the client by default. On login and after every loading screen, `Systems/CombatLogging.lua` sets the `advancedCombatLogging` CVar to 1 (health, power and position in the log) and calls `LoggingCombat(true)` if logging is not already on. Every call is guarded: if the client refuses `LoggingCombat` or lacks it, one line per session asks you to type `/combatlog` once, and nothing else is printed.

The option is on by default and is in Settings as **Record combat logs for Combat Lab**. Turning it off stops Guildweaver from switching logging on; it switches logging off only if Guildweaver itself turned it on this session, never a log you started. The log files stay on your computer; the Bridge uploads only summaries of your own character. The last check is kept in `GuildweaverDB.meta.capture.combatLogging` (`enabled`, `state` = `logging`/`blocked`/`unavailable`/`off`, `logging`, `advanced`, `startedBy`, `checkedAt`) so the Bridge and the website can explain the state; it is local metadata, not telemetry, and SavedVariables remains schema 4.

## Performance

Capture work is scoped to what changed so it stays out of the way during play:

- Stat, aura and combat-rating events refresh and publish only the stats stream, coalesced to one refresh per burst and deferred until combat ends. Unit events are registered for the player only.
- Equipped items the client had not cached yet (login, a fresh cache) are requested and read again when their data arrives (`GET_ITEM_INFO_RECEIVED` / `ITEM_DATA_LOAD_RESULT`), with at most three spaced retries for clients that never send it; "Retrieving item information" placeholders are never kept as an item's tooltip. Hovering gear is never needed.
- Gear, talent and level changes re-read only the affected sections. Equipped-item tooltips are reused until the slot, its durability or weapon enchant changes; a gear swap re-renders only the changed slots and set pieces.
- Bag events re-read only the bags that changed and rescan tooltips only for items whose link, count, binding or durability changed. Money changes never read bags. All bags are re-read every 15 minutes, on entering the world and on bag swaps, to repair missed events.
- Recipe books, tooltip enrichment, item-catalog definitions and large payload fingerprints run on one work queue with a 2 ms per-frame budget and a cap of 24 work items per frame, paused in combat and idle when empty. After 30 busy frames in a row it runs every 50 ms instead of every frame. Closing or switching a profession cancels a scan in progress, so only complete books are published.
- Looting renders no tooltips. All collectors share one read of the loot window per event, and corpse and gathering records are stored at once. New items are noted and defined afterwards from the work queue: from the live loot slot if the window is still open, otherwise from the item link. Items already defined, this session or an earlier one, cost nothing. The saved corpse cache is swept at most once a minute.
- Opening a profession waits 0.75 s before scanning (a quick open/close starts nothing). A book whose profession, skill rank and recipe count match a full scan from the last 6 hours, in this session or a saved one, is not scanned again; learning a recipe forces the next scan. Profession list updates (one per craft) skip the rescan the same way. A finished scan updates the character's recipes in small steps instead of recapturing the character.
- The outbound queue drops what the bridge has delivered on the next login (`Data/BridgeAcks.generated.lua`), so SavedVariables hold only undelivered data. At its cap it is pruned in batches, not one record per write.
- Each telemetry payload is fingerprinted once per publish. Profession and inventory payloads are skipped entirely while their cache revision is unchanged, and large payloads are fingerprinted across frames.

`/gw perf` shows what the addon did this session: per-collector runs and worst times (`loot_event`, `loot_capture`, `loot_enrich`, `item_catalog`, `recipe_step`, `domain_publish`, ...), tooltip scan counts, work-queue depth, total and worst frame time, worst single step, backoffs, dropped and combat-deferred work, the five worst frames, and this addon's memory with its growth since the previous `/gw perf`. Timing uses `debugprofilestop` (falling back to `GetTimePreciseSec`), and the client's own AddOn profiler metrics are included when `C_AddOnProfiler` is available and enabled. Nothing from `/gw perf` is saved.

`test/bench/perf_bench.lua` replays common gameplay in the fake client from `test/support/wow_env.lua` against any checkout. Its numbers are synthetic and are not in-game measurements.

## Local development

Clone the repository somewhere convenient, then create a Windows directory junction from the WoW Forever addon directory to the repository.

Example PowerShell command:

```powershell
New-Item -ItemType Junction -Path "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\Guildweaver" -Target "C:\Users\Zach\Projects\guildweaver"
```

After Guildweaver appears in the in-game addon list, use `/reload` while iterating.

## Direction

The near-term build order is:

1. addon foundation
2. Blizzard-style Guild Quest Log using local mock data
3. quest state actions
4. character snapshotting
5. SavedVariables sync contract
6. companion bridge and website round trip

The addon UI should feel native to WoW rather than like a web dashboard embedded in the game.

## Farming runs and coordinates

Gathering automatically groups herb, ore, skinning and fishing loot observations into candidate runs. A gap over 10 minutes starts another run. Automatic duration is the first-to-last observed harvest window; it is always an estimate and includes travel and waiting between those observations. Short samples still contribute to yield/drop statistics.

For measured elapsed time, use **Start farming** in `/gw`, or `/gw farm start`, then **Stop farming** or `/gw farm stop`. `/gw farm` shows the mode. Travel, combat and waiting remain in elapsed time; reported AFK time is recorded separately. Missing AFK support remains unknown. Runs end on logout or UI reload so offline time is never added. `/gw sync` flushes a checkpoint via reload and therefore ends a run; stop a measured run first.

`farming_session` is an envelope-v1 event stream with cumulative sequence-numbered checkpoints every minute and a final `complete` record. Gathering events link through `context.farming.sessionId`. The session's material basis is `loot_window`: loot offered, not proof of items acquired. The website suppresses hourly rates until the run is complete, at least 20 minutes/10 harvests, and every declared harvest has synced. All timing is local/client-reported evidence, not authoritative server measurement.

Gathering locations preserve UI `mapId` and normalized `x`/`y` in `[0,1]`, rounded to five decimals, plus zone/subzone. `coordinateSystem=ui_map_normalized` and `positionKind=player_at_cast` explicitly describe the player position observed at cast time; this is approximate evidence of the source's location. Missing or invalid positions are omitted, never replaced by zero. No continuous movement trail is collected.

### Dungeon runs

Entering a dungeon or raid starts a run automatically, and a HUD shows inside instances. It has three modes: **minimized** (the clock with a status light: grey ready, green running, amber paused, gold cleared), **compact** (the default: the dungeon, the clock with **Start**/**Pause**/**Resume**, round boss frames, **XP/hr** on the left and **Wallet/hr** on the right) and **expanded** (adds **Split**, larger boss frames, time inside, deaths when there were any, XP, XP/hr, the wallet change, Wallet/hr, your best and pace, recent splits, **End run** and **Options**). Nothing is shown before it has a value: no `-/h`, no "PB: none yet". Right-click it, or use its `–`/`+` buttons, to change mode; `×` hides it for the current run (the run is still recorded; the minimap menu or the journal's run strip brings it back). In combat it collapses to minimized by default and returns to your mode afterwards; a mode you pick during a fight lasts until the fight ends. Drag it to move it unless locked; it keeps its top-left corner when the mode changes. Mode, position, size, lock and the combat preference are saved. It is a plain frame on the LOW strata (below action bars and dialogs), with no sounds, no animations and no protected calls. It is laid out only on run events; once a second only its clock text is updated, and a full refresh every 15 seconds keeps XP/hour current.

After resetting and re-entering the same dungeon, use `/gw dungeon new` to close the previous attempt and start a fresh one. Records use the timed clock and require a verified clear with one uninterrupted start. Manual starts, first pulls, and entry-timed runs have separate records.

**The timer.** The clock is the timed run, not the time since you zoned in. It is *ready* when you enter (`0:00`, "Starts on your first pull"), starts by itself the first time you enter combat or a boss encounter starts, and can be paused and resumed by hand with the **Start**/**Pause**/**Resume** button or `/gw dungeon start|stop`. **Pause** stops the clock and leaves the run open; **End run** (expanded HUD or the dashboard, click twice) or `/gw dungeon finish` closes the run. Combat never restarts a timer you paused. The last boss of the lockout stops it ("Cleared"). Boss kills and splits are stamped with the timer, so split times, pace and personal bests all compare timed runs. The run's elapsed online time since entry is still kept and sent as `durationSeconds`.

**Wallet/hr** is the wallet change (coin looted and vendor sales, minus repairs and purchases) per hour of the run, shown after five minutes and only while the wallet has moved. It is not the value of items looted and not profit; nothing is estimated from auction prices.

**Boss frames.** A row of small round frames under the clock (18 px in compact, 22 px in expanded) with a count at the end: one per boss kill (gold ring, face greyed) and per split (blue ring), the boss being fought (red ring, full colour), and an empty dark socket in a faint ring for every boss the lockout still lists. Nothing is named that the client did not name: an empty socket's tooltip just says "Boss ahead". When they do not fit, sockets go first, then the oldest kills. During a fight the boss's name and a thin health bar show under the clock. The face is the client's own portrait of the unit while it is on screen: the boss frame (`boss1`) or your target with that name for a fight, and the fight's circle becomes the kill's when the boss falls, so its face stays. A **Split** with an NPC targeted is named after it and takes its face, so bosses the client does not report still get a name and a portrait; a split with a player targeted, or none, is just "Split n". After a reload, faces show an icon instead. Hover a face for its name and time.

Commands: `/gw dungeon` shows the run, `/gw dungeon start`, `/gw dungeon stop` and `/gw dungeon timer` (toggle) control the timer, `/gw dungeon split [name]` marks a split (named after your target without a name), `/gw dungeon finish` ends it as completed, `/gw dungeon mode [min|compact|full]` sets or cycles the mode, `/gw dungeon pb` shows your best here and the pace, `/gw dungeon hud on|off` turns the tracker on or off (runs are recorded either way), `/gw dungeon reset` moves it back.

A run continues through a /reload, a disconnect or a run back from the graveyard if you are back in the same instance within 10 minutes; offline time never counts. It ends as **completed** when the dungeon is proven done (see below) or on `/gw dungeon finish`, **abandoned** when you leave and do not come back without a confirmed full clear (5-player instances without a lockout report no boss total, so leaving them ends as abandoned unless you use `/gw dungeon finish`), **interrupted** when you log out and do not return. Bosses come only from `ENCOUNTER_END`/`BOSS_KILL` when the client sends them; otherwise use splits. One kill per boss: the same encounter id, the same boss name, or (with neither) a second report within 10 seconds counts once. The combat log is never read. XP is XP gained over the run's elapsed online time (inside plus time outside between leaving and coming back), including level-ups; it is not split into quest and kill XP and is not reported at the level cap. Gold is the wallet change during the run, not profit. Deaths are your character's own, never a wipe.

**Completion and the boss registry.** The lockout's boss total counts every encounter, optional ones included, so "every boss down" alone missed real clears that skipped one (Excavation Site: Wetlands ended 3/4 and Blackfathom Deeps 6/7 although both were finished). `Data/DungeonBosses.lua` is a small, versioned list of what is actually known about a few dungeons' encounters (encounter ID, name, role: final/required/optional/unknown, and where that came from: `observed` in the Forever client or `documented` game design). Every kill gets the registry's role for its boss: **required**, **final**, **optional** (rares, side bosses) or **unknown** (not in the registry, or listed without a role). Unknown encounters are never assumed to be required or optional. A run is complete when:

- the lockout itself says every encounter is down: its complete count, or every name on its encounter list (**100% clear**, `completion.basis` `lockout` or `encounters`). The run's own kill count never proves this: a rare that is not on the lockout would stand in for a boss that is. The lockout is read again two seconds after each kill and on leaving, because it can lag behind the kill;
- every **mandatory** boss (required and final) is down (**full clear**, `required_bosses`), when the mandatory roster is known: a registry entry marked `complete = true`, or a lockout encounter list whose every name has a role in the registry. Verified when every mandatory boss matched an observed boss by encounter ID; otherwise `required_bosses_unconfirmed` (never a PB);
- the client reports the kill of the registry's final boss (**dungeon clear**): matched by an observed encounter ID it is verified (`final_boss`, eligible for personal bests); matched by name only it stays unconfirmed (`final_boss_unconfirmed`, never a PB). A final boss in the journal's classic reference data proves nothing.

Optional kills are bonus kills: they never block a clear, never count toward the mandatory bosses, and stay in the run's record (`bosses.list[].role`, `bosses.optionalDefeated`). When a run is complete the timer stops at the last boss's time (also when the lockout confirmed it a moment later), the HUD says Cleared, and the run stays open for loot until you leave the instance. Boss progress reads `3/4` only when the mandatory bosses are known, with `+1 optional` for bonus kills; otherwise it is a count next to what the lockout lists (`3 of 7 listed`), because that total includes optional encounters. A run whose kills match the lockout's count but that nothing proves is **Completion unknown** (`partial`, verification `unknown`), never a clear. Payloads and history entries add `mandatoryDefeated`, `mandatoryTotal` (absent when unknown), `optionalDefeated`, `unknownDefeated` and `coverage` (`roster`, `lockout` or `unknown`); older runs keep what they recorded and read as the lockout's count. Manual splits never count as kills, and `/gw dungeon finish` is labelled as the player's own word. `/gw dungeon bosses` prints, on request only, what the open run knows: instance ID and difficulty, the lockout's total and its encounter list (if the client has `GetInstanceLockTimeRemainingEncounter`), every encounter event with its ID and source, duplicates ignored, the registry entry, whether the final boss was recognised, and why the run is or is not complete.

**Boss portraits** come, in order, from the client's Encounter Journal (creature display IDs, where the client has the journal API; read once per instance and never in combat), a display ID in the registry (none are recorded yet), the boss's own unit while it is on screen (`boss1` or your target), and otherwise a faint skull. Bosses still ahead are named on hover only when the journal or the lockout named them.

**Personal bests** are local: the fastest clear of the same instance at the same difficulty by the same character, kept only for a verified clear (the lockout, every mandatory boss by observed encounter ID, or an observed final boss), filed per clear type (100%, full, dungeon clear), never for an unverified, hand-finished or partial run. The best shown is the timed run. Pace is shown only at checkpoints both runs recorded the same way (a boss by its encounter id, or by name; a split by its name), comparing their timer times.

**Objectives** (the manual per-character checklist) are no longer shown in the dashboard or the HUD. The saved list and the `/gw obj` commands behind it are kept, unchanged, so nothing recorded is lost.

`dungeon_run` is an envelope-v1 event stream, one stream key per run, payload schema 2. It is written when the game saves (/reload, logout) as an open checkpoint and once more when the run ends; each write has a higher `sequence`, and the website ignores anything after a finished run. Schema 2 adds `checkpoints` (boss kills and manual splits with stable ids, at most 40, kept apart from the timeline), `completion.basis` (`lockout`, `encounters`, `required_bosses`, `required_bosses_unconfirmed`, `final_boss`, `final_boss_unconfirmed`, `manual` or `none`), a `complete` timeline marker and `bosses.duplicatesIgnored`. The timer adds `timer` (`state`: ready, running or stopped; `seconds`; `starts`; `startedBy`: combat, encounter, manual or entry; `stoppedBy`: manual or complete; `startedAtOffset`), `timerAt` on every checkpoint next to its elapsed `at`, and `timer_start`/`timer_stop` timeline events. The timeline keeps at most 60 events, and the add-on keeps the last 10 runs for the window. Corpse loot and gathering inside a run carry `context.dungeonRun.runId`. A run started by an older version continues after updating: its checkpoints are rebuilt from its timeline, and its timer counts as running since entry.

Not yet verified in the live Forever client: whether Forever fires `ENCOUNTER_END`/`BOSS_KILL` in 5-player dungeons, and what it passes for encounter ids and names (without them, bosses and pace come from manual splits only, which the target-named **Split** is for); whether `boss1` exists in 5-player dungeons (otherwise the fight's face comes from your target); and that `SetPortraitTexture` with a circular mask texture renders on Forever as it does on the modern client. The boss row is drawn with plain textures and falls back to icons wherever a face cannot be drawn.

### Auction House

**Off until the website turns it on.** Auction House capture is controlled by the website's administrators, per market. The switch travels in the bridge's loot inbox (`Data/BridgeLoot.generated.lua`, field `auctionCapture = { enabled, expiresAt, markets }`), so it is read at login or `/reload` like wishlists. Capture runs only when the switch is on, has not expired (at most 7 days after the file was made) and names the auction house in use (`game:<region>:<realm>:<alliance|horde|neutral>`, the website's market key). A loot file without the field (a bridge that does not pass it on yet), a malformed field or an expired one means off. A missing file keeps the last saved switch until it expires; an older file never overrides a newer one. While off, an open auction house costs nothing: no results are read and nothing is queued. `/gw auction` shows the state, the reason and what is queued.

**Bounded queue.** At most 64 scans and 25,000 items wait for the bridge; past that the oldest scans are dropped and counted (`/gw auction`), so SavedVariables cannot grow while the website is paused. Scans older than 6 days are dropped and counted too: the website refuses observations older than 7 days. Scans queued while capture is off for their market (including everything an older version of Guildweaver queued before this one) are moved out of the outbox to `sync.auctionHeld`, which the bridge never reads, so they neither reach a paused website nor keep the bridge re-reading the save; they go back to the outbox, unchanged, at the first login where capture is on for their market. The same caps apply to held scans.

While capture is on and the auction house is open, Guildweaver records what the client already shows: commodity and item searches (every listing of that item: unit price, quantity), browse rows (the lowest price and total per item) and full scans another addon or the player ran (read a slice per frame through the work queue). It never searches, scans, buys, bids, posts or cancels, needs no other addon, and never reads seller or bidder names. Results are written as `auction_scan` events (at most 1,000 items each) a few seconds after the last search or when the auction house closes; unchanged results are not re-sent for 10 minutes. Each item says whether every listing was visible (`complete`). The market is the realm plus the house: neutral in Booty Bay, Gadgetzan and Everlook, otherwise the player's faction. If the faction cannot be read, nothing is recorded. Prices reach the website after /reload or logout, like all telemetry.

Forever's auction house is the classic browse frame. Guildweaver reads each page the player (or Auctionator, or any other addon) brings up through `AUCTION_ITEM_LIST_UPDATE` and `GetAuctionItemInfo("list", i)`, with the item's name, quality and required level. `QueryAuctionItems` is only observed with `hooksecurefunc`, after the call, to know which search and page a result belongs to: pages of one search are merged, and an item is marked complete once every page of its search was seen. A "get all" scan someone else ran is read in slices once it stops arriving and sent as one full snapshot. The modern `C_AuctionHouse` API is read too where the client has it.

Not yet verified in the live Forever client (only against a deterministic fake client): which of the two APIs Forever exposes, whether `AUCTION_ITEM_LIST_UPDATE` fires once per page or again as item details load (both are handled), and how long a "get all" scan takes to fill. To check in game: open the auction house, search "linen cloth", page through the results, close it, `/reload`, and confirm an `auction_scan` event with `query.kind = "page"` with `/gw telemetry`, then on the website's Auction House Diagnostics tab.

### Fishing

Each accepted Fishing cast is a `gathering_attempt` (`activity=cast`) and each fishing loot window a `gathering_loot` (`activity=catch`). Casts are recognized by the Classic-era rank spell ids (7620, 7731, 7732, 18248), the modern spell (131474), or the spell name. A catch is recorded once per loot window. When the client reports fishing loot (`IsFishingLoot`) but the cast was not seen, because the channel ended first or the cast started before a reload, the catch is still recorded with context read at loot time and `capture.castObserved=false`.

The source is open water unless a pool is identified. A pool tooltip under the cursor shortly before or during the cast names it (`sourceDetection=world_cursor_tooltip`). Loot from a game object other than the player's bobber (object 35591) came from a pool, so that object id identifies the pool even when no tooltip was seen (`sourceDetection=loot_source`, `sourceConfidence=confirmed`); its name comes from a pool tooltip seen earlier in the session, or is `Fishing Pool`. A bobber loot source never replaces a pool found by tooltip. The website keeps open water per map and pools per name (or object id) and map.

### Corpse loot and public item definitions

`mob_loot` reports one Creature/Vehicle source with only its assigned items from `GetLootSourceInfo` GUID/quantity pairs. Area loot splits the same item stack across sources. Missing or inconsistent assignments, non-item slots, player sources, and object/container loot do not create mob facts. Skinning remains `gathering_loot`; skinned corpses are excluded from later corpse reopens.

Reports retain the source NPC ID and, when known, a name: `nameSource = "unit"` when the exact source GUID was observed together with its name (target, mouseover, focus, nameplate or boss frame, and the target and mouseover again when the window opens); otherwise `nameSource = "npc"`, the name of another creature with the same NPC ID seen this session; otherwise no name. Addons cannot read the combat log on Forever, so the add-on does not register `COMBAT_LOG_EVENT_UNFILTERED`, and a kill the player never saw by any of those means is named only from its NPC ID, or not at all. Reports also retain the dungeon instance/difficulty, game build, locale, loot visibility, and map coordinates when available. Coordinates are normalized UI-map **player positions at looting**, not NPC spawn positions. Loot-window quantities describe what was offered, not proof of acquisition. Empty windows and unseen corpses are not zero-drop samples.

A persisted seen cache (1,000 corpses / two hours) prevents duplicate ready/opened events and reopens across reloads. Additional items or larger stacks produce cumulative revisions on the same corpse stream. The collector and website preserve maximum observed quantities rather than adding duplicate party views. Each report also carries `capture.observedAt` (server time of this revision) and, from the atlas, `source.role`: `boss` (the corpse's own loot-source GUID carries an atlas boss's NPC ID: the only confirmed boss loot), `rare`, or `other` (in a dungeon, but no atlas boss or rare: trash, or a creature the atlas lacks), with `source.roleBasis = "atlas_npc_id"`. Kill timing is never used to attribute loot.

**Unattributed dungeon loot** (`dungeon_loot`, payload schema 1). Inside dungeons the client hides creature GUIDs, so a corpse's slots often cannot be tied to it. Those items are still reported, once per window, as `dungeon_loot` with `evidence = "loot_window"`, `attribution = "unattributed"`, `attributionReason` (`source_unreadable`: no readable source at all; `source_incomplete`: sources that do not add up), `source.kind = "unknown"`, the items, `context.instance` (instance ID, difficulty), `context.dungeonRun.runId`, `context.lootMethod`, and `capture` (`inspection = "partial"`, `partialReason = "unattributed"`, `slotCount`, `observedAt`). A window whose items all sat in a window recorded in the same run within 30 minutes is that window again (LOOT_READY then LOOT_OPENED, a reopen, a reload) and is not reported twice; the cost is that two corpses with exactly the same drop that close together count once. Only party and raid instances; gathering windows (herbs, ore, skins, catches) and readable non-creature sources (chests, containers) are left out. The game's loot lines add `evidence = "chat_loot"` for uncommon or better items that no window or roll on this client showed within 10 minutes (`recipient`: `self` or `group_member`, never a name; "receives item" lines, which are quest rewards and created items, are ignored). Lines are read with the client's own format strings (`LOOT_ITEM`, `LOOT_ITEM_MULTIPLE`, `LOOT_ITEM_SELF`, `LOOT_ROLL_WON`, ...), so they work in every language. Every item a roll or a loot line shows gets its item definitions too, built from its link on the work queue (never in combat, never needing a hover; an uncached item is requested and finished on `GET_ITEM_INFO_RECEIVED`/`ITEM_DATA_LOAD_RESULT`).

`game_item_definition` is a separate envelope-v1 state stream. It scans a bare `item:<id>` reference, without character identity or item-instance links, for public base definitions. Existing rich `item_definition` records remain available to authenticated tools. Both definition streams retry after item-cache load events. Locale is additive envelope metadata; SavedVariables remains schema 4.

Live-client checks after servers return: ordinary corpse; area-loot two NPC types; shared party corpse; reopen/reload; skin a looted corpse; dungeon boss; uncached item; map with unavailable player coordinates. Inspect `/gw telemetry` and sync after a reload/logout.

## Credits and licences

Data from ForeverDB.net (https://foreverdb.net): reference drop rates and
some item facts in `Data/ForeverDB.generated.lua`, under GPL-3.0 with
ForeverDB.net's attribution term. Game data from World of Warcraft: Forever
(Blizzard Entertainment); Classic reference data from AzerothCore (GPL-2.0)
and DungeonPlanner. Details in `Licenses/README.md`; `/gw credits` in game.
