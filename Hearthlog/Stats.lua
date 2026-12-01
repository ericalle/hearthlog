local ADDON_NAME, ns = ...

-- =========================================================
-- STATS: the game's own running totals for the character
-- =========================================================
-- The game keeps totals of its own for every character (kills, killing blows, deaths, quests, gold by
-- source, flights, and so on), on the server. They know nothing of where or when, but they count
-- everything, including play this file never saw: another computer, or the weeks before the addon was
-- installed. Checked against one character: this file held 64% of its hours, and 61 to 77% of the game's
-- totals for kills, deaths, quests, flights and meals.
--
-- So the totals are read here, quietly, and three things are kept:
--   char.stats.base   the first reading ever: where the character stood when the addon first saw it
--                     { t, played, v = { [id] = number }, s = { [id] = text }, c = { counter = value } }
--   char.stats.last   the newest reading { t, played, v, s }
--   char.stats.gaps   stretches the addon was not there for: the reading had moved on between one logout
--                     and the next login, and so had /played. { { from, to, hrs, d = { [id] = gain } } }
--   char.stats.away   the gains of all gaps added up, { [id] = gain }
-- and with each play session what a few of the totals gained during it (session.st), and with each dungeon
-- run the same (INST_OUT.st), so the addon's own counts can be held against the game's.
--
-- A value is a count, an amount of money (kept in copper) or a count with a name ("2333 (Humanoid)", kept
-- as text). Names of the statistics are kept once for the whole file: HearthlogDB.statNames.

local Now = ns.Now

ns.HAS_STATS = type(GetStatisticsCategoryList) == "function" and type(GetCategoryNumAchievements) == "function"
    and type(GetAchievementInfo) == "function" and type(GetStatistic) == "function"
ns.LOADED.Stats = true
if not ns.HAS_STATS then return end

-- The totals held against the addon's own counters, by the game's id for them
local WATCH = {
    [1197] = true, -- Total kills
    [1198] = true, -- Total kills that grant experience or honor
    [1487] = true, -- Total Killing Blows
    [107] = true,  -- Creatures killed
    [60] = true,   -- Total deaths
    [1501] = true, -- Total deaths from other players
    [321] = true,  -- Total raid and dungeon deaths
    [98] = true,   -- Quests completed
    [94] = true,   -- Quests abandoned
    [349] = true,  -- Flight paths taken
    [353] = true,  -- Number of times hearthed
    [588] = true,  -- Total Honorable Kills
    [329] = true,  -- Auctions posted
    [330] = true,  -- Auction purchases
    [347] = true,  -- Food eaten
    [346] = true,  -- Beverages consumed
    [328] = true,  -- Total gold acquired
}
-- The addon's counters noted beside the first reading, to compare gains from the same starting point
local COUNTERS = { "kills", "assists", "partyKills", "deaths", "pvpDeaths", "questsDone", "questsAbandoned", "taxis", "hearths",
    "honorKills", "ahPosted", "ahBuyouts", "ahBids", "meals", "drinks", "goldIn", "bossKills" }

local function Coin(raw, which)
    local n = raw:match("([%d,%.]+)%s*|T[^|]-" .. which .. "[^|]-|t")
    return n and tonumber((n:gsub("[,%.]", ""))) or 0
end
-- A statistic's text as a number, or as text when it is a count with a name. nil when it holds nothing.
local function Parse(raw)
    raw = ns.Str(raw)
    if not raw or raw == "" or raw == "--" then return nil end
    if raw:find("|T", 1, true) then
        return Coin(raw, "Gold") * 10000 + Coin(raw, "Silver") * 100 + Coin(raw, "Copper")
    end
    local plain = raw:gsub("[,%s]", "")
    local n = tonumber(plain)
    if n then return n end
    if #raw <= 60 then return nil, raw end
    return nil
end

-- Every statistic that holds something: v = { [id] = number }, s = { [id] = text }
local function Read()
    local v, s = {}, {}
    local ok = pcall(function()
        local names = ns.db and ns.db.statNames
        for _, cat in ipairs(GetStatisticsCategoryList() or {}) do
            for i = 1, (GetCategoryNumAchievements(cat)) or 0 do
                local id, name = GetAchievementInfo(cat, i)
                if type(id) == "number" then
                    local n, text = Parse(GetStatistic(id))
                    if n then v[id] = n elseif text then s[id] = text end
                    if names and type(name) == "string" and (n or text) and not names[id] then names[id] = name end
                end
            end
        end
    end)
    if not ok or next(v) == nil then return nil end
    return { t = Now(), v = v, s = s }
end

-- What went up from one reading to the next: { [id] = gain }, only the watched ones unless all is asked for
local function Gains(from, to, all)
    local d = {}
    for id, n in pairs(to.v) do
        if all or WATCH[id] then
            local gain = n - (from.v[id] or 0)
            if gain > 0 then d[id] = gain end
        end
    end
    return d
end

local function Store()
    local char = ns.char
    if not char then return nil end
    char.stats = char.stats or {}
    return char.stats
end

-- /played now, worked out from the last answer the game gave
local function Played()
    local p = ns.playedAt
    if p and p.total then return p.total + (Now() - p.t) end
    return nil
end

local atLogin = nil -- the reading taken at the start of this session

-- At login, once /played is known (or after a while without it)
local function Login(tries)
    local st = Store()
    if not st or ns.paused then return end
    local played = Played()
    if not played and (tries or 0) < 6 then
        ns.After(5, function() Login((tries or 0) + 1) end)
        return
    end
    ns.db.statNames = ns.db.statNames or {}
    if type(ns.db.stats) == "table" then ns.db.stats = nil end -- a list saved by hand while this was being worked out
    local now = Read()
    if not now then return end
    now.played = played
    atLogin = now
    if not st.base then
        local c = {}
        for _, k in ipairs(COUNTERS) do c[k] = ns.char.counters[k] or 0 end
        st.base = { t = now.t, played = played, v = now.v, s = now.s, c = c }
    elseif st.last then
        -- Did the totals move while the addon was not there? Only a jump in /played says so for sure:
        -- the game can also be late with a total, and that is not time away.
        local d = Gains(st.last, now, true)
        local gone = (played and st.last.played) and (played - st.last.played) or nil
        if next(d) and gone and gone > 300 then
            st.gaps, st.away = st.gaps or {}, st.away or {}
            tinsert(st.gaps, { from = st.last.t, to = now.t, hrs = ns.Round and ns.Round(gone / 3600, 2) or gone / 3600, d = d })
            for id, gain in pairs(d) do st.away[id] = (st.away[id] or 0) + gain end
        end
    end
    st.last = { t = now.t, played = played, v = now.v, s = now.s }
end
ns.On("PLAYER_ENTERING_WORLD", function(isLogin, isReload)
    if isLogin == true or isReload == true then ns.After(10, function() Login(0) end) end
end)

-- At logout: the newest reading, and what the watched totals gained in this session
ns.On("PLAYER_LOGOUT", function()
    local st = Store()
    if not st or ns.paused then return end
    local now = Read()
    if not now then return end
    now.played = Played()
    if atLogin and ns.session then
        local d = Gains(atLogin, now)
        if next(d) then ns.session.st = d end
    end
    st.last = { t = now.t, played = now.played, v = now.v, s = now.s }
end)

-- A dungeon run: the watched totals when it began, kept in the saved file so a reload inside does not lose them
function ns.StatsRunStart(name)
    local st = Store()
    if not st or ns.paused then return end
    if st.run and st.run.n == name then return end -- the same run, entered again after a reload
    local now = Read()
    if not now then return end
    local v = {}
    for id in pairs(WATCH) do v[id] = now.v[id] or 0 end
    st.run = { n = name, v = v }
end
-- When it ends: what they gained goes on the run's event. The game can be a moment late with a total, so
-- the reading is taken a few seconds after leaving.
function ns.StatsRunEnd(out)
    local st = Store()
    local run = st and st.run
    if not run or not out then return end
    st.run = nil
    ns.After(8, function()
        local now = Read()
        if not now then return end
        local d = Gains({ v = run.v }, now)
        if next(d) then out.st = d end
    end)
end

ns.StatsInternals = { Read = Read, Parse = Parse, Gains = Gains, Login = Login }
