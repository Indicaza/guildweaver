-- Wishlist alerts in the game, end to end in the fake client: a wishlisted
-- item announced once whether it is seen in a loot window, a Need/Greed roll
-- or only in the game's loot line for someone else; receiving it marks it
-- acquired; another character's or another region's wishlist never alerts;
-- the bridge's contract-2 file (instanceId, sources, writtenAt) loads next
-- to older files; and /gw wishlist (status, test) works without recording
-- anything.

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
local world

local function link(itemId, name, quality, suffix)
    local colors = { [1] = "ffffffff", [2] = "ff1eff00", [3] = "ff0070dd" }
    return "|c" .. colors[quality] .. "|Hitem:" .. itemId .. ":0:0:0:0:0:" .. (suffix or 0) .. ":0|h[" .. name .. "]|h|r"
end

local BARB = link(5191, "Cruel Barb", 3)
local SHIELD = link(6694, "Phantom Shield", 3)
local CAPE = link(5193, "Cape of the Brotherhood", 2)
local BEAR = link(6468, "Deviate Scale Belt of the Bear", 3, -1081)

local function fixtureInbox()
    local holder = {}
    assert(loadfile("test/fixtures/BridgeLoot.generated.lua"))("Guildweaver", holder)
    return holder.BridgeLoot
end

local function boot(options)
    options = options or {}
    local env = Env.new()
    local addon = env:load()
    local G = _G
    world = { instance = DEADMINES, sounds = {}, rolls = {} }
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
    G.GetInstanceLockTimeRemaining = function() return 3600, false, 3, 0 end
    G.PlaySound = function(id) table.insert(world.sounds, id) end
    G.GetLootRollItemLink = function(rollId) local roll = world.rolls[rollId]; return roll and roll.link end
    G.GetLootRollItemInfo = function(rollId)
        local roll = world.rolls[rollId]
        if not roll then return nil end
        return 135000, roll.name, 1, roll.quality, false
    end
    G.LOOT_ITEM_SELF = "You receive loot: %s."
    G.LOOT_ITEM = "%s receives loot: %s."
    G.LOOT_ROLL_WON = "%s won: %s"
    if options.db then GuildweaverDB = options.db end
    if options.inbox ~= false then addon.BridgeLoot = options.inbox or fixtureInbox() end
    env:login()
    env:dispatch("PLAYER_ENTERING_WORLD", false, false)
    env:advance(3)
    return env, addon
end

local function streamCount(env)
    local count = 0
    for _ in pairs(env:telemetry()) do count = count + 1 end
    return count
end

local function printed(env, needle)
    for _, line in ipairs(env.printed) do
        if tostring(line):find(needle, 1, true) then return true end
    end
    return false
end

-- 1. Seen only in a loot line: someone else got it, the alert still fires, once ----------
do
    local env, addon = boot()
    local ui, sync = addon.LootAlertUI, addon.LootSync
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. BARB .. ".")
    equal(#world.sounds, 1, "a wishlisted item in someone else's loot line chimes")
    truthy(ui.entries and ui.entries[1] and ui.entries[1].item.itemId == 5191, "and shows the notice")
    truthy(ui.rows[1].text:find("Wishlist drop", 1, true), ui.rows[1].text)
    truthy(ui.rows[1].text:find("Looted by a group member", 1, true), "it says who got it, without a name")
    falsy(ui.rows[1].text:find("Fern", 1, true))
    falsy(sync.IsAcquired("i:5191"), "someone else's item is not this character's")
    env:advance(3)
    env:dispatch("CHAT_MSG_LOOT", "Fern won: " .. BARB)
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. BARB .. ".")
    equal(#world.sounds, 1, "the same drop announced again does not alert again")

    -- Another character's wishlist (Fern wants the cape): nothing here.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. CAPE .. ".")
    equal(#world.sounds, 1, "another character's wishlist never alerts")

    -- A roll this client saw: its chime is the alert; the line after it is not another.
    env:advance(3)
    world.rolls[3] = { link = SHIELD, name = "Phantom Shield", quality = 3 }
    env:dispatch("START_LOOT_ROLL", 3, 60000)
    equal(#world.sounds, 2, "the roll alerts")
    env:advance(30)
    env:dispatch("CANCEL_LOOT_ROLL", 3)
    env:dispatch("CHAT_MSG_LOOT", "Fern won: " .. SHIELD)
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. SHIELD .. ".")
    equal(#world.sounds, 2, "the roll's outcome is the same drop")

    -- A master looter hands out an item minutes after its window alerted.
    env:advance(3)
    addon.LootRolls.NotifyWishlistLootWindow({ { itemId = 6468, itemLink = BEAR, name = "Deviate Scale Belt of the Bear" } }, { [6468] = true })
    equal(#world.sounds, 3, "the window alerts")
    env:advance(300)
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. BEAR .. ".")
    equal(#world.sounds, 3, "the hand-out is the same drop")
    equal(world.rolls[99], nil)
end

-- 2. Receiving it marks it acquired, however it came; a new file keeps a fresh mark -------
do
    local env, addon = boot()
    local sync = addon.LootSync
    env:dispatch("CHAT_MSG_LOOT", "You receive loot: " .. SHIELD .. ".")
    truthy(sync.IsAcquired("i:6694"), "received without any roll: acquired")
    falsy(addon.LootAlerts.Evaluate({ itemId = 6694, itemKey = "i:6694" }), "and it stops alerting")
    equal(#world.sounds, 0, "receiving it yourself is no alert")
    -- The website's next file was made before this item reached it: the mark stays.
    local older = fixtureInbox()
    older.digest, older.generatedAt = "before-the-win", env.serverTime - 60
    addon.BridgeLoot = older
    equal(sync.Initialize(), "applied")
    truthy(sync.IsAcquired("i:6694"), "a file made before the win does not bring the alert back")
    -- A file made after it knows: the mark goes.
    local newer = fixtureInbox()
    newer.digest, newer.generatedAt = "after-the-win", env.serverTime + 60
    addon.BridgeLoot = newer
    equal(sync.Initialize(), "applied")
    falsy(sync.IsAcquired("i:6694"), "the website's list is the truth again")
end

-- 3. Region and realm isolation ------------------------------------------------------------
do
    local _, addon = boot({ inbox = false })
    local snapshot = addon.Character.GetCurrentSnapshot()
    snapshot.region = "US"
    local inbox = fixtureInbox()
    inbox.digest, inbox.generatedAt = "eu-rook", inbox.generatedAt + 10
    inbox.characters[1].realm, inbox.characters[1].region = "", "EU"
    addon.BridgeLoot = inbox
    equal(addon.LootSync.Initialize(), "applied")
    equal(addon.LootSync.Status().matched, false, "a same-named character in another region is not this one")
    falsy(addon.LootAlerts.Evaluate({ itemId = 5191, itemKey = "i:5191" }))
    inbox = fixtureInbox()
    inbox.digest, inbox.generatedAt = "other-realm", inbox.generatedAt + 20
    inbox.characters[1].realm = "Another Realm"
    addon.BridgeLoot = inbox
    equal(addon.LootSync.Initialize(), "applied")
    equal(addon.LootSync.Status().matched, false, "nor one on another realm")
end

-- 4. The contract-2 file: instanceId, sources, writtenAt; /gw wishlist ---------------------
do
    local inbox = fixtureInbox()
    inbox.contractVersion, inbox.writtenAt = 2, inbox.generatedAt + 30
    local items = inbox.characters[1].wishlist.items
    items[3].instanceId = 36
    items[3].sources = { { instanceId = 36, dungeon = "The Deadmines", boss = "Edwin VanCleef", kind = "boss", confidence = "observed", npcId = 639 },
        "nonsense", { instanceId = -4 } }
    items[2].sources = { { instanceId = 43, dungeon = "Wailing Caverns", kind = "boss" } }
    local env, addon = boot({ inbox = inbox })
    local sync = addon.LootSync
    local status = sync.Status()
    equal(status.result, "applied", "the contract-2 file loads")
    equal(status.contractVersion, 2)
    equal(status.writtenAt, inbox.writtenAt)
    local shield = sync.WishlistEntry(6694, "i:6694")
    truthy(sync.DropsIn(shield, 36), "it drops in the Deadmines")
    equal(#shield.sources, 1, "malformed sources are dropped, not the item")
    falsy(sync.DropsIn(sync.WishlistEntry(6468, "i:6468:s-1081"), 36), "the belt drops elsewhere")

    local before = streamCount(env)
    SlashCmdList.GUILDWEAVER("wishlist")
    truthy(printed(env, "Wishlist from the bridge: revision 5"), "the source and its version")
    truthy(printed(env, "file written"), "when the bridge wrote it")
    truthy(printed(env, "Rook Ravenstar: 3 item(s)"), "this character's count")
    truthy(printed(env, "wanted here: "), "the items for this dungeon")
    truthy(printed(env, "Phantom Shield"), "by the website's instanceId")
    truthy(printed(env, "Cruel Barb"), "and by the guide's loot list")

    SlashCmdList.GUILDWEAVER("wishlist test")
    equal(#world.sounds, 1, "the test plays the chime")
    local ui = addon.LootAlertUI
    truthy(ui.entries and ui.entries[1], "and shows the notice")
    truthy(ui.rows[1].text:find("Test alert", 1, true), ui.rows[1].text)
    truthy(ui.entries[1].item.name == "Phantom Shield" or ui.entries[1].item.name == "Cruel Barb", "with a real wishlist item")
    truthy(printed(env, "Nothing was recorded"))
    equal(streamCount(env), before, "and records nothing")
    falsy(sync.IsAcquired("i:6694"))
end

-- 5. Older files keep working; with nothing loaded the commands still answer -------------
do
    local env = boot()
    SlashCmdList.GUILDWEAVER("wishlist")
    truthy(printed(env, "unknown (older bridge)"), "a file without writtenAt")
    local env2 = boot({ inbox = false })
    SlashCmdList.GUILDWEAVER("wishlist")
    truthy(printed(env2, "none in the game yet"))
    SlashCmdList.GUILDWEAVER("wishlist test")
    truthy(printed(env2, "made-up one"))
end

print("wishlist alerts spec passed")
