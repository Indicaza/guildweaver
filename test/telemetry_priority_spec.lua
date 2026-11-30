-- A full outbound queue gives up bulk records first, so busy combat cannot
-- push out gathers the bridge has not uploaded yet.
GetRealmName = function() return "Live Realm" end
GetBuildInfo = function() return "1.60.1", "70338", "Nov 2026", 16001 end
GuildweaverDB = {}
local now = 1791322510
GetServerTime = function() return now end

local addon = { version = "test" }
assert(loadfile("Data/Store.lua"))("Guildweaver", addon)
addon.Store.Initialize()
local Store = addon.Store
local outbound = GuildweaverDB.sync.outbound.telemetry
local limit = Store.GetTelemetryStatus().limit

local function event(eventType, id, capturedAt)
    Store.SetTelemetryEvent(eventType .. ":rook:" .. id, { eventType = eventType, capturedAt = capturedAt, payload = { id = id } })
end

local function count(eventType)
    local total = 0
    for _, record in pairs(outbound) do
        if record.envelope.eventType == eventType then total = total + 1 end
    end
    return total
end

-- The oldest records in the queue are the ones worth keeping.
Store.SetTelemetrySnapshot("stats:rook", { eventType = "stats", capturedAt = now, payload = { level = 10 } })
for id = 1, 200 do event("gathering_loot", id, now + id) end
event("dungeon_run", 1, now)
for id = 1, limit do event("mob_loot", id, now + 1000 + id) end
for id = 1, limit do event("gathering_attempt", id, now + 10000 + id) end
assert(count("gathering_loot") == 200, "combat and fishing casts keep every gather, kept " .. count("gathering_loot"))
assert(count("dungeon_run") == 1, "other events are kept too")
assert(count("stats") == 1, "character state is kept")
assert(Store.GetTelemetryStatus().count <= limit, "the queue stays bounded")

-- Without bulk records to give up, the oldest events still go first, and
-- character state last.
for id = 201, limit * 2 do event("gathering_loot", id, now + 20000 + id) end
assert(Store.GetTelemetryStatus().count <= limit, "the queue stays bounded by gathers alone")
assert(count("mob_loot") == 0 and count("gathering_attempt") == 0, "bulk records go first")
assert(outbound["gathering_loot:rook:1"] == nil, "then the oldest events")
assert(outbound["gathering_loot:rook:" .. limit * 2], "the newest gather is kept")
assert(count("stats") == 1, "character state goes last")
print("telemetry priority tests passed")
