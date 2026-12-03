-- A whole Deadmines run in the fake Forever client, end to end: enter the
-- instance, kill trash, kill a boss, open its loot window, group rolls that
-- other players win, auto-loot, a cold item cache, a /reload and a
-- disconnect mid-run, then leave. Inside the dungeon every creature GUID is
-- secret and there is no combat log, as on Forever. Nothing here hovers,
-- targets or mouses over anything.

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
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })

local function link(itemId, name, quality)
    local colors = { [0] = "ff9d9d9d", [1] = "ffffffff", [2] = "ff1eff00", [3] = "ff0070dd" }
    return "|c" .. colors[quality] .. "|Hitem:" .. itemId .. ":0:0:0:0:0:0:0|h[" .. name .. "]|h|r"
end

local ITEMS = {
    barb = { 5191, "Cruel Barb", 3, "Weapon" },
    shield = { 6694, "Phantom Shield", 3, "Armor" },
    cape = { 5193, "Cape of the Brotherhood", 2, "Armor" },
    belt = { 10399, "Blackened Defias Belt", 2, "Armor" },
    staff = { 1155, "Rod of the Sleepwalker", 2, "Weapon" },
    linen = { 2589, "Linen Cloth", 1, "Trade Goods" },
    junk = { 3363, "Frayed Belt", 0, "Armor" },
    pants = { 10400, "Blackened Defias Leggings", 2, "Armor" },
}

local function itemLink(which)
    local item = ITEMS[which]
    return link(item[1], item[2], item[3])
end

local world

local function boot(options)
    options = options or {}
    local env = Env.new()
    for _, item in pairs(ITEMS) do
        env.items[item[1]] = { itemId = item[1], name = item[2], quality = item[3], class = item[4], equipLocation = "", icon = 135000 + item[1] % 1000 }
    end
    for itemId in pairs(options.uncached or {}) do env.uncached[itemId] = true end
    env.retrievingPlaceholder = true
    if options.time then env.time, env.serverTime = options.time, options.serverTime end
    local addon = env:load()
    local G = _G
    world = { instance = options.instance, sounds = {}, rolls = {} }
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
    -- No combat log on Forever: registering it is refused.
    -- Inside the dungeon every loot source GUID is secret.
    G.GetLootSourceInfo = function(slot)
        local entry = env.loot and env.loot[slot]
        if not entry then return nil end
        return SECRET, entry.quantity
    end
    G.GetLootRollItemLink = function(rollId) local roll = world.rolls[rollId]; return roll and roll.link end
    G.GetLootRollItemInfo = function(rollId)
        local roll = world.rolls[rollId]
        if not roll then return nil end
        return roll.icon, roll.name, 1, roll.quality, roll.bop ~= false
    end
    G.LOOT_ITEM_SELF = "You receive loot: %s."
    G.LOOT_ITEM = "%s receives loot: %s."
    G.LOOT_ROLL_WON = "%s won: %s"
    G.LOOT_ROLL_YOU_WON = "You won: %s"
    local holder = {}
    assert(loadfile("test/fixtures/BridgeLoot.generated.lua"))("Guildweaver", holder)
    addon.BridgeLoot = holder.BridgeLoot
    if options.db then GuildweaverDB = options.db end
    if options.reload then
        -- The loading screen has just ended: nothing has run on a timer yet.
        env:dispatch("ADDON_LOADED", "Guildweaver")
        env:dispatch("PLAYER_LOGIN")
        env:dispatch("PLAYER_ENTERING_WORLD", false, true)
        env:advance(0.1)
    else
        env:login()
    end
    return env, addon
end

local function enter(env, instance)
    world.instance = instance
    env:dispatch("PLAYER_ENTERING_WORLD", false, false)
    env:advance(3)
end

local function slot(which, quantity)
    return { link = itemLink(which), quantity = quantity or 1 }
end

-- A corpse's window: LOOT_READY then LOOT_OPENED, as the client fires them.
local function openLoot(env, slots, autoLoot)
    env.loot = slots
    env:dispatch("LOOT_READY", autoLoot == true)
    env:dispatch("LOOT_OPENED", autoLoot == true)
end

-- Takes every slot the player can (or the auto-loot does), then closes.
local function lootAll(env)
    for index = #(env.loot or {}), 1, -1 do
        table.remove(env.loot, index)
        env:dispatch("LOOT_SLOT_CLEARED", index)
    end
    env.loot = nil
    env:dispatch("LOOT_CLOSED")
end

local function close(env)
    env.loot = nil
    env:dispatch("LOOT_CLOSED")
end

local function records(env, prefix)
    local found = {}
    for key, record in pairs(env:telemetry()) do
        if key:find(prefix, 1, true) == 1 then
            record.key = key
            table.insert(found, record)
        end
    end
    table.sort(found, function(a, b) return a.key < b.key end)
    return found
end

local function chat(env, message)
    env:dispatch("CHAT_MSG_LOOT", message)
end

-- Every dungeon loot event names the dungeon and the run it dropped in.
local function assertDungeonIdentity(env, runId)
    local checked = 0
    for _, prefix in ipairs({ "dungeon_loot:", "loot_roll:", "mob_loot:" }) do
        for _, record in ipairs(records(env, prefix)) do
            local context = record.envelope.payload.context
            truthy(context and context.instance, record.key .. ": instance")
            equal(context.instance.instanceId, 36, record.key .. ": instanceId")
            equal(context.instance.name, "The Deadmines", record.key .. ": instance name")
            equal(context.instance.difficultyId, 1, record.key .. ": difficulty")
            truthy(context.dungeonRun, record.key .. ": run")
            equal(context.dungeonRun.runId, runId, record.key .. ": runId")
            checked = checked + 1
        end
    end
    return checked
end

local function outputIds(record)
    local ids = {}
    for _, output in ipairs(record.envelope.payload.outputs) do table.insert(ids, output.itemId .. "x" .. output.quantity) end
    return table.concat(ids, ",")
end

-- 1. A full run: trash, boss, rolls, chat, cold cache, /reload, disconnect, leave ---------
do
    local env, addon = boot({ uncached = { [6694] = true } })
    equal(addon.DungeonSessions.Context(), nil, "no run in Westfall")

    enter(env, DEADMINES)
    local context = addon.DungeonSessions.Context()
    truthy(context and context.runId, "entering the Deadmines opens a run")
    local runId = context.runId

    -- Trash: two Defias each drop one Linen Cloth. Two corpses, two drops.
    env:dispatch("PLAYER_REGEN_DISABLED")
    env:advance(10)
    env:dispatch("PLAYER_REGEN_ENABLED")
    openLoot(env, { slot("linen") })
    lootAll(env)
    env:advance(4)
    openLoot(env, { slot("linen") })
    lootAll(env)
    local windows = records(env, "dungeon_loot:")
    equal(#windows, 2, "two trash corpses with the same single item are two drops")
    equal(#records(env, "mob_loot:"), 0, "no creature is named from a secret GUID")

    -- A corpse whose window is closed with an item left in it, then
    -- reopened: the same window, not another drop.
    openLoot(env, { slot("junk"), slot("linen", 2) })
    table.remove(env.loot, 1)
    env:dispatch("LOOT_SLOT_CLEARED", 1)
    close(env)
    env:advance(2)
    openLoot(env, { slot("linen", 2) })
    close(env)
    equal(#records(env, "dungeon_loot:"), 3, "a reopened corpse is not a second drop")

    -- Auto-loot: the window opens and empties in the same moment.
    openLoot(env, { slot("linen"), slot("junk") }, true)
    lootAll(env)
    equal(#records(env, "dungeon_loot:"), 4, "auto-looted corpses are recorded")

    -- The first boss: Rhahk'Zor. Encounter events, no combat log.
    env:dispatch("ENCOUNTER_START", 1443, "Rhahk'Zor", 1, 5)
    env:advance(20)
    env:dispatch("ENCOUNTER_END", 1443, "Rhahk'Zor", 1, 5, 1)
    env:dispatch("BOSS_KILL", 1443, "Rhahk'Zor")
    env:advance(1)

    -- Its window: three items above the threshold go to Need/Greed and
    -- linen below it. Nobody hovers anything.
    openLoot(env, { slot("barb"), slot("cape"), slot("belt"), slot("linen") })
    local bossWindow = records(env, "dungeon_loot:")
    equal(#bossWindow, 5, "the boss window is one record")
    local bossRecord = nil
    for _, record in ipairs(bossWindow) do
        if outputIds(record):find("5191", 1, true) then bossRecord = record end
    end
    truthy(bossRecord, "the boss window holds the barb")
    equal(outputIds(bossRecord), "2589x1,5191x1,5193x1,10399x1", "every item in the window")
    equal(bossRecord.envelope.payload.attribution, "unattributed", "no guessed creature, boss or not")
    falsy(bossRecord.envelope.payload.source.npcId, "no creature id")
    equal(#world.sounds, 1, "the wishlisted barb chimes once, on sight")

    world.rolls[11] = { link = itemLink("barb"), name = "Cruel Barb", quality = 3, icon = 135191 }
    world.rolls[12] = { link = itemLink("cape"), name = "Cape of the Brotherhood", quality = 2, icon = 135193 }
    world.rolls[13] = { link = itemLink("belt"), name = "Blackened Defias Belt", quality = 2, icon = 135399 }
    env:dispatch("START_LOOT_ROLL", 11, 60000)
    env:dispatch("START_LOOT_ROLL", 12, 60000)
    env:dispatch("START_LOOT_ROLL", 13, 60000)
    -- Some clients fire it twice.
    env:dispatch("START_LOOT_ROLL", 12, 60000)
    close(env)
    -- Reopened while the rolls run: still the same window.
    openLoot(env, { slot("barb"), slot("cape"), slot("belt") })
    close(env)
    equal(#records(env, "dungeon_loot:"), 5, "the boss window reopened is not a second drop")
    equal(#records(env, "loot_roll:"), 3, "three rolls, one record each")
    equal(#world.sounds, 1, "the barb's roll does not chime a second time")

    -- Fern wins the cape, the belt goes to Moss, Rook wins the barb.
    env:advance(30)
    chat(env, "Fern won: " .. itemLink("cape"))
    chat(env, "Fern receives loot: " .. itemLink("cape") .. ".")
    chat(env, "Moss won: " .. itemLink("belt"))
    chat(env, "Moss receives loot: " .. itemLink("belt") .. ".")
    chat(env, "You won: " .. itemLink("barb"))
    chat(env, "You receive loot: " .. itemLink("barb") .. ".")
    env:dispatch("CANCEL_LOOT_ROLL", 11)
    env:dispatch("CANCEL_LOOT_ROLL", 12)
    env:dispatch("CANCEL_LOOT_ROLL", 13)
    equal(#records(env, "dungeon_loot:"), 5, "a roll's winner line is the roll's drop, not new chat evidence")
    local outcomes = {}
    for _, record in ipairs(records(env, "loot_roll:")) do
        local payload = record.envelope.payload
        outcomes[payload.item.itemId] = payload.outcome
    end
    equal(outcomes[5193], "not_won", "the cape went to someone else, and is still recorded")
    equal(outcomes[10399], "not_won", "the belt went to someone else")
    equal(outcomes[5191], "won", "the barb is this character's")
    truthy(addon.LootSync.IsAcquired("i:5191"), "the won wishlist item is acquired")
    for _, record in ipairs(records(env, "loot_roll:")) do
        local text = record.envelope.payload.context
        falsy(text.source, "a roll from an unreadable window names no creature")
        equal(text.attribution, "unattributed")
    end

    -- A drop this client never saw: Fern loots a wishlisted shield from a
    -- corpse here (round robin). The item is not in this client's cache.
    chat(env, "Fern receives loot: " .. itemLink("shield") .. ".")
    local chatRecords = {}
    for _, record in ipairs(records(env, "dungeon_loot:")) do
        if record.envelope.payload.evidence == "chat_loot" then table.insert(chatRecords, record) end
    end
    equal(#chatRecords, 1, "another player's loot line is recorded")
    equal(chatRecords[1].envelope.payload.outputs[1].itemId, 6694)
    equal(chatRecords[1].envelope.payload.recipient, "group_member")
    equal(#world.sounds, 2, "the wishlisted shield chimes once")
    chat(env, "Fern receives loot: " .. itemLink("shield") .. ".")
    equal(#world.sounds, 2, "and not again for the same line")
    env:advance(3)
    falsy(env:stream("item_definition:item:6694"), "no definition from an uncached item")
    env.uncached[6694] = nil
    env:dispatch("GET_ITEM_INFO_RECEIVED", 6694, true)
    env:advance(3)
    local definition = env:stream("item_definition:item:6694")
    truthy(definition, "the cold item is defined when its data arrives, without a hover")
    equal(definition.envelope.payload.item.name, "Phantom Shield")
    truthy(env:stream("item_definition:item:5193"), "items seen only in a window or roll are defined too")

    -- The boss loot is counted on the run.
    local identityChecked = assertDungeonIdentity(env, runId)
    truthy(identityChecked >= 9, "every loot event carries the dungeon and run")

    -- A roll still running when the player reloads.
    world.rolls[14] = { link = itemLink("pants"), name = "Blackened Defias Leggings", quality = 2, icon = 135400 }
    env:dispatch("START_LOOT_ROLL", 14, 60000)
    local pantsKey = nil
    for _, record in ipairs(records(env, "loot_roll:")) do
        if record.envelope.payload.item.itemId == 10400 then pantsKey = record.key end
    end
    truthy(pantsKey, "the leggings roll is recorded")

    -- /reload: the game saves, the add-on loads again, the run continues.
    local keysBefore = {}
    for key in pairs(env:telemetry()) do keysBefore[key] = true end
    env:dispatch("PLAYER_LOGOUT")
    local saved = GuildweaverDB
    env, addon = boot({ db = saved, instance = DEADMINES, time = env.time + 5, serverTime = env.serverTime + 5, reload = true })
    -- Immediately after the loading screen, before the run is re-evaluated:
    -- loot already belongs to the run.
    openLoot(env, { slot("staff") })
    lootAll(env)
    local staff = nil
    for _, record in ipairs(records(env, "dungeon_loot:")) do
        if outputIds(record) == "1155x1" then staff = record end
    end
    truthy(staff, "loot right after a reload is recorded")
    truthy(staff.envelope.payload.context.dungeonRun, "with its run")
    equal(staff.envelope.payload.context.dungeonRun.runId, runId, "the same run as before the reload")
    env:advance(3)
    equal(addon.DungeonSessions.Context().runId, runId, "the run continues after the reload")
    -- The roll from before the reload is decided after it: Fern wins.
    chat(env, "Fern won: " .. itemLink("pants"))
    chat(env, "Fern receives loot: " .. itemLink("pants") .. ".")
    local pants = env:telemetry()[pantsKey]
    equal(pants.envelope.payload.outcome, "not_won", "a roll decided after a reload is closed under its own key")
    equal(pants.revision, 2, "the same roll, updated")
    -- A line repeated after the reload for a drop recorded before it.
    chat(env, "Fern receives loot: " .. itemLink("shield") .. ".")
    chat(env, "Moss receives loot: " .. itemLink("belt") .. ".")
    local chatAfter = 0
    for _, record in ipairs(records(env, "dungeon_loot:")) do
        if record.envelope.payload.evidence == "chat_loot" then chatAfter = chatAfter + 1 end
    end
    equal(chatAfter, 1, "a drop recorded before the reload is not recorded again after it")
    equal(#world.sounds, 0, "nor announced again")
    -- The boss window reopened after the reload.
    openLoot(env, { slot("linen") })
    close(env)
    equal(#records(env, "dungeon_loot:"), 7, "a window from before the reload is not new after it")
    -- Records from before the reload are still queued unchanged (same keys).
    for key in pairs(keysBefore) do truthy(env:telemetry()[key], "kept across the reload: " .. key) end

    -- Disconnect: no PLAYER_LOGOUT, the client wrote what it had; log back
    -- in a minute later in the same dungeon.
    local snapshot = Env.deepCopy(GuildweaverDB)
    env, addon = boot({ db = snapshot, instance = DEADMINES, time = env.time + 60, serverTime = env.serverTime + 60 })
    env:advance(3)
    equal(addon.DungeonSessions.Context().runId, runId, "a reconnect continues the run")
    chat(env, "Moss receives loot: " .. itemLink("staff") .. ".")
    equal(assertDungeonIdentity(env, runId) >= 10, true, "every loot event, before and after, carries the run")

    -- The outbox is retried (the bridge did not acknowledge): the records
    -- are the same records, under the same keys.
    local first = {}
    for key, record in pairs(env:telemetry()) do first[key] = record.revision end
    env:dispatch("PLAYER_LOGOUT")
    for key, revision in pairs(first) do
        if key:find("dungeon_loot:", 1, true) == 1 or key:find("loot_roll:", 1, true) == 1 then
            equal(env:telemetry()[key].revision, revision, "a re-sent loot event keeps its key and revision: " .. key)
        end
    end

    -- Leave: the run ends; loot outside is nobody's dungeon loot.
    env, addon = boot({ db = GuildweaverDB, instance = DEADMINES, time = env.time + 5, serverTime = env.serverTime + 5 })
    env:advance(3)
    local before = #records(env, "dungeon_loot:")
    enter(env, nil)
    equal(addon.DungeonSessions.Context(), nil, "no run context outside")
    openLoot(env, { slot("cape") })
    close(env)
    chat(env, "Fern receives loot: " .. itemLink("barb") .. ".")
    equal(#records(env, "dungeon_loot:"), before, "nothing outside the dungeon is dungeon loot")
end

-- 2. /gw dungeon status mid-run reports what was captured ------------------------------------
do
    local env = boot({})
    enter(env, DEADMINES)
    openLoot(env, { slot("belt") })
    lootAll(env)
    chat(env, "Fern receives loot: " .. itemLink("cape") .. ".")
    env.printed = {}
    _G.SlashCmdList.GUILDWEAVER("dungeon status")
    local text = table.concat(env.printed, "\n")
    truthy(text:find("Deadmines", 1, true), "status names the dungeon: " .. text)
    truthy(#env.printed > 3, "status prints a report")
end

print("dungeon run e2e spec passed")
