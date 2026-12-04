local ADDON_NAME, ns = ...

-- Red Flag Sync: adds per-guild lists to Red Flag and shares them with guild members.
-- It only talks to Red Flag through RedFlagAPI (version 1), so Red Flag updates don't
-- require updates of this addon.
local API = RedFlagAPI
if type(API) ~= "table" or (API.version or 0) < 1 then
    print("|cffff4040[Red Flag Sync]|r needs Red Flag to be installed and enabled.")
    return
end

local RS = LibStub("AceAddon-3.0"):NewAddon(
    "RedFlagSync",
    "AceEvent-3.0",
    "AceConsole-3.0",
    "AceComm-3.0",
    "AceSerializer-3.0"
)
ns.RS = RS

local MAX_NOTE = API.MAX_NOTE or 500
local TOMBSTONE_TTL = 180 * 24 * 3600 -- removed entries are kept this long so removals sync

-- Guild-only sync.
--   U  single entry update            to members I share with
--   Q  request (digest + the lowest rank the requester accepts from)   GUILD
--   C  "I'm answering <requester>"    GUILD   (other members cancel their answer)
--   D  full dump                      WHISPER to the requester
--   B  batch of entries the requester had newer/extra after a dump   to members I share with
-- Conflicts: newest "mod" timestamp wins. Removals are tombstones so they propagate.
--
-- Security model
--   * Sender names are authenticated by the server; GUILD-channel messages only
--     reach and come from real guild members.
--   * Both ends check the other side, each with its own setting (per guild):
--       shareRank  - data is only SENT to members of this rank or higher
--       acceptRank - data is only ACCEPTED from members of this rank or higher
--     (rank index 0 = guild master; nil = all ranks). Every client applies its own.
--   * Every guild has its own list; a character only sends and receives the list of the
--     guild it is in. Every message carries that guild key; mismatches are rejected.
--   * Direct updates (U) must carry an editor stamp equal to the sender.
--   * Red Flag's personal list and personal notes are never touched by this addon.
local PREFIX = "RedFlagSync"
local PROTO = 2

local defaults = {
    global = {
        guildLists = {}, -- "GuildName-Realm" -> { players, guilds, shareRank, acceptRank, lastSync }
        characters = {}, -- "Name-Realm" -> guild key or false; which guild lists are still needed
        settings = { sync = true },
    },
}

local function Print(msg) API.Print(msg) end

------------------------------------------------------------------------
-- Helpers (same rules as Red Flag, kept here so only RedFlagAPI is needed)
------------------------------------------------------------------------

local function Now() return GetServerTime and GetServerTime() or time() end

-- WoW Forever (interface 1.6x): characters have a first name and a surname instead of a realm.
-- The game returns the surname where other clients return the realm, and Red Flag stores it in
-- the entries' "realm" field. First names alone are not unique there, so players are always
-- identified by first name + surname.
local TOC = select(4, GetBuildInfo()) or 0
local IS_FOREVER = TOC >= 16000 and TOC < 20000

local function MyRealm()
    local r = GetNormalizedRealmName and GetNormalizedRealmName()
    if not r or r == "" then r = (GetRealmName() or ""):gsub("[%s%-]", "") end
    return r
end

local function NormRealm(r)
    if not r or r == "" then return MyRealm() end
    return (r:gsub("%s", ""))
end

-- realm (or, on WoW Forever, surname) of a player entry
local function PlayerRealm(r)
    if IS_FOREVER then return r or "" end
    return NormRealm(r)
end

local function NameKey(name, realm) return "N:" .. (name .. "-" .. realm):lower() end
local function GuildKey(name, realm) return "G:" .. (name .. "-" .. realm):lower() end

local function IsValidGUID(guid)
    return type(guid) == "string" and guid:match("^Player%-%d+%-%x+$") ~= nil
end

local function active(e) return e and not e.del end

-- my name as stamped on entries ("First Surname" on WoW Forever)
local function MyName()
    local name, surname = UnitName("player")
    if IS_FOREVER and surname and surname ~= "" then return name .. " " .. surname end
    return name
end

-- Comparable form of a player name from chat, the roster or addon messages:
-- "name-realm" (lower case); on WoW Forever "first-surname".
local function CanonName(full)
    if type(full) ~= "string" or full == "" then return nil end
    local s = full:lower()
    if IS_FOREVER then
        local first, surname = s:match("^%s*([^%s%-]+)[%s%-]*([^%s%-]*)")
        if not first then return nil end
        return (surname ~= "" and surname ~= MyRealm():lower()) and (first .. "-" .. surname) or first
    end
    if not s:find("-", 1, true) then s = s .. "-" .. MyRealm():lower() end
    return s
end

local function MyCanonName()
    local name, surname = UnitName("player")
    if IS_FOREVER and surname and surname ~= "" then return CanonName(name .. "-" .. surname) end
    return CanonName(name)
end

-- name to show in messages
local function DisplayName(full)
    if IS_FOREVER then
        local first, surname = full:match("^%s*([^%s%-]+)[%s%-]*([^%s%-]*)")
        if not first then return full end
        return (surname ~= "" and surname ~= MyRealm()) and (first .. " " .. surname) or first
    end
    return (strsplit("-", Ambiguate(full, "none"), 2))
end

function RS:CurrentGuildKey()
    if not IsInGuild() then return nil end
    local gName, _, _, gRealm = GetGuildInfo("player")
    if not gName or gName == "" then return nil end
    -- WoW Forever hides realms: the client has reported internal realm names and later "",
    -- so the guild name alone identifies the guild there
    if IS_FOREVER then return gName .. "-" end
    return gName .. "-" .. NormRealm(gRealm)
end

-- guild name part of a guild key (guild names contain no hyphens)
local function GuildNameOfKey(key)
    return type(key) == "string" and key:match("^([^%-]*)") or nil
end

-- do two guild keys mean the same guild? (WoW Forever: same guild name, any realm part)
local function SameGuild(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    if IS_FOREVER then return GuildNameOfKey(a):lower() == GuildNameOfKey(b):lower() end
    return a == b
end

-- WoW Forever: lists stored under an older key of the same guild (with a realm part that
-- the client no longer reports) are merged into the current one. Nothing is lost: for every
-- entry the newest version wins.
local function MergeOldGuildKeys(lists, key)
    local old = {}
    for k, d in pairs(lists) do
        if k ~= key and k ~= "?" and type(d) == "table" and SameGuild(k, key) then old[#old + 1] = k end
    end
    for _, k in ipairs(old) do
        local src = lists[k]
        local dst = lists[key] or { players = {}, guilds = {} }
        for _, kind in ipairs({ "players", "guilds" }) do
            dst[kind] = dst[kind] or {}
            for id, e in pairs(type(src[kind]) == "table" and src[kind] or {}) do
                local cur = dst[kind][id]
                if type(e) == "table" and (type(cur) ~= "table" or (cur.mod or 0) < (e.mod or 0)) then
                    dst[kind][id] = e
                end
            end
        end
        if dst.shareRank == nil then dst.shareRank = src.shareRank end
        if dst.acceptRank == nil then dst.acceptRank = src.acceptRank end
        dst.lastSync = math.max(dst.lastSync or 0, src.lastSync or 0)
        lists[key], lists[k] = dst, nil
    end
end

-- The list record of this character's guild (create = make it if missing).
function RS:GuildData(create)
    local key = self:CurrentGuildKey()
    if not key then return nil end
    local lists = self.db.global.guildLists
    if IS_FOREVER then MergeOldGuildKeys(lists, key) end
    if not lists[key] and lists["?"] then
        -- old data whose guild wasn't known: the first guild claims it
        lists[key], lists["?"] = lists["?"], nil
    end
    if not lists[key] and create then
        lists[key] = { players = {}, guilds = {} }
    end
    return lists[key], key
end

local function List(kind)
    local d = RS:GuildData(false)
    return d and d[kind]
end

------------------------------------------------------------------------
-- The list provider shown in Red Flag
------------------------------------------------------------------------

local NO_GUILD = "This character is not in a guild, so it has no guild list. Use your personal list instead."

local provider = {
    id = "guild",
    label = "Guild",
    tabs = { players = "Players", guilds = "Guilds" },
    noteName = "Community",
    noteLabel = "Community note |cff888888(shared with guild)|r",
    shareText = "Share with Guild",
    removeText = "This also removes it for your guild members.",
}

function provider:IsAvailable()
    if not RS:CurrentGuildKey() then return false, NO_GUILD end
    return true
end

function provider:StatusText()
    local key = RS:CurrentGuildKey()
    if not key then return "|cffff8040No guild - this character has no guild list|r" end
    return "|cff40ff40Guild list <" .. (strsplit("-", key)) .. ">|r |cff888888- synced with this guild|r"
end

function provider:Iterate(kind)
    local out = {}
    for _, e in pairs(List(kind) or {}) do
        if active(e) then out[#out + 1] = e end
    end
    return out
end

function provider:Get(kind, id)
    local t = List(kind)
    local e = t and id and t[id]
    if active(e) then return e end
end

-- with a GUID: that GUID, or an entry added by name only; without: any entry with that name
function provider:Find(kind, guid, name, realm)
    local t = List(kind)
    if not t then return nil end
    if kind == "guilds" then
        if not name then return nil end
        if IS_FOREVER then -- realms are hidden there: match the guild by name only
            local ln = name:lower()
            for _, e in pairs(t) do
                if active(e) and e.name:lower() == ln then return e end
            end
            return nil
        end
        local e = t[GuildKey(name, NormRealm(realm))]
        return active(e) and e or nil
    end
    realm = PlayerRealm(realm)
    if guid and active(t[guid]) then return t[guid] end
    if not name then return nil end
    local byName = t[NameKey(name, realm)]
    if active(byName) then return byName end
    if guid then return nil end
    local ln, lr = name:lower(), realm:lower()
    for _, e in pairs(t) do
        if active(e) and e.name:lower() == ln and (e.realm or ""):lower() == lr then return e end
    end
end

function provider:Add(kind, e)
    if not RS:GuildData(true) then return nil end
    local now = Now()
    local entry = {
        id = e.id, guid = e.guid, name = e.name, realm = e.realm, class = e.class,
        note = (e.note or ""):sub(1, MAX_NOTE),
        by = e.by or MyName(), added = e.added or now, mod = now,
    }
    RS:Commit(kind, entry)
    return entry
end

function provider:SetNote(kind, id, note)
    local old = self:Get(kind, id)
    if not old then return end
    local e = CopyTable(old)
    e.note = (note or ""):sub(1, MAX_NOTE)
    e.mod = math.max(Now(), (old.mod or 0) + 1)
    RS:Commit(kind, e)
end

function provider:Remove(kind, id)
    local old = self:Get(kind, id)
    if not old then return end
    local e = CopyTable(old)
    e.del, e.note = true, ""
    e.mod = math.max(Now(), (old.mod or 0) + 1)
    RS:Commit(kind, e)
end

function provider:PlayerSeen(info) RS:PlayerSeen(info) end
function provider:OpenSettings() RS:ToggleSettings() end

------------------------------------------------------------------------
-- Local changes (stamped with me as editor; receivers check that stamp)
------------------------------------------------------------------------

-- Editor stamp: my first name. On WoW Forever that is not unique, but every Red Flag Sync
-- version accepts it (receivers check it against the sender, who the server authenticates).
local function EditorStamp() return (UnitName("player")) end

function RS:Commit(kind, entry)
    local d = self:GuildData(true)
    if not d then return false end
    entry.ed = EditorStamp()
    d[kind][entry.id] = entry
    self:BroadcastEntry(kind, entry)
    API.Refresh()
    return true
end

-- a player with a GUID was seen: fill in GUIDs of entries added by name, track renames
function RS:PlayerSeen(info)
    local players = List("players")
    if not players or not info.guid then return end
    local n, r = info.name, info.realm
    local byGuid = players[info.guid]
    local nameKey = NameKey(n, r)
    local byName = players[nameKey]

    if active(byName) then
        local now = math.max(Now(), (byName.mod or 0) + 1)
        if active(byGuid) then
            if byName.note ~= "" and byName.note ~= byGuid.note then
                local merged = CopyTable(byGuid)
                merged.note = ((byGuid.note ~= "" and (byGuid.note .. "\n") or "") .. byName.note):sub(1, MAX_NOTE)
                merged.mod = now
                self:Commit("players", merged)
            end
        else
            local e = CopyTable(byName)
            e.id, e.guid, e.class, e.mod = info.guid, info.guid, info.class or e.class, now
            self:Commit("players", e)
        end
        local tomb = CopyTable(byName)
        tomb.del, tomb.note, tomb.mod = true, "", now
        self:Commit("players", tomb)
        return
    end

    if active(byGuid) and (byGuid.name ~= n or byGuid.realm ~= r or (info.class and byGuid.class ~= info.class)) then
        local e = CopyTable(byGuid)
        if e.name ~= n then
            Print(("Blacklisted %s (guild list) is now named %s."):format(e.name, n))
        end
        e.name, e.realm, e.class = n, r, info.class or e.class
        e.mod = math.max(Now(), (byGuid.mod or 0) + 1)
        self:Commit("players", e)
    end
end

function RS:PurgeTombstones()
    local cutoff = Now() - TOMBSTONE_TTL
    for _, d in pairs(self.db.global.guildLists) do
        for _, kind in ipairs({ "players", "guilds" }) do
            local t = type(d) == "table" and d[kind]
            if type(t) == "table" then
                for id, e in pairs(t) do
                    if type(e) ~= "table" or (e.del and (e.mod or 0) < cutoff) then t[id] = nil end
                end
            end
        end
    end
end

------------------------------------------------------------------------
-- Guild membership of my characters (bookkeeping only).
-- Guild lists are never deleted automatically, even when none of my characters is in that
-- guild anymore; the list is simply not shown while this character is not in the guild.
------------------------------------------------------------------------

local function CharKey()
    local name, surname = UnitName("player")
    if IS_FOREVER and surname and surname ~= "" then return name .. "-" .. surname end
    return name .. "-" .. MyRealm()
end

function RS:CheckGuildMembership()
    local key = self:CurrentGuildKey()
    if IsInGuild() and not key then return end -- guild info not loaded yet: decide later
    self.db.global.characters[CharKey()] = key or false
end

function RS:ScheduleGuildCheck(delay)
    C_Timer.After(delay, function() RS:CheckGuildMembership() end)
end

------------------------------------------------------------------------
-- Roster / trust
------------------------------------------------------------------------

local guildMembers = {}   -- CanonName (and, except on WoW Forever, the short name) -> rankIndex (0 = guild master)
local firstNames = {}     -- WoW Forever: lower-case first name -> rankIndex, or false if several members share it
local onlineMembers = {}  -- full names currently online
local pendingAnswers = {} -- requester -> true while we wait to answer
local answerers = {}      -- CanonName -> GetTime() of their "C" (over GUILD) answering my request
local lastRosterRequest = 0
local rosterSample        -- one roster name as the client reports it (for /rfs status)

-- /rfs debug: explains in chat what is sent and why messages are dropped
local function Debug(fmt, ...)
    if RS.debug then Print("|cff888888[sync] " .. fmt:format(...) .. "|r") end
end

local function RequestRoster()
    if GetTime() - lastRosterRequest < 10 then return end
    lastRosterRequest = GetTime()
    if C_GuildInfo and C_GuildInfo.GuildRoster then
        C_GuildInfo.GuildRoster()
    elseif GuildRoster then
        GuildRoster()
    end
end

function RS:SyncAllowed()
    if not self.db.global.settings.sync then return false, "Sync is disabled." end
    if not self:CurrentGuildKey() then return false, "Not in a guild (or guild info not loaded yet)." end
    return true
end

local function GuildSetting(key)
    local d = RS:GuildData(false)
    return d and d[key]
end

function RS:RebuildGuildMembers()
    wipe(guildMembers)
    wipe(firstNames)
    wipe(onlineMembers)
    if IsInGuild() then
        local myRealm = MyRealm():lower()
        local me = MyCanonName()
        for i = 1, GetNumGuildMembers() do
            local full, _, rankIndex, _, _, _, _, _, online = GetGuildRosterInfo(i)
            local key = CanonName(full)
            if key then
                rosterSample = rosterSample or full
                guildMembers[key] = rankIndex
                if IS_FOREVER then
                    -- first names are not unique there; only a first name that a single member
                    -- has may stand in for that member (if the client reports names differently)
                    local first = key:match("^([^%-]+)")
                    if firstNames[first] == nil then firstNames[first] = rankIndex else firstNames[first] = false end
                else
                    local short, realm = strsplit("-", key, 2)
                    if realm == myRealm then guildMembers[short] = rankIndex end
                end
                if online and key ~= me then onlineMembers[#onlineMembers + 1] = full end
            end
        end
    end
    self:UpdateSettings()
end

local function MemberRank(name)
    local key = CanonName(name)
    if not key then return nil end
    if guildMembers[key] then return guildMembers[key] end
    if IS_FOREVER then
        local r = firstNames[key:match("^([^%-]+)")]
        return r or nil
    end
    return guildMembers[name:lower()]
end

-- At rank `limit` or higher (lower index = higher rank); nil limit = every guild member.
-- known: the sender is already known to be a guild member (e.g. the message came over GUILD).
local function RankOK(name, limit, known)
    if not name then return false end
    local rank = MemberRank(name)
    if rank then return limit == nil or rank <= limit end
    RequestRoster() -- maybe they just joined; next message will know
    return known and limit == nil or false
end

function RS:CanShareWith(name, known) return RankOK(name, GuildSetting("shareRank"), known) end
function RS:CanAcceptFrom(name, known) return RankOK(name, GuildSetting("acceptRank"), known) end

-- Is the sender of this message a member of my guild?
--   GUILD: only guild members can send on that channel (the server makes sure)
--   WHISPER: they are on my roster, or they just announced over GUILD that they answer me
local function IsMember(sender, dist)
    if dist == "GUILD" then return true end
    if MemberRank(sender) then return true end
    local t = answerers[CanonName(sender)]
    return t ~= nil and GetTime() - t < 120
end

local function MyRank()
    local _, _, rankIndex = GetGuildInfo("player")
    return rankIndex
end

local function IsMe(sender)
    return CanonName(sender) == MyCanonName()
end

-- Is an editor stamp the name of this sender? Stamps are "Name" or, on WoW Forever,
-- "First Surname" (Red Flag Sync 1.0.1 stamped only the first name there; still accepted).
local function StampMatches(ed, sender)
    if type(ed) ~= "string" then return false end
    if IS_FOREVER then
        local first = (sender:lower():match("^%s*([^%s%-]+)"))
        local stamp = ed:lower()
        return stamp == first or CanonName(ed) == CanonName(sender)
    end
    return ed:lower() == DisplayName(sender):lower()
end

------------------------------------------------------------------------
-- Validation / merge
------------------------------------------------------------------------

local function str(v, max)
    if type(v) ~= "string" then return nil end
    return v:sub(1, max)
end

local function Sanitize(kind, e)
    if type(e) ~= "table" or type(e.id) ~= "string" or type(e.mod) ~= "number" then return nil end
    -- reject timestamps from the future (more than a day): they could never be overwritten
    if e.mod > Now() + 86400 then return nil end
    local name, realm = str(e.name, 64), str(e.realm, 64)
    if not name or name == "" or not realm then return nil end
    -- WoW Forever reports no realm, so guild entries made there have realm ""
    if realm == "" and not (IS_FOREVER and kind == "guilds") then return nil end
    local c = {
        id = e.id,
        name = name,
        realm = realm,
        note = str(e.note, MAX_NOTE) or "",
        by = str(e.by, 64),
        ed = str(e.ed, 64),
        added = type(e.added) == "number" and e.added or e.mod,
        mod = e.mod,
        del = e.del and true or nil,
    }
    if kind == "players" then
        if e.guid ~= nil then
            if not IsValidGUID(e.guid) or e.id ~= e.guid then return nil end
            c.guid = e.guid
        elseif e.id ~= NameKey(name, realm) then
            return nil
        end
        c.class = str(e.class, 20)
    elseif kind == "guilds" then
        if e.id ~= GuildKey(name, realm) then return nil end
    else
        return nil
    end
    return c
end

-- returns true if the incoming entry replaced ours
function RS:MergeEntry(kind, e)
    e = Sanitize(kind, e)
    if not e then return false end
    local d = self:GuildData(true)
    if not d then return false end
    local list = d[kind]
    local cur = list[e.id]
    if cur and (cur.mod or 0) >= e.mod then return false end
    -- someone else removed an entry I have a personal note on: keep it on my personal list
    if e.del and active(cur) and API.HasPersonalNote(kind, cur) then
        API.KeepAsPersonal(kind, cur, e.ed, "Guild")
    end
    list[e.id] = e
    return true
end

function RS:Digest()
    local count, sum = 0, 0
    local d = self:GuildData(false)
    for _, kind in ipairs({ "players", "guilds" }) do
        for _, e in pairs(d and d[kind] or {}) do
            count = count + 1
            sum = sum + (e.mod or 0)
        end
    end
    -- %d only takes 32-bit numbers in WoW; the sum of timestamps is far larger, so print it
    -- as a whole number with %.0f (exact up to 2^53, i.e. millions of entries)
    return ("%d:%.0f"):format(count, sum)
end

------------------------------------------------------------------------
-- Sending
------------------------------------------------------------------------

function RS:SendSync(msg, dist, target, prio)
    msg.v = PROTO
    msg.gk = self:CurrentGuildKey()
    Debug("send %s via %s%s", msg.t, dist, target and (" to " .. target) or "")
    self:SendCommMessage(PREFIX, self:Serialize(msg), dist, target, prio or "NORMAL")
end

-- Data-carrying messages: the whole guild channel when I share with every rank,
-- otherwise a whisper to each online member I share with.
function RS:SendToShared(msg, prio)
    if GuildSetting("shareRank") == nil then
        self:SendSync(msg, "GUILD", nil, prio)
        return
    end
    for _, name in ipairs(onlineMembers) do
        if self:CanShareWith(name) then
            self:SendSync(msg, "WHISPER", name, prio)
        end
    end
end

function RS:BroadcastEntry(kind, entry)
    if not self:SyncAllowed() then return end
    self:SendToShared({ t = "U", k = kind, e = entry })
end

function RS:RequestSync(manual)
    local ok, reason = self:SyncAllowed()
    if not ok then
        if manual then Print("Sync not possible: " .. reason) end
        return
    end
    self:SendSync({ t = "Q", d = self:Digest(), ar = GuildSetting("acceptRank") }, "GUILD")
    if manual then Print("Sync requested from online guild members.") end
end

local function FullDump()
    local d = RS:GuildData(false)
    return { t = "D", p = d and d.players or {}, g = d and d.guilds or {} }
end

------------------------------------------------------------------------
-- Receiving
------------------------------------------------------------------------

local function MergeTable(kind, t)
    local changed = 0
    if type(t) ~= "table" then return 0 end
    for _, e in pairs(t) do
        if RS:MergeEntry(kind, e) then changed = changed + 1 end
    end
    return changed
end

function RS:OnCommReceived(prefix, message, dist, sender)
    if prefix ~= PREFIX or type(sender) ~= "string" then return end
    if issecretvalue and (issecretvalue(sender) or issecretvalue(message)) then return end
    if IsMe(sender) then return end
    if dist ~= "GUILD" and dist ~= "WHISPER" then return end
    if not self:SyncAllowed() then return end

    local ok, msg = self:Deserialize(message)
    if not ok or type(msg) ~= "table" then return Debug("%s: unreadable message", sender) end
    if msg.v ~= PROTO then return Debug("%s: other protocol version (%s)", sender, tostring(msg.v)) end
    if not SameGuild(msg.gk, self:CurrentGuildKey()) then
        return Debug("%s: other guild (%s)", sender, tostring(msg.gk))
    end
    -- whatever the message, the sender must be in my guild right now
    if not IsMember(sender, dist) then
        RequestRoster()
        return Debug("%s: %s dropped - not found in the guild roster", sender, tostring(msg.t))
    end
    local viaGuild = dist == "GUILD"
    Debug("got %s from %s via %s", tostring(msg.t), sender, dist)

    -- receiver-side check: data is only taken from ranks I accept changes from
    if (msg.t == "U" or msg.t == "D" or msg.t == "B") and not self:CanAcceptFrom(sender, true) then
        return Debug("%s: %s dropped - rank below \"Accept changes from\"", sender, msg.t)
    end

    if msg.t == "U" then
        if msg.k ~= "players" and msg.k ~= "guilds" then return end
        -- a direct update must be authored by the one sending it
        if type(msg.e) ~= "table" or not StampMatches(msg.e.ed, sender) then
            return Debug("%s: update dropped - editor stamp %s", sender, tostring(type(msg.e) == "table" and msg.e.ed))
        end
        if self:MergeEntry(msg.k, msg.e) then API.Refresh() end

    elseif msg.t == "Q" then
        if not viaGuild then return end
        if msg.d == self:Digest() then return Debug("%s asked for a sync - lists already equal", sender) end
        -- only answer people I share with, and only if they'd accept data from my rank
        if not self:CanShareWith(sender, true) then
            return Debug("not answering %s - rank below \"Share my list with\"", sender)
        end
        if type(msg.ar) == "number" and (MyRank() or 99) > msg.ar then
            return Debug("not answering %s - they don't accept changes from my rank", sender)
        end
        pendingAnswers[sender] = true
        C_Timer.After(1 + math.random() * 4, function()
            if not pendingAnswers[sender] then return end
            pendingAnswers[sender] = nil
            -- sender-side check, re-done right before data leaves this client
            if not RS:SyncAllowed() or not RS:CanShareWith(sender, true) then return end
            RS:SendSync({ t = "C", r = sender }, "GUILD")
            RS:SendSync(FullDump(), "WHISPER", sender, "BULK")
        end)

    elseif msg.t == "C" then
        if not viaGuild or type(msg.r) ~= "string" then return end
        pendingAnswers[msg.r] = nil
        -- someone answers my request: their dump arrives by whisper, accept it from them
        if IsMe(msg.r) then answerers[CanonName(sender)] = GetTime() end

    elseif msg.t == "D" then
        if dist ~= "WHISPER" then return end
        local p, g = type(msg.p) == "table" and msg.p or {}, type(msg.g) == "table" and msg.g or {}
        local changed = MergeTable("players", p) + MergeTable("guilds", g)

        -- send back what we have that the dump lacked or had older
        local d = self:GuildData(true)
        local back, any = { t = "B", p = {}, g = {} }, false
        for kind, theirs in pairs({ players = p, guilds = g }) do
            local out = kind == "players" and back.p or back.g
            for id, e in pairs(d and d[kind] or {}) do
                local t = theirs[id]
                if type(t) ~= "table" or (t.mod or 0) < (e.mod or 0) then
                    out[id] = e
                    any = true
                end
            end
        end
        if any then self:SendToShared(back, "BULK") end

        if d then d.lastSync = Now() end
        if changed > 0 then
            Print(("Sync from %s: %d change(s)."):format(DisplayName(sender), changed))
        end
        API.Refresh()
        self:UpdateSettings()

    elseif msg.t == "B" then
        local changed = MergeTable("players", msg.p) + MergeTable("guilds", msg.g)
        if changed > 0 then API.Refresh() end
    end
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

-- First start: take over the guild lists older Red Flag versions kept in their own database.
function RS:ImportLegacy()
    local g = self.db.global
    if g.imported then return end
    local lists, chars = API.LegacyData()
    if type(lists) == "table" then
        for key, d in pairs(lists) do
            if type(d) == "table" then
                local mine = g.guildLists[key] or { players = {}, guilds = {} }
                for _, kind in ipairs({ "players", "guilds" }) do
                    mine[kind] = mine[kind] or {}
                    for id, e in pairs(type(d[kind]) == "table" and d[kind] or {}) do
                        if mine[kind][id] == nil and type(e) == "table" then mine[kind][id] = CopyTable(e) end
                    end
                end
                if mine.shareRank == nil then mine.shareRank = d.shareRank end
                if mine.acceptRank == nil then mine.acceptRank = d.acceptRank end
                mine.lastSync = mine.lastSync or d.lastSync
                g.guildLists[key] = mine
            end
        end
    end
    if type(chars) == "table" then
        for k, v in pairs(chars) do
            if g.characters[k] == nil then g.characters[k] = v end
        end
    end
    g.imported = true
end

-- WoW Forever: fix data written before surnames were understood (runs once).
--   * characters were tracked by first name only, so several characters shared one record
--   * players typed in as "First Surname" were stored with that whole text as name
function RS:FixForeverNames()
    local g = self.db.global
    if not IS_FOREVER or g.foreverNames then return end
    local suffix = "-" .. MyRealm()
    for k in pairs(g.characters) do
        if k:sub(-#suffix) == suffix then g.characters[k] = nil end
    end
    local now = Now()
    for _, d in pairs(g.guildLists) do
        local t = type(d) == "table" and d.players
        if type(t) == "table" then
            local fixes = {}
            for id, e in pairs(t) do
                if type(e) == "table" and active(e) and not e.guid and type(e.name) == "string"
                    and e.name:find("[%s%-]") then
                    fixes[id] = e
                end
            end
            for oldId, e in pairs(fixes) do
                local first, surname = e.name:match("^%s*([^%s%-]+)[%s%-]+([^%s%-]+)")
                if first then
                    first = first:sub(1, 1):upper() .. first:sub(2):lower()
                    surname = surname:sub(1, 1):upper() .. surname:sub(2):lower()
                    local newId = NameKey(first, surname)
                    if not active(t[newId]) then
                        local n = CopyTable(e)
                        n.id, n.name, n.realm, n.mod = newId, first, surname, math.max(now, (e.mod or 0) + 1)
                        t[newId] = n
                    end
                    -- the old entry becomes a removal so other members drop it too
                    e.del, e.note, e.mod = true, "", math.max(now, (e.mod or 0) + 1)
                end
            end
        end
    end
    g.foreverNames = true
end

function RS:OnInitialize()
    self.db = LibStub("AceDB-3.0"):New("RedFlagSyncDB", defaults, true)
    self:ImportLegacy()
    self:FixForeverNames()
    self:PurgeTombstones()
    API.RegisterListProvider(provider)
    self:RegisterChatCommand("rfs", "SlashCommand")
end

function RS:OnEnable()
    self:RegisterComm(PREFIX, "OnCommReceived")
    self:RegisterEvent("GUILD_ROSTER_UPDATE", "RebuildGuildMembers")
    self:RegisterEvent("PLAYER_GUILD_UPDATE", function()
        lastRosterRequest = 0
        RequestRoster()
        API.Refresh() -- joined/left a guild: a different guild list applies
        RS:UpdateSettings()
        RS:ScheduleGuildCheck(3) -- remember which guild this character is in
    end)
    RequestRoster()
    self:ScheduleGuildCheck(15)
    C_Timer.After(15, function() RS:RequestSync(false) end)
    -- safety net: compare lists with online members every 10 minutes (members only answer
    -- when the lists differ, so this costs one tiny guild message)
    C_Timer.NewTicker(600, function() RS:RequestSync(false) end)
end

function RS:PrintStatus()
    local ok, reason = self:SyncAllowed()
    local d = self:GuildData(false)
    local n = 0
    for _ in pairs(guildMembers) do n = n + 1 end
    Print("Sync: " .. (ok and "active" or reason))
    Print("Guild key: " .. tostring(self:CurrentGuildKey()) .. "   my name: " .. tostring(MyCanonName()))
    Print(("Roster: %d names, %d online (example: %s)"):format(n, #onlineMembers, tostring(rosterSample)))
    Print("List digest: " .. self:Digest() .. "   last full sync: "
        .. (d and d.lastSync and date("%Y-%m-%d %H:%M", d.lastSync) or "never"))
end

function RS:SlashCommand(input)
    local cmd = ((input or ""):match("^%s*(%S*)") or ""):lower()
    if cmd == "sync" then
        self:RequestSync(true)
    elseif cmd == "status" then
        self:PrintStatus()
    elseif cmd == "debug" then
        self.debug = not self.debug
        Print("Sync debug messages " .. (self.debug and "on (until /reload)." or "off."))
    elseif cmd == "list" then
        API.ShowList("guild", "players")
    else
        self:ToggleSettings()
    end
end
