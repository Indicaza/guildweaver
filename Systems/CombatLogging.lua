local _, GW = ...

-- Turns on WoW's own combat log for Combat Lab. Addons cannot read combat
-- events on Forever (COMBAT_LOG_EVENT_UNFILTERED is blocked), but the client
-- still writes Logs/WoWCombatLog-*.txt while logging is on, and the
-- Guildweaver Bridge reads those files. Logging is off by default in the
-- client, so this switches it on, with the advanced fields, on login and
-- after every loading screen, unless the player turned the option off.
--
-- Nothing here reads the log. LoggingCombat and the CVar setters may be
-- protected or missing on Forever: every call is guarded. When logging
-- cannot be switched on, one line per session asks the player to type
-- /combatlog. Logging is only ever switched off when the player turns the
-- option off and Guildweaver itself switched it on this session.
--
-- State is kept in GuildweaverDB.meta.capture.combatLogging (local, never
-- sent as telemetry) so the Bridge's doctor and the website can explain it:
--   enabled    the player's choice (default true)
--   state      "logging" | "blocked" (the call failed or had no effect)
--              | "unavailable" (no LoggingCombat) | "off" (option off)
--   logging    whether the client reported logging on (nil: unknown)
--   advanced   whether advancedCombatLogging is "1" (nil: unknown)
--   startedBy  "guildweaver" when this add-on switched logging on
--   checkedAt  server time of the last check
GW.CombatLogging = GW.CombatLogging or {}

local Logging = GW.CombatLogging
local Globals = _G or {}

local ADVANCED_CVAR = "advancedCombatLogging"
Logging.NOTICE = "Combat Lab: type /combatlog once to record combat logs. Guildweaver could not turn it on."

-- Fallbacks for a capture session id that is not known yet.
local startedLocally = false
local notifiedLocally = false
-- A refused call is not retried on every loading screen: a protected call
-- can show the player a "blocked action" warning each time.
local refused = false

local function isSecret(value)
    return type(Globals.issecretvalue) == "function" and Globals.issecretvalue(value) == true
end

local function saved()
    local db = GW.Store and GW.Store.GetDatabase and GW.Store.GetDatabase()
    if type(db) ~= "table" or type(db.meta) ~= "table" then return nil end
    if type(db.meta.capture) ~= "table" then db.meta.capture = {} end
    local value = db.meta.capture.combatLogging
    if type(value) ~= "table" then
        value = {}
        db.meta.capture.combatLogging = value
    end
    if type(value.enabled) ~= "boolean" then value.enabled = true end
    return value
end

-- The capture session survives /reload (Store), so "this session" does too.
local function sessionId()
    local store = GW.Store
    if not store or type(store.GetCaptureSession) ~= "function" then return nil end
    local ok, id = pcall(store.GetCaptureSession)
    return ok and id or nil
end

local function serverNow()
    if type(Globals.GetServerTime) ~= "function" then return nil end
    local ok, now = pcall(Globals.GetServerTime)
    return ok and tonumber(now) or nil
end

-- Whether the client is logging: true, false, or nil when it cannot say.
local function readLogging()
    if type(Globals.LoggingCombat) ~= "function" then return nil end
    local ok, value = pcall(Globals.LoggingCombat)
    if not ok or isSecret(value) then return nil end
    if value == true or value == 1 then return true end
    if value == false or value == nil or value == 0 then return false end
    return nil
end

local function readCVar(name)
    local cvar = type(Globals.C_CVar) == "table" and Globals.C_CVar or nil
    local get = cvar and type(cvar.GetCVar) == "function" and cvar.GetCVar or Globals.GetCVar
    if type(get) ~= "function" then return nil end
    local ok, value = pcall(get, name)
    if not ok or isSecret(value) or value == nil then return nil end
    return tostring(value)
end

local function setCVar(name, value)
    local cvar = type(Globals.C_CVar) == "table" and Globals.C_CVar or nil
    local set = cvar and type(cvar.SetCVar) == "function" and cvar.SetCVar or Globals.SetCVar
    if type(set) ~= "function" then return false end
    return (pcall(set, name, value))
end

local function readAdvanced()
    local current = readCVar(ADVANCED_CVAR)
    if current == nil then return nil end
    return current == "1"
end

-- Advanced logging adds health, power and position to the log. A saved
-- client setting: set once, kept across sessions.
local function ensureAdvanced()
    local current = readAdvanced()
    if current == true or not setCVar(ADVANCED_CVAR, "1") then return current end
    return readAdvanced()
end

local function startedHere(value)
    if value.startedBy ~= "guildweaver" then return false end
    local id = sessionId()
    if id ~= nil and value.startedSession ~= nil then return value.startedSession == id end
    return startedLocally
end

local function notifyOnce(value)
    local id = sessionId()
    if notifiedLocally or (id ~= nil and value.notifiedSession == id) then return end
    notifiedLocally = true
    value.notifiedSession = id
    if type(GW.Print) == "function" then pcall(GW.Print, Logging.NOTICE) end
end

-- Checks the client and switches logging on when the option allows.
-- Returns the state recorded.
function Logging.Apply()
    local value = saved()
    if not value then return nil end
    value.checkedAt = serverNow()
    local logging = readLogging()

    if not value.enabled then
        -- Only undo what Guildweaver did: a log the player started stays on.
        if logging == true and startedHere(value) and type(Globals.LoggingCombat) == "function" then
            if pcall(Globals.LoggingCombat, false) then logging = readLogging() end
        end
        if logging ~= true or not startedHere(value) then
            value.startedBy, value.startedSession, startedLocally = nil, nil, false
        end
        value.state, value.logging, value.advanced = "off", logging, readAdvanced()
        return value.state
    end

    value.advanced = ensureAdvanced()
    if logging == true then
        value.state, value.logging = "logging", true
        return value.state
    end
    if type(Globals.LoggingCombat) ~= "function" then
        value.state, value.logging = "unavailable", nil
        notifyOnce(value)
        return value.state
    end
    if refused then
        value.state, value.logging = "blocked", logging
        return value.state
    end
    local ok, result = pcall(Globals.LoggingCombat, true)
    logging = readLogging()
    if logging == nil and ok and result == true then logging = true end
    if ok and logging == true then
        value.state, value.logging = "logging", true
        value.startedBy, value.startedSession, startedLocally = "guildweaver", sessionId(), true
        return value.state
    end
    refused = true
    value.state, value.logging = "blocked", logging
    notifyOnce(value)
    return value.state
end

function Logging.IsEnabled()
    local value = saved()
    return value == nil or value.enabled ~= false
end

-- The Settings toggle. Applies at once.
function Logging.SetEnabled(enabled)
    local value = saved()
    if not value then return end
    value.enabled = enabled == true
    if value.enabled then refused = false end
    Logging.Apply()
end

function Logging.Status()
    return saved()
end

function Logging:Initialize()
    if self.eventFrame or type(Globals.CreateFrame) ~= "function" then return end
    local frame = Globals.CreateFrame("Frame")
    for _, event in ipairs({ "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD" }) do
        pcall(frame.RegisterEvent, frame, event)
    end
    frame:SetScript("OnEvent", function()
        local ok, message = pcall(Logging.Apply)
        if not ok and GW.DungeonDiagnostics and type(GW.DungeonDiagnostics.NoteError) == "function" then
            pcall(GW.DungeonDiagnostics.NoteError, "combat_logging", message)
        end
    end)
    self.eventFrame = frame
end
Logging:Initialize()
