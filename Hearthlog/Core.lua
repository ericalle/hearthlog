local ADDON_NAME, ns = ...
local Print, Now = ns.Print, ns.Now

-- =========================================================
-- CORE: database, sessions, event bus, slash commands
-- =========================================================
-- Layout of HearthlogDB (schema 1):
--   schema   = 1
--   maps     = { [uiMapID] = { name, parent, kind, inst, l, t, r, b } }  -- zone -> world bounds, filled on first sight
--   chars    = { ["Name-Realm"] = char }
-- char:
--   meta     = { name, realm, class, race, sex, faction, created, probeLeft }
--   sessions = { { t0, t1, lvl0, lvl1, played, reload } ... }
--   pos      = { [sessionIndex] = { chunk, chunk, ... } }  -- Track.lua, packed samples
--   events   = { { t=, k=, ... } ... }                      -- Events.lua
--   counters = { ... }                                      -- running totals
--   tallies  = { items={}, used={}, spells={}, skills={}, buffs={}, emotes={}, chat={}, gold={} }
--              per-id or per-name counts: [id] = { n = count, nm = name, q = quality }
--              gold: [context] = { n = changes, i = copper in, o = copper out }
--   probe    = { events = { [name] = { n, args, sample } } } -- Probe.lua

ns.db = nil     -- HearthlogDB
ns.char = nil   -- HearthlogDB.chars[key]
ns.session = nil
ns.sessionIndex = nil
ns.paused = false

local DEFAULT_COUNTERS = {
    kills = 0, assists = 0, deaths = 0, questsAccepted = 0, questsDone = 0, questsAbandoned = 0,
    goldIn = 0, goldOut = 0, jumps = 0, hearths = 0, taxis = 0, taxiGold = 0, levels = 0,
    xp = 0, xpKill = 0, xpQuest = 0, xpOther = 0, lootGreen = 0, lootBlue = 0, lootEpic = 0,
    fights = 0, fightSeconds = 0, damageTaken = 0, healingDone = 0, gz = 0, duels = 0,
    samples = 0, idleSeconds = 0, teleports = 0, discoveries = 0,
    swings = 0, swingMisses = 0, shots = 0, casts = 0, critsDone = 0, critsTaken = 0,
    maxHitDone = 0, maxHitTaken = 0, dodged = 0, parried = 0, partyKills = 0, damageDone = 0, healingTaken = 0,
    duelRequests = 0, partyInvites = 0, pvpKills = 0, pvpDeaths = 0, honorKills = 0, rezzes = 0, binds = 0,
    screenshots = 0, petDeaths = 0, petDamage = 0, rolls = 0, rollsWon = 0, trades = 0, mailSent = 0, mailItemsIn = 0,
    bossKills = 0,
    ahBids = 0, ahBuyouts = 0, ahSpent = 0, ahPosted = 0, ahSold = 0, ahSoldGold = 0,
    interrupts = 0, dispels = 0, absorbs = 0, overkill = 0, meterFights = 0, appearances = 0,
    avoidableTaken = 0, mounts = 0, pets = 0, toys = 0, achievements = 0, rep = 0, grayKills = 0,
    meals = 0, drinks = 0, foodSeconds = 0, drinkSeconds = 0, strangerBuffs = 0,
    lootItems = 0, lootGray = 0, lootWhite = 0, emotes = 0, messages = 0,
    miles = { f = 0, m = 0, t = 0, s = 0, g = 0, v = 0, b = 0 },
}
local TALLIES = { "items", "used", "spells", "skills", "buffs", "emotes", "chat", "gold", "killers", "hurtBy",
    "env", "healedBy", "healedTo", "rezBy", "buffedBy", "buffedTo", "pvpKills", "killedByPlayers", "whispers", "errors",
    "bought", "sold", "rolls", "trades", "mailTo", "mailFrom", "ahBought", "ahPosted",
    "damageBySpell", "damageTo", "healBySpell", "groupDmg", "groupHeal", "groupDeaths", "rep" }

local function Fill(dst, src)
    for k, v in pairs(src) do
        if type(v) == "table" then
            if type(dst[k]) ~= "table" then dst[k] = {} end
            Fill(dst[k], v)
        elseif dst[k] == nil then
            dst[k] = v
        end
    end
    return dst
end
ns.Fill = Fill

-- ---------------------------------------------------------
-- Event bus: files register handlers with ns.On(event, fn)
-- ---------------------------------------------------------
local handlers = {}
local frame = CreateFrame("Frame")

function ns.On(event, fn)
    if not handlers[event] then
        handlers[event] = {}
        -- A client without this event refuses the registration; that is fine
        pcall(frame.RegisterEvent, frame, event)
    end
    tinsert(handlers[event], fn)
end

-- Chat lines: inside an instance the game can hide the text and who it is from. A hidden value may not be
-- read at all, not even to ask what type it is, so the handlers get nothing in its place and treat that
-- part of the line as absent.
local function Unhidden(a, b, c, d, e, ...)
    local S = ns.IsSecret
    return (not S(a)) and a or nil, (not S(b)) and b or nil, (not S(c)) and c or nil, (not S(d)) and d or nil,
        (not S(e)) and e or nil, ...
end
frame:SetScript("OnEvent", function(_, event, ...)
    local list = handlers[event]
    if not list then return end
    local chat = event:sub(1, 9) == "CHAT_MSG_"
    for _, fn in ipairs(list) do
        local ok, err
        if chat then ok, err = pcall(fn, Unhidden(...)) else ok, err = pcall(fn, ...) end
        if not ok then ns.NoteError(event, err) end
    end
end)

-- ---------------------------------------------------------
-- Database
-- ---------------------------------------------------------
local DEFAULT_SETTINGS = {
    ui = "b",              -- window skin (only "b" exists now)
    loginLine = true,      -- "recording X" line at login
    versionNotice = true,  -- one line when a friend runs a newer build
    levelSummary = false,  -- a chat line on each level-up
    countJumps = true,
    gearSnapshot = true,
    combatLog = false,     -- /hl logging: turn the game's own combat log file on at every login
}

local function InitDB()
    HearthlogDB = HearthlogDB or {}
    local db = HearthlogDB
    db.schema = db.schema or ns.SCHEMA
    db.maps = db.maps or {}
    db.chars = db.chars or {}
    db.settings = Fill(db.settings or {}, DEFAULT_SETTINGS)
    ns.db = db
end
function ns.Setting(key)
    return ns.db and ns.db.settings and ns.db.settings[key]
end

-- Adds one record of a character to another record of the same character (see InitChar)
local function MergeChar(into, from)
    local function LastT(c)
        local e = c.events and c.events[#c.events]
        return e and e.t or 0
    end
    local fromNewer = LastT(from) >= LastT(into)
    -- Play sessions and their paths are two lists side by side: both go in order of time
    local both = {}
    for i, s in ipairs(into.sessions or {}) do both[#both + 1] = { s = s, p = (into.pos or {})[i] or {}, i = #both } end
    for i, s in ipairs(from.sessions or {}) do both[#both + 1] = { s = s, p = (from.pos or {})[i] or {}, i = #both } end
    table.sort(both, function(a, b)
        local ta, tb = a.s.t0 or 0, b.s.t0 or 0
        if ta ~= tb then return ta < tb end
        return a.i < b.i
    end)
    into.sessions, into.pos = {}, {}
    for i, x in ipairs(both) do into.sessions[i], into.pos[i] = x.s, x.p end
    -- Events in order of time; two in the same second stay in the order they were written
    local evs = {}
    for _, e in ipairs(into.events or {}) do evs[#evs + 1] = { e = e, i = #evs } end
    for _, e in ipairs(from.events or {}) do evs[#evs + 1] = { e = e, i = #evs } end
    table.sort(evs, function(a, b)
        local ta, tb = a.e.t or 0, b.e.t or 0
        if ta ~= tb then return ta < tb end
        return a.i < b.i
    end)
    into.events = {}
    for i, x in ipairs(evs) do into.events[i] = x.e end
    -- Counters add up, except the "largest ever" ones
    into.counters = into.counters or {}
    for k, v in pairs(from.counters or {}) do
        local have = into.counters[k]
        if type(v) == "number" then
            if type(have) ~= "number" then into.counters[k] = v
            elseif k:sub(1, 3) == "max" then into.counters[k] = math.max(have, v)
            else into.counters[k] = have + v end
        elseif type(v) == "table" then
            if type(have) ~= "table" then have = {}; into.counters[k] = have end
            for kk, vv in pairs(v) do
                if type(vv) == "number" then have[kk] = (have[kk] or 0) + vv end
            end
        end
    end
    -- Tallies add up field by field. Not everything in them is a count: q is an item's quality, v a
    -- skill's or a reputation's standing (the newer one holds), hi the best roll.
    into.tallies = into.tallies or {}
    for group, t in pairs(from.tallies or {}) do
        if type(t) == "table" then
            local dst = into.tallies[group]
            if type(dst) ~= "table" then dst = {}; into.tallies[group] = dst end
            for id, rec in pairs(t) do
                local have = dst[id]
                if type(rec) ~= "table" or type(have) ~= "table" then
                    if have == nil then dst[id] = rec end
                else
                    for f, v in pairs(rec) do
                        if type(v) ~= "number" or f == "q" then
                            if have[f] == nil then have[f] = v end
                        elseif f == "v" then
                            if have[f] == nil or fromNewer then have[f] = v end
                        elseif f == "hi" then
                            have[f] = math.max(have[f] or v, v)
                        else
                            have[f] = (have[f] or 0) + v
                        end
                    end
                end
            end
        end
    end
    into.records, into.gearSeen = into.records or {}, into.gearSeen or {}
    for k, v in pairs(from.records or {}) do
        local have = into.records[k]
        if have == nil then into.records[k] = v
        elseif type(have) == "number" and type(v) == "number" then into.records[k] = math.max(have, v) end
    end
    for k, v in pairs(from.gearSeen or {}) do
        if into.gearSeen[k] == nil then into.gearSeen[k] = v end
    end
    into.meta = into.meta or {}
    local m, f = into.meta, from.meta or {}
    if f.created and (not m.created or f.created < m.created) then m.created = f.created end
    if f.played and (not m.played or f.played > m.played) then m.played = f.played end
    m.guild = m.guild or f.guild
    if type(f.inst) == "table" then
        m.inst = m.inst or {}
        for k, v in pairs(f.inst) do
            if type(v) == "number" then m.inst[k] = (m.inst[k] or 0) + v end
        end
    end
end

local function InitChar()
    local key = ns.CharKey()
    local me = UnitName("player") or "Unknown"
    local bare = me .. "-"
    local myGUID = UnitGUID and UnitGUID("player") or nil
    if type(myGUID) ~= "string" then myGUID = nil end
    local _, myClass = UnitClass("player")
    local _, myRace = UnitRace("player")
    -- Is a saved record this character's? By its GUID when the record has one, else by class and race
    local function Mine(c)
        local m = type(c) == "table" and c.meta or nil
        if not m then return false end
        if m.guid and myGUID then return m.guid == myGUID end
        return m.class == myClass and m.race == myRace
    end
    -- Records under this name that carry a realm
    local named, namedN = nil, 0
    for k, c in pairs(ns.db.chars) do
        if type(k) == "string" and k ~= bare and k:sub(1, #bare) == bare then
            namedN = namedN + 1
            if Mine(c) then named = k end
        end
    end
    -- The game does not always have the realm's name ready at login. The key then came out as "Name-" and
    -- the character got a second, empty record for that login (seen once: an hour of play filed apart from
    -- the four before it). With no realm, the one record under this name is used.
    if key == bare and named and namedN == 1 then key = named end
    local char = ns.db.chars[key]
    -- A record made that way on an earlier login is joined to the real one, or becomes it
    local stray = key ~= bare and ns.db.chars[bare] or nil
    if stray and Mine(stray) and namedN <= 1 then
        ns.db.chars[bare] = nil
        if not char then
            char = stray
            ns.db.chars[key] = char
        else
            local n = #(stray.events or {})
            MergeChar(char, stray)
            Print(string.format("joined %d events that were saved apart from this character (its realm name was missing at one login)", n))
        end
    end
    if not char then
        char = { sessions = {}, pos = {}, events = {}, counters = {}, probe = { events = {} } }
        ns.db.chars[key] = char
    end
    char.sessions = char.sessions or {}
    char.pos = char.pos or {}
    char.events = char.events or {}
    char.counters = Fill(char.counters or {}, DEFAULT_COUNTERS)
    char.tallies = char.tallies or {}
    for _, name in ipairs(TALLIES) do char.tallies[name] = char.tallies[name] or {} end
    char.probe = char.probe or { events = {} }
    for name, rec in pairs(char.probe.events or {}) do
        if type(name) == "string" and name:find("^CHAT_MSG") and type(rec) == "table" then rec.sample = nil end
    end
    char.records = char.records or {}
    -- Forever: lists made before 0.3.14 hold "First Last" names from chat and the meter. Fold them into the
    -- first name so each person appears once. Roll "winners" that are only digits were never players.
    if ns.NO_CLEU then
        local me = UnitName("player")
        local function Fold(group, drop)
            local t = char.tallies[group]
            local moves = {}
            for key in pairs(t) do
                if type(key) == "string" and key:find(" ", 1, true) then tinsert(moves, key) end
            end
            for _, key in ipairs(moves) do
                local rec, first = t[key], ns.PlayerName(key)
                t[key] = nil
                if first ~= drop and type(rec) == "table" then
                    local into = t[first]
                    if not into then
                        rec.nm = first
                        t[first] = rec
                    else
                        for k, v in pairs(rec) do
                            if type(v) == "number" then
                                if k == "hi" then into[k] = math.max(into[k] or 0, v) else into[k] = (into[k] or 0) + v end
                            end
                        end
                    end
                end
            end
        end
        -- Before 0.3.14 roll lines were read with the fields shifted: item links and history ids ended up
        -- as "players". Those entries go before anything is folded.
        for key in pairs(char.tallies.rolls) do
            if type(key) == "string" and (key:find("|", 1, true) or key:match("^%d+$")) then char.tallies.rolls[key] = nil end
        end
        for _, group in ipairs({ "whispers", "mailTo", "groupDmg", "groupHeal", "groupDeaths", "healedBy", "rolls" }) do Fold(group) end
        Fold("healedTo", me) -- your own heals on yourself were listed there under your full name
    end
    -- One pass over the log, once: WON entries named with a history id lose that name, and the guild
    -- "joined" entry that every login repeated is kept only where the guild actually changed.
    char.meta = char.meta or {}
    -- "read" is the game's own emote for opening the map and was counted by a test build
    local readEmote = char.tallies.emotes and char.tallies.emotes.read
    if readEmote then
        char.counters.emotes = math.max(0, (char.counters.emotes or 0) - (readEmote.n or 0))
        char.tallies.emotes.read = nil
    end
    if (char.meta.cleaned or 0) < 15 then
        local kept, lastGuild = {}, 0
        for _, e in ipairs(char.events) do
            local keep = true
            if e.k == "WON" and type(e.n) == "string" and e.n:match("^%d+$") then e.n = nil end
            if e.k == "GUILD" then
                keep = (e.n or false) ~= lastGuild
                lastGuild = e.n or false
            end
            if keep then kept[#kept + 1] = e end
        end
        char.events = kept
        if lastGuild ~= 0 and char.meta.guild == nil then char.meta.guild = lastGuild end
        char.meta.cleaned = 15
    end
    -- Two kinds of entry were written more than once, and counted each time:
    --   a death the game reported twice (until 0.3.30): a second copy within seconds, with no coming
    --   back to life between;
    --   an honorable kill on Forever (until 0.3.21): one copy for each time the game sent its event, all
    --   in the same second.
    -- One pass, once, takes the extra copies out of the log and out of the counts made from them, so the
    -- numbers shown in game are the ones that happened.
    if (char.meta.cleaned or 0) < 30 then
        local c, t = char.counters, char.tallies
        local function Less(counter)
            if type(c[counter]) == "number" then c[counter] = math.max(0, c[counter] - 1) end
        end
        local function Untally(group, id)
            local rec = id ~= nil and type(t[group]) == "table" and t[group][id]
            if type(rec) ~= "table" then return false end
            rec.n = (rec.n or 1) - 1
            if rec.n <= 0 then t[group][id] = nil end
            return true
        end
        local forever = (char.meta.client or (ns.ClientName and ns.ClientName())) == "forever"
        local kept, lastDeath, lastKill, inRun, deaths, kills = {}, nil, nil, {}, 0, 0
        for _, e in ipairs(char.events) do
            local keep = true
            if e.k == "ALIVE" and not e.ghost then
                lastDeath = nil
            elseif e.k == "DEATH" then
                if lastDeath and (e.t or 0) - (lastDeath.t or 0) <= 30 then
                    keep, deaths = false, deaths + 1
                    Less("deaths")
                    if e.pvp then
                        Less("pvpDeaths")
                        if e.by and not Untally("killedByPlayers", ns.ShortName(e.by)) then
                            Untally("killedByPlayers", ns.PlayerName(e.by))
                        end
                    elseif not e.friendly and not Untally("killers", e.npc) then
                        Untally("killers", e.by)
                    end
                    if e.inst then inRun[e.inst] = (inRun[e.inst] or 0) + 1 end
                else
                    lastDeath = e
                end
            elseif e.k == "PVP_KILL" and forever then
                if lastKill and e.t == lastKill.t and e.who == lastKill.who then
                    keep, kills = false, kills + 1
                    Less("pvpKills")
                    Less("honorKills")
                    Untally("pvpKills", e.who)
                else
                    lastKill = e
                end
            elseif e.k == "INST_OUT" and e.n and inRun[e.n] then
                -- the run's own death count was made from the same reports
                if type(e.deaths) == "number" then e.deaths = math.max(0, e.deaths - inRun[e.n]) end
                inRun[e.n] = nil
            end
            if keep then kept[#kept + 1] = e end
        end
        char.events = kept
        char.meta.cleaned = 30
        if deaths + kills > 0 then
            local parts = {}
            if deaths > 0 then parts[#parts + 1] = deaths .. (deaths == 1 and " death" or " deaths") end
            if kills > 0 then parts[#parts + 1] = kills .. (kills == 1 and " PvP kill" or " PvP kills") end
            Print(table.concat(parts, " and ") .. " had been logged more than once. The extra copies are gone, so those totals are lower now, and right.")
        end
    end
    if ns.db.settings and ns.db.settings.ui ~= "b" then ns.db.settings.ui = "b" end
    -- Spells the game casts on its own (login effect, auto attack) are not casts; drop any already tallied
    for id in pairs(ns.AUTO_SPELLS or {}) do char.tallies.spells[id] = nil end
    for id, rec in pairs(char.tallies.spells) do
        if rec.nm == "Food" or rec.nm == "Drink" then char.tallies.spells[id] = nil end
    end
    ns.level = UnitLevel("player")

    local _, class = UnitClass("player")
    local _, race = UnitRace("player")
    char.meta = char.meta or {}
    local meta = char.meta
    meta.name = UnitName("player")
    local realm = GetRealmName()
    if (type(realm) == "string" and realm ~= "") or not meta.realm then meta.realm = realm end
    meta.guid = myGUID or meta.guid
    meta.class = class
    meta.race = race
    meta.sex = UnitSex("player")
    meta.faction = UnitFactionGroup("player")
    meta.created = meta.created or Now()
    if meta.probeLeft == nil then meta.probeLeft = 3 end -- Sessions the probe stays on after install
    meta.version = ns.VERSION
    meta.client = ns.ClientName()

    ns.char = char
    ns.key = key
end

-- Which client we are on, for the record and for the viewer
function ns.ClientName()
    local _, build, _, toc = GetBuildInfo()
    toc = tonumber(toc) or 0
    if toc >= 16000 and toc < 17000 then return "forever" end -- Forever is 1.60.x: interface 16001
    if toc >= 100000 then return "retail" end
    if toc < 20000 then return "era" end
    return "classic" .. toc
end

-- ---------------------------------------------------------
-- Sessions
-- ---------------------------------------------------------
local function OpenSession(isReload)
    local char = ns.char
    local s = { t0 = Now(), lvl0 = UnitLevel("player"), reload = isReload and true or nil }
    tinsert(char.sessions, s)
    ns.session = s
    ns.sessionIndex = #char.sessions
    char.pos[ns.sessionIndex] = char.pos[ns.sessionIndex] or {}
    if ns.OnSessionOpen then ns.OnSessionOpen(s) end
end

local function CloseSession()
    local s = ns.session
    if not s then return end
    s.t1 = Now()
    s.lvl1 = ns.level or UnitLevel("player")
    if ns.OnSessionClose then ns.OnSessionClose(s) end
end

-- /played: ask once at login, swallow the chat lines it prints
local waitingPlayed = false
ns.On("TIME_PLAYED_MSG", function(total, level)
    -- session.played is the total at the start of the session; later answers only move the running clock
    if ns.session and ns.session.played == nil then
        ns.session.played = total
        ns.session.playedLevel = level
    end
    ns.playedAt = { total = total, t = Now() }
    if ns.char then ns.char.meta.played = total end
    waitingPlayed = false
end)

-- The chat frame prints /played through ChatFrame_DisplayTimePlayed, not as a
-- CHAT_MSG_SYSTEM, so a message filter does not catch it. While a request we
-- made is in flight, that function is swapped for a no-op, then put back.
-- Classic Era 1.15 prints through ChatFrameUtil.DisplayTimePlayed; older
-- clients through the global ChatFrame_DisplayTimePlayed. Both are swapped.
local swapped = nil
local function Silence()
    if swapped then return end
    swapped = {}
    if type(ChatFrame_DisplayTimePlayed) == "function" then
        swapped.global = ChatFrame_DisplayTimePlayed
        ChatFrame_DisplayTimePlayed = function() end
    end
    if type(ChatFrameUtil) == "table" and type(ChatFrameUtil.DisplayTimePlayed) == "function" then
        swapped.util = ChatFrameUtil.DisplayTimePlayed
        ChatFrameUtil.DisplayTimePlayed = function() end
    end
end
local function Unsilence()
    if not swapped then return end
    if swapped.global then ChatFrame_DisplayTimePlayed = swapped.global end
    if swapped.util then ChatFrameUtil.DisplayTimePlayed = swapped.util end
    swapped = nil
end
local function RequestPlayed()
    if not RequestTimePlayed then return end
    waitingPlayed = true
    Silence()
    pcall(RequestTimePlayed)
    ns.After(3, function()
        waitingPlayed = false
        Unsilence()
    end)
end
ns.RequestPlayed = RequestPlayed

-- ---------------------------------------------------------
-- Recording helpers used by Track.lua and Events.lua
-- ---------------------------------------------------------
-- Add an event to the stream. Position fields are added by Track.Stamp.
function ns.Event(kind, fields)
    if ns.paused or not ns.char then return nil end
    local e = fields or {}
    e.t = Now()
    e.k = kind
    if ns.Stamp then ns.Stamp(e) end
    tinsert(ns.char.events, e)
    return e
end

function ns.Count(key, n)
    local c = ns.char and ns.char.counters
    if not c or ns.paused then return end
    c[key] = (c[key] or 0) + (n or 1)
end

-- Keep the largest value seen
function ns.Max(key, v)
    local c = ns.char and ns.char.counters
    if not c or ns.paused or type(v) ~= "number" then return end
    if v > (c[key] or 0) then c[key] = v end
end

-- Personal bests: ns.Record("hitDone", 23, { spell = "Holy Light", who = "Kobold Worker" })
-- Keeps the record with the largest v, plus whatever details came with it.
function ns.Record(key, v, info)
    if ns.paused or not ns.char or type(v) ~= "number" then return end
    local r = ns.char.records
    if not r then r = {}; ns.char.records = r end
    if v > ((r[key] and r[key].v) or 0) then
        local rec = { v = v, t = Now() }
        if info then for k, val in pairs(info) do rec[k] = val end end
        r[key] = rec
    end
end

-- Per-id tally: ns.Tally("items", 2589, "Linen Cloth", { q = 1 })
function ns.Tally(group, id, name, extra)
    if ns.paused or not ns.char or id == nil then return end
    local t = ns.char.tallies[group]
    if not t then
        t = {}
        ns.char.tallies[group] = t
    end
    local rec = t[id]
    if not rec then
        rec = { n = 0, nm = name }
        if extra then for k, v in pairs(extra) do rec[k] = v end end
        t[id] = rec
    end
    rec.n = rec.n + 1
    if name and not rec.nm then rec.nm = name end
    return rec
end

-- ---------------------------------------------------------
-- Status
-- ---------------------------------------------------------
local function Status()
    local char, c = ns.char, ns.char.counters
    Print(string.format("v%s on %s  ·  %s  ·  schema %d", ns.VERSION, ns.ClientName(), ns.key, ns.db.schema))
    local samplesNow = ns.Track and ns.Track.Buffered() or 0
    for _, chunk in ipairs(char.pos[ns.sessionIndex] or {}) do
        local _, n = chunk:gsub(";", "")
        samplesNow = samplesNow + n + 1
    end
    Print(string.format("session %d started %s ago  ·  %s  ·  %d samples this session, %d events total",
        ns.sessionIndex, ns.Duration(Now() - ns.session.t0), ns.paused and "|cffff5555PAUSED|r" or "recording",
        samplesNow, #char.events))
    Print(string.format("kills %d (assists %d)  deaths %d  quests %d/%d  levels +%d  jumps %d  gold +%s/-%s",
        c.kills, c.assists, c.deaths, c.questsDone, c.questsAccepted, c.levels, c.jumps,
        GetCoinTextureString and GetCoinTextureString(c.goldIn) or c.goldIn,
        GetCoinTextureString and GetCoinTextureString(c.goldOut) or c.goldOut))
    local m = c.miles
    Print(string.format("yards: foot %d  mount %d  taxi %d  swim %d  ghost %d  form %d  boat %d  ·  idle %s",
        m.f, m.m, m.t, m.s, m.g, m.v, m.b, ns.Duration(c.idleSeconds)))
    local function n(group) local k = 0 for _ in pairs(char.tallies[group] or {}) do k = k + 1 end return k end
    Print(string.format("swings %d (missed %d)  shots %d  casts %d  ·  biggest hit %d / taken %d  ·  meals %d (%s) drinks %d (%s)",
        c.swings, c.swingMisses, c.shots, c.casts, c.maxHitDone, c.maxHitTaken, c.meals, ns.Duration(c.foodSeconds),
        c.drinks, ns.Duration(c.drinkSeconds)))
    Print(string.format("tallies: %d items looted (%d kinds)  %d item kinds used  %d spells  %d skills  %d stranger buffs  %d emotes  %d messages",
        c.lootItems, n("items"), n("used"), n("spells"), n("skills"), c.strangerBuffs, c.emotes, c.messages))
    local maps = 0
    for _ in pairs(ns.db.maps) do maps = maps + 1 end
    Print(string.format("%d sessions  ·  %d maps known  ·  probe %s (%d sessions left)",
        #char.sessions, maps, ns.ProbeActive and ns.ProbeActive() and "on" or "off", char.meta.probeLeft or 0))
    if ns.TrackDebug then ns.TrackDebug(Print) end
end

-- ---------------------------------------------------------
-- Slash commands
-- ---------------------------------------------------------
SLASH_HEARTHLOG1 = "/hl"
SLASH_HEARTHLOG2 = "/hearthlog"
SlashCmdList.HEARTHLOG = function(msg)
    local cmd, arg = strsplit(" ", strtrim((msg or ""):lower()), 2)
    if cmd == "" then
        if ns.ToggleUI then ns.ToggleUI() else Status() end
    elseif cmd == "status" then
        Status()
    elseif cmd == "pause" then
        ns.paused = not ns.paused
        Print(ns.paused and "paused: nothing is recorded until /hl pause again or relog" or "recording again")
    elseif cmd == "probe" then
        if ns.ProbeCommand then ns.ProbeCommand(arg) end
    elseif cmd == "export" then
        if ns.ShowExport then ns.ShowExport(arg) end
    elseif cmd == "events" then
        local n = tonumber(arg) or 10
        local list = ns.char.events
        Print(string.format("last %d of %d events:", math.min(n, #list), #list))
        for i = math.max(1, #list - n + 1), #list do
            local e = list[i]
            local parts = {}
            for k, v in pairs(e) do
                if k ~= "t" and k ~= "k" then tinsert(parts, k .. "=" .. tostring(type(v) == "table" and ("{" .. #v .. "}") or v)) end
            end
            table.sort(parts)
            Print(string.format("  %s %s %s", date("%H:%M:%S", e.t), e.k, table.concat(parts, " ")))
        end
    elseif cmd == "top" then
        -- /hl top items|used|spells|skills|buffs|emotes|chat [n]
        local group, count = strsplit(" ", arg or "", 2)
        local t = ns.char.tallies[group or ""]
        if not t then
            Print("/hl top items|used|spells|skills|buffs|emotes|chat|gold [n]")
            return
        end
        count = tonumber(count) or 15
        local list = {}
        for id, rec in pairs(t) do tinsert(list, { id = id, rec = rec }) end
        table.sort(list, function(a, b) return (a.rec.n or 0) > (b.rec.n or 0) end)
        Print(string.format("top %d of %d %s:", math.min(count, #list), #list, group))
        local coin = GetCoinTextureString or tostring
        for i = 1, math.min(count, #list) do
            local r = list[i].rec
            if group == "gold" then
                Print(string.format("  %-8s  in %s  out %s  (%d changes)", tostring(list[i].id), coin(r.i or 0), coin(r.o or 0), r.n))
            else
                Print(string.format("  %6d  %s%s", r.n, tostring(r.nm or list[i].id), r.v and ("  (now " .. r.v .. ")") or ""))
            end
        end
    elseif cmd == "who" then
        if ns.WhoHasAddon then ns.WhoHasAddon() end
    elseif cmd == "linktest" then
        if ns.LinkTest then ns.LinkTest(arg) end
    elseif cmd == "share" then
        if ns.ShareCommand then ns.ShareCommand(arg) end
    elseif cmd == "push" then
        if ns.SharePush then ns.SharePush() end
    elseif cmd == "version" then
        Print(string.format("v%s  ·  %s", ns.VERSION, ns.URL))
    elseif cmd == "errors" then
        Print(string.format("%d errors caught this session; last %d:", ns.errorCount or 0, #ns.errors))
        for _, e in ipairs(ns.errors) do Print("  " .. e) end
    elseif cmd == "diag" then
        local files = { "Util", "Compat", "Core", "Track", "Events", "Modern", "Meter", "Stats", "Probe", "Export", "Version", "Share", "UI" }
        local missing = {}
        for _, f in ipairs(files) do if not (ns.LOADED and ns.LOADED[f]) then tinsert(missing, f) end end
        local v, b, d, iv = GetBuildInfo()
        Print(string.format("client %s build %s interface %s · project %s · NO_CLEU=%s HAS_METER=%s",
            tostring(v), tostring(b), tostring(iv), tostring(WOW_PROJECT_ID), tostring(ns.NO_CLEU), tostring(ns.HAS_METER)))
        Print("files loaded: " .. (#missing == 0 and "all" or ("MISSING " .. table.concat(missing, ", "))))
        Print(string.format("helpers: Num=%s Str=%s Pat=%s KillFromXP=%s MeterDump=%s", type(ns.Num), type(ns.Str), type(ns.Pat), type(ns.KillFromXP), type(ns.MeterDump)))
        Print(string.format("api: UnitGUID=%s UnitExists=%s UnitCanAttack=%s issecretvalue=%s C_DamageMeter=%s C_Item=%s C_UnitAuras=%s",
            type(UnitGUID), type(UnitExists), type(UnitCanAttack), type(issecretvalue), type(C_DamageMeter), type(C_Item), type(C_UnitAuras)))
        Print(string.format("scriptErrors cvar: %s (set to 1 and /reload to see load errors)", tostring(GetCVar and GetCVar("scriptErrors"))))
    elseif cmd == "meter" then
        if ns.MeterDump then ns.MeterDump() else Print("no damage meter on this client") end
    elseif cmd == "talents" then
        if ns.TalentDump then ns.TalentDump() end
    elseif cmd == "logging" then
        -- The game forgets /combatlog when it restarts. With this on, the log file is started at each login.
        if type(LoggingCombat) ~= "function" then Print("this client has no combat log file") return end
        ns.db.settings.combatLog = not ns.db.settings.combatLog
        ns.Call("LoggingCombat", ns.db.settings.combatLog)
        Print("combat log file " .. (ns.db.settings.combatLog and "on, and on again at every login (it is written to the game's Logs folder)" or "off"))
    elseif cmd == "debug" then
        ns.debug = not ns.debug
        Print("debug " .. (ns.debug and "on" or "off"))
    elseif cmd == "reset" and arg == "confirm" then
        ns.db.chars[ns.key] = nil
        InitChar()
        OpenSession(false)
        Print("this character's journey was erased")
    else
        Print("/hl opens the window · /hl status · /hl events [n] · /hl top <group> · /hl who · /hl probe · /hl pause · /hl export [full] · /hl reset confirm")
    end
end

-- ---------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------
local loaded, entered = false, false
ns.On("ADDON_LOADED", function(name)
    if name ~= ADDON_NAME or loaded then return end
    loaded = true
    InitDB()
end)

ns.On("PLAYER_LOGIN", function()
    InitChar()
    if ns.OnLogin then ns.OnLogin() end
end)

ns.On("PLAYER_ENTERING_WORLD", function(isLogin, isReload)
    if ns.Setting("combatLog") and type(LoggingCombat) == "function" then ns.Call("LoggingCombat", true) end
    if not entered then
        entered = true
        OpenSession(isReload)
        ns.After(3, RequestPlayed)
        if ns.Setting("loginLine") then Print(string.format("recording %s (session %d). /hl opens the log.", ns.key, ns.sessionIndex)) end
        -- A file that failed to load is worth a loud line, whatever the settings say
        local missing = {}
        for _, f in ipairs({ "Util", "Compat", "Core", "Track", "Events", "Modern", "Meter", "Stats", "Probe", "Export", "Version", "Share", "UI" }) do
            if not (ns.LOADED and ns.LOADED[f]) then tinsert(missing, f) end
        end
        if #missing > 0 then Print("|cffff5555some files did not load:|r " .. table.concat(missing, ", ") .. " · /hl diag for details") end
    end
    if ns.OnEnterWorld then ns.OnEnterWorld(isLogin, isReload) end
end)

ns.On("PLAYER_LOGOUT", function()
    CloseSession()
end)

ns.LOADED.Core = true
