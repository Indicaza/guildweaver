-- Every Classic-era equipment slot reaches equipment telemetry, including the
-- ranged slot (bows, guns, crossbows, wands, thrown weapons, relics) and the
-- ammo slot, which earlier versions never enumerated.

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

local function equipmentBySlot(env)
    local record = env:stream("equipment:")
    truthy(record, "equipment stream published")
    local bySlot = {}
    for _, item in ipairs(record.envelope.payload.equipment) do
        bySlot[item.slot] = item
    end
    return bySlot, record
end

local function add(env, itemId, name, class, equipLocation)
    env.items[itemId] = { itemId = itemId, name = name, quality = 3, class = class,
        equipLocation = equipLocation, icon = 135000 + itemId % 1000 }
    return Env.itemLink(itemId, name, 3)
end

local cases = {
    { slotId = 18, key = "ranged", itemId = 5243, name = "Firebelcher", class = "Weapon", equip = "INVTYPE_RANGEDRIGHT" },
    { slotId = 18, key = "ranged", itemId = 3078, name = "Naga Heartpiercer", class = "Weapon", equip = "INVTYPE_RANGED" },
    { slotId = 18, key = "ranged", itemId = 3108, name = "Heavy Throwing Dagger", class = "Weapon", equip = "INVTYPE_THROWN" },
    { slotId = 18, key = "ranged", itemId = 23198, name = "Idol of Brutality", class = "Armor", equip = "INVTYPE_RELIC" },
}

for _, case in ipairs(cases) do
    local env = Env.new()
    env.equipment[18] = add(env, case.itemId, case.name, case.class, case.equip)
    env.equipment[0] = add(env, 2515, "Sharp Arrow", "Projectile", "INVTYPE_AMMO")
    env:load()
    env:login()
    env:advance(3)

    local bySlot = equipmentBySlot(env)
    local ranged = bySlot[case.key]
    truthy(ranged, case.equip .. " captured in the ranged slot")
    equal(ranged.slotId, case.slotId, case.equip .. " slot id")
    equal(ranged.itemId, case.itemId, case.equip .. " item id")
    equal(ranged.name, case.name, case.equip .. " name")
    equal(ranged.equipLocation, case.equip, case.equip .. " equip location")
    truthy(ranged.tooltip and #ranged.tooltip.lines > 0, case.equip .. " tooltip rendered from the slot")

    local ammo = bySlot.ammo
    truthy(ammo, "ammo slot captured")
    equal(ammo.slotId, 0, "ammo slot id")
    equal(ammo.itemId, 2515, "ammo item id")
    equal(ammo.equipLocation, "INVTYPE_AMMO", "ammo equip location")

    -- The rest of the paper doll is unchanged.
    for _, key in ipairs({ "head", "neck", "shoulder", "back", "chest", "wrist", "hands", "waist", "legs", "feet",
        "finger_1", "finger_2", "trinket_1", "trinket_2", "main_hand", "off_hand" }) do
        truthy(bySlot[key], key .. " still captured")
    end
end

-- Empty ranged and ammo slots are simply absent.
do
    local env = Env.new()
    env.equipment[18] = nil
    env:load()
    env:login()
    env:advance(3)
    local bySlot = equipmentBySlot(env)
    equal(bySlot.ranged, nil, "empty ranged slot omitted")
    equal(bySlot.ammo, nil, "empty ammo slot omitted")
    truthy(bySlot.main_hand, "main hand captured")
end

-- A client that rejects a slot name (no ranged or ammo slot) skips it instead
-- of failing the whole capture.
do
    local env = Env.new()
    env:load()
    local original = GetInventorySlotInfo
    GetInventorySlotInfo = function(name)
        if name == "RangedSlot" or name == "AmmoSlot" then
            error("Invalid inventory slot in GetInventorySlotInfo")
        end
        return original(name)
    end
    env:login()
    env:advance(3)
    local bySlot = equipmentBySlot(env)
    equal(bySlot.ranged, nil, "rejected ranged slot skipped")
    truthy(bySlot.head and bySlot.main_hand, "other slots captured")
end

-- Swapping only the ranged weapon republishes equipment.
do
    local env = Env.new()
    env.equipment[18] = add(env, 5243, "Firebelcher", "Weapon", "INVTYPE_RANGEDRIGHT")
    env:load()
    env:login()
    env:advance(3)
    local _, before = equipmentBySlot(env)
    env.equipment[18] = add(env, 10766, "Plaguerot Sprig", "Weapon", "INVTYPE_RANGEDRIGHT")
    env:dispatch("PLAYER_EQUIPMENT_CHANGED", 18, false)
    env:advance(3)
    local bySlot, after = equipmentBySlot(env)
    equal(bySlot.ranged.itemId, 10766, "new wand captured")
    truthy(after.revision ~= before.revision, "equipment republished after a ranged swap")
end

print("equipment slots spec passed")
