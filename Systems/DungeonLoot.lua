local _, GW = ...

-- Dungeon loot nobody can pin on a creature: `dungeon_loot` events.
--
-- Inside dungeons the client hides creature GUIDs (secret values; see
-- references/DungeonPlanner/docs/COMPATIBILITY.md, "Creature GUIDs ... secret
-- inside dungeons"). A loot window whose slots cannot be tied to a corpse
-- through GetLootSourceInfo is no `mob_loot` fact, but the items in it still
-- dropped in this dungeon. They are reported here, and only here, as
-- unattributed: no creature, no boss, never guessed from timing.
--
-- Two kinds of evidence, never merged:
--   loot_window  items this character saw in a loot window in a party or
--                raid instance, with no readable corpse for them
--   chat_loot    the game's own loot line ("X receives loot: [item]") for an
--                uncommon or better item nobody here saw drop otherwise; who
--                received it is never kept beyond self or group_member
--
-- Everything is a table read or two per loot event: no scanning, no timers.
GW.DungeonLoot = GW.DungeonLoot or {}

local Loot = GW.DungeonLoot
local Globals = _G or {}

local SCHEMA_VERSION = 1
-- A window whose items all sat in a window of the same run this recently
-- is that window again (reopened, or LOOT_READY then LOOT_OPENED).
local REOPEN_SECONDS = 1800
local MAX_WINDOWS = 40
-- A chat line for an item seen in a window or a roll this recently is that
-- same drop.
local SIGHTING_SECONDS = 600
local MAX_SIGHTINGS = 200
-- Chat evidence starts at uncommon: herbs, ore, cloth and junk that group
-- members gather or loot are no dungeon drop worth a record.
local MIN_CHAT_QUALITY = 2
Loot.REOPEN_SECONDS = REOPEN_SECONDS
Loot.SIGHTING_SECONDS = SIGHTING_SECONDS
Loot.MIN_CHAT_QUALITY = MIN_CHAT_QUALITY

local function plain(value)
    if value == nil then return nil end
    if type(Globals.issecretvalue) == "function" then
        local ok, secret = pcall(Globals.issecretvalue, value)
        if not ok or secret then return nil end
    end
    return value
end

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, value = pcall(fn, ...)
    return ok and plain(value) or nil
end

local function serverTime()
    return tonumber(call(Globals.GetServerTime)) or 0
end

-- The instance, as the client names it, when it is a dungeon or raid.
function Loot.Instance()
    if type(Globals.GetInstanceInfo) ~= "function" then return nil end
    local ok, name, kind, difficultyId, difficultyName, _, _, _, instanceId = pcall(Globals.GetInstanceInfo)
    if not ok then return nil end
    kind = plain(kind)
    if kind ~= "party" and kind ~= "raid" then return nil end
    return { name = plain(name), type = kind, difficultyId = tonumber(plain(difficultyId)), difficultyName = plain(difficultyName),
        instanceId = tonumber(plain(instanceId)) }
end

local function snapshot()
    local character = GW.Character
    local value = character and type(character.GetCurrentSnapshot) == "function" and character.GetCurrentSnapshot() or nil
    return type(value) == "table" and value.characterId and value or nil
end

local function dungeonRun()
    local sessions = GW.DungeonSessions
    return sessions and type(sessions.Context) == "function" and sessions.Context() or nil
end

-- Saved windows --------------------------------------------------------------------------

local function store()
    local db = GW.Store and GW.Store.GetDatabase and GW.Store.GetDatabase()
    if type(db) ~= "table" or type(db.meta) ~= "table" then return nil end
    local saved = db.meta.dungeonLootSeen
    if type(saved) ~= "table" or type(saved.windows) ~= "table" then
        saved = { seq = 0, windows = {} }
        db.meta.dungeonLootSeen = saved
    end
    return saved
end

-- Sightings ------------------------------------------------------------------------------

-- When each item was last seen dropping here (server time), kept with the
-- windows so a loot line that arrives after a /reload (a roll decided, a
-- master looter handing out) is still known as that drop.
Loot.sightings = Loot.sightings or {}

local function sightingStore()
    local saved = store()
    if not saved then return Loot.sightings end
    if type(saved.sightings) ~= "table" then saved.sightings = {} end
    return saved.sightings
end

-- Any collector that saw an item drop (a corpse window, a roll) says so.
function Loot.NoteSighting(itemId)
    itemId = tonumber(itemId)
    if not itemId then return end
    local sightings = sightingStore()
    local now = serverTime()
    if sightings[itemId] == nil then
        local count = 0
        for _ in pairs(sightings) do count = count + 1 end
        if count >= MAX_SIGHTINGS then
            for id, at in pairs(sightings) do
                if type(at) ~= "number" or now < at or now - at > SIGHTING_SECONDS then sightings[id] = nil end
            end
            count = 0
            for _ in pairs(sightings) do count = count + 1 end
            if count >= MAX_SIGHTINGS then
                for id in pairs(sightings) do sightings[id] = nil end
            end
        end
    end
    sightings[itemId] = now
end

function Loot.RecentlySeen(itemId, seconds)
    local at = tonumber(sightingStore()[tonumber(itemId) or 0])
    local now = serverTime()
    return at ~= nil and now >= at and now - at <= (seconds or SIGHTING_SECONDS)
end

local function scopeOf(instance, run)
    if run and run.runId then return "run:" .. tostring(run.runId) end
    return "instance:" .. tostring(instance.instanceId) .. ":" .. tostring(instance.difficultyId)
end

local function prune(saved, now)
    local kept = {}
    for _, window in ipairs(saved.windows) do
        local at = type(window) == "table" and tonumber(window.at) or nil
        if at and now >= at and now - at <= REOPEN_SECONDS then table.insert(kept, window) end
    end
    while #kept > MAX_WINDOWS do table.remove(kept, 1) end
    saved.windows = kept
end

-- The window already recorded for this scope that still holds every item,
-- if any. A saved window holds what is left on its corpse: looted slots
-- leave it (Loot.SlotCleared), and an emptied one is gone.
local function reopened(saved, scope, items)
    for _, window in ipairs(saved.windows) do
        if window.scope == scope and type(window.items) == "table" then
            local inside = true
            for _, item in ipairs(items) do
                local quantity = tonumber(window.items[item.itemId])
                if not quantity or item.quantity > quantity then inside = false break end
            end
            if inside then return window end
        end
    end
    return nil
end

-- The loot window open now, when it was recorded (or recognised) here: its
-- saved window and which slot holds which of its items.
local openWindow = nil

local function publish(identity, observationId, payload, capturedAt)
    local envelope = GW.TelemetryEnvelope and GW.TelemetryEnvelope.Build("dungeon_loot", payload, { capturedAt = capturedAt,
        characterId = identity.characterId, realm = identity.realm, region = identity.region, gameBuild = identity.gameBuild })
    if not envelope or not GW.Store or type(GW.Store.SetTelemetryEvent) ~= "function" then return false end
    return GW.Store.SetTelemetryEvent("dungeon_loot:" .. tostring(identity.characterId) .. ":" .. observationId, envelope) and true or false
end

local function nextId(saved, prefix, now)
    saved.seq = (tonumber(saved.seq) or 0) + 1
    return prefix .. ":" .. tostring(now) .. "." .. tostring(saved.seq)
end

-- items: { itemId, name, qualityId, iconFileDataId, quantity, isQuestItem }
-- from one loot window, none of them tied to a corpse. info: { reason
-- ("source_unreadable" or "source_incomplete"), slotCount, lootMethod,
-- slots = { [lootSlot] = { itemId, quantity } } for those items }.
-- Returns the set of item IDs reported, or nil (not a dungeon, nothing to
-- report, or this window again).
function Loot.RecordWindow(items, info)
    if type(items) ~= "table" or #items == 0 then return nil end
    local instance = Loot.Instance()
    local identity = snapshot()
    if not instance or not instance.instanceId or not identity then return nil end
    local saved = store()
    if not saved then return nil end
    local now = serverTime()
    prune(saved, now)
    local run = dungeonRun()
    local scope = scopeOf(instance, run)
    info = type(info) == "table" and info or {}
    local slots = type(info.slots) == "table" and info.slots or {}
    local known = reopened(saved, scope, items)
    if known then
        openWindow = { window = known, slots = slots }
        return nil
    end
    local outputs, fresh, quantities = {}, {}, {}
    for _, item in ipairs(items) do
        table.insert(outputs, { itemId = item.itemId, name = item.name, qualityId = item.qualityId, iconFileDataId = item.iconFileDataId,
            quantity = item.quantity, isQuestItem = item.isQuestItem })
        fresh[item.itemId] = true
        quantities[item.itemId] = item.quantity
    end
    table.sort(outputs, function(a, b) return a.itemId < b.itemId end)
    local observationId = nextId(saved, "w", now)
    local ok = publish(identity, observationId, {
        schemaVersion = SCHEMA_VERSION, observationId = observationId, evidence = "loot_window",
        attribution = "unattributed", attributionReason = info.reason or "source_unreadable",
        source = { kind = "unknown" },
        outputs = outputs,
        context = { instance = instance, dungeonRun = run, lootMethod = info.lootMethod },
        capture = { visibility = "visible_to_observer", yieldBasis = "loot_window", inspection = "partial",
            partialReason = "unattributed", slotCount = info.slotCount, observedAt = now },
    }, now)
    if not ok then return nil end
    local window = { at = now, scope = scope, items = quantities }
    table.insert(saved.windows, window)
    openWindow = { window = window, slots = slots }
    for itemId in pairs(fresh) do Loot.NoteSighting(itemId) end
    if run and GW.DungeonSessions.NoteLoot then pcall(GW.DungeonSessions.NoteLoot) end
    return fresh
end

-- LOOT_SLOT_CLEARED: an item left the open window (this character or
-- another took it). What is still on the corpse stays known, so a reopened
-- window is recognised; a corpse emptied cannot be opened again, so the
-- next window holding the same items (one more Linen Cloth from the next
-- Defias) is another drop.
function Loot.SlotCleared(slot)
    local open = openWindow
    slot = tonumber(slot)
    local taken = open and slot and open.slots[slot] or nil
    if not taken then return end
    open.slots[slot] = nil
    local items = open.window.items
    local left = (tonumber(items[taken.itemId]) or 0) - (tonumber(taken.quantity) or 1)
    items[taken.itemId] = left > 0 and left or nil
    if next(items) == nil then
        local saved = store()
        for index, window in ipairs(saved and saved.windows or {}) do
            if window == open.window then
                table.remove(saved.windows, index)
                break
            end
        end
        openWindow = nil
    end
end

function Loot.WindowClosed()
    openWindow = nil
end

if type(Globals.CreateFrame) == "function" then
    local frame = Globals.CreateFrame("Frame")
    pcall(frame.RegisterEvent, frame, "LOOT_SLOT_CLEARED")
    pcall(frame.RegisterEvent, frame, "LOOT_CLOSED")
    frame:SetScript("OnEvent", function(_, event, slot)
        if event == "LOOT_SLOT_CLEARED" then
            pcall(Loot.SlotCleared, slot)
        else
            Loot.WindowClosed()
        end
    end)
end

-- Chat -----------------------------------------------------------------------------------

local LINK_QUALITY = { ["9d9d9d"] = 0, ffffff = 1, ["1eff00"] = 2, ["0070dd"] = 3, a335ee = 4, ff8000 = 5, e6cc80 = 6 }

-- An item link's quality: its colour, else what the client's item cache
-- says. nil when neither knows.
function Loot.LinkQuality(link)
    if type(link) ~= "string" then return nil end
    local color = string.match(link, "|c%x%x(%x%x%x%x%x%x)")
    local quality = color and LINK_QUALITY[string.lower(color)]
    if quality then return quality end
    if type(Globals.GetItemInfo) == "function" then
        local ok, _, _, value = pcall(Globals.GetItemInfo, link)
        return ok and tonumber(plain(value)) or nil
    end
    return nil
end

-- A loot line from the chat (LootRolls.ParseLootMessage): { itemId, link,
-- quantity, who = "self" | "other" }. Reported once per drop, in a
-- dungeon, for uncommon or better items no window or roll here showed.
function Loot.RecordChat(line)
    if type(line) ~= "table" or not tonumber(line.itemId) then return false end
    local itemId = tonumber(line.itemId)
    if Loot.RecentlySeen(itemId) then return false end
    local quality = Loot.LinkQuality(line.link)
    if not quality or quality < MIN_CHAT_QUALITY then return false end
    local instance = Loot.Instance()
    local identity = snapshot()
    if not instance or not instance.instanceId or not identity then return false end
    local saved = store()
    if not saved then return false end
    local now = serverTime()
    local observationId = nextId(saved, "c", now)
    local ok = publish(identity, observationId, {
        schemaVersion = SCHEMA_VERSION, observationId = observationId, evidence = "chat_loot",
        attribution = "unattributed", attributionReason = "chat_message",
        source = { kind = "unknown" },
        -- Never a name: only whether it was this character.
        recipient = line.who == "self" and "self" or "group_member",
        outputs = { { itemId = itemId, name = type(line.link) == "string" and string.match(line.link, "%[(.-)%]") or nil, qualityId = quality,
            quantity = math.max(1, math.floor(tonumber(line.quantity) or 1)) } },
        context = { instance = instance, dungeonRun = dungeonRun(), lootMethod = call(Globals.GetLootMethod) },
        capture = { visibility = "chat_message", yieldBasis = "chat_loot", inspection = "partial", partialReason = "unattributed",
            observedAt = now },
    }, now)
    if ok then Loot.NoteSighting(itemId) end
    return ok
end
