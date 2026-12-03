local _, GW = ...

-- /gw dungeon status: whether dungeon collection is working, on request.
--
-- Session counters only, in memory: kept when a loot record reaches the
-- outbound queue (one table read per write, see the Store wrapper below)
-- and when a capture step fails. Nothing here is saved or sent, nothing
-- polls, nothing scans a tooltip; the report reads what other systems
-- already hold, only when asked.
GW.DungeonDiagnostics = GW.DungeonDiagnostics or {}

local Diagnostics = GW.DungeonDiagnostics
local Globals = _G or {}

local MAX_ITEMS = 300
local MAX_STREAMS = 4000
local MAX_ERRORS = 5
local LIST_LIMIT = 6
-- "New to our data" starts at uncommon: the reference lists name notable
-- drops, not cloth and junk every creature carries.
local MIN_NEW_QUALITY = 2

local function plain(value)
    if value == nil then return nil end
    if type(Globals.issecretvalue) == "function" then
        local ok, secret = pcall(Globals.issecretvalue, value)
        if not ok or secret then return nil end
    end
    return value
end

local function serverTime()
    if type(Globals.GetServerTime) ~= "function" then return 0 end
    local ok, value = pcall(Globals.GetServerTime)
    return ok and tonumber(plain(value)) or 0
end

local function freshState()
    return {
        streams = {}, streamCount = 0,
        corpses = { boss = 0, rare = 0, other = 0, outside = 0 },
        windows = 0, chat = 0, rolls = 0, lootLines = 0,
        items = {}, itemOrder = {}, itemsDropped = 0,
        errors = {}, errorCount = 0,
    }
end

Diagnostics.state = Diagnostics.state or freshState()

-- Tests start over with this; the game never calls it.
function Diagnostics.Reset()
    Diagnostics.state = freshState()
end

-- Capture errors ---------------------------------------------------------------------------

-- A capture step that failed (its pcall returned false): counted, and the
-- last few kept with where they happened.
function Diagnostics.NoteError(where, message)
    local state = Diagnostics.state
    state.errorCount = state.errorCount + 1
    local text = tostring(message or "unknown error")
    if #text > 160 then text = string.sub(text, 1, 157) .. "..." end
    table.insert(state.errors, { where = tostring(where or "capture"), message = text, at = serverTime() })
    while #state.errors > MAX_ERRORS do table.remove(state.errors, 1) end
end

-- A loot line the chat parser understood (LootRolls.OnLootMessage).
function Diagnostics.NoteLootLine()
    local state = Diagnostics.state
    state.lootLines = state.lootLines + 1
end

-- Loot records -----------------------------------------------------------------------------

local function dungeonInstance(instance)
    if type(instance) ~= "table" then return nil end
    local id = tonumber(instance.instanceId)
    if not id or (instance.type ~= "party" and instance.type ~= "raid") then return nil end
    return id, instance.name
end

-- One item seen in a dungeon, by where it came from: a creature (npcId),
-- or the instance alone when nothing tied it to one.
local function noteItem(state, instance, itemId, name, quality, source)
    local instanceId, instanceName = dungeonInstance(instance)
    itemId = tonumber(itemId)
    if not instanceId or not itemId then return end
    local npcId = source and tonumber(source.npcId) or nil
    local key = instanceId .. ":" .. tostring(npcId or "") .. ":" .. itemId
    local item = state.items[key]
    if item then
        item.name = item.name or name
        item.quality = item.quality or tonumber(quality)
        return
    end
    if #state.itemOrder >= MAX_ITEMS then
        state.itemsDropped = state.itemsDropped + 1
        return
    end
    item = { itemId = itemId, name = name, quality = tonumber(quality), instanceId = instanceId, instanceName = instanceName,
        npcId = npcId, sourceName = source and source.name or nil, role = source and source.role or nil }
    state.items[key] = item
    table.insert(state.itemOrder, item)
end

local HANDLERS = {
    mob_loot = function(state, payload, first)
        local source = type(payload.source) == "table" and payload.source or {}
        local instance = type(payload.context) == "table" and payload.context.instance or nil
        if first then
            local role = dungeonInstance(instance) and (source.role or "other") or "outside"
            state.corpses[role] = (state.corpses[role] or 0) + 1
        end
        for _, output in ipairs(type(payload.outputs) == "table" and payload.outputs or {}) do
            noteItem(state, instance, output.itemId, output.name, output.qualityId, source)
        end
    end,
    dungeon_loot = function(state, payload, first)
        if first then
            if payload.evidence == "chat_loot" then state.chat = state.chat + 1 else state.windows = state.windows + 1 end
        end
        local instance = type(payload.context) == "table" and payload.context.instance or nil
        for _, output in ipairs(type(payload.outputs) == "table" and payload.outputs or {}) do
            noteItem(state, instance, output.itemId, output.name, output.qualityId, nil)
        end
    end,
    loot_roll = function(state, payload, first)
        if first then state.rolls = state.rolls + 1 end
        local context = type(payload.context) == "table" and payload.context or {}
        local item = type(payload.item) == "table" and payload.item or {}
        local source = type(context.source) == "table" and context.source.npcId and context.source or nil
        noteItem(state, context.instance, item.itemId, item.name, item.qualityId, source)
    end,
}

local function noteEvent(streamKey, envelope)
    local handler = type(envelope) == "table" and HANDLERS[envelope.eventType]
    if not handler or type(envelope.payload) ~= "table" then return end
    local state = Diagnostics.state
    local first = not state.streams[streamKey]
    if first and state.streamCount < MAX_STREAMS then
        state.streams[streamKey] = true
        state.streamCount = state.streamCount + 1
    end
    handler(state, envelope.payload, first)
end
Diagnostics.NoteEvent = noteEvent

-- Every loot record goes through the Store: counting it there needs no
-- change to the collectors, and only a record actually queued counts.
local outboundStore = GW.Store
local originalSetEvent = type(outboundStore) == "table" and outboundStore.SetTelemetryEvent or nil
if type(originalSetEvent) == "function" then
    outboundStore.SetTelemetryEvent = function(streamKey, envelope, precomputedFingerprint)
        local changed = originalSetEvent(streamKey, envelope, precomputedFingerprint)
        if changed then
            local ok, message = pcall(noteEvent, streamKey, envelope)
            if not ok then Diagnostics.NoteError("diagnostics", message) end
        end
        return changed
    end
end

-- Reference loot -----------------------------------------------------------------------------

local references = {}

local function normalize(name)
    local guide = GW.DungeonGuide
    if guide and type(guide.NormalizeName) == "function" then return guide.NormalizeName(name) end
    return type(name) == "string" and string.lower(name) or nil
end

-- The atlas's loot for an instance: every item listed anywhere in it, and
-- each creature's own list (its loot, and "other" drops naming it). false
-- when the atlas has no such instance. Built once per instance, on request.
local function reference(instanceId)
    local cached = references[instanceId]
    if cached ~= nil then return cached or nil end
    local guide = GW.DungeonGuide
    local ok, dungeon = false, nil
    if guide and type(guide.Dungeon) == "function" then ok, dungeon = pcall(guide.Dungeon, instanceId) end
    if not ok or type(dungeon) ~= "table" then
        references[instanceId] = false
        return nil
    end
    local built = { name = dungeon.name, all = {}, byNpc = {}, names = {} }
    local byName = {}
    for _, list in ipairs({ dungeon.bosses or {}, dungeon.rares or {}, dungeon.trash or {} }) do
        for _, creature in ipairs(list) do
            local npc = tonumber(creature.npc)
            local key = normalize(creature.name)
            if npc and key then byName[key] = npc end
            if npc then built.names[npc] = built.names[npc] or creature.name end
            if npc and type(creature.loot) == "table" and #creature.loot > 0 then
                local set = built.byNpc[npc] or {}
                for _, itemId in ipairs(creature.loot) do
                    set[itemId] = true
                    built.all[itemId] = true
                end
                built.byNpc[npc] = set
            end
        end
    end
    for _, entry in ipairs(dungeon.other or {}) do
        if entry.item then
            built.all[entry.item] = true
            for from in string.gmatch(type(entry.from) == "string" and entry.from or "", "[^,]+") do
                local npc = byName[normalize(from) or ""]
                if npc then
                    built.byNpc[npc] = built.byNpc[npc] or {}
                    built.byNpc[npc][entry.item] = true
                end
            end
        end
    end
    references[instanceId] = built
    return built
end
Diagnostics.Reference = reference

-- Whether an item seen this session is in our data: nil (it is), "source"
-- (listed in this dungeon, not for this creature), "item" (not listed in
-- this dungeon at all) or "instance" (the atlas has no loot for it).
-- Without a creature, only the instance is checked.
function Diagnostics.Verdict(item)
    local built = reference(item.instanceId)
    if not built then return "instance" end
    local own = item.npcId and built.byNpc[item.npcId]
    if own then
        if own[item.itemId] then return nil end
        return built.all[item.itemId] and "source" or "item"
    end
    return not built.all[item.itemId] and "item" or nil
end

-- Report -----------------------------------------------------------------------------------

local function ago(at)
    local seconds = math.max(0, serverTime() - (tonumber(at) or 0))
    if seconds < 60 then return "just now" end
    if seconds < 5400 then return math.floor(seconds / 60 + 0.5) .. "m ago" end
    if seconds < 172800 then return math.floor(seconds / 3600 + 0.5) .. "h ago" end
    return math.floor(seconds / 86400 + 0.5) .. "d ago"
end

local function itemName(item)
    if item.name then return item.name end
    local guide = GW.DungeonGuide
    local known = guide and type(guide.Item) == "function" and guide.Item(item.itemId) or nil
    return type(known) == "table" and known.n or ("item " .. item.itemId)
end

local function listed(parts, total)
    if total > #parts then table.insert(parts, "+" .. (total - #parts) .. " more") end
    return table.concat(parts, "; ")
end

local function counts(map, order)
    local parts, keys = {}, {}
    for key in pairs(map) do table.insert(keys, key) end
    table.sort(keys, function(left, right)
        if map[left] ~= map[right] then return map[left] > map[right] end
        return tostring(left) < tostring(right)
    end)
    for index, key in ipairs(keys) do
        if order and index > order then
            table.insert(parts, "+" .. (#keys - order) .. " more types")
            break
        end
        table.insert(parts, tostring(key) .. " " .. map[key])
    end
    return table.concat(parts, ", ")
end

local function dungeonLines(add)
    local sessions = GW.DungeonSessions
    local ok, run = false, nil
    if sessions and type(sessions.Current) == "function" then ok, run = pcall(sessions.Current) end
    run = ok and type(run) == "table" and run or nil
    local loot = GW.DungeonLoot
    local here = loot and type(loot.Instance) == "function" and loot.Instance() or nil
    local instanceId = run and run.instanceId or here and here.instanceId
    local guide = GW.DungeonGuide
    local entry = instanceId and guide and type(guide.Entry) == "function" and guide.Entry(instanceId) or nil
    local atlas = entry and ("atlas: " .. tostring(entry.name)) or "not in our atlas (no reference loot)"
    if not run then
        if here then
            add(string.format("Dungeon: %s (instance %s, %s), %s; no run is open.", tostring(here.name), tostring(here.instanceId),
                tostring(here.difficultyName or "?"), atlas))
        else
            add("Dungeon: not in a dungeon or raid, and no run is open.")
        end
        return nil
    end
    local wing = run.wing and (run.wing.name .. " (" .. tostring(run.wing.evidence or "?") .. ")")
        or (run.wingAmbiguous and "not resolved yet" or "none")
    add(string.format("Dungeon: %s (instance %s, %s), %s; wing %s; run %s, %s, timer %s.", tostring(run.instanceName),
        tostring(run.instanceId), tostring(run.difficultyName or "?"), atlas, wing, tostring(run.runId),
        run.inside and "inside" or "outside", tostring(run.timer and run.timer.state or "?")))
    local kills = {}
    for _, split in ipairs(run.splits or {}) do
        if split.kind == "boss_kill" then table.insert(kills, tostring(split.name)) end
    end
    local last = sessions.lastEncounter
    local lastText = "none this session"
    if type(last) == "table" then
        lastText = string.format("%s %s %s (encounter %s)%s", tostring(last.name or "unnamed"), last.state, ago(last.at),
            tostring(last.encounterId or "?"), last.runId == run.runId and "" or ", an earlier run")
    end
    add(string.format("Encounters: %d%s boss(es) killed%s; fighting %s; last event: %s; encounter events %s.",
        run.bossesDefeated or 0, run.bossesTotal and (" of " .. run.bossesTotal) or "",
        #kills > 0 and (" (" .. table.concat(kills, ", ") .. ")") or "",
        run.engaged and tostring(run.engaged.name or "a boss") or "nothing", lastText,
        run.encounterEvents and "seen" or "not seen yet"))
    return run
end

local function lootLines(add, state)
    local corpses = state.corpses
    local rolls = GW.LootRolls and GW.LootRolls.stats or {}
    add(string.format("Loot recorded: %d corpse(s) (boss %d, rare %d, other %d, outside dungeons %d); %d unattributed (loot windows %d, chat %d); %d roll(s)%s; %d loot line(s) read.",
        corpses.boss + corpses.rare + corpses.other + corpses.outside, corpses.boss, corpses.rare, corpses.other, corpses.outside,
        state.windows + state.chat, state.windows, state.chat, state.rolls,
        (tonumber(rolls.unresolved) or 0) > 0 and (" (" .. rolls.unresolved .. " the client never described)") or "", state.lootLines))
end

local ROLE_LABEL = { boss = "boss", rare = "rare", other = "trash or unlisted" }

local function newLines(add, state)
    local parts, total, unlisted = {}, 0, {}
    for _, item in ipairs(state.itemOrder) do
        if not item.quality or item.quality >= MIN_NEW_QUALITY then
            local verdict = Diagnostics.Verdict(item)
            if verdict == "instance" then
                unlisted[item.instanceName or tostring(item.instanceId)] = (unlisted[item.instanceName or tostring(item.instanceId)] or 0) + 1
            elseif verdict then
                total = total + 1
                if #parts < LIST_LIMIT then
                    local where
                    if item.npcId then
                        -- Inside dungeons the client hides creature names: the atlas names the NPC ID.
                        local built = reference(item.instanceId)
                        local sourceName = item.sourceName or (built and built.names[item.npcId]) or ("npc " .. item.npcId)
                        where = string.format("from %s [%s]%s", tostring(sourceName),
                            ROLE_LABEL[item.role] or "creature", verdict == "source" and ", listed here for another source" or "")
                    else
                        where = "in " .. tostring(item.instanceName or item.instanceId) .. " [source unknown, instance only]"
                    end
                    table.insert(parts, string.format("%s (%d) %s", itemName(item), item.itemId, where))
                end
            end
        end
    end
    add(total > 0 and ("New to our data (" .. total .. "): " .. listed(parts, total) .. ".")
        or "New to our data: nothing this session; every uncommon or better item seen is in the reference loot.")
    if next(unlisted) then
        add("No reference loot to compare with: " .. counts(unlisted) .. " item(s).")
    end
    if state.itemsDropped > 0 then
        add("(" .. state.itemsDropped .. " more item sighting(s) not kept: the session list is full.)")
    end
end

local function enrichmentLines(add, state)
    local economic = GW.EconomicItemTelemetry
    local waiting, seen, ids = 0, {}, {}
    for _, item in ipairs(state.itemOrder) do
        if not seen[item.itemId] then
            seen[item.itemId] = true
            local complete = economic and type(economic.KnownComplete) == "function" and economic.KnownComplete(item.itemId)
            if not complete then
                waiting = waiting + 1
                if #ids < LIST_LIMIT then table.insert(ids, tostring(item.itemId)) end
            end
        end
    end
    local summary = economic and type(economic.PendingSummary) == "function" and economic.PendingSummary() or nil
    local game = GW.GameItemTelemetry
    local base = game and type(game.PendingCount) == "function" and game.PendingCount() or 0
    local total = 0
    for _ in pairs(seen) do total = total + 1 end
    add(string.format("Item details: %d of %d item(s) seen here still waiting%s; overall %d awaiting item data, %d held until combat ends, %d queued from loot, %d base definition(s) waiting.",
        waiting, total, #ids > 0 and (" (" .. table.concat(ids, ", ") .. (waiting > #ids and ", ..." or "") .. ")") or "",
        summary and summary.awaiting or 0, summary and summary.held or 0, summary and summary.lootQueue or 0, base))
end

local function queueLines(add, state)
    local health = GW.Store and type(GW.Store.QueueHealth) == "function" and GW.Store.QueueHealth() or nil
    if not health then
        add("Telemetry queue: unavailable.")
    else
        add(string.format("Telemetry queue: %d/%d waiting for the bridge%s; %s.", health.count, health.limit,
            health.count > 0 and (" (" .. counts(health.byType, 8) .. ")") or "",
            health.pruned > 0 and (health.pruned .. " pushed out unsent by the cap this login (" .. counts(health.prunedByType, 5) .. ")")
                or "nothing pushed out by the cap this login"))
        local acks = health.acks and string.format("this login the bridge confirmed %d of %d listed record(s)", health.acks.dropped, health.acks.listed)
            or "no acknowledgement file from the bridge this login"
        local last = health.lastAck and health.lastAck.at and ("last confirmation " .. ago(health.lastAck.at)) or "no confirmation recorded yet"
        local release = health.release == "forever-live" and "live release confirmed"
            or ("release not confirmed (" .. tostring(health.releaseReason or "unknown") .. "): telemetry stays local")
        add("Bridge: " .. acks .. "; " .. last .. "; " .. release .. ".")
    end
    if state.errorCount == 0 then
        add("Capture errors: none this session.")
    else
        local parts = {}
        for _, entry in ipairs(state.errors) do
            table.insert(parts, entry.where .. " " .. ago(entry.at) .. ": " .. entry.message)
        end
        add("Capture errors: " .. state.errorCount .. " this session; latest: " .. table.concat(parts, " | "))
    end
end

-- The report as chat lines. options.wishlist: lines describing the
-- wishlist (Core's /gw wishlist status), shown in their place.
function Diagnostics.Report(options)
    options = type(options) == "table" and options or {}
    local state = Diagnostics.state
    local lines = {}
    local function add(line) table.insert(lines, line) end
    add("Dungeon status (this session, nothing here is sent):")
    local steps = {
        function() dungeonLines(add) end,
        function() lootLines(add, state) end,
        function() newLines(add, state) end,
        function() enrichmentLines(add, state) end,
        function()
            for _, line in ipairs(type(options.wishlist) == "table" and options.wishlist or {}) do add(tostring(line)) end
        end,
        function() queueLines(add, state) end,
    }
    for _, step in ipairs(steps) do
        local ok, message = pcall(step)
        if not ok then add("(part of the report failed: " .. tostring(message) .. ")") end
    end
    return lines
end
