local _, GW = ...

local Globals = _G or {}
local MAX_TOOLTIP_LINES = 40
local MAX_TOOLTIP_TEXT = 600
local tooltipScanner = nil
local tooltipScannerInitialized = false

local function perfCount(name)
    local perf = GW.Perf
    if perf and perf.Count then
        perf.Count(name)
    end
end

-- Cuts text to a byte limit without leaving half of a UTF-8 character or of
-- a WoW escape sequence (|cAARRGGBB, |Tpath|t, |Aatlas|a, |Hlink|h[text]|h)
-- at the end: shown later, half a sequence is raw text.
local CLOSERS = { T = "|t", A = "|a" }

local function truncateText(text, limit)
    if #text <= limit then
        return text
    end
    local cut = limit
    while cut > 0 and (text:byte(cut + 1) or 0) >= 128 and (text:byte(cut + 1) or 0) < 192 do
        cut = cut - 1
    end

    local position = 1
    while true do
        local start = text:find("|", position, true)
        if not start or start > cut then
            return text:sub(1, cut)
        end
        local kind = text:sub(start + 1, start + 1)
        local finish = start + 1
        if kind == "c" or kind == "C" then
            finish = start + 9
        elseif CLOSERS[kind] then
            local _, closed = text:find(CLOSERS[kind], start + 2, true)
            finish = closed or #text
        elseif kind == "H" then
            local _, opened = text:find("|h", start + 2, true)
            local _, closed = text:find("|h", (opened or #text) + 1, true)
            finish = closed or #text
        end
        if finish > cut then
            return text:sub(1, start - 1)
        end
        position = finish + 1
    end
end

local function cleanText(value)
    if type(value) ~= "string" then
        return nil
    end

    local text = value:gsub("Player%-%d+%-%x+", "Player-REDACTED")
    text = truncateText(text, MAX_TOOLTIP_TEXT)
    return text ~= "" and text or nil
end

local function colorValue(value)
    if type(value) ~= "table" then
        return nil
    end

    local r = tonumber(value.r)
    local g = tonumber(value.g)
    local b = tonumber(value.b)
    local a = tonumber(value.a)
    if not r and not g and not b and not a then
        return nil
    end

    return {
        r = r,
        g = g,
        b = b,
        a = a,
    }
end

local LINE_TYPE_BLANK = 1
local LINE_TYPE_SELL_PRICE = 11
local LINE_TYPE_SEPARATOR = 23

local function normalizeTooltipLine(line)
    if type(line) ~= "table" then
        return nil
    end

    local lineType = tonumber(line.type)
    if lineType == LINE_TYPE_SELL_PRICE then
        return { sellPrice = true }
    end

    local left = cleanText(line.leftText or line.text or line.left)
    local right = cleanText(line.rightText or line.right)
    if not left and not right then
        if lineType == LINE_TYPE_BLANK or lineType == LINE_TYPE_SEPARATOR then
            return { blank = true }
        end
        return nil
    end

    local offset = tonumber(line.leftOffset)
    return {
        left = left,
        right = right,
        leftColor = colorValue(line.leftColor or line.color),
        rightColor = colorValue(line.rightColor),
        offset = offset and offset > 0 and offset or nil,
    }
end

-- Other addons add rows to every item tooltip, this file's hidden scanner
-- included (BagBrother/Bagnon lists which of the player's characters hold the
-- item). They describe the player, not the item. These checks recognise such
-- rows by their markup, in any language; nativeLineCount below is the first
-- line of defence. The website applies the same rules to older captures.
local function plainColors(text)
    return ((text or ""):gsub("|[cC]%x%x%x%x%x%x%x%x", ""):gsub("|[rR]", ""))
end

local function isAddonRow(left, right)
    left = plainColors(left):lower():gsub("\\", "/")
    right = plainColors(right):lower():gsub("\\", "/")
    if left:find("|tinterface/+addons/") or right:find("|tinterface/+addons/") then
        return true
    end
    if left:find("^|a:raceicon") or left:find("^|a:questlog%-questtypeicon%-account") then
        return true
    end
    -- "3|T<bag icon>|t" and "5=3|T<bag icon>|t +2|T...": counts by place. A
    -- number before a coin is money, which the game does draw.
    return right:find("^%d+=") ~= nil
        or (right:find("^%d+|t") ~= nil and not right:find("^%d+|tinterface/+moneyframe/"))
end

-- "|nTotal: 195" above those rows, whatever the word is.
local function isAddonTotal(line)
    return line ~= nil and not line.right and plainColors(line.left):find("^|n[^|]*:%s*%d+$") ~= nil
end

local function withoutAddonRows(lines)
    local result = {}
    local removed = false
    for _, line in ipairs(lines) do
        if isAddonRow(line.left, line.right) then
            if isAddonTotal(result[#result]) then
                table.remove(result)
            end
            removed = true
        else
            table.insert(result, line)
        end
    end
    while removed and result[#result] and result[#result].blank do
        table.remove(result)
    end
    return result
end

-- What the client draws while it still waits for the server to send an
-- item's data. A tooltip showing it describes nothing yet, and must not be
-- kept, cached or published as the item's text.
local RETRIEVING_FALLBACK = "retrieving item information"

local function isRetrievingLine(text)
    if type(text) ~= "string" then
        return false
    end
    local placeholder = Globals.RETRIEVING_ITEM_INFO
    if type(placeholder) == "string" and placeholder ~= "" and text == placeholder then
        return true
    end
    return text:lower():find(RETRIEVING_FALLBACK, 1, true) ~= nil
end

local function awaitsItemData(lines)
    for _, line in ipairs(lines) do
        if isRetrievingLine(line.left) or isRetrievingLine(line.right) then
            return true
        end
    end
    return false
end

-- Structured tooltip APIs are useful as a compatibility fallback, but Forever
-- can return a syntactically valid subset of the tooltip. Never call this
-- authoritative: the rendered GameTooltip scanner below is the source of truth.
local function collectModernTooltip(method, ...)
    local tooltipInfo = Globals.C_TooltipInfo
    if type(tooltipInfo) ~= "table" or type(tooltipInfo[method]) ~= "function" then
        return nil
    end

    perfCount("tooltip_info_calls")
    local ok, data = pcall(tooltipInfo[method], ...)
    if not ok or type(data) ~= "table" or type(data.lines) ~= "table" then
        return nil
    end

    local lines = {}
    for _, line in ipairs(data.lines) do
        if #lines >= MAX_TOOLTIP_LINES then
            break
        end
        local normalized = normalizeTooltipLine(line)
        if normalized then
            table.insert(lines, normalized)
        end
    end
    if awaitsItemData(lines) then
        return nil
    end
    lines = withoutAddonRows(lines)

    return #lines > 0 and {
        source = "C_TooltipInfo",
        rendered = false,
        complete = false,
        lines = lines,
    } or nil
end

-- How many lines the game itself drew in the current scan. The client fills
-- a tooltip with ProcessLines and only then runs other addons' post calls, so
-- the count taken right after ProcessLines ends where their rows begin. It
-- stays nil on a client without ProcessLines, where withoutAddonRows is all
-- there is.
local nativeLineCount = nil

local function watchNativeLines(frame)
    local hook = Globals.hooksecurefunc
    if type(hook) ~= "function" or type(frame.ProcessLines) ~= "function" then
        return
    end
    pcall(hook, frame, "ProcessLines", function(self)
        if nativeLineCount == nil then
            local ok, count = pcall(self.NumLines, self)
            count = ok and tonumber(count) or 0
            nativeLineCount = count > 0 and count or nil
        end
    end)
end

local function scannerFrame()
    if tooltipScannerInitialized then
        return tooltipScanner
    end
    tooltipScannerInitialized = true

    local createFrame = Globals.CreateFrame or CreateFrame
    local parent = Globals.UIParent or UIParent
    if type(createFrame) ~= "function" or not parent then
        return nil
    end

    local ok, frame = pcall(createFrame, "GameTooltip", "GuildweaverItemScanTooltip", parent, "GameTooltipTemplate")
    if not ok or not frame then
        return nil
    end

    tooltipScanner = frame
    watchNativeLines(frame)
    return tooltipScanner
end

local function fontStringText(value)
    if not value or type(value.GetText) ~= "function" then
        return nil
    end
    local ok, text = pcall(value.GetText, value)
    return ok and cleanText(text) or nil
end

local function fontStringColor(value)
    if not value or type(value.GetTextColor) ~= "function" then
        return nil
    end
    local ok, r, g, b, a = pcall(value.GetTextColor, value)
    if not ok then
        return nil
    end
    return colorValue({ r = r, g = g, b = b, a = a })
end

-- Scan the exact GameTooltip the client renders. This preserves Forever-only
-- armor/stat/effect/binding/set text instead of trying to reconstruct it from
-- item metadata. Empty rendered rows are retained because Blizzard uses them
-- to separate tooltip sections.
local function collectLegacyTooltip(method, ...)
    local frame = scannerFrame()
    if not frame or type(frame[method]) ~= "function" or type(frame.NumLines) ~= "function" then
        return nil
    end

    perfCount("tooltip_item_scans")
    local parent = Globals.UIParent or UIParent
    if type(frame.SetOwner) == "function" then
        pcall(frame.SetOwner, frame, parent, "ANCHOR_NONE")
    end
    if type(frame.ClearLines) == "function" then
        pcall(frame.ClearLines, frame)
    end

    nativeLineCount = nil
    local ok = pcall(frame[method], frame, ...)
    if not ok then
        return nil
    end

    local linesOk, lineCount = pcall(frame.NumLines, frame)
    if not linesOk then
        return nil
    end

    local lines = {}
    local textLines = 0
    local count = math.min(tonumber(lineCount) or 0, nativeLineCount or math.huge, MAX_TOOLTIP_LINES)
    for index = 1, count do
        local leftField = Globals["GuildweaverItemScanTooltipTextLeft" .. index]
        local rightField = Globals["GuildweaverItemScanTooltipTextRight" .. index]
        local left = fontStringText(leftField)
        local right = fontStringText(rightField)
        if left or right then
            textLines = textLines + 1
            table.insert(lines, {
                left = left,
                right = right,
                leftColor = fontStringColor(leftField),
                rightColor = fontStringColor(rightField),
            })
        else
            table.insert(lines, { blank = true })
        end
    end

    if type(frame.Hide) == "function" then
        pcall(frame.Hide, frame)
    end

    if textLines == 0 then
        return nil
    end
    if awaitsItemData(lines) then
        perfCount("tooltip_item_pending")
        return nil
    end
    lines = withoutAddonRows(lines)
    if #lines == 0 then
        return nil
    end

    return {
        source = "GameTooltip",
        method = method,
        rendered = true,
        complete = true,
        lines = lines,
    }
end

local function collectTooltip(itemLink)
    if type(itemLink) ~= "string" or itemLink == "" then
        return nil
    end
    return collectLegacyTooltip("SetHyperlink", itemLink)
        or collectModernTooltip("GetHyperlink", itemLink)
end

local function collectEquipmentTooltip(slotId, itemLink)
    if tonumber(slotId) then
        local tooltip = collectLegacyTooltip("SetInventoryItem", "player", tonumber(slotId))
        if tooltip then
            return tooltip
        end
    end
    return collectTooltip(itemLink)
end

local function collectBagTooltip(bagId, slot, itemLink)
    local tooltip = collectLegacyTooltip("SetBagItem", bagId, slot)
    if tooltip then
        return tooltip
    end
    tooltip = collectModernTooltip("GetBagItem", bagId, slot)
    if tooltip and tooltip.complete then
        return tooltip
    end
    if type(itemLink) == "string" and itemLink ~= "" then
        return collectLegacyTooltip("SetHyperlink", itemLink) or tooltip or collectModernTooltip("GetHyperlink", itemLink)
    end
    return tooltip
end

-- Loot windows are the richest and most reliable place to describe freshly
-- gathered materials. Capture the actual slot before auto-loot closes it;
-- hyperlink scanning afterwards may be incomplete forever on Forever.
local function collectLootTooltip(slot, itemLink)
    if tonumber(slot) then
        local tooltip = collectLegacyTooltip("SetLootItem", tonumber(slot))
        if tooltip then
            return tooltip
        end
    end
    return collectTooltip(itemLink)
end

local function collectStats(itemLink)
    local getItemStats = Globals.GetItemStats
    if type(getItemStats) ~= "function" then
        return nil
    end

    local ok, stats = pcall(getItemStats, itemLink)
    if not ok or type(stats) ~= "table" then
        return nil
    end

    local result = {}
    local count = 0
    for key, value in pairs(stats) do
        if type(key) == "string" and type(value) == "number" then
            result[key:sub(1, 96)] = value
            count = count + 1
            if count >= 64 then
                break
            end
        end
    end

    return next(result) and result or nil
end

local function collectDurability(slotId)
    local getDurability = Globals.GetInventoryItemDurability
    if not slotId or type(getDurability) ~= "function" then
        return nil
    end

    local ok, current, maximum = pcall(getDurability, slotId)
    if not ok or not tonumber(maximum) or tonumber(maximum) <= 0 then
        return nil
    end

    return {
        current = tonumber(current) or 0,
        max = tonumber(maximum),
    }
end

local function collectSpell(itemLink)
    local getItemSpell = Globals.GetItemSpell
    if type(getItemSpell) ~= "function" then
        return nil
    end

    local ok, name, spellId = pcall(getItemSpell, itemLink)
    if not ok or (not name and not spellId) then
        return nil
    end

    return {
        name = cleanText(name),
        id = tonumber(spellId),
    }
end

local function enrichMetadata(item, itemLink)
    if type(GetItemInfo) ~= "function" then
        return
    end

    local ok, name, link, quality, itemLevel, requiredLevel, itemClass, itemSubclass, stackCount, equipLocation, icon, sellPrice, classId, subclassId, bindType, expansionId, setId, isCraftingReagent = pcall(GetItemInfo, itemLink)
    if not ok then
        return
    end

    item.name = item.name or cleanText(name)
    item.itemLink = item.itemLink or cleanText(link)
    item.qualityId = item.qualityId or quality
    item.itemLevel = item.itemLevel or itemLevel
    item.requiredLevel = item.requiredLevel or requiredLevel
    item.iconFileDataId = item.iconFileDataId or icon
    item.stackCount = item.stackCount or stackCount
    item.sellPrice = item.sellPrice or sellPrice
    item.equipLocation = item.equipLocation or equipLocation
    item.bindType = item.bindType or bindType
    item.expansionId = item.expansionId or expansionId
    item.setId = item.setId or setId
    if item.isCraftingReagent == nil then
        item.isCraftingReagent = isCraftingReagent
    end
    if not item.itemClass and (classId or itemClass) then
        item.itemClass = { id = classId, name = itemClass }
    end
    if not item.itemSubclass and (subclassId or itemSubclass) then
        item.itemSubclass = { id = subclassId, name = itemSubclass }
    end
end

-- Equipped item tooltips are cached per slot while the slot's rendered
-- inputs are unchanged: the link (item, enchant, gems, suffix), durability and
-- a weapon's temporary enchant. Everything that can change other text (set
-- bonuses from other slots, level requirements) is handled by the character
-- capture invalidating the cache on gear changes, level-ups and full
-- reconciliations (GW.ItemTelemetry.InvalidateEquipmentCache).
local equipmentTooltips = {}

local WEAPON_SLOT_OFFSETS = { [16] = 0, [17] = 4 }

local function weaponEnchantState(slotId)
    local offset = WEAPON_SLOT_OFFSETS[tonumber(slotId) or 0]
    local getWeaponEnchantInfo = Globals.GetWeaponEnchantInfo
    if not offset or type(getWeaponEnchantInfo) ~= "function" then
        return ""
    end
    -- hasEnchant, expiration, charges, enchantId per hand; expiration and
    -- charges tick constantly and are left out of the signature.
    local values = { pcall(getWeaponEnchantInfo) }
    if not values[1] then
        return ""
    end
    return tostring(values[2 + offset]) .. ":" .. tostring(values[5 + offset])
end

local function equipmentSignature(item, itemLink)
    local durability = item.durability
    return table.concat({
        itemLink,
        tostring(durability and durability.current or ""),
        tostring(durability and durability.max or ""),
        weaponEnchantState(item.slotId),
    }, "\031")
end

local function isFullTooltip(tooltip)
    return type(tooltip) == "table"
        and tooltip.complete == true
        and tooltip.rendered == true
        and tooltip.source == "GameTooltip"
        and type(tooltip.lines) == "table"
        and #tooltip.lines > 0
end

-- Equipped items whose description the client could not complete yet (its
-- item cache was cold: no name, or no rendered tooltip), by item id. The
-- character capture reads equipment again when their data arrives
-- (GET_ITEM_INFO_RECEIVED / ITEM_DATA_LOAD_RESULT), so the player never has
-- to hover an item for it to be described. Rebuilt on every enrichment pass.
local pendingEquipment = {}
local requestedItemData = {}

local function requestItemData(itemId)
    if not itemId or requestedItemData[itemId] then
        return
    end
    requestedItemData[itemId] = true
    local itemApi = Globals.C_Item
    if type(itemApi) == "table" and type(itemApi.RequestLoadItemDataByID) == "function" then
        pcall(itemApi.RequestLoadItemDataByID, itemId)
    end
end

local function notePendingEquipment(item)
    local itemId = tonumber(item.itemId) or tonumber(type(item.itemLink) == "string" and item.itemLink:match("item:(%d+)") or nil)
    if not itemId then
        return
    end
    if item.name and isFullTooltip(item.tooltip) then
        pendingEquipment[itemId] = nil
        requestedItemData[itemId] = nil
        return
    end
    pendingEquipment[itemId] = true
    requestItemData(itemId)
end

local function enrichEquipmentItem(item)
    if type(item) ~= "table" then
        return
    end

    local itemLink = item.itemLink
    if type(itemLink) ~= "string" or itemLink == "" then
        return
    end

    enrichMetadata(item, itemLink)
    item.stats = collectStats(itemLink) or item.stats
    item.durability = collectDurability(item.slotId) or item.durability
    item.spell = collectSpell(itemLink) or item.spell

    local slotKey = tostring(item.slotId or itemLink)
    local signature = equipmentSignature(item, itemLink)
    local cached = equipmentTooltips[slotKey]
    if cached and cached.signature == signature then
        item.tooltip = cached.tooltip or item.tooltip
        return
    end

    local tooltip = collectEquipmentTooltip(item.slotId, itemLink)
    item.tooltip = tooltip or item.tooltip
    -- Only a complete render is reused: a partial one (cold item cache) is
    -- rendered again on the next read instead of being kept until the slot
    -- changes.
    if isFullTooltip(tooltip) and item.name then
        equipmentTooltips[slotKey] = { signature = signature, tooltip = tooltip }
    else
        equipmentTooltips[slotKey] = nil
    end
end

-- Set bonus lines ("Tier Set (2/5)") depend on the other equipped items.
local function hasSetLine(tooltip)
    for _, line in ipairs(type(tooltip) == "table" and type(tooltip.lines) == "table" and tooltip.lines or {}) do
        local text = type(line) == "table" and (line.left or line.leftText) or nil
        if type(text) == "string" and text:find("%(%d+/%d+%)") then
            return true
        end
    end
    return false
end

-- setPiecesOnly keeps slots whose item did not change (their signature
-- still matches) and only drops tooltips that list a set, which another
-- slot's change can alter. A full invalidation drops every tooltip.
local function invalidateEquipmentCache(setPiecesOnly)
    if not setPiecesOnly then
        equipmentTooltips = {}
        return
    end
    for slotKey, cached in pairs(equipmentTooltips) do
        if hasSetLine(cached.tooltip) then
            equipmentTooltips[slotKey] = nil
        end
    end
end

local function copyItem(item)
    local result = {}
    for key, value in pairs(item) do
        result[key] = value
    end
    return result
end

-- Descriptions requested with options.cache (recipe books, whose crafted
-- items and reagents are static for the session) are kept once complete.
-- Bounded; callers receive a copy they may modify.
local MAX_DESCRIPTIONS = 1024
local descriptions = {}
local descriptionCount = 0

local describeItem

local function describeCached(itemIdOrLink, options)
    local key = tostring(itemIdOrLink)
        .. (options.tooltip == false and "|t0" or "|t1")
        .. (options.details == true and "|d1" or "|d0")
    local cached = descriptions[key]
    if cached then
        perfCount("item_description_hits")
        return copyItem(cached)
    end
    local item = describeItem(itemIdOrLink, { tooltip = options.tooltip, details = options.details })
    if type(item) == "table" and item.name and (options.tooltip == false or item.tooltip ~= nil) then
        if descriptionCount >= MAX_DESCRIPTIONS then
            descriptions = {}
            descriptionCount = 0
        end
        descriptions[key] = copyItem(item)
        descriptionCount = descriptionCount + 1
    end
    return item
end

-- Shared item description for recipes, reagents, loot, inventory, etc. A
-- generic hyperlink scan still comes from the rendered GameTooltip first.
describeItem = function(itemIdOrLink, options)
    if type(options) == "table" and options.cache == true then
        return describeCached(itemIdOrLink, options)
    end
    local itemLink = itemIdOrLink
    local itemId = tonumber(itemIdOrLink)
    if itemId then
        itemLink = "item:" .. itemId
    elseif type(itemIdOrLink) == "string" and itemIdOrLink ~= "" then
        itemId = tonumber(itemIdOrLink:match("item:(%d+)"))
    else
        return nil
    end

    local item = { itemId = itemId }
    if type(itemIdOrLink) == "string" and itemIdOrLink:find("|H", 1, true) then
        item.itemLink = cleanText(itemIdOrLink)
    end
    enrichMetadata(item, itemLink)
    if not item.iconFileDataId and itemId and type(Globals.GetItemInfoInstant) == "function" then
        local ok, _, _, _, _, icon = pcall(Globals.GetItemInfoInstant, itemId)
        if ok and tonumber(icon) then
            item.iconFileDataId = tonumber(icon)
        end
    end
    if not (type(options) == "table" and options.tooltip == false) then
        item.tooltip = collectTooltip(item.itemLink or itemLink)
    end
    if type(options) == "table" and options.details == true then
        item.stats = collectStats(item.itemLink or itemLink)
        item.spell = collectSpell(item.itemLink or itemLink)
    end
    return item
end

local originalSetCharacterSnapshot = GW.Store.SetCharacterSnapshot

function GW.Store.SetCharacterSnapshot(characterKey, snapshot)
    if type(snapshot) == "table" and type(snapshot.equipment) == "table" then
        pendingEquipment = {}
        for _, item in ipairs(snapshot.equipment) do
            enrichEquipmentItem(item)
            if type(item) == "table" then
                notePendingEquipment(item)
            end
        end
    end

    return originalSetCharacterSnapshot(characterKey, snapshot)
end

GW.ItemTelemetry = GW.ItemTelemetry or {}
GW.ItemTelemetry.EnrichEquipmentItem = enrichEquipmentItem
GW.ItemTelemetry.InvalidateEquipmentCache = invalidateEquipmentCache
GW.ItemTelemetry.Describe = describeItem
GW.ItemTelemetry.TruncateText = truncateText
GW.ItemTelemetry.ClearDescriptionCache = function()
    descriptions = {}
    descriptionCount = 0
end
GW.ItemTelemetry.IsFullTooltip = isFullTooltip
GW.ItemTelemetry.IsRetrievingText = isRetrievingLine

-- Whether an equipped item is still waiting for the client's item data.
function GW.ItemTelemetry.EquipmentAwaitsItem(itemId)
    itemId = tonumber(itemId)
    return itemId ~= nil and pendingEquipment[itemId] == true
end

function GW.ItemTelemetry.HasPendingEquipment()
    return next(pendingEquipment) ~= nil
end

function GW.ItemTelemetry.BagItemTooltip(bagId, slot, itemLink)
    if bagId == nil or not slot then
        return nil
    end
    return collectBagTooltip(bagId, slot, itemLink)
end

function GW.ItemTelemetry.LootItemTooltip(slot, itemLink)
    if not slot then
        return nil
    end
    return collectLootTooltip(slot, itemLink)
end

function GW.ItemTelemetry.BaseDefinition(itemId)
    itemId = tonumber(itemId)
    if not itemId or itemId <= 0 then return nil end
    local link = "item:" .. tostring(itemId)
    local item = { itemId = itemId }
    enrichMetadata(item, link)
    item.itemLink = nil
    item.tooltip = collectTooltip(link)
    item.stats = collectStats(link)
    item.spell = collectSpell(link)
    return item
end
