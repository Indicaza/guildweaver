local _, GW = ...
local Globals = _G or {}
GW.GameItemTelemetry = GW.GameItemTelemetry or {}
local complete = {}
local pending = {}

-- Complete this session, or stored by an earlier one (waiting to sync or
-- acknowledged by the bridge): either way the base definition is not
-- rendered again.
function GW.GameItemTelemetry.IsComplete(itemId)
    itemId = tonumber(itemId) or 0
    if complete[itemId] then
        return true
    end
    local store = GW.Store
    if type(store) == "table" and type(store.HasTelemetry) == "function"
        and store.HasTelemetry("game_item_definition:item:" .. tostring(itemId)) then
        complete[itemId] = true
        return true
    end
    return false
end

function GW.GameItemTelemetry.Publish(itemId)
    itemId = tonumber(itemId)
    if not itemId or itemId <= 0 or complete[itemId] then return nil end
    local telemetry = GW.ItemTelemetry
    if not telemetry or type(telemetry.BaseDefinition) ~= "function" then return nil end
    local ok, item = pcall(telemetry.BaseDefinition, itemId)
    if not ok or type(item) ~= "table" or not item.name or not telemetry.IsFullTooltip(item.tooltip) then
        pending[itemId] = true
        local api = Globals.C_Item
        if type(api) == "table" and type(api.RequestLoadItemDataByID) == "function" then
            pcall(api.RequestLoadItemDataByID, itemId)
        end
        return nil
    end
    -- The client build is fixed for the session.
    if not GW.GameItemTelemetry.gameBuild then
        local snapshot = GW.Character and GW.Character.GetCurrentSnapshot and GW.Character.GetCurrentSnapshot() or {}
        GW.GameItemTelemetry.gameBuild = snapshot.gameBuild
    end
    local envelope = GW.TelemetryEnvelope.Build("game_item_definition", {
        schemaVersion = 1,
        basis = "base_item_id",
        reference = "item:" .. tostring(itemId),
        item = item,
    }, { gameBuild = GW.GameItemTelemetry.gameBuild })
    if not envelope then return nil end
    local changed = GW.Store.SetTelemetrySnapshot("game_item_definition:item:" .. tostring(itemId), envelope)
    complete[itemId] = true
    pending[itemId] = nil
    return changed
end

-- How many base definitions wait for the client's item data (read-only,
-- for /gw dungeon status).
function GW.GameItemTelemetry.PendingCount()
    local count = 0
    for _ in pairs(pending) do count = count + 1 end
    return count
end

if type(Globals.CreateFrame) == "function" then
    local frame = Globals.CreateFrame("Frame")
    pcall(frame.RegisterEvent, frame, "GET_ITEM_INFO_RECEIVED")
    pcall(frame.RegisterEvent, frame, "ITEM_DATA_LOAD_RESULT")
    frame:SetScript("OnEvent", function(_, _, itemId, success)
        itemId = tonumber(itemId)
        if success ~= false and itemId and pending[itemId] then
            local queue = GW.WorkQueue
            if type(queue) == "table" and type(queue.Enqueue) == "function" then
                queue.Enqueue({ key = "game_item:" .. tostring(itemId), optional = true, category = "item_catalog",
                    step = function()
                        pcall(GW.GameItemTelemetry.Publish, itemId)
                        return true
                    end })
            else
                pcall(GW.GameItemTelemetry.Publish, itemId)
            end
        end
    end)
end
