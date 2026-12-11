local _, GW = ...

-- Dungeon and raid runs. A run starts on entering a party or raid instance
-- and is kept in SavedVariables, so a /reload, a disconnect or a run back
-- from the graveyard continues it instead of starting another.
--
-- Everything here is event driven and O(1) per event. Nothing reads the
-- combat log (addons cannot on Forever; CombatLogging only switches WoW's
-- own log file on, for the Bridge), nothing scans or parses tooltips,
-- and the run is only written to the telemetry queue when it ends or when
-- the game is about to save (PLAYER_LOGOUT, which also fires on /reload).
-- The website cannot see a run before WoW writes SavedVariables anyway.
--
-- The run has a timer apart from its elapsed time: it is ready at entry,
-- starts on the first pull (PLAYER_REGEN_DISABLED or ENCOUNTER_START) or
-- on Start, stops on Stop or when the last boss falls, and Start resumes
-- it. Boss kills and splits are stamped with the timer, so pace and
-- personal bests compare timed runs; durationSeconds stays the online
-- time since entry for the website.
GW.DungeonSessions = GW.DungeonSessions or {}

local Globals = _G or {}
-- Payload schema 2 (add-on 0.6) adds checkpoints, completion.basis, a
-- "complete" timeline marker and bosses.duplicatesIgnored. The website
-- still reads schema 1 runs from older add-ons.
local SCHEMA_VERSION = 2
-- Leaving and coming back to the same instance within this window (a run
-- back after a death, a disconnect, a /reload) continues the run.
local REENTRY_SECONDS = 600
local MAX_TIMELINE = 60
local MAX_HISTORY = 10
local MAX_ACTIVE = 8
-- Boss kills and manual splits, kept apart from the timeline so deaths or
-- re-entries can never push them out.
local MAX_CHECKPOINTS = 40
-- A second kill report with no encounter id this soon after one is the
-- same kill (ENCOUNTER_END and BOSS_KILL both fire).
local DUPLICATE_KILL_SECONDS = 10
-- Runs shorter than this with nothing recorded are not kept (zoning in and
-- straight back out, a ghost passing the portal).
local MIN_KEEP_SECONDS = 60
local SWEEP_SECONDS = 30

local Sessions = GW.DungeonSessions
Sessions.SCHEMA_VERSION = SCHEMA_VERSION
Sessions.REENTRY_SECONDS = REENTRY_SECONDS
Sessions.MAX_TIMELINE = MAX_TIMELINE
Sessions.MAX_HISTORY = MAX_HISTORY
Sessions.MAX_CHECKPOINTS = MAX_CHECKPOINTS

local function isSecret(value)
    if type(Globals.issecretvalue) ~= "function" then
        return false
    end
    local ok, secret = pcall(Globals.issecretvalue, value)
    return ok and secret == true
end

local function scalar(value)
    if value == nil or isSecret(value) then
        return nil
    end
    local kind = type(value)
    if kind == "string" or kind == "number" or kind == "boolean" then
        return value
    end
    return nil
end

local function call(fn, ...)
    if type(fn) ~= "function" then
        return false
    end
    return pcall(fn, ...)
end

local function safe(fn, ...)
    local ok, value = call(fn, ...)
    if not ok then
        return nil
    end
    return scalar(value)
end

local function number(value)
    value = scalar(value)
    value = tonumber(value)
    if value == nil or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return value
end

local function text(value, max)
    value = scalar(value)
    if type(value) ~= "string" or value == "" then
        return nil
    end
    return string.sub(value, 1, max or 120)
end

local function serverNow()
    return number(safe(Globals.GetServerTime)) or 0
end

local function clock()
    return number(safe(Globals.GetTime)) or serverNow()
end

local function store()
    local db = GW.Store and GW.Store.GetDatabase and GW.Store.GetDatabase()
    if type(db) ~= "table" then
        return nil
    end
    db.dungeon = type(db.dungeon) == "table" and db.dungeon or {}
    local dungeon = db.dungeon
    dungeon.active = type(dungeon.active) == "table" and dungeon.active or {}
    dungeon.history = type(dungeon.history) == "table" and dungeon.history or {}
    -- Personal bests per character and instance+difficulty (see notePb).
    dungeon.pbs = type(dungeon.pbs) == "table" and dungeon.pbs or {}
    return dungeon
end

local function snapshot()
    local character = GW.Character
    local ok, value = call(character and character.GetCurrentSnapshot)
    if ok and type(value) == "table" and value.characterId then
        return value
    end
    return nil
end

-- Reads -----------------------------------------------------------------------

-- The current party or raid instance, or nil. Every field is optional: a
-- secret or missing value is left out, never guessed.
local function readInstance()
    local ok, inInstance, kind = call(Globals.IsInInstance)
    if ok and scalar(inInstance) == false then
        return nil
    end
    local okInfo, name, infoKind, difficultyId, difficultyName, maxPlayers, _, _, instanceId = call(Globals.GetInstanceInfo)
    if not okInfo then
        return nil
    end
    kind = text(kind, 20) or text(infoKind, 20)
    if kind ~= "party" and kind ~= "raid" then
        return nil
    end
    return {
        name = text(name),
        type = kind,
        instanceId = number(instanceId),
        difficultyId = number(difficultyId),
        difficultyName = text(difficultyName, 60),
        maxPlayers = number(maxPlayers),
    }
end

local function sameInstance(left, right)
    if not left or not right then
        return false
    end
    if left.instanceId and right.instanceId then
        return left.instanceId == right.instanceId and left.difficultyId == right.difficultyId
    end
    return left.name ~= nil and left.name == right.name and left.type == right.type
end

local function readXp()
    local level = number(safe(Globals.UnitLevel, "player"))
    local current = number(safe(Globals.UnitXP, "player"))
    local maximum = number(safe(Globals.UnitXPMax, "player"))
    local cap = number(safe(Globals.GetMaxPlayerLevel))
    local disabled = safe(Globals.IsXPUserDisabled) == true
    local atCap = disabled or (level ~= nil and cap ~= nil and level >= cap) or (maximum ~= nil and maximum <= 0)
    return {
        level = level,
        current = current,
        maximum = maximum,
        atCap = atCap,
        available = level ~= nil and current ~= nil and maximum ~= nil,
    }
end

local function readMoney()
    return number(safe(Globals.GetMoney))
end

local function readGroupSize()
    local size = number(safe(Globals.GetNumGroupMembers))
    if size == nil then
        return nil
    end
    return math.max(1, math.floor(size))
end

local function unitIs(fn, unit)
    local value = safe(fn, unit)
    return value == true or value == 1
end

-- The player's target when it is an NPC, for naming a split after it.
local function targetName()
    if not unitIs(Globals.UnitExists, "target") or unitIs(Globals.UnitIsPlayer, "target") then
        return nil
    end
    return text(safe(Globals.UnitName, "target"), 60)
end

-- Bosses the lockout says this instance has and how many are down. Only
-- saved instances report it; elsewhere this is nil.
local function readLockProgress()
    local ok, _, _, total, complete = call(Globals.GetInstanceLockTimeRemaining)
    if not ok then
        return nil
    end
    total, complete = number(total), number(complete)
    if not total or total <= 0 or not complete then
        return nil
    end
    return total, complete
end

-- The lockout's own encounter list, where the client has
-- GetInstanceLockTimeRemainingEncounter: each boss's name and whether it is
-- down. Evidence only (diagnostics, boss names in the HUD); it never adds a
-- kill. Nil without the API or without a lockout.
local function readLockEncounters(total)
    if type(Globals.GetInstanceLockTimeRemainingEncounter) ~= "function" or not total then
        return nil
    end
    local list = {}
    for index = 1, math.min(total, 20) do
        local ok, name, _, killed = call(Globals.GetInstanceLockTimeRemainingEncounter, index)
        name = ok and text(name, 60) or nil
        if not name then
            break
        end
        list[index] = { name = name, killed = scalar(killed) == true }
    end
    return #list > 0 and list or nil
end

-- Run state -------------------------------------------------------------------

local function activeRun(characterId)
    local dungeon = store()
    return dungeon and characterId and dungeon.active[characterId] or nil
end

local function currentRun()
    local character = snapshot()
    return character and activeRun(character.characterId) or nil
end

local function offset(run)
    return math.max(0, math.floor((run.durationSeconds or 0) + 0.5))
end

local function addEvent(run, kind, fields)
    run.timeline = run.timeline or {}
    if #run.timeline >= MAX_TIMELINE then
        run.timelineTruncated = true
        return nil
    end
    local entry = { at = offset(run), kind = kind }
    for key, value in pairs(fields or {}) do
        entry[key] = value
    end
    table.insert(run.timeline, entry)
    return entry
end

-- The run timer. A run saved by a version without one has been running
-- since entry, so nothing is lost on update.
local function timerOf(run)
    if type(run.timer) ~= "table" then
        local elapsed = tonumber(run.durationSeconds) or 0
        if elapsed > 0 then
            run.timer = { state = "running", seconds = elapsed, starts = 1, startedBy = "entry", startedAtOffset = 0 }
        else
            run.timer = { state = "ready", seconds = 0, starts = 0 }
        end
    end
    return run.timer
end

local function timerOffset(run)
    return math.max(0, math.floor((timerOf(run).seconds or 0) + 0.5))
end

local function slug(value)
    value = string.lower(tostring(value or ""))
    value = value:gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
    return string.sub(value, 1, 60)
end

-- Checkpoints of a run, created on first use so a run started by an older
-- add-on version (no checkpoints saved) gets them from its timeline.
local function checkpoints(run)
    if type(run.checkpoints) == "table" then
        return run.checkpoints
    end
    run.checkpoints = {}
    local seen = {}
    for _, entry in ipairs(run.timeline or {}) do
        local id = nil
        if entry.kind == "boss_kill" then
            id = entry.encounterId and ("boss:" .. entry.encounterId) or ("boss:name:" .. slug(entry.name))
            if seen[id] then id = nil end
        elseif entry.kind == "manual_split" then
            local base = "split:" .. (slug(entry.name) ~= "" and slug(entry.name) or "split")
            id = seen[base] and (base .. ":" .. (seen[base] + 1)) or base
            seen[base] = (seen[base] or 0) + 1
        end
        if id and #run.checkpoints < MAX_CHECKPOINTS then
            seen[id] = seen[id] or 1
            table.insert(run.checkpoints, { id = id, kind = entry.kind == "boss_kill" and "boss" or "split", at = entry.at,
                timerAt = entry.at, name = entry.name, encounterId = entry.encounterId,
                source = entry.kind == "boss_kill" and entry.source or "manual" })
        end
    end
    return run.checkpoints
end

local function addCheckpoint(run, entry)
    local list = checkpoints(run)
    if #list >= MAX_CHECKPOINTS then
        return nil
    end
    for _, existing in ipairs(list) do
        if existing.id == entry.id then
            return nil
        end
    end
    table.insert(list, entry)
    return entry
end

-- Adds the time since the last tick to the run. Offline time never counts:
-- the clock restarts on resume.
local function accountTime(run)
    if not run or run.suspended then
        return
    end
    local now = clock()
    local last = tonumber(run.lastTick) or now
    local timer = timerOf(run)
    if now >= last then
        run.durationSeconds = (run.durationSeconds or 0) + (now - last)
        if run.inside then
            run.insideSeconds = (run.insideSeconds or 0) + (now - last)
        end
        if timer.state == "running" then
            timer.seconds = (timer.seconds or 0) + (now - last)
        end
    end
    run.lastTick = now
    run.lastActiveAt = serverNow()
end

-- source: combat, encounter, manual. Only the first start is remembered as
-- what started the timer.
local function startTimer(run, source)
    local timer = timerOf(run)
    if timer.state == "running" then
        return false
    end
    accountTime(run)
    timer.state = "running"
    timer.starts = (timer.starts or 0) + 1
    timer.startedBy = timer.startedBy or source
    timer.startedAtOffset = timer.startedAtOffset or offset(run)
    timer.stoppedBy = nil
    addEvent(run, "timer_start", { source = source })
    return true
end

-- source: manual, complete. at: the timer's time to stop at, when the stop
-- is recognised after the moment it belongs to (never later than now).
local function stopTimer(run, source, at)
    local timer = timerOf(run)
    if timer.state ~= "running" then
        return false
    end
    accountTime(run)
    at = tonumber(at)
    if at and at >= 0 and at < (timer.seconds or 0) then
        timer.seconds = at
    end
    timer.state = "stopped"
    timer.stoppedBy = source
    addEvent(run, "timer_stop", { source = source, seconds = timerOffset(run) })
    return true
end

local function sampleXp(run, levelUpTo)
    local xp = run.xp
    if not xp then
        return
    end
    local reading = readXp()
    if not reading.available then
        xp.unavailableSamples = (xp.unavailableSamples or 0) + 1
        return
    end
    if xp.lastLevel == nil then
        xp.lastLevel, xp.lastCurrent, xp.lastMaximum = reading.level, reading.current, reading.maximum
        return
    end
    local level = math.max(reading.level, levelUpTo or 0)
    if level > xp.lastLevel then
        -- Level up: the rest of the old level, then what is into the new one.
        -- A jump of several levels in one update cannot be measured exactly.
        xp.gained = xp.gained + math.max(0, (xp.lastMaximum or 0) - (xp.lastCurrent or 0))
        if level - xp.lastLevel > 1 then
            xp.partial = true
        end
        xp.levelUps = xp.levelUps + (level - xp.lastLevel)
        local into = reading.level >= level and reading.current or 0
        xp.gained = xp.gained + into
        xp.lastLevel, xp.lastCurrent = level, into
        xp.lastMaximum = reading.level >= level and reading.maximum or nil
        run.levelAtExit = level
        addEvent(run, "level_up", { level = level })
        return
    end
    if reading.level < xp.lastLevel then
        -- UnitLevel has not caught up with PLAYER_LEVEL_UP yet.
        return
    end
    if reading.current > (xp.lastCurrent or 0) then
        xp.gained = xp.gained + (reading.current - (xp.lastCurrent or 0))
    end
    xp.lastCurrent, xp.lastMaximum = reading.current, reading.maximum
    if reading.atCap then
        xp.atCap = true
    end
end

local function sampleMoney(run)
    local money = readMoney()
    if money == nil or run.wallet.startCopper == nil then
        return
    end
    run.wallet.netCopper = money - run.wallet.startCopper
end

local function refreshBosses(run)
    local total, complete = readLockProgress()
    if total then
        run.bosses.total = total
        run.bosses.lockComplete = complete
        run.bosses.lockEncounters = readLockEncounters(total) or run.bosses.lockEncounters
    end
end

-- The boss kills of this run that the client reported (never manual
-- splits), one per boss: checkpoints are already de-duplicated.
local function bossKills(run)
    local list = {}
    for _, entry in ipairs(checkpoints(run)) do
        if entry.kind == "boss" and entry.source ~= "manual" then
            table.insert(list, entry)
        end
    end
    return list
end

-- The lockout's own encounter list says every encounter is down: by its own
-- killed flag, or a kill of the same name in this run (the lockout can lag
-- behind the kill). Nil when the client gave no list.
local function lockListDown(run)
    local list = run.bosses.lockEncounters
    if type(list) ~= "table" or #list == 0 then
        return nil
    end
    local killedNames = run.bosses.killedNames or {}
    for _, entry in ipairs(list) do
        if not entry.killed and not (entry.name and killedNames[string.lower(entry.name)]) then
            return false
        end
    end
    return true
end

-- Every encounter the lockout lists is down (a 100% clear), from the
-- client's lockout only: its complete count, or its encounter list. The
-- run's own kill count never proves it: a rare that is not on the lockout
-- would stand in for a boss that is.
local function bossesDone(run)
    local bosses = run.bosses
    if bosses.total and (bosses.lockComplete or 0) >= bosses.total then
        return true
    end
    return bosses.total ~= nil and lockListDown(run) == true
end

-- Wings -----------------------------------------------------------------------
--
-- Scarlet Monastery, Dire Maul, Stratholme and Blackrock Spire are several
-- dungeons on one game map: the instance ID cannot tell which wing a run is
-- in. The run keeps the dungeon until real evidence names one wing:
--   boss_kill  the client reported the kill of a boss (by encounter ID) that
--              the wing table (Holdfast's wing manifest) gives to one wing
--   floor      the client's map floor for the player is a floor the table
--              names for exactly one wing
-- Kills in two wings make the run ambiguous: it stays on the dungeon. A
-- floor never overrides boss kills. The journal's selected wing is never
-- evidence. The evidence is kept on the run (run.wingEvidence); run.wing is
-- what it proves, or nil.

local function atlasWings()
    local atlas = GW.DungeonAtlasData
    return atlas and atlas.wings, atlas and atlas.wingOrder
end

local function wingKeysFor(run)
    local wings, order = atlasWings()
    local id = run.instance and tonumber(run.instance.instanceId)
    return wings, id and order and order[id] or nil
end

-- The one wing whose bosses include this encounter ID, or nil.
local function wingOfEncounter(run, id)
    local wings, keys = wingKeysFor(run)
    if not keys or not id then return nil end
    for _, key in ipairs(keys) do
        for _, e in ipairs(wings[key].enc or {}) do
            if e == id then return key end
        end
    end
    return nil
end

local function resolveWing(run)
    local evidence = run.wingEvidence
    local wings = atlasWings()
    if type(evidence) ~= "table" or not wings then
        run.wing = nil
        return nil
    end
    local proven, count = nil, 0
    for key in pairs(evidence.kills or {}) do
        if wings[key] then proven, count = key, count + 1 end
    end
    local key, how
    if count == 1 then
        key, how = proven, "boss_kill"
    elseif count == 0 and evidence.floor and wings[evidence.floor] then
        key, how = evidence.floor, "floor"
    end
    run.wing = key and { key = key, name = wings[key].name, evidence = how,
        encounterId = how == "boss_kill" and evidence.firstKill and evidence.firstKill[key] or nil } or nil
    run.wingAmbiguous = count > 1 or nil
    return run.wing
end
Sessions.ResolveWing = resolveWing

-- A kill of a boss one wing owns is evidence for that wing.
local function noteWingKill(run, id)
    local key = wingOfEncounter(run, id)
    if not key then return end
    run.wingEvidence = type(run.wingEvidence) == "table" and run.wingEvidence or {}
    local evidence = run.wingEvidence
    evidence.kills = evidence.kills or {}
    evidence.firstKill = evidence.firstKill or {}
    evidence.kills[key] = true
    evidence.firstKill[key] = evidence.firstKill[key] or id
    resolveWing(run)
end

-- The map floor the client reports for the player, by name, when it is a
-- floor of exactly one wing. Read on zone changes only; never in combat.
local function noteWingFloor(run)
    local wings, keys = wingKeysFor(run)
    local map = Globals.C_Map
    if not keys or type(map) ~= "table" or type(map.GetBestMapForUnit) ~= "function" then return end
    if type(Globals.InCombatLockdown) == "function" and Globals.InCombatLockdown() then return end
    local ok, uiMapId = pcall(map.GetBestMapForUnit, "player")
    uiMapId = ok and number(uiMapId) or nil
    if not uiMapId then return end
    local name
    if type(map.GetMapGroupID) == "function" and type(map.GetMapGroupMembersInfo) == "function" then
        local okGroup, group = pcall(map.GetMapGroupID, uiMapId)
        local okMembers, members = false, nil
        if okGroup and number(group) then okMembers, members = pcall(map.GetMapGroupMembersInfo, group) end
        for _, member in ipairs(okMembers and type(members) == "table" and members or {}) do
            if type(member) == "table" and number(member.mapID) == uiMapId then name = text(member.name, 80) end
        end
    end
    if not name then return end
    local wanted, found, count = string.lower(name), nil, 0
    for _, key in ipairs(keys) do
        for _, floor in ipairs(wings[key].floors or {}) do
            if string.lower(floor) == wanted then found, count = key, count + 1 end
        end
    end
    if count ~= 1 then return end
    run.wingEvidence = type(run.wingEvidence) == "table" and run.wingEvidence or {}
    if run.wingEvidence.floor ~= found then
        run.wingEvidence.floor = found
        resolveWing(run)
    end
end

-- What this run's kills mean, by the role the boss registry
-- (Data/DungeonBosses.lua) gives each boss:
--   required, final, optional, unknown   kills of each role
--   mandatoryTotal, mandatoryDefeated    the bosses a clear needs and how
--                                        many are down; nil when the
--                                        mandatory roster is not known
--   mandatoryVerified                    every mandatory kill matched an
--                                        observed boss by encounter ID
--   coverage   "roster"  a complete registry roster
--              "reference" the resolved wing's Classic reference roster
--                        (never verified; may include rare spawns)
--              "lockout" the lockout's list, every name's role known
--              "unknown" neither: progress is a count, not a fraction
-- Optional kills are bonus kills: they never count toward the mandatory
-- bosses, and unknown kills are neither.
local function bossLedger(run)
    local registry = GW.DungeonBosses
    local instanceId = run.instance and run.instance.instanceId
    local ledger = { required = 0, final = 0, optional = 0, unknown = 0, kills = {}, coverage = "unknown" }
    local byId, byName = {}, {}
    for _, entry in ipairs(bossKills(run)) do
        local role, match, how = "unknown", nil, nil
        if registry and registry.Role then
            role, match, how = registry.Role(instanceId, entry.encounterId, entry.name)
        end
        ledger[role] = ledger[role] + 1
        local kill = { encounterId = entry.encounterId, name = entry.name, role = role, how = how,
            confidence = match and match.confidence or nil }
        table.insert(ledger.kills, kill)
        if entry.encounterId then byId[entry.encounterId] = kill end
        if entry.name then byName[string.lower(entry.name)] = kill end
    end
    local roster = registry and registry.MandatoryRoster and registry.MandatoryRoster(instanceId)
    if roster then
        local down, verified = 0, true
        for _, boss in ipairs(roster) do
            local kill = (boss.encounterId and byId[boss.encounterId]) or (boss.name and byName[string.lower(boss.name)])
            if kill then
                down = down + 1
                if not (boss.encounterId and kill.encounterId == boss.encounterId and boss.confidence == "observed") then
                    verified = false
                end
            end
        end
        ledger.coverage, ledger.mandatoryTotal, ledger.mandatoryDefeated, ledger.mandatoryVerified = "roster", #roster, down, verified
        return ledger
    end
    -- A resolved wing: its bosses from the wing table, a Classic reference
    -- roster (DungeonPlanner, InstanceJournal), never verified on Forever.
    -- It may list a rare spawn, so a run that misses one is not called
    -- partial (see classify) and a full count is only an unconfirmed clear.
    local wings = atlasWings()
    local wing = run.wing and wings and wings[run.wing.key]
    if wing and #(wing.enc or {}) > 0 then
        local down = 0
        for _, e in ipairs(wing.enc) do if byId[e] then down = down + 1 end end
        ledger.coverage, ledger.mandatoryTotal, ledger.mandatoryDefeated, ledger.mandatoryVerified = "reference", #wing.enc, down, false
        return ledger
    end
    -- The lockout's own list, when the registry knows the role of every
    -- encounter on it. Kills come from the lockout's flags (or a kill of
    -- the same name here); a role only from the registry.
    local list = run.bosses.lockEncounters
    if registry and registry.Role and type(list) == "table" and #list > 0 then
        local total, down, verified = 0, 0, true
        for _, boss in ipairs(list) do
            local role, match = registry.Role(instanceId, nil, boss.name)
            if role == "unknown" then
                return ledger
            end
            if match.confidence ~= "observed" then verified = false end
            if role ~= "optional" then
                total = total + 1
                if boss.killed or (boss.name and byName[string.lower(boss.name)]) then down = down + 1 end
            end
        end
        if total > 0 then
            ledger.coverage, ledger.mandatoryTotal, ledger.mandatoryDefeated, ledger.mandatoryVerified = "lockout", total, down, verified
        end
    end
    return ledger
end
Sessions.BossLedger = bossLedger

-- Every mandatory boss is down: a full clear. Only with a known mandatory
-- roster; an optional kill never stands in for a mandatory boss.
local function mandatoryDone(ledger)
    return ledger.mandatoryTotal ~= nil and ledger.mandatoryTotal > 0 and ledger.mandatoryDefeated >= ledger.mandatoryTotal
end

-- The dungeon is done: every lockout encounter down, every mandatory boss
-- down, or its final boss (from the boss registry) reported dead by the
-- client.
local function isComplete(run)
    return bossesDone(run) or mandatoryDone(bossLedger(run)) or run.bosses.finalBoss ~= nil
end
Sessions.IsComplete = isComplete

-- What proved a clear, strongest first: the lockout's own count
-- ("lockout"), the lockout's encounter list ("encounters"), every mandatory
-- boss ("required_bosses", or "required_bosses_unconfirmed" when a boss
-- matched by name or is not yet observed), the final boss by encounter ID
-- ("final_boss"), the final boss by name only ("final_boss_unconfirmed"),
-- the player's word ("manual"), or nothing.
local function completionBasis(run, status, endReason)
    if status ~= "completed" then
        return "none"
    end
    local bosses = run.bosses
    if bosses.total and (bosses.lockComplete or 0) >= bosses.total then
        return "lockout"
    end
    if bosses.total and lockListDown(run) then
        return "encounters"
    end
    local ledger = bossLedger(run)
    if mandatoryDone(ledger) then
        return ledger.mandatoryVerified and "required_bosses" or "required_bosses_unconfirmed"
    end
    if bosses.finalBoss and bosses.finalBoss.proof then
        return bosses.finalBoss.proof
    end
    if endReason == "manual_finish" then
        return "manual"
    end
    return "none"
end
Sessions.CompletionBasis = completionBasis

-- The completion block of the payload: the basis, and for a final-boss
-- clear which boss proved it and how sure the registry is of it.
-- Holdfast accepts required_bosses and required_bosses_unconfirmed from
-- Indicaza/holdfast#300 on. Until a server with it is live, a run with one
-- of them is sent with basis "none" (accepted by every server version) and
-- the addon's own basis in completion.claimed, which servers ignore; the
-- run's classification says the rest. Set true once #300 is deployed.
Sessions.WIRE_REQUIRED_BASES = false
local WIRE_LATER = { required_bosses = true, required_bosses_unconfirmed = true }

local function completionFor(run, status, endReason)
    local basis = completionBasis(run, status, endReason)
    if WIRE_LATER[basis] and not Sessions.WIRE_REQUIRED_BASES then
        return { basis = "none", claimed = basis }
    end
    local final = run.bosses.finalBoss
    if (basis == "final_boss" or basis == "final_boss_unconfirmed") and final then
        return { basis = basis, finalBoss = { encounterId = final.encounterId, name = final.name, confidence = final.confidence },
            registryVersion = GW.DungeonBosses and GW.DungeonBosses.VERSION or nil }
    end
    return { basis = basis }
end

local function newRun(character, instance)
    local now = serverNow()
    local xp = readXp()
    local run = {
        runId = string.format("dungeon-%x-%x-%x", now, math.random(0, 2147483647), math.random(0, 2147483647)),
        characterId = character.characterId,
        identity = {
            realm = character.realm,
            region = character.region,
            gameBuild = character.gameBuild,
            classToken = character.class and character.class.token or nil,
        },
        instance = instance,
        sequence = 0,
        startedAt = now,
        lastActiveAt = now,
        lastTick = clock(),
        durationSeconds = 0,
        insideSeconds = 0,
        inside = true,
        levelAtEntry = xp.level or number(character.level),
        levelAtExit = xp.level or number(character.level),
        group = { sizeAtEntry = readGroupSize(), maxSize = readGroupSize() },
        xp = {
            available = xp.available,
            atCapAtEntry = xp.atCap == true,
            atCap = xp.atCap == true,
            gained = 0,
            levelUps = 0,
            lastLevel = xp.available and xp.level or nil,
            lastCurrent = xp.available and xp.current or nil,
            lastMaximum = xp.available and xp.maximum or nil,
        },
        wallet = { startCopper = readMoney(), netCopper = 0 },
        deaths = 0,
        bosses = { defeated = 0, killed = {}, killedNames = {}, manualSplits = 0, duplicatesIgnored = 0 },
        checkpoints = {},
        timer = { state = "ready", seconds = 0, starts = 0 },
        encounterEvents = Sessions.encounterEventsAvailable == true,
        lootObservations = 0,
        timeline = {},
    }
    run.wallet.available = run.wallet.startCopper ~= nil
    refreshBosses(run)
    run.bosses.atEntry = run.bosses.lockComplete
    addEvent(run, "enter", { name = instance.name })
    return run
end

local function meaningful(run)
    return (run.durationSeconds or 0) >= MIN_KEEP_SECONDS or (run.bosses.defeated or 0) > 0
        or (run.deaths or 0) > 0 or (run.xp.gained or 0) > 0 or (run.lootObservations or 0) > 0
        or (run.bosses.manualSplits or 0) > 0
end

-- The versioned dungeon_run payload. Wallet change is labelled as such: it
-- includes repairs, vendor sales and anything else, so it is not profit.
-- Defined below (it reads the run history); payloads use it.
local classify

local function payloadFor(run, status, endReason)
    local xp = run.xp
    local timer = timerOf(run)
    local timeline = {}
    for index, entry in ipairs(run.timeline or {}) do
        local copy = {}
        for key, value in pairs(entry) do copy[key] = value end
        timeline[index] = copy
    end
    local bosses = {}
    local points = {}
    local ledger = bossLedger(run)
    local roles = {}
    for _, kill in ipairs(ledger.kills) do
        if kill.encounterId then roles["id:" .. kill.encounterId] = kill.role end
        if kill.name then roles["name:" .. string.lower(kill.name)] = kill.role end
    end
    for index, entry in ipairs(checkpoints(run)) do
        local copy = {}
        for key, value in pairs(entry) do copy[key] = value end
        points[index] = copy
        if entry.kind == "boss" then
            local role = entry.source ~= "manual" and ((entry.encounterId and roles["id:" .. entry.encounterId])
                or (entry.name and roles["name:" .. string.lower(entry.name)])) or nil
            table.insert(bosses, { encounterId = entry.encounterId, name = entry.name, at = entry.at, source = entry.source, role = role })
        end
    end
    return {
        schemaVersion = SCHEMA_VERSION,
        runId = run.runId,
        sequence = run.sequence,
        status = status,
        endReason = endReason,
        startedAt = run.startedAt,
        endedAt = status ~= "open" and (run.endedAt or run.lastActiveAt) or nil,
        lastActiveAt = run.lastActiveAt,
        durationSeconds = math.floor((run.durationSeconds or 0) + 0.5),
        insideSeconds = math.floor((run.insideSeconds or 0) + 0.5),
        instance = run.instance,
        character = {
            levelAtEntry = run.levelAtEntry,
            levelAtExit = run.levelAtExit,
            classToken = run.identity.classToken,
        },
        group = { sizeAtEntry = run.group.sizeAtEntry, maxSize = run.group.maxSize },
        xp = {
            available = xp.available == true,
            atLevelCap = xp.atCapAtEntry == true,
            gained = xp.available and not xp.atCapAtEntry and xp.gained or nil,
            levelUps = xp.levelUps,
            partial = xp.partial == true or nil,
        },
        wallet = {
            basis = "wallet_delta",
            available = run.wallet.available == true,
            netCopper = run.wallet.available and run.wallet.netCopper or nil,
        },
        deaths = run.deaths,
        bosses = {
            defeated = run.bosses.defeated,
            atEntry = run.bosses.atEntry,
            total = run.bosses.total,
            manualSplits = run.bosses.manualSplits,
            encounterEvents = run.encounterEvents == true,
            duplicatesIgnored = run.bosses.duplicatesIgnored or 0,
            list = bosses,
            -- Kills by role, and the mandatory bosses when they are known
            -- (coverage "unknown": they are not, and total is the lockout's
            -- count, optional encounters included).
            mandatoryDefeated = ledger.mandatoryDefeated,
            mandatoryTotal = ledger.mandatoryTotal,
            optionalDefeated = ledger.optional,
            unknownDefeated = ledger.unknown,
            coverage = ledger.coverage,
        },
        loot = { observations = run.lootObservations },
        timeline = timeline,
        timelineTruncated = run.timelineTruncated == true or nil,
        checkpoints = points,
        completion = completionFor(run, status, endReason),
        -- The wing the run's own evidence names (optional; servers that do
        -- not know it ignore it). nil while the run is the dungeon's.
        wing = run.wing and { dungeonKey = run.wing.key, evidence = run.wing.evidence, encounterId = run.wing.encounterId } or nil,
        -- What the run achieved, apart from how it ended (status) and how
        -- sure that is (verification). See classify.
        classification = classify(run, status, endReason),
        -- The timed run: ready, running or stopped, and what started and
        -- stopped it. Checkpoints carry timerAt next to their elapsed at.
        timer = {
            state = timer.state,
            seconds = timerOffset(run),
            starts = timer.starts or 0,
            startedBy = timer.startedBy,
            stoppedBy = timer.stoppedBy,
            startedAtOffset = timer.startedAtOffset,
        },
    }
end

local function publish(run, status, endReason)
    if not run or not GW.TelemetryEnvelope or not GW.Store then
        return nil
    end
    run.sequence = (run.sequence or 0) + 1
    local payload = payloadFor(run, status, endReason)
    local envelope = GW.TelemetryEnvelope.Build("dungeon_run", payload, {
        capturedAt = serverNow(),
        characterId = run.characterId,
        realm = run.identity.realm,
        region = run.identity.region,
        gameBuild = run.identity.gameBuild,
    })
    if not envelope then
        return nil
    end
    GW.Store.SetTelemetryEvent("dungeon_run:" .. tostring(run.characterId) .. ":" .. run.runId, envelope)
    run.publishedSequence = run.sequence
    return payload
end

local function instanceKey(instance)
    if not instance then
        return nil
    end
    local where = instance.instanceId and ("i" .. instance.instanceId) or (instance.name and ("n" .. instance.name)) or nil
    if not where then
        return nil
    end
    return where .. ":" .. tostring(instance.difficultyId or instance.difficultyName or "")
end
Sessions.InstanceKey = instanceKey

-- Personal bests are kept per wing when the run resolved one, so two wings
-- of one instance are never compared; an unresolved run is the dungeon's.
local function pbKey(instance, wingKey)
    local key = instanceKey(instance)
    if key and wingKey then key = key .. "@" .. wingKey end
    return key
end

-- A personal best is kept only for a clear the boss evidence proves
-- (lockout or every encounter), never a hand-finished or partial run, and
-- only against the same character, instance and difficulty.
local function pbBasis(timer)
    if timer.startedBy == "entry" then return "entry" end
    if timer.startedBy == "manual" then return "manual" end
    return "first_pull"
end

local function eligibleTimer(timer)
    return timer.starts == 1 and timer.stoppedBy ~= "manual"
end

-- The boss kills of a run as stable keys ("id:123" or "name:boss"), for
-- recognising a boss farm.
local function killKeys(run)
    local keys = {}
    for _, entry in ipairs(checkpoints(run)) do
        if entry.kind == "boss" and entry.source ~= "manual" then
            table.insert(keys, entry.encounterId and ("id:" .. entry.encounterId) or ("name:" .. string.lower(tostring(entry.name or "?"))))
        end
    end
    return keys
end

-- A boss farm: this run is not a clear, and an earlier run of the same
-- dungeon by the same character, started within the last three hours,
-- killed at least one of the same bosses. One early exit alone is never a
-- farm.
local FARM_WINDOW_SECONDS = 3 * 3600
local function repeatsEarlierRun(run, keys)
    local dungeon = store()
    local key = instanceKey(run.instance)
    if not dungeon or not key or #keys == 0 then return false end
    local mine = {}
    for _, value in ipairs(keys) do mine[value] = true end
    for _, entry in ipairs(dungeon.history or {}) do
        if entry.runId ~= run.runId and entry.characterId == run.characterId and entry.instanceKey == key
            and math.abs((tonumber(run.startedAt) or 0) - (tonumber(entry.startedAt) or 0)) <= FARM_WINDOW_SECONDS then
            for _, value in ipairs(entry.killKeys or {}) do
                if mine[value] then return true end
            end
        end
    end
    return false
end

-- What a run achieved, from boss evidence only:
--   hundred_clear  every encounter the lockout lists is down (by the
--                  lockout itself; its total counts optional encounters)
--   full_clear     every mandatory boss is down (a complete registry
--                  roster, or a lockout list whose roles are all known);
--                  optional bosses skipped
--   dungeon_clear  the final boss is down (or the player finished it)
--   boss_farm      a repeat of a recent run of the same bosses
--   partial        anything else, including no boss at all
-- verification: verified (lockout, observed bosses by encounter ID),
-- unconfirmed (a boss matched by name only or not yet observed), manual
-- (the player's word), unknown (a partial run whose kills match the
-- lockout's count but nothing proves the clear), none.
-- Also the kills by role: mandatoryDefeated/mandatoryTotal (nil when the
-- mandatory roster is unknown: coverage "unknown"), optionalDefeated (bonus
-- kills), unknownDefeated. bossesDefeated/bossesTotal stay the raw counts.
classify = function(run, status, endReason)
    local bosses = run.bosses
    local defeated = bosses.defeated or 0
    local ledger = bossLedger(run)
    local base = { bossesDefeated = defeated, bossesTotal = bosses.total, mandatoryDefeated = ledger.mandatoryDefeated,
        mandatoryTotal = ledger.mandatoryTotal, optionalDefeated = ledger.optional, unknownDefeated = ledger.unknown,
        coverage = ledger.coverage, finalDefeated = bosses.finalBoss ~= nil, wingKey = run.wing and run.wing.key or nil }
    local function result(kind, verification)
        base.kind, base.verification = kind, verification
        return base
    end
    if bossesDone(run) then
        return result("hundred_clear", "verified")
    end
    if mandatoryDone(ledger) then
        return result("full_clear", ledger.mandatoryVerified and "verified" or "unconfirmed")
    end
    if bosses.finalBoss then
        return result("dungeon_clear", bosses.finalBoss.proof == "final_boss" and "verified" or "unconfirmed")
    end
    if endReason == "manual_finish" then
        return result("dungeon_clear", "manual")
    end
    if status ~= "open" and repeatsEarlierRun(run, killKeys(run)) then
        return result("boss_farm", "verified")
    end
    -- A wing's reference roster short of a full count: the missing boss may
    -- be a rare that did not spawn, so the completion is unknown.
    if ledger.coverage == "reference" and (ledger.mandatoryDefeated or 0) > 0 then
        return result("partial", "unknown")
    end
    -- As many kills as the lockout lists encounters, but nothing proves a
    -- clear (no lockout confirmation, no known roster or final boss): the
    -- completion is unknown, never assumed either way.
    if ledger.coverage == "unknown" and bosses.total and (ledger.required + ledger.final + ledger.unknown) >= bosses.total then
        return result("partial", "unknown")
    end
    return result("partial", "none")
end
Sessions.Classify = classify

-- Personal bests are kept per clear type: a dungeon clear (final boss) is
-- never compared with a 100% clear. 100% clears keep the original key.
local function pbKind(kind)
    return kind == "dungeon_clear" and ":dungeon_clear" or (kind == "full_clear" and ":full_clear" or "")
end

local function notePb(dungeon, run, status, endReason)
    -- A 100% clear, every mandatory boss verified, or an observed final
    -- boss matched by encounter ID. Never a name-only match, a hand-finished
    -- or a partial run.
    local basis = completionBasis(run, status, endReason)
    if basis ~= "lockout" and basis ~= "encounters" and basis ~= "required_bosses" and basis ~= "final_boss" then
        return false
    end
    local key = pbKey(run.instance, run.wing and run.wing.key)
    if not key or not run.characterId or (run.bosses.atEntry or 0) > 0 then
        return false
    end
    local duration = math.floor((run.durationSeconds or 0) + 0.5)
    local timer = timerOf(run)
    local seconds = timerOffset(run)
    if seconds < 120 or not eligibleTimer(timer) then
        return false
    end
    dungeon.pbs[run.characterId] = type(dungeon.pbs[run.characterId]) == "table" and dungeon.pbs[run.characterId] or {}
    key = key .. ":" .. pbBasis(timer) .. pbKind(classify(run, status, endReason).kind)
    local current = dungeon.pbs[run.characterId][key]
    if current and (tonumber(current.timerSeconds) or math.huge) <= seconds then
        return false
    end
    local points = {}
    for _, entry in ipairs(checkpoints(run)) do
        table.insert(points, { id = entry.id, kind = entry.kind, at = entry.at, timerAt = entry.timerAt or entry.at,
            name = entry.name, source = entry.source })
    end
    dungeon.pbs[run.characterId][key] = { runId = run.runId, durationSeconds = duration, timerSeconds = timerOffset(run),
        startedAt = run.startedAt, basis = basis, checkpoints = points }
    return true
end

local function remember(dungeon, run, status, endReason)
    notePb(dungeon, run, status, endReason)
    local history = dungeon.history
    local classification = classify(run, status, endReason)
    table.insert(history, 1, {
        runId = run.runId,
        characterId = run.characterId,
        name = run.instance and run.instance.name,
        status = status,
        endReason = endReason,
        startedAt = run.startedAt,
        durationSeconds = math.floor((run.durationSeconds or 0) + 0.5),
        timerSeconds = timerOffset(run),
        xpGained = run.xp.available and not run.xp.atCapAtEntry and run.xp.gained or nil,
        netCopper = run.wallet.available and run.wallet.netCopper or nil,
        deaths = run.deaths,
        bossesDefeated = run.bosses.defeated,
        bossesTotal = run.bosses.total,
        instanceKey = instanceKey(run.instance),
        completionBasis = completionBasis(run, status, endReason),
        classification = classification.kind,
        verification = classification.verification,
        -- Added later: older entries have none of these.
        wingKey = run.wing and run.wing.key or nil,
        wingName = run.wing and run.wing.name or nil,
        wingEvidence = run.wing and run.wing.evidence or nil,
        mandatoryDefeated = classification.mandatoryDefeated,
        mandatoryTotal = classification.mandatoryTotal,
        optionalDefeated = classification.optionalDefeated,
        coverage = classification.coverage,
        killKeys = killKeys(run),
    })
    while #history > MAX_HISTORY do
        table.remove(history)
    end
end

local function refreshUi()
    local hud = GW.DungeonHud
    if hud and hud.Refresh then
        pcall(hud.Refresh, hud)
    end
    local main = GW.MainFrame
    if main and main.RefreshDungeon then
        pcall(main.RefreshDungeon, main)
    end
end

-- Tells the tracker about a new checkpoint while the unit it came from
-- (a boss frame, the target) may still be on screen for its portrait.
local function noteCheckpoint(entry, unit)
    local hud = GW.DungeonHud
    if entry and hud and hud.NoteCheckpoint then
        pcall(hud.NoteCheckpoint, hud, entry, unit)
    end
end

-- Ends a run. status: completed, interrupted or abandoned. Runs with nothing
-- in them are dropped rather than sent.
local function finish(characterId, status, endReason, options)
    local dungeon = store()
    local run = dungeon and dungeon.active[characterId]
    if not run then
        return nil
    end
    options = options or {}
    if not options.stale then
        accountTime(run)
    end
    if options.atLeave and run.leftDurationSeconds then
        run.durationSeconds = run.leftDurationSeconds
        timerOf(run).seconds = run.leftTimerSeconds or math.min(timerOffset(run), run.leftDurationSeconds)
        run.endedAt = run.leftAt
    end
    run.endedAt = run.endedAt or run.lastActiveAt or serverNow()
    dungeon.active[characterId] = nil
    local payload = nil
    if meaningful(run) then
        payload = publish(run, status, endReason)
        remember(dungeon, run, status, endReason)
    end
    refreshUi()
    return payload
end

local function statusWhenLeft(run)
    return isComplete(run) and "completed" or "abandoned"
end

local function completeReason(run)
    if bossesDone(run) then return "all_bosses_defeated" end
    return mandatoryDone(bossLedger(run)) and "required_bosses_defeated" or "final_boss_defeated"
end

local function boundActive(dungeon)
    local count = 0
    local oldestId, oldestAt = nil, nil
    for id, run in pairs(dungeon.active) do
        count = count + 1
        local at = tonumber(run.lastActiveAt) or 0
        if not oldestAt or at < oldestAt then
            oldestId, oldestAt = id, at
        end
    end
    if count > MAX_ACTIVE and oldestId then
        finish(oldestId, "interrupted", "too_many_open_runs", { stale = true })
    end
end

-- Ends runs (any character) left open longer than the re-entry window: a
-- run abandoned outside, or one whose character logged out and did not
-- come back. Their end time is when they were last active, not now.
local function sweepStale(exceptId)
    local dungeon = store()
    if not dungeon then
        return
    end
    local now = serverNow()
    local ids = {}
    for id in pairs(dungeon.active) do
        table.insert(ids, id)
    end
    for _, id in ipairs(ids) do
        local run = dungeon.active[id]
        if id ~= exceptId and run then
            if run.suspended and now - (tonumber(run.lastActiveAt) or 0) > REENTRY_SECONDS then
                local reason = run.inside and "logout_not_resumed" or "left_instance"
                local status = isComplete(run) and "completed" or (run.inside and "interrupted" or statusWhenLeft(run))
                finish(id, status, reason, { stale = true, atLeave = not run.inside })
            end
        end
    end
end

-- Event handling ----------------------------------------------------------------

local sweepScheduled = false

local function scheduleSweep()
    if sweepScheduled or not Globals.C_Timer or type(Globals.C_Timer.After) ~= "function" then
        return
    end
    sweepScheduled = true
    Globals.C_Timer.After(SWEEP_SECONDS, function()
        sweepScheduled = false
        local run = currentRun()
        if run and not run.inside then
            accountTime(run)
            if serverNow() - (tonumber(run.leftAt) or serverNow()) > REENTRY_SECONDS then
                finish(run.characterId, statusWhenLeft(run), "left_instance", { atLeave = true })
            else
                scheduleSweep()
            end
        end
    end)
end

-- The run is done: a "complete" event once, and the clock stops; the run
-- stays open for loot until the player leaves.
local function markComplete(run)
    if run.completeMarked or not isComplete(run) then
        return false
    end
    run.completeMarked = true
    local reason
    if bossesDone(run) then
        reason = "all_bosses"
    elseif mandatoryDone(bossLedger(run)) then
        reason = "required_bosses"
    else
        reason = run.bosses.finalBoss and run.bosses.finalBoss.proof or "final_boss"
    end
    addEvent(run, "complete", { reason = reason })
    -- The clock stops at the last boss, even when the lockout confirmed the
    -- clear a moment later.
    local kills = bossKills(run)
    local last = kills[#kills]
    stopTimer(run, "complete", last and last.timerAt)
    return true
end

-- The lockout updates a moment after the kill: read it again then (a
-- clear it proves, or a full clear becoming a 100% clear).
local LOCK_REREAD_SECONDS = 2
local function rereadLockout(run)
    local timer = Globals.C_Timer
    if not timer or type(timer.After) ~= "function" then
        return
    end
    local runId = run.runId
    timer.After(LOCK_REREAD_SECONDS, function()
        local current = currentRun()
        if current and current.runId == runId and current.inside and not current.suspended then
            refreshBosses(current)
            markComplete(current)
            refreshUi()
        end
    end)
end

local function leave(run)
    if not run.inside then
        -- Already outside (after a /reload or login): end it once the
        -- re-entry window is over, otherwise keep watching.
        accountTime(run)
        if serverNow() - (tonumber(run.leftAt) or serverNow()) > REENTRY_SECONDS then
            finish(run.characterId, statusWhenLeft(run), "left_instance", { atLeave = true })
        else
            scheduleSweep()
        end
        return
    end
    accountTime(run)
    refreshBosses(run)
    markComplete(run)
    run.inside = false
    run.leftAt = serverNow()
    run.leftDurationSeconds = run.durationSeconds
    run.leftTimerSeconds = timerOf(run).seconds
    addEvent(run, "leave")
    -- A finished dungeon ends when the player walks out; until then loot and
    -- the walk back still belong to the run.
    if isComplete(run) then
        finish(run.characterId, "completed", completeReason(run), { atLeave = true })
        return
    end
    scheduleSweep()
end

-- Works out where the player is and starts, continues or ends runs.
function Sessions.Evaluate(reason)
    local character = snapshot()
    local dungeon = store()
    if not character or not dungeon then
        return false
    end
    local characterId = character.characterId
    local run = dungeon.active[characterId]
    -- A run resumed after logout must not count the offline gap.
    if run and run.suspended then
        if serverNow() - (tonumber(run.lastActiveAt) or 0) > REENTRY_SECONDS then
            local status = isComplete(run) and "completed" or (run.inside and "interrupted" or statusWhenLeft(run))
            finish(characterId, status, run.inside and "logout_not_resumed" or "left_instance",
                { stale = true, atLeave = not run.inside })
            run = nil
        else
            run.suspended = nil
            run.lastTick = clock()
            addEvent(run, "resume", { reason = reason })
        end
    end
    sweepStale(characterId)

    local instance = readInstance()
    if instance then
        if run and not sameInstance(run.instance, instance) then
            accountTime(run)
            local status = isComplete(run) and "completed" or (run.inside and "abandoned" or statusWhenLeft(run))
            finish(characterId, status, "entered_other_instance", { atLeave = not run.inside })
            run = nil
        end
        if run then
            if not run.inside then
                accountTime(run)
                run.inside = true
                run.leftAt, run.leftDurationSeconds, run.leftTimerSeconds = nil, nil, nil
                addEvent(run, "reenter")
            end
            -- Fill in what a loading screen may have hidden at entry.
            for key, value in pairs(instance) do
                if run.instance[key] == nil then run.instance[key] = value end
            end
        else
            run = newRun(character, instance)
            dungeon.active[characterId] = run
            boundActive(dungeon)
        end
        if timerOf(run).state == "ready" and unitIs(Globals.UnitAffectingCombat, "player") then
            startTimer(run, "combat")
        end
        noteWingFloor(run)
        -- An instance the atlas does not know, or what the client says of a
        -- WoW Forever dungeon: kept for maintainers (DungeonCatalog). Never
        -- on the combat path.
        local catalog = GW.DungeonCatalog
        if reason ~= "combat" and catalog and catalog.Note then
            pcall(catalog.Note, instance, run.bosses and run.bosses.total)
        end
    elseif run then
        leave(run)
    end
    refreshUi()
    return true
end

local function withRun(handler)
    return function(...)
        local run = currentRun()
        if run and not run.suspended then
            accountTime(run)
            handler(run, ...)
        end
    end
end

local function encounterId(value)
    local id = number(value)
    return id and id > 0 and math.floor(id) or nil
end

-- The latest encounter event this session, in memory only, for /gw dungeon
-- status: what the client last said (started, killed, wiped), not saved.
local function noteEncounter(run, state, id, name)
    Sessions.lastEncounter = { runId = run.runId, state = state, encounterId = encounterId(id), name = text(name), at = serverNow() }
end

-- One kill per boss per run. ENCOUNTER_END and BOSS_KILL both report a
-- kill: the same encounter id, the same name, or (with neither) a second
-- report within a few seconds is the same kill. Kills are never inferred
-- from anything else.
local function recordKill(run, id, name, source)
    local bosses = run.bosses
    bosses.killed = bosses.killed or {}
    bosses.killedNames = bosses.killedNames or {}
    name = text(name)
    local nameKey = name and string.lower(name) or nil
    local now = offset(run)
    local prior = bosses.lastAnonymous
    if prior and (id or nameKey) and prior.source ~= source and now - prior.at <= DUPLICATE_KILL_SECONDS then
        local checkpoint = checkpoints(run)[prior.index]
        local event = run.timeline[prior.eventIndex]
        if checkpoint then
            checkpoint.id = id and ("boss:" .. id) or ("boss:name:" .. slug(name))
            checkpoint.encounterId, checkpoint.name = id, name
            noteCheckpoint(checkpoint, nil)
        end
        if event then event.encounterId, event.name = id, name end
        if id then bosses.killed[tostring(id)] = true end
        if nameKey then bosses.killedNames[nameKey] = true end
        if name and GW.DungeonObjectives then GW.DungeonObjectives.NoteBossKill(run.characterId, name, run.instance.name) end
        bosses.duplicatesIgnored = (bosses.duplicatesIgnored or 0) + 1
        bosses.lastAnonymous = nil
        return false
    end
    local duplicate = (id and bosses.killed[tostring(id)]) or (nameKey and bosses.killedNames[nameKey])
        or (not id and not nameKey and bosses.lastKillAt and now - bosses.lastKillAt <= DUPLICATE_KILL_SECONDS)
    if duplicate then
        bosses.duplicatesIgnored = (bosses.duplicatesIgnored or 0) + 1
        return false
    end
    if id then bosses.killed[tostring(id)] = true end
    if nameKey then bosses.killedNames[nameKey] = true end
    bosses.lastKillAt = now
    bosses.defeated = bosses.defeated + 1
    local event = addEvent(run, "boss_kill", { encounterId = id, name = name, source = source })
    local checkpoint = addCheckpoint(run, { id = id and ("boss:" .. id) or (name and ("boss:name:" .. slug(name))) or ("boss:" .. bosses.defeated .. "-unnamed"),
        kind = "boss", at = now, timerAt = timerOffset(run), name = name, encounterId = id, source = source })
    bosses.lastAnonymous = nil
    if not id and not nameKey then
        bosses.lastAnonymous = { at = now, source = source, index = checkpoint and #run.checkpoints, eventIndex = event and #run.timeline }
    end
    run.engaged = nil
    noteWingKill(run, id)
    refreshBosses(run)
    -- The final boss, when the registry knows it. Only the client's own kill
    -- events get here, never a manual split.
    local registry = GW.DungeonBosses
    if registry and registry.FinalBossProof and not bosses.finalBoss then
        local proof, entry = registry.FinalBossProof(run.instance and run.instance.instanceId, id, name)
        if proof then
            bosses.finalBoss = { encounterId = id, name = name, proof = proof, confidence = entry.confidence, at = now, source = source }
        end
    end
    markComplete(run)
    rereadLockout(run)
    local objectives = GW.DungeonObjectives
    if objectives and objectives.NoteBossKill and name then
        pcall(objectives.NoteBossKill, run.characterId, name, run.instance and run.instance.name)
    end
    noteCheckpoint(checkpoint, nil)
    return true
end

local handlers = {
    PLAYER_XP_UPDATE = withRun(function(run, unit)
        if unit == nil or unit == "player" then sampleXp(run) end
    end),
    PLAYER_LEVEL_UP = withRun(function(run, level)
        sampleXp(run, number(level))
    end),
    PLAYER_MONEY = withRun(sampleMoney),
    PLAYER_DEAD = withRun(function(run)
        -- One character's death, never a party wipe.
        run.deaths = run.deaths + 1
        addEvent(run, "death")
    end),
    GROUP_ROSTER_UPDATE = withRun(function(run)
        local size = readGroupSize()
        if size and size > (run.group.maxSize or 0) then
            run.group.maxSize = size
        end
    end),
    PLAYER_REGEN_DISABLED = function()
        local run = currentRun()
        if not run or not run.inside or run.suspended then
            if not readInstance() then return end
            Sessions.Evaluate("combat")
            run = currentRun()
        end
        -- The first pull starts the clock. A timer stopped by hand stays
        -- stopped until Start.
        if run and run.inside and timerOf(run).state == "ready" then
            startTimer(run, "combat")
        end
    end,
    ENCOUNTER_START = withRun(function(run, id, name)
        Sessions.encounterEventsAvailable = true
        run.encounterEvents = true
        if timerOf(run).state == "ready" then
            startTimer(run, "encounter")
        end
        run.bosses.lastAnonymous = nil
        -- The boss being fought, for the tracker's boss frame.
        run.engaged = { encounterId = encounterId(id), name = text(name), since = timerOffset(run) }
        addEvent(run, "encounter_start", { encounterId = encounterId(id), name = text(name) })
        noteEncounter(run, "started", id, name)
    end),
    ENCOUNTER_END = withRun(function(run, id, name, _, _, success)
        Sessions.encounterEventsAvailable = true
        run.encounterEvents = true
        run.engaged = nil
        success = scalar(success)
        if success == 1 or success == true then
            recordKill(run, encounterId(id), name, "encounter_end")
            noteEncounter(run, "killed", id, name)
        elseif success == 0 or success == false then
            -- The encounter reset (the group wiped or left it).
            addEvent(run, "encounter_failed", { encounterId = encounterId(id), name = text(name) })
            noteEncounter(run, "wiped", id, name)
        end
    end),
    -- Moving between floors: the floor may name the wing.
    ZONE_CHANGED = withRun(function(run) noteWingFloor(run) end),
    ZONE_CHANGED_INDOORS = withRun(function(run) noteWingFloor(run) end),
    BOSS_KILL = withRun(function(run, id, name)
        Sessions.encounterEventsAvailable = true
        run.encounterEvents = true
        recordKill(run, encounterId(id), name, "boss_kill")
        noteEncounter(run, "killed", id, name)
    end),
}

local function onEvent(_, event, ...)
    if event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
        -- After the loading screen, and once character data is in.
        local attempts = 0
        local function try()
            attempts = attempts + 1
            if not Sessions.Evaluate(event) and attempts < 5 and Globals.C_Timer and Globals.C_Timer.After then
                Globals.C_Timer.After(2, try)
            end
        end
        if Globals.C_Timer and type(Globals.C_Timer.After) == "function" then
            Globals.C_Timer.After(1, try)
        else
            try()
        end
        return
    end
    if event == "PLAYER_LOGOUT" then
        Sessions.Suspend()
        return
    end
    local handler = handlers[event]
    if handler then
        local perf = GW.Perf
        local started = perf and perf.Begin and perf.Begin() or nil
        handler(...)
        if perf and perf.End then perf.End("dungeon_event", started) end
        refreshUi()
    end
end

-- Logout and /reload: the game is about to write SavedVariables, so this is
-- when an open run is queued for the website. The run stays open and
-- continues on the next login in the same instance.
function Sessions.Suspend()
    local dungeon = store()
    if not dungeon then
        return
    end
    for id, run in pairs(dungeon.active) do
        if not run.suspended then
            accountTime(run)
            if not run.inside and serverNow() - (tonumber(run.leftAt) or 0) > REENTRY_SECONDS then
                finish(id, statusWhenLeft(run), "left_instance", { atLeave = true })
            else
                run.suspended = true
                if meaningful(run) then
                    publish(run, "open", nil)
                end
            end
        end
    end
end

-- Public API ---------------------------------------------------------------------

-- The open run's id while inside its instance, for loot observations.
-- Loot can come before the delayed check that follows a loading screen (a
-- /reload, a reconnect, a run back): inside an instance, that check runs
-- now, so the loot still carries its run.
function Sessions.Context()
    local run = currentRun()
    if not (run and run.inside and not run.suspended) and readInstance() then
        Sessions.Evaluate("loot")
        run = currentRun()
    end
    if run and run.inside and not run.suspended then
        return { runId = run.runId }
    end
    return nil
end

function Sessions.NoteLoot()
    local run = currentRun()
    if run and run.inside then
        run.lootObservations = (run.lootObservations or 0) + 1
    end
end

-- A manual split, for bosses the client does not report and for the
-- player's own checkpoints.
function Sessions.Split(label)
    local run = currentRun()
    if not run or run.suspended then
        return nil
    end
    accountTime(run)
    run.bosses.manualSplits = (run.bosses.manualSplits or 0) + 1
    -- Without a label the split takes the target's name (an NPC, never a
    -- player), so a boss the client does not report is still named.
    local unit = nil
    local name = text(label, 60)
    if not name then
        name = targetName()
        unit = name and "target" or nil
        name = name or ("Split " .. run.bosses.manualSplits)
    end
    local entry = addEvent(run, "manual_split", { name = name }) or { at = offset(run), kind = "manual_split", name = name }
    local base = "split:" .. (slug(name) ~= "" and slug(name) or "split")
    local id, count = base, 1
    for _, existing in ipairs(checkpoints(run)) do
        if existing.id == id then
            count = count + 1
            id = base .. ":" .. count
        end
    end
    local checkpoint = addCheckpoint(run, { id = id, kind = "split", at = entry.at, timerAt = timerOffset(run), name = name, source = "manual" })
    noteCheckpoint(checkpoint, unit)
    refreshUi()
    return entry
end

-- The run timer, by hand. Start also resumes a stopped timer; Stop never
-- ends the run (see Finish). Each returns true when the state changed.
function Sessions.StartTimer()
    local run = currentRun()
    if not run or run.suspended then
        return nil
    end
    local changed = startTimer(run, "manual")
    refreshUi()
    return changed
end

function Sessions.StopTimer()
    local run = currentRun()
    if not run or run.suspended then
        return nil
    end
    local changed = stopTimer(run, "manual")
    refreshUi()
    return changed
end

-- Stops a running timer, starts any other. Returns the new state, or nil
-- without a run.
function Sessions.ToggleTimer()
    local run = currentRun()
    if not run or run.suspended then
        return nil
    end
    if timerOf(run).state == "running" then
        stopTimer(run, "manual")
    else
        startTimer(run, "manual")
    end
    refreshUi()
    return timerOf(run).state
end

-- ready, running or stopped; nil without a run.
function Sessions.TimerState()
    local run = currentRun()
    return run and timerOf(run).state or nil
end

-- Ends the current run as completed.
function Sessions.NewRun()
    local character = snapshot()
    local instance = readInstance()
    if not character or not instance then return false end
    local run = activeRun(character.characterId)
    if run then
        finish(character.characterId, statusWhenLeft(run), "instance_reset", { atLeave = not run.inside })
    end
    Sessions.Evaluate("instance_reset")
    return true
end

function Sessions.Finish()
    local character = snapshot()
    if not character or not activeRun(character.characterId) then
        return nil
    end
    return finish(character.characterId, "completed", "manual_finish")
end

-- What the HUD and the window show.
function Sessions.Current()
    local run = currentRun()
    if not run then
        return nil
    end
    accountTime(run)
    local xp = run.xp
    local timer = timerOf(run)
    local xpGained = xp.available and not xp.atCapAtEntry and xp.gained or nil
    local hours = (run.durationSeconds or 0) / 3600
    -- Pace against the best of the same clear type: 100% first, else a
    -- dungeon clear.
    local wingKey = run.wing and run.wing.key or nil
    local pb = Sessions.PersonalBest(run.characterId, run.instance, pbBasis(timer), nil, wingKey)
        or Sessions.PersonalBest(run.characterId, run.instance, pbBasis(timer), "dungeon_clear", wingKey)
        or Sessions.PersonalBest(run.characterId, run.instance, pbBasis(timer), "full_clear", wingKey)
    local reference = {}
    for _, entry in ipairs(pb and pb.checkpoints or {}) do reference[entry.id] = entry end
    local splits = {}
    local previous = 0
    local pace = nil
    for _, entry in ipairs(checkpoints(run)) do
        local match = reference[entry.id]
        -- Compared only when both runs recorded the checkpoint the same way.
        local comparable = eligibleTimer(timer) and match and ((entry.kind == "boss" and entry.source ~= "manual" and match.source ~= "manual")
            or (entry.kind == "split" and match.kind == "split"))
        -- Times shown and compared are the timer's; elapsedAt is the online
        -- time since entry.
        local at = tonumber(entry.timerAt) or entry.at
        local matchAt = match and (tonumber(match.timerAt) or tonumber(match.at)) or nil
        local delta = comparable and matchAt and (at - matchAt) or nil
        if delta then pace = delta end
        table.insert(splits, { at = at, elapsedAt = entry.at, split = at - previous, name = entry.name or (entry.kind == "boss" and "Boss" or "Split"),
            kind = entry.kind == "boss" and "boss_kill" or "manual_split", id = entry.id, pbAt = matchAt, delta = delta })
        previous = at
    end
    return {
        runId = run.runId,
        -- The wing's name once evidence resolved it; the dungeon's until then.
        name = (run.wing and run.wing.name) or (run.instance and run.instance.name) or "Instance",
        instanceName = run.instance and run.instance.name or "Instance",
        wing = run.wing and { key = run.wing.key, name = run.wing.name, evidence = run.wing.evidence } or nil,
        wingAmbiguous = run.wingAmbiguous == true or nil,
        difficultyName = run.instance and run.instance.difficultyName,
        inside = run.inside == true,
        durationSeconds = run.durationSeconds or 0,
        xpGained = xpGained,
        atLevelCap = xp.atCapAtEntry == true or xp.atCap == true,
        xpPerHour = xpGained and hours >= (5 / 60) and math.floor(xpGained / hours) or nil,
        netCopper = run.wallet.available and run.wallet.netCopper or nil,
        deaths = run.deaths,
        bossesDefeated = run.bosses.defeated,
        bossesTotal = run.bosses.total,
        encounterEvents = run.encounterEvents == true,
        splits = splits,
        insideSeconds = run.insideSeconds or 0,
        levelUps = xp.levelUps or 0,
        level = xp.lastLevel or run.levelAtExit,
        -- pb.seconds is the best timed run; durationSeconds its online time.
        pb = pb and { durationSeconds = pb.durationSeconds, seconds = pb.timerSeconds or pb.durationSeconds, startedAt = pb.startedAt } or nil,
        timer = { state = timer.state, seconds = timerOffset(run), startedBy = timer.startedBy, stoppedBy = timer.stoppedBy,
            starts = timer.starts or 0 },
        timerSeconds = timerOffset(run),
        engaged = run.engaged and { encounterId = run.engaged.encounterId, name = run.engaged.name, since = run.engaged.since } or nil,
        -- Seconds ahead (negative) or behind the PB at the last matching
        -- checkpoint; nil when nothing matched yet.
        pace = pace,
        objective = GW.DungeonObjectives and GW.DungeonObjectives.Current and GW.DungeonObjectives.Current(run.characterId) or nil,
        -- Boss evidence for the HUD's boss frames.
        instanceId = run.instance and run.instance.instanceId,
        lockEncounters = run.bosses.lockEncounters,
        finalBoss = run.bosses.finalBoss and { encounterId = run.bosses.finalBoss.encounterId, name = run.bosses.finalBoss.name,
            proof = run.bosses.finalBoss.proof } or nil,
        complete = isComplete(run),
        classification = classify(run, "open", nil),
    }
end

-- What the open run knows about its bosses and why it is or is not done,
-- as chat lines. Only on request (/gw dungeon bosses); nothing is logged.
function Sessions.Diagnostics()
    local run = currentRun()
    if not run then
        return { "No dungeon run is open. Enter a dungeon or raid, then /gw dungeon bosses." }
    end
    refreshBosses(run)
    local bosses, instance = run.bosses, run.instance or {}
    local lines = {}
    local function add(line) table.insert(lines, line) end
    add(string.format("%s: instance %s, difficulty %s (%s).", tostring(instance.name), tostring(instance.instanceId),
        tostring(instance.difficultyId), tostring(instance.difficultyName)))
    local total, complete = readLockProgress()
    add(string.format("Lockout: %s encounters, %s complete%s.", tostring(total or "no"), tostring(complete or "-"),
        type(Globals.GetInstanceLockTimeRemaining) == "function" and "" or " (GetInstanceLockTimeRemaining missing)"))
    if type(Globals.GetInstanceLockTimeRemainingEncounter) ~= "function" then
        add("Lockout encounter list: GetInstanceLockTimeRemainingEncounter is not available.")
    elseif bosses.lockEncounters then
        for index, entry in ipairs(bosses.lockEncounters) do
            add(string.format("  lockout %d: %s%s", index, entry.name, entry.killed and " (down)" or ""))
        end
    else
        add("Lockout encounter list: empty.")
    end
    add(string.format("Encounter events: %s. Kills recorded: %d, duplicates ignored: %d.",
        run.encounterEvents and "seen" or "none yet", bosses.defeated or 0, bosses.duplicatesIgnored or 0))
    for _, entry in ipairs(run.timeline or {}) do
        if entry.kind == "boss_kill" or entry.kind == "encounter_start" or entry.kind == "encounter_failed" then
            add(string.format("  %s %s id=%s %s via %s", Sessions.FormatOffset and Sessions.FormatOffset(entry.at) or tostring(entry.at),
                entry.kind, tostring(entry.encounterId or "-"), tostring(entry.name or "?"), tostring(entry.source or "-")))
        end
    end
    local registry = GW.DungeonBosses
    local definition = registry and registry.For and registry.For(instance.instanceId)
    add(definition and string.format("Boss registry v%d: %d known encounter(s) here.", registry.VERSION, #definition.encounters)
        or "Boss registry: nothing known for this instance; completion needs a full clear.")
    if bosses.finalBoss then
        add(string.format("Final boss recognised: %s (id %s), %s.", tostring(bosses.finalBoss.name), tostring(bosses.finalBoss.encounterId or "-"),
            bosses.finalBoss.proof == "final_boss" and "verified by encounter ID" or "by name only: completion is unconfirmed"))
    else
        add("Final boss: not recognised" .. (definition and " yet." or " (no definition)."))
    end
    local ledger = bossLedger(run)
    add(string.format("Kills by role: %d required, %d final, %d optional, %d unknown.", ledger.required, ledger.final,
        ledger.optional, ledger.unknown))
    if ledger.mandatoryTotal then
        add(string.format("Mandatory bosses (%s): %d of %d down%s.", ledger.coverage == "roster" and "complete registry roster" or "lockout list",
            ledger.mandatoryDefeated, ledger.mandatoryTotal, ledger.mandatoryVerified and "" or ", not all verified by encounter ID"))
    else
        add("Mandatory bosses: not known for this dungeon; kills are counted, not compared with a total.")
    end
    if isComplete(run) then
        local why = bossesDone(run) and "every lockout encounter down"
            or (mandatoryDone(ledger) and "every mandatory boss down" or "final boss")
        add("Status: complete (" .. why .. "); the run ends when you leave.")
    elseif bosses.total then
        add(string.format("Status: not complete: the lockout has %d of %d encounters down, and no known final boss or mandatory roster is complete.",
            bosses.lockComplete or 0, bosses.total))
    else
        add("Status: not complete: no lockout total, and no known final boss or mandatory roster is complete.")
    end
    return lines
end

function Sessions.FormatOffset(seconds)
    seconds = math.max(0, math.floor(tonumber(seconds) or 0))
    return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end

-- The personal best for a character in an instance at a difficulty, or nil.
function Sessions.PersonalBest(characterId, instance, basis, kind, wingKey)
    local dungeon = store()
    local key = pbKey(instance, wingKey)
    local byCharacter = dungeon and characterId and dungeon.pbs[characterId]
    return type(byCharacter) == "table" and key and byCharacter[key .. ":" .. (basis or "first_pull") .. pbKind(kind)] or nil
end

function Sessions.History()
    local dungeon = store()
    return dungeon and dungeon.history or {}
end

function Sessions:Initialize()
    if self.frame or type(Globals.CreateFrame) ~= "function" then
        return
    end
    local frame = Globals.CreateFrame("Frame")
    -- No combat log events: addons cannot read them on Forever (registering
    -- them may be refused), and they would fire far too often. Encounter events are registered when the client
    -- has them; without them bosses come from manual splits.
    for _, event in ipairs({ "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED", "ZONE_CHANGED_INDOORS", "PLAYER_LOGOUT",
        "PLAYER_XP_UPDATE", "PLAYER_LEVEL_UP", "PLAYER_MONEY", "PLAYER_DEAD", "GROUP_ROSTER_UPDATE", "PLAYER_REGEN_DISABLED" }) do
        pcall(frame.RegisterEvent, frame, event)
    end
    local encounters = 0
    for _, event in ipairs({ "ENCOUNTER_START", "ENCOUNTER_END", "BOSS_KILL" }) do
        local ok, registered = pcall(frame.RegisterEvent, frame, event)
        if ok and registered ~= false then
            encounters = encounters + 1
        end
    end
    self.encounterEventsRegistered = encounters > 0
    frame:SetScript("OnEvent", onEvent)
    self.frame = frame
end

GW.DungeonSessions:Initialize()
