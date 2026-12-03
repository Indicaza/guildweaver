-- Dungeon loot in the fake client, the way Forever really behaves inside a
-- dungeon: creature GUIDs are secret (references/DungeonPlanner/docs/
-- COMPATIBILITY.md), so a corpse's loot window often cannot be tied to its
-- creature. Seeing an item drop must still be enough: a loot window, a
-- Need/Greed roll or the game's loot line each record it once, with the
-- dungeon and run it dropped in, never with a guessed source or another
-- player's name, and every item seen gets its definition without a hover.

local Env = dofile("test/support/wow_env.lua")

local function equal(actual, expected, label)
    if actual ~= expected then error((label or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

local function truthy(value, label)
    if not value then error((label or "value") .. ": expected truthy value", 2) end
end

local function falsy(value, label)
    if value then error((label or "value") .. ": expected nil or false, got " .. tostring(value), 2) end
end

local DEADMINES = { name = "The Deadmines", type = "party", difficultyId = 1, difficultyName = "Normal", maxPlayers = 5, id = 36 }
-- A value the client hides: any comparison or arithmetic on it would raise.
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })

local world

local function link(itemId, name, quality)
    local colors = { [1] = "ffffffff", [2] = "ff1eff00", [3] = "ff0070dd" }
    return "|c" .. colors[quality] .. "|Hitem:" .. itemId .. ":0:0:0:0:0:0:0|h[" .. name .. "]|h|r"
end

local ITEMS = {
    barb = { 5191, "Cruel Barb", 3, "Weapon" },
    shield = { 6694, "Phantom Shield", 3, "Armor" },
    cape = { 5193, "Cape of the Brotherhood", 2, "Armor" },
    staff = { 1155, "Rod of the Sleepwalker", 2, "Weapon" },
    belt = { 10399, "Blackened Defias Belt", 2, "Armor" },
    linen = { 2589, "Linen Cloth", 1, "Trade Goods" },
}

local function boot(options)
    options = options or {}
    local env = Env.new()
    for _, item in pairs(ITEMS) do
        env.items[item[1]] = { itemId = item[1], name = item[2], quality = item[3], class = item[4], equipLocation = "", icon = 135000 + item[1] % 1000 }
    end
    local addon = env:load()
    local G = _G
    world = { instance = DEADMINES, sounds = {}, rolls = {}, secretSources = true }
    G.IsInInstance = function() return world.instance ~= nil, world.instance and world.instance.type or "none" end
    G.GetInstanceInfo = function()
        local instance = world.instance
        if not instance then return "Westfall", "none", 0, "", 0, 0, false, 0 end
        return instance.name, instance.type, instance.difficultyId, instance.difficultyName, instance.maxPlayers, 0, false, instance.id
    end
    G.UnitXP = function() return 1000 end
    G.UnitXPMax = function() return 5000 end
    G.GetMaxPlayerLevel = function() return 60 end
    G.GetNumGroupMembers = function() return 5 end
    G.GetLootMethod = function() return "group" end
    G.GetInstanceLockTimeRemaining = function() return 3600, false, 3, 0 end
    G.PlaySound = function(id) table.insert(world.sounds, id) end
    G.issecretvalue = function(value) return value == SECRET end
    -- Inside the dungeon every loot source GUID is secret.
    local realSources = G.GetLootSourceInfo
    G.GetLootSourceInfo = function(slot)
        if world.secretSources then
            local entry = env.loot and env.loot[slot]
            return SECRET, entry and entry.quantity
        end
        return realSources(slot)
    end
    G.GetLootRollItemLink = function(rollId) local roll = world.rolls[rollId]; return roll and roll.link end
    G.GetLootRollItemInfo = function(rollId)
        local roll = world.rolls[rollId]
        if not roll then return nil end
        return roll.icon, roll.name, 1, roll.quality, true
    end
    G.LOOT_ITEM = options.lootItem or "%s receives loot: %s."
    G.LOOT_ROLL_WON = "%s won: %s"
    if options.inbox ~= false then
        local holder = {}
        assert(loadfile("test/fixtures/BridgeLoot.generated.lua"))("Guildweaver", holder)
        addon.BridgeLoot = holder.BridgeLoot
    end
    if options.db then GuildweaverDB = options.db end
    env:login()
    env:dispatch("PLAYER_ENTERING_WORLD", false, false)
    env:advance(3)
    return env, addon
end

local function slot(which, quantity, source)
    local item = ITEMS[which]
    return { link = link(item[1], item[2], item[3]), quantity = quantity or 1, source = source }
end

local function openLoot(env, slots)
    env.loot = slots
    env:dispatch("LOOT_READY", false)
    env:dispatch("LOOT_OPENED", false)
end

local function closeLoot(env)
    env.loot = nil
    env:dispatch("LOOT_CLOSED")
end

local function streams(env, prefix)
    local found = {}
    for key, record in pairs(env:telemetry()) do
        if key:find(prefix, 1, true) == 1 then table.insert(found, record) end
    end
    table.sort(found, function(a, b) return a.envelope.payload.observationId < b.envelope.payload.observationId end)
    return found
end

local function serialize(value, seen)
    seen = seen or {}
    if type(value) ~= "table" then return tostring(value) end
    if seen[value] then return "" end
    seen[value] = true
    local parts = {}
    for key, inner in pairs(value) do table.insert(parts, tostring(key) .. "=" .. serialize(inner, seen)) end
    return table.concat(parts, ",")
end

-- 1. A loot window whose sources are secret: recorded as unattributed dungeon loot -------
do
    local env, addon = boot()
    local run = addon.DungeonSessions.Context()
    truthy(run and run.runId, "a dungeon run is open")
    openLoot(env, { slot("barb"), slot("linen", 2) })
    equal(#streams(env, "mob_loot:"), 0, "no creature fact without a readable corpse")
    local records = streams(env, "dungeon_loot:")
    equal(#records, 1, "one window, one record (LOOT_READY and LOOT_OPENED are the same window)")
    local envelope = records[1].envelope
    local payload = envelope.payload
    equal(envelope.eventType, "dungeon_loot")
    equal(payload.evidence, "loot_window")
    equal(payload.attribution, "unattributed", "nothing guessed about the source")
    equal(payload.attributionReason, "source_unreadable")
    equal(payload.source.kind, "unknown")
    equal(payload.context.instance.instanceId, 36, "the dungeon")
    equal(payload.context.instance.difficultyId, 1, "its difficulty")
    equal(payload.context.dungeonRun.runId, run.runId, "the run it dropped in")
    equal(payload.capture.inspection, "partial", "never a complete inspection: no drop-rate denominator")
    equal(payload.capture.observedAt, env.serverTime)
    truthy(envelope.gameBuild, "game build")
    equal(envelope.realm, "Live Realm", "realm")
    truthy(envelope.region ~= nil, "region")
    equal(envelope.capturedAt, env.serverTime, "observation time")
    equal(#payload.outputs, 2)
    equal(payload.outputs[1].itemId, 2589)
    equal(payload.outputs[1].quantity, 2)
    equal(payload.outputs[2].itemId, 5191)

    -- The wishlisted barb alerts once, on sight, without a hover or a roll.
    equal(#world.sounds, 1, "a wishlist chime for the drop")
    truthy(addon.LootAlertUI.entries and addon.LootAlertUI.entries[1] and addon.LootAlertUI.entries[1].item.itemId == 5191,
        "a wishlist notice for the drop")

    -- Reopened (someone took the cloth): the same window, nothing new.
    closeLoot(env)
    env:advance(5)
    openLoot(env, { slot("barb") })
    equal(#streams(env, "dungeon_loot:"), 1, "a reopened window is not a second drop")
    equal(#world.sounds, 1, "and does not alert again")
    closeLoot(env)

    -- The run is counted as having loot.
    local observed = 0
    for _, active in pairs(GuildweaverDB.dungeon.active) do
        if active.runId == run.runId then observed = active.lootObservations or 0 end
    end
    truthy(observed >= 1, "the run notes its loot")

    -- After a reload the window is still known.
    env:dispatch("PLAYER_LOGOUT")
    local env2 = boot({ db = GuildweaverDB })
    openLoot(env2, { slot("barb") })
    equal(#streams(env2, "dungeon_loot:"), 1, "a reload does not make an old window new")
    closeLoot(env2)

    -- A different corpse with other items is a new window.
    openLoot(env2, { slot("belt") })
    equal(#streams(env2, "dungeon_loot:"), 2, "a new window")
    closeLoot(env2)
end

-- 2. Readable sources: mob_loot as before, with the atlas role of the corpse --------------
do
    local env = boot({ inbox = false })
    world.secretSources = false
    local VANCLEEF = "Creature-0-1-36-3-639-000010"
    local MINER = "Creature-0-1-36-3-3586-000011"
    local TRASH = "Creature-0-1-36-3-657-000012"
    openLoot(env, { slot("staff", 1, VANCLEEF) })
    closeLoot(env)
    openLoot(env, { slot("cape", 1, MINER) })
    closeLoot(env)
    openLoot(env, { slot("linen", 1, TRASH) })
    closeLoot(env)
    local function source(guid)
        local record = env:stream("mob_loot:")
        for key, value in pairs(env:telemetry()) do
            if key:find(guid, 1, true) then record = value end
        end
        return record.envelope.payload.source, record.envelope.payload
    end
    local boss, payload = source(VANCLEEF)
    equal(boss.role, "boss", "VanCleef's corpse is a confirmed boss: its own loot source GUID")
    equal(boss.roleBasis, "atlas_npc_id")
    equal(payload.capture.attribution, "loot_source_pairs", "the attribution the website already checks")
    equal(payload.context.instance.instanceId, 36)
    equal(source(MINER).role, "rare")
    equal(source(TRASH).role, "other", "not a boss or rare of the atlas: never called a boss")
    equal(#streams(env, "dungeon_loot:"), 0, "attributed corpses are not unattributed loot too")
end

-- 3. Not dungeon loot: outside instances, gathering windows, fishing ---------------------
do
    local env, addon = boot({ inbox = false })
    world.instance = nil
    openLoot(env, { slot("cape") })
    closeLoot(env)
    equal(#streams(env, "dungeon_loot:"), 0, "an unmapped window in the open world is nobody's dungeon loot")

    world.instance = DEADMINES
    -- A herb or a vein inside the dungeon: the gathering collector claimed the window.
    env.loot = { slot("linen") }
    addon.GatheringTelemetry.gatheringWindowOpen = true
    env:dispatch("LOOT_OPENED", false)
    equal(#streams(env, "dungeon_loot:"), 0, "a gathering window is not dungeon loot")
    closeLoot(env)
    falsy(addon.GatheringTelemetry.GatheringWindowOpen(), "the claim ends with the window")

    _G.IsFishingLoot = function() return true end
    openLoot(env, { slot("linen") })
    closeLoot(env)
    _G.IsFishingLoot = nil
    equal(#streams(env, "dungeon_loot:"), 0, "a catch is not dungeon loot")
end

-- 4. A roll for an item the client has not cached: the item still gets its definition -----
do
    local env, addon = boot({ inbox = false })
    env.uncached[6694] = true
    env.retrievingPlaceholder = true
    world.rolls[7] = { link = link(6694, "Phantom Shield", 3), name = "Phantom Shield", quality = 3, icon = 135694 }
    env:resetCalls()
    env:dispatch("START_LOOT_ROLL", 7, 60000)
    local roll = addon.LootRolls.active[7]
    truthy(roll and roll.item, "the roll is resolved from its link")
    equal(roll.context.attribution, "unattributed", "no corpse window named it")
    env:advance(2)
    falsy(env:stream("item_definition:item:6694"), "no definition from a placeholder tooltip")
    falsy(env:stream("game_item_definition:item:6694"), "no base definition from a placeholder either")
    truthy(env:callCount("RequestLoadItemDataByID") >= 1, "the item's data is requested")

    env.uncached[6694] = nil
    env:dispatch("GET_ITEM_INFO_RECEIVED", 6694, true)
    env:advance(2)
    local definition = env:stream("item_definition:item:6694")
    truthy(definition, "the definition arrives with the item's data, no hover")
    equal(definition.envelope.payload.item.name, "Phantom Shield")
    truthy(addon.ItemTelemetry.IsFullTooltip(definition.envelope.payload.item.tooltip), "with its rendered tooltip")
    truthy(env:stream("game_item_definition:item:6694"), "and the public base definition")
end

-- 5. In combat a roll queues nothing; its item is defined once the fight ends ------------
do
    local env, addon = boot({ inbox = false })
    env.inCombat = true
    env:dispatch("PLAYER_REGEN_DISABLED")
    world.rolls[8] = { link = link(5193, "Cape of the Brotherhood", 2), name = "Cape of the Brotherhood", quality = 2, icon = 135193 }
    env:dispatch("START_LOOT_ROLL", 8, 60000)
    equal(addon.WorkQueue.Size(), 0, "nothing queued in the fight")
    env:advance(2)
    falsy(env:stream("item_definition:item:5193"), "nothing built in the fight")
    env.inCombat = false
    env:dispatch("PLAYER_REGEN_ENABLED")
    env:advance(3)
    truthy(env:stream("item_definition:item:5193"), "built after the fight")
    truthy(env:stream("game_item_definition:item:5193"))
end

-- 6. Loot lines: seen in chat is seen, but never with a name --------------------------------
do
    local env, addon = boot({ inbox = false })
    -- Fern loots a green from a corpse this client never opened.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(10399, "Blackened Defias Belt", 2) .. ".")
    local records = streams(env, "dungeon_loot:")
    equal(#records, 1, "the drop is recorded")
    local payload = records[1].envelope.payload
    equal(payload.evidence, "chat_loot")
    equal(payload.attribution, "unattributed")
    equal(payload.recipient, "group_member", "who got it: only that it was not this character")
    equal(payload.outputs[1].itemId, 10399)
    equal(payload.outputs[1].qualityId, 2)
    equal(payload.context.instance.instanceId, 36)
    falsy(serialize(records[1]):find("Fern", 1, true), "the other player's name is nowhere in the record")
    env:advance(2)
    truthy(env:stream("item_definition:item:10399"), "an item seen only in chat gets its definition")

    -- The same drop announced again is not a second drop.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(10399, "Blackened Defias Belt", 2) .. ".")
    equal(#streams(env, "dungeon_loot:"), 1)
    -- Cloth and junk that group members loot are not recorded from chat.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(2589, "Linen Cloth", 1) .. "x3.")
    equal(#streams(env, "dungeon_loot:"), 1, "common items are not chat evidence")
    -- Quest rewards and created items ("receives item") are no drop.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives item: " .. link(1155, "Rod of the Sleepwalker", 2) .. ".")
    equal(#streams(env, "dungeon_loot:"), 1, "pushed items are not dungeon loot")

    -- A roll this client saw: the chat that follows is the same drop, and
    -- the roll is closed as not won, with nobody's name.
    world.rolls[9] = { link = link(5193, "Cape of the Brotherhood", 2), name = "Cape of the Brotherhood", quality = 2, icon = 135193 }
    env:dispatch("START_LOOT_ROLL", 9, 60000)
    env:dispatch("CANCEL_LOOT_ROLL", 9)
    env:dispatch("CHAT_MSG_LOOT", "Fern won: " .. link(5193, "Cape of the Brotherhood", 2))
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(5193, "Cape of the Brotherhood", 2) .. ".")
    equal(#streams(env, "dungeon_loot:"), 1, "a rolled item is the roll's record, not chat evidence")
    local roll
    for key, record in pairs(env:telemetry()) do
        if key:find("loot_roll:", 1, true) == 1 then roll = record end
    end
    equal(roll.envelope.payload.outcome, "not_won", "someone else won it")
    equal(roll.revision, 2, "the same roll, updated")
    falsy(serialize(roll):find("Fern", 1, true), "the winner's name is not reported")
    falsy(addon.LootSync.IsAcquired("i:5193"), "someone else's win is not this character's")

    -- Outside the dungeon, chat is no dungeon evidence.
    world.instance = nil
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(6694, "Phantom Shield", 3) .. ".")
    equal(#streams(env, "dungeon_loot:"), 1)
end

-- 7. The client's own format strings, in any language and argument order ----------------
do
    local env, addon = boot({ inbox = false, lootItem = "%2$s wurde von %1$s erbeutet." })
    local line = addon.LootRolls.ParseLootMessage(link(10399, "Blackened Defias Belt", 2) .. " wurde von Fern erbeutet.")
    truthy(line, "a reordered localized line parses")
    equal(line.itemId, 10399)
    equal(line.who, "other")
    equal(line.kind, "loot")
    falsy(line.name, "the player's name is not returned")
    local mine = addon.LootRolls.ParseLootMessage("You receive loot: " .. link(2589, "Linen Cloth", 1) .. "x5.")
    equal(mine.who, "self")
    equal(mine.quantity, 5, "the stacked form keeps its count")
    local won = addon.LootRolls.ParseLootMessage("You won: " .. link(5193, "Cape of the Brotherhood", 2))
    equal(won.who, "self", "\"You won\" is not someone called You")
    equal(won.kind, "won")
    falsy(addon.LootRolls.ParseLootMessage("Fern receives loot: 12 Silver."), "a line without an item")
    env:dispatch("CHAT_MSG_LOOT", nil)
    env:dispatch("CHAT_MSG_LOOT", SECRET)
end

print("dungeon loot capture spec passed")
