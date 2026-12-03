local _, GW = ...

-- Group loot rolls: notices each Need/Greed roll, works out what the item
-- is, asks the alert engine about it once, and hands any alert to the
-- presenters (UI/LootAlertUI.lua). It also reports the roll as telemetry.
--
-- What this never does: it does not roll, does not touch the roll frame's
-- buttons, and does not call anything protected. The game's own
-- Need/Greed/Pass frame stays exactly as it is.
--
-- A roll is three separate facts, never merged:
--   offered   the item was put up for a roll (START_LOOT_ROLL)
--   won       the game then told this character it received that item
--             (its own "You receive loot" line), within a few minutes
--   owned     the bags changed, which the inventory stream reports itself
-- The corpse's loot window is its own observation (MobLootCapture); a roll
-- only borrows the creature from it when this client saw the item on
-- exactly one corpse just before, and says so.
--
-- Everything here is event driven: no scanning, no timers beyond one per
-- roll, nothing while idle.
GW.LootRolls = GW.LootRolls or {}

local Rolls = GW.LootRolls
local Globals = _G or {}

local DUPLICATE_SECONDS = 2
local RESOLVE_RETRY_SECONDS = 0.4
local MAX_RESOLVE_RETRIES = 6
local DEFAULT_ROLL_SECONDS = 180
-- How long after a roll a "You receive loot" line still counts as its win.
local WIN_WINDOW_SECONDS = 300
local WINDOW_SECONDS = 120
local MAX_ENDED = 40
local MAX_WINDOW_ITEMS = 200

Rolls.active = {}
Rolls.ended = {}
Rolls.windowItems = {}
Rolls.windowCount = 0
Rolls.stats = { started = 0, duplicates = 0, alerts = 0, unresolved = 0, won = 0 }

local function plain(value)
    if value == nil or (type(Globals.issecretvalue) == "function" and Globals.issecretvalue(value)) then return nil end
    return value
end

-- A failed capture step is counted for /gw dungeon status (never raised).
local function noteFailure(where, ok, message)
    if ok then return end
    local diagnostics = GW.DungeonDiagnostics
    if diagnostics and type(diagnostics.NoteError) == "function" then pcall(diagnostics.NoteError, where, message) end
end

local function clock()
    return type(Globals.GetTime) == "function" and tonumber(Globals.GetTime()) or 0
end

local function serverTime()
    return type(Globals.GetServerTime) == "function" and tonumber(Globals.GetServerTime()) or 0
end

-- One drop may be seen in a corpse window and offered in a later roll.
-- Keep its roll-frame glow without playing the same toast and chime twice.
local ALERT_JOIN_SECONDS = 12
-- A loot line names a drop after its window or its roll: a master looter
-- hands it out minutes later, a roll lasts a minute or more. An item already
-- announced this long ago is that drop.
local CHAT_JOIN_SECONDS = 600
local MAX_RECENT_ALERTS = 64
Rolls.windowAlerts = {}
Rolls.rollAlerts = {}
Rolls.chatAlerts = {}
Rolls.CHAT_JOIN_SECONDS = CHAT_JOIN_SECONDS

local function recent(map, key, seconds)
    local at = map[key]
    local now = clock()
    if at ~= nil and now >= at and now - at <= (seconds or ALERT_JOIN_SECONDS) then return true end
    if at ~= nil and (now < at or now - at > CHAT_JOIN_SECONDS) then map[key] = nil end
    return false
end

local function markRecent(map, key)
    local count = 0
    for _ in pairs(map) do count = count + 1 end
    if count >= MAX_RECENT_ALERTS then
        local now = clock()
        for saved, at in pairs(map) do
            if now < at or now - at > CHAT_JOIN_SECONDS then map[saved] = nil end
        end
        count = 0
        for _ in pairs(map) do count = count + 1 end
        if count >= MAX_RECENT_ALERTS then
            for saved in pairs(map) do map[saved] = nil end
        end
    end
    map[key] = clock()
end

local function after(seconds, callback)
    local timer = Globals.C_Timer
    if type(timer) == "table" and type(timer.After) == "function" then
        timer.After(seconds, callback)
        return true
    end
    return false
end

-- itemId and random suffix from an item link ("item:6468:0:0:0:0:0:-1081").
function Rolls.ParseLink(link)
    if type(link) ~= "string" then return nil end
    local itemString = string.match(link, "item:([%-%d:]+)")
    if not itemString then return nil end
    local fields = {}
    for field in string.gmatch(itemString .. ":", "([^:]*):") do
        table.insert(fields, field)
    end
    local itemId = tonumber(fields[1])
    if not itemId or itemId <= 0 then return nil end
    local suffixId = tonumber(fields[7])
    return itemId, suffixId ~= 0 and suffixId or nil
end

-- What the client says a roll is for, or nil while it does not know yet.
local function readRoll(rollId)
    if type(Globals.GetLootRollItemLink) ~= "function" then return nil end
    local okLink, link = pcall(Globals.GetLootRollItemLink, rollId)
    link = okLink and plain(link) or nil
    local itemId, suffixId = Rolls.ParseLink(link)
    if not itemId then return nil end
    local item = { itemId = itemId, suffixId = suffixId, itemKey = GW.LootSync.ItemKey(itemId, suffixId), link = link }
    if type(Globals.GetLootRollItemInfo) == "function" then
        local ok, texture, name, count, quality, bindOnPickUp = pcall(Globals.GetLootRollItemInfo, rollId)
        if ok then
            item.texture, item.name, item.quality = plain(texture), plain(name), tonumber(plain(quality))
            item.quantity = tonumber(plain(count))
            -- Only a real boolean counts: anything else is "not known".
            bindOnPickUp = plain(bindOnPickUp)
            if bindOnPickUp == true or bindOnPickUp == false then item.bindOnPickUp = bindOnPickUp end
        end
    end
    if type(item.name) ~= "string" or item.name == "" then
        item.name = string.match(link, "%[(.-)%]")
    end
    return item
end

local function instanceContext()
    if type(Globals.GetInstanceInfo) ~= "function" then return nil end
    local ok, name, kind, difficultyId, difficultyName, _, _, _, instanceId = pcall(Globals.GetInstanceInfo)
    if not ok then return nil end
    return { name = plain(name), type = plain(kind), difficultyId = tonumber(plain(difficultyId)), difficultyName = plain(difficultyName),
        instanceId = tonumber(plain(instanceId)) }
end

-- Loot windows ---------------------------------------------------------------------------

-- MobLootCapture tells us what it just saw on which corpses, so a roll
-- that follows can name its creature when there is no doubt about it.
function Rolls.NoteLootWindow(sources)
    if type(sources) ~= "table" then return end
    local now = clock()
    if Rolls.windowCount > MAX_WINDOW_ITEMS then
        Rolls.windowItems, Rolls.windowCount = {}, 0
    end
    for guid, source in pairs(sources) do
        for itemId in pairs(type(source) == "table" and type(source.outputs) == "table" and source.outputs or {}) do
            local seen = Rolls.windowItems[itemId]
            if not seen or now - seen.at > WINDOW_SECONDS then
                if not seen then Rolls.windowCount = Rolls.windowCount + 1 end
                seen = { at = now, corpses = {}, count = 0 }
                Rolls.windowItems[itemId] = seen
            end
            if not seen.corpses[guid] then
                seen.corpses[guid] = { npcId = source.npcId, name = source.name }
                seen.count = seen.count + 1
            end
            seen.at = now
        end
    end
end

local function pinnedSource(itemId, inDungeon)
    local seen = Rolls.windowItems[itemId]
    if not seen or seen.count ~= 1 or clock() - seen.at > WINDOW_SECONDS then return nil end
    local _, corpse = next(seen.corpses)
    if not corpse or not tonumber(corpse.npcId) then return nil end
    local capture = GW.MobLootCapture
    local role = capture and type(capture.SourceRole) == "function" and capture.SourceRole(corpse.npcId, inDungeon) or nil
    return { npcId = corpse.npcId, name = corpse.name, basis = "loot_window_single_source", role = role,
        roleBasis = role and "atlas_npc_id" or nil }
end

-- Saved rolls ----------------------------------------------------------------------------

-- Rolls still waiting for their outcome, kept in SavedVariables: a roll
-- lasts a minute or more, and one decided after a /reload or a reconnect
-- is still closed as won or not won, under its own key.
local MAX_SAVED_ROLLS = 20

local function savedRolls()
    local db = GW.Store and GW.Store.GetDatabase and GW.Store.GetDatabase()
    if type(db) ~= "table" or type(db.meta) ~= "table" then return nil end
    if type(db.meta.lootRollsOpen) ~= "table" then db.meta.lootRollsOpen = {} end
    return db.meta.lootRollsOpen
end

local function savedRollLive(entry, now)
    if type(entry) ~= "table" or type(entry.item) ~= "table" then return false end
    local age = now - (tonumber(entry.startedAt) or 0)
    return age >= 0 and age <= (tonumber(entry.seconds) or DEFAULT_ROLL_SECONDS) + WIN_WINDOW_SECONDS
end

local function saveRoll(roll)
    local saved = savedRolls()
    if not saved or not roll.key then return end
    local now = serverTime()
    local count = 0
    for key, entry in pairs(saved) do
        if savedRollLive(entry, now) then count = count + 1 else saved[key] = nil end
    end
    if roll.outcome ~= "offered" then
        saved[roll.key] = nil
    elseif saved[roll.key] or count < MAX_SAVED_ROLLS then
        saved[roll.key] = { rollId = roll.rollId, startedAt = roll.startedAt, seconds = roll.expiresAt - roll.at, item = roll.item,
            context = roll.context }
    end
end

-- Telemetry ------------------------------------------------------------------------------

-- One event stream per roll; a later outcome is a new revision of it.
local function publish(roll)
    local snapshot = GW.Character and GW.Character.GetCurrentSnapshot and GW.Character.GetCurrentSnapshot()
    if type(snapshot) ~= "table" or not snapshot.characterId or not GW.TelemetryEnvelope or not GW.Store then return false end
    local item = roll.item
    local payload = {
        schemaVersion = 1,
        rollKey = tostring(snapshot.characterId) .. ":" .. roll.key,
        evidence = "group_roll",
        outcome = roll.outcome,
        startedAt = roll.startedAt,
        item = { itemId = item.itemId, itemKey = item.itemKey, name = item.name, qualityId = item.quality, quantity = item.quantity,
            bindOnPickUp = item.bindOnPickUp },
        acquired = roll.outcome == "won" and { basis = "chat_loot_self" } or nil,
        context = roll.context,
    }
    local envelope = GW.TelemetryEnvelope.Build("loot_roll", payload, { capturedAt = roll.startedAt, characterId = snapshot.characterId,
        realm = snapshot.realm, region = snapshot.region, gameBuild = snapshot.gameBuild })
    if not envelope then return false end
    local changed = GW.Store.SetTelemetryEvent("loot_roll:" .. tostring(snapshot.characterId) .. ":" .. roll.key, envelope)
    pcall(saveRoll, roll)
    return changed
end

-- A newly observed item in a corpse-loot window. The caller supplies only
-- item IDs newly recorded for a corpse, so reopening a window is silent.
-- A visible drop is not ownership and never marks a wishlist acquired.
function Rolls.NotifyWishlistLootWindow(outputs, fresh)
    if type(outputs) ~= "table" or type(fresh) ~= "table" then return 0 end
    local notified = 0
    for _, output in ipairs(outputs) do
        local itemId = type(output) == "table" and tonumber(output.itemId) or nil
        if itemId and fresh[itemId] and not output.isCoin and not (output.currencyId and output.currencyId ~= 0) then
            local linkedId, suffixId = Rolls.ParseLink(output.itemLink)
            if not linkedId or linkedId == itemId then
                local key = GW.LootSync.ItemKey(itemId, suffixId)
                if key and not recent(Rolls.windowAlerts, key) and not recent(Rolls.rollAlerts, key) then
                    local item = { itemId = itemId, itemKey = key, name = output.name,
                        texture = output.iconFileDataId, quality = output.qualityId, quantity = output.quantity }
                    -- Binding isn't known from a loot slot. Only the wishlist
                    -- reason can fire here, never a speculative BoE valuation.
                    local alert = GW.LootAlerts and GW.LootAlerts.Evaluate(item)
                    if alert and alert.category == "wishlist" then
                        markRecent(Rolls.windowAlerts, key)
                        local ui = GW.LootAlertUI
                        if ui and ui.Present then pcall(ui.Present, { item = item, alert = alert, lootWindow = true }) end
                        if alert.sound then GW.LootAlerts.PlayChime() end
                        Rolls.stats.alerts = Rolls.stats.alerts + 1
                        notified = notified + 1
                    end
                end
            end
        end
    end
    return notified
end

-- Rolls ----------------------------------------------------------------------------------

local function remember(roll)
    table.insert(Rolls.ended, roll)
    while #Rolls.ended > MAX_ENDED do table.remove(Rolls.ended, 1) end
end

-- After a loading screen: the rolls saved before it that may still be
-- decided, as ended rolls (their frames are gone).
local function restoreRolls()
    local saved = savedRolls()
    if not saved then return end
    local now, at = serverTime(), clock()
    local known = {}
    for _, roll in pairs(Rolls.active) do known[roll.key] = true end
    for _, roll in ipairs(Rolls.ended) do known[roll.key] = true end
    for key, entry in pairs(saved) do
        if not savedRollLive(entry, now) then
            saved[key] = nil
        elseif not known[key] then
            local started = at - (now - entry.startedAt)
            remember({ rollId = entry.rollId, key = key, startedAt = entry.startedAt, at = started,
                expiresAt = started + (tonumber(entry.seconds) or DEFAULT_ROLL_SECONDS), item = entry.item, context = entry.context,
                outcome = "offered", endedAt = at, endReason = "reload", retries = 0 })
        end
    end
end

-- The roll is over or gone: its glow and toast go with it.
function Rolls.End(rollId, reason)
    local roll = Rolls.active[rollId]
    if not roll then return false end
    Rolls.active[rollId] = nil
    roll.endedAt = clock()
    roll.endReason = reason
    if roll.item then remember(roll) end
    local ui = GW.LootAlertUI
    if ui and ui.Release then pcall(ui.Release, roll) end
    return true
end

local function resolve(roll)
    if roll.item or Rolls.active[roll.rollId] ~= roll then return end
    local item = readRoll(roll.rollId)
    if not item then
        roll.retries = roll.retries + 1
        if roll.retries > MAX_RESOLVE_RETRIES or not after(RESOLVE_RETRY_SECONDS, function() resolve(roll) end) then
            -- The client never said what the roll was for: nothing to alert
            -- on, nothing to report, and nothing to guess.
            Rolls.stats.unresolved = Rolls.stats.unresolved + 1
        end
        return
    end
    roll.item = item
    roll.outcome = "offered"
    -- Seen in a roll frame is seen: the item gets its definition from the
    -- link alone (cold cache included), and the drop counts as sighted.
    local economic = GW.EconomicItemTelemetry
    if economic and type(economic.NoteItem) == "function" then
        pcall(economic.NoteItem, { itemId = item.itemId, itemLink = item.link, name = item.name, qualityId = item.quality,
            iconFileDataId = item.texture })
    end
    if GW.DungeonLoot and GW.DungeonLoot.NoteSighting then GW.DungeonLoot.NoteSighting(item.itemId) end
    local instance = instanceContext()
    local source = pinnedSource(item.itemId, instance ~= nil and (instance.type == "party" or instance.type == "raid"))
    local dungeon = GW.DungeonSessions and GW.DungeonSessions.Context and GW.DungeonSessions.Context() or nil
    local encounter = Rolls.lastEncounter
    -- attribution: the creature only from this client's own loot window
    -- (one corpse held the item); otherwise "unattributed". The encounter
    -- below is context (what ended last, and how long ago), never a source.
    roll.context = { instance = instance, source = source, dungeonRun = dungeon,
        attribution = source and "loot_window_single_source" or "unattributed",
        encounter = encounter and clock() - encounter.at <= WINDOW_SECONDS and
            { id = encounter.id, name = encounter.name, secondsSinceEnd = math.floor(clock() - encounter.at) } or nil }
    noteFailure("loot_roll", pcall(publish, roll))

    local alert = GW.LootAlerts.Evaluate(item)
    if alert and not roll.notified then
        roll.alert = alert
        roll.notified = true
        roll.silentAlert = alert.category == "wishlist" and recent(Rolls.windowAlerts, item.itemKey)
        if alert.category == "wishlist" then markRecent(Rolls.rollAlerts, item.itemKey) end
        Rolls.stats.alerts = Rolls.stats.alerts + 1
        local ui = GW.LootAlertUI
        if ui and ui.Present then pcall(ui.Present, roll) end
        if alert.sound and not roll.silentAlert then GW.LootAlerts.PlayChime() end
    end
end

-- START_LOOT_ROLL. The same roll announced again (some clients fire it
-- twice, and other add-ons re-fire it) is the same roll.
function Rolls.Start(rollId, rollTime)
    rollId = tonumber(plain(rollId))
    if not rollId then return nil end
    local now = clock()
    local existing = Rolls.active[rollId]
    if existing then
        if now - existing.at <= DUPLICATE_SECONDS or (existing.item and existing.expiresAt > now) then
            Rolls.stats.duplicates = Rolls.stats.duplicates + 1
            return existing
        end
        -- The id was reused for a new roll before the old one was cleaned up.
        Rolls.End(rollId, "replaced")
    end
    local seconds = tonumber(plain(rollTime))
    seconds = seconds and seconds > 0 and seconds / 1000 or DEFAULT_ROLL_SECONDS
    local startedAt = serverTime()
    Rolls.sequence = (Rolls.sequence or 0) + 1
    local roll = { rollId = rollId, at = now, startedAt = startedAt, expiresAt = now + seconds, retries = 0,
        key = tostring(startedAt) .. "." .. tostring(rollId) .. "." .. tostring(Rolls.sequence) }
    Rolls.active[rollId] = roll
    Rolls.stats.started = Rolls.stats.started + 1
    resolve(roll)
    -- Clients that never send CANCEL_LOOT_ROLL still let go of the roll.
    after(seconds + 1, function()
        if Rolls.active[rollId] == roll then Rolls.End(rollId, "expired") end
    end)
    return roll
end

-- Wins -----------------------------------------------------------------------------------

local selfPatterns = nil

-- "You receive loot: %s." as a pattern, from the client's own strings (so
-- it works in every language), with English as the fallback.
local function selfLootPatterns()
    if selfPatterns then return selfPatterns end
    selfPatterns = {}
    for _, name in ipairs({ "LOOT_ITEM_SELF", "LOOT_ITEM_SELF_MULTIPLE", "LOOT_ITEM_PUSHED_SELF", "LOOT_ITEM_PUSHED_SELF_MULTIPLE" }) do
        local format = Globals[name]
        if type(format) == "string" and format ~= "" then
            local pattern = string.gsub(format, "[%^%$%(%)%.%[%]%*%+%-%?]", "%%%0")
            pattern = string.gsub(pattern, "%%s", "(.+)")
            pattern = string.gsub(pattern, "%%d", "(%%d+)")
            table.insert(selfPatterns, "^" .. pattern .. "$")
        end
    end
    if #selfPatterns == 0 then
        selfPatterns = { "^You receive loot: (.+)%.$", "^You receive item: (.+)%.$" }
    end
    return selfPatterns
end

-- CHAT_MSG_LOOT. Only the character's own receipt counts; another
-- player's "receives loot" line never does.
function Rolls.NoteLootMessage(message)
    message = plain(message)
    if type(message) ~= "string" or (not next(Rolls.active) and #Rolls.ended == 0) then return false end
    local received = nil
    for _, pattern in ipairs(selfLootPatterns()) do
        received = string.match(message, pattern)
        if received then break end
    end
    local itemId, suffixId = Rolls.ParseLink(received)
    if not itemId then return false end
    local itemKey = GW.LootSync.ItemKey(itemId, suffixId)
    local now = clock()
    local won = nil
    local function consider(roll)
        if roll.item and roll.item.itemKey == itemKey and roll.outcome == "offered" and now - roll.at <= WIN_WINDOW_SECONDS + (roll.expiresAt - roll.at) then
            if not won or roll.at > won.at then won = roll end
        end
    end
    for _, roll in pairs(Rolls.active) do consider(roll) end
    for _, roll in ipairs(Rolls.ended) do consider(roll) end
    if not won then return false end
    won.outcome = "won"
    Rolls.stats.won = Rolls.stats.won + 1
    pcall(publish, won)
    -- It stops alerting now; the website confirms it from the next sync.
    local entry = GW.LootSync.WishlistEntry(itemId, itemKey)
    if entry then GW.LootSync.MarkAcquired(entry.itemKey) end
    return true
end

-- Every loot line ------------------------------------------------------------------------

-- The client's loot lines, most specific first ("x%d" before the plain
-- form, "You won" before "%s won"). who: "self" or "other"; kind: "loot"
-- or "won"; pushed: an item handed over rather than looted (quest rewards,
-- items created or given).
local LOOT_LINES = {
    { "LOOT_ITEM_SELF_MULTIPLE", "self", "loot" }, { "LOOT_ITEM_SELF", "self", "loot" },
    { "LOOT_ITEM_PUSHED_SELF_MULTIPLE", "self", "loot", true }, { "LOOT_ITEM_PUSHED_SELF", "self", "loot", true },
    { "LOOT_ROLL_YOU_WON", "self", "won" },
    { "LOOT_ITEM_MULTIPLE", "other", "loot" }, { "LOOT_ITEM", "other", "loot" },
    { "LOOT_ITEM_PUSHED_MULTIPLE", "other", "loot", true }, { "LOOT_ITEM_PUSHED", "other", "loot", true },
    { "LOOT_ROLL_WON", "other", "won" },
}
-- English, for a client that lacks one of the strings.
local LOOT_LINE_FALLBACK = {
    LOOT_ITEM_SELF = "You receive loot: %s.", LOOT_ITEM_SELF_MULTIPLE = "You receive loot: %sx%d.",
    LOOT_ITEM_PUSHED_SELF = "You receive item: %s.", LOOT_ITEM_PUSHED_SELF_MULTIPLE = "You receive item: %sx%d.",
    LOOT_ROLL_YOU_WON = "You won: %s", LOOT_ITEM = "%s receives loot: %s.", LOOT_ITEM_MULTIPLE = "%s receives loot: %sx%d.",
    LOOT_ITEM_PUSHED = "%s receives item: %s.", LOOT_ITEM_PUSHED_MULTIPLE = "%s receives item: %sx%d.", LOOT_ROLL_WON = "%s won: %s",
}

-- A format string ("%s receives loot: %s.", "%2$s ... %1$s") as an anchored
-- pattern and the argument each capture fills.
function Rolls.CompileLootFormat(format)
    if type(format) ~= "string" or format == "" then return nil end
    local parts, order, position, index = { "^" }, {}, 0, 1
    while index <= #format do
        local char = string.sub(format, index, index)
        if char == "%" then
            local argument, kind, nextIndex = string.match(format, "^%%(%d)%$([sd])()", index)
            if not kind then kind, nextIndex = string.match(format, "^%%([sd])()", index) end
            if kind then
                position = position + 1
                table.insert(order, { argument = tonumber(argument) or position, kind = kind })
                table.insert(parts, kind == "d" and "(%d+)" or "(.-)")
                index = nextIndex
            else
                -- "%%" is a literal percent sign.
                table.insert(parts, "%%")
                index = index + (string.sub(format, index + 1, index + 1) == "%" and 2 or 1)
            end
        else
            table.insert(parts, (string.gsub(char, "[%^%$%(%)%.%[%]%*%+%-%?]", "%%%0")))
            index = index + 1
        end
    end
    table.insert(parts, "$")
    return { pattern = table.concat(parts), order = order }
end

local compiledLines = nil

local function lootLines()
    if compiledLines then return compiledLines end
    compiledLines = {}
    for _, line in ipairs(LOOT_LINES) do
        local format = Globals[line[1]]
        if type(format) ~= "string" or format == "" then format = LOOT_LINE_FALLBACK[line[1]] end
        local compiled = Rolls.CompileLootFormat(format)
        if compiled then
            compiled.who, compiled.kind, compiled.pushed = line[2], line[3], line[4] == true
            table.insert(compiledLines, compiled)
        end
    end
    return compiledLines
end

-- CHAT_MSG_LOOT as { who, kind, pushed, link, itemId, suffixId, itemKey,
-- quantity }, or nil. The player named in the line is read past, never
-- returned: only whether it was this character.
function Rolls.ParseLootMessage(message)
    message = plain(message)
    if type(message) ~= "string" or not string.find(message, "item:", 1, true) then return nil end
    for _, line in ipairs(lootLines()) do
        local captures = { string.match(message, line.pattern) }
        if captures[1] ~= nil then
            local link, quantity = nil, nil
            for position, spec in ipairs(line.order) do
                local value = captures[position]
                if spec.kind == "d" then
                    quantity = quantity or tonumber(value)
                elseif not link and Rolls.ParseLink(value) then
                    link = value
                end
            end
            local itemId, suffixId = Rolls.ParseLink(link)
            if itemId then
                return { who = line.who, kind = line.kind, pushed = line.pushed, link = link, itemId = itemId, suffixId = suffixId,
                    itemKey = GW.LootSync.ItemKey(itemId, suffixId), quantity = quantity or 1 }
            end
        end
    end
    return nil
end

-- "Fern won: [item]": a roll this client saw for that item went to someone
-- else. The oldest open offer of that item is the one decided; it is
-- reported as not won, with nobody's name.
function Rolls.NoteRollLost(itemKey)
    local now = clock()
    local lost = nil
    local function consider(roll)
        if roll.item and roll.item.itemKey == itemKey and roll.outcome == "offered"
            and now - roll.at <= WIN_WINDOW_SECONDS + (roll.expiresAt - roll.at) then
            if not lost or roll.at < lost.at then lost = roll end
        end
    end
    for _, roll in pairs(Rolls.active) do consider(roll) end
    for _, roll in ipairs(Rolls.ended) do consider(roll) end
    if not lost then return false end
    lost.outcome = "not_won"
    pcall(publish, lost)
    return true
end

-- Whether this client saw a roll for the item recently: the loot line that
-- follows it ("<player> won", "<player> receives loot") is that roll's drop.
local function rolledRecently(itemKey)
    local now = clock()
    local function matches(roll)
        return roll.item and roll.item.itemKey == itemKey and now >= roll.at and now - roll.at <= WIN_WINDOW_SECONDS + (roll.expiresAt - roll.at)
    end
    for _, roll in pairs(Rolls.active) do
        if matches(roll) then return true end
    end
    for _, roll in ipairs(Rolls.ended) do
        if matches(roll) then return true end
    end
    return false
end

local function itemIcon(itemId)
    if type(Globals.GetItemInfoInstant) ~= "function" then return nil end
    local ok, _, _, _, _, icon = pcall(Globals.GetItemInfoInstant, itemId)
    return ok and plain(icon) or nil
end

-- Someone else in the group received a wishlisted item ("<player> receives
-- loot: [item]", "<player> won: [item]"). This client may never have
-- opened the corpse or seen a roll (round robin, master loot, a roll frame
-- another add-on replaced): the drop is still announced, once. Not when a
-- window, a roll or an earlier line here already announced it. Seeing it
-- go to someone else never marks it acquired.
function Rolls.NotifyWishlistChat(line)
    if type(line) ~= "table" or line.who ~= "other" or line.pushed or type(line.itemKey) ~= "string" then return false end
    local key = line.itemKey
    local dungeonLoot = GW.DungeonLoot
    if recent(Rolls.windowAlerts, key, CHAT_JOIN_SECONDS) or recent(Rolls.rollAlerts, key, CHAT_JOIN_SECONDS)
        or recent(Rolls.chatAlerts, key, CHAT_JOIN_SECONDS) or rolledRecently(key) then
        return false
    end
    -- Seen dropping here already (a window, a roll or a line; kept across a
    -- /reload): that sighting was the announcement.
    if dungeonLoot and type(dungeonLoot.RecentlySeen) == "function" and dungeonLoot.RecentlySeen(line.itemId, CHAT_JOIN_SECONDS) then
        return false
    end
    local item = { itemId = line.itemId, itemKey = key, name = type(line.link) == "string" and string.match(line.link, "%[(.-)%]") or nil,
        quality = dungeonLoot and dungeonLoot.LinkQuality and dungeonLoot.LinkQuality(line.link) or nil, texture = itemIcon(line.itemId),
        quantity = line.quantity }
    -- Binding is unknown from a chat line: only the wishlist can fire here.
    local alert = GW.LootAlerts and GW.LootAlerts.Evaluate(item)
    if not alert or alert.category ~= "wishlist" then return false end
    markRecent(Rolls.chatAlerts, key)
    local ui = GW.LootAlertUI
    if ui and ui.Present then pcall(ui.Present, { item = item, alert = alert, lootWindow = true, chat = true }) end
    if alert.sound then GW.LootAlerts.PlayChime() end
    Rolls.stats.alerts = Rolls.stats.alerts + 1
    return true
end

-- This character received an item ("You receive loot", "You receive item"):
-- a wishlisted one stops alerting at once, however it came (a roll, a
-- free-for-all or round-robin corpse, a master looter, a quest), until the
-- website's next list. The same rule the roll win already followed.
local function noteReceived(line)
    if line.who ~= "self" or line.kind ~= "loot" then return end
    local entry = GW.LootSync.WishlistEntry(line.itemId, line.itemKey)
    if entry and not GW.LootSync.IsAcquired(entry.itemKey) then GW.LootSync.MarkAcquired(entry.itemKey) end
end

-- Every loot line: the item gets a definition, a roll someone else won is
-- closed as not won, and in a dungeon a drop no window or roll here showed
-- is reported as unattributed chat evidence (GW.DungeonLoot).
function Rolls.OnLootMessage(message)
    local line = Rolls.ParseLootMessage(message)
    if line then
        local diagnostics = GW.DungeonDiagnostics
        if diagnostics and type(diagnostics.NoteLootLine) == "function" then diagnostics.NoteLootLine() end
        noteFailure("wishlist chat alert", pcall(Rolls.NotifyWishlistChat, line))
        local economic = GW.EconomicItemTelemetry
        if economic and type(economic.NoteItem) == "function" then
            noteFailure("item details", pcall(economic.NoteItem, { itemId = line.itemId, itemLink = line.link, name = string.match(line.link, "%[(.-)%]") }))
        end
        if line.kind == "won" and line.who == "other" then Rolls.NoteRollLost(line.itemKey) end
        if not line.pushed and GW.DungeonLoot and type(GW.DungeonLoot.RecordChat) == "function" then
            noteFailure("dungeon_loot chat", pcall(GW.DungeonLoot.RecordChat, line))
        end
    end
    local won = Rolls.NoteLootMessage(message)
    if line then pcall(noteReceived, line) end
    return won
end

-- Events ---------------------------------------------------------------------------------

Rolls.EVENTS = { "START_LOOT_ROLL", "CANCEL_LOOT_ROLL", "CHAT_MSG_LOOT", "ENCOUNTER_END", "PLAYER_ENTERING_WORLD" }

function Rolls.OnEvent(event, ...)
    if event == "START_LOOT_ROLL" then
        Rolls.Start(...)
    elseif event == "CANCEL_LOOT_ROLL" then
        Rolls.End(tonumber(plain((...))), "cancelled")
    elseif event == "CHAT_MSG_LOOT" then
        Rolls.OnLootMessage((...))
    elseif event == "ENCOUNTER_END" then
        local id, name, _, _, success = ...
        success = plain(success)
        if success == 1 or success == true then
            Rolls.lastEncounter = { id = tonumber(plain(id)), name = plain(name), at = clock() }
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        -- A loading screen ends every roll frame; none survives a reload.
        local ids = {}
        for rollId in pairs(Rolls.active) do table.insert(ids, rollId) end
        for _, rollId in ipairs(ids) do Rolls.End(rollId, "world") end
        restoreRolls()
    end
end

function Rolls:Initialize()
    if self.eventFrame or type(Globals.CreateFrame) ~= "function" then return end
    local frame = Globals.CreateFrame("Frame")
    self.registered = {}
    for _, event in ipairs(Rolls.EVENTS) do
        local ok, result = pcall(frame.RegisterEvent, frame, event)
        self.registered[event] = ok and result ~= false
    end
    frame:SetScript("OnEvent", function(_, event, ...)
        -- A roll must never raise a Lua error into the middle of a fight.
        local ok, message = pcall(Rolls.OnEvent, event, ...)
        if not ok then noteFailure("loot event " .. tostring(event), ok, message) end
    end)
    self.eventFrame = frame
end

Rolls:Initialize()
