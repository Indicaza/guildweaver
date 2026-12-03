-- /gw dungeon status in the fake client: the report a player reads mid-run
-- to see that dungeon collection works. A simulated Deadmines run (a boss
-- kill, readable and secret corpses, an uncached roll, chat loot, a failed
-- capture step) must show in it, and the command must never fail with no
-- dungeon, no run and nothing captured. Nothing it counts is saved or sent.

local Env = dofile("test/support/wow_env.lua")

local function equal(actual, expected, label)
    if actual ~= expected then error((label or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

local function truthy(value, label)
    if not value then error((label or "value") .. ": expected truthy value", 2) end
end

local DEADMINES = { name = "The Deadmines", type = "party", difficultyId = 1, difficultyName = "Normal", maxPlayers = 5, id = 36 }
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })

local ITEMS = {
    barb = { 5191, "Cruel Barb", 3, "Weapon" },
    shield = { 6694, "Phantom Shield", 3, "Armor" },
    cape = { 5193, "Cape of the Brotherhood", 2, "Armor" },
    staff = { 1155, "Rod of the Sleepwalker", 2, "Weapon" },
    belt = { 10399, "Blackened Defias Belt", 2, "Armor" },
    linen = { 2589, "Linen Cloth", 1, "Trade Goods" },
    ring = { 18500, "Unlisted Signet", 3, "Armor" },
}

local function link(itemId, name, quality)
    local colors = { [1] = "ffffffff", [2] = "ff1eff00", [3] = "ff0070dd" }
    return "|c" .. colors[quality] .. "|Hitem:" .. itemId .. ":0:0:0:0:0:0:0|h[" .. name .. "]|h|r"
end

local world

local function boot(options)
    options = options or {}
    local env = Env.new()
    for _, item in pairs(ITEMS) do
        env.items[item[1]] = { itemId = item[1], name = item[2], quality = item[3], class = item[4], equipLocation = "", icon = 135000 + item[1] % 1000 }
    end
    local addon = env:load()
    local G = _G
    world = { instance = options.instance, rolls = {}, secretSources = false }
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
    G.GetInstanceLockTimeRemaining = function() return 3600, false, 7, 0 end
    G.PlaySound = function() end
    G.issecretvalue = function(value) return value == SECRET end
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
    G.LOOT_ITEM = "%s receives loot: %s."
    G.LOOT_ROLL_WON = "%s won: %s"
    if options.inbox then
        local holder = {}
        assert(loadfile("test/fixtures/BridgeLoot.generated.lua"))("Guildweaver", holder)
        addon.BridgeLoot = holder.BridgeLoot
    end
    if options.acks then addon.BridgeAcks = options.acks end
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

local function loot(env, slots)
    env.loot = slots
    env:dispatch("LOOT_READY", false)
    env:dispatch("LOOT_OPENED", false)
    env.loot = nil
    env:dispatch("LOOT_CLOSED")
end

-- Runs the slash command and returns what it printed, as one string per line.
local function status(env)
    local before = #env.printed
    SlashCmdList.GUILDWEAVER("dungeon status")
    local lines = {}
    for index = before + 1, #env.printed do
        lines[#lines + 1] = (string.gsub(env.printed[index], "^.-Guildweaver|r: ", ""))
    end
    return lines
end

local function find(lines, pattern)
    for _, line in ipairs(lines) do
        if string.find(line, pattern, 1, true) then return line end
    end
    return nil
end

local function noFailure(lines)
    for _, line in ipairs(lines) do
        if string.find(line, "failed", 1, true) or string.find(line, "unavailable", 1, true) then
            error("the report has a failed part: " .. line, 2)
        end
    end
end

-- 1. Nothing to report: no dungeon, no run, no wishlist, nothing captured ----------------
do
    local env, addon = boot()
    addon.DungeonDiagnostics.Reset()
    local lines = status(env)
    noFailure(lines)
    truthy(find(lines, "Dungeon: not in a dungeon or raid, and no run is open."), "no dungeon")
    truthy(find(lines, "Loot recorded: 0 corpse(s)"), "no loot")
    truthy(find(lines, "New to our data: nothing this session"), "nothing new")
    truthy(find(lines, "Item details: 0 of 0 item(s)"), "no items")
    truthy(find(lines, "Wishlist: none in the game yet."), "the wishlist's own /gw wishlist line")
    truthy(find(lines, "Telemetry queue: "), "queue line")
    truthy(find(lines, "Bridge: no acknowledgement file from the bridge this login; no confirmation recorded yet"), "no acks")
    truthy(find(lines, "Capture errors: none this session."), "no errors")
    -- The report alone, before any character or database exists.
    local saved = GuildweaverDB
    GuildweaverDB = nil
    local ok, report = pcall(addon.DungeonDiagnostics.Report)
    GuildweaverDB = saved
    truthy(ok, "Report runs with no database: " .. tostring(report))
    noFailure(report)
    -- Inside an instance the atlas does not know, with no run open.
    world.instance = { name = "Forever Vault", type = "party", difficultyId = 1, difficultyName = "Normal", maxPlayers = 5, id = 99001 }
    lines = status(env)
    noFailure(lines)
    truthy(find(lines, "not in our atlas (no reference loot)"), "an unknown instance is named as such: " .. table.concat(lines, "\n"))
end

-- 2. A Deadmines run ------------------------------------------------------------------
local VANCLEEF = "Creature-0-1-36-3-639-000010"
local MINER = "Creature-0-1-36-3-3586-000011"
local TRASH = "Creature-0-1-36-3-657-000012"
local sample
do
    local env, addon = boot({ instance = DEADMINES, inbox = true })
    addon.DungeonDiagnostics.Reset()
    local run = addon.DungeonSessions.Context()
    truthy(run and run.runId, "a run is open")

    env:dispatch("ENCOUNTER_START", 2747, "Edwin VanCleef", 1, 5)
    local lines = status(env)
    truthy(find(lines, "fighting Edwin VanCleef"), "the fight in progress")
    env:dispatch("ENCOUNTER_END", 2747, "Edwin VanCleef", 1, 5, 1)

    -- Readable corpses: VanCleef drops an item our data lists for nobody
    -- here; the rare drops one listed for VanCleef; trash drops cloth.
    loot(env, { slot("staff", 1, VANCLEEF), slot("barb", 1, VANCLEEF) })
    loot(env, { slot("cape", 1, MINER) })
    loot(env, { slot("linen", 2, TRASH) })
    -- Secret corpses: an unattributed window with an item new to the
    -- dungeon, whose details the client has not loaded.
    env.uncached[18500] = true
    world.secretSources = true
    loot(env, { slot("ring"), slot("barb") })
    -- A roll for an uncached item no window here showed.
    env.uncached[6694] = true
    world.rolls[7] = { link = link(6694, "Phantom Shield", 3), name = "Phantom Shield", quality = 3, icon = 135694 }
    env:dispatch("START_LOOT_ROLL", 7, 60000)
    -- A group member's loot line for a drop nobody here saw.
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(10399, "Blackened Defias Belt", 2) .. ".")
    -- A capture step that fails is counted, never raised.
    local recordChat = addon.DungeonLoot.RecordChat
    addon.DungeonLoot.RecordChat = function() error("simulated chat capture failure") end
    env:dispatch("CHAT_MSG_LOOT", "Fern receives loot: " .. link(5193, "Cape of the Brotherhood", 2) .. ".")
    addon.DungeonLoot.RecordChat = recordChat
    env:advance(2)

    lines = status(env)
    noFailure(lines)
    sample = lines
    local dungeon = find(lines, "Dungeon: The Deadmines (instance 36, Normal), atlas: Deadmines")
    truthy(dungeon, "the dungeon as the client and the atlas name it")
    truthy(string.find(dungeon, "run " .. run.runId, 1, true), "the run id")
    truthy(string.find(dungeon, "inside", 1, true), "inside the instance")
    local encounters = find(lines, "Encounters: 1 of 7 boss(es) killed (Edwin VanCleef)")
    truthy(encounters, "bosses killed this run: " .. table.concat(lines, "\n"))
    truthy(string.find(encounters, "last event: Edwin VanCleef killed just now (encounter 2747)", 1, true), "the last encounter event")
    truthy(string.find(encounters, "fighting nothing", 1, true), "nothing engaged after the kill")

    truthy(find(lines, "Loot recorded: 3 corpse(s) (boss 1, rare 1, other 1, outside dungeons 0); 2 unattributed (loot windows 1, chat 1); 1 roll(s);"),
        "loot by role and evidence")
    truthy(find(lines, "2 loot line(s) read."), "every loot line the parser understood")

    local new = find(lines, "New to our data (4): ")
    truthy(new, "four items are new to our data: " .. table.concat(lines, "\n"))
    truthy(string.find(new, "Rod of the Sleepwalker (1155) from Edwin VanCleef [boss]", 1, true), "a boss drop missing from the atlas: " .. new)
    truthy(string.find(new, "Cape of the Brotherhood (5193) from Miner Johnson [rare], listed here for another source", 1, true),
        "a known dungeon item from a creature not listed for it")
    truthy(string.find(new, "Unlisted Signet (18500) in The Deadmines [source unknown, instance only]", 1, true),
        "an unattributed item is new at the instance only")
    truthy(string.find(new, "Phantom Shield (6694) in The Deadmines [source unknown, instance only]", 1, true), "the roll's item too")
    truthy(not string.find(new, "Cruel Barb", 1, true), "Cruel Barb is VanCleef's in our data")
    truthy(not string.find(new, "Linen", 1, true), "common cloth is never 'new'")
    truthy(not string.find(new, "Blackened Defias Belt", 1, true), "the belt is listed for this dungeon")

    local details = find(lines, "Item details: ")
    truthy(string.find(details, "18500", 1, true) and string.find(details, "6694", 1, true), "the uncached items wait for details: " .. details)
    truthy(not string.find(details, "(1155", 1, true), "cached items got theirs")

    truthy(find(lines, "Wishlist from the bridge: revision"), "the wishlist's own status lines")
    truthy(find(lines, "wanted here: Cruel Barb"), "wanted here, as /gw wishlist says: " .. table.concat(lines, " | "))

    local queue = find(lines, "Telemetry queue: ")
    truthy(string.find(queue, "mob_loot 3", 1, true), "corpses wait for the bridge: " .. queue)
    truthy(string.find(queue, "dungeon_loot 2", 1, true), "unattributed loot waits too")
    truthy(string.find(queue, "loot_roll 1", 1, true), "and the roll")
    truthy(string.find(queue, "nothing pushed out by the cap this login", 1, true), "nothing pruned")
    truthy(find(lines, "live release confirmed"), "the release gate")
    local errors = find(lines, "Capture errors: 1 this session; latest: dungeon_loot chat")
    truthy(errors and string.find(errors, "simulated chat capture failure", 1, true), "the failed step and why")

    -- Nothing the report counts is saved or sent.
    for key in pairs(env:telemetry()) do
        truthy(not string.find(key, "diagnostic", 1, true), "no diagnostics stream: " .. key)
    end
    truthy(GuildweaverDB.meta.lastBridgeAck == nil, "no acknowledgement yet")

    -- 3. The bridge confirms delivery at the next login -------------------------------------
    local acks = {}
    for key, record in pairs(env:telemetry()) do
        if string.find(key, "mob_loot:", 1, true) == 1 then acks[key] = record.fingerprint end
    end
    acks["mob_loot:gone"] = "abc"
    local env2, addon2 = boot({ instance = DEADMINES, db = GuildweaverDB, acks = { schemaVersion = 1, telemetry = acks } })
    addon2.DungeonDiagnostics.Reset()
    lines = status(env2)
    noFailure(lines)
    truthy(find(lines, "Bridge: this login the bridge confirmed 3 of 4 listed record(s); last confirmation just now"),
        "acknowledgements applied at login: " .. table.concat(lines, "\n"))
    truthy(not string.find(find(lines, "Telemetry queue: "), "mob_loot", 1, true), "confirmed corpses left the queue")
    equal(GuildweaverDB.meta.lastBridgeAck.dropped, 3, "the last confirmation is kept locally")
end

-- 4. The queue cap: what it pushes out unsent is counted by type ----------------------------
do
    local env, addon = boot()
    local store = addon.Store
    local outbound = GuildweaverDB.sync.outbound.telemetry
    for index = 1, 4200 do
        store.SetTelemetryEvent("mob_loot:test:" .. index, { eventType = "mob_loot", capturedAt = index, payload = { n = index } }, "f" .. index)
    end
    local count = 0
    for _ in pairs(outbound) do count = count + 1 end
    local health = store.QueueHealth()
    equal(health.count, count, "queue size")
    truthy(health.pruned > 0, "the cap pushed records out")
    equal(health.prunedByType.mob_loot, health.pruned, "all of them corpses")
    local lines = status(env)
    truthy(find(lines, health.pruned .. " pushed out unsent by the cap this login (mob_loot " .. health.pruned .. ")"), "shown in the report")
end

print("dungeon status spec passed")
print("sample /gw dungeon status output:")
for _, line in ipairs(sample) do print("  " .. line) end
