local ADDON_NAME, ns = ...
local Print = ns.Print

-- =========================================================
-- SHARE: send this character's journey to one named player, in game
-- =========================================================
-- Off unless the player turns it on with /hl share <name>. It then sends what /hl export full would hold,
-- to that one character and nobody else, as hidden addon messages by whisper. Only what has changed
-- since the last time is sent.
--
-- Measured between two players (/hl linktest): whispered addon messages arrive, 150 of 150 at ten a
-- second, 2,000 bytes a second, none refused. The pace here is a little under that.
--
-- The record is cut into parts: one per top-level field, one per tally, one per play session's path,
-- one per hundred events. Each part is written out in a fixed order (so the same content always gives
-- the same text) and given a short hash. A transfer goes:
--
--   us   H:<sid>:<version>:<character key>        hello
--   them O:<sid>:<1|0>                            go ahead, or not now
--   us   M:<sid>:<n>:<of>:<id>=<hash>,...         the list of parts and their hashes
--   them W:<sid>:<n>:<of>:<id>,<id>,...           the parts they do not have in that form
--        or K:<sid>:<parts>:<bytes>               nothing needed: done
--   us   P:<sid>:<i>:<chunks>:<length>:<adler>    part i of their list is coming
--        D:<sid>:<i>:<n>:<data>                   its data, compressed and base64, in pieces
--        F:<sid>                                  that was all of them
--   them W again for anything that arrived damaged, or K
--   either side X:<sid>:<reason>                  stop
--
-- Sending is paced (cfg.gap seconds between messages), waits out combat and instances, and sends a
-- refused message again. Nothing is kept between transfers on this side except when the last one
-- finished: what the other side already has is worked out again from the hashes each time.

local PREFIX = "HLSH1"
local PAYLOAD = 220   -- bytes of data in one message (the game's limit for a message is 255)
local BLOCK = 100     -- events per part
local cfg = {
    gap = 0.15,       -- seconds between messages
    channel = "WHISPER",
    day = 20 * 3600,  -- an automatic share at most this often
}
ns.ShareConfig = cfg

-- ---------------------------------------------------------
-- Text for a value, the same every time for the same content
-- ---------------------------------------------------------
local function KeyOrder(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta == "number" end
    return a < b
end
local function Canon(v, out, depth)
    local t = type(v)
    if t == "number" then
        out[#out + 1] = (math.floor(v) == v) and string.format("%d", v) or string.format("%.4f", v)
    elseif t == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif t == "string" then
        out[#out + 1] = string.format("%q", v)
    elseif t == "table" then
        if depth > 12 then out[#out + 1] = "nil" return end
        out[#out + 1] = "{"
        local n = 0
        while v[n + 1] ~= nil do
            n = n + 1
            Canon(v[n], out, depth + 1)
            out[#out + 1] = ","
        end
        local keys = {}
        for k in pairs(v) do
            local tk = type(k)
            if (tk == "number" and not (k >= 1 and k <= n and math.floor(k) == k)) or tk == "string" then keys[#keys + 1] = k end
        end
        table.sort(keys, KeyOrder)
        for _, k in ipairs(keys) do
            if type(k) == "string" and k:match("^[%a_][%w_]*$") then
                out[#out + 1] = k .. "="
            else
                out[#out + 1] = "["
                Canon(k, out, depth + 1)
                out[#out + 1] = "]="
            end
            Canon(v[k], out, depth + 1)
            out[#out + 1] = ","
        end
        out[#out + 1] = "}"
    else
        out[#out + 1] = "nil"
    end
end
local function Text(v)
    local out = {}
    Canon(v, out, 0)
    return table.concat(out)
end

local function Adler(s)
    local a, b = 1, 0
    for i = 1, #s, 16 do
        local b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15, b16 = s:byte(i, i + 15)
        a = a + b1; b = b + a
        if b2 then a = a + b2; b = b + a end
        if b3 then a = a + b3; b = b + a end
        if b4 then a = a + b4; b = b + a end
        if b5 then a = a + b5; b = b + a end
        if b6 then a = a + b6; b = b + a end
        if b7 then a = a + b7; b = b + a end
        if b8 then a = a + b8; b = b + a end
        if b9 then a = a + b9; b = b + a end
        if b10 then a = a + b10; b = b + a end
        if b11 then a = a + b11; b = b + a end
        if b12 then a = a + b12; b = b + a end
        if b13 then a = a + b13; b = b + a end
        if b14 then a = a + b14; b = b + a end
        if b15 then a = a + b15; b = b + a end
        if b16 then a = a + b16; b = b + a end
        a, b = a % 65521, b % 65521
    end
    return b * 65536 + a
end
-- A checksum can be as large as 4,294,967,295, and "%d" cannot write that here: the game stops with
-- "integer overflow attempting to store" for anything from 2,147,483,648 up (seen in the game, with
-- string.format("%d", 3000000000)). Half of all checksums are that large, so the first share stopped
-- dead at the first such part. They are written with "%.0f", which has no such limit.
local function Big(n) return string.format("%.0f", n) end
local function Hash(s) return Big(Adler(s)) .. "." .. tostring(#s) end

-- The same packing as /hl export: LZW with 16-bit codes, then base64
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function Base64(bytes)
    local out = {}
    for i = 1, #bytes, 3 do
        local a, b, c = bytes:byte(i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local c1, c2, c3, c4 = math.floor(n / 262144) % 64, math.floor(n / 4096) % 64, math.floor(n / 64) % 64, n % 64
        out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
            .. (b and B64:sub(c3 + 1, c3 + 1) or "=") .. (c and B64:sub(c4 + 1, c4 + 1) or "=")
    end
    return table.concat(out)
end
local function LZW(input)
    local dict, size = {}, 256
    for i = 0, 255 do dict[string.char(i)] = i end
    local out, w = {}, ""
    for i = 1, #input do
        local c = input:sub(i, i)
        local wc = w .. c
        if dict[wc] then
            w = wc
        else
            local code = dict[w]
            out[#out + 1] = string.char(math.floor(code / 256), code % 256)
            if size < 65535 then
                dict[wc] = size
                size = size + 1
            else
                dict, size = {}, 256
                for j = 0, 255 do dict[string.char(j)] = j end
            end
            w = c
        end
    end
    if w ~= "" then
        local code = dict[w]
        out[#out + 1] = string.char(math.floor(code / 256), code % 256)
    end
    return table.concat(out)
end
local function Pack(text) return Base64(LZW(text)) end

-- ---------------------------------------------------------
-- The record as parts: { id, v }
-- ---------------------------------------------------------
local function GoodId(id) return type(id) == "string" and id:match("^[%w_%.]+$") ~= nil end
local function Parts(char, maps)
    local list = {}
    local function Add(id, v)
        if GoodId(id) then list[#list + 1] = { id = id, v = v } end
    end
    for k, v in pairs(char) do
        if k == "events" and type(v) == "table" then
            local n = 0
            for i = 1, #v, BLOCK do
                local block = {}
                for j = i, math.min(i + BLOCK - 1, #v) do block[#block + 1] = v[j] end
                n = n + 1
                Add("e." .. n, block)
            end
        elseif k == "pos" and type(v) == "table" then
            for i = 1, #(char.sessions or {}) do Add("p." .. i, v[i] or {}) end
        elseif k == "tallies" and type(v) == "table" then
            for group, t in pairs(v) do Add("t." .. tostring(group), t) end
        elseif type(k) == "string" then
            Add("k." .. k, v)
        end
    end
    Add("maps", maps or {})
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

-- ---------------------------------------------------------
-- Who to send to
-- ---------------------------------------------------------
-- A character has a first name and a surname, and the game delivers a whisper only to the two together,
-- joined by a hyphen ("Talenel-Unbroken"). The first name alone finds nobody, and the game says so in
-- the chat window. So sharing can be set with either: with both names it is ready at once; with the
-- first name alone it waits until that player's listener has been heard, and takes the address from that.
local function Proper(name)
    return (name:gsub("[^%-]+", function(part)
        local b = part:byte(1)
        if b and b >= 97 and b <= 122 then return part:sub(1, 1):upper() .. part:sub(2) end
        return part
    end))
end
local function Address()
    local set = ns.db and ns.db.settings
    local to = set and set.shareTo
    if not to or to == "" then return nil end
    if set.shareAddr and ns.PlayerName(set.shareAddr) == ns.PlayerName(to) then return set.shareAddr end
    if to:find("-", 1, true) then return to end
    return nil
end

-- ---------------------------------------------------------
-- A transfer
-- ---------------------------------------------------------
local tx = nil -- { sid, to, manual, stage, buf, bi, text = { id = text }, want, wi, msgs, bytes, tries, token, t0 }

local function Clock() return (GetTime and GetTime()) or ns.Now() end
local function SendRaw(message, target)
    if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return false end
    local ok, res = pcall(C_ChatInfo.SendAddonMessage, PREFIX, message, cfg.channel, target)
    return ok and (res == nil or res == true or res == 0)
end
-- Not while fighting, and not inside an instance (the game limits addon messages there)
local function Busy()
    if InCombatLockdown and InCombatLockdown() then return true end
    if ns.InCombat and ns.InCombat() then return true end
    if IsInInstance and (IsInInstance()) == true then return true end
    return false
end

local function Stop(reason, ok)
    local t = tx
    if not t then return end
    tx = nil
    t.stage = "done"
    if ok then
        -- When this character was last shared is kept beside the records, not in them: a record that
        -- changed just by being sent would never be "nothing new".
        if ns.db and ns.key then
            ns.db.shared = ns.db.shared or {}
            ns.db.shared[ns.key] = ns.Now()
        end
        Print(string.format("shared with %s: %d parts, %d KB in %d messages over %ds", ns.PlayerName(t.to), t.sentParts or 0,
            math.floor((t.bytes or 0) / 1024 + 0.5), t.msgs or 0, math.floor(Clock() - t.t0 + 0.5)))
    elseif t.manual or t.started then
        Print(string.format("sharing with %s stopped: %s", ns.PlayerName(t.to), reason or "no reason given"))
    end
    ns.shareLast = { ok = ok and true or false, reason = reason, to = t.to, msgs = t.msgs, bytes = t.bytes, parts = t.sentParts, secs = Clock() - t.t0 }
end
-- Stop if the other side has not answered by then
local function Expect(t, seconds, what)
    t.token = (t.token or 0) + 1
    local token = t.token
    ns.After(seconds, function()
        if tx == t and t.token == token then Stop("no answer (" .. what .. ")") end
    end)
end

local Pump
-- More messages for the stage we are in. Returns false when there are none: we wait for the other side.
local function Refill(t)
    if t.stage == "manifest" then
        t.stage = "await"
        Expect(t, 60, "the list of parts was sent")
        return false
    elseif t.stage == "parts" then
        t.wi = t.wi + 1
        local id = t.want[t.wi]
        if not id then
            t.stage, t.buf, t.bi = "finish", { "F:" .. t.sid }, 1
            return true
        end
        local data = Pack(t.text[id] or "{}")
        local chunks = math.max(1, math.ceil(#data / PAYLOAD))
        t.buf, t.bi = { string.format("P:%d:%d:%d:%d:", t.sid, t.wi, chunks, #data) .. Big(Adler(data)) }, 1
        for n = 1, chunks do
            t.buf[#t.buf + 1] = string.format("D:%d:%d:%d:", t.sid, t.wi, n) .. data:sub((n - 1) * PAYLOAD + 1, n * PAYLOAD)
        end
        t.sentParts = (t.sentParts or 0) + 1
        return true
    elseif t.stage == "finish" then
        t.stage = "await"
        Expect(t, 60, "everything asked for was sent")
        return false
    end
    return false
end
local Step
-- One turn of sending. Whatever goes wrong in it, the transfer is ended and says so: it used to be left
-- hanging, neither sending nor stopped, until the next reload.
Pump = function()
    local t = tx
    local ok, err = pcall(Step)
    if not ok then
        if ns.NoteError then ns.NoteError("share", err) end
        if tx == t and t then Stop("something went wrong while sending (/hl errors has it)") end
    end
end
Step = function()
    local t = tx
    if not t or t.pumping == false then return end
    if Busy() then ns.After(2, Pump) return end
    local msg = t.buf and t.buf[t.bi]
    if not msg then
        if not Refill(t) then t.pumping = false return end
        msg = t.buf[t.bi]
    end
    if SendRaw(msg, t.to) then
        t.bi, t.tries = t.bi + 1, 0
        t.msgs, t.bytes = (t.msgs or 0) + 1, (t.bytes or 0) + #msg
        -- The last message of a stage: move on at once. The answer can come back before the next turn.
        if not t.buf[t.bi] and not Refill(t) then t.pumping = false return end
    else
        t.tries = (t.tries or 0) + 1 -- refused (throttled): the same one again next turn
        if t.tries > 400 then Stop("the game kept refusing to send") return end
    end
    ns.After(t.gap or cfg.gap, Pump)
end
local function Go(t)
    if t.pumping then return end
    t.pumping = true
    Pump()
end

-- Writing out and hashing the whole record takes a moment, so it is done a few parts at a time
local function BuildManifest(t)
    if ns.Track and ns.Track.Flush then ns.Track.Flush() end
    local parts = Parts(ns.char, ns.db and ns.db.maps)
    local entries, i = {}, 0
    t.text = {}
    local function Step()
        if tx ~= t then return end
        local budget = 60000
        while i < #parts and budget > 0 do
            i = i + 1
            local p = parts[i]
            local text = Text(p.v)
            t.text[p.id] = text
            entries[#entries + 1] = p.id .. "=" .. Hash(text)
            budget = budget - #text
        end
        if i < #parts then ns.After(0.02, Step) return end
        -- the list, cut into messages
        local lines, cur = {}, ""
        for _, e in ipairs(entries) do
            if #cur + #e + 1 > 225 then lines[#lines + 1] = cur; cur = "" end
            cur = (cur == "") and e or (cur .. "," .. e)
        end
        if cur ~= "" or #lines == 0 then lines[#lines + 1] = cur end
        t.buf, t.bi = {}, 1
        for n, line in ipairs(lines) do t.buf[n] = string.format("M:%d:%d:%d:", t.sid, n, #lines) .. line end
        t.stage, t.partCount = "manifest", #parts
        Go(t)
    end
    Step()
end

-- Start a transfer to the player sharing is set to. manual: asked for with /hl push (says why when it cannot).
function ns.ShareOffer(manual)
    local to = ns.Setting and ns.Setting("shareTo")
    if not to or to == "" then
        if manual then Print("sharing is off. /hl share <name> turns it on for one player.") end
        return false
    end
    if not ns.char then return false end
    if tx then
        if manual then Print("already sharing with " .. ns.PlayerName(tx.to)) end
        return false
    end
    local last = ns.db and ns.db.shared and ns.db.shared[ns.key]
    if not manual and last and (ns.Now() - last) < cfg.day then return false end
    local addr = Address()
    if not addr then
        if manual then Print("to find " .. to .. " the game needs both names: /hl share First-Last. (Or wait: it sorts itself out the first time their listener is seen.)") end
        return false
    end
    tx = { sid = math.random(1000, 9999), to = addr, manual = manual and true or false, stage = "hello", t0 = Clock() }
    local t = tx
    if manual then Print("asking " .. ns.PlayerName(addr) .. "'s copy to take this character's journey...") end
    if not SendRaw(string.format("H:%d:%s:%s", t.sid, ns.VERSION, ns.key or "?"), addr) then
        Stop("the game refused the message")
        return false
    end
    t.token = 1
    ns.After(8, function()
        if tx == t and t.stage == "hello" then Stop("no answer (is that player online, with the listener running?)") end
    end)
    return true
end
function ns.SharePush() return ns.ShareOffer(true) end

-- /hl share <name> | off | (nothing: what is set)
function ns.ShareCommand(arg)
    local name = strtrim(arg or "")
    if name == "" then
        local to = ns.Setting("shareTo")
        if to then
            local last = ns.db.shared and ns.db.shared[ns.key]
            Print(string.format("sharing this account's characters with %s (%s). /hl share off stops it, /hl push sends now.", to,
                last and ("last sent " .. date("%b %d %H:%M", last)) or "nothing sent yet from this character"))
        else
            Print("sharing is off. /hl share <name> sends your journey to that one player's copy of the listener, at most once a day and only what changed. Nothing is sent to anyone else.")
        end
        return
    end
    if name == "off" then
        ns.db.settings.shareTo, ns.db.settings.shareAddr = nil, nil
        if tx then Stop("sharing was turned off") end
        Print("sharing is off")
        return
    end
    name = Proper((name:gsub("%s+", "-")))
    ns.db.settings.shareTo, ns.db.settings.shareAddr = name, nil
    Print(string.format("sharing with %s is on: this character's whole record, to that player only, at most once a day. /hl share off stops it.", name))
end

-- The listener says it is here (heard on guild or group). That is also where its address comes from when
-- sharing was set with a first name only. Share now if a share is due.
function ns.ShareSeen(name)
    local to = ns.Setting and ns.Setting("shareTo")
    if to and name and ns.PlayerName(name) == ns.PlayerName(to) then
        ns.db.settings.shareAddr = name
        ns.ShareOffer(false)
    end
end

local function OnMessage(message, sender, channel)
    local kind, rest = message:match("^(%a):(.*)$")
    if not kind then return end
    if kind == "L" then
        ns.ShareSeen((Ambiguate and Ambiguate(sender, "none")) or sender)
        return
    end
    local t = tx
    if not t then return end
    local sid = tonumber(rest:match("^(%d+)"))
    if sid ~= t.sid or ns.PlayerName((Ambiguate and Ambiguate(sender, "short")) or sender) ~= ns.PlayerName(t.to) then return end
    if kind == "O" and t.stage == "hello" then
        if rest:match("^%d+:1") then
            t.stage, t.started = "building", true
            if not t.manual then Print("sharing what is new of this character's journey with " .. ns.PlayerName(t.to) .. "...") end
            BuildManifest(t)
        else
            Stop("the listener is busy or not taking this character")
        end
    elseif kind == "W" and (t.stage == "await" or t.stage == "wanting") then
        local n, of, list = rest:match("^%d+:(%d+):(%d+):(.*)$")
        n, of = tonumber(n), tonumber(of)
        if not n then return end
        if t.stage == "await" then
            -- Asked again after everything was sent: some of it did not arrive. Slower from here on.
            if t.want then t.gap = math.min(2, (t.gap or cfg.gap) * 2) end
            t.stage, t.wantLines, t.token = "wanting", {}, (t.token or 0) + 1
        end
        t.wantLines[n] = list
        local have = 0
        for i = 1, of do if t.wantLines[i] then have = have + 1 end end
        if have == of then
            t.want, t.wi = {}, 0
            for i = 1, of do
                for id in t.wantLines[i]:gmatch("[^,]+") do t.want[#t.want + 1] = id end
            end
            t.stage, t.buf, t.bi, t.pumping = "parts", nil, 1, false
            t.token = (t.token or 0) + 1 -- their list is whole: nothing is being waited for now
            Go(t)
        else
            Expect(t, 30, "part of their list is missing")
        end
    elseif kind == "K" then
        Stop(nil, true)
    elseif kind == "X" then
        Stop("the listener stopped it: " .. (rest:match("^%d+:(.*)$") or "?"))
    end
end

-- The player being shared with went offline, or was never on. The game answers every whisper to them with
-- "No player named 'X' is currently playing." in this player's chat. Seen in the game: the other player
-- logged off during a share and the chat here filled with that line, one for every message, until the
-- addon was switched off. The first such line ends the share.
local NOT_FOUND = "^" .. ((ERR_CHAT_PLAYER_NOT_FOUND_S or "No player named '%s' is currently playing.")
    :gsub("[%^%$%(%)%.%[%]%*%+%-%?]", "%%%0"):gsub("%%s", "(.+)")) .. "$"
ns.On("CHAT_MSG_SYSTEM", function(msg)
    local t = tx
    if not t or type(msg) ~= "string" then return end
    local who = msg:match(NOT_FOUND)
    if who and ns.PlayerName(who):lower() == ns.PlayerName(t.to):lower() then
        Stop(t.started and "they went offline. What arrived is kept, the rest goes next time." or "they are not online")
    end
end)

ns.On("PLAYER_LOGIN", function()
    if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX) end
end)
ns.On("CHAT_MSG_ADDON", function(prefix, message, channel, sender)
    if prefix == PREFIX and type(message) == "string" and type(sender) == "string" then OnMessage(message, sender, channel) end
end)

-- for tests and for the loader's own checks
ns.ShareInternals = { Text = Text, Hash = Hash, Adler = Adler, Pack = Pack, Parts = Parts, state = function() return tx end }
ns.LOADED.Share = true
