-- Combat logging for Combat Lab: WoW's own log file is switched on (with
-- advanced fields) when the client allows it, the player's choice is kept,
-- and a client that refuses gets one chat line per session, never more.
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

local now = 5000
local printed
local handlers
local client

-- A fresh UI session: globals as the client has them, then the add-on's
-- Store, Print and CombatLogging, in TOC order.
local function boot(options)
    options = options or {}
    client = { logging = options.logging == true, cvars = { advancedCombatLogging = options.advanced or "0" },
        setCalls = 0, cvarSets = 0 }
    printed, handlers = {}, {}
    if options.db then GuildweaverDB = options.db else GuildweaverDB = nil end
    _G.GetServerTime = function() return now end
    _G.DEFAULT_CHAT_FRAME = { AddMessage = function(_, message) table.insert(printed, message) end }
    _G.CreateFrame = function()
        local frame = { events = {} }
        function frame:RegisterEvent(event) self.events[event] = true end
        function frame:SetScript(_, fn) self.onEvent = fn end
        table.insert(handlers, frame)
        return frame
    end
    local mode = options.loggingCombat or "works"
    if mode == "absent" then
        _G.LoggingCombat = nil
    else
        _G.LoggingCombat = function(on)
            if on == nil then return client.logging end
            client.setCalls = client.setCalls + 1
            if mode == "error" then error("ADDON_ACTION_FORBIDDEN: LoggingCombat") end
            if mode == "ignored" then return client.logging end
            client.logging = on == true
            return client.logging
        end
    end
    local function getCVar(name) return client.cvars[name] end
    local function setCVar(name, value)
        if options.cvarError then error("protected CVar") end
        client.cvarSets = client.cvarSets + 1
        client.cvars[name] = tostring(value)
        return true
    end
    if options.legacyCVar then
        _G.C_CVar, _G.GetCVar, _G.SetCVar = nil, getCVar, setCVar
    else
        _G.C_CVar, _G.GetCVar, _G.SetCVar = { GetCVar = getCVar, SetCVar = setCVar }, nil, nil
    end
    local GW = { version = "test" }
    assert(loadfile("Utils/Debug.lua"))("Guildweaver", GW)
    assert(loadfile("Data/Store.lua"))("Guildweaver", GW)
    GW.Store.Initialize()
    if options.session then GW.Store.BeginCaptureSession() end
    assert(loadfile("Systems/CombatLogging.lua"))("Guildweaver", GW)
    return GW
end

local function fire(event, ...)
    for _, frame in ipairs(handlers) do
        if frame.events[event] and frame.onEvent then frame.onEvent(frame, event, ...) end
    end
end

local function login()
    fire("PLAYER_LOGIN")
    fire("PLAYER_ENTERING_WORLD", true, false)
end

local function status() return GuildweaverDB.meta.capture.combatLogging end

-- On by default: logging and advanced logging are switched on, silently.
do
    boot()
    login()
    equal(client.logging, true, "logging switched on")
    equal(client.cvars.advancedCombatLogging, "1", "advanced logging set through C_CVar")
    equal(client.setCalls, 1, "LoggingCombat(true) called once, not on every event")
    equal(status().enabled, true, "the option defaults to on")
    equal(status().state, "logging", "state recorded")
    equal(status().logging, true, "logging recorded")
    equal(status().advanced, true, "advanced recorded")
    equal(status().startedBy, "guildweaver", "Guildweaver started it")
    equal(status().checkedAt, now, "last check recorded")
    equal(#printed, 0, "nothing printed when it works")
    now = now + 60
    fire("PLAYER_ENTERING_WORLD", false, false)
    equal(client.setCalls, 1, "a loading screen does not toggle it again")
    equal(client.cvarSets, 1, "the CVar is not set again")
    equal(status().checkedAt, now, "checked again")
    -- Telemetry: none. This is local metadata only.
    equal(next(GuildweaverDB.sync.outbound.telemetry), nil, "no telemetry written")
end

-- Turning the option off switches off only a log Guildweaver started, and
-- turning it back on starts it again.
do
    local GW = boot()
    login()
    GW.CombatLogging.SetEnabled(false)
    equal(client.logging, false, "Guildweaver's own log switched off")
    equal(status().enabled, false, "choice saved")
    equal(status().state, "off", "state off")
    equal(status().startedBy, nil, "no longer started by Guildweaver")
    equal(GW.CombatLogging.IsEnabled(), false, "reads back off")
    fire("PLAYER_ENTERING_WORLD", false, false)
    equal(client.logging, false, "stays off after a loading screen")
    GW.CombatLogging.SetEnabled(true)
    equal(client.logging, true, "on again")
    equal(status().state, "logging", "logging again")
    equal(#printed, 0, "nothing printed")
end

-- A log the player started (/combatlog) is never switched off.
do
    local GW = boot({ logging = true, advanced = "1" })
    login()
    equal(client.setCalls, 0, "already logging: no call")
    equal(client.cvarSets, 0, "advanced already on: CVar untouched")
    equal(status().state, "logging", "logging")
    equal(status().startedBy, nil, "not started by Guildweaver")
    GW.CombatLogging.SetEnabled(false)
    equal(client.logging, true, "the player's log stays on")
    equal(status().state, "off", "option off")
    equal(status().logging, true, "but logging is reported as on")
end

-- The option off from a previous session: nothing is touched or printed.
do
    boot({ db = { gameRelease = "forever-live", meta = { liveReleaseConfirmed = true, releaseValidationVersion = 1,
        capture = { combatLogging = { enabled = false } } } } })
    login()
    equal(client.setCalls, 0, "LoggingCombat not called")
    equal(client.cvarSets, 0, "CVar not set")
    equal(client.logging, false, "logging left off")
    equal(status().state, "off", "state off")
    equal(status().advanced, false, "advanced read, not changed")
    equal(#printed, 0, "nothing printed")
end

-- No LoggingCombat on this client: one short line per session.
do
    boot({ loggingCombat = "absent", legacyCVar = true })
    login()
    equal(status().state, "unavailable", "unavailable")
    equal(status().logging, nil, "logging unknown")
    equal(client.cvars.advancedCombatLogging, "1", "advanced still set through the global SetCVar")
    equal(#printed, 1, "one line")
    truthy(printed[1]:find("/combatlog", 1, true), "it says what to type: " .. printed[1])
    for _ = 1, 5 do fire("PLAYER_ENTERING_WORLD", false, false) end
    equal(#printed, 1, "never repeated in the session")
end

-- LoggingCombat protected (raises) and the CVar refused: no error escapes,
-- one line, state blocked.
do
    boot({ loggingCombat = "error", cvarError = true })
    login()
    equal(client.setCalls, 1, "tried once on login")
    equal(status().state, "blocked", "blocked")
    equal(status().logging, false, "logging still off")
    equal(status().advanced, false, "advanced still off")
    equal(#printed, 1, "one line")
    fire("PLAYER_ENTERING_WORLD", false, false)
    equal(#printed, 1, "not repeated")
    equal(client.setCalls, 1, "a refused call is not retried on every loading screen")
    -- The player types /combatlog: seen at the next check.
    client.logging = true
    fire("PLAYER_ENTERING_WORLD", false, false)
    equal(status().state, "logging", "the player's /combatlog is recognised")
    equal(status().startedBy, nil, "and not claimed")
end

-- LoggingCombat accepted but nothing changed: blocked, not claimed as on.
do
    boot({ loggingCombat = "ignored" })
    login()
    equal(status().state, "blocked", "blocked when the call has no effect")
    equal(status().startedBy, nil, "not claimed")
    equal(#printed, 1, "one line")
end

-- The line is once per capture session, which survives /reload.
do
    boot({ loggingCombat = "absent", session = true })
    login()
    equal(#printed, 1, "first line")
    GuildweaverDB.meta.capture.reloadPending = true
    boot({ loggingCombat = "absent", db = GuildweaverDB, session = true })
    login()
    equal(#printed, 0, "not printed again after /reload")
end

-- The whole add-on in the fake client: logging on at login, nothing printed
-- about it, and the Settings toggle drives the option.
do
    local Env = dofile("test/support/wow_env.lua")
    local env = Env.new()
    local addon = env:load()
    env:login()
    equal(env.combatLogging, true, "the client logs combat after login")
    equal(env.cvars.advancedCombatLogging, "1", "with advanced fields")
    for _, line in ipairs(env.printed) do
        equal(line:find("combatlog", 1, true), nil, "no combat log line: " .. line)
    end
    addon.MainFrame:Open("settings")
    local toggle = addon.MainFrame.views.settings.combatLogToggle
    truthy(toggle, "Settings has the combat log toggle")
    toggle:GetScript("OnClick")(toggle)
    equal(GuildweaverDB.meta.capture.combatLogging.enabled, false, "the toggle turns the option off")
    equal(env.combatLogging, false, "and Guildweaver's log off")
    toggle:GetScript("OnClick")(toggle)
    equal(env.combatLogging, true, "and on again")
end

print("combat logging: ok")
