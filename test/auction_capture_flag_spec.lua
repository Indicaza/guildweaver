-- Auction House capture stays off until the website turns it on, and what it
-- queues is bounded. The switch arrives in the bridge's loot inbox
-- (GW.BridgeLoot.auctionCapture); it is read at login like the rest of that
-- file.

local Env = dofile("test/support/wow_env.lua")

local function equal(actual, expected, label)
    if actual ~= expected then
        error((label or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

local function truthy(value, label)
    if not value then error((label or "value") .. ": expected truthy value", 2) end
end

local NOW = 1791322510
local ALLIANCE = "game:us:live-realm:alliance"
local NEUTRAL = "game:us:live-realm:neutral"

local ah, reads

local function installAuctionHouse(options)
    options = options or {}
    ah = { commodities = {}, replicate = {} }
    reads = 0
    _G.C_AuctionHouse = {
        GetNumCommoditySearchResults = function(itemId) reads = reads + 1 return #(ah.commodities[itemId] or {}) end,
        GetCommoditySearchResultInfo = function(itemId, index)
            reads = reads + 1
            local row = ah.commodities[itemId][index]
            return { itemID = itemId, unitPrice = row[1], quantity = row[2] }
        end,
        HasFullCommoditySearchResults = function() return true end,
        GetBrowseResults = function() reads = reads + 1 return {} end,
        GetNumReplicateItems = function() reads = reads + 1 return #ah.replicate end,
        GetReplicateItemInfo = function(index)
            reads = reads + 1
            local row = ah.replicate[index + 1]
            return "Name", 1, row.count, 1, true, 1, 0, 0, 0, row.buyout, 0, false, nil, nil, nil, 0, row.itemId, true
        end,
        GetReplicateItemLink = function() return nil end,
    }
    _G.GetItemInfoInstant = function(itemId) return itemId, "Trade Goods", "Cloth", "", 1, 7, 1 end
    _G.UnitFactionGroup = function() return "Alliance", "Alliance" end
    _G.C_Map = _G.C_Map or {}
    _G.C_Map.GetBestMapForUnit = function() return options.mapId or 1453 end
end

local function loot(capture, generatedAt)
    return {
        schemaVersion = 1, digest = "flag", revision = 1, generatedAt = generatedAt or (NOW - 600),
        characters = {}, boe = { floorCopper = 10000, maxAgeSeconds = 259200, markets = {} },
        auctionCapture = capture,
    }
end

local function enabled(markets, expiresAt)
    return { enabled = true, expiresAt = expiresAt or (NOW + 86400), markets = markets or { ALLIANCE } }
end

-- options.loot: the bridge's file (false: no file at all); options.db: the
-- SavedVariables of an earlier session.
local function boot(options)
    options = options or {}
    local env = Env.new()
    local addon = env:load()
    installAuctionHouse(options)
    if options.db then GuildweaverDB = options.db end
    if options.loot ~= false then addon.BridgeLoot = options.loot end
    env:login()
    env:advance(3)
    return env, addon
end

local function outboxScans()
    local found = {}
    for key in pairs(GuildweaverDB.sync.outbound.telemetry) do
        if key:find("auction_scan:", 1, true) == 1 then table.insert(found, key) end
    end
    table.sort(found)
    return found
end

local function count(map)
    local n = 0
    for _ in pairs(map or {}) do n = n + 1 end
    return n
end

local function search(env, itemId, price)
    ah.commodities[itemId] = { { price or 10, 5 } }
    env:dispatch("COMMODITY_SEARCH_RESULTS_UPDATED", itemId)
end

local function copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, entry in pairs(value) do out[key] = copy(entry) end
    return out
end

-- A record an older add-on queued: an auction_scan event in the outbox.
local function queuedScan(scanId, observedAt, items, faction)
    local list = {}
    for index = 1, items or 1 do list[index] = { itemId = 2588 + index, quantity = 5, listings = 1, minUnitBuyout = 10, complete = true } end
    return {
        kind = "event", revision = 1, updatedAt = observedAt, fingerprint = "fp-" .. scanId,
        envelope = { schemaVersion = 1, eventType = "auction_scan", capturedAt = observedAt, characterId = "character-rook",
            realm = "Live Realm", region = "US",
            payload = { schemaVersion = 1, scanId = scanId, observedAt = observedAt, market = { faction = faction or "alliance" },
                query = { kind = "commodity", chunk = 1, chunks = 1 }, coverage = "items", items = list } },
    }
end

-- Off by default: no file, or a file that does not carry the switch ------------
do
    local env, addon = boot({ loot = false })
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2589)
    env:dispatch("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    env:dispatch("REPLICATE_ITEM_LIST_UPDATE")
    env:dispatch("AUCTION_HOUSE_CLOSED")
    env:advance(10)
    equal(#outboxScans(), 0, "nothing queued without the website's switch")
    equal(reads, 0, "an open auction house costs nothing while capture is off")
    local status = addon.AuctionCapture.Status()
    equal(status.capturing, false)
    equal(status.reason, "not_enabled")
    _G.SlashCmdList.GUILDWEAVER("auction")
    truthy(env.printed[#env.printed]:find("Auction House capture: off (not_enabled)", 1, true), "/gw auction explains: " .. env.printed[#env.printed])

    -- A bridge that does not pass the switch on yet writes the file without it.
    env, addon = boot({ loot = loot(nil) })
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2589)
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 0, "a loot file without auctionCapture means off")
    equal(addon.AuctionCapture.Status().reason, "not_enabled")

    -- A malformed switch is off, and never breaks loot alerts.
    env, addon = boot({ loot = loot({ enabled = "yes", expiresAt = NOW + 60, markets = { ALLIANCE } }) })
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2589)
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 0, "malformed switch is off")
    equal(addon.LootSync.status.result, "applied", "the loot inbox itself still applies")
end

-- On for the markets the website named, until it expires -----------------------
do
    local env, addon = boot({ loot = loot(enabled({ ALLIANCE })) })
    equal(addon.AuctionCapture.MarketKey({ region = "US", realm = "Live Realm" }, "alliance"), ALLIANCE, "same key as the website")
    equal(addon.AuctionCapture.MarketKey({ region = "US", realm = "  Old  Blanchy's Keep " }, "horde"), "game:us:old-blanchy-s-keep:horde")
    equal(addon.AuctionCapture.MarketKey({ region = "US", realm = "Zul\195\182" }, "horde"), nil, "non-ASCII realm: no guess")
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2589)
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 1, "captured on an enabled market")
    truthy(addon.AuctionCapture.Status().capturing, "status says capturing")

    -- Gadgetzan is a different (neutral) market, not on the list.
    _G.C_Map.GetBestMapForUnit = function() return 1446 end
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2590)
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 1, "a market the website did not enable records nothing")
    equal(addon.AuctionCapture.Status().reason, "market_not_enabled")

    -- Expired switch: off, even within the same session.
    env.serverTime = NOW + 2 * 86400
    _G.C_Map.GetBestMapForUnit = function() return 1453 end
    env:dispatch("AUCTION_HOUSE_SHOW")
    search(env, 2591)
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 1, "an expired switch is off")
    equal(addon.AuctionCapture.Status().reason, "expired")
end

do
    -- A switch that claims to last for months is cut to the longest allowed.
    local _, addon = boot({ loot = loot(enabled({ ALLIANCE }, NOW + 365 * 86400)) })
    local flag = GuildweaverDB.sync.inbound.auctionCapture
    truthy(flag.expiresAt <= NOW - 600 + addon.AuctionCapture.LIMITS.flagLifetimeSeconds, "expiry clamped")
end

-- The saved switch survives a missing file; a newer "off" wins at once --------
do
    local _, addon = boot({ loot = loot(enabled({ ALLIANCE, NEUTRAL })) })
    truthy(addon.AuctionCapture.Status().enabled, "enabled")
    local saved = copy(GuildweaverDB)

    local env2, addon2 = boot({ loot = false, db = copy(saved) })
    env2:dispatch("AUCTION_HOUSE_SHOW")
    search(env2, 2589)
    env2:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 1, "the last good switch keeps working while the file is missing")
    truthy(addon2.AuctionCapture.Status().capturing, "capturing from saved switch")

    local env3, addon3 = boot({ loot = loot({ enabled = false }, NOW - 60), db = copy(saved) })
    env3:dispatch("AUCTION_HOUSE_SHOW")
    search(env3, 2600)
    env3:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), 0, "a newer off switch stops capture")
    equal(addon3.AuctionCapture.Status().reason, "not_enabled")

    -- An older file never re-enables what a newer one turned off.
    local off = copy(GuildweaverDB)
    local _, addon4 = boot({ loot = loot(enabled({ ALLIANCE }), NOW - 3600), db = off })
    equal(addon4.AuctionCapture.Status().enabled, false, "stale file ignored")
end

-- Upgrade: scans an older add-on queued are held out of the bridge's outbox ---
do
    local _, addon = boot({ loot = false })
    local saved = copy(GuildweaverDB)
    local outbox = saved.sync.outbound.telemetry
    outbox["auction_scan:character-rook:old-1"] = queuedScan("old-1", NOW - 3600)
    outbox["auction_scan:character-rook:old-2"] = queuedScan("old-2", NOW - 1800)
    outbox["auction_scan:character-rook:ancient"] = queuedScan("ancient", NOW - 9 * 86400)
    outbox["auction_scan:character-rook:gadgetzan"] = queuedScan("gadgetzan", NOW - 900, 1, "neutral")
    local others = 0
    for key in pairs(outbox) do if key:find("auction_scan:", 1, true) ~= 1 then others = others + 1 end end
    truthy(others > 0, "fixture has other telemetry")

    local _, upgraded = boot({ loot = false, db = saved })
    equal(#outboxScans(), 0, "queued scans leave the outbox while capture is off")
    local held = GuildweaverDB.sync.auctionHeld
    equal(count(held.records), 3, "captured scans are kept, not lost")
    truthy(held.records["auction_scan:character-rook:old-1"], "kept as it was")
    equal(held.dropped.expired, 1, "a scan the website would refuse as too old is dropped and counted")
    local after = 0
    for key in pairs(GuildweaverDB.sync.outbound.telemetry) do if key:find("auction_scan:", 1, true) ~= 1 then after = after + 1 end end
    equal(after, others, "other telemetry untouched")
    local status = upgraded.AuctionCapture.Status()
    equal(status.held, 3)
    equal(status.dropped.expired, 1)

    -- Capture turned on later: held scans go back to the outbox.
    local restoredDb = copy(GuildweaverDB)
    boot({ loot = loot(enabled({ ALLIANCE })), db = restoredDb })
    local keys = outboxScans()
    equal(#keys, 2, "held scans restored for delivery")
    equal(count(GuildweaverDB.sync.auctionHeld.records), 1, "a market still off stays held")
    truthy(GuildweaverDB.sync.auctionHeld.records["auction_scan:character-rook:gadgetzan"], "neutral scan waits for its market")
    equal(GuildweaverDB.sync.outbound.telemetry["auction_scan:character-rook:old-2"].fingerprint, "fp-old-2", "restored unchanged")
    truthy(addon, "loaded")
end

-- Held scans are bounded: the oldest beyond the cap are dropped and counted ---
do
    local _, addon = boot({ loot = false })
    local limits = addon.AuctionCapture.LIMITS
    local saved = copy(GuildweaverDB)
    for index = 1, limits.pendingScans + 5 do
        saved.sync.outbound.telemetry["auction_scan:character-rook:many-" .. string.format("%03d", index)] = queuedScan("many-" .. index, NOW - 7200 + index)
    end
    boot({ loot = false, db = saved })
    local held = GuildweaverDB.sync.auctionHeld
    equal(count(held.records), limits.pendingScans, "held scans capped")
    equal(held.dropped.overCap, 5, "the oldest beyond the cap dropped")
    equal(held.records["auction_scan:character-rook:many-001"], nil, "oldest went first")
    truthy(held.records["auction_scan:character-rook:many-" .. string.format("%03d", limits.pendingScans + 5)], "newest kept")
end

-- While capturing, the outbox holds at most the cap; oldest scans drop first --
do
    local env, addon = boot({ loot = loot(enabled({ ALLIANCE })) })
    local limits = addon.AuctionCapture.LIMITS
    env:dispatch("AUCTION_HOUSE_SHOW")
    local first
    for index = 1, limits.pendingScans + 6 do
        search(env, 3000 + index)
        addon.AuctionCapture.Flush()
        if index == 1 then first = outboxScans()[1] end
    end
    env:dispatch("AUCTION_HOUSE_CLOSED")
    equal(#outboxScans(), limits.pendingScans, "pending scans capped while the website is paused")
    equal(GuildweaverDB.sync.outbound.telemetry[first], nil, "oldest dropped")
    equal(addon.AuctionCapture.Status().dropped.overCap, 6, "drops counted")
    equal(addon.AuctionCapture.Status().pending, limits.pendingScans)
end

-- Items are bounded too: a few huge scans cannot outgrow the item budget ------
do
    local _, addon = boot({ loot = false })
    local limits = addon.AuctionCapture.LIMITS
    local saved = copy(GuildweaverDB)
    local perScan = 1000
    local scansNeeded = math.floor(limits.pendingItems / perScan) + 3
    for index = 1, scansNeeded do
        saved.sync.outbound.telemetry["auction_scan:character-rook:big-" .. string.format("%03d", index)] = queuedScan("big-" .. index, NOW - 7200 + index, perScan)
    end
    boot({ loot = loot(enabled({ ALLIANCE })), db = saved })
    local items = 0
    for _, key in ipairs(outboxScans()) do items = items + #GuildweaverDB.sync.outbound.telemetry[key].envelope.payload.items end
    truthy(items <= limits.pendingItems, "pending items within budget (" .. items .. ")")
    equal(#outboxScans(), math.floor(limits.pendingItems / perScan), "oldest whole scans dropped")
end

print("auction capture flag tests passed")
