-- Equipment telemetry must not depend on the player hovering their gear.
-- At login (or on a fresh client cache) GetItemInfo returns nothing for some
-- equipped items and the rendered tooltip is empty or a "Retrieving item
-- information" placeholder. The capture must request the data, read the
-- slot again when it arrives, and republish, without polling tooltips.

local Env = dofile("test/support/wow_env.lua")

local function equal(actual, expected, label)
    if actual ~= expected then
        error((label or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

local function truthy(value, label)
    if not value then
        error((label or "value") .. ": expected truthy value", 2)
    end
end

local function atMost(actual, limit, label)
    if actual > limit then
        error((label or "value") .. ": expected at most " .. tostring(limit) .. ", got " .. tostring(actual), 2)
    end
end

local CHEST_SLOT, CHEST_ITEM = 5, 10005
local HEAD_SLOT, HEAD_ITEM = 1, 10001

local function equipmentItem(env, slotId)
    local record = env:stream("equipment:")
    truthy(record, "equipment stream published")
    for _, item in ipairs(record.envelope.payload.equipment) do
        if item.slotId == slotId then
            return item, record
        end
    end
    return nil, record
end

local function hasPlaceholder(tooltip)
    for _, line in ipairs(type(tooltip) == "table" and tooltip.lines or {}) do
        if type(line.left) == "string" and line.left:find("Retrieving", 1, true) then
            return true
        end
    end
    return false
end

local function coldStart(placeholder)
    local env = Env.new()
    env.retrievingPlaceholder = placeholder
    env.uncached[CHEST_ITEM] = true
    local addon = env:load()
    env:login()
    env:advance(1)
    return env, addon
end

-- 1. Data arrives through GET_ITEM_INFO_RECEIVED: the slot is read again and
--    equipment republished with name and full tooltip, without any hover.
for _, placeholder in ipairs({ false, true }) do
    local label = placeholder and "placeholder client: " or "empty-tooltip client: "
    local env, addon = coldStart(placeholder)
    local chest, before = equipmentItem(env, CHEST_SLOT)
    truthy(chest, label .. "uncached item still listed by slot")
    equal(chest.equipLocation, nil, label .. "no item metadata while uncached")
    truthy(not addon.ItemTelemetry.IsFullTooltip(chest.tooltip), label .. "no full tooltip while uncached")
    truthy(not hasPlaceholder(chest.tooltip), label .. "placeholder text never captured")
    truthy(addon.ItemTelemetry.EquipmentAwaitsItem(CHEST_ITEM), label .. "item marked as awaiting data")
    truthy(env:callCount("RequestLoadItemDataByID") >= 1, label .. "item data requested from the client")

    -- Unrelated item data does not trigger an equipment read.
    env:resetCalls()
    env:dispatch("GET_ITEM_INFO_RECEIVED", 2589, true)
    env:advance(1)
    equal(env:callCount("tooltip:SetInventoryItem"), 0, label .. "unrelated item info ignored")

    env.uncached[CHEST_ITEM] = nil
    env:resetCalls()
    env:dispatch("GET_ITEM_INFO_RECEIVED", CHEST_ITEM, true)
    env:advance(2)
    local resolved, after = equipmentItem(env, CHEST_SLOT)
    equal(resolved.name, "Gear Piece 5", label .. "name once data arrives")
    equal(resolved.equipLocation, "INVTYPE_CHEST", label .. "metadata filled once data arrives")
    truthy(addon.ItemTelemetry.IsFullTooltip(resolved.tooltip), label .. "full tooltip once data arrives")
    truthy(after.revision ~= before.revision, label .. "equipment republished")
    truthy(not addon.ItemTelemetry.EquipmentAwaitsItem(CHEST_ITEM), label .. "no longer awaiting")
    -- Only the slot that was missing is rendered again; complete slots reuse
    -- their cached tooltip.
    atMost(env:callCount("tooltip:SetInventoryItem"), 1, label .. "only the pending slot re-rendered")

    local head = equipmentItem(env, HEAD_SLOT)
    equal(head.name, "Gear Piece 1", label .. "cached items unaffected")
end

-- 2. A client that never fires the event: bounded timed retries resolve it.
do
    local env = coldStart(true)
    env.uncached[CHEST_ITEM] = nil
    env:advance(6)
    local chest = equipmentItem(env, CHEST_SLOT)
    equal(chest.equipLocation, "INVTYPE_CHEST", "timed retry resolves item without the event")
end

-- 3. An item that never loads is retried a bounded number of times, then
--    left alone (no endless tooltip polling).
do
    local env = coldStart(true)
    env:resetCalls()
    env:advance(120)
    atMost(env:callCount("tooltip:SetInventoryItem"), 3, "bounded slot re-renders for a never-loading item")
    local before = env:callCount("tooltip:SetInventoryItem")
    env:advance(300)
    equal(env:callCount("tooltip:SetInventoryItem"), before, "retries stop")
    -- Data arriving later still resolves it.
    env.uncached[CHEST_ITEM] = nil
    env:dispatch("GET_ITEM_INFO_RECEIVED", CHEST_ITEM, true)
    env:advance(2)
    equal(equipmentItem(env, CHEST_SLOT).equipLocation, "INVTYPE_CHEST", "late data still resolves after retries end")
end

-- 4. A failed load result does not trigger a read.
do
    local env = coldStart(false)
    env:resetCalls()
    env:dispatch("ITEM_DATA_LOAD_RESULT", CHEST_ITEM, false)
    env:advance(1)
    equal(env:callCount("tooltip:SetInventoryItem"), 0, "failed load ignored")
end

-- 5. In combat the re-read waits for combat to end.
do
    local env = coldStart(true)
    env.inCombat = true
    env.uncached[CHEST_ITEM] = nil
    env:resetCalls()
    env:dispatch("GET_ITEM_INFO_RECEIVED", CHEST_ITEM, true)
    env:advance(2)
    equal(env:callCount("tooltip:SetInventoryItem"), 0, "no equipment read in combat")
    env.inCombat = false
    env:dispatch("PLAYER_REGEN_ENABLED")
    env:advance(2)
    equal(equipmentItem(env, CHEST_SLOT).equipLocation, "INVTYPE_CHEST", "resolved after combat")
end

-- 6. The shared item catalog never publishes a placeholder as a complete
--    definition.
do
    local env = coldStart(true)
    for key, record in pairs(Env.telemetry()) do
        if key:find("item_definition", 1, true) or key:find("game_item_definition", 1, true) then
            local item = record.envelope and record.envelope.payload and record.envelope.payload.item
            truthy(not (item and hasPlaceholder(item.tooltip)), "no placeholder in " .. key)
        end
    end
end

print("cold item cache spec passed")
