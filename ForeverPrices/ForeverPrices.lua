-- ForeverPrices: AH / Neutral AH / Black Market prices for WoW: Forever (Interface 16001)
-- Usage: /fp  (help)

local ADDON = ...

----------------------------------------------------------------------
-- Settings
----------------------------------------------------------------------
-- Auction house cut taken from a sale (faction AH 5%, neutral goblin AH 15%).
local CUT = { Faction = 0.05, Neutral = 0.15 }

-- Subzones that host a neutral auction house (English + a few localized names).
local NEUTRAL_ZONES = {
    ["Gadgetzan"] = true, ["Booty Bay"] = true, ["Everlook"] = true,
    ["Beutebucht"] = true, ["Ewige Warte"] = true,          -- deDE
    ["Baie-du-Butin"] = true, ["Long-guet"] = true,         -- frFR
    ["Bahía del Botín"] = true, ["Vista Eterna"] = true,    -- esES
}

-- Deposit as a fraction of the item's vendor SELL price, per duration (1=2h, 2=8h, 3=24h).
-- Classic rule (faction 5/20/60%, neutral 5x that). Only used as an estimate when you are
-- not standing at that auction house; at the AH the game's own deposit calculation is used.
local DEPOSIT_RATE = { Faction = { 0.05, 0.20, 0.60 }, Neutral = { 0.25, 1.00, 3.00 } }
local DUR_LABEL = { "2h", "8h", "24h" }
local DUR_HOURS = { 2, 8, 24 }
local BULK = 20

local FULL_SCAN_COOLDOWN = 15 * 60   -- Blizzard allows one full (replicate) scan per ~15 min
local MAX_DEAL_ROWS = 200

local LABEL = { Faction = "Faction AH", Neutral = "Neutral AH", BMAH = "Black Market" }

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local DB, realmDB
local StatsTooltip -- lifetime per-item stats in the tooltip (defined with the trade log)
local floor, max, min, format = math.floor, math.max, math.min, string.format

local GetItemInfoInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemNameByID = (C_Item and C_Item.GetItemNameByID) or function(id) return (GetItemInfo(id)) end

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffForeverPrices|r: " .. tostring(msg))
end

-- Repeating update while the AH window is open. Errors are caught and the first one is shown in chat
-- (WoW hides addon errors by default, which made failures invisible).
local reportedErrors = {}
local function AHTicker(interval, label, fn)
    C_Timer.NewTicker(interval, function()
        if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
        local ok, err = pcall(fn)
        if not ok and not reportedErrors[label] then
            reportedErrors[label] = true
            if DB then
                DB.errorLog = DB.errorLog or {}
                table.insert(DB.errorLog, date("%Y-%m-%d %H:%M:%S") .. " " .. label .. ": " .. tostring(err))
                while #DB.errorLog > 20 do table.remove(DB.errorLog, 1) end
            end
            Print(format("|cffff5050%s stopped with an error:|r %s", label, tostring(err)))
        end
    end)
end

-- Lua errors from this addon anywhere (events, tooltips, timers) are written to ForeverPricesDB.errorLog
-- with where they happened and how often, so they can be read from the saved data - the game itself only
-- shows "your AddOns are experiencing a large number of errors". The game's own handling still runs.
if geterrorhandler and seterrorhandler then
    local prev = geterrorhandler()
    local seen = {}
    seterrorhandler(function(msg, ...)
        local ok = pcall(function()
            local m = tostring(msg)
            local stack = debugstack and debugstack(3, 6, 0) or ""
            if m:find("ForeverPrices") or stack:find("ForeverPrices") then
                local key = m:sub(1, 200)
                local log = ForeverPricesDB and ForeverPricesDB.errorLog
                if ForeverPricesDB and not log then log = {} ForeverPricesDB.errorLog = log end
                if log then
                    local e = seen[key]
                    if e then
                        e.n = e.n + 1
                        e.last = date("%H:%M:%S")
                    else
                        e = { t = date("%Y-%m-%d %H:%M:%S"), msg = key, stack = stack:gsub("Interface/AddOns/", ""):sub(1, 600), n = 1 }
                        seen[key] = e
                        table.insert(log, e)
                        while #log > 20 do table.remove(log, 1) end
                    end
                end
            end
        end)
        if prev then return prev(msg, ...) end
    end)
end

-- gold/silver/copper with the game's coin icons (sized to the text around them)
local MONEY_ICON = {
    g = "|TInterface\\MoneyFrame\\UI-GoldIcon:0:0:2:0|t",
    s = "|TInterface\\MoneyFrame\\UI-SilverIcon:0:0:2:0|t",
    c = "|TInterface\\MoneyFrame\\UI-CopperIcon:0:0:2:0|t",
}
local function Money(c)
    if not c then return "?" end
    c = floor(c + 0.5)
    local g, s, cp = floor(c / 10000), floor((c % 10000) / 100), c % 100
    local out = {}
    if g > 0 then
        local gs = BreakUpLargeNumbers and BreakUpLargeNumbers(g) or tostring(g)
        out[#out + 1] = gs .. MONEY_ICON.g -- numbers keep the colour of the text around them
    end
    if s > 0 then out[#out + 1] = s .. MONEY_ICON.s end
    if cp > 0 or #out == 0 then out[#out + 1] = cp .. MONEY_ICON.c end
    return table.concat(out, " ")
end

local function Ago(t)
    if not t then return "never" end
    local d = time() - t
    if d < 60 then return "just now" end
    if d < 3600 then return floor(d / 60) .. "m ago" end
    if d < 86400 then return format("%.1fh ago", d / 3600) end
    return format("%.1fd ago", d / 86400)
end

-- Item name, or a placeholder while the game loads it (the window fills it in when it arrives).
local function ItemName(id)
    local n = GetItemNameByID(id)
    if n == "" then n = nil end
    if n then
        if DB then DB.names[id] = n end -- remember, so it shows instantly next time
        return n
    end
    n = DB and DB.names[id]
    if n and n ~= "" then return n end
    if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
    return "|cff888888loading...|r"
end

-- Item quality: 0 grey, 1 white, 2 green, 3 blue, 4 epic, 5 legendary. Cached forever once known.
local QUALITY_BY_NAME = { grey = 0, gray = 0, poor = 0, white = 1, common = 1, green = 2, uncommon = 2,
                          blue = 3, rare = 3, epic = 4, purple = 4, legendary = 5, orange = 5 }
local QUALITY_LABEL = { [0] = "grey", [1] = "white", [2] = "green", [3] = "blue", [4] = "epic", [5] = "legendary" }
local qualityPending = false -- some qualities were still loading when a list was built

local function ItemQuality(id)
    local q = DB.quality[id]
    if q then return q end
    if C_Item and C_Item.GetItemQualityByID then q = C_Item.GetItemQualityByID(id) end
    if not q then q = select(3, GetItemInfo(id)) end
    if q then
        DB.quality[id] = q
        return q
    end
    if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
    qualityPending = true
end

-- True when the higher price is more than the trusted spread for this item's quality
-- (e.g. a green at 5s on one AH and 100g on the other). Unknown quality counts as white until it loads.
-- highEntry (optional): the market entry of the higher price. A price backed by real depth
-- (several listings near it) is a real price, not one odd listing - e.g. Empty Vial 3c at the vendor
-- and 44c on the AH with 1,500 listed.
local function IsOutlier(id, low, high, highEntry)
    if not low or not high or low <= 0 or high <= low then return false end
    local cap = DB.settings.maxRatio[ItemQuality(id) or 1]
    if not (cap ~= nil and cap > 0 and (high / low) > cap) then return false end
    local e = highEntry
    if e and ((e.qn and e.qn >= 3) or (not e.qn and (e.q or 0) >= 10)) then return false end
    return true
end

-- Gear and other single items don't stack, so "per 20" makes no sense for them.
local function Stackable(id)
    local stack = select(8, GetItemInfo(id))
    return stack == nil or stack > 1
end

-- Minimum profit per flip (DB.settings.minFlip, copper; 0 = off), the same everywhere: a flip counts by
-- its whole profit - each x how many you'd do at once: a stackable up to a batch (DB.settings.flipBatch,
-- 4 unless set: 20s needs 5s each; no more than are there to get), one of anything else. A 15s sword
-- doesn't make 20s. (Farms count by 20 kills - the farm list's own unit.)
-- (one table: the main chunk is at Lua's 200-local limit)
local Flip = { below = 0 } -- below: how many the last list left out for being under the minimum
function Flip.Batch() return max(1, floor(DB.settings and DB.settings.flipBatch or 4)) end
function Flip.Qty(id, avail)
    if not Stackable(id) then return 1 end
    local b = Flip.Batch()
    return max(1, min(b, avail or b))
end
function Flip.OK(id, each, avail)
    local total = (each or 0) * Flip.Qty(id, avail)
    local m = DB.settings and DB.settings.minFlip or 0
    return m <= 0 or total >= m, total
end

local function ColorName(id)
    local name = ItemName(id)
    local q = DB.quality[id] or ItemQuality(id)
    local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
    if c and c.hex then return c.hex .. name .. "|r" end
    return name
end

local function FactionKey()
    return UnitFactionGroup("player") or "Faction"
end

-- Market table for: "Faction" (player's faction), "Neutral", "BMAH"
local function Market(kind)
    local key = (kind == "Faction") and FactionKey() or kind
    realmDB[key] = realmDB[key] or { items = {}, scan = nil }
    return realmDB[key]
end

-- Which auction house is open? Goblin auctioneers (Booty Bay, Gadgetzan, Everlook) belong to no faction,
-- city auctioneers are Horde or Alliance. The zone name is only a fallback (it can fail inside buildings).
local function DetectAHKind()
    local o = DB.settings.ahOverride
    local kind, how
    local npc = UnitExists("npc") and UnitName("npc")
    local npcFaction = npc and UnitFactionGroup("npc")
    local zoneNeutral = false
    for _, z in ipairs({ GetSubZoneText(), GetMinimapZoneText(), GetZoneText(), GetRealZoneText() }) do
        if z and NEUTRAL_ZONES[z] then zoneNeutral = true end
    end
    if o == "faction" then kind, how = "Faction", "override"
    elseif o == "neutral" then kind, how = "Neutral", "override"
    elseif npc and (npcFaction == "Horde" or npcFaction == "Alliance") then kind, how = "Faction", "auctioneer"
    elseif npc then kind, how = "Neutral", "auctioneer"
    else kind, how = zoneNeutral and "Neutral" or "Faction", "zone" end
    DB.lastAH = { kind = kind, how = how, npc = npc, npcFaction = npcFaction, zoneNeutral = zoneNeutral,
                  zone = GetZoneText(), subzone = GetSubZoneText(), t = time() }
    return kind, npc
end

----------------------------------------------------------------------
-- Price history: today's lowest + a smoothed typical price per item and AH.
-- Kept apart from scan results, so a new scan doesn't wipe it.
----------------------------------------------------------------------
----------------------------------------------------------------------
-- Market flow: how many of each item sell per hour on each AH, learned from scan to scan.
-- Between two scans, listings at or near the old lowest price that are gone were mostly bought
-- (buyers take the cheapest first; expired/cancelled ones vanish at any price). Each scan nudges
-- the estimate (more for longer gaps), so it keeps following a changing market.
-- Limits: a new posting at the same moment hides a sale (estimate runs low); expiries can look like sales.
----------------------------------------------------------------------
local Flow = {}
do
    local HALF = 12 -- hours: an observation over 12 h moves the estimate ~63% of the way

    -- Price levels of one item's listings from a full scan, kept with the item until the next scan:
    -- cheapest first (at most 16 levels, plus how many are listed above them). Each level remembers
    -- since when it has been there without new postings, so an expiry can be told from a purchase.
    local MAXLV = 16
    function Flow.ParseLevels(d)
        local out, rest = {}, 0
        if type(d) ~= "string" then return out, rest end
        for part in d:gmatch("[^,]+") do
            local p, c, t = part:match("^(%x+):(%x+):(%x+)$")
            if p then
                out[#out + 1] = { p = tonumber(p, 16), c = tonumber(c, 16), t = tonumber(t, 16) * 60 }
            else
                local r = part:match("^r:(%x+)$")
                if r then rest = tonumber(r, 16) end
            end
        end
        return out, rest
    end

    -- ls: { unit price, count, unit price, count, ... } of every listing; oldD: the item's levels last scan
    function Flow.Levels(ls, oldD, now)
        local byP = {}
        for k = 1, #ls, 2 do
            local p = floor(ls[k] + 0.5)
            byP[p] = (byP[p] or 0) + ls[k + 1]
        end
        local ps = {}
        for p in pairs(byP) do ps[#ps + 1] = p end
        table.sort(ps)
        local oldAt = {}
        for _, l in ipairs((Flow.ParseLevels(oldD))) do oldAt[l.p] = l end
        local out, rest = {}, 0
        for i, p in ipairs(ps) do
            local c = byP[p]
            if i <= MAXLV then
                local o = oldAt[p]
                local t = (o and c <= o.c) and o.t or now -- new postings at this price: its clock restarts
                out[#out + 1] = format("%x:%x:%x", p, c, floor(t / 60))
            else
                rest = rest + c
            end
        end
        if rest > 0 then out[#out + 1] = format("r:%x", rest) end
        return table.concat(out, ",")
    end

    -- What happened to the listings that vanished between two full scans of one item:
    --   bought:  buyers take the cheapest first, so what vanished from the bottom up (minus the share
    --            that expires anyway, measured on the higher-priced listings of this scan pair)
    --   expired: what vanished while cheaper listings stayed, or a level that sat ~a day unchanged and
    --            then vanished whole (auctions last at most 24 h)
    -- Returns bought, vanished, average price paid, expired estimate, (upper vanished, upper listed).
    local AGED = 20 * 3600
    function Flow.Classify(oldD, newD, now, expFrac, oldT)
        local old = Flow.ParseLevels(oldD)
        local newAt, oldC = {}, {}
        for _, l in ipairs(old) do oldC[l.p] = l.c end
        -- listings posted since the last scan (a new price, or more at a price than before), cheapest first
        local fresh = {}
        for _, l in ipairs((Flow.ParseLevels(newD))) do
            newAt[l.p] = l.c
            local add = l.c - (oldC[l.p] or 0)
            if add > 0 and l.t >= now - 120 then fresh[#fresh + 1] = { p = l.p, n = add } end
        end
        local fi, freshAvail, relisted = 1, 0, 0
        local frontier = true
        local bottomVan, bottomOld, paid, upVan, upOld, aged, vanished = 0, 0, 0, 0, 0, 0, 0
        -- how long the bought ones had been up: bought some time between the two scans (the middle, on
        -- average), listed since their level's clock started
        local mid, ageSum = oldT and (oldT + now) / 2 or now, 0
        for _, l in ipairs(old) do
            local left = newAt[l.p] or 0
            local van = max(0, l.c - left)
            vanished = vanished + van
            if van > 0 and left == 0 and now - l.t >= AGED then
                aged = aged + van -- sat there about a day unchanged, then gone: expired
            elseif frontier then
                -- a listing posted since, at this price or cheaper, is still there: a buyer would have taken
                -- that one first, so these weren't bought - they expired or were cancelled (and usually
                -- reposted: the expire-repost loop that looks like sales but isn't)
                while fresh[fi] and fresh[fi].p <= l.p do freshAvail = freshAvail + fresh[fi].n fi = fi + 1 end
                local re = min(van, freshAvail)
                freshAvail, relisted, van = freshAvail - re, relisted + re, van - re
                bottomVan, bottomOld, paid = bottomVan + van, bottomOld + l.c - re, paid + van * l.p
                ageSum = ageSum + van * max(60, mid - l.t)
                if left > 0 then frontier = false end -- buyers stopped here (some of this level is still up)
            else
                upVan, upOld = upVan + van, upOld + l.c -- cheaper ones were still there: not bought
            end
        end
        -- the higher-priced listings show how much expires/gets cancelled in this time anyway
        local frac = (upOld >= 5) and (upVan / upOld) or expFrac or 0.1
        local expiredLow = min(bottomVan, bottomOld * frac)
        local bought = max(0, bottomVan - expiredLow)
        local price = bottomVan > 0 and (paid / bottomVan) or nil
        return bought, vanished, price, aged + upVan + expiredLow + relisted, upVan, upOld, (oldT and bottomVan > 0) and (ageSum / bottomVan) or nil, relisted
    end

    -- old/new: item tables of two scans of the same AH. full: true when both are full scans with
    -- price levels (then purchases and expiries are told apart); otherwise only totals are known.
    function Flow.Observe(m, old, new, now, full)
        if type(old) ~= "table" then return end
        m.vel = m.vel or {}
        local soldMap = {}
        local upV, upO = 0, 0
        for id, o in pairs(old) do
            local dt = (now - (o.t or now)) / 3600
            if o.q and o.q > 0 and o.p and dt >= 0.05 and dt <= 72 then
                local n = new[id]
                local v = m.vel[id]
                local bought, vanished, price, weight
                local learned -- from comparing this full scan with the last full scan
                local classified = false
                local boughtAge, boughtN -- how long the bought listings had been up (full scans)
                local relistF -- share of what vanished that was reposted cheaper (expired/cancelled, not sold)
                if full and o.d and (n and n.d or not n) then
                    classified = true
                    local b, van, pr, _, uv, uo, age, re = Flow.Classify(o.d, n and n.d or "", now, m.expFrac, o.t)
                    if age and b >= 0.5 then boughtAge, boughtN = age, b end
                    if van > 0 then relistF = (re or 0) / van end
                    upV, upO = upV + (uv or 0), upO + (uo or 0)
                    if van > 0 then
                        local f = b / van
                        v = v or m.vel[id]
                        if v then v.bf = v.bf and (v.bf * 0.7 + f * 0.3) or f end
                        learned = f
                    end
                    if (o.dT or o.t) == o.t then
                        bought, vanished, price, weight = b, van, pr, 1 -- the scan before was full too
                    else
                        -- quick scans in between already counted the flow; only the price paid is new
                        if b >= 0.5 and pr and v then
                            Flow.NotePaid(v, pr, b, now)
                            v.bu, v.bn, v.bt = (v.bu or 0) + b, (v.bn or 0) + 1, now
                        end
                    end
                end
                if not bought then
                    -- totals only (quick scans): the drop in what's listed, times the share of vanished
                    -- listings this item's full scans showed were really bought (unknown: half)
                    local drop = max(0, o.q - (n and n.q or 0))
                    local bf = v and v.bf or 0.5
                    if n and n.p < o.p then bf = bf * 0.5 end -- undercut meanwhile: less likely bought
                    bought, vanished, price = drop * bf, drop, (drop > 0) and o.p or nil
                    -- totals can't tell a purchase from an expiry: no evidence of what buyers pay
                    weight = 0
                end
                soldMap[id] = bought
                local rate = bought / dt
                if not v then
                    v = { r = rate, n = 1, t = now, h = dt, bu = 0, bn = 0, bf = learned }
                    m.vel[id] = v
                else
                    local a = 1 - math.exp(-dt / HALF)
                    v.r = v.r * (1 - a) + rate * a
                    v.n, v.t, v.h = (v.n or 0) + 1, now, (v.h or 0) + dt
                end
                if classified then v.fn = (v.fn or 0) + 1 end -- full-scan comparisons seen
                if relistF then v.rf = v.rf and (v.rf * 0.7 + relistF * 0.3) or relistF end
                if boughtAge then
                    -- average time from listing to sale on this AH, weighted towards recent purchases
                    local w = min(0.5, boughtN / ((v.su or 0) + boughtN))
                    v.st = v.st and (v.st * (1 - w) + boughtAge * w) or boughtAge
                    v.su, v.sn = (v.su or 0) + boughtN, (v.sn or 0) + 1
                end
                if learned == nil and vanished > 0 and weight == 1 then
                    local f = bought / vanished
                    v.bf = v.bf and (v.bf * 0.7 + f * 0.3) or f -- share of vanished listings that were bought
                end
                if bought >= 0.5 and price and weight > 0 then
                    -- the price buyers actually paid, weighted towards recent purchases
                    Flow.NotePaid(v, price, bought * weight, now)
                    v.bu = (v.bu or 0) + bought * weight
                    v.bn = (v.bn or 0) + 1
                    v.bt = now
                end
            end
        end
        -- market-wide expiry share, for items with too few higher-priced listings to measure their own
        if upO >= 50 then
            local f = upV / upO
            m.expFrac = m.expFrac and (m.expFrac * 0.7 + f * 0.3) or f
        end
        return soldMap
    end

    -- Demand evidence for selling an item on an AH (from full scans): price buyers paid (nil = no
    -- purchase seen), units bought seen, comparisons with a purchase, full-scan comparisons in total.
    -- The price buyers pay, as an average that follows the market: each purchase seen counts by how
    -- recent it is (half its weight after ~8 hours, about an eighth after a day). It used to weigh every
    -- purchase ever seen alike, so a busy item's price barely moved when the market did (Light Feather
    -- counted at 5s while it sold at 8s). No one batch moves it more than halfway.
    function Flow.NotePaid(v, price, qty, now)
        if not v.rp then v.rp, v.bw = price, qty return end
        -- (an item from before this kept only a lifetime count: it starts from at most 100 purchases' weight)
        local bw = (v.bw or min(v.bu or 0, 100)) * math.exp(-max(0, now - (v.bt or now)) / 43200)
        local w = min(0.5, qty / (bw + qty))
        v.rp = v.rp * (1 - w) + price * w
        v.bw = bw + qty
    end

    function Flow.Paid(kind, id)
        local m = Market(kind)
        local v = m.vel and m.vel[id]
        if not v then return nil, 0, 0, 0 end
        return v.rp, v.bu or 0, v.bn or 0, v.fn or 0
    end

    -- sold per hour (estimate), number of scan pairs it's based on, hours observed
    function Flow.Rate(kind, id)
        local m = Market(kind)
        local v = m.vel and m.vel[id]
        if not v then return nil end
        return v.r, v.n or 0, v.h or 0
    end

    -- chance that a Poisson(lambda) number of buyers reaches `need`
    local function Tail(lambda, need)
        if need <= 0 then return 1 end
        if lambda <= 0 then return 0 end
        if lambda > 60 then
            local z = (need - 0.5 - lambda) / math.sqrt(lambda)
            -- normal approximation; erf via Abramowitz-Stegun
            local t = 1 / (1 + 0.3275911 * math.abs(z) / math.sqrt(2))
            local y = 1 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t
                * math.exp(-z * z / 2)
            local cdf = (z >= 0) and (0.5 * (1 + y)) or (0.5 * (1 - y))
            return 1 - cdf
        end
        local term, cdf = math.exp(-lambda), 0
        for k = 0, need - 1 do
            cdf = cdf + term
            term = term * lambda / (k + 1)
        end
        return max(0, 1 - cdf)
    end

    -- chance to sell qty at `price` within `hours` on that AH: buyers first take what's cheaper than yours
    function Flow.Chance(kind, id, qty, price, hours)
        local r, n = Flow.Rate(kind, id)
        if not r or n < 2 then return nil end
        local e = Market(kind).items[id]
        local ahead = 0
        if e and price and price > e.p then
            ahead = (price <= e.p * 1.05) and (e.qn or e.q or 0) or (e.q or 0)
        end
        return Tail(r * hours, ahead + (qty or 1)), Tail(r * hours, ahead + 1), n
    end

    -- average time from listing to sale on that AH (seconds), learned from full scans: secs, purchases seen
    function Flow.SaleTime(kind, id)
        local m = Market(kind)
        local v = m.vel and m.vel[id]
        if not v or not v.st then return nil end
        return v.st, v.su or 0
    end

    -- "~12/day (5 scans)" for display
    function Flow.Text(kind, id)
        local r, n = Flow.Rate(kind, id)
        if not r then return nil end
        local day = r * 24
        local s = day >= 10 and format("~%d/day", floor(day + 0.5)) or (day >= 1 and format("~%.1f/day", day) or (day > 0 and "<1/day" or "none seen"))
        local v = Market(kind).vel[id]
        local extra = (v and v.bf and v.n and v.n >= 2) and format(", %d%% of vanished listings bought", floor(v.bf * 100 + 0.5)) or ""
        if v and v.rf and v.rf >= 0.25 and (v.fn or 0) >= 2 then
            extra = extra .. format(", |cffff8080%d%% were reposts|r", floor(v.rf * 100 + 0.5))
        end
        return s .. format(" |cff888888(%d scan%s%s)|r", n, n == 1 and "" or "s", extra)
    end
end

----------------------------------------------------------------------
-- Price series: every scan adds a point per item (time, lowest price, listed, sold since the
-- previous point), like a stock chart. Stored compactly as text ("t:p:q:s;..." in hex, t in
-- minutes), the newest KEEP points per item and AH. A point equal to the one before (same price
-- and count, nothing sold) is skipped unless 6 h have passed, so quiet items take little room.
----------------------------------------------------------------------
local Series = {}
local Chart = {} -- price chart window (filled in further down)
local MinimapButton = {} -- the button on the minimap's edge (filled in further down)
local Drops = {} -- mob drop chances, value per kill, farm list (filled in further down)
local BagValue = {} -- inventory value + profit/loss outlines in the bags (filled in further down)
local Undercut = {} -- "you've been undercut" alerts (filled in further down)
local Sync = { merged = {} } -- cloud sync, in-game side (filled in further down)
local Queue = {} -- AH queue: bulk buys and cancels, one step per click/key/wheel tick (filled in further down)
do
    local KEEP = 30
    local PAT = "^(%x+):(%x+):(%x+):(%x+)$"

    function Series.Add(m, id, t, p, q, sold)
        if not p or p <= 0 then return end
        m.ser = m.ser or {}
        p, q, sold = floor(p + 0.5), floor((q or 0) + 0.5), floor((sold or 0) + 0.5)
        local tm = floor(t / 60)
        local pt = format("%x:%x:%x:%x", tm, p, q, sold)
        local str = m.ser[id]
        if not str or str == "" then m.ser[id] = pt return end
        local last = str:match("([^;]+)$")
        local lt, lp, lq
        if last then lt, lp, lq = last:match(PAT) end
        if lt then
            lt, lp, lq = tonumber(lt, 16), tonumber(lp, 16), tonumber(lq, 16)
            if tm <= lt then return end -- same minute (e.g. two scans at once)
            if lp == p and lq == q and sold == 0 and tm - lt < 360 then return end
        end
        str = str .. ";" .. pt
        local _, n = str:gsub(";", "")
        n = n + 1
        local keep = (DB and DB.favs and DB.favs[id]) and 150 or KEEP -- favourites keep a longer history
        while n > keep do
            str = str:sub((str:find(";", 1, true) or 0) + 1)
            n = n - 1
        end
        m.ser[id] = str
    end

    -- two stored series of the same item (from two PCs) as one: every point by time, newest KEEP
    -- when the item's last point was recorded (nil: none)
    function Series.LastTime(m, id)
        local str = m.ser and m.ser[id]
        local last = str and str:match("([^;]+)$")
        local tm = last and last:match("^(%x+):")
        return tm and tonumber(tm, 16) * 60 or nil
    end

    function Series.MergeStr(a, b)
        if not a or a == "" then return b end
        if not b or b == "" or a == b then return a end
        local byT = {}
        for _, str in ipairs({ a, b }) do
            for pt in str:gmatch("[^;]+") do
                local t = pt:match("^(%x+):")
                if t then byT[tonumber(t, 16)] = pt end
            end
        end
        local ts = {}
        for t in pairs(byT) do ts[#ts + 1] = t end
        table.sort(ts)
        local out = {}
        for i = max(1, #ts - KEEP + 1), #ts do out[#out + 1] = byT[ts[i]] end
        return table.concat(out, ";")
    end

    -- all points of an item on one AH, oldest first: { {t=, p=, q=, s=}, ... }
    function Series.Get(kind, id)
        local m = Market(kind)
        local str = m.ser and m.ser[id]
        local out = {}
        if not str then return out end
        for pt in str:gmatch("[^;]+") do
            local t, p, q, sd = pt:match(PAT)
            if t then
                out[#out + 1] = { t = tonumber(t, 16) * 60, p = tonumber(p, 16), q = tonumber(q, 16), s = tonumber(sd, 16) }
            end
        end
        return out
    end

    -- after a scan: one point per item seen, plus a point for items that sold out (q = 0, old price)
    function Series.Record(m, old, new, now, soldMap)
        soldMap = soldMap or {}
        for id, e in pairs(new) do
            Series.Add(m, id, now, e.p, e.q, soldMap[id])
        end
        if type(old) == "table" then
            for id, o in pairs(old) do
                if not new[id] and o.p and (soldMap[id] or 0) > 0 then Series.Add(m, id, now, o.p, 0, soldMap[id]) end
            end
        end
    end

    -- The latest scan compared to the one before it, for one item on one AH:
    -- sold, price before, price now, hours between the scans. nil when there's nothing to compare.
    function Series.SinceLast(kind, id)
        local m = Market(kind)
        if not m.scan or not m.prevScan then return nil end
        local pts = Series.Get(kind, id)
        local last = pts[#pts]
        if not last then return nil end
        local hours = (m.scan - m.prevScan) / 3600
        if last.t >= m.scan - 120 then
            local prev = pts[#pts - 1]
            if not prev then return nil end
            return last.s or 0, prev.p, (last.q > 0) and last.p or nil, hours, last.q, prev.q
        end
        -- nothing changed in the latest scan (point skipped), or not listed then
        local e = m.items and m.items[id]
        if e and e.t and e.t >= m.scan - 120 then return 0, e.p, e.p, hours, e.q, e.q end
        return nil
    end

    -- "since last scan (3h): 12 sold, 2s10 -> 2s42 (+15%)"
    function Series.SinceText(kind, id)
        local sold, before, now, hours, qNow, qBefore = Series.SinceLast(kind, id)
        if not sold then return nil end
        local price
        if not now then
            price = format("%s -> |cffff8080sold out|r", Money(before))
        elseif now == before then
            price = format("price %s unchanged", Money(now))
        else
            local pct = (now / before - 1) * 100
            price = format("%s -> %s |cff%s(%+.0f%%)|r", Money(before), Money(now), pct > 0 and "ff8080" or "40ff40", pct)
        end
        return format("%s sold, %s", sold > 0 and tostring(sold) or "none", price),
            hours < 1 and format("%dm", floor(hours * 60 + 0.5)) or format("%.1fh", hours)
    end

    -- How much the price moves from scan to scan: typical % change (std dev of % changes),
    -- change over the whole series, min, max. nil with fewer than 3 points.
    function Series.Stats(pts)
        local live = {}
        for _, pt in ipairs(pts) do if pt.q > 0 then live[#live + 1] = pt end end
        if #live < 3 then return nil end
        local ch, sum = {}, 0
        for i = 2, #live do
            local c = live[i].p / live[i - 1].p - 1
            ch[#ch + 1] = c
            sum = sum + c
        end
        local mean, var = sum / #ch, 0
        for _, c in ipairs(ch) do var = var + (c - mean) ^ 2 end
        local lo, hi = math.huge, 0
        for _, pt in ipairs(live) do lo, hi = min(lo, pt.p), max(hi, pt.p) end
        return { vol = math.sqrt(var / #ch), change = live[#live].p / live[1].p - 1, lo = lo, hi = hi,
            from = live[1].t, n = #live }
    end
end

local SellPriceLoader = { checked = {} } -- loads vendor sell prices after scans (filled in further down)
local PriceHist = {}
do
    local SMOOTH = 0.3 -- weight of the newest day in the typical price

    local function Today() return floor(time() / 86400) end

    -- Record a seen lowest price. Each day keeps up to 7 observations (from scans and searches);
    -- when the day is over, their MEDIAN becomes that day's price. The median ignores a one-off
    -- undercut that got bought in minutes (the old "lowest of the day" was biased low).
    local KEEP = 7
    local function Median(t)
        local c = {}
        for i, v in ipairs(t) do c[i] = v end
        table.sort(c)
        local n = #c
        if n == 0 then return nil end
        if n % 2 == 1 then return c[(n + 1) / 2] end
        return (c[n / 2] + c[n / 2 + 1]) / 2
    end
    PriceHist.Median = Median

    function PriceHist.Note(m, id, price)
        if not price or price <= 0 then return end
        m.hist = m.hist or {}
        local h = m.hist[id]
        local day = Today()
        if not h then
            m.hist[id] = { d = day, o = { price }, n = 1 }
        elseif h.d == day then
            h.o = h.o or {}
            if #h.o >= KEEP then table.remove(h.o, 1) end -- keep the latest ones
            h.o[#h.o + 1] = price
        else
            -- a new day: the finished day's median joins the typical price, the same way up or down
            local dayPrice = Median(h.o or {})
            if dayPrice then
                h.e = h.e and (h.e * (1 - SMOOTH) + dayPrice * SMOOTH) or dayPrice
            end
            h.n = (h.n or 1) + 1
            h.d, h.o = day, { price }
        end
    end

    -- Typical price from completed days only (needs at least one earlier day), and days of history.
    function PriceHist.Typical(kind, id)
        local m = Market(kind)
        local h = m.hist and m.hist[id]
        if not h or not h.e then return nil end
        return h.e, h.n
    end
end

-- The price to count on when selling, backed by what buyers have actually paid:
--   1. the current lowest, unless it's a spike (>25% above typical, without depth): then typical;
--   2. where purchases have been seen (full scans telling purchases from expiries, or your own sales),
--      at most 25% above the price buyers actually paid - listings priced far above that don't sell;
--   3. where no purchase has been seen yet, a price more than 3x what the item costs/sells for on the
--      other AH is wishful: counted at 1.5x that instead;
--   4. after several full scans with no purchase at all: "no demand" (never suggested as a flip).
-- Returns price, adjusted (true when not simply the lowest), reason ("typical"/"paid"/"unproven"/
-- "nodemand"/nil), price buyers paid (if known), units it's based on.
local SPIKE = 1.25
do
    local OTHER = { Faction = "Neutral", Neutral = "Faction" }
    local ownIdx, ownKey = {}, nil
    -- your own confirmed sales per AH and item: average price each, units (from the trade log)
    function PriceHist.OwnSold(kind, id)
        local entries = DB.ledger and DB.ledger.entries
        if not entries then return nil end
        local last = entries[#entries]
        local key = #entries .. ":" .. (last and last.t or 0)
        if key ~= ownKey then
            ownIdx, ownKey = {}, key
            for _, e in ipairs(entries) do
                if e.kind == "sell" and e.confirmed and e.id and e.ah and e.total and e.qty and e.qty > 0 then
                    local k = e.ah .. ":" .. e.id
                    local x = ownIdx[k] or { 0, 0 }
                    x[1], x[2] = x[1] + e.total, x[2] + e.qty
                    ownIdx[k] = x
                end
            end
        end
        local x = ownIdx[kind .. ":" .. id]
        if x then return x[1] / x[2], x[2] end
    end

    -- the price buyers really pay for an item on an AH, and how many units that's based on
    function PriceHist.Evidence(kind, id)
        local rp, bu, bn = Flow.Paid(kind, id)
        local own, ownQ = PriceHist.OwnSold(kind, id)
        local scanOk = rp and bu >= 3 and bn >= 2 -- purchases seen in at least two scan comparisons
        if own and scanOk then
            local wo, ws = ownQ * 2, bu -- your own sales are exact: they count double
            return (own * wo + rp * ws) / (wo + ws), ownQ + bu
        elseif own then
            return own, ownQ
        elseif scanOk then
            return rp, bu
        end
    end

    function PriceHist.SellRef(kind, id)
        local e = Market(kind).items[id]
        if not e then return nil end
        local typical = PriceHist.Typical(kind, id)
        local price, adjusted, why = e.p, false, nil
        -- a price with real depth behind it (several listed near it) is the market, not a spike
        local deep = (e.qn and e.qn >= 3) or (not e.qn and (e.q or 0) >= 10)
        if typical and not deep and e.p > typical * SPIKE then price, adjusted, why = typical, true, "typical" end
        local paid, units = PriceHist.Evidence(kind, id)
        if paid then
            if price > paid * 1.25 then return paid * 1.25, true, "paid", paid, units end
            return price, adjusted, why, paid, units
        end
        -- no purchase seen here yet
        local other = OTHER[kind]
        local anchor
        if other then
            local oPaid = PriceHist.Evidence(other, id)
            local oe = Market(other).items[id]
            anchor = oPaid or (oe and oe.p)
        end
        local _, bu, _, fn = Flow.Paid(kind, id)
        local noDemand = fn >= 3 and bu < 0.5
        if anchor and anchor > 0 and price > anchor * 3 then
            return anchor * 1.5, true, noDemand and "nodemand" or "unproven"
        end
        if noDemand then why = "nodemand" end
        return price, adjusted, why
    end

    -- one line explaining an adjusted sell price (nil when it's simply the lowest)
    function PriceHist.WhyText(why, price, paid, units)
        if why == "paid" then
            return format("|cffffd100Counting on %s|r |cff888888- buyers have paid ~%s here (%d bought seen); higher listings mostly expire.|r",
                Money(floor(price + 0.5)), Money(floor(paid + 0.5)), floor(units + 0.5))
        elseif why == "typical" then
            return format("|cffffd100Counting on its typical price %s|r |cff888888- the lowest is above what it usually sells for.|r", Money(floor(price + 0.5)))
        elseif why == "unproven" then
            return format("|cffffd100Counting on %s|r |cff888888- no purchase seen at the listed price, which is far above the other AH.|r", Money(floor(price + 0.5)))
        elseif why == "nodemand" then
            return "|cffff8080No purchases seen here in several full scans|r |cff888888- listings just expire. Not counted as a flip.|r"
        end
    end
end
local SellRef = PriceHist.SellRef

----------------------------------------------------------------------
-- Auction house scanning
----------------------------------------------------------------------
local currentAH        -- "Faction" / "Neutral" while the AH is open
local scanState = nil  -- nil, "waiting" (for server) or "processing"
local lastCommodityID  -- the commodity currently opened on the buy screen
local currentAuctioneer -- name of the auctioneer you're talking to
local LearnDepositRates -- defined with the deposit code below
local lastItemKey      -- the (non-stackable) item currently opened on the buy screen
local scanKind
local scanToken = 0    -- bumped on every start/end, so stale timers stop
local ahUI = {}

local FRAME_BUDGET_MS = 12  -- max time spent per frame processing auctions (keeps the game smooth)
local WAIT_TIMEOUT = 20     -- seconds to wait for the server (when it answers, data starts within a second or two;
                           -- if it still comes later it's read anyway)
local scanInfo = {}         -- the running scan (mode, start time) and a watch for full-scan data that arrives late

-- Seconds until the server allows the next full scan. Counted from the last time one was ASKED for,
-- not from the last one that worked: the server starts its 15 minutes again on every request, even
-- one it sends nothing back for (your Dec 17 log: six requests in 7 minutes got nothing, and the
-- next one worked 16 minutes after the last of them).
function scanInfo.FullWait()
    local c = scanInfo.Clock()
    return max(c.last or 0, c.ask or 0) + FULL_SCAN_COOLDOWN - time()
end
-- That 15-minute clock, per ruleset: each one is its own server (a scan on Normal doesn't make Roleplay
-- wait). Kept with the ruleset's prices; it started from the old one for the whole account.
function scanInfo.Clock()
    local c = realmDB and realmDB.scanClock
    if type(c) ~= "table" then
        c = { last = DB.lastReplicate, ask = DB.lastReplicateAsk }
        if realmDB then realmDB.scanClock = c end
    end
    return c
end
-- the ruleset isn't known yet (the first seconds after login): no scans, nothing recorded
function scanInfo.NoRealm()
    if realmDB and realmDB.limbo then
        Print("ForeverPrices doesn't know your ruleset yet (it takes a few seconds after logging in) - try again in a moment.")
        return true
    end
end

local function UpdateAHLabel()
    if not ahUI.label or not currentAH then return end
    local m = Market(currentAH)
    local cd = scanInfo.FullWait()
    local extra = ""
    if scanState then
        extra = "  |cff33ccff(scan running...)|r"
    elseif cd > 0 then
        extra = format("\n|cffff8080Full scan ready in %dm|r (quick scan works now)", math.ceil(cd / 60))
    end
    local kind = m.scan and (m.scanType == "quick" and " (quick)" or " (full)") or ""
    ahUI.label:SetText(format("%s%s\nLast scan: %s%s%s", LABEL[currentAH],
        currentAuctioneer and (" |cff888888(" .. currentAuctioneer .. ")|r") or "", Ago(m.scan), kind, extra))
end

-- Progress bar ------------------------------------------------------
local bar
local function Bar()
    if bar then return bar end
    bar = CreateFrame("StatusBar", "ForeverPricesScanBar", UIParent, "BackdropTemplate")
    bar:SetSize(340, 22)
    bar:SetFrameStrata("DIALOG")
    bar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    bar:SetMinMaxValues(0, 1)
    local bg = bar:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0, 0, 0, 0.7)
    if bar.SetBackdrop then
        bar:SetBackdrop({ edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12 })
    end
    bar.text = bar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    bar.text:SetPoint("CENTER")
    bar:Hide()
    return bar
end

local function ShowBar(value, text, r, g, b)
    local f = Bar()
    f:ClearAllPoints()
    if AuctionHouseFrame and AuctionHouseFrame:IsShown() then
        f:SetPoint("BOTTOM", AuctionHouseFrame, "TOP", 0, 10)
    else
        f:SetPoint("TOP", UIParent, "TOP", 0, -140)
    end
    f:SetStatusBarColor(r or 0.2, g or 0.6, b or 1)
    f:SetValue(value)
    f.text:SetText(text)
    if f.hideTimer then f.hideTimer:Cancel(); f.hideTimer = nil end
    f:Show()
end

local function HideBarLater(sec)
    local f = Bar()
    if f.hideTimer then f.hideTimer:Cancel() end
    f.hideTimer = C_Timer.NewTimer(sec, function() f:Hide(); f.hideTimer = nil end)
end

local function Num(n)
    return BreakUpLargeNumbers and BreakUpLargeNumbers(n) or tostring(n)
end

local function EndScan(ok, msg, quiet)
    -- every scan is logged (kept: the last 30), so a failure can be diagnosed from the saved data
    DB.scanLog = DB.scanLog or {}
    table.insert(DB.scanLog, { t = time(), ah = scanKind, mode = scanInfo.mode, ok = ok,
        secs = scanInfo.started and floor(GetTime() - scanInfo.started) or nil, msg = msg,
        stage = scanState, rep = scanInfo.rep, n = scanInfo.maxN, base = scanInfo.base,
        drops = scanInfo.drops, sends = scanInfo.sends, thr = scanInfo.thr,
        wait = scanInfo.mode == "full" and scanInfo.waited or nil, other = scanInfo.other, closed = scanInfo.closed })
    -- the server sent data for this request, so its 15 min cooldown runs from the request even though
    -- the scan didn't finish (e.g. the AH was closed): show that cooldown instead of letting you ask in vain
    local clock = scanInfo.Clock()
    if not ok and scanInfo.mode == "full" and (scanInfo.maxN or 0) > (scanInfo.base or 0) and clock.ask then
        clock.last = max(clock.last or 0, clock.ask)
    end
    scanInfo.rep, scanInfo.maxN, scanInfo.base, scanInfo.drops, scanInfo.sends, scanInfo.thr = nil, nil, nil, nil, nil, nil
    scanInfo.waited, scanInfo.other, scanInfo.closed = nil, nil, nil
    if ok and Chart.Refresh then pcall(Chart.Refresh) end
    if ok and scanInfo.onDone then pcall(scanInfo.onDone) end -- (an open Top Sellers list shows the new data)
    if ok and Undercut.Check and scanKind then pcall(Undercut.Check, scanKind) end
    if ok and BagValue.Refresh then pcall(BagValue.Refresh) end
    if ok and Drops.RecordValues then pcall(Drops.RecordValues) end
    while #DB.scanLog > 30 do table.remove(DB.scanLog, 1) end
    scanInfo.mode, scanInfo.started = nil, nil
    scanState = nil
    scanToken = scanToken + 1
    -- an automatic scan (opening the AH, then every minute while you're idle there): no chat or sound;
    -- one stopped because you started using the AH: nothing at all
    local auto = scanInfo.auto
    scanInfo.auto = nil
    if auto then scanInfo.autoEnd = GetTime() end
    if quiet then HideBarLater(0) UpdateAHLabel() return end
    if auto and ok then
        ShowBar(1, "|cff00ff00Auto scan complete|r - " .. msg, 0.1, 0.75, 0.1)
        HideBarLater(4)
        UpdateAHLabel()
        return
    end
    if auto and not ok then
        if scanInfo.autoFailed then HideBarLater(5) UpdateAHLabel() return end -- told once a session
        scanInfo.autoFailed = true
    end
    if ok then
        ShowBar(1, "|cff00ff00Scan complete|r - " .. msg, 0.1, 0.75, 0.1)
        Print("|cff00ff00Scan complete:|r " .. msg)
        if UIErrorsFrame then UIErrorsFrame:AddMessage("ForeverPrices: scan complete", 0.2, 1, 0.2) end
    else
        ShowBar(1, "|cffff5050Scan failed|r - see chat for why", 0.75, 0.1, 0.1)
        Print("|cffff5050Scan failed:|r " .. msg)
        if UIErrorsFrame then UIErrorsFrame:AddMessage("ForeverPrices: scan failed - " .. msg, 1, 0.25, 0.25) end
    end
    local sound = SOUNDKIT and (ok and SOUNDKIT.READY_CHECK or SOUNDKIT.RAID_WARNING)
    if sound then pcall(PlaySound, sound) end
    HideBarLater(ok and 8 or 20)
    UpdateAHLabel()
end

-- Full scan ---------------------------------------------------------
local function FinishReplicate(token, agg, count)
    if token ~= scanToken then return end
    local m = Market(scanKind)
    local now = time()
    local items, n = {}, 0
    -- a small sample of what the server sent for stackable items, next to the price known before
    -- this scan: shows whether a full scan's price is per stack or per item on this server
    local sample, old = {}, m.items or {}
    for id, e in pairs(agg) do
        if #sample >= 40 then break end
        if Stackable(id) and e.raw and old[id] and old[id].p then
            sample[#sample + 1] = { id = id, count = e.raw[1], buyout = e.raw[2], before = old[id].p, t = old[id].t }
        end
    end
    DB.replicateSample = { ah = scanKind, t = now, rows = sample, owners = scanInfo.owners or 0, total = count }
    for id, e in pairs(agg) do
        local lot = (e.lot and e.lot > 1 and not Stackable(id)) and e.lot or nil
        -- how many are listed within 5% of the lowest price (exact)
        local qn, limit, ls = 0, e.p * 1.05, e.ls
        for k = 1, #ls, 2 do
            if ls[k] <= limit then qn = qn + ls[k + 1] end
        end
        items[id] = { p = floor(e.p + 0.5), q = e.q, qn = qn, t = now, lot = lot, lp = lot and e.lp or nil,
            d = Flow.Levels(ls, old[id] and old[id].d, now), dT = now }
        PriceHist.Note(m, id, items[id].p)
        if e.n and e.n ~= "" then DB.names[id] = e.n end
        if e.ql then DB.quality[id] = e.ql end
        n = n + 1
    end
    local okF, soldMap = pcall(Flow.Observe, m, m.items, items, now, m.scanType == "full")
    pcall(Series.Record, m, m.items, items, now, okF and soldMap or nil)
    m.prevScan = m.scan
    m.items, m.scan, m.scanType = items, now, "full"
    if Chart.AlertsAll then pcall(Chart.AlertsAll, scanKind) end -- favourites crossing your price alerts
    SellPriceLoader.Queue(items)
    Market(scanKind).fullT = time() -- this AH seen whole: an item missing now isn't listed there
    EndScan(true, format("%s: %s auctions, %s different items.", LABEL[scanKind], Num(count), Num(n)))
end

local function ProcessReplicate(token)
    if token ~= scanToken or scanState ~= "waiting" then return end
    scanState = "processing"
    scanInfo.waited = scanInfo.sentAt and floor(GetTime() - scanInfo.sentAt) or nil
    scanInfo.Clock().last = time()
    local total = C_AuctionHouse.GetNumReplicateItems() or 0
    if total == 0 then
        EndScan(false, "the server returned 0 auctions. Try again when the 15 min cooldown is over.")
        return
    end
    local agg, i = {}, 0
    scanInfo.owners = 0
    local GetInfo = C_AuctionHouse.GetReplicateItemInfo
    local safeStep
    -- The auctions keep streaming in for a while (Forever: 300k+ of them, over a minute or more), and
    -- the "list ready" event may never come. So read what's there, keep reading as more arrives,
    -- and finish once nothing new has come for a few seconds.
    local lastGrowth, STREAM_QUIET = GetTime(), 8

    local function step()
        if token ~= scanToken then return end -- cancelled
        local now = C_AuctionHouse.GetNumReplicateItems() or total
        -- the AH was closed while reading: go on as long as the game still has the data
        if scanInfo.closed and now < total and i < total then
            EndScan(false, format("the AH was closed while reading (%s of %s read) and the game dropped the data. Keep the AH open until the bar is done.", Num(i), Num(total)))
            return
        end
        if now > total then total, lastGrowth = now, GetTime() end
        scanInfo.maxN = max(scanInfo.maxN or 0, total)
        local deadline = debugprofilestop() + (scanInfo.closed and 2 or 1) * FRAME_BUDGET_MS -- (AH closed: faster)
        local missing = 0
        while i < total do
            local name, _, count, quality, _, _, _, _, _, buyout, _, _, _, owner, _, _, itemID = GetInfo(i) -- 0-based
            if scanInfo.closed and not itemID then
                missing = missing + 1
                if missing > 50 then
                    EndScan(false, format("the AH was closed while reading (%s of %s read) and the game dropped the data. Keep the AH open until the bar is done.", Num(i), Num(total)))
                    return
                end
            end
            if owner and owner ~= "" then scanInfo.owners = (scanInfo.owners or 0) + 1 end -- does this server send seller names?
            if itemID and buyout and buyout > 0 and count and count > 0 then
                local unit = buyout / count
                local e = agg[itemID]
                if not e then
                    agg[itemID] = { p = unit, q = count, n = name, ql = quality, lot = count, lp = buyout, ls = { unit, count },
                        raw = (count > 1) and { count, buyout } or nil }
                else
                    local ls = e.ls -- every listing's price and count, for the exact "near lowest" count later
                    ls[#ls + 1] = unit
                    ls[#ls + 1] = count
                    if unit < e.p then e.p, e.lot, e.lp = unit, count, buyout end
                    if not e.raw and count > 1 then e.raw = { count, buyout } end
                    e.q = e.q + count
                    if not e.n and name then e.n = name end
                end
            end
            i = i + 1
            if i % 100 == 0 and debugprofilestop() > deadline then break end
        end
        local arriving = not scanInfo.closed and GetTime() - lastGrowth < STREAM_QUIET -- (closed: nothing more comes)
        ShowBar(i / total, format("Reading auctions: %s / %s%s", Num(i), Num(total), arriving and " (more still arriving)" or ""))
        if i < total then
            C_Timer.After(0, safeStep)
        elseif arriving then
            C_Timer.After(0.25, safeStep) -- caught up: wait for the rest
        else
            FinishReplicate(token, agg, total)
        end
    end

    safeStep = function()
        local ok, err = pcall(step)
        if not ok and token == scanToken then EndScan(false, "Lua error: " .. tostring(err)) end
    end
    safeStep()
end

local function StartFullScan()
    if not currentAH then Print("Open an auction house first.") return end
    if scanInfo.NoRealm() then return end
    if scanState == "browsing" and scanInfo.auto and not scanInfo.autoStarting then EndScan(false, "replaced by your scan", true) end -- yours goes first
    if scanState then Print("A scan is already running.") return end
    local cd = scanInfo.FullWait()
    if cd > 0 then
        Print(format("Full scan ready in %d min. The game allows one every 15 minutes, counted from the last time one was asked for (asking again sooner only makes it wait longer). The quick scan works now: /fp quick", math.ceil(cd / 60)))
        return
    end

    scanKind, scanState = currentAH, "waiting"
    scanToken = scanToken + 1
    scanInfo.mode, scanInfo.started, scanInfo.late, scanInfo.other, scanInfo.waited = "full", GetTime(), nil, nil, nil
    local token = scanToken
    local baseline = C_AuctionHouse.GetNumReplicateItems() or 0

    -- Ask right away, like the version that worked (the game queues the request itself if the AH is busy).
    -- If the game reports the request as dropped, ask again (at most twice).
    scanInfo.rep, scanInfo.maxN, scanInfo.base, scanInfo.drops, scanInfo.sends = 0, baseline, baseline, 0, 0
    local function send()
        if token ~= scanToken then return false end
        local ok, err = pcall(C_AuctionHouse.ReplicateItems)
        if not ok then EndScan(false, "could not start the scan: " .. tostring(err)) return false end
        scanInfo.Clock().ask = time()
        scanInfo.sends = (scanInfo.sends or 0) + 1
        scanInfo.sentAt = GetTime()
        return true
    end
    scanInfo.resend = function()
        if token ~= scanToken or scanState ~= "waiting" or (scanInfo.sends or 0) >= 3 then return end
        Print("The game dropped the full-scan request - asking again.")
        send()
    end
    if not send() then return end
    local sent = true
    ShowBar(0, "Full scan: getting the whole AH. Don't search for a few seconds...")
    if not scanInfo.auto then Print("Full scan of " .. LABEL[currentAH] .. " started. Keep the auction house open until the bar is done.") end
    UpdateAHLabel()

    -- Poll while waiting: shows elapsed time, times out, and starts processing even if the
    -- "data ready" event never arrives (count > 0 and unchanged for 2 seconds).
    local started, lastN, stable = GetTime(), -1, 0
    local ticker
    ticker = C_Timer.NewTicker(0.5, function()
        if token ~= scanToken or scanState ~= "waiting" then ticker:Cancel() return end
        local elapsed = GetTime() - started
        ShowBar(0, format("Full scan: getting the whole AH. Don't search for a few seconds... %ds", floor(elapsed)))
        local n = C_AuctionHouse.GetNumReplicateItems() or 0
        if n > (scanInfo.maxN or 0) then scanInfo.maxN = n end
        if n > 0 and n == lastN then stable = stable + 1 else stable = 0 end
        lastN = n
        -- start reading as soon as new data is there (it keeps streaming in; reading follows it).
        -- If the count equals what was there before the request, wait until it's steady: could be old data.
        if (n > 0 and n ~= baseline) or (stable >= 4 and (scanInfo.rep or 0) > 0) then
            ticker:Cancel()
            ProcessReplicate(token)
        elseif elapsed > WAIT_TIMEOUT then
            ticker:Cancel()
            -- keep listening: if the data still turns up in the next 10 min, it's processed then
            scanInfo.late = { ah = scanKind, untilT = time() + 600, baseline = baseline }
            if (scanInfo.other or 0) > 0 then
                EndScan(false, format("no answer from the server within %d seconds. The AH was searched while it waited, and then the server often skips the full scan. The next one will be tried in 15 minutes, when the AH is quiet for a moment (the quick scan works now).", WAIT_TIMEOUT))
            else
                EndScan(false, format("no answer from the server within %d seconds - it's most likely still in its 15-minute wait. The next full scan will be tried in 15 minutes (the quick scan works now). If the data still comes, it's read automatically.", WAIT_TIMEOUT))
            end
        end
    end)
end

-- Quick scan (uses the normal AH search, no 15 min cooldown) ----------
-- Sends an empty search like the Buy tab does, then pages through all results.
-- Each result is one item with its lowest price and total quantity listed.
local browse = {}

local function ProcessBrowseResults(token)
    scanState = "processing"
    local results = C_AuctionHouse.GetBrowseResults() or {}
    local total = #results
    if total == 0 then
        EndScan(false, "the search returned no items. The game may not allow an empty search here - use the full scan instead.")
        return
    end
    local agg, i = {}, 0
    local safeStep
    local function step()
        if token ~= scanToken then return end
        local deadline = debugprofilestop() + FRAME_BUDGET_MS
        while i < total do
            i = i + 1
            local r = results[i]
            local id = r and r.itemKey and r.itemKey.itemID
            local price = r and r.minPrice
            if id and price and price > 0 then
                local e = agg[id]
                if not e then
                    agg[id] = { p = price, q = r.totalQuantity or 0 }
                else
                    if price < e.p then e.p = price end
                    e.q = e.q + (r.totalQuantity or 0)
                end
            end
            if i % 200 == 0 and debugprofilestop() > deadline then break end
        end
        ShowBar(i / total, format("Quick scan: saving prices %s / %s", Num(i), Num(total)))
        if i < total then
            C_Timer.After(0, safeStep)
        else
            local m = Market(scanKind)
            local now = time()
            local items, n = {}, 0
            for id, e in pairs(agg) do
                local prev = m.items and m.items[id]
                -- keep the last full scan's price levels (with their time) for the next full scan
                items[id] = { p = floor(e.p + 0.5), q = e.q, t = now, d = prev and prev.d, dT = prev and prev.dT }
                PriceHist.Note(m, id, items[id].p)
                n = n + 1
            end
            local okF, soldMap = pcall(Flow.Observe, m, m.items, items, now, false)
            pcall(Series.Record, m, m.items, items, now, okF and soldMap or nil)
            m.prevScan = m.scan
            m.items, m.scan, m.scanType = items, now, "quick"
            if Chart.AlertsAll then pcall(Chart.AlertsAll, scanKind) end -- favourites crossing your price alerts
            SellPriceLoader.Queue(items)
            EndScan(true, format("%s quick scan: %s different items in %ds.", LABEL[scanKind], Num(n),
                floor(GetTime() - browse.started)))
        end
    end
    safeStep = function()
        local ok, err = pcall(step)
        if not ok and token == scanToken then EndScan(false, "Lua error: " .. tostring(err)) end
    end
    safeStep()
end

local function BrowseRequestMore()
    if scanState ~= "browsing" or browse.pending then return end
    if C_AuctionHouse.HasFullBrowseResults() then
        ProcessBrowseResults(scanToken)
        return
    end
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
        browse.waitingThrottle = true -- continues on AUCTION_HOUSE_THROTTLED_SYSTEM_READY
        return
    end
    browse.waitingThrottle = false
    browse.pending = true
    local ok, err = pcall(C_AuctionHouse.RequestMoreBrowseResults)
    if not ok then EndScan(false, "could not load more results: " .. tostring(err)) end
end

local function OnBrowseResults(count, isFirstPage)
    if scanState ~= "browsing" then return end
    browse.pending = false
    browse.pages = browse.pages + 1
    browse.lastProgress = GetTime()
    if isFirstPage then browse.count = count else browse.count = browse.count + count end
    local est = browse.estimate
    local value = (est and est > 0) and min(browse.count / est, 0.97) or ((browse.pages % 20) / 20)
    ShowBar(value, format("Quick scan: %s items found (page %d)%s", Num(browse.count), browse.pages,
        (est and est > 0) and format(", last scan had ~%s", Num(est)) or ""))
    BrowseRequestMore()
end

local function StartQuickScan()
    if not currentAH then Print("Open an auction house first.") return end
    if scanInfo.NoRealm() then return end
    if scanState == "browsing" and scanInfo.auto and not scanInfo.autoStarting then EndScan(false, "replaced by your scan", true) end -- yours goes first
    if scanState then Print("A scan is already running.") return end
    if not C_AuctionHouse.SendBrowseQuery then Print("Quick scan is not available in this game version.") return end

    scanKind, scanState = currentAH, "browsing"
    scanInfo.mode, scanInfo.started = "quick", GetTime()
    scanToken = scanToken + 1
    local token = scanToken
    local prev = 0
    for _ in pairs(Market(currentAH).items) do prev = prev + 1 end
    browse = { pages = 0, count = 0, pending = true, started = GetTime(), lastProgress = GetTime(),
               estimate = prev > 0 and prev or nil }

    local query = { searchString = "", sorts = {}, filters = {}, itemClassFilters = {} }
    local ok, err = pcall(C_AuctionHouse.SendBrowseQuery, query)
    if not ok then EndScan(false, "could not start the quick scan: " .. tostring(err)) return end
    ShowBar(0.01, "Quick scan: searching the auction house...")
    if not scanInfo.auto then Print("Quick scan of " .. LABEL[currentAH] .. " started. Keep the AH open and don't search until it's done.") end
    UpdateAHLabel()

    local ticker
    ticker = C_Timer.NewTicker(1, function()
        if token ~= scanToken or scanState ~= "browsing" then ticker:Cancel() return end
        if browse.waitingThrottle then BrowseRequestMore() end
        if GetTime() - browse.lastProgress > 30 then
            ticker:Cancel()
            EndScan(false, "the auction house stopped answering for 30s. Try again in a minute.")
        end
    end)
end

-- Automatic scans at the AH: a full scan when the game allows one (every 15 min per account), else a
-- quick scan - when you open it, then every minute while it stays open. Never in your way: the quick
-- scan uses the Buy tab's own search and the same request line as buying and posting, so it only runs
-- while you're idle there (mouse off the AH for 20 s, no buy or post in progress, no bulk buy or queue)
-- and is stopped the moment you come back to the AH. A full scan doesn't touch the Buy tab and keeps
-- going (but doesn't start in the middle of a purchase or a posting).
scanInfo.AutoBusy = function(strict)
    local ah = AuctionHouseFrame
    if not (ah and ah:IsShown()) then return true end
    local function open(x) return type(x) == "table" and x.IsShown and x:IsShown() end
    if open(ah.BuyDialog) or open(ah.CommoditiesBuyFrame) or open(ah.ItemBuyFrame) then return true end
    for _, sf in ipairs({ ah.CommoditiesSellFrame, ah.ItemSellFrame }) do
        if open(sf) and sf.GetItem then
            local ok, item = pcall(sf.GetItem, sf)
            if ok and item then return true end
        end
    end
    if Queue.Count and Queue.Count() > 0 then return true end
    for _, n in ipairs({ "ForeverPricesAHBulk", "ForeverPricesQueue" }) do
        if open(_G[n]) then return true end
    end
    if GetCursorInfo and GetCursorInfo() then return true end
    if strict then
        if ah.IsMouseOver and ah:IsMouseOver() then return true end
        local box = type(ah.SearchBar) == "table" and ah.SearchBar.SearchBox
        if type(box) == "table" and box.HasFocus and box:HasFocus() then return true end
    end
    return false
end
scanInfo.AutoTick = function()
    if DB.settings.autoScan == false or not currentAH then return end
    local now = GetTime()
    local idle = not scanInfo.AutoBusy(true)
    if not idle then
        scanInfo.lastActive = now
        -- you're back at the AH: a running automatic quick scan stops right away
        if scanState == "browsing" and scanInfo.auto then EndScan(false, "stopped - you started using the AH", true) end
    end
    if scanState then return end
    local fullReady = scanInfo.FullWait() <= 0
    local since = now - (scanInfo.autoEnd or 0)
    if since < 60 then return end
    if fullReady then
        if scanInfo.AutoBusy(false) then return end
        -- wait for 3 quiet seconds (no searches), so the server doesn't skip it
        if now - (scanInfo.lastReq or -99) < 3 then return end
    elseif not idle or now - (scanInfo.lastActive or 0) < 20 then
        return
    end
    scanInfo.auto = true
    if fullReady then StartFullScan() else StartQuickScan() end
    if not scanState then scanInfo.auto = nil scanInfo.autoEnd = now end
end
-- the AH just opened: a scan a few seconds in (after the window's own first search) if you're idle,
-- the full one even if you're not
scanInfo.AutoOpened = function()
    scanInfo.autoEnd = GetTime() - 60 + 3
    scanInfo.lastActive = GetTime() - 20 + 3
end
AHTicker(1, "Auto scan", function() scanInfo.AutoTick() end)

-- Record prices from normal searches too, so tooltips stay fresh between full scans.
local function RecordSingle(itemID, unitPrice, qty, lot, lotPrice, qtyNear)
    if not currentAH or not itemID or not unitPrice or unitPrice <= 0 then return end
    local m = Market(currentAH)
    local prev = m.items[itemID]
    m.items[itemID] = { p = floor(unitPrice + 0.5), q = qty, qn = qtyNear, t = time(),
                        lot = (lot and lot > 1) and lot or nil, lp = (lot and lot > 1) and lotPrice or nil,
                        d = prev and prev.d, dT = prev and prev.dT } -- keep the last full scan's listing detail
    PriceHist.Note(m, itemID, m.items[itemID].p)
    if Undercut.Check then pcall(Undercut.Check, currentAH, itemID) end
    -- Watching live (the list refreshing while you look at it): fewer listed than a moment ago = bought
    -- (or a seller cancelled - can't be told apart here). Counted while you watch; a chart point at most
    -- every 15 min carries what went since the last one.
    local now = time()
    m.live = m.live or {}
    local L = m.live[itemID]
    if not L or now - L.seen > 600 then
        L = { start = now, sold = 0, pend = 0 }
        m.live[itemID] = L
    elseif qty and L.q and qty < L.q then
        L.sold, L.pend = L.sold + (L.q - qty), L.pend + (L.q - qty)
    end
    L.q, L.seen = qty, now
    local lastT = Series.LastTime(m, itemID)
    if not lastT or now - lastT >= 900 then
        Series.Add(m, itemID, now, unitPrice, qty, L.pend)
        L.pend = 0
    end
    if Chart.Alerts then pcall(Chart.Alerts, currentAH, itemID) end
    if Chart.Refresh then pcall(Chart.Refresh, itemID) end
    if Chart.AuctionInfo and _G.ForeverPricesAuctionInfo and _G.ForeverPricesAuctionInfo.id == itemID then pcall(Chart.AuctionInfo) end
end

local function OnCommodityResults(itemID)
    if itemID ~= lastCommodityID and LearnDepositRates then pcall(LearnDepositRates, itemID) end
    lastCommodityID = itemID
    local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
    if n == 0 then return end
    local best, qty
    for i = 1, n do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if r and r.unitPrice then
            best = best and min(best, r.unitPrice) or r.unitPrice
            qty = (qty or 0) + (r.quantity or 0)
        end
    end
    local near = 0
    for i = 1, n do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if r and r.unitPrice and best and r.unitPrice <= best * 1.05 then near = near + (r.quantity or 0) end
    end
    RecordSingle(itemID, best, qty, nil, nil, near)
end

local function OnItemResults(itemKey)
    if not itemKey or not itemKey.itemID then return end
    lastItemKey = itemKey
    local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
    local best, qty, lot, lotPrice
    local maxStack = select(8, GetItemInfo(itemKey.itemID))
    local perItem = (maxStack == nil or maxStack <= 1) -- unknown counts as unstackable: never divide wrongly
    for i = 1, n do
        local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if r and r.buyoutAmount and r.buyoutAmount > 0 then
            -- Items that can't stack: a row with quantity N is N identical auctions grouped together,
            -- and its price is per item (e.g. "31 x Two of Warlords at 1g 55s 98c" = 1g 55s 98c each).
            -- Stackable items: one auction can hold several, and its buyout pays for all of them.
            local unit = perItem and r.buyoutAmount or r.buyoutAmount / max(r.quantity or 1, 1)
            if not best or unit < best then
                best = unit
                if perItem then lot, lotPrice = nil, nil else lot, lotPrice = r.quantity or 1, r.buyoutAmount end
            end
            qty = (qty or 0) + (r.quantity or 1)
        end
    end
    if best then
        local near = 0
        for i = 1, n do
            local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
            local unit = r and r.buyoutAmount and (perItem and r.buyoutAmount or r.buyoutAmount / max(r.quantity or 1, 1))
            if unit and unit <= best * 1.05 then
                near = near + (r.quantity or 1)
            end
        end
        RecordSingle(itemKey.itemID, best, qty, lot, lotPrice, near)
    end
end

----------------------------------------------------------------------
-- Black Market scanning
----------------------------------------------------------------------
local function ScanBMAH()
    if not C_BlackMarket then return end
    local n = C_BlackMarket.GetNumItems() or 0
    if n == 0 then return end
    local items, now = {}, time()
    for i = 1, n do
        local name, _, quantity, _, _, _, _, _, minBid, minIncrement, currBid, _, numBids, timeLeft, link =
            C_BlackMarket.GetItemInfoByIndex(i)
        local itemID = link and GetItemInfoInstant(link)
        if itemID then
            quantity = max(quantity or 1, 1)
            local nextBid = (currBid and currBid > 0) and (currBid + (minIncrement or 0)) or minBid
            items[itemID] = {
                p = floor(nextBid / quantity + 0.5), -- next possible bid, per item
                bid = currBid, nb = numBids, q = quantity, tl = timeLeft, t = now,
            }
            if name then DB.names[itemID] = name end
        end
    end
    local m = Market("BMAH")
    m.items, m.scan = items, now
    Print(format("Black Market scanned: %d items.", n))
end

----------------------------------------------------------------------
-- Vendor prices (recorded whenever you open a merchant)
----------------------------------------------------------------------
local function MerchantInfo(i)
    if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
        local info = C_MerchantFrame.GetItemInfo(i)
        if info then
            return info.price, info.stackCount, info.numAvailable, info.hasExtendedCost
        end
    elseif GetMerchantItemInfo then
        local _, _, price, quantity, numAvailable, _, _, extendedCost = GetMerchantItemInfo(i)
        return price, quantity, numAvailable, extendedCost
    end
end

local function ScanMerchant()
    local n = GetMerchantNumItems and GetMerchantNumItems() or 0
    local npc, zone, now, added = UnitName("npc"), GetZoneText(), time(), 0
    for i = 1, n do
        local itemID = GetMerchantItemID and GetMerchantItemID(i)
        local price, stack, avail, extCost = MerchantInfo(i)
        if itemID and price and price > 0 and not extCost then
            -- the game gives the price after this character's reputation discount, so keep it per character
            local each = price / max(stack or 1, 1)
            local old = DB.vendor[itemID]
            local pc = (old and old.pc) or {}
            pc[PriceHist.Me and PriceHist.Me() or UnitName("player") or "?"] = each
            DB.vendor[itemID] = {
                p = each,                                  -- per single item, for the character logged in
                pc = pc,                                   -- per character
                lim = (avail and avail >= 0) and avail or nil, -- limited stock
                npc = npc, zone = zone, t = now,
            }
            added = added + 1
        end
    end
    return added
end

----------------------------------------------------------------------
-- Deposits
----------------------------------------------------------------------
-- What a vendor pays for an item, as the game's own tooltip says it ("Sell Price"), else GetItemInfo.
-- Saved, but asked again once per session: WoW Forever changes prices (Dec 17: six new reagents were
-- saved at 2g 50s while the game's tooltip said 50s - and the saved price was never asked again).
function SellPriceLoader.Game(id)
    local SELL = Enum and Enum.TooltipDataLineType and Enum.TooltipDataLineType.SellPrice
    if SELL and C_TooltipInfo and C_TooltipInfo.GetItemByID then
        local ok, data = pcall(C_TooltipInfo.GetItemByID, id)
        if ok and type(data) == "table" and type(data.lines) == "table" then
            for _, line in ipairs(data.lines) do
                if line.type == nil and TooltipUtil and TooltipUtil.SurfaceArgs then pcall(TooltipUtil.SurfaceArgs, line) end
                if line.type == SELL and type(line.price) == "number" then return line.price end
            end
        end
    end
    return (select(11, GetItemInfo(id)))
end

local function VendorSellPrice(id)
    local sp = DB.sellp and DB.sellp[id]
    if sp and SellPriceLoader.checked[id] then return sp end
    local now = SellPriceLoader.Game(id)
    if now then
        DB.sellp = DB.sellp or {}
        DB.sellp[id] = now
        SellPriceLoader.checked[id] = true
        return now
    elseif C_Item and C_Item.RequestLoadItemDataByID then
        C_Item.RequestLoadItemDataByID(id)
    end
    return sp
end

-- Fill the sell price cache for scanned items in the background (about 50 items a second).
-- SellPriceLoader is declared near the top of the file
do
    local queue, ticker = {}, nil
    function SellPriceLoader.Queue(items)
        DB.sellp = DB.sellp or {}
        for id in pairs(items) do
            if not SellPriceLoader.checked[id] then queue[#queue + 1] = id end
        end
        if #queue > 0 and not ticker then
            ticker = C_Timer.NewTicker(0.5, function()
                for _ = 1, 25 do
                    local id = table.remove(queue)
                    if not id then break end
                    VendorSellPrice(id) -- cached now, or requested; ITEM_DATA_LOAD_RESULT fills it in
                end
                if #queue == 0 then ticker:Cancel() ticker = nil end
            end)
        end
    end
    function SellPriceLoader.Loaded(id)
        if id and not SellPriceLoader.checked[id] then VendorSellPrice(id) end
    end
end

-- Ask the game for the real deposit (only works while that AH is open).
local function APIDeposit(id, qty)
    if not (C_AuctionHouse and C_AuctionHouse.CalculateCommodityDeposit) then return end
    local ok, d = pcall(C_AuctionHouse.CalculateCommodityDeposit, id, DB.settings.duration, qty)
    if ok and type(d) == "number" then return d end
end

-- Returns deposit for 1x and for BULK x, and whether it is an estimate.
-- BULK x is posted as one commodity listing when the game supports it, otherwise as single auctions.
-- Deposit rate (share of the item's vendor sell price, per item) for an AH and posting time.
-- Learned from the game's own deposit calculation at each AH you visit; the Classic rule is only a fallback.
local function DepRate(kind, dur)
    local learned = DB.depRates and DB.depRates[kind] and DB.depRates[kind][dur]
    return learned or DEPOSIT_RATE[kind][dur]
end

-- Ask the game what posting 1000 of a stackable item costs here, for each posting time, and remember the rate.
LearnDepositRates = function(sampleID)
    if not currentAH or not (C_AuctionHouse and C_AuctionHouse.CalculateCommodityDeposit) then return end
    local ids = { 2589, 2318, 769, 2592 } -- common cloth/leather/meat
    if sampleID then table.insert(ids, 1, sampleID) end -- the item you're looking at first
    for _, id in ipairs(ids) do
        local sp = id and VendorSellPrice(id)
        if sp and sp > 0 then
            local learnedAny = false
            for dur = 1, 3 do
                local ok, d = pcall(C_AuctionHouse.CalculateCommodityDeposit, id, dur, 1000)
                if ok and type(d) == "number" and d > 0 then
                    DB.depRates = DB.depRates or {}
                    DB.depRates[currentAH] = DB.depRates[currentAH] or {}
                    DB.depRates[currentAH][dur] = d / (sp * 1000)
                    learnedAny = true
                end
            end
            if learnedAny then return true end
        end
    end
end

local function Deposit(kind, id)
    local dur = DB.settings.duration
    local m = Market(kind)
    m.dep = m.dep or {}
    if currentAH == kind then
        local d1, dN = APIDeposit(id, 1), APIDeposit(id, BULK)
        if d1 then
            dN = dN or d1 * BULK
            m.dep[id] = { d1 = d1, dN = dN, dur = dur, t = time() }
            return d1, dN, false
        end
    end
    local c = m.dep[id]
    if c and c.dur == dur then return c.d1, c.dN, false end
    local sp = VendorSellPrice(id)
    if not sp then return nil, nil, true end
    local rate = DepRate(kind, dur)
    local d1 = max(floor(sp * rate + 1e-6), 1)
    local dN = max(floor(sp * rate * BULK + 1e-6), 1)
    return d1, dN, true
end

local function CacheDepositsForVendorItems()
    if not currentAH then return end
    for id in pairs(DB.vendor) do Deposit(currentAH, id) end
end

----------------------------------------------------------------------
-- Pricing logic
local Entry, Header, Row, AHName, HookTooltips
local BulkCompleted -- bulk buy at the AH: a purchase was confirmed (defined with the AH panels)
local VendorStock = {} -- which items vendors sell without a stock limit (filled in with the pricing logic)
local UpdateSummaryPanel -- the "Your auctions" box (defined with the AH panels)
local OwnedSummary -- totals for the Auctions tab (defined with OwnedTip)
local OwnedTip -- short tooltip for your own posted auctions (defined with the cancel box)
local Similar = {} -- similar items worth flipping (defined with the pricing logic)
do
----------------------------------------------------------------------
Entry = function(kind, id)
    local m = Market(kind)
    return m.items[id], m
end

-- Returns best kind to sell at, net per item, and net of the other option (or nil)
-- Best "buy on one AH, sell on the other" for an item, or nil if not worth it.
-- Profit is after the selling AH's cut. Black Market can only be a buy side.
-- Items a vendor sells without a stock limit. Flipping these AH -> AH makes no sense:
-- anyone can buy more from the vendor, so they're only shown as Vendor -> AH flips.
-- 1) what you've seen at vendors (learned when a merchant window opens; limited stock is remembered),
-- 2) otherwise a built-in list of common vendor goods, matched by item NAME (so a wrong ID can't hide anything).
do
    local STAPLES = {}
    for name in ([[
        Coarse Thread|Fine Thread|Silken Thread|Heavy Silken Thread|Rune Thread|
        Red Dye|Blue Dye|Gray Dye|Green Dye|Yellow Dye|Black Dye|Orange Dye|Purple Dye|Bleach|Salt|
        Empty Vial|Leaded Vial|Crystal Vial|Imbued Vial|
        Weak Flux|Strong Flux|Coal|Wooden Stock|Heavy Stock|Copper Rod|Simple Wood|
        Mild Spices|Hot Spices|Soothing Spices|Stormwind Seasoning Herbs|
        Refreshing Spring Water|Ice Cold Milk|Melon Juice|Moonberry Juice|Morning Glory Dew|Sweet Nectar|
        Shiny Bauble|Nightcrawlers|
        Light Feather|Holy Candle|Sacred Candle|Symbol of Divinity|Ankh|Arcane Powder|
        Rune of Teleportation|Rune of Portals|Wild Berries|Wild Thornroot|Maple Seed|Stranglethorn Seed|
        Ashwood Seed|Hornbeam Seed|Ironwood Seed|Infernal Stone|Demonic Figurine|
        Flash Powder|Dust of Decay|Essence of Pain|Deathweed|
        Rough Arrow|Sharp Arrow|Jagged Arrow|Light Shot|Heavy Shot|Solid Shot
    ]]):gmatch("[^|]+") do
        name = name:gsub("^%s+", ""):gsub("%s+$", "")
        if name ~= "" then STAPLES[name] = true end
    end

    -- true / false, and where that came from ("seen" or "list")
    function VendorStock.Unlimited(id)
        local v = DB.vendor[id]
        if v then return not v.lim, "seen" end
        local name = GetItemInfo(id)
        if not name and C_Item and C_Item.GetItemNameByID then name = C_Item.GetItemNameByID(id) end
        if name and STAPLES[name] then return true, "list" end
        return false
    end

    -- should AH -> AH flips be hidden for this item?
    function VendorStock.HideArb(id)
        if DB.settings.hideVendorArb == false then return false end
        return (VendorStock.Unlimited(id))
    end
end

-- Gray (poor) items: no use to anyone but a vendor - never suggested for the AH, valued at the vendor price
local function IsJunk(id)
    return ItemQuality(id) == 0
end

local function BestArbitrage(id)
    if IsJunk(id) then return nil end -- reselling grays on an AH isn't a real market
    local best
    local vendorItem = VendorStock.HideArb(id)
    for _, a in ipairs({ "Faction", "Neutral", "BMAH" }) do
        local ea = Entry(a, id)
        if ea and ea.p > 0 and not (vendorItem and a ~= "BMAH") then
            for _, b in ipairs({ "Faction", "Neutral" }) do
                local eb = (a ~= b) and Entry(b, id)
                local sb, _, why, paid = nil, nil, nil, nil
                if eb then sb, _, why, paid = SellRef(b, id) end
                if eb and why ~= "nodemand" and not IsOutlier(id, min(ea.p, eb.p), max(ea.p, eb.p), (eb.p >= ea.p) and eb or ea) then
                    local net = sb * (1 - CUT[b]) - ea.p
                    if not best or net > best.net then
                        best = { buy = a, sell = b, pa = ea.p, pb = sb, net = net, pct = net / ea.p, qa = ea.q, proven = paid ~= nil, why = why }
                    end
                end
            end
        end
    end
    if best and best.net >= DB.settings.minProfit and best.pct * 100 >= DB.settings.minPct and Flip.OK(id, best.net, best.qa) then
        return best
    end
end
Flip.Arb = BestArbitrage -- (for code outside this block: the top sellers)
Flip.ARROW = "|TInterface\\Icons\\Misc_ArrowLUp:14:14:0:0:64:64:5:59:5:59|t" -- the game's green up arrow icon (border trimmed)

-- Where to sell: price after the cut, minus the deposits you'd expect to lose to reposts there.
-- From how fast it sells on each AH (sales seen between scans), the chance one listing sells within
-- your posting time; a slow AH means more reposts, each losing its deposit (expected postings = 1/chance).
-- Returns best AH, its expected net each, the other's, a suspect (overpriced) AH, and the details
-- { [kind] = { net = after cut, chance = sells within one posting (nil: unknown), lost = deposits expected } }.
local function BestSell(id)
    if IsJunk(id) then return nil end -- grays go to a vendor
    local best, bestNet, otherNet, bestScore
    local f, n = Entry("Faction", id), Entry("Neutral", id)
    local suspect
    if f and n then
        if IsOutlier(id, f.p, n.p, n) then suspect = "Neutral" elseif IsOutlier(id, n.p, f.p, f) then suspect = "Faction" end
    end
    local info = {}
    local hours = DUR_HOURS[DB.settings.duration or 3] or 24
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        local e = Entry(kind, id)
        if e and kind ~= suspect then
            local price = SellRef(kind, id)
            local net = price * (1 - CUT[kind])
            local chance = Flow.Chance(kind, id, 1, price, hours)
            local lost = 0
            if chance then
                local _, dN = Deposit(kind, id)
                local depEach = dN and dN / BULK or 0
                lost = (1 / max(0.15, chance) - 1) * depEach -- at most ~6 postings counted
            end
            info[kind] = { net = net, chance = chance, lost = lost }
            local exp = net - lost
            -- which AH: weighed by how likely a listing sells there within one posting (an AH where it
            -- rarely sells loses even with the higher price; unknown counts as so-so). The values shown
            -- stay the real price after the cut and deposits.
            local score = exp * (chance and (0.4 + 0.6 * chance) or 0.7)
            info[kind].score = score
            if not bestScore or score > bestScore then
                otherNet = bestNet
                best, bestNet, bestScore = kind, exp, score
            else
                otherNet = exp
            end
        end
    end
    return best, bestNet, otherNet, suspect, info
end
PriceHist.BestSell = BestSell -- (used by the bags, outside this section)

-- Is it worth taking to the AH at all? Only when what the AH pays - after its cut and the deposits
-- you'd expect to lose to reposts (net: BestSell's) - beats a vendor by 25% or more. Close to the
-- vendor price, the AH means a deposit, a wait and a chance it comes back: vendor it.
-- true: worth it; false: vendor it; nil: no AH price known (or no vendor price), so no call.
PriceHist.VENDOR_EDGE = 1.25
function PriceHist.AHWorth(id, net)
    local vendor = VendorSellPrice(id) or 0
    if vendor <= 0 then return nil end
    if IsJunk(id) then return false, 0, vendor end
    if net == nil then net = select(2, BestSell(id)) end
    if not net then return nil end
    return net >= vendor * PriceHist.VENDOR_EDGE, net, vendor
end

-- Similar items worth flipping: when you sell something, up to 5 items of the same kind
-- (same item class and subclass, e.g. cooking meats and eggs) with a big gap between the AHs.
do
    local kindOf = {}    -- id -> "class:subclass" (cached)
    local cache = {}     -- last result per item, recomputed every 30 s
    local function Kind(id)
        local k = kindOf[id]
        if k == nil then
            local _, _, _, _, _, classID, subID = GetItemInfoInstant(id)
            k = classID and (classID .. ":" .. (subID or 0)) or false
            kindOf[id] = k
        end
        return k
    end
    Similar.Kind = Kind

    function Similar.Find(id, maxN)
        maxN = maxN or 5
        local c = cache[id]
        if c and time() - c.t < 30 then return c.list end
        local list, kind = {}, Kind(id)
        if kind then
            local seen, now = {}, time()
            for _, ah in ipairs({ "Faction", "Neutral" }) do
                for other, e in pairs(Market(ah).items or {}) do
                    if other ~= id and not seen[other] and e.t and now - e.t < 86400 and Kind(other) == kind then
                        seen[other] = true
                        local b = BestArbitrage(other)
                        -- a big gap only: at least 25% after the cut (or your own threshold if higher), and
                        -- real demand where it'd be sold: purchases seen there, or it sells steadily and the
                        -- markup isn't extreme
                        if b and b.buy ~= "BMAH" and b.pct * 100 >= max(25, DB.settings.minPct) then
                            local r, n = Flow.Rate(b.sell, other)
                            local perDay = (r and n >= 2) and r * 24 or 0
                            if b.proven or (perDay >= 2 and b.pct <= 1) then
                                -- what you could realistically sell in a day, at most 20
                                local units = min(b.qa or 1, 20, max(1, perDay))
                                b.id, b.score = other, b.net * units
                                list[#list + 1] = b
                            end
                        end
                    end
                end
            end
            table.sort(list, function(a, b2) return a.score > b2.score end)
            for i = #list, maxN + 1, -1 do list[i] = nil end
        end
        cache[id] = { t = time(), list = list }
        return list
    end
end

local TIME_LEFT = { [0] = "<30m", [1] = "30m-2h", [2] = "2h-12h", [3] = ">12h" }

Header = function(tt, text)
    tt:AddLine(text, 1, 0.82, 0)
end

Row = function(tt, left, right, dim)
    local l = dim and 0.6 or 0.9
    tt:AddDoubleLine("  " .. left, right, l, l, l, 1, 1, 1)
end

local function Gain(c)
    return (c >= 0 and "|cff00ff00+" or "|cffff5555-") .. Money(math.abs(c)) .. "|r"
end

local SHORT = { Faction = "Faction AH", Neutral = "Neutral AH", BMAH = "Black Market", Vendor = "Vendor" }
-- Tooltip colours for the auction houses: faction = green, neutral = yellow.
local AH_COLOR = { Faction = "|cff40ff40", Neutral = "|cffffff40" }
AHName = function(kind)
    local name = SHORT[kind] or kind
    return AH_COLOR[kind] and (AH_COLOR[kind] .. name .. "|r") or name
end

-- All flips worth showing for an item: AH->AH (incl. Black Market) and Vendor->AH.
local function CollectFlips(id)
    local flips = {}
    local arb = BestArbitrage(id)
    if arb then
        flips[#flips + 1] = { from = arb.buy, to = arb.sell, pa = arb.pa, pb = arb.pb, net = arb.net,
                              pct = arb.pct, qa = arb.qa, single = (arb.buy == "BMAH") }
    end
    local v = not IsJunk(id) and DB.vendor[id]
    if v then
        local best
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local e = Entry(kind, id)
            if e and not IsOutlier(id, v.p, e.p, e) then
                local sb = SellRef(kind, id)
                local net = sb * (1 - CUT[kind]) - v.p
                if not best or net > best.net then
                    best = { from = "Vendor", to = kind, pa = v.p, pb = sb, net = net, pct = net / v.p, v = v }
                end
            end
        end
        if best and best.net > 0 and best.pct * 100 >= DB.settings.minPct and Flip.OK(id, best.net, v.lim) then
            flips[#flips + 1] = best
        end
    end
    -- AH listings below what a vendor pays: buy and sell to the vendor (no cut, no deposit, no wait)
    local sp = VendorSellPrice(id)
    if sp and sp > 0 then
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local e = Entry(kind, id)
            if e and e.p < sp and Flip.OK(id, sp - e.p, e.q) then
                flips[#flips + 1] = { from = kind, to = "Vendor", pa = e.p, pb = sp, net = sp - e.p, pct = (sp - e.p) / e.p, qa = e.q }
            end
        end
    end
    return flips
end

-- read-only access for the test harness (no effect in game)
ForeverPricesDebug = { SellRef = SellRef, BestArbitrage = BestArbitrage, BestSell = BestSell,
    CollectFlips = CollectFlips, IsOutlier = IsOutlier, Entry = Entry, PriceHist = PriceHist, Flow = Flow,
    Series = Series, Chart = Chart, Market = Market, Similar = Similar, Queue = Queue, ScanInfo = scanInfo, ScanState = function() return scanState, currentAH end, Ledger = function() return ledger end, MyLots = function(id) return MyLots(id) end, Undercut = Undercut, BagValue = BagValue, Drops = Drops, MinimapButton = MinimapButton }

-- A mini price chart in the tooltip, right after an AH's name on its price line: that AH's lowest price
-- over the last 5 days (its scans, up to 28 points), in the AH's colour, a dot on the latest. The tooltip
-- is made just wide enough for it. -> the width that line needs, or nil when there's too little to draw
local SPARK_RGB = { Faction = { 0.25, 1, 0.25 }, Neutral = { 1, 1, 0.25 } }
function PriceHist.Spark(tt, n, kind, id)
    local name = tt.GetName and tt:GetName()
    local left = name and _G[name .. "TextLeft" .. n]
    local right = name and _G[name .. "TextRight" .. n]
    if type(left) ~= "table" or type(right) ~= "table" or not left.GetStringWidth then return nil end
    local now = time()
    local pts = {}
    for _, pt in ipairs(Series.Get(kind, id)) do
        if pt.t >= now - 5 * 86400 and (pt.q or 0) > 0 then pts[#pts + 1] = pt end
    end
    local e = Entry(kind, id)
    if e and e.p and (e.q or 1) > 0 and (#pts == 0 or (e.t or 0) > pts[#pts].t) then pts[#pts + 1] = { t = e.t or now, p = e.p } end
    if #pts < 2 then return nil end
    -- at most 28 points, evenly picked, the last always kept
    if #pts > 28 then
        local keep = {}
        for i = 1, 28 do keep[i] = pts[floor(1 + (i - 1) * (#pts - 1) / 27 + 0.5)] end
        pts = keep
    end
    local W, H = 56, 11
    tt.fpSparks = tt.fpSparks or {}
    local sp = tt.fpSparks[kind]
    if not sp then
        sp = CreateFrame("Frame", nil, tt)
        sp:SetSize(W, H)
        sp.bg = sp:CreateTexture(nil, "BACKGROUND")
        sp.bg:SetAllPoints()
        sp.bg:SetColorTexture(1, 1, 1, 0.07)
        sp.lines = {}
        sp.dot = sp:CreateTexture(nil, "OVERLAY")
        sp.dot:SetSize(3, 3)
        sp.dot:SetColorTexture(1, 1, 1, 1)
        tt.fpSparks[kind] = sp
        if not tt.fpSparkHooked and tt.HookScript then
            tt.fpSparkHooked = true
            tt:HookScript("OnTooltipCleared", function(self)
                for _, s2 in pairs(self.fpSparks or {}) do s2:Hide() end
                -- the width it was given for them: back to normal for the next tooltip
                if self.fpWide and self.SetMinimumWidth then self:SetMinimumWidth(0) self.fpWide = nil end
            end)
        end
    end
    sp:ClearAllPoints()
    sp:SetPoint("LEFT", left, "RIGHT", 8, 0)
    local lo, hi = math.huge, 0
    for _, pt in ipairs(pts) do lo = min(lo, pt.p) hi = max(hi, pt.p) end
    if hi <= lo then hi = lo + 1 end
    local t0, t1 = pts[1].t, pts[#pts].t
    if t1 <= t0 then t1 = t0 + 1 end
    local function XY(pt) return (pt.t - t0) / (t1 - t0) * (W - 2) + 1, (pt.p - lo) / (hi - lo) * (H - 2) + 1 end
    local c = SPARK_RGB[kind] or { 1, 1, 1 }
    for i = 1, #pts - 1 do
        local ln = sp.lines[i]
        if not ln then
            ln = sp:CreateLine(nil, "ARTWORK")
            ln:SetTexture("Interface\\Buttons\\WHITE8X8")
            ln:SetThickness(1.2)
            sp.lines[i] = ln
        end
        local x1, y1 = XY(pts[i])
        local x2, y2 = XY(pts[i + 1])
        ln:SetStartPoint("BOTTOMLEFT", sp, x1, y1)
        ln:SetEndPoint("BOTTOMLEFT", sp, x2, y2)
        ln:SetVertexColor(c[1], c[2], c[3], 0.95)
        ln:Show()
    end
    for i = #pts, #sp.lines do sp.lines[i]:Hide() end
    local lx, ly = XY(pts[#pts])
    sp.dot:ClearAllPoints()
    sp.dot:SetPoint("CENTER", sp, "BOTTOMLEFT", lx, ly)
    sp:Show()
    local lw, rw = left:GetStringWidth(), right:GetStringWidth()
    if type(lw) ~= "number" or type(rw) ~= "number" then return nil end
    return lw + 8 + W + 12 + rw + 24
end

-- Your bags, the reagent bag included (it's bag 5 on this client; the old loops stopped at 4 and
-- never saw Gromsblood and other herbs kept there)
function PriceHist.LastBag()
    if Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag then return Enum.BagIndex.ReagentBag end
    return NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
end

-- Simple mode (on unless switched off): short, plain tooltips and panels. Shift shows everything.
function PriceHist.Simple() return not (DB and DB.settings and DB.settings.simple == false) end

-- The short item tooltip: the prices, where to sell, and anything you must know. Nil when there's
-- nothing on the AHs to show (then the full tooltip handles it).
function PriceHist.SimpleTooltip(tt, id)
    local f, n = Entry("Faction", id), Entry("Neutral", id)
    if not (f or n) then return nil end
    tt:AddLine(" ")
    tt:AddLine("ForeverPrices", 0.2, 0.8, 1)
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        local e, m = Entry(kind, id)
        if e then
            local word = ""
            local typical = PriceHist.Typical(kind, id)
            if typical then
                local r = e.p / typical
                if r > 1.10 then word = " |cffff8080(higher than usual)|r"
                elseif r < 0.90 then word = " |cff40ff40(lower than usual)|r" end
            end
            Row(tt, AHName(kind), Money(e.p) .. word)
        elseif m and m.scan then
            Row(tt, AHName(kind), "|cff888888none for sale|r")
        end
    end
    local vendor = VendorSellPrice(id) or 0
    if vendor > 0 then Row(tt, "Vendor pays", Money(vendor)) end
    -- the one thing to do with it (not an AH where it keeps coming back unsold)
    local best, bestNet, _, _, info = BestSell(id)
    if best and PriceHist.Sink(id, best) then
        local other = best == "Faction" and "Neutral" or "Faction"
        local oi = info and info[other]
        if oi and not PriceHist.Sink(id, other) then best, bestNet = other, oi.net - (oi.lost or 0)
        else best = nil if vendor > 0 then tt:AddLine("|cffffd100Best:|r sell it to a vendor. It doesn't sell on the AH.", 1, 1, 1, true) end end
    end
    if ItemQuality(id) == 0 then
        tt:AddLine("|cffffd100Best:|r sell it to a vendor. It's gray junk.", 1, 1, 1, true)
    elseif best and PriceHist.AHWorth(id, bestNet) == false then
        tt:AddLine("|cffffd100Best:|r sell it to a vendor. The AH pays about the same.", 1, 1, 1, true)
    elseif best then
        tt:AddLine(format("|cffffd100Best:|r sell on the %s. You get about %s each.", LABEL[best] or best, Money(floor(bestNet + 0.5))), 1, 1, 1, true)
    end
    -- it keeps not selling
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        local a = PriceHist.Sink(id, kind)
        if a then
            tt:AddLine(format("|cffff6060Careful:|r it didn't sell the last %d times on the %s. That cost you %s.", a.streak, LABEL[kind] or kind, Money(a.lost or 0)), 1, 1, 1, true)
            tt:AddLine("Try this: " .. PriceHist.SinkAdvice(id, kind) .. ".", 0.8, 0.8, 0.8, true)
        end
    end
    -- buy cheap on one side, sell on the other
    local flips = CollectFlips(id)
    if flips[1] then
        local x = flips[1]
        local from = x.from == "Vendor" and "buy from a vendor" or ("buy on the " .. (LABEL[x.from] or x.from))
        local to = x.to == "Vendor" and "sell to a vendor" or ("sell on the " .. (LABEL[x.to] or x.to))
        tt:AddLine(format("|cff40ff40Flip it:|r %s, %s. You make about %s each.", from, to, Money(floor(x.net + 0.5))), 1, 1, 1, true)
    end
    -- what you have and what you paid
    local stock, spent = 0, 0
    for _, lot in ipairs(PriceHist.MyLots and PriceHist.MyLots(id) or {}) do stock, spent = stock + lot.q, spent + lot.q * lot.u end
    if stock > 0 then
        local line = format("You have %d. You paid %s each.", stock, Money(floor(spent / stock + 0.5)))
        if best and bestNet then
            local gain = bestNet * stock - spent
            line = line .. format(" Selling them now: %s %s.", gain >= 0 and "|cff40ff40profit" or "|cffff6060loss", Money(floor(math.abs(gain) + 0.5)) .. "|r")
        end
        tt:AddLine(line, 0.9, 0.9, 0.9, true)
    end
    if Drops and Drops.OpenValue then
        local opened = Drops.OpenValue(id)
        if opened and opened >= 1 then tt:AddLine(format("Open it: about %s inside.", Money(floor(opened + 0.5))), 0.9, 0.9, 0.9, true) end
    end
    tt:AddLine("Hold Shift for more", 0.45, 0.45, 0.45)
    return true
end

local function AddTooltipLines(tt, id)
    if not realmDB then return end
    if OwnedTip and OwnedTip(tt, id) then return end
    local shift = IsShiftKeyDown()
    if not shift and PriceHist.Simple() and PriceHist.SimpleTooltip(tt, id) then return end
    local best, bestNet, otherNet, suspect, info = BestSell(id)

    -- Gather price rows
    local rows, any = {}, false
    for _, kind in ipairs({ "Faction", "Neutral", "BMAH" }) do
        local e, m = Entry(kind, id)
        if e then
            any = true
            local right
            if kind == "BMAH" then
                right = shift and format("%s |cff888888next bid, %d bids, %s left (%s)|r", Money(e.p), e.nb or 0, TIME_LEFT[e.tl] or "?", Ago(e.t))
                    or format("%s |cff888888bid (%s)|r", Money(e.p), Ago(e.t))
            else
                local lotText = e.lot and format(" |cffffd100each (%d for %s)|r", e.lot, Money(e.lp)) or ""
                -- typical price: arrow when today's lowest is clearly above/below it
                local typical, days = PriceHist.Typical(kind, id)
                local trend = ""
                if typical then
                    local r = e.p / typical
                    if r > 1.10 then trend = format(" |cffff8080up|r |cff888888(typ. %s)|r", Money(typical))
                    elseif r < 0.90 then trend = format(" |cff40ff40down|r |cff888888(typ. %s)|r", Money(typical))
                    elseif shift then trend = format(" |cff888888typ. %s|r", Money(typical)) end
                end
                local listed = e.q and (e.qn and format("%s listed, %s near lowest", Num(e.q), Num(e.qn)) or format("%s listed", Num(e.q))) or "?"
                local flow = Flow.Text(kind, id)
                if flow then listed = listed .. ", sells " .. flow end
                right = shift and format("%s%s%s |cff888888%s (%s)|r", Money(e.p), lotText, trend, listed, Ago(e.t))
                    or format("%s%s%s |cff888888(%s)|r", Money(e.p), lotText, trend, Ago(e.t))
            end
            if kind == suspect then right = right .. " |cffff8080likely overpriced|r" end
            rows[#rows + 1] = { AHName(kind), right, nil, kind ~= "BMAH" and kind or nil }
        elseif m.scan then
            rows[#rows + 1] = { AHName(kind), format("|cff666666not listed|r"), true }
        end
    end
    -- how long it takes to sell on each AH (listing to sale)
    if any and PriceHist.SaleTimeText then
        local parts = {}
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local t = PriceHist.SaleTimeText(id, kind, not shift)
            if t then parts[#parts + 1] = (kind == "Faction" and "|cff40ff40F|r " or "|cffffff40N|r ") .. t end
        end
        if #parts > 0 then rows[#rows + 1] = { "Sells in", table.concat(parts, "  ") } end
    end
    -- openable (clams, crates, lockboxes): what's inside and what that's worth
    local openRow
    if Drops and Drops.OpenValue then
        local opened, locked, list = Drops.OpenValue(id)
        if opened and opened >= 1 then
            local parts = {}
            for i, x in ipairs(list) do
                if i > (shift and 8 or 3) then break end
                parts[#parts + 1] = format("%s %s%%", ((DB.names and DB.names[x.id]) or (GetItemInfo and GetItemInfo(x.id)) or ("item " .. x.id)), x.p >= 0.1 and format("%.0f", x.p * 100) or format("%.1f", x.p * 100))
            end
            local can = Drops.CanOpen(locked)
            openRow = { "Opened", format("~%s %s|cff888888(%s%s)|r", Money(floor(opened + 0.5)),
                can and "" or "|cffff8080needs lockpicking|r ", table.concat(parts, ", "), #list > #parts and ", ..." or "") }
        end
    end
    if openRow then rows[#rows + 1] = openRow end
    if not any then
        if openRow then
            tt:AddLine(" ")
            tt:AddLine("ForeverPrices", 0.2, 0.8, 1)
            Row(tt, openRow[1], openRow[2])
        end
        if StatsTooltip then StatsTooltip(tt, id, shift, true) end
        return
    end
    local v = DB.vendor[id]
    if v then
        rows[#rows + 1] = { "Vendor price", Money(v.p) .. (v.lim and format(" |cffff8080(%d in stock)|r", v.lim) or "") }
    elseif VendorStock.HideArb(id) then
        rows[#rows + 1] = { "Vendor price", "|cff888888sold by vendors - open one to learn the price|r" }
    end

    tt:AddLine(" ")
    tt:AddLine("ForeverPrices", 0.2, 0.8, 1)

    -- Section 1: Prices
    Header(tt, "Prices")
    local wide
    for _, r in ipairs(rows) do
        Row(tt, r[1], r[2], r[3])
        if r[4] and tt.NumLines then
            local ok, need = pcall(PriceHist.Spark, tt, tt:NumLines(), r[4], id)
            if ok and need then wide = max(wide or 0, need) end
        end
    end
    if wide and tt.SetMinimumWidth then tt:SetMinimumWidth(floor(wide + 0.5)) tt.fpWide = true end
    -- postings that keep ending unsold here: what they cost you, and what to try instead
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        local l1, l2 = PriceHist.SinkLine(id, kind)
        if l1 then tt:AddLine(l1, 1, 1, 1, true) tt:AddLine("  " .. l2, 0.7, 0.7, 0.7, true) end
    end
    if ItemQuality(id) == 0 then
        local sp = VendorSellPrice(id) or 0
        Row(tt, "Sell to", format("|cff00ff00Vendor|r %s |cff888888(gray: no use on the AH)|r", Money(sp)))
    elseif best then
        local vendorSell = select(11, GetItemInfo(id))
        if vendorSell and vendorSell > 0 and PriceHist.AHWorth(id, bestNet) == false then
            -- the AH pays no more than a vendor, or only a little: not worth a deposit and the wait
            Row(tt, "Sell to", format("|cff00ff00Vendor|r %s%s", Money(vendorSell), bestNet > vendorSell
                and format(" |cff888888(the AH: ~%s after cut and deposits - too close)|r", Money(floor(bestNet + 0.5))) or ""))
        else
            local extra = ""
            if shift and otherNet and otherNet > 0 then
                extra = format(" |cff888888(%+.0f%% vs other AH)|r", (bestNet / otherNet - 1) * 100)
            end
            local inf = info and info[best]
            local after = (inf and inf.lost >= 1) and format(" after cut and ~%s expected lost deposits", Money(floor(inf.lost + 0.5))) or " after cut"
            local chance = (inf and inf.chance) and format(" |cff888888(~%d%% sell within a posting)|r", floor(inf.chance * 100 + 0.5)) or ""
            Row(tt, "Sell on", format("%s %s%s%s%s", AHName(best), Money(floor(bestNet + 0.5)), after, chance, extra))
            -- when the other AH pays more per sale but sells too slowly to be worth it
            local other = best == "Faction" and "Neutral" or "Faction"
            local oi = info and info[other]
            if oi and inf and oi.net > inf.net and oi.chance then
                Row(tt, "  not " .. AHName(other), format("|cff888888pays %s, but only ~%d%% sell within a posting there|r",
                    Money(floor(oi.net + 0.5)), floor(oi.chance * 100 + 0.5)), true)
            end
        end
    end

    -- Section 2: Flips
    local flips = CollectFlips(id)
    if #flips > 0 then
        Header(tt, "Flips")
        for _, f in ipairs(flips) do
            local right
            if f.single then
                right = format("%s |cff888888(1 bid)|r", Gain(f.net))
            elseif not Stackable(id) then
                right = format("%s each", Gain(f.net))
                f.single = true -- no "for 20" details either
            else
                local n = (f.qa and f.qa > 0 and f.qa < BULK) and f.qa or BULK -- can't buy more than are listed
                right = format("%s each, %s per %d", Gain(f.net), Gain(f.net * n), n)
            end
            Row(tt, format("%s > %s", AHName(f.from), AHName(f.to)), right)
            if shift then
                Row(tt, format("  buy %s, sell %s", Money(f.pa), Money(f.pb)),
                    f.to == "Vendor" and format("no cut, %+.0f%%", f.pct * 100) or format("%d%% cut, %+.0f%%", CUT[f.to] * 100, f.pct * 100), true)
                if not f.single and f.to ~= "Vendor" then
                    local _, dN, est = Deposit(f.to, id)
                    if dN then
                        Row(tt, format("  deposit for %d (%s)%s", BULK, DUR_LABEL[DB.settings.duration], est and " est." or ""),
                            Money(dN) .. " |cff888888refunded on sale|r", true)
                    end
                end
                if f.qa and not f.single then
                    Row(tt, format("  %d listed, only the cheapest at this price", f.qa), "", true)
                end
                if f.v and f.v.lim then
                    Row(tt, format("  vendor has only %d in stock", f.v.lim), "", true)
                end
            end
        end
    end

    if StatsTooltip then StatsTooltip(tt, id, shift, false) end

    if shift then
        -- the latest scan against the one before, per AH
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local since, gap = Series.SinceText(kind, id)
            if since then Row(tt, format("%s last scan (vs %s before)", AHName(kind), gap), since, true) end
        end
        if Drops.ItemTooltip then pcall(Drops.ItemTooltip, tt, id) end
        tt:AddLine("Alt+Shift+click: price chart", 0.45, 0.45, 0.45)
    else
        tt:AddLine("Hold Shift for details", 0.45, 0.45, 0.45)
    end
end

HookTooltips = function()
    if TooltipDataProcessor and Enum and Enum.TooltipDataType then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tt, data)
            if tt == ShoppingTooltip1 or tt == ShoppingTooltip2 then return end
            if data and data.id then
                AddTooltipLines(tt, data.id)
                if tt == GameTooltip and Chart.HoverStar then pcall(Chart.HoverStar, tt, data.id) end
            end
        end)
    else
        local function hook(tt)
            tt:HookScript("OnTooltipSetItem", function(self)
                local _, link = self:GetItem()
                local id = link and GetItemInfoInstant(link)
                if id then
                    AddTooltipLines(self, id)
                    if self == GameTooltip and Chart.HoverStar then pcall(Chart.HoverStar, self, id) end
                end
            end)
        end
        hook(GameTooltip); hook(ItemRefTooltip)
    end
end

end

----------------------------------------------------------------------
-- Window: "AH price gaps" and "Vendor flips"
local QueueNameRefresh, Signed, ShowWindow
do
----------------------------------------------------------------------
local dealsFrame, ShowGaps, ShowFlips, ShowVendorSells
local OutlierNote
local view = { mode = "gaps", pct = 5, net = false }

local function FindGaps(minPct, netMode)
    local deals, minPrice, hidden = {}, DB.settings.minPrice, 0
    Flip.below = 0
    local vendorSkip, skipped = {}, 0
    for _, a in ipairs({ "Faction", "Neutral", "BMAH" }) do
        for id, ea in pairs(Market(a).items) do
            local isVendor = a ~= "BMAH" and ea.p >= minPrice and VendorStock.HideArb(id)
            if isVendor and not vendorSkip[id] then vendorSkip[id] = true skipped = skipped + 1 end
            if ea.p >= minPrice and not isVendor then
                for _, b in ipairs({ "Faction", "Neutral" }) do
                    local eb = (a ~= b) and Market(b).items[id]
                    if eb then
                        local raw = (eb.p - ea.p) / ea.p
                        local sb = SellRef(b, id)
                        local net = sb * (1 - CUT[b]) - ea.p
                        if ((netMode and net / ea.p) or raw) * 100 >= minPct then
                            if IsOutlier(id, min(ea.p, eb.p), max(ea.p, eb.p), (eb.p >= ea.p) and eb or ea) then
                                hidden = hidden + 1
                            elseif not Flip.OK(id, net, ea.qn or ea.q) then
                                Flip.below = Flip.below + 1
                            else
                                deals[#deals + 1] = { id = id, buy = a, sell = b, pa = ea.p, pb = sb, raw = raw, net = net }
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(deals, function(x, y) return x.net > y.net end)
    return deals, hidden, skipped
end

-- Vendor items that sell for more on an AH, after cut. Best AH per item.
local function FindFlips(minPct)
    local flips, hidden = {}, 0
    Flip.below = 0
    for id, v in pairs(DB.vendor) do
        local best
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local e = Entry(kind, id)
            if e and IsOutlier(id, v.p, e.p, e) then
                hidden = hidden + 1
            elseif e then
                local sb = SellRef(kind, id)
                local profit = sb * (1 - CUT[kind]) - v.p
                if not best or profit > best.profit then
                    best = { id = id, kind = kind, v = v, ah = e, sp = sb, profit = profit, pct = profit / v.p }
                end
            end
        end
        if best and best.pct * 100 >= minPct and not Flip.OK(id, best.profit, v.lim) then
            Flip.below = Flip.below + 1
        elseif best and best.pct * 100 >= minPct then
            best.d1, best.dN, best.est = Deposit(best.kind, id)
            flips[#flips + 1] = best
        end
    end
    table.sort(flips, function(x, y) return x.profit > y.profit end)
    return flips, hidden
end

local ShowTopSellers -- (below)
local COLS = {
    sinks = { { "Item", 4, 220 }, { "AH", 228, 64 }, { "Unsold in a row", 296, 104 }, { "Deposits lost", 404, 104 }, { "Try instead", 512, 352 } },
    topF  = { { "Item", 4, 220 }, { "Faction sold", 228, 94 }, { "Neutral sold", 326, 94 }, { "Neutral price", 424, 104 }, { "Faction lowest", 532, 146 },
              { "Faction price, 24h", 682, 178 }, { "You: posted/unsold/sold", 864, 146 } },
    topN  = { { "Item", 4, 220 }, { "Neutral sold", 228, 94 }, { "Faction sold", 326, 94 }, { "Faction price", 424, 104 }, { "Neutral lowest", 532, 146 },
              { "Neutral price, 24h", 682, 178 }, { "You: posted/unsold/sold", 864, 146 } },
    -- the AH's Top Sellers tab (narrower: inside the AH, next to its categories)
    tabF  = { { "Item", 4, 180 }, { "Faction sold", 188, 70 }, { "Neutral sold", 262, 70 }, { "Neutral price", 336, 88 }, { "Faction price", 428, 88 }, { "You", 520, 76 } },
    tabN  = { { "Item", 4, 180 }, { "Neutral sold", 188, 70 }, { "Faction sold", 262, 70 }, { "Faction price", 336, 88 }, { "Neutral price", 428, 88 }, { "You", 520, 76 } },
    -- your flips: bought, then sold
    flipped = { { "Item", 4, 220 }, { "Sold", 228, 70 }, { "You paid", 302, 130 }, { "You got", 436, 130 },
              { "Profit", 570, 130 }, { "Sold on", 704, 160 }, { "Last", 868, 110 } },
    -- the Sort "sell to vendor" (the window, then the AH's tab)
    vtop  = { { "Item", 4, 220 }, { "Neutral price", 228, 120 }, { "Faction price", 352, 120 }, { "Vendor pays", 476, 110 },
              { "Profit each", 590, 110 }, { "How many", 704, 80 }, { "Profit, all of them", 788, 170 } },
    vtab  = { { "Item", 4, 150 }, { "Neutral", 158, 78 }, { "Faction", 240, 78 }, { "Vendor pays", 322, 78 },
              { "Profit each", 404, 78 }, { "Qty", 486, 28 }, { "All", 516, 84 } },
    gaps  = { { "Item", 4, 230 }, { "Buy at", 240, 190 }, { "Sell at", 435, 190 }, { "Gap", 630, 50 }, { "Profit after cut: each / 20x", 685, 200 } },
    flips = { { "Item", 4, 200 }, { "Vendor buy", 208, 120 }, { "Sell at (AH price, listed)", 332, 200 },
              { "Deposit 1x / 20x", 536, 160 }, { "Profit after cut: each / 20x", 700, 180 } },
    vsell = { { "Item", 4, 220 }, { "Buy on AH (lowest)", 228, 190 }, { "Listed", 422, 90 },
              { "Vendor pays", 516, 120 }, { "Profit each (no cut)", 640, 200 } },
}

local function CreateDealsFrame()
    local f = CreateFrame("Frame", "ForeverPricesDeals", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(1050, 480)
    f:SetPoint("CENTER")
    f:SetMovable(true); f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetFrameStrata("HIGH")
    tinsert(UISpecialFrames, "ForeverPricesDeals")

    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.title:SetPoint("TOP", 0, -5)
    f.title:SetText("ForeverPrices")

    local function tab(text, x, mode, w)
        local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        b:SetSize(w or 130, 22)
        b:SetPoint("TOPLEFT", x, -28)
        b:SetText(text)
        b.mode, b.label = mode, text
        b:SetScript("OnClick", function() view.mode = mode; f:Refresh() end)
        f.tabs = f.tabs or {}
        f.tabs[#f.tabs + 1] = b
        return b
    end
    -- (one row: five tabs, then the top sellers' category and sort buttons on the right)
    f.tabGaps = tab("AH price gaps", 10, "gaps", 104)
    f.tabFlips = tab("Vendor flips", 118, "flips", 104)
    f.tabVSell = tab("AH -> Vendor", 226, "vsell", 104)
    -- the tabs are named for where you sell: "Top: Faction" holds what to buy on the Neutral AH and
    -- take to the Faction AH (the Neutral AH's list), and the other way round
    f.tabTopN = tab("Top: Faction", 340, "topN", 108)
    f.tabTopF = tab("Top: Neutral", 452, "topF", 108)
    -- top sellers: by gold traded (default - arrows and shot sell by the hundred thousand for copper) or units
    f.topSort = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    f.topSort:SetSize(180, 22)
    f.topSort:SetPoint("TOPRIGHT", -12, -28)
    f.topSort:SetScript("OnClick", function()
        Flip.NextSort()
        f:Refresh()
    end)
    f.topSort:Hide()
    -- and by category: a short list of the categories in the list (with sub-categories - cloth, herbs,
    -- metal & stone...), each with how many items; pick one to show only those
    f.topCat = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    f.topCat:SetSize(140, 22)
    f.topCat:SetPoint("RIGHT", f.topSort, "LEFT", -6, 0)
    f.topCat:Hide()
    f.catMenu = CreateFrame("Frame", nil, f, "BackdropTemplate")
    f.catMenu:SetPoint("TOPRIGHT", f.topCat, "BOTTOMRIGHT", 0, -2)
    f.catMenu:SetFrameStrata("DIALOG")
    if f.catMenu.SetBackdrop then
        f.catMenu:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
        f.catMenu:SetBackdropColor(0, 0, 0, 0.95)
    end
    f.catMenu.btns = {}
    f.catMenu:Hide()
    -- search the top sellers: any item seen on that AH, whatever the category, your minimum or how few sold
    f.topSearch = CreateFrame("EditBox", nil, f, "SearchBoxTemplate")
    f.topSearch:SetSize(130, 20)
    f.topSearch:SetPoint("RIGHT", f.topCat, "LEFT", -10, 0) -- (in the button row: over the headers it hid the last one)
    f.topSearch:SetAutoFocus(false)
    f.topSearch:HookScript("OnTextChanged", function()
        if view.mode == "topF" or view.mode == "topN" then
            ShowTopSellers(view.mode == "topN" and "Neutral" or "Faction")
        end
    end)
    f.topSearch:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    f.topSearch:Hide()
    f.topCat:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Category")
        GameTooltip:AddLine("Show only one category (or sub-category: cloth, herbs, metal & stone...) of the top sellers.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    f.topCat:SetScript("OnLeave", GameTooltip_Hide)
    f.topCat:SetScript("OnClick", function()
        if f.catMenu:IsShown() then f.catMenu:Hide() else ShowTopSellers(view.mode == "topN" and "Neutral" or "Faction", true) end
    end)

    f.info = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    f.info:SetPoint("TOPLEFT", 12, -56)
    f.info:SetPoint("RIGHT", -12, 0)
    f.info:SetJustifyH("LEFT")

    f.headers = {}
    for c = 1, 7 do
        local fs = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        f.headers[c] = fs
    end

    local sf = CreateFrame("ScrollFrame", nil, f, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 8, -110)
    sf:SetPoint("BOTTOMRIGHT", -30, 10)
    local content = CreateFrame("Frame", nil, sf)
    content:SetSize(1010, 10)
    sf:SetScrollChild(content)
    f.content, f.rows = content, {}

    function f:Refresh()
        if view.mode == "sinks" then PriceHist.ShowSinks() return end
        if view.mode == "flipped" then PriceHist.ShowFlipped() return end
        if view.mode == "flips" then ShowFlips() elseif view.mode == "vsell" then ShowVendorSells()
        elseif view.mode == "topF" then ShowTopSellers("Faction") elseif view.mode == "topN" then ShowTopSellers("Neutral")
        else ShowGaps() end
    end
    return f
end

-- Fill in names that were still loading when the list was drawn.
local nameRefreshQueued = false
local function RefreshRowNames()
    nameRefreshQueued = false
    -- the AH's Top Sellers tab
    local tw = Flip.topWin
    if tw and tw:IsShown() then
        for _, r in ipairs(tw.rows) do
            if r:IsShown() and r.itemID then r.cols[1]:SetText((r.cols.prefix or "") .. ColorName(r.itemID) .. (r.cols.suffix or "")) end
        end
    end
    if not dealsFrame or not dealsFrame:IsShown() then return end
    -- qualities arrived: rebuild so the outlier filter uses them - not the top sellers (they don't use
    -- it, and rebuilding them asks about thousands of items, whose answers came back and rebuilt them
    -- again: the game froze for seconds, over and over), and no list more than once in 5 s
    local top = view.mode == "topF" or view.mode == "topN"
    if qualityPending and not top and GetTime() - (Flip.lastFull or 0) >= 5 then
        Flip.lastFull = GetTime()
        dealsFrame:Refresh()
        return
    end
    for _, r in ipairs(dealsFrame.rows) do
        -- (keeping what follows the name - the top sellers' flip arrow was wiped as names loaded)
        if r:IsShown() and r.itemID then r.cols[1]:SetText((r.cols.prefix or "") .. ColorName(r.itemID) .. (r.cols.suffix or "")) end
    end
end

QueueNameRefresh = function()
    if nameRefreshQueued then return end
    nameRefreshQueued = true
    C_Timer.After(qualityPending and 1 or 0.3, RefreshRowNames) -- batch many arriving items into one redraw
end

-- Big lists (on unless switched off - easier to read and tap on a small screen): the window 30%
-- larger, bigger text, taller rows with the item's picture
function Flip.BigLists() return not (DB and DB.settings and DB.settings.bigLists == false) end
-- Big (for phones): everything ForeverPrices draws at this size - text, numbers, pictures, buttons
function Flip.UIScale() return Flip.BigLists() and 1.3 or 1 end
-- its own windows (the settings window stays as it is: 1.3 times would run off the screen)
C_Timer.NewTicker(1, function()
    if not DB then return end
    local sc = Flip.UIScale()
    for _, n in ipairs({ "ForeverPricesChart", "ForeverPricesCommands", "ForeverPricesFarm", "ForeverPricesMail" }) do
        local w = _G[n]
        if type(w) == "table" and w.GetScale and w.IsShown and w:IsShown() and math.abs((w:GetScale() or 1) - sc) > 0.01 then w:SetScale(sc) end
    end
end)
function Flip.Icon(id)
    local ic = C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)
    if not ic and GetItemIcon then ic = GetItemIcon(id) end
    if not ic then ic = select(10, GetItemInfo(id)) end
    return ic or 134400 -- (question mark until the game has it)
end

local function GetRow(f, i)
    local r = f.rows[i]
    if not r then
        r = CreateFrame("Button", nil, f.content)
        r:SetSize(1010, 16)
        r:SetPoint("TOPLEFT", 0, -(i - 1) * 16)
        r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(22, 22)
        r.icon:SetPoint("LEFT", 2, 0)
        r.icon:Hide()
        r.cols = {}
        for c = 1, 7 do
            local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            r.cols[c] = fs
        end
        r:SetScript("OnEnter", function(self)
            if not self.itemID then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(self.itemID)
            GameTooltip:Show()
        end)
        r:SetScript("OnLeave", GameTooltip_Hide)
        r.fpTab = f.isTab
        if f.isTab then -- (the AH's own row highlight, like its results list)
            local hl = r.GetHighlightTexture and r:GetHighlightTexture()
            if type(hl) == "table" and hl.SetAtlas then pcall(hl.SetAtlas, hl, "auctionhouse-ui-row-highlight") end
        end
        r:SetScript("OnClick", function(self)
            if self.itemID and IsModifiedClick("CHATLINK") then
                local _, link = GetItemInfo(self.itemID)
                if link then ChatEdit_InsertLink(link) end
            elseif self.itemID and (self.fpTab or view.mode == "topF" or view.mode == "topN") then
                -- the top sellers: at the AH, look it up on the Buy page; anywhere else (the "shadow AH"),
                -- its price chart on that AH
                if AuctionHouseFrame and AuctionHouseFrame:IsShown() and Chart.Find then
                    Chart.Find(self.itemID)
                elseif Chart.Show then
                    Chart.Show(self.itemID, view.mode == "topN" and "Neutral" or "Faction")
                end
            end
        end)
        f.rows[i] = r
    end
    return r
end

local function Layout(f, mode, cols)
    -- the tab you're on stands out
    for _, b in ipairs(f.tabs or {}) do
        local on = b.mode == mode
        b:SetText(on and ("|cffffffff> " .. b.label .. " <|r") or b.label)
        if on and b.LockHighlight then b:LockHighlight() elseif b.UnlockHighlight then b:UnlockHighlight() end
    end
    local big = Flip.BigLists()
    local pad = big and 28 or 0 -- room for the picture before the name
    cols = cols or COLS[mode]
    for c, spec in ipairs(cols) do
        f.headers[c]:ClearAllPoints()
        f.headers[c]:SetPoint("TOPLEFT", spec[2] + 8 + (c == 1 and pad or 0), f.headerY or -92)
        f.headers[c]:SetText(spec[1])
    end
    -- columns this list doesn't have: empty (another tab filled them)
    for c = #cols + 1, #f.headers do f.headers[c]:SetText("") end
    for _, r in ipairs(f.rows) do for c = #cols + 1, #r.cols do r.cols[c]:SetText("") end end
    for _, r in ipairs(f.rows) do
        for c, spec in ipairs(cols) do
            r.cols[c]:ClearAllPoints()
            r.cols[c]:SetPoint("LEFT", spec[2] + (c == 1 and pad or 0), 0)
            r.cols[c]:SetWidth(spec[3] - (c == 1 and pad or 0))
            if r.cols[c].SetFontObject then r.cols[c]:SetFontObject(big and GameFontHighlight or GameFontHighlightSmall) end
        end
    end
end

local function ScanLine()
    local t = {}
    for _, k in ipairs({ "Faction", "Neutral", "BMAH" }) do
        t[#t + 1] = format("%s: %s", LABEL[k], Ago(Market(k).scan))
    end
    return "Last full scans  -  " .. table.concat(t, "   ")
end

local function FillRows(f, list, mode, fill, cols)
    local shown = min(#list, MAX_DEAL_ROWS)
    local big = Flip.BigLists()
    local RH = big and 26 or 16
    if f.SetScale and not f.isTab then f:SetScale(big and 1.3 or 1) end
    for i = 1, shown do GetRow(f, i) end
    Layout(f, mode, cols)
    for i = 1, shown do
        local r = f.rows[i]
        r.itemID = list[i].id
        r:ClearAllPoints()
        r:SetPoint("TOPLEFT", 0, -(i - 1) * RH)
        r:SetHeight(RH)
        if big and r.itemID then r.icon:SetTexture(Flip.Icon(r.itemID)) r.icon:Show() else r.icon:Hide() end
        r.cols.suffix, r.cols.prefix = nil, nil -- what a list puts before/after the name (kept when names load)
        fill(r.cols, list[i])
        r:Show()
    end
    for i = shown + 1, #f.rows do f.rows[i]:Hide() end
    f.content:SetHeight(max(shown * RH, 10))
    f:Show()
end

function Flip.Note()
    local m = DB.settings.minFlip or 0
    if m <= 0 then return "" end
    return format("  |cff888888Min %s a flip (each x up to %d): %d below it left out - /fp minflip.|r", Money(m), Flip.Batch(), Flip.below)
end

OutlierNote = function(hidden)
    local s = Flip.Note()
    if hidden and hidden > 0 then
        s = format("\n|cffff8080%d hidden as likely overpriced|r (price spread too big for the item's quality, see /fp outlier).", hidden)
    end
    if qualityPending then s = s .. " |cff888888Checking item qualities, list updates in a moment...|r" end
    return s
end

Signed = function(c)
    return (c >= 0 and "|cff00ff00+|r" or "|cffff5555-|r") .. Money(math.abs(c))
end

ShowGaps = function()
    dealsFrame = dealsFrame or CreateDealsFrame()
    local f = dealsFrame
    if f.topSort then f.topSort:Hide() f.topCat:Hide() f.catMenu:Hide() f.topSearch:Hide() end
    qualityPending = false
    local list, hidden, vendorItems = FindGaps(view.pct, view.net)
    f.info:SetText(format("%s\nPrice gaps of %d%% or more (%s), min price %s. %d found. Cut: Faction %d%%, Neutral %d%%. Black Market = next bid. Shift-click a row to link it.",
        ScanLine(), view.pct, view.net and "after cut" or "raw price", Money(DB.settings.minPrice), #list,
        CUT.Faction * 100, CUT.Neutral * 100) .. OutlierNote(hidden)
        .. ((vendorItems or 0) > 0 and format("\n|cff888888%d items a vendor sells (unlimited) left out - see the Vendor flips tab.|r", vendorItems) or ""))
    FillRows(f, list, "gaps", function(c, d)
        c[1]:SetText(ColorName(d.id))
        c[2]:SetText(LABEL[d.buy] .. " " .. Money(d.pa))
        c[3]:SetText(LABEL[d.sell] .. " " .. Money(d.pb))
        c[4]:SetText(format("%+.0f%%", d.raw * 100))
        c[5]:SetText(Signed(d.net) .. ((d.buy ~= "BMAH" and Stackable(d.id)) and ("  /  " .. Signed(d.net * BULK)) or ""))
    end)
end

ShowFlips = function()
    dealsFrame = dealsFrame or CreateDealsFrame()
    local f = dealsFrame
    if f.topSort then f.topSort:Hide() f.topCat:Hide() f.catMenu:Hide() f.topSearch:Hide() end
    local n = 0
    for _ in pairs(DB.vendor) do n = n + 1 end
    qualityPending = false
    local list, hidden = FindFlips(view.pct)
    f.info:SetText(format("%s\nVendor items (%d recorded, open vendors to add more) that make %d%%+ after the AH cut. Best AH per item; hover for both. Deposit for %s auctions (%s = estimate, exact when you are at that AH). Deposits are refunded on sale, lost if it doesn't sell.",
        ScanLine(), n, view.pct, DUR_LABEL[DB.settings.duration], "|cffaaaaaa~|r") .. OutlierNote(hidden))
    FillRows(f, list, "flips", function(c, d)
        c[1]:SetText(ColorName(d.id))
        c[2]:SetText(Money(d.v.p) .. (d.v.lim and ("|cffff8080 (" .. d.v.lim .. " left)|r") or ""))
        c[3]:SetText(format("%s %s |cff888888x%s|r", d.kind == "Neutral" and "Neutral" or "Faction", Money(d.sp or d.ah.p), d.ah.q or "?"))
        c[4]:SetText(format("%s%s / %s", d.est and "|cffaaaaaa~|r" or "", Money(d.d1), Money(d.dN)))
        c[5]:SetText(Signed(d.profit) .. "  /  " .. Signed(d.profit * BULK))
    end)
end

-- AH listings priced below what a vendor pays for the item.
local function FindVendorSells()
    local list, unknown = {}, 0
    Flip.below = 0
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        for id, e in pairs(Market(kind).items) do
            local sp = DB.sellp and DB.sellp[id]
            if sp and e.p < sp and not SellPriceLoader.checked[id] then sp = VendorSellPrice(id) end
            if not sp then
                unknown = unknown + 1
            elseif sp > 0 and e.p < sp and not Flip.OK(id, sp - e.p, e.q) then
                Flip.below = Flip.below + 1
            elseif sp > 0 and e.p < sp then
                list[#list + 1] = { id = id, kind = kind, p = e.p, q = e.q, sp = sp, profit = sp - e.p }
            end
        end
    end
    table.sort(list, function(a, b) return a.profit > b.profit end)
    return list, unknown
end

ShowVendorSells = function()
    dealsFrame = dealsFrame or CreateDealsFrame()
    local f = dealsFrame
    if f.topSort then f.topSort:Hide() f.topCat:Hide() f.catMenu:Hide() f.topSearch:Hide() end
    local list, unknown = FindVendorSells()
    f.info:SetText(format("%s\nAH listings priced below what a vendor pays for them: buy, then sell to any vendor. No AH cut, no deposit, no waiting. Only the cheapest listing is known - check how many are at that price.%s",
        ScanLine(), unknown > 0 and format("\n|cff888888Vendor prices still loading for %s items - this list grows as they load.|r", Num(unknown)) or "") .. Flip.Note())
    FillRows(f, list, "vsell", function(c, d)
        c[1]:SetText(ColorName(d.id))
        c[2]:SetText(AHName(d.kind) .. " " .. Money(d.p))
        c[3]:SetText(Num(d.q or 0))
        c[4]:SetText(Money(d.sp))
        c[5]:SetText(Signed(d.profit) .. format(" |cff888888(%+.0f%%)|r", d.profit / d.p * 100))
    end)
end

-- What sold most on one AH in the last 24 hours: units bought (estimated from your scans - listings
-- that vanished and were bought, not the ones that expired, were cancelled or reposted cheaper; full
-- scans tell them apart), with the price now, what buyers have paid and the day's price move (the
-- middle prices, like the farm list's winners).
-- how the top sellers are ordered: "flips" (worth flipping first, then yours, then by gold traded),
-- "units" (the whole list by units sold) or "gold" (the whole list by gold traded)
function Flip.TopSort()
    local m = DB.settings.topSort
    if m == "units" or m == "gold" or m == "both" or m == "vendor" then return m end
    if DB.settings.topByUnits then return "units" end -- (the old setting)
    return "flips"
end

-- the Sort button: best flips -> sell to vendor -> sells on both AHs -> most sold -> most gold -> ...
function Flip.NextSort()
    local m = Flip.TopSort()
    DB.settings.topSort = ({ flips = "vendor", vendor = "both", both = "units", units = "gold" })[m]
    DB.settings.topByUnits = nil
end

-- listings of one item under what a vendor pays (sp): how many, and the profit if you buy them all
-- and sell them to a vendor. The full scan's price levels when they're from the latest price; else
-- only the lowest price is known (a quick scan or a search): the ones near it.
function Flip.UnderVendor(e, sp)
    local lv = (e.d and e.dT and e.t and e.dT >= e.t - 60) and Flow.ParseLevels(e.d)
    if lv and #lv > 0 then
        local units, total = 0, 0
        for _, l in ipairs(lv) do
            if l.p < sp then units, total = units + l.c, total + (sp - l.p) * l.c end
        end
        if units > 0 then return units, total, true end
    end
    -- only the lowest price is known, plus how many are listed within 5% of it: those are all under
    -- the vendor price only if 5% over the lowest still is - else just the one at the lowest is sure
    -- (Dec 17: Toughened Leather Armor 7s 40c, vendor 7s 43c - "24" counted ones up to 7s 77c)
    local units = (e.qn and e.qn > 0 and e.p * 1.05 < sp) and e.qn or 1
    return units, (sp - e.p) * units, false
end

local function FindTopSellers(kind, query)
    local m = Market(kind)
    -- the same list for a minute unless something it depends on changed (it goes through every item
    -- seen on that AH - thousands)
    local key = table.concat({ kind, tostring(m.scan), query or "", DB.settings.minFlip or 0, Flip.Batch(), Flip.TopSort(), DB.statsGen or 0 }, "|")
    Flip.topCache = Flip.topCache or {}
    local c = Flip.topCache[key]
    if c and GetTime() - c.at < 60 then
        Flip.below = c.below
        return c.list
    end
    local list = {}
    Flip.below = 0
    -- yours on this AH: how many times you posted it, it came back unsold, and you sold it
    local mine = PriceHist.YourCounts(kind)
    local function entry(id, sold, before, nowP)
        local e = m.items[id]
        local v = m.vel and m.vel[id]
        -- gold that changed hands: the units at what buyers paid (else the day's middle price)
        local each = (v and v.rp) or ((before and nowP) and (before + nowP) / 2) or nowP or before or (e and e.p) or 0
        local _, cName, sName, _, _, cID, sID = GetItemInfoInstant(id)
        return { id = id, sold = sold or 0, before = before, now = nowP, e = e, paid = v and v.rp, gold = (sold or 0) * each,
            nobuy = Drops.NoBuyers and Drops.NoBuyers(kind, id), you = mine[id],
            cID = cID or -1, sID = sID or -1, cName = cName or (cID and ("Category " .. cID)) or "Other", sName = sName }
    end
    -- sell to vendor: only what's listed here for less than a vendor pays (buy it, sell it to any
    -- vendor: no cut, no deposit, no waiting), the most gold first. Sales don't matter here.
    if Flip.TopSort() == "vendor" then
        -- both AHs: each item where it's cheapest under the vendor price (the most gold), and its
        -- price on both, so you see where to buy it
        local unknown, seen = 0, {}
        local mN, mF = Market("Neutral"), Market("Faction")
        for _, mk in ipairs({ mN, mF }) do
            for id in pairs(mk.items or {}) do
                if not seen[id] then
                    seen[id] = true
                    local sp = DB.sellp and DB.sellp[id]
                    -- a candidate (cheaper somewhere than the saved price): ask the game for today's price
                    if sp and not SellPriceLoader.checked[id] then
                        local eN, eF = mN.items[id], mF.items[id]
                        if (eN and eN.p and eN.p < sp) or (eF and eF.p and eF.p < sp) then sp = VendorSellPrice(id) end
                    end
                    if sp == nil then unknown = unknown + 1 end
                    local best
                    if sp and sp > 0 then
                        for _, k in ipairs({ "Neutral", "Faction" }) do
                            local e = (k == "Neutral" and mN or mF).items[id]
                            if e and e.p and e.p > 0 and e.p < sp and (e.q or 0) > 0 then
                                local units, total, exact = Flip.UnderVendor(e, sp)
                                if not best or total > best.total then
                                    best = { kind = k, e = e, units = units, total = total, exact = exact }
                                end
                            end
                        end
                    end
                    local name = best and query and ((DB.names and DB.names[id]) or GetItemInfo(id))
                    if best and (not query or (name and name:lower():find(query, 1, true))) then
                        if not query and not Flip.OK(id, sp - best.e.p, best.units) then
                            Flip.below = Flip.below + 1
                        else
                            local d = entry(id, 0)
                            d.sp, d.each, d.units, d.total, d.exact = sp, sp - best.e.p, best.units, best.total, best.exact
                            d.buyAt, d.e = best.kind, best.e
                            local eN, eF = mN.items[id], mF.items[id]
                            d.pN = eN and (eN.q or 0) > 0 and eN.p or nil
                            d.pF = eF and (eF.q or 0) > 0 and eF.p or nil
                            list[#list + 1] = d
                        end
                    end
                end
            end
        end
        table.sort(list, function(a, b)
            if a.total ~= b.total then return a.total > b.total end
            if a.each ~= b.each then return a.each > b.each end
            return a.id < b.id
        end)
        Flip.vendorUnknown = unknown
        Flip.topCache[key] = { at = GetTime(), list = list, below = Flip.below }
        return list
    end
    local listed = {}
    -- a search: every item seen on that AH whose name has it, sold or not, whatever the filters
    local ids = m.ser or {}
    if query then
        ids = {}
        for id in pairs(m.ser or {}) do ids[id] = true end
        for id in pairs(m.items or {}) do ids[id] = true end
    end
    for id in pairs(ids) do
        local name = query and ((DB.names and DB.names[id]) or GetItemInfo(id))
        local match = query and name and name:lower():find(query, 1, true)
        local sold, before, nowP
        if not query or match then sold, before, nowP = Drops.Today(kind, id) end -- (the name first: thousands of items)
        if match then
            list[#list + 1] = entry(id, sold, before, nowP)
            listed[id] = true
        end
        -- 5+ sold: one rare piece of gear vanishing from a scan is a guess, not a market
        if not query and sold and sold >= 5 then
            local e = m.items[id]
            -- your minimum a flip: a batch of it (each after the cut, x up to a batch if it stacks, no more than
            -- are listed) has to bring at least that - arrows at 8c don't, whatever their numbers
            -- (yours are always shown)
            local unitNow = (nowP or (e and e.p) or before or 0) * (1 - (CUT[kind] or 0))
            if not mine[id] and not Flip.OK(id, unitNow, e and e.q) then
                Flip.below = Flip.below + 1
            else
                list[#list + 1] = entry(id, sold, before, nowP)
                listed[id] = true
            end
        end
    end
    -- yours that sold too few here today to make the list: shown anyway
    if not query then
        for id in pairs(mine) do
            if not listed[id] and (m.items[id] or (m.ser and m.ser[id])) then
                local sold, before, nowP = Drops.Today(kind, id)
                list[#list + 1] = entry(id, sold, before, nowP)
            end
        end
    end
    -- yours first: the ones you sold most here, then ones you posted here but haven't sold yet;
    -- then the rest by gold traded (or units). (Ties by item, so equal rows keep their places.)
    -- (Worth flipping goes above all of it - fresh each time the list is shown, see ShowTopSellers.)
    local mode = Flip.TopSort()
    local byUnits = mode == "units"
    -- sells on both AHs: the smaller of the two sales numbers (both have to be high)
    if mode == "both" then
        local other = kind == "Neutral" and "Faction" or "Neutral"
        for _, d in ipairs(list) do
            d.there = Drops.Today(other, d.id) or 0
            d.both = min(d.sold or 0, d.there)
        end
    end
    table.sort(list, function(a, b)
        if mode == "both" then if a.both ~= b.both then return a.both > b.both end return a.id < b.id end
        if mode == "units" then if a.sold ~= b.sold then return a.sold > b.sold end return a.id < b.id end
        if mode == "gold" then if a.gold ~= b.gold then return a.gold > b.gold end return a.id < b.id end
        local ya, yb = a.you, b.you
        local sa, sb = ya and ya.sold or 0, yb and yb.sold or 0
        if sa ~= sb then return sa > sb end
        local pa, pb = ya and ya.posts or 0, yb and yb.posts or 0
        if (pa > 0) ~= (pb > 0) then return pa > 0 end
        if pa ~= pb then return pa > pb end
        if byUnits then if a.sold ~= b.sold then return a.sold > b.sold end
        elseif a.gold ~= b.gold then return a.gold > b.gold end
        return a.id < b.id
    end)
    Flip.topCache[key] = { at = GetTime(), list = list, below = Flip.below }
    return list
end

-- target: the AH's Top Sellers tab (its own frame, categories on its left); else the window
ShowTopSellers = function(kind, openMenu, target)
    local f = target
    if not f then
        dealsFrame = dealsFrame or CreateDealsFrame()
        f = dealsFrame
    end
    f.topSearch:Show()
    local query = (f.topSearch:GetText() or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if query == "" then query = nil end
    local all = FindTopSellers(kind, query)
    local m = Market(kind)
    -- the category filter (DB.settings.topCat = { c = class, s = sub-class or nil }), for both AHs
    -- (a search ignores it)
    local cat = not query and DB.settings[target and "topTabCat" or "topCat"]
    -- the AH tab with the game's own category list: what's picked there
    local catFn, blizzName
    if target and Flip.blizzCats then
        cat = nil
        if not query and Flip.TopTabFilter then catFn, blizzName = Flip.TopTabFilter() end
        if blizzName then cat = { name = blizzName } end
    end
    local list = {}
    for _, d in ipairs(all) do
        if catFn then
            if catFn(d) then list[#list + 1] = d end
        elseif not cat or not cat.c or (d.cID == cat.c and (not cat.s or d.sID == cat.s)) then list[#list + 1] = d end
    end
    -- worth flipping to the other AH (the green arrow) on top, the most a flip makes first (each x a
    -- batch, as your minimum counts it); the rest keep their order. Checked now, with today's prices.
    local vendorMode = Flip.TopSort() == "vendor"
    for i, d in ipairs(list) do
        local arb = not vendorMode and Flip.Arb and Flip.Arb(d.id)
        d.flip = arb and arb.buy == kind and arb.sell ~= kind and arb.sell ~= "Vendor" and arb.sell ~= "BMAH"
            and arb.net * Flip.Qty(d.id, arb.qa) or nil
        d.order = i
    end
    if Flip.TopSort() == "flips" then
        table.sort(list, function(a, b)
            if (a.flip ~= nil) ~= (b.flip ~= nil) then return a.flip ~= nil end
            if a.flip and a.flip ~= b.flip then return a.flip > b.flip end
            return a.order < b.order
        end)
    end
    local catName = cat and (cat.name or "?") or "All categories"
    if not target then -- (the tab has its categories down its left side)
    f.topCat:SetText(#catName > 16 and (catName:sub(1, 15) .. "...") or catName)
    f.topCat:Show()
    -- the menu: every category in this AH's list, biggest first, with its sub-categories under it
    local menu = f.catMenu
    if not openMenu then menu:Hide() end
    if openMenu then
        local groups, order = {}, {}
        for _, d in ipairs(all) do
            local g = groups[d.cID]
            if not g then g = { c = d.cID, name = d.cName, n = 0, subs = {}, sorder = {} } groups[d.cID] = g order[#order + 1] = g end
            g.n = g.n + 1
            if d.sName and d.sName ~= "" and d.sName ~= d.cName then
                local sg = g.subs[d.sID]
                if not sg then sg = { s = d.sID, name = d.sName, n = 0 } g.subs[d.sID] = sg g.sorder[#g.sorder + 1] = sg end
                sg.n = sg.n + 1
            end
        end
        table.sort(order, function(a, b) return a.n > b.n end)
        local entries = { { label = format("All categories |cff888888(%d)|r", #all) } }
        for _, g in ipairs(order) do
            entries[#entries + 1] = { label = format("%s |cff888888(%d)|r", g.name, g.n), set = { c = g.c, name = g.name } }
            table.sort(g.sorder, function(a, b) return a.n > b.n end)
            if #g.sorder > 1 then
                for _, sg in ipairs(g.sorder) do
                    entries[#entries + 1] = { label = format("    %s |cff888888(%d)|r", sg.name, sg.n), set = { c = g.c, s = sg.s, name = sg.name } }
                end
            end
        end
        local y = -6
        for i, en in ipairs(entries) do
            local b = menu.btns[i]
            if not b then
                b = CreateFrame("Button", nil, menu)
                b:SetSize(196, 16)
                b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
                b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                b.text:SetPoint("LEFT", 4, 0)
                b.text:SetJustifyH("LEFT")
                menu.btns[i] = b
            end
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", 6, y)
            local on = (not en.set and not cat) or (en.set and cat and en.set.c == cat.c and en.set.s == cat.s)
            b.text:SetText((on and "|cffffd100" or "") .. en.label .. (on and "|r" or ""))
            b:SetScript("OnClick", function()
                DB.settings.topCat = en.set
                menu:Hide()
                ShowTopSellers(kind)
            end)
            b:Show()
            y = y - 16
        end
        for i = #entries + 1, #menu.btns do menu.btns[i]:Hide() end
        menu:SetSize(208, -y + 6)
        menu:Show()
    end
    end
    local mode = Flip.TopSort()
    f.topSort:SetText(mode == "units" and "Sort: most sold" or (mode == "gold" and "Sort: most gold"
        or (mode == "both" and "Sort: sells on both AHs" or (mode == "vendor" and "Sort: sell to vendor" or "Sort: best flips"))))
    f.topSort:Show()
    -- (plain words: what the list is, what the arrow means, what to tap)
    local otherAH = LABEL[kind == "Neutral" and "Faction" or "Neutral"]
    local head = query and format("|cffffffffSearch \"%s\"|r on the %s: %d item%s. Clear the box to see the top sellers.",
            query, LABEL[kind] or kind, #list, #list == 1 and "" or "s")
        or format("What sells most on the |cffffffff%s|r today%s: %d items%s. |cff888888(Prices from %s.)|r",
            LABEL[kind] or kind, cat and (" - " .. catName) or "", #list,
            mode == "both" and " - on top: what sells a lot on |cffffffffboth|r AHs" or "", Ago(m.scan))
    f.info:SetText(head .. format("\n%s = buy it on the %s, sell it on the %s for more. The best ones are at the top. Tap an item to find it.",
        Flip.ARROW, LABEL[kind] or kind, otherAH))
    local other = kind == "Neutral" and "Faction" or "Neutral"
    local key = target and (kind == "Neutral" and "tabN" or "tabF") or (kind == "Neutral" and "topN" or "topF")
    if mode == "vendor" then
        local unknown = Flip.vendorUnknown or 0
        f.info:SetText((query and format("|cffffffffSearch \"%s\"|r in Sell to vendor: %d item%s.", query, #list, #list == 1 and "" or "s")
                or format("|cffffffffSell to vendor|r%s: %d item%s cost less on an AH than a vendor pays for them.",
                    cat and (" - " .. catName) or "", #list, #list == 1 and "" or "s"))
            .. "\nBuy at the |cff40ff40green >|r, sell to any vendor (no cut, no deposit). Qty: how many cost less than the vendor pays (5+ = at least 5). All: profit if you buy them all."
            .. (#list == 0 and not query and "\n|cffffd100Nothing on either AH is cheaper than a vendor pays right now.|r" or "")
            .. (unknown > 0 and format("\n|cff888888Vendor prices still loading for %s items - more may show up.|r", Num(unknown)) or "")
            .. Flip.Note())
        -- (every copper shown: a few copper are the whole profit here)
        local money = Money
        -- the AH to buy on: green with ">"; the other grey (dearer, or not under the vendor price)
        local function price(p, here)
            if not p then return "|cff666666none|r" end
            if here then return "|cff40ff40> " .. money(p) .. "|r" end
            return "|cff999999" .. money(p) .. "|r"
        end
        FillRows(f, list, key, function(c, d)
            c[1]:SetText(ColorName(d.id))
            c[2]:SetText(price(d.pN, d.buyAt == "Neutral"))
            c[3]:SetText(price(d.pF, d.buyAt == "Faction"))
            c[4]:SetText(money(d.sp))
            c[5]:SetText("|cff40ff40+" .. Money(d.each) .. "|r")
            c[6]:SetText(d.exact and Num(d.units) or (Num(d.units) .. "+"))
            c[7]:SetText("|cff40ff40+" .. money(d.total) .. "|r")
        end, COLS[target and "vtab" or "vtop"])
        if target and Flip.TopTabCats and not Flip.blizzCats then Flip.TopTabCats(f, all, cat) end
        return
    end
    FillRows(f, list, key, function(c, d)
        -- worth flipping to the other AH (buy here, sell there; the tooltip's own check, with your
        -- minimums): a green up arrow after the name (the item's tooltip shows the profit)
        if d.flip then
            -- (before the name: a long name pushed it out of sight)
            c.prefix = Flip.ARROW .. " "
            c[1]:SetText(c.prefix .. ColorName(d.id))
        else
            c[1]:SetText(ColorName(d.id))
        end
        c[2]:SetText(Num(floor(d.sold + 0.5)))
        -- the same item on the other AH: how many sold there in 24 hours, and its lowest price
        -- (green: dearer there, red: cheaper)
        local soldThere = Drops.Today(other, d.id)
        c[3]:SetText(soldThere and Num(floor(soldThere + 0.5)) or "|cff8888880|r")
        local eo = Entry(other, d.id)
        local here = d.e and (d.e.q or 0) > 0 and d.e.p
        -- (the tab is narrow: gold and silver only from 1 gold up)
        local money = target and function(x) return Money(x >= 10000 and floor(x / 100) * 100 or x) end or Money
        if eo and eo.p and (eo.q or 1) > 0 then
            local col = here and (eo.p > here and "|cff40ff40" or (eo.p < here and "|cffff8080" or "")) or ""
            c[4]:SetText(col .. money(eo.p) .. (col ~= "" and "|r" or ""))
        else
            c[4]:SetText("|cff888888none|r")
        end
        local y = d.you
        local yours = y and format("%d / %s%d|r / |cff40ff40%d|r", y.posts, (y.back > 0 and y.back >= y.sold) and "|cffff6060"
            or (y.back > 0 and "|cffffd100" or "|cffaaaaaa"), y.back, y.sold) or "|cff666666-|r"
        if target then -- (the tab: fewer columns - the price here, then yours)
            c[5]:SetText(d.e and (d.e.q or 0) > 0 and money(d.e.p) or "|cffff8080sold out|r")
            c[6]:SetText(yours)
            return
        end
        c[5]:SetText(d.e and (d.e.q or 0) > 0 and format("%s |cff888888(%s)|r", Money(d.e.p), Num(d.e.q or 0)) or "|cffff8080sold out|r")
        local move = "|cff888888-|r"
        if d.before and d.now and d.before > 0 then
            local pct = (d.now / d.before - 1) * 100
            move = format("%s -> %s |cff%s(%+.0f%%)|r", Money(floor(d.before + 0.5)), Money(floor(d.now + 0.5)),
                pct >= 0.5 and "40ff40" or (pct <= -0.5 and "ff8080" or "aaaaaa"), pct)
        end
        if d.nobuy then move = move .. " |cffff8080no buyers seen|r" end
        c[6]:SetText(move)
        -- your own record here: many unsold returns = deposits lost to reposting
        c[7]:SetText(yours)
    end)
    if target and Flip.TopTabCats and not Flip.blizzCats then Flip.TopTabCats(f, all, cat) end
end
Flip.ShowTop = function(...) return ShowTopSellers(...) end -- (the AH's Top Sellers tab, further down)
-- a scan just finished: an open Top Sellers list (the AH's tab or the window) shows the new data at once
-- (it used to wait until the AH was opened again)
scanInfo.onDone = function()
    Flip.topCache = nil
    -- (the new data read in the background first: no stutter when the list redraws)
    Drops.Warm(function()
        if Flip.topWin and Flip.topWin:IsShown() and Flip.TopTabDraw then Flip.TopTabDraw() end
        if dealsFrame and dealsFrame:IsShown() and (view.mode == "topF" or view.mode == "topN") then dealsFrame:Refresh() end
    end)
end

-- The items costing you money: 3+ postings in a row unsold on an AH, biggest losses first.
function PriceHist.ShowSinks()
    dealsFrame = dealsFrame or CreateDealsFrame()
    local f = dealsFrame
    if f.topSort then f.topSort:Hide() f.topCat:Hide() f.catMenu:Hide() f.topSearch:Hide() end
    local list, lostAll = {}, 0
    for id, sk in pairs(DB.sinks or {}) do
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local a = PriceHist.Sink(id, kind)
            if a then
                list[#list + 1] = { id = id, kind = kind, a = a }
                lostAll = lostAll + (a.lost or 0)
            end
        end
    end
    table.sort(list, function(x, y)
        if (x.a.lost or 0) ~= (y.a.lost or 0) then return (x.a.lost or 0) > (y.a.lost or 0) end
        return x.id < y.id
    end)
    f.info:SetText(format("Items costing you money: %d posting%s in a row (or more) ended unsold on an AH - expired or cancelled, the deposit gone each time. %d item%s, %s lost in these runs.\nA sale there starts the count over. Red: %d+ in a row. Hover an item for its prices; the Sell window warns you too.",
        PriceHist.SINK_AT, PriceHist.SINK_AT == 1 and "" or "s", #list, #list == 1 and "" or "s", Money(lostAll), PriceHist.SINK_RED))
    FillRows(f, list, "sinks", function(c, d)
        c[1]:SetText(ColorName(d.id))
        c[2]:SetText(d.kind == "Neutral" and "|cffffff40Neutral|r" or "|cff40ff40Faction|r")
        c[3]:SetText(format("|cff%s%d|r", d.a.streak >= PriceHist.SINK_RED and "ff4040" or "ff9933", d.a.streak))
        c[4]:SetText(Money(d.a.lost or 0))
        c[5]:SetText("|cffcccccc" .. PriceHist.SinkAdvice(d.id, d.kind) .. "|r")
    end)
    f:Show()
end

-- Your flips: what you bought (on an AH or from a vendor) and then sold (on an AH or to a vendor),
-- per item, the most profit first; today / 7 days / all at the top
function PriceHist.ShowFlipped()
    dealsFrame = dealsFrame or CreateDealsFrame()
    local f = dealsFrame
    if f.topSort then f.topSort:Hide() f.topCat:Hide() f.catMenu:Hide() f.topSearch:Hide() end
    local now = time()
    local d = date("*t", now)
    local midnight = time({ year = d.year, month = d.month, day = d.day, hour = 0 })
    local by, sums = {}, { day = { p = 0, n = 0 }, week = { p = 0, n = 0 }, all = { p = 0, n = 0 } }
    local function item(id)
        local x = by[id]
        if not x then x = { id = id, q = 0, c = 0, g = 0, n = 0, to = {}, last = 0 } by[id] = x end
        return x
    end
    for id, o in pairs(DB.flipOld or {}) do
        local x = item(id)
        x.q, x.c, x.g, x.n = x.q + o.q, x.c + o.c, x.g + o.g, x.n + o.n
        sums.all.p, sums.all.n = sums.all.p + o.g - o.c, sums.all.n + o.n
    end
    for _, e in ipairs(DB.flipLog or {}) do
        local x = item(e.id)
        x.q, x.c, x.g, x.n = x.q + e.q, x.c + e.c, x.g + e.g, x.n + 1
        if e.to then x.to[e.to] = (x.to[e.to] or 0) + e.q end
        if (e.t or 0) > x.last then x.last = e.t end
        local pr = e.g - e.c
        sums.all.p, sums.all.n = sums.all.p + pr, sums.all.n + 1
        if (e.t or 0) >= now - 7 * 86400 then sums.week.p, sums.week.n = sums.week.p + pr, sums.week.n + 1 end
        if (e.t or 0) >= midnight then sums.day.p, sums.day.n = sums.day.p + pr, sums.day.n + 1 end
    end
    local list = {}
    for _, x in pairs(by) do x.p = x.g - x.c list[#list + 1] = x end
    table.sort(list, function(a, b) if a.p ~= b.p then return a.p > b.p end return a.id < b.id end)
    local function sum(v) return format("%s |cff888888(%d sale%s)|r", Signed(v.p), v.n, v.n == 1 and "" or "s") end
    f.info:SetText(format("|cffffffffYour flips|r: things you bought (on an AH or from a vendor) and then sold (on an AH or to a vendor). After the AH cut and lost deposits.\nToday: %s     Last 7 days: %s     All: %s",
        sum(sums.day), sum(sums.week), sum(sums.all))
        .. (#list == 0 and "\n|cffffd100Nothing yet: buy something, sell it, and it shows up here.|r" or ""))
    local NAMES = { Vendor = "Vendor", Faction = "Faction AH", Neutral = "Neutral AH" }
    FillRows(f, list, "flipped", function(c, x)
        c[1]:SetText(ColorName(x.id))
        c[2]:SetText(Num(x.q))
        c[3]:SetText(Money(x.c))
        c[4]:SetText(Money(x.g))
        c[5]:SetText(Signed(x.p))
        local where = {}
        for _, k in ipairs({ "Vendor", "Faction", "Neutral" }) do if x.to[k] then where[#where + 1] = NAMES[k] end end
        c[6]:SetText(#where > 0 and table.concat(where, ", ") or "|cff888888-|r")
        c[7]:SetText(x.last > 0 and Ago(x.last) or "|cff888888earlier|r")
    end)
    f:Show()
end
-- a new flip while the list is open: show it
function PriceHist.FlipShown()
    if dealsFrame and dealsFrame:IsShown() and view.mode == "flipped" then PriceHist.ShowFlipped() end
end

ShowWindow = function(mode, pct, net)
    -- the top sellers at the AH: its own tab
    if (mode == "topF" or mode == "topN") and Flip.TopTabOpen and Flip.TopTabOpen(mode == "topN" and "Neutral" or "Faction") then return end
    view.mode, view.pct, view.net = mode, pct or DB.settings.minPct, net or false
    if mode == "sinks" then PriceHist.ShowSinks()
    elseif mode == "flipped" then PriceHist.ShowFlipped()
    elseif mode == "flips" then ShowFlips() elseif mode == "vsell" then ShowVendorSells()
    elseif mode == "topF" then ShowTopSellers("Faction") elseif mode == "topN" then ShowTopSellers("Neutral")
    else ShowGaps() end
    if Flip.Front then Flip.Front("ForeverPricesDeals") end -- (asked for: in front, even if it was behind the AH)
end

end

----------------------------------------------------------------------
-- Flip calculator on the commodity buy screen
-- Shows what the quantity you're about to buy here would sell for on the other AH.
----------------------------------------------------------------------
local calc = {}

-- Read the quantity typed in Blizzard's own buy box (several fallbacks; nil if not readable).
local function ReadBlizzardQuantity()
    local f = AuctionHouseFrame and AuctionHouseFrame.CommoditiesBuyFrame
    local bd = type(f) == "table" and f.BuyDisplay
    if type(bd) ~= "table" then return end
    local q
    local qi = bd.QuantityInput
    if qi then
        if qi.GetQuantity then
            local ok, v = pcall(qi.GetQuantity, qi)
            if ok then q = v end
        end
        if not q and qi.InputBox and qi.InputBox.GetNumber then q = qi.InputBox:GetNumber() end
    end
    if not q and bd.GetQuantitySelected then
        local ok, v = pcall(bd.GetQuantitySelected, bd)
        if ok then q = v end
    end
    return tonumber(q)
end

-- Put a quantity into the AH's own Quantity box. Only the box's text is changed: Blizzard reads the
-- quantity from it when you click Buy, and the purchase confirmation re-quotes the real price.
-- (The AH's "Unit/Total Price" text isn't refreshed; running Blizzard's update from an addon could
-- make the game block the purchase.)
local function PushQuantityToAH(qty)
    local f = AuctionHouseFrame and AuctionHouseFrame.CommoditiesBuyFrame
    local box = f and f.BuyDisplay and f.BuyDisplay.QuantityInput and f.BuyDisplay.QuantityInput.InputBox
    if not (box and box.SetNumber and box.GetNumber) or not qty or qty <= 0 then return false end
    if box:GetNumber() ~= qty then box:SetNumber(qty) end
    calc.lastBlizzQty = qty -- so the AH box doesn't "sync back" over the calculator
    calc.pushed = qty
    return true
end

-- Exact cost of buying qty here, cheapest listings first (your own auctions can't be bought).
local function BuyCost(itemID, qty)
    local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
    local left, cost = qty, 0
    for i = 1, n do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if r and r.unitPrice and r.quantity then
            local avail = r.quantity - (r.numOwnerItems or 0)
            if avail > 0 then
                local take = min(left, avail)
                cost = cost + take * r.unitPrice
                left = left - take
                if left <= 0 then break end
            end
        end
    end
    return cost, qty - left
end

-- Deposit to post qty on an AH: scaled from the exact deposit seen there before, else estimated.
local function DepositForQty(kind, id, qty, dur)
    dur = dur or DB.settings.duration
    local m = Market(kind)
    local c = m.dep and m.dep[id]
    if c and c.dN and c.dur then
        -- an exact deposit seen at that AH; other durations scale by the same rule
        local scale = DepRate(kind, dur) / DepRate(kind, c.dur)
        return floor(c.dN / BULK * qty * scale + 0.5), c.dur ~= dur
    end
    local sp = VendorSellPrice(id)
    if not sp then return nil, true end
    return max(floor(sp * DepRate(kind, dur) * qty + 1e-6), 1), true
end

-- Sell price boxes (gold / silver / copper). calc.manualPrice is set when you type a price.
local function EnteredCopper()
    local p = calc.panel
    local g = tonumber(p.gold:GetText()) or 0
    local s = tonumber(p.silver:GetText()) or 0
    local c = tonumber(p.copper:GetText()) or 0
    return g * 10000 + s * 100 + c
end

local function SetPriceBoxes(copper)
    local p = calc.panel
    calc.settingPrice = true -- don't treat our own update as typing
    copper = floor((copper or 0) + 0.5)
    p.gold:SetText(tostring(floor(copper / 10000)))
    p.silver:SetText(tostring(floor((copper % 10000) / 100)))
    p.copper:SetText(tostring(copper % 100))
    calc.settingPrice = false
    calc.shownAuto = copper
end

local function PriceBoxFocused()
    local p = calc.panel
    return p.gold:HasFocus() or p.silver:HasFocus() or p.copper:HasFocus()
end

-- Largest quantity worth buying here: every listing cheaper than what one item earns on the other AH
-- (after its cut), limited by your gold while keeping enough for the deposit to post them there.
local function MaxProfit(id, sellUnit, there)
    local netUnit = sellUnit * (1 - CUT[there])
    local money = GetMoney()
    local dur = DB.settings.calcDuration
    local depUnit = (DepositForQty(there, id, 1000, dur) or 0) / 1000
    local qty, cost, profit = 0, 0, 0
    local reason, nextPrice = "all listings bought", nil
    -- buy only while the margin per item stays the same: stop at the first listing that costs more
    -- (from there on every extra item earns less than the ones before it)
    local firstPrice
    local skipQty, skipProfit, stopped = 0, 0, false
    local n = C_AuctionHouse.GetNumCommoditySearchResults(id) or 0
    for i = 1, n do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
        if r and r.unitPrice and r.quantity then
            local avail = r.quantity - (r.numOwnerItems or 0)
            if avail > 0 then
                if r.unitPrice >= netUnit then
                    if not stopped then reason, nextPrice = "price", r.unitPrice end
                    break
                end
                firstPrice = firstPrice or r.unitPrice
                if stopped or r.unitPrice > firstPrice then
                    -- still profitable, but less per item: count what it would add, don't buy it
                    if not stopped then reason, nextPrice, stopped = "margin", r.unitPrice, true end
                    skipQty = skipQty + avail
                    skipProfit = skipProfit + avail * (netUnit - r.unitPrice)
                    avail = 0
                end
            end
            if avail > 0 then
                local affordable = floor((money - cost - qty * depUnit) / (r.unitPrice + depUnit))
                local take = max(0, min(avail, affordable))
                qty = qty + take
                cost = cost + take * r.unitPrice
                profit = profit + take * (netUnit - r.unitPrice)
                if take < avail then
                    reason, nextPrice = "money", r.unitPrice
                    break
                end
            end
        end
    end
    calc.skip = (reason == "margin") and { qty = skipQty, profit = skipProfit, first = firstPrice } or nil
    -- the deposit is rounded per post, so double-check the total really fits
    local dep = DepositForQty(there, id, qty, dur) or 0
    while qty > 0 and cost + dep > money do
        qty = qty - 1
        cost = BuyCost(id, qty)
        dep = DepositForQty(there, id, qty, dur) or 0
        reason = "money"
    end
    if qty > 0 then profit = qty * netUnit - cost end
    -- market depth: don't buy far more than the other AH has listed near its lowest price
    local allQty
    local e = Market(there).items[id]
    if DB.settings.depthCap ~= false and e and e.qn and e.qn > 0 and qty > e.qn then
        allQty = qty
        qty = e.qn
        cost = BuyCost(id, qty)
        dep = DepositForQty(there, id, qty, dur) or 0
        profit = qty * netUnit - cost
        reason = "depth"
    end
    return qty, profit, cost, dep, reason, nextPrice, netUnit, allQty
end

local function UpdateCalc()
    local p = calc.panel
    if not p or not p:IsShown() then return end
    local id = lastCommodityID
    if not id or not currentAH then return end
    if calc.priceItem ~= id then -- new item: back to the market price
        calc.priceItem, calc.manualPrice, calc.shownAuto = id, nil, nil
    end
    local here = currentAH
    local there = (here == "Neutral") and "Faction" or "Neutral"
    -- make it clear these boxes are the price you resell at on the OTHER auction house
    p.sellLabel:SetText(there == "Faction" and "|cff40ff40Sell on Faction:|r" or "|cffffff40Sell on Neutral:|r")
    local qty = floor(tonumber(p.edit:GetText()) or 0)
    local L = {}
    L[#L + 1] = ColorName(id)

    if qty <= 0 then
        L[#L + 1] = "|cff888888Enter a quantity (or type one in the AH's buy box).|r"
        p.body:SetText(table.concat(L, "\n"))
        return
    end

    local cost, got = BuyCost(id, qty)
    if got <= 0 then
        L[#L + 1] = "|cff888888No listings loaded for this item yet.|r"
        p.body:SetText(table.concat(L, "\n"))
        return
    end
    L[#L + 1] = format("Buy %s on %s: %s", Num(got), LABEL[here], Money(cost))
    L[#L + 1] = format("|cff888888  average %s each|r", Money(cost / got))
    if got < qty then
        L[#L + 1] = format("|cffff8080  Only %s can be bought right now.|r", Num(got))
    end

    local e = Entry(there, id)
    -- Keep the boxes showing the market price until you type your own
    local autoPrice, usedTypical = SellRef(there, id)
    if not calc.manualPrice and autoPrice and calc.shownAuto ~= floor(autoPrice + 0.5) and not PriceBoxFocused() then
        SetPriceBoxes(autoPrice)
    end
    local unit = calc.manualPrice or autoPrice
    p.reset:SetShown(calc.manualPrice ~= nil and e ~= nil)

    if not unit or unit <= 0 then
        L[#L + 1] = " "
        L[#L + 1] = format("|cffff8080No %s price yet.|r Run a quick scan there, or type a sell price above.", LABEL[there])
        p.body:SetText(table.concat(L, "\n"))
        return
    end

    local gross = unit * got
    local net = gross * (1 - CUT[there])
    local profit = net - cost
    local dep, est = DepositForQty(there, id, got, DB.settings.calcDuration)

    L[#L + 1] = " "
    if e then
        L[#L + 1] = format("%s lowest: %s |cff888888(%s, %s listed%s)|r", LABEL[there], Money(e.p), Ago(e.t), Num(e.q or 0),
            e.qn and (", " .. Num(e.qn) .. " near lowest") or "")
        if not calc.manualPrice then
            local _, _, why, paid, units = SellRef(there, id)
            local w = PriceHist.WhyText(why, autoPrice, paid, units)
            if w then L[#L + 1] = w end
        end
    end
    if calc.manualPrice then
        local vs = e and format(" |cff888888(%+.0f%% vs lowest)|r", (unit / e.p - 1) * 100) or ""
        L[#L + 1] = format("|cff33ccffYour price:|r %s each%s", Money(unit), vs)
        if e and unit < e.p then
            L[#L + 1] = format("|cffff8080That's below the %s lowest (%s) - press Reset to use it.|r", LABEL[there], Money(e.p))
        end
    end
    L[#L + 1] = format("Sell %s there: %s", Num(got), Money(gross))
    L[#L + 1] = format("After %d%% cut: %s", CUT[there] * 100, Money(net))
    if dep then
        L[#L + 1] = format("|cff888888Deposit (%s)%s: %s, refunded on sale|r", DUR_LABEL[DB.settings.calcDuration], est and " est." or "", Money(dep))
    end
    L[#L + 1] = " "
    local pct = profit / cost * 100
    L[#L + 1] = format("|cffffd100Profit:|r %s |cff888888(%+.0f%%)|r", Signed(profit), pct)
    if (DB.settings.minFlip or 0) > 0 and profit > 0 and profit < DB.settings.minFlip then
        L[#L + 1] = format("|cffff9933Under your minimum of %s a flip|r |cff888888- %s needed at this profit each%s|r", Money(DB.settings.minFlip),
            Num(math.ceil(DB.settings.minFlip / max(1, profit / max(1, got)))), Stackable(id) and "" or " (it doesn't stack)")
    end
    -- counted below the listed price (what buyers have paid holds it down): the upside too, if it sells at
    -- the listed price - and how many sold anywhere near that price in the last 24 hours, to weigh it by
    if not calc.manualPrice and e and e.p and e.p > unit * 1.02 then
        local up = e.p * got * (1 - CUT[there]) - cost
        local near, since = 0, time() - 86400
        for _, pt in ipairs(Series.Get(there, id)) do
            if pt.t >= since and pt.p >= e.p * 0.8 then near = near + (pt.s or 0) end
        end
        near = floor(near + 0.5)
        L[#L + 1] = format("|cff888888If it sells at the listed %s:|r %s |cff888888(%+.0f%%)|r", Money(e.p), Signed(up), up / cost * 100)
        L[#L + 1] = format("|cff888888  %s near that price in the last 24 hours (%s listed there now)|r",
            near < 20 and format("|cffff9933only ~%d sold|r|cff888888", near) or format("~%d sold", near), Num(e.q or 0))
    end
    if pct < 5 then
        -- thin or no profit: the lowest sell price that still makes money (deposit is refunded, so only the cut counts)
        local breakEven = cost / got / (1 - CUT[there])
        local minSell = floor(breakEven) + 1
        local vs = e and format(", %+.0f%% vs %s lowest", (minSell / e.p - 1) * 100, LABEL[there]) or ""
        L[#L + 1] = format("|cffffd100Sell for at least %s each|r to make a profit |cff888888(break-even %s%s)|r",
            Money(minSell), Money(breakEven), vs)
        L[#L + 1] = format("|cff888888  at that price: %s for %s|r", Signed(minSell * got * (1 - CUT[there]) - cost), Num(got))
    end
    local mx = calc.max
    if mx and mx.id == id and mx.qty == qty then
        local why
        if mx.reason == "depth" then
            why = format("the %s only has that many listed near its lowest; more could flood it (all profitable here: %s)",
                LABEL[mx.there or "Faction"], Num(mx.allQty or 0))
        elseif mx.reason == "price" then
            why = format("next listing (%s) isn't below the %s you get per item there", Money(mx.nextPrice), Money(mx.netUnit))
        elseif mx.reason == "margin" then
            local s = calc.skip
            why = format("every one at %s; the next listing costs %s, so the margin starts dropping there",
                Money(s and s.first or 0), Money(mx.nextPrice))
            if s and s.qty > 0 then
                why = why .. format(". |cff888888(%s more at higher prices would add %s)|r", Num(s.qty), Signed(s.profit))
            end
        elseif mx.reason == "money" then
            why = "that's all your gold allows, with the deposit kept aside"
        else
            why = "that's every listing here"
        end
        L[#L + 1] = format("|cff33ccffMax profit:|r %s - %s.", Num(mx.qty), why)
    end
    if calc.pushed == qty and ReadBlizzardQuantity() == qty then
        L[#L + 1] = format("|cff40ff40AH quantity set to %s - press Buy.|r |cff888888The AH's own price text doesn't refresh; the Buy confirmation shows the real total (%s here).|r",
            Num(qty), Money(cost))
    end

    -- Warnings
    if IsOutlier(id, min(cost / got, unit), max(cost / got, unit)) then
        L[#L + 1] = format("|cffff8080That sell price looks unusually high for this quality - check it before buying.|r")
    end
    local near = e and (e.qn or e.q)
    if near and got > near then
        L[#L + 1] = format("|cffff8080You'd post more than the %s listed %s there. Selling it all may take a while or need lower prices.|r",
            Num(near), e.qn and "near its lowest" or "")
    end
    if e and not calc.manualPrice and time() - (e.t or 0) > 6 * 3600 then
        L[#L + 1] = format("|cffff8080%s price is %s - scan there again for a fresh number.|r", LABEL[there], Ago(e.t))
    end
    p.body:SetText(table.concat(L, "\n"))
    -- grow to fit (the text starts 108 down; it ran past the bottom edge with a long verdict)
    local bh = p.body.GetStringHeight and p.body:GetStringHeight()
    if type(bh) == "number" then p:SetHeight(max(305, 108 + bh + 14)) end
end

-- How much of an item sells on one AH: sold between the last two scans there (the latest scan's own
-- count - nothing new means nothing changed hands), sold over the last 24 hours, and how tradable that
-- makes it (units a day: a stackable 100+ high, 20+ medium; anything else 10+ / 3+).
-- -> sold at the last scan, sold 24h, label, colour, the last scan's time
function PriceHist.Tradability(kind, id)
    local m = Market(kind)
    local pts = Series.Get(kind, id)
    local last = pts[#pts]
    local recent = (last and m.scan and last.t >= m.scan - 120) and (last.s or 0) or 0
    local sold = (Drops and Drops.Today and Drops.Today(kind, id)) or 0
    local hi, mid = 100, 20
    if not Stackable(id) then hi, mid = 10, 3 end
    local label, col
    if sold >= hi then label, col = "high tradability", "40ff40"
    elseif sold >= mid then label, col = "medium tradability", "ffd100"
    else label, col = "low tradability", "ff6060" end
    return recent, sold, label, col, m.scan
end

function PriceHist.CalcSalesTip(owner)
    local id = lastCommodityID
    if not id then return end
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:AddLine((GetItemInfo(id)) or (DB.names and DB.names[id]) or ("Item " .. id))
    GameTooltip:AddLine("Sales, from your scans", 0.6, 0.6, 0.6)
    for _, kind in ipairs({ "Faction", "Neutral" }) do
        local recent, sold, label, col, scan = PriceHist.Tradability(kind, id)
        GameTooltip:AddLine(" ")
        GameTooltip:AddDoubleLine(AH_COLOR[kind] .. (LABEL[kind] or kind) .. "|r", format("|cff%s%s|r", col, label), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine("  Sold since the scan before", scan and format("%s |cff888888(last scan %s)|r", Num(floor(recent + 0.5)), Ago(scan)) or "|cff888888never scanned|r",
            0.8, 0.8, 0.8, 1, 1, 1)
        GameTooltip:AddDoubleLine("  Sold in the last 24 hours", Num(floor(sold + 0.5)), 0.8, 0.8, 0.8, 1, 1, 1)
    end
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(Stackable(id) and "Tradability by units sold a day: 100+ high, 20+ medium." or "Tradability by units sold a day (it doesn't stack): 10+ high, 3+ medium.", 0.6, 0.6, 0.6, true)
    GameTooltip:AddLine("Sold = bought, estimated: listings that vanished and were bought - not expired, cancelled or reposted.", 0.6, 0.6, 0.6, true)
    GameTooltip:Show()
end


-- Under the AH's own Buy button (the commodity Buy page): what buying the quantity in its box makes
-- you, in plain words - cost here, what you get selling them on the other AH (or a vendor, if that
-- pays more), and the profit. Always shown, Simple mode too.
function calc.BuyLine()
    local f = AuctionHouseFrame and AuctionHouseFrame.CommoditiesBuyFrame
    local bd = type(f) == "table" and f.BuyDisplay
    if type(bd) ~= "table" or not (f.IsShown and f:IsShown()) or not lastCommodityID or not currentAH then
        if calc.line then calc.line:Hide() end
        return
    end
    if not calc.line then
        if type(bd.CreateFontString) ~= "function" then return end
        local anchor = (type(bd.BuyButton) == "table" and bd.BuyButton) or (type(bd.TotalPrice) == "table" and bd.TotalPrice) or bd
        calc.line = bd:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        calc.line:SetPoint("TOP", anchor, "BOTTOM", 0, -10)
        calc.line:SetWidth(300)
        calc.line:SetJustifyH("CENTER")
        calc.line:SetSpacing(3)
    end
    local line = calc.line
    if line.SetFontObject then line:SetFontObject(Flip.BigLists() and (GameFontHighlightMedium or GameFontHighlight) or GameFontHighlight) end
    local id, here = lastCommodityID, currentAH
    local there = here == "Neutral" and "Faction" or "Neutral"
    local qty = max(1, floor(ReadBlizzardQuantity() or 1))
    local cost, got = BuyCost(id, qty)
    if got <= 0 then line:Hide() return end
    local L = { format("Buy %s here: |cffffffff%s|r", Num(got), Money(floor(cost + 0.5))) }
    if got < qty then L[#L + 1] = format("|cffff8080Only %s for sale right now.|r", Num(got)) end
    -- where they sell for the most: the other AH (after its cut) or a vendor
    local unit = SellRef(there, id)
    local ahGet = unit and unit * got * (1 - (CUT[there] or 0)) or 0
    local vendorGet = (VendorSellPrice(id) or 0) * got
    local get, where
    if vendorGet > ahGet then get, where = vendorGet, "to a vendor"
    elseif ahGet > 0 then get, where = ahGet, "on the " .. (LABEL[there] or there) end
    if not get then
        L[#L + 1] = format("|cff888888No %s price yet - do a scan there.|r", LABEL[there] or there)
    else
        L[#L + 1] = format("Sell them %s: you get |cffffffff%s|r", where, Money(floor(get + 0.5)))
        local profit = get - cost
        L[#L + 1] = profit >= 0 and format("|cff40ff40Profit: +%s|r", Money(floor(profit + 0.5)))
            or format("|cffff6060Loss: -%s|r", Money(floor(-profit + 0.5)))
    end
    line:SetText(table.concat(L, "\n"))
    line:Show()
    return line.text or table.concat(L, "\n")
end
AHTicker(0.25, "Buy page profit line", function() calc.BuyLine() end)

-- A big Chart button on the item you're looking at (the Buy page, commodities and items). The Flip
-- calculator had the only one on this page, and Simple mode hides the calculator - and its button.
function calc.ChartBtn()
    local ah = AuctionHouseFrame
    local ib, cb = ah and ah.ItemBuyFrame, ah and ah.CommoditiesBuyFrame
    local id, disp
    if type(ib) == "table" and ib.IsShown and ib:IsShown() and type(ib.itemKey) == "table" then
        id, disp = ib.itemKey.itemID, ib.ItemDisplay
    elseif type(cb) == "table" and cb.IsShown and cb:IsShown() then
        id = (type(cb.ItemList) == "table" and cb.ItemList.itemID) or lastCommodityID
        disp = type(cb.BuyDisplay) == "table" and cb.BuyDisplay.ItemDisplay
    end
    local btn = calc.chartBtn
    if not id or type(disp) ~= "table" or type(disp.GetFrameLevel) ~= "function" then
        if btn then btn:Hide() end
        return
    end
    if not btn then
        btn = CreateFrame("Button", nil, ah, "UIPanelButtonTemplate")
        btn:SetSize(96, 28)
        btn:SetText("Chart")
        local fs = btn.GetFontString and btn:GetFontString()
        if type(fs) == "table" and fs.SetFontObject then fs:SetFontObject(GameFontNormalLarge or GameFontNormal) end
        btn:SetScript("OnClick", function(self) if self.itemID then Chart.Show(self.itemID) end end)
        btn:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine("Price chart")
            GameTooltip:AddLine("This item's price and sales on both AHs, scan by scan.", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        btn:SetScript("OnLeave", GameTooltip_Hide)
        calc.chartBtn = btn
    end
    if btn.on ~= disp then
        btn:ClearAllPoints()
        btn:SetPoint("BOTTOMRIGHT", disp, "BOTTOMRIGHT", -10, 10)
        btn.on = disp
    end
    btn:SetFrameLevel((disp:GetFrameLevel() or 0) + 5)
    btn.itemID = id
    btn:Show()
end
AHTicker(0.25, "Chart button", function() calc.ChartBtn() end)
if ForeverPricesDebug then ForeverPricesDebug.BuyLine = calc.BuyLine ForeverPricesDebug.ChartBtn = function() calc.ChartBtn() return calc.chartBtn end end

local function CreateCalc()
    local p = CreateFrame("Frame", "ForeverPricesCalc", AuctionHouseFrame, "BackdropTemplate")
    -- hover the panel: how much of it sells on each AH
    p:EnableMouse(true)
    p:SetScript("OnEnter", function(self) pcall(PriceHist.CalcSalesTip, self) end)
    p:SetScript("OnLeave", GameTooltip_Hide)
    p:SetSize(275, 305)
    p:SetPoint("TOPLEFT", ahUI.label, "BOTTOMLEFT", -4, -12)
    if p.SetBackdrop then
        p:SetBackdrop({
            bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        p:SetBackdropColor(0, 0, 0, 0.85)
    end
    local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -10)
    title:SetText("Flip calculator |cff888888(hover: sales)|r")
    local chartBtn = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    chartBtn:SetSize(52, 18)
    chartBtn:SetPoint("TOPRIGHT", -8, -8)
    chartBtn:SetText("Chart")
    chartBtn:SetScript("OnClick", function() if lastCommodityID then Chart.Show(lastCommodityID) end end)

    local ql = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    ql:SetPoint("TOPLEFT", 10, -32)
    ql:SetText("Quantity:")
    local edit = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
    edit:SetSize(70, 20)
    edit:SetPoint("LEFT", ql, "RIGHT", 10, 0)
    edit:SetAutoFocus(false)
    edit:SetNumeric(true)
    edit:SetScript("OnTextChanged", function(self, userInput)
        if userInput then
            local q = tonumber(self:GetText())
            if q and q > 0 then PushQuantityToAH(q) end
        end
        UpdateCalc()
    end)
    edit:SetScript("OnEnterPressed", edit.ClearFocus)
    edit:SetScript("OnEscapePressed", edit.ClearFocus)

    local maxBtn = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    maxBtn:SetSize(84, 20)
    maxBtn:SetPoint("LEFT", edit, "RIGHT", 6, 0)
    maxBtn:SetText("Max profit")
    maxBtn:SetScript("OnClick", function()
        local id = lastCommodityID
        if not id or not currentAH then return end
        local there = (currentAH == "Neutral") and "Faction" or "Neutral"
        local e = Entry(there, id)
        local sellUnit = calc.manualPrice or SellRef(there, id)
        if not sellUnit then
            Print("Set a sell price first (no " .. LABEL[there] .. " price known yet).")
            return
        end
        local qty, profit, cost, dep, reason, nextPrice, netUnit, allQty = MaxProfit(id, sellUnit, there)
        calc.max = { id = id, qty = qty, reason = reason, nextPrice = nextPrice, netUnit = netUnit, allQty = allQty, there = there }
        calc.lastBlizzQty = ReadBlizzardQuantity() -- don't let the AH box overwrite this right away
        edit:SetText(tostring(qty))
        PushQuantityToAH(qty)
        edit:ClearFocus()
        if qty == 0 then
            Print("Max profit: nothing here is cheaper than what it sells for on the " .. LABEL[there] .. " after the cut.")
        end
    end)
    maxBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Max profit")
        GameTooltip:AddLine("Buys only listings cheaper than what each item earns on the other AH after its cut, as many as your gold allows while keeping the deposit to post them there.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    maxBtn:SetScript("OnLeave", GameTooltip_Hide)

    local pl = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    pl:SetPoint("TOPLEFT", 10, -58)
    pl:SetText("Sell price:")
    p.sellLabel = pl
    local function moneyBox(anchor, x, width, maxLetters, suffix, color)
        local b = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
        b:SetSize(width, 20)
        b:SetPoint("LEFT", anchor, "RIGHT", x, 0)
        b:SetAutoFocus(false)
        b:SetNumeric(true)
        b:SetMaxLetters(maxLetters)
        b:SetScript("OnTextChanged", function(_, userInput)
            if calc.settingPrice or not userInput then return end -- only your own typing sets a custom price
            local c = EnteredCopper()
            calc.manualPrice = c > 0 and c or nil -- empty boxes = back to market price
            calc.priceItem = lastCommodityID
            UpdateCalc()
        end)
        b:SetScript("OnEnterPressed", b.ClearFocus)
        b:SetScript("OnEscapePressed", b.ClearFocus)
        local s = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        s:SetPoint("LEFT", b, "RIGHT", 2, 0)
        s:SetText(color .. suffix .. "|r")
        return b, s
    end
    local gold, gs = moneyBox(pl, 8, 46, 6, "g", "|cffffd700")
    local silver, ss = moneyBox(gs, 8, 24, 2, "s", "|cffc7c7cf")
    local copper, cs = moneyBox(ss, 8, 24, 2, "c", "|cffeda55f")
    local reset = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    reset:SetSize(50, 18)
    reset:SetPoint("TOPRIGHT", -8, -78)
    reset:SetText("Reset")
    reset:SetScript("OnClick", function()
        calc.manualPrice, calc.shownAuto = nil, nil
        UpdateCalc()
    end)
    reset:Hide()
    p.gold, p.silver, p.copper, p.reset = gold, silver, copper, reset

    local dl = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    dl:SetPoint("TOPLEFT", 10, -84)
    dl:SetText("Post for:")
    p.durButtons = {}
    local function updateDurButtons()
        for d, b in ipairs(p.durButtons) do
            local fs = b:GetFontString()
            if d == DB.settings.calcDuration then
                b:LockHighlight()
                if fs then fs:SetTextColor(1, 1, 1) end
            else
                b:UnlockHighlight()
                if fs then fs:SetTextColor(1, 0.82, 0) end
            end
        end
    end
    local prev = dl
    for d = 1, 3 do
        local b = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        b:SetSize(36, 18)
        b:SetPoint("LEFT", prev, "RIGHT", d == 1 and 8 or 3, 0)
        b:SetText(DUR_LABEL[d])
        b:SetScript("OnClick", function()
            DB.settings.calcDuration = d
            calc.max = nil -- the max depends on the deposit; press Max profit again
            updateDurButtons()
            UpdateCalc()
        end)
        p.durButtons[d] = b
        prev = b
    end
    updateDurButtons()

    local body = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    body:SetPoint("TOPLEFT", 10, -108)
    body:SetWidth(255)
    body:SetJustifyH("LEFT")
    body:SetJustifyV("TOP")
    body:SetSpacing(2)
    p.edit, p.body = edit, body
    p:Hide()
    calc.panel = p

    -- Show while the commodity buy screen is open; follow the quantity typed in Blizzard's box.
    AHTicker(0.25, "Flip calculator", function()
        local buy = AuctionHouseFrame.CommoditiesBuyFrame
        if buy and buy:IsShown() and lastCommodityID and not PriceHist.Simple() then -- (Simple mode: off)
            if not p:IsShown() then
                calc.manualPrice, calc.shownAuto, calc.max = nil, nil, nil -- fresh start: the other AH's price
                p:Show()
            end
            local q = ReadBlizzardQuantity()
            if q and q > 0 and q ~= calc.lastBlizzQty then
                calc.lastBlizzQty = q
                edit:SetText(tostring(q)) -- triggers UpdateCalc
            else
                UpdateCalc()
            end
        elseif p:IsShown() then
            p:Hide()
            calc.lastBlizzQty = nil
        end
    end)
end

local CoinText, PriceCell, CreateOverlayDriver
do
----------------------------------------------------------------------
-- Other-AH price shown next to prices in the AH's own lists
-- Small text with coin icons, placed in the free space left of the price,
-- shortened or hidden so it never covers the game's own numbers.
----------------------------------------------------------------------
local COIN_ICON = {
    g = "Interface\\MoneyFrame\\UI-GoldIcon",
    s = "Interface\\MoneyFrame\\UI-SilverIcon",
    c = "Interface\\MoneyFrame\\UI-CopperIcon",
}
local OVERLAY_FONT_SIZE = 9

-- detail: 3 = g s c, 2 = g s, 1 = g only (rounded)
CoinText = function(copper, detail, size)
    copper = floor(copper + 0.5)
    local g, s, c = floor(copper / 10000), floor((copper % 10000) / 100), copper % 100
    if detail == 1 and g > 0 then
        g = floor(copper / 10000 + 0.5)
        s, c = 0, 0
    elseif detail == 2 and g > 0 then
        c = 0
    end
    local icon = function(k) return format("|T%s:%d:%d:1:0|t", COIN_ICON[k], size, size) end
    local out = {}
    if g > 0 then out[#out + 1] = (BreakUpLargeNumbers and BreakUpLargeNumbers(g) or g) .. icon("g") end
    if s > 0 then out[#out + 1] = s .. icon("s") end
    if c > 0 or #out == 0 then out[#out + 1] = c .. icon("c") end
    return table.concat(out, " ")
end

-- Leftmost visible price text/coin icon inside a cell (screen x), ignoring wide background textures.
local function LeftmostContent(frame, depth)
    local best
    for _, r in ipairs({ frame:GetRegions() }) do
        if r:IsShown() then
            local t = r:GetObjectType()
            local useful = (t == "FontString" and (r:GetText() or "") ~= "")
                or (t == "Texture" and (r:GetWidth() or 99) < 20)
            local l = useful and r:GetLeft()
            if l and (not best or l < best) then best = l end
        end
    end
    if depth > 0 then
        for _, child in ipairs({ frame:GetChildren() }) do
            if child:IsShown() then
                local l = LeftmostContent(child, depth - 1)
                if l and (not best or l < best) then best = l end
            end
        end
    end
    return best
end

PriceCell = function(row)
    if not row.cells then return end
    for _, cell in ipairs(row.cells) do
        if cell.MoneyDisplay then return cell end
    end
    return row.cells[1]
end

local function RowItem(row)
    -- The AH lists keep each row's data in row.rowData (GetElementData only returns the row number).
    local data = row.rowData
    if type(data) ~= "table" and row.GetElementData then data = row:GetElementData() end
    if type(data) ~= "table" then return end
    local id = (data.itemKey and data.itemKey.itemID) or data.itemID or lastCommodityID
    local price = data.minPrice or data.unitPrice or data.buyoutAmount
    return id, price
end

local function OverlayFor(row)
    local fs = row.fpOther
    if not fs then
        fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        local font = fs:GetFont()
        if font then fs:SetFont(font, OVERLAY_FONT_SIZE, "") end
        fs:SetJustifyH("RIGHT")
        fs:SetWordWrap(false)
        row.fpOther = fs
    end
    return fs
end

-- Puts text at the left of the row's last column (Available / quantity) if it fits before what's there
local function PlaceInLastCell(row, priceCell, fs, text)
    local cells = row.cells
    local last = cells and cells[#cells]
    if not last or last == priceCell or not last:IsShown() then return false end
    local l, rowLeft = last:GetLeft(), row:GetLeft()
    local content = LeftmostContent(last, 3)
    if not l or not rowLeft then return false end
    local right = content or last:GetRight()
    if not right then return false end
    fs:ClearAllPoints()
    fs:SetPoint("LEFT", row, "LEFT", l - rowLeft + 2, 0)
    fs:SetText(text)
    if fs:GetStringWidth() <= right - l - 8 then fs:Show() return true end
    return false
end

local function UpdateRow(row)
    local fs = row.fpOther
    if not currentAH or not DB.settings.showOther then
        if fs then fs:Hide() end
        return
    end
    local id, here = RowItem(row)
    local cell = PriceCell(row)
    local there = (currentAH == "Neutral") and "Faction" or "Neutral"
    local e = id and Entry(there, id)
    local fullT = Market(there).fullT
    -- not listed on the other AH at its last full scan (recent enough to go by): say so, not a blank
    local none = id and not e and fullT and time() - fullT < 3 * 86400
    if not ((e or none) and cell and row:IsShown()) then
        if fs then fs:Hide() end
        return
    end
    fs = OverlayFor(row)
    if none then
        local cellLeft, priceLeft, rowLeft = cell:GetLeft(), LeftmostContent(cell, 3), row:GetLeft()
        if not cellLeft or not priceLeft or not rowLeft then fs:Hide() return end
        local key = id .. ":none:" .. floor(priceLeft - rowLeft) .. ":" .. tostring(cell)
        if row.fpKey == key and fs:IsShown() then return end
        row.fpKey = key
        fs:ClearAllPoints()
        fs:SetPoint("RIGHT", row, "LEFT", priceLeft - rowLeft - 6, 0)
        local text = "|cff666666(" .. ((there == "Neutral") and "N" or "F") .. " none)|r"
        fs:SetText(text)
        if fs:GetStringWidth() <= priceLeft - cellLeft - 6 then fs:Show()
        elseif not PlaceInLastCell(row, cell, fs, text) then fs:Hide() end
        return
    end

    -- free space between the cell's left edge and the leftmost part of the game's price
    local cellLeft = cell:GetLeft()
    local priceLeft = LeftmostContent(cell, 3)
    local rowLeft = row:GetLeft()
    if not cellLeft or not priceLeft or not rowLeft then fs:Hide() return end
    local room = priceLeft - cellLeft - 6
    -- The game recycles cells separately from rows, so a cell can move to another row: the label is
    -- pinned to the ROW (not the cell), and redrawn whenever the item, price, cell or position changes.
    local key = id .. ":" .. e.p .. ":" .. floor(room) .. ":" .. tostring(here) .. ":" .. tostring(cell)
        .. ":" .. floor(priceLeft - rowLeft)
    if row.fpKey == key and fs:IsShown() then return end
    row.fpKey = key

    -- colour: green = pays more there after its cut, red = cheaper there
    local col = "|cffaaaaaa"
    if here and here > 0 then
        if e.p * (1 - CUT[there]) > here * 1.05 then col = "|cff40ff40"
        elseif e.p < here * 0.95 then col = "|cffff6060" end
    end
    local tag = (there == "Neutral") and "N " or "F "
    fs:ClearAllPoints()
    fs:SetPoint("RIGHT", row, "LEFT", priceLeft - rowLeft - 6, 0)
    for detail = 3, 1, -1 do
        fs:SetText(col .. "(" .. tag .. CoinText(e.p, detail, OVERLAY_FONT_SIZE) .. ")|r")
        if fs:GetStringWidth() <= room then
            fs:Show()
            return
        end
    end
    -- no room beside the price (a narrow price column): the empty left part of the last column
    -- (Available / quantity) instead, rather than leave the row blank
    for detail = 3, 1, -1 do
        if PlaceInLastCell(row, cell, fs, col .. "(" .. tag .. CoinText(e.p, detail, OVERLAY_FONT_SIZE) .. ")|r") then return end
    end
    fs:Hide() -- nowhere with room: hide rather than cover the game's text
end

local function UpdateList(list)
    local box = type(list) == "table" and list.ScrollBox
    if type(box) ~= "table" or not list:IsShown() then return end
    if box.ForEachFrame then
        box:ForEachFrame(function(row) pcall(UpdateRow, row) end)
    elseif box.GetFrames then
        for _, row in ipairs(box:GetFrames() or {}) do pcall(UpdateRow, row) end
    end
end

CreateOverlayDriver = function()
    AHTicker(0.2, "AH list prices", function()
        local ah = AuctionHouseFrame
        for _, holder in ipairs({ ah.BrowseResultsFrame, ah.CommoditiesBuyFrame, ah.ItemBuyFrame }) do
            if holder and holder:IsShown() then
                UpdateList(holder.ItemList)
            end
        end
    end)
end

end

----------------------------------------------------------------------
-- Trade log: purchases, postings, sales (with profit) and expiries
local Coins, SignedCoins, CharName, AddEntry, NameOf, StatLoss, StatOutcome, Duration, SellSpeed, SellRate, MyLots, CostOf, FindPost, Acq, ScanInvoices, SetupLedger, LedgerEvent
local StatsAll -- lifetime stats of this PC plus the other synced PCs (read-only view)
local ledger -- = DB.ledger, set at login
local AddIncoming, ReconcileIncoming, OnMailMoneyTaken, ShowMailWindow, SyncOwnedAuctions -- incoming-mail window (defined below)
local HookCancels, OnAuctionCanceled -- cancel tracking (defined below)
do
----------------------------------------------------------------------
local lastCommodityTotal
local pendingCommodityBuy
local pendingItemBuys = {}  -- [auctionID] = purchase waiting for confirmation
local pendingPosts = {}     -- postings waiting for "auction created"
local MAX_LOG = 300

Coins = function(c)
    return CoinText(math.abs(c or 0), 3, 0)
end

SignedCoins = function(c)
    return (c >= 0 and "|cff00ff00+|r" or "|cffff5555-|r") .. CoinText(math.abs(c), 3, 0)
end

-- Who is logged in. WoW Forever names have a surname, but the game gives only the first name, so two
-- of your characters can share it: Storebror Banksson, Storebror Mindrend and Storebror Hammerhoof
-- were all "Storebror" - one character to the addon, its gold overwritten by whichever logged in.
-- A character keeps its first name as its name here, unless another of your characters (another one by
-- the game's character ID) has the same first name: then each of those goes by its full name, or by
-- first name and class while the surname isn't known yet.
function PriceHist.FullName()
    local first = UnitName("player")
    if not first then return nil end
    local pat = "^" .. first:gsub("(%W)", "%%%1") .. " (%a[%a'%-]*)$"
    local shown = _G.PlayerName and type(PlayerName.GetText) == "function" and PlayerName:GetText()
    for _, c in ipairs({ shown, UnitPVPName and UnitPVPName("player"), GetUnitName and GetUnitName("player", false) }) do
        local sur = type(c) == "string" and c:match(pat)
        if sur then return first .. " " .. sur end
    end
end
function PriceHist.CharKey(first, guid)
    DB.chars = DB.chars or {}
    local rec = DB.chars[guid] or {}
    DB.chars[guid] = rec
    rec.first, rec.t = first, time()
    rec.full = PriceHist.FullName() or rec.full
    rec.class = (UnitClass and select(2, UnitClass("player"))) or rec.class
    local same = {}
    for g, r in pairs(DB.chars) do if r.first == first then same[#same + 1] = g end end
    if #same < 2 then rec.key = rec.key or first return rec.key end
    -- shared first name: each by its full name (or "Storebror (Paladin)" until the surname is known)
    local used = {}
    for _, g in ipairs(same) do
        local r = DB.chars[g]
        if r.key and r.key ~= first then used[r.key] = g end
    end
    for _, g in ipairs(same) do
        local r = DB.chars[g]
        -- (a stand-in name "Storebror (Paladin)" turns into the full name once that's known)
        local stand = r.key and r.key:find("(", 1, true)
        if not r.key or r.key == first or (stand and r.full and not used[r.full]) then
            local cls = r.class and (r.class:sub(1, 1) .. r.class:sub(2):lower())
            local k = r.full or (first .. " (" .. (cls or "?") .. ")")
            if used[k] and used[k] ~= g then k = first .. " (" .. g:sub(-6) .. ")" end
            used[k] = g
            -- its records come along (gold, gold history, mail list) from the name it had
            local old = r.key
            if old and old ~= k then
                for _, t in ipairs({ "gold", "goldLog", "goldSession", "myChars" }) do
                    local tab = DB[t]
                    if type(tab) == "table" and tab[old] ~= nil then tab[k] = tab[k] or tab[old] tab[old] = nil end
                end
                if old ~= first and PriceHist.charKey == old then PriceHist.charKey = k end
            end
            r.key = k
        end
    end
    -- the mixed record from before (several characters as one): out of the gold list
    if DB.gold then DB.gold[first] = nil end
    return rec.key
end
PriceHist.Me = function() return CharName() end
-- The ruleset a character plays on: the server number in its ID ("Player-6952-0BBB51AD": "6952").
-- Rulesets are separate servers - their own auction houses, no mail or gold between them.
function PriceHist.Ruleset(guid)
    guid = guid or (UnitGUID and UnitGUID("player"))
    return type(guid) == "string" and guid:match("^Player%-(%d+)%-") or nil
end
-- the ruleset of one of your characters, by the name the addon keeps it by (nil: not known)
function PriceHist.RulesetOf(key)
    if not key then return nil end
    for g, r in pairs(DB.chars or {}) do
        if r.key == key then return PriceHist.Ruleset(g) end
    end
    return nil
end
-- Each ruleset's own records. Rulesets are separate servers (no trading, mail or gold between them), so
-- nothing of yours crosses over: your trades and postings, flip profits, sales stats, mail list,
-- favourites and their price alerts, gold records and scan log are kept in that ruleset's storage
-- (DB.realms["#6952"].own) and moved into DB.ledger, DB.gold... while you play there - all the code
-- that uses them stays as it was. Put back at logout, so each is saved in one place only.
-- Shared by every ruleset (the same game world): farming (mobs, loot, spots, respawns, pace), item
-- names, vendor prices, the AH deposit rates, your settings, and which characters are yours.
do
    local O = {}
    PriceHist.Own = O
    O.KEYS = { "ledger", "flipLog", "flipOld", "itemStats", "peerStats", "sinks", "mailTo", "mailGot", "mailHold",
        "favs", "favGone", "favNative", "upkeep", "gold", "goldLog", "goldSession", "lotsClaimed", "scanLog" }
    local PER_CHAR = { mailHold = true, favNative = true, gold = true, goldLog = true, goldSession = true, lotsClaimed = true }
    local LISTS = { flipLog = true, mailGot = true, scanLog = true }
    local BY_TIME = { mailTo = true, favs = true, favGone = true } -- maps whose entries say when (t, or the time itself)

    local function own(rk)
        DB.realms[rk] = DB.realms[rk] or {}
        local b = DB.realms[rk]
        b.own = b.own or {}
        return b.own
    end
    local function copy1(t) local c = {} for k, v in pairs(t) do c[k] = v end return c end
    local function keyRS(char)
        local r = PriceHist.RulesetOf(char)
        return r and ("#" .. r) or nil
    end

    -- One-off: the records from before (every ruleset together) go to the ruleset they're from - by
    -- their character, else by when they happened (which ruleset was being played then), else to the
    -- ruleset the old prices were from (or the one you're on).
    function O.Split(here)
        local owner = (type(DB.realmMoved) == "string" and DB.realmMoved ~= "" and DB.realmMoved) or here
        -- when each ruleset was played: a repair's hint (exact windows) or records that name a character
        local wins = type(DB.splitHint) == "table" and DB.splitHint or nil
        local act = {}
        local function note(char, t)
            local rk = keyRS(char)
            if rk and type(t) == "number" then act[#act + 1] = { t, rk } end
        end
        local L = type(DB.ledger) == "table" and DB.ledger or {}
        for _, sub in ipairs({ "entries", "posts", "soldOut", "expNoted", "incoming" }) do
            for _, x in ipairs(type(L[sub]) == "table" and L[sub] or {}) do note(x.char, x.t) end
        end
        for _, x in ipairs(type(DB.flipLog) == "table" and DB.flipLog or {}) do note(x.ch, x.t) end
        for char, log in pairs(type(DB.goldLog) == "table" and DB.goldLog or {}) do
            for _, x in ipairs(type(log) == "table" and log or {}) do note(char, x.t) end
        end
        for char, t in pairs(type(DB.charSeen) == "table" and DB.charSeen or {}) do note(char, t) end
        local function byTime(t)
            if type(t) ~= "number" then return nil end
            if wins then
                for _, w in ipairs(wins) do if t >= w[1] and t <= w[2] then return w[3] end end
            end
            local best, bd
            for _, a in ipairs(act) do
                local d = math.abs(a[1] - t)
                if d <= 3 * 3600 and (not bd or d < bd) then best, bd = a[2], d end
            end
            return best
        end
        local function pick(char, t) return keyRS(char) or byTime(t) or owner end
        local used = { [owner] = true }
        local function put(rk, k, init)
            used[rk] = true
            local o = own(rk)
            if o[k] == nil then o[k] = init or {} end
            return o[k]
        end
        for _, k in ipairs(O.KEYS) do
            local old = DB[k]
            DB[k] = nil
            if type(old) ~= "table" then
                if old ~= nil and own(owner)[k] == nil then own(owner)[k] = old end
            elseif k == "ledger" then
                local scalars = {}
                for sk, v in pairs(old) do
                    if type(v) ~= "table" then scalars[sk] = v
                    elseif sk == "lots" then
                        for id, lots in pairs(v) do
                            for _, lot in ipairs(type(lots) == "table" and lots or {}) do
                                local Lx = put(pick(lot.char, lot.t), "ledger")
                                Lx.lots = Lx.lots or {}
                                Lx.lots[id] = Lx.lots[id] or {}
                                table.insert(Lx.lots[id], lot)
                            end
                        end
                    elseif sk == "carry" then
                        for char, c in pairs(v) do
                            local Lx = put(keyRS(char) or owner, "ledger")
                            Lx.carry = Lx.carry or {}
                            Lx.carry[char] = c
                        end
                    elseif sk == "seenMail" then
                        scalars.seenMail = v -- (mail already counted: every ruleset knows, so none is counted twice)
                    elseif #v > 0 or not next(v) then
                        for _, x in ipairs(v) do
                            local Lx = put(pick(x.char, x.t), "ledger")
                            Lx[sk] = Lx[sk] or {}
                            table.insert(Lx[sk], x)
                        end
                        put(owner, "ledger")[sk] = put(owner, "ledger")[sk] or {}
                    else
                        local Lx = put(owner, "ledger")
                        Lx[sk] = v
                    end
                end
                for rk in pairs(used) do
                    local Lx = put(rk, "ledger")
                    for sk, v in pairs(scalars) do
                        if Lx[sk] == nil then Lx[sk] = (sk == "seenMail" and rk ~= owner) and copy1(v) or v end
                    end
                end
            elseif PER_CHAR[k] then
                for char, v in pairs(old) do put(keyRS(char) or owner, k)[char] = v end
            elseif LISTS[k] then
                for _, x in ipairs(old) do
                    local t = type(x) == "table" and x
                    table.insert(put(pick(t and (t.ch or t.char), t and t.t), k), x)
                end
            elseif BY_TIME[k] then
                for key, v in pairs(old) do
                    put(pick(nil, type(v) == "table" and v.t or v), k)[key] = v
                end
            else
                own(owner)[k] = own(owner)[k] or old
            end
        end
        -- the lifetime stats per item (no character in them): each other ruleset's share, from its own
        -- trade log, comes off the mixed totals and is that ruleset's
        local mixed = own(owner).itemStats
        if type(mixed) == "table" and PriceHist.StatsOf then
            for rk in pairs(used) do
                local o = own(rk)
                if rk ~= owner and type(o.ledger) == "table" and o.itemStats == nil then
                    local theirs = PriceHist.StatsOf(o.ledger.entries)
                    if theirs then
                        o.itemStats = theirs
                        for name, st in pairs(theirs) do
                            local m = mixed[name]
                            if type(m) == "table" then
                                for f, v in pairs(st) do
                                    if type(v) == "number" and type(m[f]) == "number" and f ~= "last" and f ~= "id" then m[f] = m[f] - v end
                                end
                            end
                        end
                    end
                end
            end
        end
        DB.splitHint = nil
        DB.ownSplit = true
    end

    -- records written outside any ruleset's storage (before it was known, or after it was put back):
    -- into that ruleset's
    local function Absorb(o, k, stray)
        local cur = o[k]
        if cur == nil then o[k] = stray return end
        if type(cur) ~= "table" or type(stray) ~= "table" then return end
        if LISTS[k] then
            for _, x in ipairs(stray) do cur[#cur + 1] = x end
            table.sort(cur, function(a, b) return (type(a) == "table" and a.t or 0) < (type(b) == "table" and b.t or 0) end)
        elseif k ~= "ledger" then
            for key, v in pairs(stray) do if cur[key] == nil then cur[key] = v end end
        end
    end

    -- the records of ruleset rk in use (DB.ledger, DB.gold... are its own from now)
    function O.Activate(rk)
        if not rk or rk == "" or O.active == rk then return end
        if O.active then O.StoreBack() end
        -- a session that ended without putting them back (left in the saved file): back to theirs
        if DB.ownActive then
            local o = own(DB.ownActive)
            for _, k in ipairs(O.KEYS) do
                if DB[k] ~= nil then Absorb(o, k, DB[k]) DB[k] = nil end
            end
            DB.ownActive, O.savedStray = nil, nil
        end
        if not DB.ownSplit then O.Split(rk) end
        local o = own(rk)
        for _, k in ipairs(O.KEYS) do
            local stray = DB[k]
            if stray ~= nil then
                -- left at the top after the last session put them back: that one's; else this one's
                local from = (O.savedStray and O.savedStray[k] == stray and DB.ownLast) or rk
                Absorb(own(from), k, stray)
            end
            DB[k] = o[k]
            o[k] = nil
        end
        O.savedStray = nil
        DB.ownActive, O.active = rk, rk
        if O.Relink then pcall(O.Relink) end
    end

    -- put them back into their ruleset's storage (at logout, so the saved file has them once)
    -- (temp: only for a moment, while merging another PC's - not the end of a session)
    function O.StoreBack(temp)
        local rk = O.active or DB.ownActive
        if not rk then return end
        local o = own(rk)
        for _, k in ipairs(O.KEYS) do
            if DB[k] ~= nil then o[k] = DB[k] end
            DB[k] = nil
        end
        DB.ownActive, O.active = nil, nil
        if not temp then DB.ownLast = rk end
    end

    -- at load, before anything is written: what's at the top level now came from the saved file
    function O.NoteSaved()
        if not DB.ownSplit then return end
        O.savedStray = {}
        for _, k in ipairs(O.KEYS) do if DB[k] ~= nil then O.savedStray[k] = DB[k] end end
    end
end

-- is this record (a posting, a character...) from the ruleset you're on? Records from before rulesets
-- were told apart count as yours, unless their character is known to be on another one.
function PriceHist.SameRuleset(rs, key)
    local here = PriceHist.Ruleset()
    rs = rs or PriceHist.RulesetOf(key)
    return not here or not rs or rs == here
end
CharName = function()
    local first = UnitName("player")
    if not first then return "?" end
    local cached = PriceHist.charKey
    if cached then
        -- a stand-in name ("Storebror (Paladin)"): the full name may show up a moment after login
        if not cached:find("(", 1, true) or time() - (PriceHist.fullCheck or 0) < 10 then return cached end
        PriceHist.fullCheck = time()
        if not PriceHist.FullName() then return cached end
    end
    local guid = UnitGUID and UnitGUID("player")
    if not guid or not DB or not DB.settings then return first end
    local ok, key = pcall(PriceHist.CharKey, first, guid)
    if ok and key then PriceHist.charKey = key return key end
    return first
end

AddEntry = function(e)
    e.t = e.t or time()
    e.char = e.char or CharName()
    ledger.entries[#ledger.entries + 1] = e
    if PriceHist.SinkNote then pcall(PriceHist.SinkNote, e) end
    while #ledger.entries > MAX_LOG do table.remove(ledger.entries, 1) end
    return e
end

NameOf = function(id)
    local n = id and GetItemNameByID(id)
    if n == "" then n = nil end
    return n or (id and DB.names[id]) or "?"
end

-- Lifetime stats per item (for the tooltip and /highscore) ------------------
-- Profit = sales after cut minus purchase cost, minus deposits/fees lost on expired or cancelled auctions.
local statsDirty, rankOf = true, {}

local function Stat(name, id)
    if (not name or name == "?") and id then name = NameOf(id) end
    if not name or name == "?" then return end
    local s = DB.itemStats[name]
    if not s then
        s = { name = name, profit = 0, saleProfit = 0, sales = 0, sold = 0, revenue = 0, cuts = 0, cost = 0,
              bought = 0, spent = 0, lost = 0 }
        DB.itemStats[name] = s
    end
    if id then s.id = id end
    statsDirty = true
    DB.statsGen = (DB.statsGen or 0) + 1
    return s
end

-- This PC's lifetime stats plus every synced PC's own (each PC only ever adds to its own,
-- so nothing is counted twice). Numbers add up; "last" keeps the latest.
do
    local cache, cacheKey
    StatsAll = function()
        local peers = DB.peerStats
        if not peers or not next(peers) then return DB.itemStats end
        local key = (DB.statsGen or 0) .. ":" .. (DB.peerGen or 0)
        if cache and cacheKey == key then return cache end
        cache, cacheKey = {}, key
        local function add(src)
            for name, st in pairs(src) do
                local c = cache[name]
                if not c then c = { name = name } cache[name] = c end
                for k, v in pairs(st) do
                    if type(v) == "number" then
                        if k == "last" or k == "id" then c[k] = max(c[k] or 0, v) else c[k] = (c[k] or 0) + v end
                    elseif c[k] == nil then
                        c[k] = v
                    end
                end
            end
        end
        add(DB.itemStats)
        for _, p in pairs(peers) do if type(p.stats) == "table" then add(p.stats) end end
        for _, c in pairs(cache) do
            for _, k in ipairs({ "profit", "saleProfit", "sales", "sold", "revenue", "cuts", "cost", "bought", "spent", "lost" }) do c[k] = c[k] or 0 end
        end
        return cache
    end
end

-- "F 2  N 1": sales per auction house (F = faction, green; N = neutral, yellow)
local function SalesSplit(s)
    local parts = {}
    if (s.salesF or 0) > 0 then parts[#parts + 1] = "|cff40ff40F " .. s.salesF .. "|r" end
    if (s.salesN or 0) > 0 then parts[#parts + 1] = "|cffffff40N " .. s.salesN .. "|r" end
    local other = s.sales - (s.salesF or 0) - (s.salesN or 0)
    if other > 0 and #parts > 0 then parts[#parts + 1] = "|cff888888? " .. other .. "|r" end
    return #parts > 0 and table.concat(parts, "  ") or nil
end

local function StatSale(e)
    local s = Stat(e.name, e.id)
    if not s then return end
    s.profit = s.profit + (e.profit or 0)
    s.saleProfit = s.saleProfit + (e.profit or 0)
    s.sales = s.sales + 1
    s.sold = s.sold + (e.qty or 0)
    if e.ah == "Faction" then s.salesF = (s.salesF or 0) + 1 s.sold_F = (s.sold_F or 0) + (e.qty or 0)
    elseif e.ah == "Neutral" then s.salesN = (s.salesN or 0) + 1 s.sold_N = (s.sold_N or 0) + (e.qty or 0) end
    s.revenue = s.revenue + (e.total or 0)
    s.cuts = s.cuts + (e.cut or 0)
    s.cost = s.cost + (e.cost or 0)
    s.last = e.t or time()
end

-- Items costing you money: postings that end unsold (expired, or cancelled - the deposit's gone
-- either way) one after another on an AH. Per item and AH (DB.sinks[id].F / .N): how many in a row
-- since it last sold there, the deposits lost in that run, and in all. A sale there starts it over.
-- 3 in a row: flagged; 5: red. With what to try instead.
PriceHist.SINK_AT, PriceHist.SINK_RED = 3, 5
function PriceHist.SinkNote(e)
    if not (e and e.id and (e.ah == "Faction" or e.ah == "Neutral")) then return end
    DB.sinks = DB.sinks or {}
    local k = e.ah == "Faction" and "F" or "N"
    local s = DB.sinks[e.id] or {}
    DB.sinks[e.id] = s
    local a = s[k] or { streak = 0, lost = 0, total = 0 }
    s[k] = a
    if e.kind == "sell" then
        a.streak, a.lost, a.sold = 0, 0, e.t
    elseif e.kind == "expire" or e.kind == "cancel" then
        local loss = (e.deposit or 0) + (e.fee or 0)
        a.streak = (a.streak or 0) + 1
        a.lost = (a.lost or 0) + loss
        a.total = (a.total or 0) + loss
        a.last = e.t
    end
end

-- Once, from the trade log so far. Expiries while you were offline or on another character weren't
-- logged, so: a single item (always posted one at a time) posted again on the same AH 30+ minutes
-- later, with no sale in between, means the earlier posting ended unsold - you got it back and
-- reposted it. Those dead postings are also dropped from the open list.
function PriceHist.SinkBackfill()
    DB.sinks = {}
    local L = DB.ledger
    if not (L and L.entries) then return end
    local multi, open, dead = {}, {}, {}
    for _, e in ipairs(L.entries) do
        if e.kind == "post" and e.id and (e.qty or 1) > 1 then multi[e.id] = true end
    end
    for _, e in ipairs(L.entries) do
        local key = e.id and e.ah and ((e.char or "?") .. "|" .. e.id .. "|" .. e.ah)
        if key then
            open[key] = open[key] or {}
            local o = open[key]
            if e.kind == "post" then
                local last = o[#o]
                if last and not multi[e.id] and (e.qty or 1) == 1 and (e.t or 0) - (last.t or 0) >= 1800 then
                    for _, old in ipairs(o) do
                        PriceHist.SinkNote({ kind = "expire", id = e.id, ah = e.ah, deposit = old.deposit, t = e.t })
                        dead[(e.char or "?") .. "|" .. e.id .. "|" .. (old.t or 0)] = true
                    end
                    open[key] = {}
                    o = open[key]
                end
                o[#o + 1] = e
            elseif e.kind == "sell" or e.kind == "expire" or e.kind == "cancel" then
                PriceHist.SinkNote(e)
                table.remove(o, 1)
            end
        end
    end
    local n = 0
    for i = #(L.posts or {}), 1, -1 do
        local p = L.posts[i]
        if p.id and dead[(p.char or "?") .. "|" .. p.id .. "|" .. (p.t or 0)] then table.remove(L.posts, i) n = n + 1 end
    end
    PriceHist.sinkDeadPosts = n
end

-- the item's run on that AH, when it's 3 or more postings unsold in a row
function PriceHist.Sink(id, ah)
    local s = DB.sinks and DB.sinks[id]
    local a = s and s[ah == "Faction" and "F" or "N"]
    if a and (a.streak or 0) >= PriceHist.SINK_AT then return a end
end

-- what to try instead: the other AH if it sells there, a price buyers here really pay, the vendor
function PriceHist.SinkAdvice(id, ah)
    local other = ah == "Faction" and "Neutral" or "Faction"
    local tips = {}
    local _, soldO = PriceHist.Tradability(other, id)
    local _, soldH = PriceHist.Tradability(ah, id)
    local vO = Market(other).vel and Market(other).vel[id]
    local vH = Market(ah).vel and Market(ah).vel[id]
    if (soldO or 0) >= 3 and (soldO or 0) > (soldH or 0) then
        tips[#tips + 1] = format("post it on the %s instead (about %d sold there today%s)", LABEL[other] or other, floor(soldO + 0.5),
            vO and vO.rp and (", for about " .. Money(floor(vO.rp + 0.5))) or "")
    else
        local lastUnit
        for i = #ledger.entries, 1, -1 do
            local e = ledger.entries[i]
            if e.kind == "post" and e.id == id and e.ah == ah and e.unit then lastUnit = e.unit break end
        end
        if vH and vH.rp and lastUnit and lastUnit > vH.rp * 1.15 then
            tips[#tips + 1] = format("ask less: you ask %s, but buyers on the %s pay about %s", Money(floor(lastUnit + 0.5)), LABEL[ah] or ah, Money(floor(vH.rp + 0.5)))
        elseif (soldH or 0) < 1 then
            tips[#tips + 1] = format("nobody bought one on the %s today", LABEL[ah] or ah)
        end
    end
    local sp = VendorSellPrice(id) or 0
    if sp > 0 then tips[#tips + 1] = "or sell it to a vendor for " .. Money(sp) .. " each" end
    if #tips == 0 then tips[1] = "stop posting it for a while" end
    return table.concat(tips, "; ")
end

-- Your auctions on this AH, per item: how many you posted, how many sold, how many are still up.
-- "Up" and "sold, money on its way" come from the game's own list of your auctions; "sold, money
-- collected" from the sale mails of postings still up, or sold out in the last day. Posted = sold
-- + left (a cancelled or expired part counts as neither - it's back in your bags).
function PriceHist.MyAuctions(kind)
    local me, now = CharName(), time()
    local by, list = {}, {}
    local function row(id)
        local r = by[id]
        if not r then
            r = { id = id, auctions = 0, left = 0, sold = 0, pending = 0, seen = {} }
            by[id] = r
            list[#list + 1] = r
        end
        return r
    end
    local soldStatus = Enum and Enum.AuctionStatus and Enum.AuctionStatus.Sold
    for i = 1, (C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions()) or 0 do
        local ok, a = pcall(C_AuctionHouse.GetOwnedAuctionInfo, i)
        local id = ok and a and a.itemKey and a.itemKey.itemID
        if id then
            local r = row(id)
            if a.status == soldStatus then
                r.pending = r.pending + (a.quantity or 1)
            else
                r.left = r.left + (a.quantity or 1)
                if not r.seen[a.auctionID or i] then r.seen[a.auctionID or i] = true r.auctions = r.auctions + 1 end
            end
        end
    end
    local oldest = {}
    for _, p in ipairs(ledger.posts) do
        if p.id and p.ah == kind and p.char == me and by[p.id] then
            by[p.id].sold = by[p.id].sold + (p.sold or 0)
            oldest[p.id] = min(oldest[p.id] or p.t or now, p.t or now)
        end
    end
    ledger.soldOut = ledger.soldOut or {}
    for i = #ledger.soldOut, 1, -1 do
        if now - (ledger.soldOut[i].done or 0) > 2 * 86400 then table.remove(ledger.soldOut, i) end
    end
    for _, x in ipairs(ledger.soldOut) do
        -- sold out: posted together with what's up now, or (nothing up) all sold within the last day
        if x.id and x.ah == kind and x.char == me then
            local with = by[x.id] and (not oldest[x.id] or (x.t or 0) >= oldest[x.id] - 3600)
            if with or (not by[x.id] and now - (x.done or 0) < 86400) then
                row(x.id).sold = row(x.id).sold + (x.sold or 0)
            end
        end
    end
    local tot = { auctions = 0, posted = 0, sold = 0, left = 0 }
    for _, r in ipairs(list) do
        r.seen = nil
        r.sold = r.sold + r.pending
        r.posted = r.sold + r.left
        tot.auctions, tot.posted, tot.sold, tot.left = tot.auctions + r.auctions, tot.posted + r.posted, tot.sold + r.sold, tot.left + r.left
    end
    table.sort(list, function(x, y)
        if (x.left > 0) ~= (y.left > 0) then return x.left > 0 end
        if x.posted ~= y.posted then return x.posted > y.posted end
        return x.id < y.id
    end)
    return list, tot
end

-- one line for tooltips and the Sell window
function PriceHist.SinkLine(id, ah)
    local a = PriceHist.Sink(id, ah)
    if not a then return nil end
    local red = a.streak >= PriceHist.SINK_RED
    return format("|cff%sNot selling on the %s:|r %d postings in a row unsold, %s in deposits lost", red and "ff4040" or "ff9933",
        LABEL[ah] or ah, a.streak, Money(a.lost or 0)), "Try: " .. PriceHist.SinkAdvice(id, ah)
end

StatLoss = function(name, id, amount)
    if not amount or amount <= 0 then return end
    local s = Stat(name, id)
    if not s then return end
    s.profit = s.profit - amount
    s.lost = s.lost + amount
    s.last = time()
end

-- Auction outcomes per item, in items: "posted", "expired" (came back unsold), "cancelled" (you pulled it).
-- Sold items are counted by StatSale (s.sold).
StatOutcome = function(name, id, kind, qty, ah)
    local s = Stat(name, id)
    if not s then return end
    s[kind] = (s[kind] or 0) + (qty or 0)
    s[kind .. "N"] = (s[kind .. "N"] or 0) + 1 -- number of auctions
    -- and per auction house (posted_F, expired_N...; "expiredN" is the number of auctions): how an item
    -- does on one AH says little about the other
    local k = ah == "Faction" and "_F" or (ah == "Neutral" and "_N" or nil)
    if k then s[kind .. k] = (s[kind .. k] or 0) + (qty or 0) end
    -- and how many times, per AH: postings, and postings that came back unsold (the top sellers'
    -- "you: posted / unsold / sold"; sales are counted in salesF / salesN)
    local a = ah == "Faction" and "F" or (ah == "Neutral" and "N" or nil)
    if a and kind == "posted" then s["posts" .. a] = (s["posts" .. a] or 0) + 1
    elseif a and (kind == "expired" or kind == "cancelled") then s["back" .. a] = (s["back" .. a] or 0) + 1 end
end

-- One-off: the per-AH counts (sold, posted, expired, cancelled) from the trade log, for what came before
-- they were kept. Only this PC's own stats (synced PCs fill in their own).
local function StatsByAH()
    if DB.statsByAH then return end
    for _, st in pairs(DB.itemStats or {}) do
        for _, k in ipairs({ "sold_F", "sold_N", "posted_F", "posted_N", "expired_F", "expired_N", "cancelled_F", "cancelled_N" }) do st[k] = nil end
    end
    for _, e in ipairs(ledger and ledger.entries or {}) do
        local k = e.ah == "Faction" and "_F" or (e.ah == "Neutral" and "_N" or nil)
        local name = e.name or (e.id and NameOf(e.id))
        local st = k and name and DB.itemStats[name]
        if st then
            local q = e.qty or 1
            if e.kind == "sell" and e.confirmed then st["sold" .. k] = (st["sold" .. k] or 0) + q
            elseif e.kind == "post" then st["posted" .. k] = (st["posted" .. k] or 0) + q
            elseif e.kind == "expire" then st["expired" .. k] = (st["expired" .. k] or 0) + q
            elseif e.kind == "cancel" then st["cancelled" .. k] = (st["cancelled" .. k] or 0) + q end
        end
    end
    DB.statsByAH = true
    statsDirty = true
    DB.statsGen = (DB.statsGen or 0) + 1
end
ForeverPricesDebug.StatsByAH = function() DB.statsByAH = nil StatsByAH() end

-- Your own record per item on one AH: times posted, came back unsold (expired or cancelled), sold.
function PriceHist.YourCounts(kind)
    local a = kind == "Faction" and "F" or "N"
    local out = {}
    for name, st in pairs(StatsAll() or {}) do
        local posts, back, sold = st["posts" .. a] or 0, st["back" .. a] or 0, st["sales" .. a] or 0
        local id = st.id or (Chart.IdByName and Chart.IdByName(name))
        if id and (posts > 0 or back > 0 or sold > 0) then
            out[id] = { posts = max(posts, sold), back = back, sold = sold }
        end
    end
    return out
end

-- One-off: how many times each item was posted and came back unsold per AH, from the trade log
-- (its last 300 entries - older ones aren't kept); counted as it happens from then on.
function PriceHist.StatsCounts()
    if DB.statsCounts then return end
    for _, st in pairs(DB.itemStats or {}) do st.postsF, st.postsN, st.backF, st.backN = nil, nil, nil, nil end
    for _, e in ipairs(ledger and ledger.entries or {}) do
        local a = e.ah == "Faction" and "F" or (e.ah == "Neutral" and "N" or nil)
        local name = e.name or (e.id and NameOf(e.id))
        local st = a and name and DB.itemStats[name]
        if st then
            if e.kind == "post" then st["posts" .. a] = (st["posts" .. a] or 0) + 1
            elseif e.kind == "expire" or e.kind == "cancel" then st["back" .. a] = (st["back" .. a] or 0) + 1 end
        end
    end
    DB.statsCounts = true
    statsDirty = true
    DB.statsGen = (DB.statsGen or 0) + 1
end

-- Sell rate = sold / (sold + expired); cancels are your choice, so they don't count as fails.
-- Time from posting to a sale (seconds), averaged per item. Only online sales can be timed.
local function StatSpeed(name, id, secs, ah)
    if not secs or secs < 0 then return end
    local s = Stat(name, id)
    if not s then return end
    s.speedSum = (s.speedSum or 0) + secs
    s.speedN = (s.speedN or 0) + 1
    local k = ah == "Faction" and "F" or (ah == "Neutral" and "N" or nil)
    if k then
        s["speedSum" .. k] = (s["speedSum" .. k] or 0) + secs
        s["speedN" .. k] = (s["speedN" .. k] or 0) + 1
    end
end

-- "45m", "3.2h", "1.5d"
Duration = function(secs)
    if secs < 3600 then return format("%dm", max(1, floor(secs / 60 + 0.5))) end
    if secs < 48 * 3600 then return format("%.1fh", secs / 3600) end
    return format("%.1fd", secs / 86400)
end

SellSpeed = function(s, ah)
    if ah then
        local k = ah == "Faction" and "F" or (ah == "Neutral" and "N" or nil)
        local n = k and s and s["speedN" .. k]
        if not n or n == 0 then return nil end
        return s["speedSum" .. k] / n, n
    end
    if not s or not s.speedN or s.speedN == 0 then return nil end
    return s.speedSum / s.speedN, s.speedN
end

-- "Faction ~3.2h (market, 14 bought seen; yours ~2.5h, 3 sales)  Neutral ~1.5d (...)": how fast an item
-- sells on each AH - from full scans (every seller's listings) and your own timed sales
function PriceHist.SaleTimeText(id, kind, short)
    local st = DB.itemStats and StatsAll()[NameOf(id)]
    local mkt, mN = Flow.SaleTime(kind, id)
    local own, oN = SellSpeed(st, kind)
    if not mkt and not own then return nil end
    local parts = {}
    if mkt then parts[#parts + 1] = short and ("~" .. Duration(mkt)) or format("~%s |cff888888(market, %d bought seen)|r", Duration(mkt), floor(mN + 0.5)) end
    if own then parts[#parts + 1] = format("|cff888888%s~%s yours, %d sale%s|r", mkt and "" or "", Duration(own), oN, oN == 1 and "" or "s") end
    return table.concat(parts, mkt and (short and " " or ", ") or "")
end

-- ah: that auction house only (nil: both together). An item never finished on an AH has no rate there.
SellRate = function(s, ah)
    local sold, exp = s.sold or 0, s.expired or 0
    if ah then
        local k = ah == "Faction" and "_F" or (ah == "Neutral" and "_N" or nil)
        if not k then return nil end
        sold, exp = s["sold" .. k] or 0, s["expired" .. k] or 0
    end
    if sold + exp == 0 then return nil end
    local r = sold / (sold + exp) * 100
    local col = r >= 75 and "|cff40ff40" or (r >= 40 and "|cffffff40" or "|cffff6060")
    return format("%s%d%%|r", col, floor(r + 0.5)), r
end

local function StatBuy(name, id, qty, total)
    local s = Stat(name, id)
    if not s then return end
    s.bought = s.bought + (qty or 0)
    s.spent = s.spent + (total or 0)
end

-- Items with any profit or loss, best first.
local function Ranked()
    local list = {}
    for _, s in pairs(StatsAll()) do
        if s.profit ~= 0 then list[#list + 1] = s end
    end
    table.sort(list, function(a, b) return a.profit > b.profit end)
    if statsDirty then
        wipe(rankOf)
        for i, s in ipairs(list) do rankOf[s.name] = i end
        statsDirty = false
    end
    return list
end

local function RankOf(name)
    if statsDirty then Ranked() end
    return rankOf[name]
end

-- Rebuild the stats from the trade log (used once, so history from before this feature counts too).
local function BuildStatsFromLog()
    wipe(DB.itemStats)
    for _, e in ipairs(ledger.entries) do
        if e.kind == "buy" then
            StatBuy(e.name, e.id, e.qty, e.total)
        elseif e.kind == "post" then
            StatOutcome(e.name, e.id, "posted", e.qty, e.ah)
        elseif e.kind == "sell" and e.confirmed then
            StatSale(e)
            if e.sellSecs then StatSpeed(e.name, e.id, e.sellSecs, e.ah) end
        elseif e.kind == "expire" then
            StatLoss(e.name, e.id, e.deposit)
            StatOutcome(e.name, e.id, "expired", e.qty or 1, e.ah)
        elseif e.kind == "cancel" then
            StatLoss(e.name, e.id, (e.deposit or 0) + (e.fee or 0))
            StatOutcome(e.name, e.id, "cancelled", e.qty, e.ah)
        end
    end
end

-- the stats a trade log adds up to (for the per-ruleset split: one ruleset's share of mixed totals)
PriceHist.StatsOf = function(entries)
    local keepS, keepL = DB.itemStats, ledger
    DB.itemStats, ledger = {}, { entries = entries or {} }
    local ok = pcall(BuildStatsFromLog)
    local out = DB.itemStats
    DB.itemStats, ledger = keepS, keepL
    return ok and out or nil
end

StatsTooltip = function(tt, id, shift, standalone)
    if not DB.itemStats then return end
    local name = NameOf(id)
    local s = name and StatsAll()[name]
    if not s or (s.sales == 0 and s.lost == 0 and s.bought == 0 and (s.posted or 0) == 0) then return end
    if standalone then
        tt:AddLine(" ")
        tt:AddLine("ForeverPrices", 0.2, 0.8, 1)
    end
    Header(tt, "Lifetime")
    if s.sales > 0 or s.lost > 0 then -- profit only exists once something sold (or a deposit was lost)
        local rank = s.profit > 0 and RankOf(name)
        Row(tt, "Profit", SignedCoins(s.profit) .. (rank and format("  |cffffd100#%d on /highscore|r", rank) or ""))
    end
    -- what you bought and still hold: expected profit at each AH's current price, and break-even
    local lots = MyLots(s.id or id)
    local stock, spent = 0, 0
    for _, lot in ipairs(lots or {}) do stock, spent = stock + lot.q, spent + lot.q * lot.u end
    if stock > 0 then
        local avg = spent / stock
        Row(tt, "Holding", format("%s, %s each on average", Num(stock), Coins(avg)))
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local e = Entry(kind, id)
            local breakEven = floor(avg / (1 - CUT[kind])) + 1
            if e then
                local sb = SellRef(kind, id)
                Row(tt, "  " .. AHName(kind), format("sell at %s: %s |cff888888(break-even %s)|r", Coins(sb),
                    SignedCoins((sb * (1 - CUT[kind]) - avg) * stock), Coins(breakEven)))
            end
        end
        -- deposit to post what you hold (same posting time as the flip calculator); refunded when it sells
        local dur = DB.settings.calcDuration or 1
        local parts = {}
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local dep, est = DepositForQty(kind, id, stock, dur)
            if dep then parts[#parts + 1] = format("%s %s%s", kind == "Faction" and "|cff40ff40F|r" or "|cffffff40N|r", Coins(dep), est and "~" or "") end
        end
        if #parts > 0 then
            Row(tt, format("  deposit (%s)", DUR_LABEL[dur]), table.concat(parts, "  ") .. " |cff888888refunded on sale|r", true)
        end
    end
    if s.sold > 0 then
        local split = SalesSplit(s)
        Row(tt, "Sold", format("%d in %d sale%s%s, %s each", s.sold, s.sales, s.sales == 1 and "" or "s",
            split and (" (" .. split .. ")") or "", SignedCoins(s.saleProfit / s.sold)))
    end
    local speed, speedN = SellSpeed(s)
    if speed then
        local per = {}
        for _, k in ipairs({ "Faction", "Neutral" }) do
            local sp, n = SellSpeed(s, k)
            if sp then per[#per + 1] = format("%s %s (%d)", k == "Faction" and "F" or "N", Duration(sp), n) end
        end
        Row(tt, "Your sales took", format("~%s |cff888888on average (%d sale%s timed%s)|r", Duration(speed), speedN, speedN == 1 and "" or "s",
            #per > 0 and ("; " .. table.concat(per, ", ")) or ""))
    end
    local rate = SellRate(s)
    if rate then
        -- each AH on its own: selling well on one says nothing about the other (often never posted there)
        local per = {}
        for _, k in ipairs({ "Faction", "Neutral" }) do
            local r = SellRate(s, k)
            local kk = k == "Faction" and "_F" or "_N"
            if r then
                local c = s["cancelled" .. kk] or 0
                per[#per + 1] = format("%s %s |cff888888(%s of %s sold%s)|r", k == "Faction" and "F" or "N", r, Num(s["sold" .. kk] or 0),
                    Num((s["sold" .. kk] or 0) + (s["expired" .. kk] or 0)), c > 0 and (", " .. Num(c) .. " cancelled") or "")
            end
        end
        -- what came before the AHs were told apart (the trade log keeps only its last 300 entries)
        local rs = (s.sold or 0) - (s.sold_F or 0) - (s.sold_N or 0)
        local re = (s.expired or 0) - (s.expired_F or 0) - (s.expired_N or 0)
        if #per > 0 and rs + re > 0 then
            per[#per + 1] = format("|cff888888earlier, AH not kept: %s of %s sold|r", Num(max(0, rs)), Num(max(0, rs) + max(0, re)))
        end
        Row(tt, "Sell rate", #per > 0 and table.concat(per, "  ")
            or format("%s |cff888888(%s sold, %s expired%s)|r", rate, Num(s.sold or 0), Num(s.expired or 0),
                (s.cancelled or 0) > 0 and (", " .. Num(s.cancelled) .. " cancelled") or ""))
    elseif (s.posted or 0) > 0 then
        Row(tt, "Sell rate", format("|cff888888%s posted, none finished yet|r", Num(s.posted)))
    end
    if shift then
        if s.bought > 0 then Row(tt, "  bought", format("%d for %s", s.bought, Coins(s.spent)), true) end
        if s.revenue > 0 then Row(tt, "  sales / AH cut", format("%s / %s", Coins(s.revenue), Coins(s.cuts)), true) end
        if s.lost > 0 then Row(tt, "  deposits & fees lost", Coins(s.lost), true) end
    end
end

local function ShowHighscore(arg)
    local list = Ranked()
    if #list == 0 then Print("No profits or losses recorded yet. Sales count once their mail invoice is read.") return end
    local worst = (arg == "worst")
    local n = tonumber(arg) or 10
    local total = 0
    for _, s in ipairs(list) do total = total + s.profit end
    local winners = 0
    for _, s in ipairs(list) do if s.profit > 0 then winners = winners + 1 end end
    Print(worst and "Biggest lifetime losses:" or format("Top %d items by lifetime profit:", min(n, winners)))
    local shown = 0
    local from, to, step = 1, #list, 1
    if worst then from, to, step = #list, 1, -1 end
    for i = from, to, step do
        local s = list[i]
        if worst and s.profit >= 0 then break end
        if not worst and s.profit <= 0 then break end
        shown = shown + 1
        if shown > n then break end
        local name = s.id and ColorName(s.id)
        if not name or name:find("loading", 1, true) then name = s.name end -- name not loaded yet: use the logged one
        local avg = s.sold > 0 and format(", %s each", SignedCoins(s.saleProfit / s.sold)) or ""
        local detail = s.sales > 0 and format("%d sold in %d sale%s%s", s.sold, s.sales, s.sales == 1 and "" or "s", avg)
            or "deposits/fees lost, nothing sold yet"
        local split = SalesSplit(s)
        local rate = SellRate(s)
        local speed = SellSpeed(s)
        DEFAULT_CHAT_FRAME:AddMessage(format("  |cffffd100#%d|r %s: %s |cff888888(%s)|r%s%s%s", i, name, SignedCoins(s.profit), detail,
            split and ("  " .. split) or "", rate and ("  " .. rate .. " |cff888888sold|r") or "",
            speed and ("  |cff888888~" .. Duration(speed) .. "|r") or ""))
    end
    if shown == 0 then DEFAULT_CHAT_FRAME:AddMessage(worst and "  No losing items." or "  No profitable items yet.") end
    Print(format("Lifetime total: %s across %d items.", SignedCoins(total), #list))
end

-- Purchase lots (first in, first out) per item, used as cost when the item sells.
-- Each lot belongs to the character that bought/looted it (lot.char); lots from before that was
-- recorded have no owner and are used after the character's own.
-- tag (loot only): { farm = npc, fs = session start, ev = estimated value each } when looted at an
-- active farm, so what these items later sell for is credited to that farm session
local function AddLot(id, qty, unit, src, tag) -- src: nil = AH purchase, "vendor", "loot"
    ledger.lots[id] = ledger.lots[id] or {}
    local lots = ledger.lots[id]
    local last = lots[#lots]
    local me = CharName()
    if src == "loot" and last and last.src == "loot" and last.char == me
        and last.farm == (tag and tag.farm) and last.fs == (tag and tag.fs) then
        last.q, last.t = last.q + qty, time() -- keep loot as one growing record (per farm session)
        if tag and tag.ev then last.ev = tag.ev end
        return
    end
    table.insert(lots, { q = qty, u = unit, t = time(), src = src, char = me,
        farm = tag and tag.farm, fs = tag and tag.fs, ev = tag and tag.ev })
end

-- The lots this character can sell from: its own first (oldest first), then ones with no owner.
MyLots = function(id)
    local all = ledger and ledger.lots[id]
    if not all then return {} end
    local me, mine, loose = CharName(), {}, {}
    for _, lot in ipairs(all) do
        if lot.char == me then mine[#mine + 1] = lot elseif not lot.char then loose[#loose + 1] = lot end
    end
    for _, lot in ipairs(loose) do mine[#mine + 1] = lot end
    return mine
end
PriceHist.MyLots = MyLots -- (the simple tooltip, further up)

local function DropEmptyLots(id)
    local all = ledger.lots[id]
    if not all then return end
    for i = #all, 1, -1 do if (all[i].q or 0) <= 0 then table.remove(all, i) end end
    if #all == 0 then ledger.lots[id] = nil end
end

-- Average cost of the oldest qty units; consume=true removes them from the lots.
-- proceedsEach: what each unit sold for (after the AH cut / from the vendor) - credited to the farm
-- session the units were looted in. lootFirst: take looted units first (vendor sales).
CostOf = function(id, qty, consume, proceedsEach, lootFirst)
    local lots = MyLots(id)
    if #lots == 0 then return nil end
    if lootFirst then
        local loot, other = {}, {}
        for _, lot in ipairs(lots) do if lot.src == "loot" then loot[#loot + 1] = lot else other[#other + 1] = lot end end
        for _, lot in ipairs(other) do loot[#loot + 1] = lot end
        lots = loot
    end
    local need, cost, covered, bq, bc = qty, 0, 0, 0, 0
    for _, lot in ipairs(lots) do
        local take = min(need, lot.q)
        cost = cost + take * lot.u
        covered = covered + take
        if lot.src ~= "loot" then bq, bc = bq + take, bc + take * lot.u end -- bought (AH or vendor): a flip
        need = need - take
        if need <= 0 then break end
    end
    if consume then
        local left = covered
        for _, lot in ipairs(lots) do
            if left <= 0 then break end
            local take = min(left, lot.q)
            lot.q, left = lot.q - take, left - take
            if proceedsEach and lot.farm and take > 0 and Drops.Realized then
                pcall(Drops.Realized, lot.farm, lot.fs, take, take * proceedsEach, take * (lot.ev or 0))
            end
        end
        DropEmptyLots(id)
    end
    if covered == 0 then return nil end
    return cost, covered, bq, bc
end

-- Buying ---------------------------------------------------------------
local function CommitPurchase(p)
    if not p or not p.id or not p.total or p.total <= 0 then return end
    local unit = p.total / max(p.qty, 1)
    AddLot(p.id, p.qty, unit)
    AddEntry({ kind = "buy", id = p.id, name = NameOf(p.id), qty = p.qty, total = p.total, ah = p.ah })
    StatBuy(NameOf(p.id), p.id, p.qty, p.total)
    Print(format("Bought %s x%d on the %s for %s (%s each).", NameOf(p.id), p.qty, LABEL[p.ah] or "AH",
        Coins(p.total), Coins(unit)))
end

local function HookPurchases()
    hooksecurefunc(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(itemID, quantity)
        local total = lastCommodityTotal
        if not total and BuyCost then total = BuyCost(itemID, quantity) end
        pendingCommodityBuy = { id = itemID, qty = quantity, total = total, ah = currentAH }
    end)
    hooksecurefunc(C_AuctionHouse, "PlaceBid", function(auctionID, bidAmount)
        if not lastItemKey then return end
        local n = C_AuctionHouse.GetNumItemSearchResults(lastItemKey) or 0
        for i = 1, n do
            local r = C_AuctionHouse.GetItemSearchResultInfo(lastItemKey, i)
            if r and r.auctionID == auctionID then
                -- only buyouts are purchases; normal bids may still be outbid
                if r.buyoutAmount and bidAmount >= r.buyoutAmount then
                    local id = r.itemKey and r.itemKey.itemID or lastItemKey.itemID
                    -- items that can't stack: a "quantity N" row is N separate auctions; one purchase = one item
                    local maxStack = select(8, GetItemInfo(id))
                    local qty = (maxStack == nil or maxStack <= 1) and 1 or (r.quantity or 1)
                    pendingItemBuys[auctionID] = { id = id, qty = qty, total = bidAmount, ah = currentAH }
                end
                return
            end
        end
    end)
end

-- Posting --------------------------------------------------------------
local function HookPosting()
    local function remember(item, duration, quantity, unitPrice, isCommodity)
        local ok, id = pcall(C_Item.GetItemID, item)
        if not ok or not id or not unitPrice then return end
        local dep
        if isCommodity then
            local ok2, d = pcall(C_AuctionHouse.CalculateCommodityDeposit, id, duration, quantity)
            if ok2 then dep = d end
        else
            local ok2, d = pcall(C_AuctionHouse.CalculateItemDeposit, item, duration, quantity)
            if ok2 then dep = d end
        end
        if dep and dep > 0 and quantity and quantity > 0 and currentAH then
            local m = Market(currentAH)
            m.dep = m.dep or {}
            m.dep[id] = { d1 = dep / quantity, dN = dep / quantity * BULK, dur = duration, t = time() }
        end
        table.insert(pendingPosts, { id = id, name = NameOf(id), qty = quantity, unit = unitPrice,
            ah = currentAH, deposit = dep, char = CharName() })
    end
    hooksecurefunc(C_AuctionHouse, "PostCommodity", function(item, duration, quantity, unitPrice)
        remember(item, duration, quantity, unitPrice, true)
    end)
    hooksecurefunc(C_AuctionHouse, "PostItem", function(item, duration, quantity, bid, buyout)
        local each = buyout and (buyout / max(quantity or 1, 1)) or bid
        remember(item, duration, quantity or 1, each, false)
    end)
end

local function CommitPost(auctionID)
    local p = table.remove(pendingPosts, 1)
    if not p then return end
    p.t = time()
    p.auctionID = auctionID
    p.rs = PriceHist.Ruleset()
    if Acq.CarryTake then pcall(Acq.CarryTake, p) end
    table.insert(ledger.posts, p)
    AddEntry({ kind = "post", id = p.id, name = p.name, qty = p.qty, unit = p.unit, ah = p.ah, deposit = p.deposit })
    if Chart.AutoFav then pcall(Chart.AutoFav) end
    StatOutcome(p.name, p.id, "posted", p.qty, p.ah)
end

-- Oldest open posting of an item by name (for this character).
-- Auctions last at most 48 h: a posting older than that is gone (expired - on this client the expiry
-- message wasn't caught before, so many were left behind). Dropped so they're not mistaken for live ones.
local function PrunePosts()
    local cutoff = time() - 49 * 3600
    for i = #ledger.posts, 1, -1 do
        local p = ledger.posts[i]
        if p.t and p.t < cutoff then table.remove(ledger.posts, i) end
    end
end

-- Which of your postings of an item a sale or expiry belongs to. want:
--   nil        the oldest (expiries: listings run out in the order you posted them)
--   "cheapest" the cheapest (a sale message has no price, and buyers take the cheapest first - your
--              newer, lower listing sells before an older, higher one)
--   a number   the one at that price each (an invoice's amount), else the cheapest
FindPost = function(name, ah, want)
    PrunePosts()
    local best, bi
    for i, p in ipairs(ledger.posts) do
        if p.name == name and p.char == CharName() and (not ah or p.ah == ah) then
            if not want then return p, i end
            if type(want) == "number" and p.unit and math.abs(p.unit - want) <= max(1, want * 0.01) then return p, i end
            if not best or (p.unit or math.huge) < (best.unit or math.huge) then best, bi = p, i end
        end
    end
    if best then return best, bi end
    if ah then return FindPost(name, nil, want) end -- no posting logged on that AH: take any
end

-- Which AH a sale happened on, from the cut on its invoice (5% faction, 15% neutral). nil if too small to tell.
local function AHFromCut(total, cut)
    if not total or not cut or total < 100 then return nil end
    local rate = cut / total
    local f, n = math.abs(rate - CUT.Faction), math.abs(rate - CUT.Neutral)
    if min(f, n) > 0.03 then return nil end
    return (f < n) and "Faction" or "Neutral"
end

-- Selling ----------------------------------------------------------------
local function Pattern(fmt, fallback)
    fmt = fmt or fallback
    fmt = fmt:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
    fmt = fmt:gsub("%%s", "(.+)")
    fmt = fmt:gsub("%%d", "(%%d+)")
    return "^" .. fmt .. "$"
end
local SOLD_PATTERN, EXPIRED_PATTERN
-- Loot and vendor purchases also count as acquisitions (loot costs nothing, vendor items cost what you paid).
Acq = {}
do
    local pendingVendor = {}
    local LOOT_MULTI, LOOT_ONE

    local function Count(id) -- bags + bank
        local f = (C_Item and C_Item.GetItemCount) or GetItemCount
        local ok, n = pcall(f, id, true)
        return ok and n or 0
    end

    -- small trace in the data file, so a failing step can be found later
    local function Trace(msg)
        DB.acqTrace = DB.acqTrace or {}
        table.insert(DB.acqTrace, date("%H:%M:%S ") .. msg)
        while #DB.acqTrace > 30 do table.remove(DB.acqTrace, 1) end
    end
    Acq.Trace = Trace

    function Acq.Setup()
        LOOT_MULTI = Pattern(LOOT_ITEM_SELF_MULTIPLE, "You receive loot: %sx%d.")
        LOOT_ONE = Pattern(LOOT_ITEM_SELF, "You receive loot: %s.")
        if BuyMerchantItem then
            hooksecurefunc("BuyMerchantItem", function(index, quantity)
                local id = GetMerchantItemID and GetMerchantItemID(index)
                local price, stack, _, ext = MerchantInfo(index)
                Trace(format("buy index=%s qty=%s id=%s price=%s stack=%s ext=%s", tostring(index), tostring(quantity),
                    tostring(id), tostring(price), tostring(stack), tostring(ext)))
                if not id or not price or price <= 0 or ext then return end
                stack = max(stack or 1, 1)
                local want = quantity or stack
                for _, p in ipairs(pendingVendor) do
                    if p.id == id then p.want, p.t = p.want + want, GetTime() return end -- several clicks, one check
                end
                table.insert(pendingVendor, { id = id, want = want, unit = price / stack, before = Count(id),
                    money = GetMoney(), t = GetTime() })
            end)
        end
    end

    -- "You receive loot: [item]x5." (only your own loot matches these messages)
    function Acq.OnLoot(msg)
        if not (LOOT_MULTI and msg) then return end
        local link, n = msg:match(LOOT_MULTI)
        if not link then link, n = msg:match(LOOT_ONE), 1 end
        local id = link and GetItemInfoInstant(link)
        if id then
            local tag
            -- the contents of something you just opened (a clam from a farm): they belong to that farm,
            -- wherever you open it; the opened item leaves your records (no sale - its contents carry on)
            local po = Acq.pendingOpen
            if po and GetTime() - po.t < 5 then
                local inside = false
                for _, x in ipairs((Drops.Contents(po.id)) or {}) do if x.id == id then inside = true break end end
                if inside then
                    if not po.used then
                        po.used = true
                        pcall(CostOf, po.id, 1, true, nil, true)
                        if po.tag then Drops.NoteGot(po.tag.farm, po.tag.fs, po.id, -1) end -- it became its contents
                    end
                    if po.tag then tag = { farm = po.tag.farm, fs = po.tag.fs, ev = Drops.UnitValue(id) } end
                    AddLot(id, tonumber(n) or 1, 0, "loot", tag)
                    if tag then Drops.NoteGot(tag.farm, tag.fs, id, tonumber(n) or 1) end
                    if BagValue.WantSort then pcall(BagValue.WantSort) end
                    Trace(format("opened id=%d -> id=%d qty=%s", po.id, id, tostring(n)))
                    return
                end
            end
            if Drops.FarmTag then
                local farm, fs = Drops.FarmTag()
                if farm then tag = { farm = farm, fs = fs, ev = Drops.UnitValue(id) } end
            end
            AddLot(id, tonumber(n) or 1, 0, "loot", tag)
            if tag and tag.farm then Drops.NoteGot(tag.farm, tag.fs, id, tonumber(n) or 1) end
            Trace(format("loot id=%d qty=%s", id, tostring(n)))
            if BagValue.WantSort then pcall(BagValue.WantSort) end
        end
    end

    -- Opening something (right-click a clam): remember which farm it came from, for its contents
    function Acq.NoteOpen(bag, slot)
        if MerchantFrame and MerchantFrame:IsShown() then return end
        local info = C_Container and C_Container.GetContainerItemInfo and C_Container.GetContainerItemInfo(bag, slot)
        local id = info and info.itemID
        if not id or not (Drops.Contents and Drops.Contents(id)) then return end
        local tag
        for _, lot in ipairs(MyLots(id)) do
            if lot.src == "loot" and lot.farm then tag = { farm = lot.farm, fs = lot.fs } break end
        end
        Acq.pendingOpen = { id = id, tag = tag, t = GetTime() }
    end

    -- Flips: things you bought (on an AH or from a vendor) and then sold (on an AH or to a vendor) -
    -- what those units cost and what they brought (after the AH cut and deposits lost on the way).
    -- Kept: the last 5000 sales; older ones are added up per item (DB.flipOld).
    function Acq.FlipNote(id, q, c, g, to, t, ch)
        if not id or not q or q <= 0 then return end
        DB.flipLog = DB.flipLog or {}
        table.insert(DB.flipLog, { t = t or time(), id = id, ch = ch or CharName(), q = q, c = floor((c or 0) + 0.5),
            g = floor((g or 0) + 0.5), to = to })
        while #DB.flipLog > 5000 do
            local x = table.remove(DB.flipLog, 1)
            DB.flipOld = DB.flipOld or {}
            local o = DB.flipOld[x.id] or { q = 0, c = 0, g = 0, n = 0 }
            o.q, o.c, o.g, o.n = o.q + x.q, o.c + x.c, o.g + x.g, o.n + 1
            DB.flipOld[x.id] = o
        end
        if PriceHist.FlipShown then pcall(PriceHist.FlipShown) end
    end
    -- what you sold to a vendor that you had bought: one chat line per item, a moment after the last one
    local vendorFlips, vendorFlipToken = {}, 0
    local function SayVendorFlips()
        for id, v in pairs(vendorFlips) do
            local pr = v.g - v.c
            Print(format("Sold to the vendor: %s x%d - you paid %s, the vendor paid %s. %s %s",
                NameOf(id), v.q, Coins(v.c), Coins(v.g), pr >= 0 and "|cff40ff40Flip profit:|r" or "|cffff6060Flip loss:|r", Coins(math.abs(pr))))
        end
        vendorFlips = {}
    end

    -- Selling to a vendor: noted when you right-click an item at a merchant, confirmed once the gold
    -- arrives; the units leave your records (looted ones first) and a farm session gets what they fetched.
    local pendingSell = {}
    function Acq.NoteVendorSell(bag, slot)
        if not (MerchantFrame and MerchantFrame:IsShown()) then return end
        local info = C_Container and C_Container.GetContainerItemInfo and C_Container.GetContainerItemInfo(bag, slot)
        local id, count = info and info.itemID, info and info.stackCount
        if not id or (info.hasNoValue) then return end
        local unit = VendorSellPrice(id)
        if not unit or unit <= 0 then return end
        pendingSell[#pendingSell + 1] = { id = id, count = count or 1, unit = unit, money = GetMoney(), t = GetTime() }
    end
    function Acq.CheckVendorSells()
        for i = #pendingSell, 1, -1 do
            local p = pendingSell[i]
            if GetMoney() - p.money >= p.unit * p.count then
                local _, _, bq, bc = CostOf(p.id, p.count, true, p.unit, true)
                if bq and bq > 0 then
                    Acq.FlipNote(p.id, bq, bc, bq * p.unit, "Vendor")
                    local v = vendorFlips[p.id] or { q = 0, c = 0, g = 0 }
                    v.q, v.c, v.g = v.q + bq, v.c + bc, v.g + bq * p.unit
                    vendorFlips[p.id] = v
                    vendorFlipToken = vendorFlipToken + 1
                    local tok = vendorFlipToken
                    C_Timer.After(2, function() if tok == vendorFlipToken then SayVendorFlips() end end)
                end
                table.remove(pendingSell, i)
            elseif GetTime() - p.t > 10 then
                table.remove(pendingSell, i) -- didn't sell (or bought back)
            end
        end
    end

    -- A vendor purchase counts once the items are actually in your bags.
    -- Confirmed by the items arriving or by the gold you paid, whichever shows first.
    function Acq.OnBagUpdate()
        if #pendingSell > 0 then Acq.CheckVendorSells() end
        for i = #pendingVendor, 1, -1 do
            local p = pendingVendor[i]
            local byBags = Count(p.id) - p.before
            local byMoney = p.unit > 0 and floor((p.money - GetMoney()) / p.unit + 0.5) or 0
            local got = min(max(byBags, byMoney), p.want)
            if got > 0 and (got >= p.want or GetTime() - p.t > 2) then
                AddLot(p.id, got, p.unit, "vendor")
                Trace(format("vendor recorded id=%d qty=%d unit=%s (bags +%d, gold %d)", p.id, got, tostring(p.unit), byBags, byMoney))
                table.remove(pendingVendor, i)
            elseif GetTime() - p.t > 10 then
                Trace(format("vendor dropped id=%d (bags +%d, gold %d)", p.id, byBags, byMoney))
                table.remove(pendingVendor, i) -- purchase didn't happen
            end
        end
    end

    -- What this character holds that its lots can cover: bags, bank, its active auctions, sold
    -- items not yet collected, and what was in its mailbox when it last looked.
    -- nil = can't tell right now (a sale with unknown quantity is on its way).
    -- Items between places right now: the mailbox or a trade open, or something on the cursor.
    function Acq.InTransit()
        if MailFrame and MailFrame:IsShown() then return true end
        if TradeFrame and TradeFrame:IsShown() then return true end
        if CursorHasItem and CursorHasItem() then return true end
        return false
    end

    local function Holding(id)
        local me = CharName()
        local owned = Count(id)
        -- attached to a mail being written: still yours until it's sent
        if SendMailFrame and SendMailFrame:IsShown() and GetSendMailItem then
            for i = 1, ATTACHMENTS_MAX_SEND or 12 do
                local _, itemID, _, count = GetSendMailItem(i)
                if itemID == id then owned = owned + (count or 1) end
            end
        end
        for _, p in ipairs(ledger.posts) do
            if p.id == id and p.char == me then owned = owned + (p.qty or 0) end
        end
        for _, inc in ipairs(ledger.incoming) do
            if inc.id == id and inc.char == me then
                if not inc.qty then return nil end
                owned = owned + inc.qty
            end
        end
        local mb = DB.mailHold and DB.mailHold[me]
        if mb and mb.items then owned = owned + (mb.items[id] or 0) end
        return owned, mb and mb.t or 0
    end

    -- This character's lots can't exceed what it holds: items cooked with, vendored, destroyed or
    -- given away drop off, oldest first. Lots newer than the last look at the mailbox are kept
    -- (an AH purchase can be waiting there unseen).
    function Acq.Trim(id)
        local all = ledger.lots[id]
        if not all then
            local owned = Holding(id)
            if owned and Acq.CarryTrim then pcall(Acq.CarryTrim, id, owned) end
            return
        end
        local me = CharName()
        local owned, mailSeen = Holding(id)
        if not owned then return end
        if Acq.CarryTrim then pcall(Acq.CarryTrim, id, owned) end
        local mine = 0
        for _, lot in ipairs(all) do if lot.char == me then mine = mine + lot.q end end
        local excess = mine - owned
        if excess <= 0 then return end
        for _, lot in ipairs(all) do
            if excess <= 0 then break end
            local since = lot.since or lot.t or 0
            local protected = (lot.src ~= "loot" and lot.src ~= "vendor") and since > mailSeen
            if lot.char == me and not protected then
                local take = min(excess, lot.q)
                lot.q, excess = lot.q - take, excess - take
            end
        end
        DropEmptyLots(id)
    end

    -- Mailing items to one of your own characters moves their cost with them.
    -- Mailed to another of your characters: the units' purchase records go with them. extraEach: the
    -- postage per unit, added to their cost (so it comes off the profit when they sell); units with no
    -- record get one with just the postage.
    function Acq.Move(id, qty, toChar, extraEach)
        extraEach = extraEach or 0
        if not toChar or qty <= 0 then return end
        if not ledger.lots[id] then
            if extraEach <= 0 then return end
            ledger.lots[id] = {}
        end
        local all = ledger.lots[id]
        local left, moved = qty, {}
        for _, lot in ipairs(MyLots(id)) do
            if left <= 0 then break end
            local take = min(left, lot.q)
            lot.q, left = lot.q - take, left - take
            moved[#moved + 1] = { q = take, u = lot.u + extraEach, t = lot.t, src = lot.src, char = toChar, since = time(),
                farm = lot.farm, fs = lot.fs, ev = lot.ev, post = extraEach > 0 and extraEach or nil }
        end
        if left > 0 and extraEach > 0 then
            moved[#moved + 1] = { q = left, u = extraEach, t = time(), src = "mail", char = toChar, since = time(), post = extraEach }
        end
        for _, m in ipairs(moved) do table.insert(all, m) end
        table.sort(all, function(a, b) return (a.t or 0) < (b.t or 0) end)
        DropEmptyLots(id)
    end

    -- Old lots (from before lots had an owner): this character claims the newest of them,
    -- up to what it holds. The rest stay ownerless (another character may hold them).
    function Acq.Claim()
        local me = CharName()
        DB.lotsClaimed = DB.lotsClaimed or {}
        if DB.lotsClaimed[me] then return 0 end
        local claimed = 0
        for id, all in pairs(ledger.lots) do
            local owned = Holding(id)
            if owned then
                for _, lot in ipairs(all) do if lot.char == me then owned = owned - lot.q end end
                for i = #all, 1, -1 do
                    if owned <= 0 then break end
                    local lot = all[i]
                    if not lot.char then
                        if lot.q <= owned then
                            lot.char, owned, claimed = me, owned - lot.q, claimed + lot.q
                        else
                            table.insert(all, i + 1, { q = owned, u = lot.u, t = lot.t, src = lot.src, char = me })
                            lot.q, claimed, owned = lot.q - owned, claimed + owned, 0
                        end
                    end
                end
            end
        end
        DB.lotsClaimed[me] = true
        return claimed
    end

    -- keep an eye on bags and the mailbox
    local watch = CreateFrame("Frame")
    watch:RegisterEvent("BAG_UPDATE_DELAYED")
    watch:RegisterEvent("MAIL_INBOX_UPDATE")
    watch:RegisterEvent("PLAYER_LOGIN")
    local trimPending
    watch:SetScript("OnEvent", function(_, event)
        -- the login event can arrive here before the trade log is loaded: wait for it
        if event == "PLAYER_LOGIN" then
            local tries = 0
            local function claim()
                tries = tries + 1
                if not ledger then
                    if tries < 30 then C_Timer.After(2, claim) end
                    return
                end
                local ok, n = pcall(Acq.Claim)
                if not ok then Print("Matching purchase records failed: " .. tostring(n)) return end
                if n and n > 0 then
                    Print(format("Matched %d items in %s's bags to purchase records from before records were per character.", n, CharName()))
                end
            end
            C_Timer.After(10, claim)
            return
        end
        if not ledger then return end
        if event == "MAIL_INBOX_UPDATE" then
            local items = {}
            for i = 1, GetInboxNumItems() or 0 do
                for a = 1, ATTACHMENTS_MAX_RECEIVE or 16 do
                    local _, itemID, _, count = GetInboxItem(i, a)
                    if itemID then items[itemID] = (items[itemID] or 0) + (count or 1) end
                end
            end
            DB.mailHold = DB.mailHold or {}
            DB.mailHold[CharName()] = { t = time(), items = items }
            return
        end
        if trimPending then return end
        trimPending = true
        local function TrimAll()
            trimPending = nil
            if not (DB.lotsClaimed and DB.lotsClaimed[CharName()]) then return end
            -- Not while things are on their way somewhere: items attached to a mail you're writing, in a
            -- trade window or on the cursor have left the bags but are still yours - trimming then dropped
            -- their purchase records (58 Chunks of Boar Meat reached another character costing only postage).
            if Acq.InTransit() then
                trimPending = true
                C_Timer.After(5, TrimAll)
                return
            end
            for id in pairs(ledger.lots) do pcall(Acq.Trim, id) end
        end
        C_Timer.After(3, TrimAll)
    end)

    -- How the oldest qty units were acquired: { ah = {q, cost}, vendor = {...}, loot = {...} }
    function Acq.Breakdown(id, qty)
        local out, need = {}, qty
        for _, lot in ipairs(MyLots(id)) do
            if need <= 0 then break end
            local take = min(need, lot.q)
            local src = lot.src or "ah"
            out[src] = out[src] or { q = 0, cost = 0 }
            out[src].q = out[src].q + take
            out[src].cost = out[src].cost + take * lot.u
            need = need - take
        end
        return out
    end
end


-- Reposting: deposits lost on expired or cancelled auctions stay with exactly the units that came back
-- (per character, per item: a pool of returned units and what they've lost so far). Posting takes
-- units from that pool first (the ones you got back are the ones you repost); fresh units carry nothing.
-- When those units sell, their lost deposits are counted against that sale and are gone from the pool,
-- so nothing piles up. Units used, vendored or given away leave the pool too.
do
    local function Pool(id, char, make)
        ledger.carry = ledger.carry or {}
        char = char or CharName()
        local c = ledger.carry[char]
        if not c then
            if not make then return nil end
            c = {}
            ledger.carry[char] = c
        end
        local pl = c[id]
        if not pl and make then pl = { q = 0, a = 0, n = 0 } c[id] = pl end
        return pl, c
    end

    -- units came back from the AH (expired or cancelled): they've now lost `lost` in deposits in total
    function Acq.CarryReturn(id, qty, lost, times, char)
        if not id or not qty or qty <= 0 then return end
        local pl = Pool(id, char, true)
        pl.q = pl.q + qty
        pl.a = pl.a + (lost or 0)
        pl.n = max(pl.n or 0, times or 1)
        pl.t = time()
    end

    -- a new posting takes returned units first; the posting carries their share of the lost deposits
    function Acq.CarryTake(p)
        local pl, c = Pool(p.id, p.char)
        if not pl or pl.q <= 0 or not p.qty or p.qty <= 0 then return end
        local take = min(p.qty, pl.q)
        local share = pl.a * take / pl.q
        pl.q, pl.a = pl.q - take, pl.a - share
        p.carry, p.carryQ, p.rp = floor(share + 0.5), take, pl.n
        if pl.q <= 0 then c[p.id] = nil end
    end

    -- part of a posting leaves the AH (sold or cancelled): its share of what the posting carries
    function Acq.CarryPart(p, qty)
        if not p or not p.carry or p.carry <= 0 or not p.qty or p.qty <= 0 then return 0 end
        local part = floor(p.carry * min(qty, p.qty) / p.qty + 0.5)
        p.carry = p.carry - part
        return part
    end

    -- what qty units about to be posted would carry (for the Sell tab): amount, units, times reposted
    function Acq.CarryFor(id, qty)
        local pl = Pool(id)
        if not pl or pl.q <= 0 then return 0, 0, 0 end
        local take = min(qty, pl.q)
        return pl.a * take / pl.q, take, pl.n or 0
    end

    -- returned units that were used up, vendored or mailed away leave the pool (oldest assumption: these)
    function Acq.CarryTrim(id, owned)
        local pl, c = Pool(id)
        if not pl or not owned then return end
        local posted = 0
        for _, p in ipairs(ledger.posts) do
            if p.id == id and p.char == CharName() then posted = posted + (p.qty or 0) end
        end
        local free = max(0, owned - posted) -- units not on the AH right now
        if pl.q > free then
            if free <= 0 then c[id] = nil return end
            pl.a, pl.q = pl.a * free / pl.q, free
        end
    end
end

-- Summary text for a sale, shared by the chat line and /history.
local function SaleText(e)
    -- plain words: sold for, you paid, profit or loss
    local parts = {}
    if e.total then
        parts[#parts + 1] = "sold for " .. Coins(e.total)
    elseif e.unit then
        parts[#parts + 1] = "sold for " .. Coins(e.unit) .. " each"
    end
    if e.cost then
        parts[#parts + 1] = "you paid " .. Coins(e.cost) .. (e.costEach and " each" or "")
    else
        parts[#parts + 1] = "|cff888888you didn't buy it on the AH|r"
    end
    if e.cut then parts[#parts + 1] = "the AH took " .. Coins(e.cut) end
    local text = table.concat(parts, ", ")
    if e.profit then
        local p = e.profit - ((e.carry and not e.perItem) and e.carry or 0)
        text = text .. format(". %s %s%s", p >= 0 and "|cff40ff40Profit:|r" or "|cffff6060Loss:|r", Coins(math.abs(p)), e.perItem and " each" or "")
        if e.carry and e.carry > 0 and not e.perItem then
            text = text .. format(" |cff888888(after %s in deposits lost when it didn't sell before)|r", Coins(e.carry))
        end
    end
    if not e.confirmed then text = text .. " |cff888888(the exact amount comes with your mail)|r" end
    return text
end

local lastSold = { msg = nil, at = 0, suffix = nil }

-- Called for "A buyer has been found for your auction of X." Returns the text to add to that line.
local ownedSyncPending -- a background refresh of your auctions list is on its way
local function OnSoldMessage(msg)
    local now = GetTime()
    if lastSold.msg == msg and now == lastSold.at then return lastSold.suffix end -- same line, several chat windows (same frame)
    local name = msg:match(SOLD_PATTERN)
    if not name then return end
    local qtyInName = name:match("%((%d+)%)%s*$") or name:match("[xX](%d+)%s*$")
    name = name:gsub("%s*%(%d+%)%s*$", ""):gsub("%s*[xX]%d+%s*$", "")

    local p = FindPost(name, nil, "cheapest")
    local e = { kind = "sell", name = name, confirmed = false }
    if p then
        e.id, e.ah, e.unit, e.deposit = p.id, p.ah, p.unit, p.deposit
        if p.t then
            e.sellSecs = time() - p.t -- how long it took to sell
            StatSpeed(name, p.id, e.sellSecs, p.ah)
        end
        local qty = tonumber(qtyInName) or (p.qty == 1 and 1 or nil)
        local cutRate = CUT[p.ah] or 0.05
        if qty then
            e.qty = qty
            e.total = p.unit * qty
            e.cut = floor(e.total * cutRate + 0.5)
            local cost = CostOf(p.id, qty, false)
            e.cost = cost
            e.profit = e.total - e.cut - (cost or 0)
            local dep = p.deposit and p.qty and p.qty > 0 and floor(p.deposit * qty / p.qty + 0.5) or 0
            e.received = e.total - e.cut + dep -- sale - cut + refunded deposit, as the mail pays it
            if p.carry and p.carry > 0 and p.qty and p.qty > 0 then -- estimate; the invoice settles it
                e.carry, e.rp = floor(p.carry * min(qty, p.qty) / p.qty + 0.5), p.rp
            end
        else
            -- quantity of a partial stack sale isn't in the message: show per item until the mail arrives
            local cost = CostOf(p.id, 1, false)
            e.perItem = true
            e.profit = p.unit * (1 - cutRate) - (cost or 0)
            e.cost = cost and cost or nil
            if e.cost then e.costEach = true end
        end
    end
    AddEntry(e)
    if AddIncoming then AddIncoming(e) end
    -- Part of a stack sold: the message has no quantity, so the amount is unknown. At the AH, ask for
    -- your auctions list (in the background) - it has the exact quantity and amount of every sale.
    -- On the Auctions tab Blizzard refreshes that list itself, so leave it alone there.
    if not e.qty then
        local ah = AuctionHouseFrame
        if ah and ah:IsShown() and not (ah.AuctionsFrame and ah.AuctionsFrame:IsShown()) and not ownedSyncPending and not scanState then
            ownedSyncPending = true
            C_Timer.After(1.5, function()
                ownedSyncPending = nil
                if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
                if AuctionHouseFrame.AuctionsFrame and AuctionHouseFrame.AuctionsFrame:IsShown() then return end
                if scanState then return end -- don't send requests while a scan waits for its data
                local sorts = AuctionHouseFrame.GetSortsForContext and AuctionHouseSearchContext
                    and AuctionHouseFrame:GetSortsForContext(AuctionHouseSearchContext.AllAuctions) or {}
                pcall(C_AuctionHouse.QueryOwnedAuctions, sorts)
            end)
        end
    end
    local suffix = " |cff33ccff(" .. SaleText(e) .. ")|r"
    lastSold.msg, lastSold.at, lastSold.suffix = msg, now, suffix
    return suffix
end

-- fromMail: found as an "Auction expired" mail. The game only says "your auction has expired" while
-- you're online on that character - gear running out overnight or while you were on another one came
-- back by mail and was never counted (your Neutral gear was posted 5-6 times, 2 expiries logged).
-- An expiry the message already logged isn't counted again when its mail comes.
local function OnExpiredMessage(msg, fromMail)
    local name = msg:match(EXPIRED_PATTERN)
    if not name then return end
    ledger.expNoted = ledger.expNoted or {}
    local now = time()
    for i = #ledger.expNoted, 1, -1 do
        if now - (ledger.expNoted[i].t or 0) > 3 * 86400 then table.remove(ledger.expNoted, i) end
    end
    if fromMail then
        for i, x in ipairs(ledger.expNoted) do
            if x.name == name and x.char == CharName() then table.remove(ledger.expNoted, i) return end
        end
    end
    local p, i = FindPost(name)
    if fromMail and not p then return end -- nothing of yours open to match it to
    if not fromMail then ledger.expNoted[#ledger.expNoted + 1] = { name = name, char = CharName(), t = now } end
    local e = { kind = "expire", name = name, mail = fromMail or nil }
    local carried, times = 0, 1
    if p then
        e.id, e.qty, e.ah, e.deposit = p.id, p.qty, p.ah, p.deposit
        carried, times = p.carry or 0, (p.rp or 0) + 1
        table.remove(ledger.posts, i)
        -- these units now carry this deposit too (plus what they lost before)
        pcall(Acq.CarryReturn, p.id, p.qty, (p.deposit or 0) + carried, times, p.char)
    end
    AddEntry(e)
    StatLoss(name, e.id, e.deposit)
    StatOutcome(name, e.id, "expired", e.qty or 1, e.ah)
    Print(format("Not sold: %s came back%s.%s%s", name, fromMail and " in the mail" or "", e.deposit and (" You lost the " .. Coins(e.deposit) .. " you paid to post it.") or "",
        times > 1 and format(" That's %d times now (%s lost in all).", times, Coins((e.deposit or 0) + carried)) or ""))
end

-- Mail invoices give the exact sale: total, quantity, deposit and cut.
ScanInvoices = function()
    if not GetInboxNumItems or not GetInboxInvoiceInfo then return end
    local inMailbox = {} -- sale invoices currently waiting in the mailbox
    local shown, total = GetInboxNumItems()
    Acq.expMail = Acq.expMail or Pattern(AUCTION_EXPIRED_MAIL_SUBJECT, "Auction expired: %s")
    local expSeen = {}
    for i = 1, shown or 0 do
        local _, _, sender, subject, _, _, daysLeft = GetInboxHeaderInfo(i)
        local invoiceType, itemName, _, bid, _, deposit, consignment, _, _, _, count = GetInboxInvoiceInfo(i)
        local expName = not invoiceType and type(subject) == "string" and not (issecretvalue and issecretvalue(subject))
            and subject:match(Acq.expMail)
        if expName then
            -- an auction that ran out: count it once per mail (same item expiring together: nth mail)
            expSeen[expName] = (expSeen[expName] or 0) + 1
            local bucket = floor((time() + (daysLeft or 0) * 86400) / 600)
            local function k(b) return format("x|%s|%d|%d", expName, expSeen[expName], b) end
            if not (ledger.seenMail[k(bucket)] or ledger.seenMail[k(bucket - 1)] or ledger.seenMail[k(bucket + 1)]) then
                ledger.seenMail[k(bucket)] = time() + 31 * 86400
                OnExpiredMessage((ERR_AUCTION_EXPIRED_S or "Your auction of %s has expired."):format(expName), true)
            end
        end
        if invoiceType == "seller" and itemName and bid then
            count = count or 1
            table.insert(inMailbox, { name = itemName, qty = count })
            -- stable id for this mail: its expiry time (rounded) + contents
            local bucket = floor((time() + (daysLeft or 0) * 86400) / 600)
            local function k(b) return format("%s|%d|%d|%d", itemName, bid, count, b) end
            local key = k(bucket)
            if not (ledger.seenMail[key] or ledger.seenMail[k(bucket - 1)] or ledger.seenMail[k(bucket + 1)]) then
                ledger.seenMail[key] = time() + 31 * 86400
                -- match the oldest unconfirmed sale of this item from a chat message
                local e
                for _, x in ipairs(ledger.entries) do
                    if x.kind == "sell" and not x.confirmed and x.name == itemName and x.char == CharName() then e = x break end
                end
                local offline = not e
                if not e then e = AddEntry({ kind = "sell", name = itemName }) end
                -- the invoice's cut tells which AH it sold on (the same item can be listed on both)
                local cutAH = AHFromCut(bid, consignment)
                local p, pi = FindPost(itemName, cutAH or e.ah, count and count > 0 and bid and bid / count or "cheapest")
                e.id = e.id or (p and p.id)
                e.ah = cutAH or e.ah or (p and p.ah)
                if not e.ah and sender then -- e.g. "Booty Bay Auction House" -> neutral
                    e.ah = "Faction"
                    for zone in pairs(NEUTRAL_ZONES) do
                        if sender:find(zone, 1, true) then e.ah = "Neutral" break end
                    end
                end
                e.qty, e.total, e.deposit, e.cut = count, bid, deposit, consignment
                e.unit, e.perItem, e.costEach = bid / count, nil, nil
                local cost, _, fq, fc
                if e.id then cost, _, fq, fc = CostOf(e.id, count, true, (bid - (consignment or 0)) / max(1, count)) end
                e.cost = cost
                e.profit = bid - (consignment or 0) - (cost or 0)
                e.confirmed = true
                StatSale(e) -- (lifetime stats already counted the lost deposits when they were lost)
                if p then
                    -- deposits these units lost on earlier expiries/cancels: counted against this sale, then gone
                    e.carry, e.rp = nil, nil
                    local part = Acq.CarryPart(p, count)
                    if part > 0 then e.carry, e.rp = part, p.rp end
                    p.qty = p.qty - count
                    p.sold = (p.sold or 0) + count -- (the Auctions tab's sold / left counts)
                    if fq and fq > 0 then -- the bought ones: a flip (their share of the lost deposits too)
                        local each = (bid - (consignment or 0)) / max(1, count)
                        Acq.FlipNote(e.id, fq, fc, fq * each - (e.carry or 0) * fq / max(1, count), e.ah)
                        fq = nil
                    end
                    if p.qty <= 0 then
                        table.remove(ledger.posts, pi)
                        ledger.soldOut = ledger.soldOut or {}
                        table.insert(ledger.soldOut, { id = p.id, ah = p.ah, char = p.char, t = p.t, sold = p.sold, done = time() })
                    end
                end
                if fq and fq > 0 then
                    Acq.FlipNote(e.id, fq, fc, fq * (bid - (consignment or 0)) / max(1, count), e.ah)
                end
                if offline then
                    Print(format("Sold while you were away: %s x%d - %s", itemName, count, SaleText(e)))
                end
            end
        end
    end
    -- timers: mark the sales whose mail is here; clear the ones whose gold was already picked up
    if ReconcileIncoming then ReconcileIncoming(inMailbox, (total or shown or 0) <= (shown or 0)) end
    -- forget mail ids that can no longer exist
    local now = time()
    for k, exp in pairs(ledger.seenMail) do
        if exp < now then ledger.seenMail[k] = nil end
    end
end

-- /history -------------------------------------------------------------
local function ShowHistory(n)
    n = n or 10
    local list = ledger.entries
    if #list == 0 then Print("No auction house transactions logged yet.") return end
    Print(format("Last %d auction house transactions:", min(n, #list)))
    local profitSum, sales = 0, 0
    for i = max(1, #list - n + 1), #list do
        local e = list[i]
        local when = date("%d %b %H:%M", e.t)
        local item = (e.name or "?") .. (e.qty and (" x" .. e.qty) or "")
        local where = e.ah and (" |cff888888(" .. (LABEL[e.ah] or e.ah) .. ")|r") or ""
        local line
        if e.kind == "buy" then
            line = format("|cffffd100Bought|r %s%s: %s (%s each)", item, where, Coins(e.total), Coins(e.total / max(e.qty, 1)))
        elseif e.kind == "post" then
            line = format("|cff33ccffPosted|r %s%s at %s each%s", item, where, Coins(e.unit),
                e.deposit and (", deposit " .. Coins(e.deposit)) or "")
        elseif e.kind == "sell" then
            line = format("|cff00ff00Sold|r %s%s: %s", item, where, SaleText(e))
            if e.profit and not e.perItem then profitSum, sales = profitSum + e.profit, sales + 1 end
        elseif e.kind == "cancel" then
            local lost = (e.deposit or 0) + (e.fee or 0)
            line = format("|cffff8800Cancelled|r %s%s: lost %s%s", item, where, Coins(lost),
                (e.fee or 0) > 0 and format(" (deposit %s + fee %s)", Coins(e.deposit or 0), Coins(e.fee)) or " (deposit)")
            profitSum = profitSum - lost
        elseif e.kind == "expire" then
            line = format("|cffff5555Expired|r %s%s%s", item, where,
                e.deposit and (": deposit lost " .. Coins(e.deposit)) or "")
            if e.deposit then profitSum = profitSum - e.deposit end
        elseif e.kind == "postage" then
            line = format("|cffccccccMailed|r %d item%s to %s: postage %s |cff888888(in their cost)|r", e.n or 0, e.n == 1 and "" or "s",
                ((e.to or "?"):gsub("%-.*$", "")), Coins(e.total or 0))
        end
        DEFAULT_CHAT_FRAME:AddMessage(format("  |cff888888%s|r  %s%s", when, line or e.kind,
            (e.char and e.char ~= CharName()) and (" |cff888888[" .. e.char .. "]|r") or ""))
    end
    if sales > 0 or profitSum ~= 0 then
        Print(format("Profit in this list (sales minus lost deposits and cancel fees): %s", SignedCoins(profitSum)))
    end
end

SetupLedger = function()
    -- selling to a vendor (right-click at a merchant)
    if C_Container and C_Container.UseContainerItem then
        hooksecurefunc(C_Container, "UseContainerItem", function(bag, slot)
            pcall(Acq.NoteVendorSell, bag, slot)
            pcall(Acq.NoteOpen, bag, slot)
        end)
    end
    DB.ledger = DB.ledger or {}
    ledger = DB.ledger
    ledger.entries = ledger.entries or {}
    ledger.lots = ledger.lots or {}
    ledger.posts = ledger.posts or {}
    -- the ruleset became known only now (after login): its own trade log from here on
    PriceHist.Own.Relink = function()
        DB.ledger = DB.ledger or {}
        ledger = DB.ledger
        for _, k in ipairs({ "entries", "lots", "posts", "carry", "seenMail", "incoming" }) do ledger[k] = ledger[k] or {} end
        DB.itemStats = DB.itemStats or {}
    end
    if PrunePosts then PrunePosts() end
    ledger.carry = ledger.carry or {}
    ledger.seenMail = ledger.seenMail or {}
    ledger.incoming = ledger.incoming or {}
    if ledger.incomingVersion ~= 2 then
        -- timers whose gold arrived before pickup tracking existed can't be matched to a mail any more
        local now = time()
        for i = #ledger.incoming, 1, -1 do
            if (ledger.incoming[i].arriveAt or 0) <= now then table.remove(ledger.incoming, i) end
        end
        ledger.incomingVersion = 2
    end
    DB.itemStats = DB.itemStats or {}
    if ledger.statsVersion ~= 4 then -- (re)count the existing trade log once per stats format
        BuildStatsFromLog()
        ledger.statsVersion = 4
    end
    StatsByAH() -- once: the per-AH sold/expired counts from the log
    pcall(PriceHist.StatsCounts) -- once: how many times posted / back unsold per AH, from the log
    if not ledger.speedSplit then
        -- once: split the timed sales still in the log per AH (lifetime totals stay as they are)
        for _, e in ipairs(ledger.entries) do
            if e.kind == "sell" and e.confirmed and e.sellSecs and e.sellSecs >= 0 and (e.ah == "Faction" or e.ah == "Neutral") then
                local st = DB.itemStats[e.name]
                if st then
                    local k = e.ah == "Faction" and "F" or "N"
                    st["speedSum" .. k] = (st["speedSum" .. k] or 0) + e.sellSecs
                    st["speedN" .. k] = (st["speedN" .. k] or 0) + 1
                end
            end
        end
        ledger.speedSplit = true
    end
    DB.settings.mailDelay = DB.settings.mailDelay or 3600
    if DB.settings.mailAutoShow == nil then DB.settings.mailAutoShow = true end
    Acq.Setup()
    Acq.Trace("setup done (vendor + loot tracking active)")
    SOLD_PATTERN = Pattern(ERR_AUCTION_SOLD_S, "A buyer has been found for your auction of %s.")
    EXPIRED_PATTERN = Pattern(ERR_AUCTION_EXPIRED_S, "Your auction of %s has expired.")
    if C_AuctionHouse then
        HookPurchases()
        HookPosting()
        HookCancels()
    end
    for _, fn in ipairs({ "TakeInboxMoney", "AutoLootMailItem" }) do
        if _G[fn] then
            hooksecurefunc(fn, function(index) pcall(OnMailMoneyTaken, index) end)
        end
    end
    -- add the profit summary to the sold line itself
    if ChatFrame_AddMessageEventFilter then
        ChatFrame_AddMessageEventFilter("CHAT_MSG_SYSTEM", function(_, _, msg, ...)
            if msg and not ledger.notifyMode and msg:match(SOLD_PATTERN) then
                local ok, suffix = pcall(OnSoldMessage, msg)
                if ok and suffix then return false, msg .. suffix, ... end
            end
        end)
    end

    if DB.settings.mailShown then ShowMailWindow(true) end
    SLASH_FPINCOMING1 = "/incoming"
    SlashCmdList.FPINCOMING = function() ShowMailWindow() end

    SLASH_FPHIGHSCORE1 = "/highscore"
    SlashCmdList.FPHIGHSCORE = function(msg) ShowHighscore(strtrim(msg or ""):lower()) end

    SLASH_FPHISTORY1, SLASH_FPHISTORY2 = "/history", "/fplog"
    SlashCmdList.FPHISTORY = function(msg)
        msg = strtrim(msg or ""):lower()
        if msg == "clear" then
            wipe(ledger.entries)
            Print("Transaction history cleared (purchase costs and open postings are kept).")
        else
            ShowHistory(tonumber(msg) or 10)
        end
    end
end

LedgerEvent = function(event, ...)
    if not ledger then return end
    if event == "COMMODITY_PRICE_UPDATED" then
        local _, total = ...
        lastCommodityTotal = total
    elseif event == "COMMODITY_PURCHASE_SUCCEEDED" or event == "COMMODITY_PURCHASED" then
        if pendingCommodityBuy then
            CommitPurchase(pendingCommodityBuy)
            pendingCommodityBuy, lastCommodityTotal = nil, nil
        end
    elseif event == "COMMODITY_PURCHASE_FAILED" then
        pendingCommodityBuy, lastCommodityTotal = nil, nil
    elseif event == "AUCTION_HOUSE_PURCHASE_COMPLETED" then
        local auctionID = ...
        if BulkCompleted then pcall(BulkCompleted, auctionID) end
        local p = pendingItemBuys[auctionID]
        if p then
            CommitPurchase(p)
            pendingItemBuys[auctionID] = nil
        end
    elseif event == "AUCTION_HOUSE_AUCTION_CREATED" then
        CommitPost(...)
    elseif event == "AUCTION_CANCELED" then
        if OnAuctionCanceled then OnAuctionCanceled(...) end
    elseif event == "AUCTION_HOUSE_POST_ERROR" then
        table.remove(pendingPosts, 1)
    elseif event == "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION" then
        -- the modern client tells about sold/expired auctions here (the chat window prints it itself,
        -- not as a system message): notification, item name
        local note, text = ...
        local N = Enum and Enum.AuctionHouseNotification
        if not (N and text) or (issecretvalue and issecretvalue(text)) then return end
        if note == N.AuctionSold then
            local msg = (ERR_AUCTION_SOLD_S or "A buyer has been found for your auction of %s."):format(text)
            if lastSold.msg == msg and GetTime() - lastSold.at < 1 then return end -- the system message had it
            ledger.notifyMode = true
            local suffix = OnSoldMessage(msg)
            if suffix then Print(text .. suffix) end
        elseif note == N.AuctionExpired then
            local msg = (ERR_AUCTION_EXPIRED_S or "Your auction of %s has expired."):format(text)
            ledger.notifyMode = true
            OnExpiredMessage(msg)
        end
    elseif event == "CHAT_MSG_SYSTEM" then
        local msg = ...
        if msg and ledger.notifyMode then
            -- sales/expiries come by notification on this client; a system copy would count them twice
        elseif msg then
            if msg:match(SOLD_PATTERN) then
                OnSoldMessage(msg) -- logs it even if no chat window shows system messages
            elseif msg:match(EXPIRED_PATTERN) then
                OnExpiredMessage(msg)
            end
        end
    elseif event == "CHAT_MSG_LOOT" then
        Acq.OnLoot((...))
    elseif event == "BAG_UPDATE_DELAYED" or event == "PLAYER_MONEY" then
        Acq.OnBagUpdate()
    elseif event == "MAIL_INBOX_UPDATE" then
        ScanInvoices()
    elseif event == "OWNED_AUCTIONS_UPDATED" then
        if SyncOwnedAuctions then SyncOwnedAuctions() end
        if Chart.MyAuctions then pcall(Chart.MyAuctions) end
        if UpdateSummaryPanel then C_Timer.After(0.2, UpdateSummaryPanel) end
    end
end

end

----------------------------------------------------------------------
-- Incoming mail window: money from sales on its way to the mailbox
local Clock
do
-- (compact bar list in the style of a DPS meter; movable, resizable, scrollable)
----------------------------------------------------------------------
local mailWin
local BAR_H, BAR_GAP, HEADER_H = 18, 1, 22

Clock = function(sec)
    sec = max(0, floor(sec))
    if sec >= 3600 then return format("%d:%02d:%02d", sec / 3600, (sec % 3600) / 60, sec % 60) end
    return format("%d:%02d", sec / 60, sec % 60)
end

local function IncomingList()
    return ledger and ledger.incoming or {}
end

local RefreshMailWindow -- defined below

AddIncoming = function(e)
    if not ledger then return end
    local now = time()
    local inc = {
        name = e.name, id = e.id, qty = e.qty, char = CharName(),
        soldAt = now, arriveAt = now + (DB.settings.mailDelay or 3600),
        amount = e.received, unit = e.unit, profit = e.profit, perItem = e.perItem, ah = e.ah,
    }
    table.insert(ledger.incoming, inc)
    if DB.settings.mailAutoShow then ShowMailWindow(true) end
    if RefreshMailWindow then RefreshMailWindow() end
    return inc
end

-- Best timer for a sale mail: same item (this character), same quantity if possible, earliest first.
local function MatchIncoming(name, qty, skip)
    local best, bestScore
    for i, inc in ipairs(IncomingList()) do
        if inc.name == name and inc.char == CharName() and not (skip and skip[inc]) then
            local score = (inc.qty == qty and 0 or (inc.qty == nil and 1 or 2)) * 1e10 + (inc.arriveAt or 0)
            if not bestScore or score < bestScore then best, bestScore = i, score end
        end
    end
    return best
end

-- Called with the sale mails in the mailbox. Their timers become "in mailbox"; timers that should have
-- arrived but have no mail any more were already collected, so they are removed.
ReconcileIncoming = function(mails, fullList)
    local now, used = time(), {}
    for _, m in ipairs(mails) do
        local i = MatchIncoming(m.name, m.qty, used)
        if i then
            local inc = ledger.incoming[i]
            used[inc] = true
            inc.inMailbox = true
            inc.qty = inc.qty or m.qty
            if (inc.arriveAt or now) > now then inc.arriveAt = now end
        end
    end
    if fullList then -- only when every mail is listed, otherwise a missing mail may just be off the list
        for i = #ledger.incoming, 1, -1 do
            local inc = ledger.incoming[i]
            local grace = inc.exact and 120 or 900 -- estimated timers get more slack
            if inc.char == CharName() and not used[inc] and (inc.inMailbox or (inc.arriveAt or now) + grace < now) then
                table.remove(ledger.incoming, i)
            end
        end
    end
    if RefreshMailWindow then RefreshMailWindow() end
end

-- Gold taken from a sale mail (clicking it, "Open All", or a mail addon): remove that sale's timer.
OnMailMoneyTaken = function(index)
    if not ledger or not GetInboxInvoiceInfo then return end
    ScanInvoices() -- make sure the sale is counted in the log/stats before the mail disappears
    local invoiceType, itemName, _, _, _, _, _, _, _, _, count = GetInboxInvoiceInfo(index)
    if invoiceType ~= "seller" or not itemName then return end
    local best, bestScore
    for i, inc in ipairs(IncomingList()) do
        if inc.name == itemName and inc.char == CharName() then
            local score = (inc.inMailbox and 0 or 1) * 1e11 + (inc.qty == (count or 1) and 0 or 1) * 1e10 + (inc.arriveAt or 0)
            if not bestScore or score < bestScore then best, bestScore = i, score end
        end
    end
    if best then table.remove(ledger.incoming, best) end
    if RefreshMailWindow then RefreshMailWindow() end
end

-- At the AH, the Auctions tab knows exactly when each sale's money is sent. Use it to correct timers,
-- and to add sales made while you were offline whose money hasn't arrived yet.
SyncOwnedAuctions = function()
    if not (C_AuctionHouse.GetNumOwnedAuctions and Enum and Enum.AuctionStatus) then return end
    local now = time()
    local addedNew = false
    for i = 1, C_AuctionHouse.GetNumOwnedAuctions() do
        local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
        if a and a.status == Enum.AuctionStatus.Sold and a.timeLeftSeconds and a.itemKey then
            local id = a.itemKey.itemID
            -- sold parts of one stack share the auction ID: tell them apart by quantity and amount
            local key = format("%d:%d:%d", a.auctionID or 0, a.quantity or 0, a.buyoutAmount or 0)
            local known
            for _, inc in ipairs(IncomingList()) do
                if inc.ownedKey == key then known = inc break end
            end
            if not known then -- timers from before this fix, or from the sold chat message
                for _, inc in ipairs(IncomingList()) do
                    if not inc.ownedKey and inc.id == id and inc.char == CharName()
                        and (inc.qty == nil or inc.qty == a.quantity) then known = inc break end
                end
            end
            if not known then
                local name = NameOf(id)
                local p = FindPost(name, nil, "cheapest")
                local qty = a.quantity or 1
                local unit = p and p.unit
                local cut = CUT[(p and p.ah) or currentAH] or 0.05
                known = {
                    name = name, id = id, qty = qty, char = CharName(), soldAt = now, ah = (p and p.ah) or currentAH,
                    unit = unit, amount = unit and floor(unit * qty * (1 - cut) + 0.5) or nil,
                }
                table.insert(ledger.incoming, known)
                addedNew = true
            end
            known.auctionID = a.auctionID
            known.ownedKey = key
            known.arriveAt = now + a.timeLeftSeconds
            known.exact = true
            if a.quantity then known.qty = a.quantity end
            if a.buyoutAmount and a.buyoutAmount > 0 then
                -- the game's "Incoming Amount" is the sale before the AH cut; the mail pays it minus the cut
                local cut = CUT[known.ah or currentAH] or 0.05
                known.gross = a.buyoutAmount
                known.amount = floor(a.buyoutAmount * (1 - cut) + 0.5)
                known.unit = a.buyoutAmount / max(a.quantity or 1, 1)
                known.perItem = nil
            end
            if not known.qty and a.quantity then
                known.qty = a.quantity
                if known.unit then
                    local cut = CUT[known.ah or currentAH] or 0.05
                    known.amount = floor(known.unit * a.quantity * (1 - cut) + 0.5)
                end
                known.perItem = nil
            end
        end
    end
    if addedNew and DB.settings.mailAutoShow then ShowMailWindow(true) end
    if RefreshMailWindow then RefreshMailWindow() end
end

local function SaveMailWindow()
    local point, _, rel, x, y = mailWin:GetPoint(1)
    DB.settings.mailPos = { point, rel, x, y }
    DB.settings.mailW, DB.settings.mailH = mailWin:GetWidth(), mailWin:GetHeight()
end

local function MailBar(i)
    local b = mailWin.bars[i]
    if b then return b end
    b = CreateFrame("StatusBar", nil, mailWin.body)
    b:SetHeight(BAR_H)
    b:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    b:SetMinMaxValues(0, 1)
    local bg = b:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.15, 0.15, 0.15, 0.8)
    b.left = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    b.left:SetPoint("LEFT", 4, 0)
    b.left:SetJustifyH("LEFT")
    b.left:SetWordWrap(false)
    b.right = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    b.right:SetPoint("RIGHT", -4, 0)
    b.right:SetJustifyH("RIGHT")
    b.left:SetPoint("RIGHT", b.right, "LEFT", -6, 0)
    b:EnableMouse(true)
    b:SetScript("OnEnter", function(self)
        local inc = self.inc
        if not inc then return end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine((inc.name or "?") .. (inc.qty and (" x" .. inc.qty) or ""))
        GameTooltip:AddDoubleLine("Sold", date("%H:%M", inc.soldAt), 0.8, 0.8, 0.8, 1, 1, 1)
        GameTooltip:AddDoubleLine("Arrives", date("%H:%M", inc.arriveAt) .. (inc.exact and "" or " (about)"), 0.8, 0.8, 0.8, 1, 1, 1)
        if inc.amount then GameTooltip:AddDoubleLine("You receive", Coins(inc.amount), 0.8, 0.8, 0.8, 1, 1, 1)
        else GameTooltip:AddLine("Part of a stack sold - the sale message doesn't say how many. The exact amount fills in at the AH.", 0.7, 0.7, 0.7, true) end
        if inc.shownProfit then
            GameTooltip:AddDoubleLine("Profit", SignedCoins(floor(inc.shownProfit + 0.5)) .. (inc.profitPartial and " (part of the cost unknown)" or ""), 0.8, 0.8, 0.8, 1, 1, 1)
        elseif inc.profit then
            GameTooltip:AddDoubleLine("Profit", SignedCoins(inc.profit) .. (inc.perItem and " each" or ""), 0.8, 0.8, 0.8, 1, 1, 1)
        end
        if inc.char ~= CharName() then GameTooltip:AddDoubleLine("Mailbox of", inc.char, 0.8, 0.8, 0.8, 1, 1, 1) end
        GameTooltip:AddLine("Right-click to remove", 0.5, 0.5, 0.5)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", GameTooltip_Hide)
    b:SetScript("OnMouseUp", function(self, button)
        if button == "RightButton" and self.inc then
            for k, inc in ipairs(ledger.incoming) do
                if inc == self.inc then table.remove(ledger.incoming, k) break end
            end
            GameTooltip:Hide()
            RefreshMailWindow()
        end
    end)
    mailWin.bars[i] = b
    return b
end

RefreshMailWindow = function()
    local f = mailWin
    if not f or not f:IsShown() then return end
    local list = IncomingList()
    -- a steady order: by the minute it arrives, then when it sold, then the item and amount - mails
    -- arriving together swapped places every redraw (the sort isn't stable, and their times wobble by
    -- a second or two as the AH reports them)
    table.sort(list, function(a, b)
        local ma, mb = floor((a.arriveAt or 0) / 60), floor((b.arriveAt or 0) / 60)
        if ma ~= mb then return ma < mb end
        if (a.soldAt or 0) ~= (b.soldAt or 0) then return (a.soldAt or 0) < (b.soldAt or 0) end
        if (a.name or "") ~= (b.name or "") then return (a.name or "") < (b.name or "") end
        if (a.qty or 0) ~= (b.qty or 0) then return (a.qty or 0) < (b.qty or 0) end
        return (a.amount or 0) < (b.amount or 0)
    end)
    local now = time()

    -- profit per sale: what the mail pays minus what those items cost you. Cost records are used
    -- oldest first, in the order the mails arrive (that's the order they're used up when collected).
    local skip, totalProfit, profitKnown = {}, 0, false
    for _, inc in ipairs(list) do
        inc.shownProfit = nil
        if inc.amount and inc.id and inc.qty and inc.char == CharName() then
            local s = skip[inc.id] or 0
            local need, left, cost, covered = inc.qty, s, 0, 0
            for _, lot in ipairs(MyLots(inc.id)) do
                local avail = lot.q
                local k = min(left, avail); left = left - k; avail = avail - k
                if avail > 0 and need > 0 then
                    local take = min(need, avail)
                    cost, covered, need = cost + take * lot.u, covered + take, need - take
                end
            end
            skip[inc.id] = s + inc.qty
            if covered > 0 then
                inc.shownProfit = inc.amount - cost
                inc.profitPartial = covered < inc.qty
            end
        end
        if not inc.shownProfit and inc.profit and not inc.perItem then inc.shownProfit = inc.profit end
        if inc.shownProfit then totalProfit, profitKnown = totalProfit + inc.shownProfit, true end
    end

    local total, unknown = 0, 0
    for _, inc in ipairs(list) do
        if inc.amount then total = total + inc.amount else unknown = unknown + 1 end
    end
    f.total:SetText(#list > 0 and (Coins(total) .. (unknown > 0 and format(" |cff888888+%d ?|r", unknown) or "")
        .. (profitKnown and ("  " .. SignedCoins(totalProfit)) or "")) or "")

    local visible = max(1, floor((f.body:GetHeight() + BAR_GAP) / (BAR_H + BAR_GAP)))
    f.offset = max(0, min(f.offset or 0, #list - visible))
    for i = 1, visible do
        local inc = list[i + f.offset]
        local b = MailBar(i)
        if inc then
            b.inc = inc
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", 0, -(i - 1) * (BAR_H + BAR_GAP))
            b:SetPoint("TOPRIGHT", 0, -(i - 1) * (BAR_H + BAR_GAP))
            local span = max((inc.arriveAt or now) - (inc.soldAt or now), 1)
            local left = (inc.arriveAt or now) - now
            b:SetValue(min(1, max(0, 1 - left / span)))
            local who = (inc.char ~= CharName()) and (" |cff888888[" .. inc.char .. "]|r") or ""
            b.left:SetText(format("%s%s%s", inc.name or "?", inc.qty and (" x" .. inc.qty) or "", who))
            local money = inc.amount and Coins(inc.amount)
                or ((inc.unit and (Coins(inc.unit) .. " ea ") or "") .. "|cff888888amount at the AH|r")
            if inc.shownProfit then
                money = money .. " " .. SignedCoins(floor(inc.shownProfit + 0.5)) .. (inc.profitPartial and "?" or "")
            end
            if inc.inMailbox or left <= 0 then
                b:SetValue(1)
                b:SetStatusBarColor(0.15, 0.6, 0.15)
                b.right:SetText(money .. "  |cff40ff40in mailbox|r")
            else
                b:SetStatusBarColor(0.2, 0.45, 0.8)
                b.right:SetText(money .. "  " .. (inc.exact and "" or "~") .. Clock(left))
            end
            b:Show()
        else
            b:Hide()
        end
    end
    for i = visible + 1, #f.bars do f.bars[i]:Hide() end
    f.empty:SetShown(#list == 0)
    f.scrollHint:SetShown(#list > visible)
    f.scrollHint:SetText(format("%d-%d of %d", f.offset + 1, min(#list, f.offset + visible), #list))
end

local function CreateMailWindow()
    local f = CreateFrame("Frame", "ForeverPricesMail", UIParent, "BackdropTemplate")
    f:SetSize(DB.settings.mailW or 280, DB.settings.mailH or 170)
    local pos = DB.settings.mailPos
    if pos then f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) else f:SetPoint("RIGHT", UIParent, "RIGHT", -250, 0) end
    f:SetMovable(true)
    f:SetResizable(true)
    f:SetClampedToScreen(true)
    if f.SetResizeBounds then f:SetResizeBounds(180, 70, 700, 700) end
    f:SetFrameStrata("MEDIUM")
    if f.SetBackdrop then
        f:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
        f:SetBackdropColor(0.05, 0.05, 0.05, 0.75)
        f:SetBackdropBorderColor(0, 0, 0, 1)
    end

    local header = CreateFrame("Frame", nil, f)
    header:SetPoint("TOPLEFT", 1, -1)
    header:SetPoint("TOPRIGHT", -1, -1)
    header:SetHeight(HEADER_H)
    local hbg = header:CreateTexture(nil, "BACKGROUND")
    hbg:SetAllPoints()
    hbg:SetColorTexture(0.12, 0.12, 0.12, 0.95)
    header:EnableMouse(true)
    header:RegisterForDrag("LeftButton")
    header:SetScript("OnDragStart", function() f:StartMoving() end)
    header:SetScript("OnDragStop", function() f:StopMovingOrSizing() SaveMailWindow() end)

    local title = header:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    title:SetPoint("LEFT", 6, 0)
    title:SetText("Incoming mail")
    local close = CreateFrame("Button", nil, header, "UIPanelCloseButton")
    close:SetSize(20, 20)
    close:SetPoint("RIGHT", 1, 0)
    close:SetScript("OnClick", function() f:Hide() end)
    local clear = CreateFrame("Button", nil, header)
    clear:SetSize(34, 16)
    clear:SetPoint("RIGHT", close, "LEFT", -2, 0)
    clear.text = clear:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    clear.text:SetPoint("CENTER")
    clear.text:SetText("Clear")
    clear:SetScript("OnEnter", function(self)
        self.text:SetTextColor(1, 1, 1)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Clear arrived")
        GameTooltip:AddLine("Removes every sale marked \"in mailbox\" or past its time. Sales still on the way stay.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    clear:SetScript("OnLeave", function(self) self.text:SetTextColor(1, 0.82, 0) GameTooltip:Hide() end)
    clear:SetScript("OnClick", function()
        local now, removed = time(), 0
        for i = #ledger.incoming, 1, -1 do
            local inc = ledger.incoming[i]
            if inc.inMailbox or (inc.arriveAt or 0) <= now then
                table.remove(ledger.incoming, i)
                removed = removed + 1
            end
        end
        Print(format("Cleared %d arrived sale%s from the incoming list.", removed, removed == 1 and "" or "s"))
        RefreshMailWindow()
    end)
    f.total = header:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.total:SetPoint("RIGHT", clear, "LEFT", -4, 0)

    f.body = CreateFrame("Frame", nil, f)
    f.body:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 1, -2)
    f.body:SetPoint("BOTTOMRIGHT", -2, 12)
    f.body:SetClipsChildren(true)
    f.bars = {}

    f.empty = f.body:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.empty:SetPoint("CENTER")
    f.empty:SetText("No sale money on the way.")
    f.scrollHint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.scrollHint:SetPoint("BOTTOMLEFT", 4, 1)

    f:EnableMouseWheel(true)
    f:SetScript("OnMouseWheel", function(_, delta)
        f.offset = (f.offset or 0) - delta
        RefreshMailWindow()
    end)

    local grip = CreateFrame("Button", nil, f)
    grip:SetSize(14, 14)
    grip:SetPoint("BOTTOMRIGHT", -1, 1)
    grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
    grip:SetScript("OnMouseUp", function() f:StopMovingOrSizing() SaveMailWindow() RefreshMailWindow() end)
    f:SetScript("OnSizeChanged", function() RefreshMailWindow() end)

    local elapsed = 0
    f:SetScript("OnUpdate", function(_, dt)
        elapsed = elapsed + dt
        if elapsed >= 0.5 then elapsed = 0 RefreshMailWindow() end
    end)
    f:SetScript("OnShow", function() DB.settings.mailShown = true RefreshMailWindow() end)
    f:SetScript("OnHide", function() DB.settings.mailShown = false end)
    mailWin = f
    return f
end

ShowMailWindow = function(show)
    if not mailWin then CreateMailWindow() end
    if show == nil then show = not mailWin:IsShown() end
    mailWin:SetShown(show)
    if show then RefreshMailWindow() end
end

end

----------------------------------------------------------------------
-- "What do I lose if I cancel this auction?" (Auctions tab) + cancel logging
local CancelLoss, cancelPanel, CreateSummaryPanel, CreateCancelPanel
do
----------------------------------------------------------------------
local pendingCancels = {}

-- A partly sold stack shows as an active row plus "Sold:" rows that share its auction ID.
-- Returns the active row (if any) and the sold rows.
local function OwnedAuction(auctionID)
    if not C_AuctionHouse.GetNumOwnedAuctions then return end
    local active, sold = nil, {}
    local soldStatus = Enum.AuctionStatus and Enum.AuctionStatus.Sold
    for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
        local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
        if a and a.auctionID == auctionID then
            if a.status == soldStatus then table.insert(sold, a) elseif not active then active = a end
        end
    end
    return active, sold
end

local function PostForAuction(auctionID, itemID, qty)
    for _, p in ipairs(ledger.posts) do
        if p.auctionID == auctionID then return p end
    end
    for _, p in ipairs(ledger.posts) do
        if p.id == itemID and p.char == CharName() and p.qty == qty then return p end
    end
    for _, p in ipairs(ledger.posts) do
        if p.id == itemID and p.char == CharName() then return p end
    end
end

-- Deposit (not refunded on cancel) + the game's cancel fee for one of your auctions.
CancelLoss = function(auctionID)
    local a, soldRows = OwnedAuction(auctionID)
    soldRows = soldRows or {}
    local soldQty, soldAmount, soldLeft = 0, 0, nil
    for _, s in ipairs(soldRows) do
        soldQty = soldQty + (s.quantity or 0)
        soldAmount = soldAmount + (s.buyoutAmount or 0)
        soldLeft = s.timeLeftSeconds and max(soldLeft or 0, s.timeLeftSeconds) or soldLeft
    end
    if not a then
        -- nothing left on sale under this ID: the whole thing has sold
        local s = soldRows[1]
        if not s then return end
        return { sold = true, id = s.itemKey and s.itemKey.itemID, qty = soldQty, amount = soldAmount, timeLeft = soldLeft }
    end
    local id = a.itemKey and a.itemKey.itemID
    if not id then return end
    local qty = a.quantity or 1
    local p = PostForAuction(auctionID, id, qty)
    local dep, est
    if p and p.deposit then
        -- only the unsold part's deposit is lost (sold parts already had theirs refunded)
        dep = (p.qty and p.qty > 0) and floor(p.deposit * min(qty, p.qty) / p.qty + 0.5) or p.deposit
    else
        est = true
        local ok, d = pcall(C_AuctionHouse.CalculateCommodityDeposit, id, DB.settings.duration, qty)
        if ok and type(d) == "number" and d > 0 then dep = d else dep = DepositForQty(currentAH or "Faction", id, qty) end
    end
    local fee = 0
    local ok, c = pcall(C_AuctionHouse.GetCancelCost, auctionID)
    if ok and type(c) == "number" then fee = c end
    return { id = id, qty = qty, dep = dep, est = est, fee = fee, total = (dep or 0) + fee,
             timeLeft = a.timeLeftSeconds, post = p, ah = (p and p.ah) or currentAH,
             soldQty = soldQty, soldAmount = soldAmount }
end

-- Hovering one of your posted auctions (Auctions tab): only what you paid and what you'll make.
do
    local function OwnedRow(tt)
        local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
        local list = af and af:IsShown() and af.AllAuctionsList
        if not list or not tt.GetOwner then return end
        local f = tt:GetOwner()
        for _ = 1, 10 do
            if not f then return end
            if f == list then return true end
            f = f.GetParent and f:GetParent()
        end
    end

    -- per-item price of a listing: the logged posting knows it; otherwise guess per item vs per stack
    local function UnitPrice(row, id, qty)
        local p = PostForAuction(row.auctionID, id, qty)
        if p and p.unit and (not p.qty or p.qty >= qty) then return p.unit end
        local b = row.buyoutAmount or row.bidAmount
        if not b or qty <= 1 then return b end
        local e = Entry(currentAH or "Faction", id)
        if e and e.p and math.abs(b / qty - e.p) < math.abs(b - e.p) then return b / qty end
        return b
    end

    local SRC = { ah = "AH", vendor = "vendor", loot = "looted" }
    local function BoughtText(id, skip, qty)
        -- lots are first in, first out: skip the units that belong to listings ahead of this one
        local out, need, skipLeft = {}, qty, skip
        for _, lot in ipairs(MyLots(id)) do
            local avail = lot.q
            local s = min(skipLeft, avail); skipLeft = skipLeft - s; avail = avail - s
            if avail > 0 and need > 0 then
                local take = min(need, avail)
                local src = lot.src or "ah"
                out[src] = out[src] or { q = 0, cost = 0 }
                out[src].q = out[src].q + take
                out[src].cost = out[src].cost + take * lot.u
                need = need - take
            end
        end
        local covered, cost, parts = 0, 0, {}
        for _, src in ipairs({ "ah", "vendor", "loot" }) do
            local o = out[src]
            if o then
                covered, cost = covered + o.q, cost + o.cost
                parts[#parts + 1] = (src == "loot") and format("%d looted", o.q)
                    or format("%d %s at %s", o.q, SRC[src], Coins(floor(o.cost / o.q + 0.5)))
            end
        end
        return covered, cost, parts
    end

    -- Totals over all your auctions on this AH. Cost records are matched oldest first per item:
    -- sold-but-uncollected items first (they still hold the oldest records), then active listings.
    OwnedSummary = function()
        if not ledger or not C_AuctionHouse.GetNumOwnedAuctions then return nil end
        local cut = CUT[currentAH or "Faction"] or 0.05
        local soldStatus = Enum.AuctionStatus and Enum.AuctionStatus.Sold
        local byItem = {}
        for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
            local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
            if a and a.itemKey and a.itemKey.itemID then
                local t = byItem[a.itemKey.itemID] or { sold = {}, active = {} }
                byItem[a.itemKey.itemID] = t
                local list = (a.status == soldStatus) and t.sold or t.active
                list[#list + 1] = a
            end
        end
        local S = { n = 0, items = 0, gross = 0, net = 0, cost = 0, costQty = 0, noPrice = 0,
                    soldN = 0, soldNet = 0, soldCost = 0, soldCostQty = 0, soldItems = 0 }
        local byID = function(x, y) return (x.auctionID or 0) < (y.auctionID or 0) end
        for id, t in pairs(byItem) do
            table.sort(t.sold, byID); table.sort(t.active, byID)
            local skip = 0
            for _, a in ipairs(t.sold) do
                local q = a.quantity or 1
                local gross = a.buyoutAmount or 0
                local covered, cost = BoughtText(id, skip, q)
                skip = skip + q
                S.soldN, S.soldItems = S.soldN + 1, S.soldItems + q
                S.soldNet = S.soldNet + gross * (1 - cut)
                S.soldCost, S.soldCostQty = S.soldCost + cost, S.soldCostQty + covered
            end
            for _, a in ipairs(t.active) do
                local q = a.quantity or 1
                local u = UnitPrice(a, id, q)
                local covered, cost = BoughtText(id, skip, q)
                skip = skip + q
                S.n, S.items = S.n + 1, S.items + q
                if u then
                    S.gross = S.gross + u * q
                    S.net = S.net + u * q * (1 - cut)
                else
                    S.noPrice = S.noPrice + 1
                end
                S.cost, S.costQty = S.cost + cost, S.costQty + covered
            end
        end
        S.cut = cut
        return S
    end

    OwnedTip = function(tt, id)
        if not ledger or not OwnedRow(tt) then return end
        local row = tt:GetOwner().rowData
        if type(row) ~= "table" or not row.itemKey or row.itemKey.itemID ~= id then return end
        local cut = CUT[currentAH or "Faction"] or 0.05
        local soldStatus = Enum.AuctionStatus and Enum.AuctionStatus.Sold
        local function isSold(a) return a.status == soldStatus end
        -- "Incoming Amount" on sold rows is the whole sale before the cut
        local function Unit(a, q) if isSold(a) then return a.buyoutAmount and a.buyoutAmount / max(q, 1) end return UnitPrice(a, id, q) end

        -- your rows for this item, oldest purchases first: sold-but-not-collected items still hold
        -- the oldest cost records (they're used up when the mail is collected), then active listings
        local sold, active = {}, {}
        for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
            local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
            if a and a.itemKey and a.itemKey.itemID == id then
                if isSold(a) then sold[#sold + 1] = a else active[#active + 1] = a end
            end
        end
        local byID = function(x, y) return (x.auctionID or 0) < (y.auctionID or 0) end
        table.sort(sold, byID); table.sort(active, byID)
        local all = {}
        for _, a in ipairs(sold) do all[#all + 1] = a end
        for _, a in ipairs(active) do all[#all + 1] = a end

        local qty = row.quantity or 1
        local skip = 0
        for _, a in ipairs(all) do
            if a.auctionID == row.auctionID and a.status == row.status and a.quantity == row.quantity
                and a.buyoutAmount == row.buyoutAmount then break end
            skip = skip + (a.quantity or 1)
        end
        local unit = Unit(row, qty)
        local rowSold = isSold(row)

        tt:AddLine(" ")
        if rowSold then tt:AddLine("|cff40ff40Sold|r - the money is on its way to your mailbox.") end
        local covered, cost, parts = BoughtText(id, skip, qty)
        if covered == 0 then
            tt:AddDoubleLine("Bought for:", "|cff888888not recorded|r", 1, 0.82, 0, 1, 1, 1)
        else
            tt:AddDoubleLine("Bought for:", table.concat(parts, ", "), 1, 0.82, 0, 1, 1, 1)
            if covered < qty then
                tt:AddLine(format("|cff888888(cost known for %d of %d)|r", covered, qty))
            end
        end

        -- deposits these units lost when they expired or were cancelled before
        local carried, carryRp = 0, 0
        local post = PostForAuction(row.auctionID, id, qty)
        if post and post.carry and post.carry > 0 and post.qty and post.qty > 0 then
            carried, carryRp = post.carry * min(qty, post.qty) / post.qty, post.rp or 1
        end
        if unit then
            local profit = unit * qty * (1 - cut) - cost - carried
            local label = rowSold and "Profit:" or "Profit if it sells:"
            if covered == 0 then label = rowSold and "You get:" or "You get if it sells:"
            elseif covered < qty then label = rowSold and "Profit (at most):" or "Profit if it sells (at most):" end
            tt:AddDoubleLine(label, format("%s  |cff888888(%s each)|r", Signed(profit), Signed(profit / qty)),
                1, 0.82, 0, 1, 1, 1)
            if carried > 0 then
                tt:AddLine(format("|cff888888  incl. %s deposits lost on these before (reposted %dx)|r", Money(floor(carried + 0.5)), carryRp))
            end
        end

        -- the market's pace: chance this listing sells before it runs out
        if not rowSold and unit then
            local hours = (row.timeLeftSeconds and row.timeLeftSeconds > 0) and (row.timeLeftSeconds / 3600) or 24
            local all, one = Flow.Chance(currentAH or "Faction", id, qty, unit, hours)
            local flow = Flow.Text(currentAH or "Faction", id)
            if all then
                tt:AddDoubleLine(format("Sell chance (%s left):", Duration(floor(hours * 3600))),
                    format("~%d%%%s", floor(all * 100 + 0.5), qty > 1 and format(" all, ~%d%% at least one", floor(one * 100 + 0.5)) or ""),
                    1, 0.82, 0, 1, 1, 1)
            elseif flow then
                tt:AddDoubleLine("Market here:", "sells " .. flow, 1, 0.82, 0, 1, 1, 1)
            end
            local since, gap = Series.SinceText(currentAH or "Faction", id)
            if since then tt:AddDoubleLine(format("Last scan (vs %s before):", gap), since, 1, 0.82, 0, 1, 1, 1) end
        end

        -- totals over the group this row belongs to, when it has more than one row
        local group = rowSold and sold or active
        if #group > 1 then
            local tq, tsale, start = 0, 0, rowSold and 0 or nil
            if not rowSold then start = 0 for _, a in ipairs(sold) do start = start + (a.quantity or 1) end end
            for _, a in ipairs(group) do
                local q = a.quantity or 1
                local u = Unit(a, q)
                if u then tq, tsale = tq + q, tsale + u * q * (1 - cut) end
            end
            local cq, c = BoughtText(id, start, tq)
            tt:AddDoubleLine(format(rowSold and "Total profit, all sold (%d rows, %d items):" or "Total profit (%d listings, %d items):", #group, tq),
                Signed(tsale - c) .. (cq < tq and " |cff888888(some cost unknown)|r" or ""), 1, 0.82, 0, 1, 1, 1)
        end
        tt:AddLine(format("|cff888888After the %d%% AH cut.%s|r", floor(cut * 100 + 0.5),
            rowSold and " Your deposit comes back with the gold." or " Deposit is refunded on sale."))
        return true
    end
end

-- (cancelPanel declared above)
local function UpdateCancelPanel(info)
    local L = {}
    L[#L + 1] = ColorName(info.id) .. format(" x%d", info.qty)
    L[#L + 1] = " "
    if info.sold then
        L[#L + 1] = "|cff40ff40All sold|r - nothing left to cancel."
        if info.amount then L[#L + 1] = "Incoming: " .. Coins(info.amount) end
        if info.timeLeft then L[#L + 1] = format("Arrives in your mailbox in %s.", Clock(info.timeLeft)) end
        cancelPanel.body:SetText(table.concat(L, "\n"))
        return
    end
    L[#L + 1] = format("Deposit lost: %s%s", info.dep and Coins(info.dep) or "?",
        info.est and " |cff888888(estimate - posted before the addon logged it)|r" or " |cff888888(not refunded)|r")
    L[#L + 1] = format("Cancel fee: %s", info.fee > 0 and Coins(info.fee) or "none")
    L[#L + 1] = format("|cffffd100You lose:|r |cffff6060%s|r", Coins(info.total))
    L[#L + 1] = " "
    L[#L + 1] = format("|cff888888The %d unsold come back to your mailbox.|r", info.qty)
    if info.soldQty and info.soldQty > 0 then
        L[#L + 1] = format("|cff888888%d from this listing already sold (incoming %s) - cancelling doesn't affect that.|r",
            info.soldQty, Coins(info.soldAmount))
    end
    if info.timeLeft and info.timeLeft > 0 then
        L[#L + 1] = format("|cff888888Expires in %s. If it expires unsold you lose the same deposit%s - but until then it can still sell and refund it.|r",
            Clock(info.timeLeft), info.fee > 0 and " (no fee)" or "")
    end
    cancelPanel.body:SetText(table.concat(L, "\n"))
end

-- "Your auctions" box on the Auctions tab: what everything you've listed is worth, and what's on its way.
local summaryPanel
UpdateSummaryPanel = function()
    local p = summaryPanel
    if not p then return end
    local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
    if not (af and af:IsShown()) then p:Hide() return end
    local ok, S = pcall(OwnedSummary)
    if not ok or not S then p:Hide() return end
    local L = {}
    local function row(a, b) L[#L + 1] = format("%s|r  %s", a, b) end
    if S.n == 0 and S.soldN == 0 then
        L[#L + 1] = "|cff888888No auctions on this AH.|r"
    end
    if S.n > 0 then
        L[#L + 1] = format("|cffffd100Up for sale:|r %d auction%s, %s items", S.n, S.n == 1 and "" or "s", Num(S.items))
        L[#L + 1] = format("|cffffd100If all sell at your prices:|r %s", Money(floor(S.gross + 0.5)))
        L[#L + 1] = format("|cffffd100You'd get (the AH keeps %d%%):|r %s", floor(S.cut * 100 + 0.5), Money(floor(S.net + 0.5)))
        L[#L + 1] = format("|cffffd100You paid:|r %s%s", Money(floor(S.cost + 0.5)),
            S.costQty < S.items and format(" |cff888888(known for %s of %s)|r", Num(S.costQty), Num(S.items)) or "")
        L[#L + 1] = format("|cffffd100Profit if all sell:|r %s%s", Signed(S.net - S.cost),
            S.costQty < S.items and " |cff888888(at best)|r" or "")
        if S.noPrice > 0 then L[#L + 1] = format("|cff888888%d listing(s) without a known price left out.|r", S.noPrice) end
    end
    if S.soldN > 0 then
        L[#L + 1] = " "
        L[#L + 1] = format("|cff40ff40Sold, money on the way:|r %d (%s items)", S.soldN, Num(S.soldItems))
        L[#L + 1] = format("|cffffd100You get:|r %s  |cff888888+ what you paid to post them|r", Money(floor(S.soldNet + 0.5)))
        L[#L + 1] = format("|cffffd100Profit on those:|r %s%s", Signed(S.soldNet - S.soldCost),
            S.soldCostQty < S.soldItems and " |cff888888(at most)|r" or "")
    end
    p.body:SetText(table.concat(L, "\n"))
    p:SetHeight(34 + (p.body:GetStringHeight() or (#L * 14)) + 4 * 24 + 6)
    p:Show()
end

-- Cancel buttons. The game allows cancelling only as the direct result of a click, one auction per
-- click (the same for every addon), so each click cancels the next auction in the group.
local CancelUI = {}
do
local cancelGone = {} -- auctionID -> time we asked to cancel it (skip it until the list updates)
-- The item and price of the selected auction. Remembered, because cancelling the selected auction
-- clears the selection - the next click must still know which group it's working through.
local group = {}
local function CurrentGroup()
    local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
    local sel = af and af.selectedAuctionID
    local row = sel and sel > 0 and OwnedAuction(sel)
    if row and row.itemKey then
        group.sel, group.itemID, group.price = sel, row.itemKey.itemID, row.buyoutAmount
    end
    return group.itemID and group or nil
end
-- Undercut: someone else's listing of it is cheaper than this auction of yours. From the item's
-- listings if they're loaded (exact - your own are told apart), else from the lowest price seen,
-- but only if that was seen after your newest posting of it and isn't one of your own prices.
-- Returns the lowest other price and yours (each), or nil.
local function UndercutBy(a, myPrices)
    local id = a.itemKey and a.itemKey.itemID
    local b = a.buyoutAmount
    if not id or not b or b <= 0 then return nil end
    local kind = currentAH or "Faction"
    local e = Entry(kind, id)
    local q = max(1, a.quantity or 1)
    -- your price each. The game's "is it a commodity" can't be trusted here (your Dragonbreath Chili
    -- x17 at 40s 14c was read as 2s 36c each): use the price you posted at, else whichever reading -
    -- the whole buyout or split over the stack - is closer to the market (as Your auctions does)
    local mine = b
    if q > 1 then
        local me = CharName()
        local posted
        for _, p in ipairs(ledger.posts) do
            if p.id == id and p.char == me and p.ah == kind and p.unit
                and (math.abs(p.unit - b) < 1 or math.abs(p.unit - b / q) < 1) then posted = p.unit break end
        end
        if posted then mine = posted
        elseif e and e.p and math.abs(b / q - e.p) < math.abs(b - e.p) then mine = b / q end
    end
    -- the lowest someone else asks: from the item's listings if loaded (either kind), else the scan
    local other
    for i = 1, (C_AuctionHouse.GetNumCommoditySearchResults and C_AuctionHouse.GetNumCommoditySearchResults(id)) or 0 do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
        if r and r.unitPrice and (r.numOwnerItems or 0) < (r.quantity or 0) then
            other = other and min(other, r.unitPrice) or r.unitPrice
        end
    end
    if not other and C_AuctionHouse.GetNumItemSearchResults then
        for i = 1, C_AuctionHouse.GetNumItemSearchResults(a.itemKey) or 0 do
            local r = C_AuctionHouse.GetItemSearchResultInfo(a.itemKey, i)
            if r and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem then
                local maxStack = select(8, GetItemInfo(id))
                local each = (maxStack and maxStack > 1) and r.buyoutAmount / max(1, r.quantity or 1) or r.buyoutAmount
                other = other and min(other, each) or each
            end
        end
    end
    if not other then
        local newest, me = 0, CharName()
        for _, p in ipairs(ledger.posts) do
            if p.id == id and p.char == me and p.ah == kind then newest = max(newest, p.t or 0) end
        end
        if e and e.p and e.t and e.t >= newest then
            local own = false
            for _, mp in ipairs(myPrices and myPrices[id] or {}) do if math.abs(mp - e.p) < 1 then own = true end end
            if not own then other = e.p end
        end
    end
    if other and other < mine - 0.5 then return other, mine end
end
CancelUI.UndercutBy = UndercutBy

local function CancelCandidates(mode)
    local soldStatus = Enum.AuctionStatus and Enum.AuctionStatus.Sold
    local selRow
    local myPrices
    if mode == "undercut" then -- your own prices per item, so your cheapest isn't taken for someone else's
        myPrices = {}
        for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
            local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
            local id = a and a.itemKey and a.itemKey.itemID
            if id and a.buyoutAmount and a.status ~= soldStatus then
                myPrices[id] = myPrices[id] or {}
                table.insert(myPrices[id], a.buyoutAmount)
                table.insert(myPrices[id], a.buyoutAmount / max(1, a.quantity or 1))
            end
        end
    elseif mode ~= "all" then
        local g = CurrentGroup()
        if not g then return {} end
        selRow = { itemKey = { itemID = g.itemID }, buyoutAmount = g.price }
    end
    local list, seen, now = {}, {}, GetTime()
    for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
        local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
        if a and a.auctionID and a.status ~= soldStatus and not seen[a.auctionID]
            and not (cancelGone[a.auctionID] and now - cancelGone[a.auctionID] < 6) then
            local ok = true
            if mode == "undercut" then
                local other, mine = UndercutBy(a, myPrices)
                ok = other ~= nil
                if ok then a = setmetatable({ fpLowest = other, fpMine = mine }, { __index = a }) end
            elseif mode ~= "all" then
                ok = a.itemKey and selRow.itemKey and a.itemKey.itemID == selRow.itemKey.itemID
                if ok and mode == "price" then ok = a.buyoutAmount == selRow.buyoutAmount end
            end
            if ok and C_AuctionHouse.CanCancelAuction then ok = C_AuctionHouse.CanCancelAuction(a.auctionID) end
            if ok then
                seen[a.auctionID] = true
                list[#list + 1] = a
            end
        end
    end
    table.sort(list, function(x, y) return (x.auctionID or 0) < (y.auctionID or 0) end)
    return list
end

local function CancelGroupCost(list)
    local total, unknown = 0, false
    for _, a in ipairs(list) do
        local ok, info = pcall(CancelLoss, a.auctionID)
        if ok and info and info.total then total = total + info.total else unknown = true end
    end
    return total, unknown
end

local cancelButtons = {}
local function UpdateCancelButtons()
    for _, b in ipairs(cancelButtons) do
        local list = CancelCandidates(b.mode)
        local n = #list
        if n == 0 and b.mode == "item" and group.itemID then
            -- that group is done: forget it so the buttons follow your next selection
            local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
            if not (af and af.selectedAuctionID and OwnedAuction(af.selectedAuctionID)) then wipe(group) end
        end
        local label = b.label
        if b.mode ~= "all" and b.mode ~= "undercut" and group.itemID and n > 0 then
            label = (b.mode == "item") and ("Cancel all " .. (NameOf(group.itemID) or "of this item"))
                or ("Cancel " .. (NameOf(group.itemID) or "item") .. " at " .. Money(group.price or 0))
        end
        -- what cancelling them costs you, right on the button (the same as its tooltip; worked out at
        -- most every 2 seconds for the same auctions)
        local lose = ""
        if n > 0 then
            local ids = {}
            for _, a in ipairs(list) do ids[#ids + 1] = a.auctionID or 0 end
            local key = table.concat(ids, ",")
            if b.costKey ~= key or time() - (b.costAt or 0) >= 2 then
                b.costKey, b.costAt = key, time()
                b.cost, b.costUnknown = CancelGroupCost(list)
            end
            lose = (b.cost or 0) > 0 and format(": lose %s%s", Money(floor(b.cost + 0.5)), b.costUnknown and "+" or "")
                or (b.costUnknown and "" or ": free")
        end
        b:SetText(n > 0 and format("%s (%d)%s", label, n, lose) or b.label)
        b:SetEnabled(n > 0)
    end
end

local function MakeCancelButton(parent, mode, label, tip)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(240, 22)
    b.mode, b.label = mode, label
    b:SetScript("OnClick", function(self)
        local list = CancelCandidates(self.mode)
        if not list[1] then
            if self.mode == "item" or self.mode == "price" then wipe(group) end
            return
        end
        -- all of them into the queue; this click cancels the first, the rest go one per wheel tick/key/click
        local ids = {}
        for _, a in ipairs(list) do ids[#ids + 1] = a.auctionID end
        local label = (self.mode == "all") and "Cancel all" or (self.mode == "undercut") and "Cancel undercut" or (self.mode == "item" and ("Cancel " .. (NameOf(group.itemID) or "item"))
            or ("Cancel " .. (NameOf(group.itemID) or "item") .. " at " .. Money(group.price or 0)))
        local j = Queue.AddCancel(label, ids)
        Queue.Step()
        UpdateCancelButtons()
        if j and #j.ids > 1 then
            Print(format("%d to cancel. The game allows one per click: scroll your mouse wheel (or click Next step) for each of the rest.", #j.ids))
        end
    end)
    b:SetScript("OnEnter", function(self)
        local list = CancelCandidates(self.mode)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(self.label)
        GameTooltip:AddLine(tip, 1, 1, 1, true)
        if #list > 0 then
            local cost, unknown = CancelGroupCost(list)
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine(format("%d auction%s", #list, #list == 1 and "" or "s"), "", 1, 0.82, 0)
            GameTooltip:AddDoubleLine("You lose (what you paid to post them)", Coins(cost) .. (unknown and " +?" or ""), 0.8, 0.8, 0.8, 1, 0.4, 0.4)
            if self.mode == "undercut" then
                GameTooltip:AddLine(" ")
                for k = 1, min(#list, 10) do
                    local a = list[k]
                    GameTooltip:AddDoubleLine(ColorName(a.itemKey.itemID) .. ((a.quantity or 1) > 1 and (" x" .. a.quantity) or ""),
                        format("yours %s, lowest %s", Money(floor(a.fpMine + 0.5)), Money(floor(a.fpLowest + 0.5))), 1, 1, 1, 1, 0.5, 0.5)
                end
                if #list > 10 then GameTooltip:AddLine(format("... and %d more", #list - 10), 0.6, 0.6, 0.6) end
            end
        end
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("The game allows one cancel per click. Your click cancels the first; then scroll the mouse wheel once for each of the rest.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", GameTooltip_Hide)
    cancelButtons[#cancelButtons + 1] = b
    return b
end
CancelUI.Make, CancelUI.Update = MakeCancelButton, UpdateCancelButtons
CancelUI.Candidates = CancelCandidates
if ForeverPricesDebug then ForeverPricesDebug.CancelUI = CancelUI end
end

CreateSummaryPanel = function()
    local p = CreateFrame("Frame", "ForeverPricesSummary", AuctionHouseFrame, "BackdropTemplate")
    p:SetSize(260, 120)
    p:SetPoint("TOPLEFT", ahUI.label, "BOTTOMLEFT", -4, -195)
    if p.SetBackdrop then
        p:SetBackdrop({
            bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        p:SetBackdropColor(0, 0, 0, 0.85)
    end
    local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -8)
    title:SetText("Your auctions")
    p.body = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    p.body:SetPoint("TOPLEFT", 10, -26)
    p.body:SetWidth(240)
    p.body:SetJustifyH("LEFT")
    p.body:SetSpacing(2)
    local c0 = CancelUI.Make(p, "undercut", "Cancel undercut", "Cancels only your auctions that someone else sells cheaper right now. Do a Quick Scan first, so the prices are fresh.")
    local c1 = CancelUI.Make(p, "all", "Cancel all", "Cancels all your auctions on this AH. Sold ones are not touched.")
    local c2 = CancelUI.Make(p, "item", "Cancel this item", "Cancels all your auctions of the item you clicked in the list.")
    local c3 = CancelUI.Make(p, "price", "Cancel at this price", "Cancels your auctions of the item you clicked that have the same price.")
    c3:SetPoint("BOTTOMLEFT", 10, 8)
    c2:SetPoint("BOTTOMLEFT", c3, "TOPLEFT", 0, 2)
    c1:SetPoint("BOTTOMLEFT", c2, "TOPLEFT", 0, 2)
    c0:SetPoint("BOTTOMLEFT", c1, "TOPLEFT", 0, 2)
    p.btns = { c0, c1, c2, c3 } -- (the dock widens them)
    AHTicker(0.25, "Cancel buttons", function()
        if p:IsShown() then CancelUI.Update() end
    end)
    p:Hide()
    summaryPanel = p
    -- follow the Auctions tab
    local af = AuctionHouseFrame.AuctionsFrame
    if af then
        af:HookScript("OnShow", function() C_Timer.After(0.2, UpdateSummaryPanel) end)
        af:HookScript("OnHide", function() p:Hide() end)
    end
end

CreateCancelPanel = function()
    local p = CreateFrame("Frame", "ForeverPricesCancel", AuctionHouseFrame, "BackdropTemplate")
    p:SetSize(260, 175)
    p:SetPoint("TOPLEFT", ahUI.label, "BOTTOMLEFT", -4, -12)
    if p.SetBackdrop then
        p:SetBackdrop({
            bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        p:SetBackdropColor(0, 0, 0, 0.85)
    end
    local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -10)
    title:SetText("If you cancel this auction")
    local body = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    body:SetPoint("TOPLEFT", 10, -32)
    body:SetWidth(240)
    body:SetJustifyH("LEFT")
    body:SetJustifyV("TOP")
    body:SetSpacing(2)
    p.body = body
    p:Hide()
    cancelPanel = p

    AHTicker(0.25, "Cancel cost box", function()
        local af = AuctionHouseFrame.AuctionsFrame
        local id = af and af:IsShown() and af.selectedAuctionID
        local info = id and id > 0 and ledger and CancelLoss(id)
        if info then
            UpdateCancelPanel(info)
            p:Show()
        elseif p:IsShown() then
            p:Hide()
        end
    end)
end

HookCancels = function()
    hooksecurefunc(C_AuctionHouse, "CancelAuction", function(auctionID)
        local ok, info = pcall(CancelLoss, auctionID)
        if ok and info then pendingCancels[auctionID] = info end
    end)
end

OnAuctionCanceled = function(auctionID)
    local info = pendingCancels[auctionID]
    pendingCancels[auctionID] = nil
    if not info then return end
    local p = info.post
    local part = p and Acq.CarryPart(p, info.qty) or 0
    pcall(Acq.CarryReturn, info.id, info.qty, (info.dep or 0) + (info.fee or 0) + part, (p and p.rp or 0) + 1, p and p.char)
    if p then
        p.qty = (p.qty or 0) - info.qty
        if p.qty <= 0 then
            for i, x in ipairs(ledger.posts) do
                if x == p then table.remove(ledger.posts, i) break end
            end
        end
    end
    AddEntry({ kind = "cancel", id = info.id, name = NameOf(info.id), qty = info.qty, ah = info.ah,
               deposit = info.dep, fee = info.fee })
    StatLoss(NameOf(info.id), info.id, (info.dep or 0) + (info.fee or 0))
    StatOutcome(NameOf(info.id), info.id, "cancelled", info.qty, info.ah)
    Print(format("Cancelled %s x%d. You lost %s (the %s you paid to post it%s).", NameOf(info.id), info.qty, Coins(info.total),
        info.dep and Coins(info.dep) or "?", info.fee > 0 and (" and a " .. Coins(info.fee) .. " cancel fee") or ""))
end

end

ForeverPricesDebug.Acq = Acq
ForeverPricesDebug.ScanInfo = scanInfo
ForeverPricesDebug.CharName = CharName
ForeverPricesDebug.StatsAll = StatsAll
ForeverPricesDebug.SellRate = SellRate
ForeverPricesDebug.Sync = Sync
ForeverPricesDebug.Ledger = function() return ledger end

----------------------------------------------------------------------
-- /fp debug: what the addon can see (to diagnose features that don't show up)
----------------------------------------------------------------------
local function DebugReport()
    DB.debugLog = { time = date("%Y-%m-%d %H:%M:%S"), lines = {} }
    local function say(s)
        DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffFP debug|r " .. s)
        table.insert(DB.debugLog.lines, (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")))
    end
    local ah = AuctionHouseFrame
    say(format("AH window: %s, detected as: %s", ah and (ah:IsShown() and "open" or "closed") or "not loaded", tostring(currentAH)))
    local d = DB.lastAH
    if d then say(format("  by %s: auctioneer=%s (faction %s), zone=%s / %s, zone says neutral=%s", tostring(d.how),
        tostring(d.npc), tostring(d.npcFaction), tostring(d.zone), tostring(d.subzone), tostring(d.zoneNeutral))) end
    if not (ah and ah:IsShown()) then say("Open the auction house and run /fp debug again.") return end
    say(format("Panels: buttons=%s calc=%s cancel=%s", tostring(ahUI.scan ~= nil), tostring(calc.panel ~= nil), tostring(cancelPanel ~= nil)))
    local af = ah.AuctionsFrame
    say(format("Auctions tab: %s, selectedAuctionID=%s", af and (af:IsShown() and "shown" or "hidden") or "missing", tostring(af and af.selectedAuctionID)))
    local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions()
    say("Your auctions known to the game: " .. tostring(n))
    for i = 1, min(n or 0, 60) do
        local ok, a = pcall(C_AuctionHouse.GetOwnedAuctionInfo, i)
        if ok and a then
            say(format("  #%d id=%s item=%s status=%s qty=%s timeLeft=%s", i, tostring(a.auctionID),
                tostring(a.itemKey and a.itemKey.itemID), tostring(a.status), tostring(a.quantity), tostring(a.timeLeftSeconds)))
        else
            say(format("  #%d error: %s", i, tostring(a)))
        end
    end
    if af and af.selectedAuctionID then
        local ok, info = pcall(CancelLoss, af.selectedAuctionID)
        if not ok then say("Cancel calc error: " .. tostring(info))
        elseif not info then say("Cancel calc: selected auction not found among your auctions (or already sold)")
        else say(format("Cancel calc: deposit=%s est=%s fee=%s total=%s", tostring(info.dep), tostring(info.est), tostring(info.fee), tostring(info.total))) end
    end
    local list = ah.BrowseResultsFrame and ah.BrowseResultsFrame.ItemList
    local box = list and list.ScrollBox
    say(format("Browse list: %s, ScrollBox=%s, ForEachFrame=%s", list and (list:IsShown() and "shown" or "hidden") or "missing",
        tostring(box ~= nil), tostring(box and box.ForEachFrame ~= nil)))
    if box and box.ForEachFrame and list:IsShown() then
        local shown = 0
        box:ForEachFrame(function(row)
            shown = shown + 1
            if shown == 1 then
                local cell = PriceCell(row)
                say(format("  first row: rowData=%s cells=%s priceCell=%s MoneyDisplay=%s overlay=%s",
                    type(row.rowData), tostring(row.cells and #row.cells), tostring(cell ~= nil),
                    tostring(cell and cell.MoneyDisplay ~= nil), tostring(row.fpOther and row.fpOther:IsShown())))
            end
        end)
        say("  rows on screen: " .. shown)
    end
    say(format("Trade log: %d entries, %d open postings, %d incoming", #ledger.entries, #ledger.posts, #ledger.incoming))
    for label in pairs(reportedErrors) do say("Error reported earlier in: " .. label) end
    DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffFP debug|r Saved. Type /reload so the report is written to disk.")
end

local CreateSellPanel
do
----------------------------------------------------------------------
-- Sell calculator (AH "Sell" tab): profit if you post at the price you've typed,
-- based on what you paid for the items (trade log purchases, oldest first).
----------------------------------------------------------------------
local sellPanel

local function Call(obj, method)
    local fn = obj and obj[method]
    if not fn then return end
    local ok, v = pcall(fn, obj)
    if ok then return v end
end

-- What is being posted, read from Blizzard's own Sell tab (read only).
local function SellInfo()
    local ah = AuctionHouseFrame
    for _, sf in ipairs({ ah.CommoditiesSellFrame, ah.ItemSellFrame }) do
        if sf and sf:IsShown() then
            local item = Call(sf, "GetItem")
            if item and (not item.IsValid or item:IsValid()) then
                local ok, id = pcall(C_Item.GetItemID, item)
                if ok and id then
                    return {
                        id = id,
                        qty = Call(sf, "GetQuantity") or 0,
                        total = Call(sf, "GetTotalPrice") or 0,
                        deposit = Call(sf, "GetDepositAmount"),
                        dur = Call(sf, "GetDuration"),
                    }
                end
            end
        end
    end
end

-- Simple mode: the Sell calculator in a few plain lines (Shift: everything)
function PriceHist.SimpleSellText(s)
    local here = currentAH or "Faction"
    local cutRate = CUT[here] or 0.05
    local L = {}
    L[#L + 1] = ColorName(s.id) .. format(" x%s", Num(s.qty))
    L[#L + 1] = " "
    if s.qty <= 0 or s.total <= 0 then
        L[#L + 1] = "|cff888888Type a price and how many to sell.|r"
        return L
    end
    -- warnings first
    local vendor = VendorSellPrice(s.id) or 0
    if ItemQuality(s.id) == 0 then
        L[#L + 1] = format("|cffff8080Gray junk. Sell it to a vendor%s.|r", vendor > 0 and (" for " .. Money(vendor * s.qty)) or "")
        L[#L + 1] = " "
    elseif PriceHist.AHWorth(s.id) == false then
        L[#L + 1] = format("|cffffd100A vendor pays %s each - about the same as the AH. Sell it to a vendor.|r", Money(vendor))
        L[#L + 1] = " "
    end
    local a = PriceHist.Sink(s.id, here)
    if a then
        L[#L + 1] = format("|cffff6060Careful: it didn't sell the last %d times here. That cost you %s.|r", a.streak, Money(a.lost or 0))
        L[#L + 1] = "|cffaaaaaaTry this: " .. PriceHist.SinkAdvice(s.id, here) .. ".|r"
        L[#L + 1] = " "
    end
    -- what you get, what you paid, profit
    local net = s.total * (1 - cutRate)
    L[#L + 1] = format("You get: |cffffffff%s|r |cff888888(the AH keeps %d%%)|r", Money(floor(net + 0.5)), floor(cutRate * 100 + 0.5))
    if not Acq.InTransit() then Acq.Trim(s.id) end
    local cost, covered = CostOf(s.id, s.qty, false)
    local carried = Acq.CarryFor(s.id, s.qty)
    if cost and covered and cost > 0 then
        L[#L + 1] = format("You paid: %s", Money(floor(cost + 0.5)))
        local profit = net - cost - carried
        L[#L + 1] = format("|cffffd100Profit:|r %s", Signed(profit))
        if profit < 0 then L[#L + 1] = "|cffff6060At this price you lose money.|r" end
    else
        L[#L + 1] = format("|cffffd100Profit:|r %s |cff888888(you paid nothing for these)|r", Signed(net - carried))
    end
    -- a good price
    local e = Entry(here, s.id)
    if e and e.p > 1 then
        local mine = false
        for _, p in ipairs(ledger.posts) do
            if p.id == s.id and p.char == CharName() and p.ah == here and floor(p.unit + 0.5) == e.p then mine = true end
        end
        L[#L + 1] = " "
        if mine then
            L[#L + 1] = format("The cheapest one here (%s) is yours. No need to go lower.", Money(e.p))
        else
            L[#L + 1] = format("|cffffd100Good price:|r %s each |cff888888(just under the cheapest, %s)|r", Money(e.p - 1), Money(e.p))
        end
    end
    -- will it sell
    local hours = DUR_HOURS[s.dur or 3] or 24
    local all = Flow.Chance(here, s.id, s.qty, s.total / s.qty, hours)
    if all then
        local pct = floor(all * 100 + 0.5)
        local word = pct >= 70 and "|cff40ff40good|r" or (pct >= 35 and "|cffffd100okay|r" or "|cffff5040low|r")
        L[#L + 1] = format("Chance it sells in %dh: %s (%d%%)", hours, word, pct)
    end
    if s.deposit and s.deposit > 0 then
        L[#L + 1] = format("|cff888888You pay %s to post. You get it back if it sells.|r", Money(s.deposit))
    end
    L[#L + 1] = " "
    L[#L + 1] = "|cff777777Hold Shift for more|r"
    return L
end

local function UpdateSellPanel(s)
    local here = currentAH
    local there = (here == "Neutral") and "Faction" or "Neutral"
    local cutRate = CUT[here]
    local L = {}
    -- another item put in the Sell window: an open chart follows it
    if sellPanel.itemID ~= s.id and Chart.Follow then pcall(Chart.Follow, s.id) end
    sellPanel.itemID = s.id
    if PriceHist.Simple() and not IsShiftKeyDown() then
        sellPanel.body:SetText(table.concat(PriceHist.SimpleSellText(s), "\n"))
        local h = sellPanel.body:GetStringHeight()
        if h then sellPanel:SetHeight(max(120, h + 45)) end
        return
    end
    L[#L + 1] = ColorName(s.id) .. format(" x%s", Num(s.qty))
    L[#L + 1] = " "
    if s.qty <= 0 or s.total <= 0 then
        L[#L + 1] = "|cff888888Type a price and quantity in the AH to see your profit.|r"
        sellPanel.body:SetText(table.concat(L, "\n"))
        return
    end
    local net = s.total * (1 - cutRate)
    if ItemQuality(s.id) == 0 then
        local sp = VendorSellPrice(s.id) or 0
        L[#L + 1] = format("|cffff8080Gray item: nobody needs it - sell it to a vendor%s.|r", sp > 0 and (" for " .. Money(sp * s.qty)) or "")
        L[#L + 1] = " "
    end
    do -- a vendor pays about as much: say so before you pay a deposit
        local worth, net, vendor = PriceHist.AHWorth(s.id)
        if worth == false then
            L[#L + 1] = format("|cffffd100A vendor pays %s each|r - the AH ~%s after cut and deposits. Not worth posting.",
                Money(vendor), Money(floor((net or 0) + 0.5)))
            L[#L + 1] = " "
        end
    end
    do -- it keeps not selling here: say so before you pay another deposit
        local l1, l2 = PriceHist.SinkLine(s.id, here)
        if l1 then L[#L + 1] = l1 L[#L + 1] = "|cffaaaaaa" .. l2 .. "|r" L[#L + 1] = " " end
    end
    L[#L + 1] = format("Sell on %s: %s |cff888888(%s each)|r", AHName(here), Money(s.total), Money(s.total / s.qty))
    L[#L + 1] = format("After %d%% cut: %s", cutRate * 100, Money(net))

    if not Acq.InTransit() then Acq.Trim(s.id) end
    local cost, covered = CostOf(s.id, s.qty, false)
    if cost and covered then
        local avg = cost / covered
        L[#L + 1] = format("You paid: %s |cff888888(%s each)|r", Money(cost), Money(avg))
        local b = Acq.Breakdown(s.id, s.qty)
        local onlyAH = b.ah and not b.vendor and not b.loot
        if not onlyAH or covered < s.qty then
            if b.ah then L[#L + 1] = format("|cff888888  %s bought on the AH (%s each)|r", Num(b.ah.q), Money(b.ah.cost / b.ah.q)) end
            if b.vendor then L[#L + 1] = format("|cff888888  %s bought from a vendor (%s each)|r", Num(b.vendor.q), Money(b.vendor.cost / b.vendor.q)) end
            if b.loot then L[#L + 1] = format("|cff888888  %s looted (free)|r", Num(b.loot.q)) end
            if covered < s.qty then
                L[#L + 1] = format("|cff888888  %s with no record (counted as free)|r", Num(s.qty - covered))
            end
        end
        local carried, cq, crp = Acq.CarryFor(s.id, s.qty)
        local profit = net - cost - carried
        L[#L + 1] = " "
        L[#L + 1] = format("|cffffd100Profit:|r %s%s", Signed(profit),
            cost > 0 and format(" |cff888888(%+.0f%%)|r", profit / cost * 100) or " |cff888888(nothing paid)|r")
        if carried > 0 then
            L[#L + 1] = format("|cff888888  incl. %s deposits lost before on %s of these (reposted %dx)|r", Money(floor(carried + 0.5)), Num(cq), crp)
        end
        local breakEven = floor(avg / (1 - cutRate)) + 1
        if cost > 0 then L[#L + 1] = format("|cff888888Break-even: %s each on %s.|r", Money(breakEven), LABEL[here]) end
        -- the other auction house, at its current lowest
        local e = Entry(there, s.id)
        if e then
            local sb = SellRef(there, s.id)
            local otherProfit = sb * s.qty * (1 - CUT[there]) - cost
            L[#L + 1] = format("|cff888888On %s at %s: %s.|r", LABEL[there], Money(sb), Signed(otherProfit))
        end
    else
        local carried, cq, crp = Acq.CarryFor(s.id, s.qty)
        L[#L + 1] = "You paid: |cff888888nothing on record (crafted, or from before the log)|r"
        L[#L + 1] = " "
        L[#L + 1] = format("|cffffd100Profit:|r %s |cff888888(the whole sale after the cut)|r", Signed(net - carried))
        if carried > 0 then
            L[#L + 1] = format("|cff888888  incl. %s deposits lost before on %s of these (reposted %dx)|r", Money(floor(carried + 0.5)), Num(cq), crp)
        end
    end
    if s.deposit and s.deposit > 0 then
        L[#L + 1] = format("|cff888888Deposit%s: %s, refunded when it sells.|r",
            s.dur and DUR_LABEL[s.dur] and (" (" .. DUR_LABEL[s.dur] .. ")") or "", Money(s.deposit))
    end

    -- Posting helper: a suggested price (a suggestion only - nothing is filled in)
    local e = Entry(here, s.id)
    local myUnit = s.total / s.qty
    if e and e.p > 1 then
        L[#L + 1] = " "
        local mine = false
        for _, p in ipairs(ledger.posts) do
            if p.id == s.id and p.char == CharName() and p.ah == here and floor(p.unit + 0.5) == e.p then mine = true end
        end
        if mine then
            L[#L + 1] = format("|cff888888The lowest here (%s) looks like your own listing - no need to undercut it.|r", Money(e.p))
        else
            local suggest = e.p - 1
            local paid = cost and covered and (cost / covered) or 0
            local profitAt = suggest * s.qty * (1 - cutRate) - (cost or 0)
            local mark = (floor(myUnit + 0.5) == suggest) and " |cff40ff40(that's your price)|r" or ""
            L[#L + 1] = format("|cffffd100Suggested:|r %s each, 1c under the lowest (%s): %s%s",
                Money(suggest), Money(e.p), Signed(profitAt), mark)
            local breakEven = paid > 0 and (floor(paid / (1 - cutRate)) + 1) or nil
            if breakEven and suggest < breakEven then
                L[#L + 1] = format("|cffff8080Undercutting loses money - break-even is %s. Consider waiting or posting at break-even.|r", Money(breakEven))
            end
            local typical = PriceHist.Typical(here, s.id)
            if typical and e.p < typical * 0.9 then
                L[#L + 1] = format("|cff888888The lowest is well below the usual price here (%s) - posting nearer that and waiting may pay more.|r", Money(typical))
            end
        end
    end
    -- how fast it sells here, from your own sales
    local st = DB.itemStats and StatsAll()[NameOf(s.id)]
    local rate = st and SellRate(st, here)
    if rate then
        L[#L + 1] = format("|cff888888Your sell rate on the %s: %s |cff888888of your listings sold|r", LABEL[here] or here, rate)
    elseif st and SellRate(st) then
        L[#L + 1] = format("|cff888888No listings of yours finished on the %s yet|r", LABEL[here] or here)
    end
    -- average time from listing to sale on each AH (full scans of every seller, plus your own sales)
    for _, kind in ipairs({ here, there }) do
        local t = PriceHist.SaleTimeText(s.id, kind)
        L[#L + 1] = t and format("|cffffd100Average sale time %s:|r %s", kind == here and "here" or ("on " .. AHName(kind)), t)
            or format("|cff888888Average sale time %s: not learned yet (needs full scans that see it bought)|r", kind == here and "here" or ("on " .. AHName(kind)))
    end
    -- Sell chance before you post: learned from the sales seen between scans on each AH. How likely this
    -- posting sells within its time, how many postings that means on average, and the deposits lost.
    do
        local hours = DUR_HOURS[s.dur or 3] or 24
        local function chanceLine(kind, unit, deposit)
            local all, one = Flow.Chance(kind, s.id, s.qty, unit, hours)
            local label = kind == here and "here" or ("on " .. AHName(kind))
            if not all then
                return format("|cff888888Sell chance %s: not enough sales data yet (needs a few scans of that AH)|r", label)
            end
            local pct = floor(all * 100 + 0.5)
            local col = pct >= 80 and "|cff40ff40" or (pct >= 40 and "|cffffd100" or "|cffff5040")
            local postings = 1 / max(0.15, all)
            local lost = deposit and (postings - 1) * deposit or nil
            return format("|cffffd100Sell chance %s:|r %s%d%%|r within %dh%s%s", label, col, pct, hours,
                s.qty > 1 and format(" for all %d |cff888888(at least one: %d%%)|r", s.qty, floor(one * 100 + 0.5)) or "",
                postings >= 1.15 and format(" |cff888888- expect ~%.1f postings%s|r", postings,
                    (lost and lost >= 1) and (", ~" .. Money(floor(lost + 0.5)) .. " lost to deposits") or "") or "")
        end
        local depHere = s.deposit or DepositForQty(here, s.id, s.qty, s.dur)
        L[#L + 1] = chanceLine(here, myUnit, depHere)
        local flow = Flow.Text(here, s.id)
        if flow then L[#L + 1] = format("|cff888888Market here: sells %s|r", flow) end
        -- the other AH, at what you'd count on getting there
        local eThere = Entry(there, s.id)
        if eThere then
            local refThere = SellRef(there, s.id)
            L[#L + 1] = chanceLine(there, refThere, DepositForQty(there, s.id, s.qty, s.dur))
        end
    end
    -- what buyers have actually paid here (full scans telling purchases from expiries, your own sales)
    local paidHere, paidUnits = PriceHist.Evidence(here, s.id)
    if paidHere then
        L[#L + 1] = format("|cff888888Buyers have paid ~%s each here (%d bought seen).|r", Money(floor(paidHere + 0.5)), floor(paidUnits + 0.5))
        if myUnit > paidHere * 1.5 then
            L[#L + 1] = format("|cffff8080Your price is %d%% above that - listings that high mostly expire.|r", floor((myUnit / paidHere - 1) * 100 + 0.5))
        end
    else
        local _, _, whyHere = SellRef(here, s.id)
        if whyHere == "nodemand" then L[#L + 1] = PriceHist.WhyText("nodemand") end
    end
    -- other items of the same kind with a big gap between the AHs right now (at most 5)
    local sim = Similar.Find(s.id, 5)
    if #sim > 0 then
        L[#L + 1] = " "
        L[#L + 1] = "|cffffd100Similar items with a big gap now:|r"
        for _, b in ipairs(sim) do
            local flow = Flow.Text(b.sell, b.id)
            L[#L + 1] = format("  %s: buy %s %s, sell %s %s |cff40ff40+%s each (%+.0f%%)|r |cff888888%d listed%s|r",
                ColorName(b.id), LABEL[b.buy], Money(b.pa), LABEL[b.sell], Money(b.pb), Money(floor(b.net + 0.5)),
                b.pct * 100, b.qa or 0, flow and (", sells " .. flow) or "")
        end
    end
    -- the latest scan against the one before it, on both AHs
    for _, k in ipairs({ here, there }) do
        local txt, gap = Series.SinceText(k, s.id)
        if txt then L[#L + 1] = format("|cff888888Last %s scan vs %s before: %s|r", LABEL[k], gap, txt) end
    end
    sellPanel.body:SetText(table.concat(L, "\n"))
    local h = sellPanel.body:GetStringHeight()
    if h then sellPanel:SetHeight(max(120, h + 45)) end -- grow with the text
end

CreateSellPanel = function()
    local p = CreateFrame("Frame", "ForeverPricesSellCalc", AuctionHouseFrame, "BackdropTemplate")
    p:SetSize(275, 280)
    p:SetPoint("TOPLEFT", ahUI.label, "BOTTOMLEFT", -4, -12)
    if p.SetBackdrop then
        p:SetBackdrop({
            bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        p:SetBackdropColor(0, 0, 0, 0.85)
    end
    local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -10)
    title:SetText("Sell calculator")
    local chartBtn = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    chartBtn:SetSize(52, 18)
    chartBtn:SetPoint("TOPRIGHT", -8, -8)
    chartBtn:SetText("Chart")
    chartBtn:SetScript("OnClick", function() if p.itemID then Chart.Show(p.itemID) end end)
    local body = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    body:SetPoint("TOPLEFT", 10, -32)
    body:SetWidth(255)
    body:SetJustifyH("LEFT")
    body:SetJustifyV("TOP")
    body:SetSpacing(2)
    p.body = body
    p:Hide()
    sellPanel = p

    AHTicker(0.25, "Sell calculator", function()
        local s = ledger and SellInfo()
        if s then
            UpdateSellPanel(s)
            p:Show()
        elseif p:IsShown() then
            p:Hide()
        end
    end)
end

end

----------------------------------------------------------------------
-- Sell tab: a list of what's in your bags that you can post, with a good price for each and where
-- it sells best. Click one: it goes into the sell slot with that price filled in. You press Post.
----------------------------------------------------------------------
do
    local ROW_H = 24 -- (bigger text and item icons; 32 when Big is on)
    local win, last = nil, 0

    -- your bags, one line per item: how many, and the slot of its biggest stack
    local function BagItems()
        local by, list = {}, {}
        local C = C_Container
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C and C.GetContainerNumSlots(bag)) or 0 do
                local info = C.GetContainerItemInfo(bag, slot)
                local id = info and info.itemID
                if id and not info.isBound then
                    local ok = true
                    if ItemLocation and C_AuctionHouse.IsSellItemValid then
                        local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
                        local okc, valid = pcall(C_AuctionHouse.IsSellItemValid, loc, false)
                        if okc and valid == false then ok = false end
                    end
                    if ok then
                        local x = by[id]
                        if not x then
                            x = { id = id, count = 0, icon = info.iconFileID }
                            by[id] = x
                            list[#list + 1] = x
                        end
                        local n = info.stackCount or 1
                        x.count = x.count + n
                        if not x.bag or n > (x.biggest or 0) then x.bag, x.slot, x.biggest = bag, slot, n end
                    end
                end
            end
        end
        return list
    end

    -- what to do with it and the price to ask, for the AH you're at
    function Flip.SellAdvice(id)
        local here = currentAH or "Faction"
        local there = here == "Neutral" and "Faction" or "Neutral"
        local vendor = VendorSellPrice(id) or 0
        if PriceHist.AHWorth(id) == false then -- (gray junk counts as false too)
            return { where = "vendor", each = vendor }
        end
        local e = Entry(here, id)
        local price = e and e.p and max(1, e.p - 1) or SellRef(here, id) -- 1 copper under the cheapest
        local best, _, _, _, info = PriceHist.BestSell(id)
        local sinkHere = PriceHist.Sink(id, here) and info and info[there] and not PriceHist.Sink(id, there)
        if sinkHere or (best == there and info and info[there] and (not info[here] or info[there].net > info[here].net * 1.1)) then
            return { where = "other", each = price, other = SellRef(there, id), otherAH = there }
        end
        if not price then return { where = "none", each = vendor > 0 and vendor or nil } end
        return { where = "here", each = price, net = price * (1 - (CUT[here] or 0.05)) }
    end

    local ORDER = { here = 1, other = 2, none = 3, vendor = 4 }
    local function Build()
        local list = BagItems()
        for _, x in ipairs(list) do
            x.a = Flip.SellAdvice(x.id)
            x.worth = (x.a.net or x.a.each or 0) * x.count
        end
        table.sort(list, function(a, b)
            if ORDER[a.a.where] ~= ORDER[b.a.where] then return ORDER[a.a.where] < ORDER[b.a.where] end
            if a.worth ~= b.worth then return a.worth > b.worth end
            return a.id < b.id
        end)
        return list
    end

    local function SellFrameShown()
        local ah = AuctionHouseFrame
        local function open(x) return type(x) == "table" and x.IsShown and x:IsShown() end
        return ah and open(ah) and (open(ah.CommoditiesSellFrame) or open(ah.ItemSellFrame))
    end

    -- put it in the sell slot, then fill in the price (again a moment later: the game fills in its
    -- own price when the listings arrive)
    function Flip.PutForSale(x)
        local a = x.a or Flip.SellAdvice(x.id)
        if a.where == "vendor" then
            Print(format("%s: a vendor pays %s each - about as much as the AH. Sell it to a vendor.", ColorName(x.id), Money(a.each or 0)))
            return
        end
        if not (ItemLocation and AuctionHouseFrame.SetPostItem) then return end
        local loc = ItemLocation:CreateFromBagAndSlot(x.bag, x.slot)
        if not pcall(AuctionHouseFrame.SetPostItem, AuctionHouseFrame, loc) then return end
        if a.where == "other" then
            Print(format("%s sells better on the %s (about %s each there). You can still post it here.",
                ColorName(x.id), LABEL[a.otherAH] or a.otherAH, Money(floor((a.other or 0) + 0.5))))
        end
        if not a.each or a.where == "none" then return end
        local price = floor(a.each + 0.5)
        local function fill()
            local ah = AuctionHouseFrame
            for _, sf in ipairs({ ah.CommoditiesSellFrame, ah.ItemSellFrame }) do
                if type(sf) == "table" and sf.IsShown and sf:IsShown() and sf.PriceInput and sf.PriceInput.SetAmount then
                    local box = sf.PriceInput
                    local typing = box.MoneyInputFrame and box.MoneyInputFrame.GoldBox and box.MoneyInputFrame.GoldBox.HasFocus
                        and box.MoneyInputFrame.GoldBox:HasFocus()
                    local qty = sf.GetQuantity and select(2, pcall(sf.GetQuantity, sf)) or 1
                    -- an item auction's price is for the whole stack; a commodity's is per item
                    local each = (sf == ah.ItemSellFrame) and price * max(1, tonumber(qty) or 1) or price
                    if not typing then pcall(box.SetAmount, box, each) end
                end
            end
        end
        C_Timer.After(0.2, fill)
        C_Timer.After(1.2, fill)
    end

    -- The list sits in the AH's own Sell window, over the listings pane on the right, while the sell
    -- slot is empty. Click an item: it goes in the slot, the pane shows its listings as usual, and the
    -- list is back once you've posted it. (A window beside the AH if that pane isn't found.)
    local function SellSlotItem()
        local ah = AuctionHouseFrame
        for _, sf in ipairs({ ah.CommoditiesSellFrame, ah.ItemSellFrame }) do
            if type(sf) == "table" and sf.IsShown and sf:IsShown() and type(sf.GetItem) == "function" then
                local ok, item = pcall(sf.GetItem, sf)
                if ok and item and (not item.IsValid or item:IsValid()) then return item end
            end
        end
    end
    local function Pane()
        local ah = AuctionHouseFrame
        for _, l in ipairs({ ah.ItemSellList, ah.CommoditiesSellList }) do
            if type(l) == "table" and l.IsShown and l:IsShown() and l.GetWidth then return l end
        end
    end

    local function Create()
        local w = CreateFrame("Frame", "ForeverPricesSellList", AuctionHouseFrame, "BackdropTemplate")
        if w.SetBackdrop then
            w:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
                edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                insets = { left = 3, right = 3, top = 3, bottom = 3 } })
            w:SetBackdropColor(0.03, 0.03, 0.03, 0.97)
        end
        w:EnableMouse(true)
        w.title = w:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        w.title:SetPoint("TOPLEFT", 12, -10)
        w.title:SetText("Your bags - click an item to sell it")
        w.sum = w:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        w.sum:SetPoint("TOPLEFT", 12, -32)
        w.sum:SetPoint("RIGHT", -12, 0)
        w.sum:SetJustifyH("LEFT")
        w.headPrice = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        w.headWhere = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        w.headItem = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        w.headItem:SetText("Item") w.headPrice:SetText("Price each") w.headWhere:SetText("Best place")
        w.rows = {}
        w.offset = 0
        w:EnableMouseWheel(true)
        w:SetScript("OnMouseWheel", function(self, d)
            self.offset = max(0, min((self.n or 0) - (self.fit or 1), (self.offset or 0) - d * 3))
            Flip.SellListRefresh(true)
        end)
        w.note = w:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        w.note:SetPoint("BOTTOMLEFT", 12, 10)
        w.note:SetPoint("RIGHT", -12, 0)
        w.note:SetJustifyH("LEFT")
        w.note:SetText("Click an item: it goes in the sell slot with this price. Then post it. Scroll for more.")
        w:Hide()
        return w
    end

    local function Row(w, i)
        local r = w.rows[i]
        if r then return r end
        r = CreateFrame("Button", nil, w)
        r:SetHeight(ROW_H)
        local hl = r:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.10)
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(ROW_H - 2, ROW_H - 2)
        r.icon:SetPoint("LEFT", 2, 0)
        r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r.name:SetPoint("LEFT", r.icon, "RIGHT", 6, 0)
        r.name:SetJustifyH("LEFT")
        if r.name.SetWordWrap then r.name:SetWordWrap(false) end
        r.price = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r.price:SetJustifyH("RIGHT")
        r.where = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r.where:SetJustifyH("RIGHT")
        r.cols = { r.name, r.price, r.where } -- (tests)
        r:SetScript("OnEnter", function(self)
            if not self.x then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetBagItem(self.x.bag, self.x.slot)
            GameTooltip:Show()
        end)
        r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        r:SetScript("OnClick", function(self) if self.x then Flip.PutForSale(self.x) end end)
        w.rows[i] = r
        return r
    end

    local WHERE = {
        here = "|cff40ff40Sell here|r",
        none = "|cff888888No price yet|r",
        vendor = "|cff999999Vendor|r",
    }
    function Flip.SellListRefresh(force)
        if not SellFrameShown() or DB.settings.sellList == false then if win then win:Hide() end return end
        win = win or Create()
        -- in the Sell window while the slot is empty; while an item is in it, its listings show there
        local pane = Pane()
        if pane and SellSlotItem() then win:Hide() return end
        -- Live on and the pane shows an item's listings (you just posted your last stack and are
        -- watching the market): those stay in view. The bag list is for when Live is off.
        if pane and Flip.LiveWatching and Flip.LiveWatching() then win:Hide() return end
        local now = GetTime()
        if not force and win:IsShown() and now - last < 1 then return end
        last = now
        ROW_H = Flip.BigLists() and 32 or 24
        win:ClearAllPoints()
        if pane then
            win:SetParent(pane)
            win:SetFrameLevel((pane:GetFrameLevel() or 1) + 30)
            win:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, 0)
            win:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", 0, 0)
        else
            win:SetParent(AuctionHouseFrame)
            win:SetSize(420, 520)
            local pt = _G.ForeverPricesProfitTable
            if pt and pt.IsShown and pt:IsShown() then win:SetPoint("TOPLEFT", pt, "TOPRIGHT", 4, 0)
            else win:SetPoint("TOPLEFT", Chart.dock or AuctionHouseFrame, "TOPRIGHT", Chart.dock and 4 or 120, 0) end
        end
        local W = max(300, tonumber(pane and pane:GetWidth()) or 420)
        local H = max(200, tonumber(pane and pane:GetHeight()) or 520)
        local top = 74
        win.headItem:ClearAllPoints() win.headItem:SetPoint("TOPLEFT", 12 + ROW_H + 6, -(top - 18))
        win.headWhere:ClearAllPoints() win.headWhere:SetPoint("TOPRIGHT", -14, -(top - 18))
        win.headPrice:ClearAllPoints() win.headPrice:SetPoint("TOPRIGHT", -(14 + 130), -(top - 18))
        win.fit = max(1, floor((H - top - 34) / ROW_H))
        local list = Build()
        win.n = #list
        win.offset = min(win.offset or 0, max(0, #list - win.fit))
        local total, n = 0, 0
        for _, x in ipairs(list) do
            if x.a.where == "here" then n = n + 1 total = total + x.worth end
        end
        win.sum:SetText(#list == 0 and "Nothing in your bags can go on the AH."
            or format("%d thing%s to sell here, worth about |cffffffff%s|r after the AH's cut. Grey: sell to a vendor.",
                n, n == 1 and "" or "s", Money(floor(total + 0.5))))
        for i = 1, max(win.fit, #win.rows) do
            local r = Row(win, i)
            local x = i <= win.fit and list[i + win.offset]
            r.x = x or nil
            if x then
                r:ClearAllPoints()
                r:SetPoint("TOPLEFT", 10, -top - (i - 1) * ROW_H)
                r:SetWidth(W - 20)
                r:SetHeight(ROW_H)
                r.icon:SetSize(ROW_H - 2, ROW_H - 2)
                local font = Flip.BigLists() and (GameFontHighlightMedium or GameFontHighlight) or GameFontHighlight
                for _, fs in ipairs({ r.name, r.price, r.where }) do if fs.SetFontObject and font then fs:SetFontObject(font) end end
                r.where:ClearAllPoints() r.where:SetPoint("RIGHT", r, "RIGHT", -4, 0) r.where:SetWidth(136)
                r.price:ClearAllPoints() r.price:SetPoint("RIGHT", r, "RIGHT", -144, 0) r.price:SetWidth(116)
                r.name:SetPoint("RIGHT", r, "RIGHT", -264, 0)
                local grey = x.a.where == "vendor"
                r.icon:SetTexture(x.icon or 134400)
                if r.icon.SetDesaturated then r.icon:SetDesaturated(grey) end
                r.name:SetText((grey and "|cff999999" .. (NameOf(x.id) or "?") .. "|r" or ColorName(x.id)) .. (x.count > 1 and (" |cffaaaaaax" .. x.count .. "|r") or ""))
                r.price:SetText(x.a.each and Money(floor(x.a.each + 0.5)) or "|cff888888?|r")
                r.where:SetText(x.a.where == "other" and ("|cffffd100Better on " .. (x.a.otherAH == "Neutral" and "Neutral" or "Faction") .. "|r") or WHERE[x.a.where])
                r:Show()
            else
                r:Hide()
            end
        end
        win:Show()
    end

    AHTicker(0.5, "Bag list", function() Flip.SellListRefresh() end)
    if ForeverPricesDebug then ForeverPricesDebug.Flip = Flip end
end

----------------------------------------------------------------------
-- Vendor window: flip profit for BOTH auction houses on each item, and a
-- "Best flips at this vendor" panel covering every page of the vendor.
----------------------------------------------------------------------
local VendorUI = {}
do
    local panel
    local BADGE_FONT = 8

    -- short coin text for tight spaces: "3s47c", "1g20s", "4c"
    local function Short(c)
        c = floor(math.abs(c) + 0.5)
        local g, s, cp = floor(c / 10000), floor((c % 10000) / 100), c % 100
        if g > 0 then return format("%dg%02ds", g, s) end
        if s > 0 then return format("%ds%02dc", s, cp) end
        return format("%dc", cp)
    end

    -- Profit per item for one AH: number, or nil + reason ("no data" / "odd price").
    local function ProfitAt(kind, id, unit)
        local e = Entry(kind, id)
        if not e then return nil, "none" end
        if IsOutlier(id, unit, e.p, e) then return nil, "odd" end
        local sb = SellRef(kind, id)
        return sb * (1 - CUT[kind]) - unit, nil, sb
    end

    local function ItemAt(index)
        local id = GetMerchantItemID and GetMerchantItemID(index)
        local price, stack, avail, ext = MerchantInfo(index)
        if not id or not price or price <= 0 or ext then return end
        local name
        if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
            local info = C_MerchantFrame.GetItemInfo(index)
            name = info and info.name
        end
        return id, price / max(stack or 1, 1), (avail and avail >= 0) and avail or nil, name
    end

    local function Colored(profit, reason, tag, short)
        local c = tag == "F" and "|cff40ff40F|r" or "|cffffff40N|r"
        if not profit then
            return c .. (reason == "odd" and " |cff888888?|r" or " |cff666666-|r")
        end
        local col = profit > 0 and "|cff40ff40+" or "|cffff6060-"
        return c .. " " .. col .. (short and Short(profit) or Money(math.abs(profit))) .. "|r"
    end

    -- Badges on the merchant's own item buttons (only in the free space right of the price).
    local function UpdateBadges()
        if not MerchantFrame or not MerchantFrame:IsShown() then return end
        local merchantTab = (MerchantFrame.selectedTab or 1) == 1
        for i = 1, MERCHANT_ITEMS_PER_PAGE or 10 do
            local frame = _G["MerchantItem" .. i]
            local money = _G["MerchantItem" .. i .. "MoneyFrame"]
            local button = _G["MerchantItem" .. i .. "ItemButton"]
            if frame then
                if not frame.fpF then
                    for _, key in ipairs({ "fpF", "fpN" }) do
                        local fs = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                        local font = fs:GetFont()
                        if font then fs:SetFont(font, BADGE_FONT, "OUTLINE") end
                        fs:SetJustifyH("RIGHT")
                        fs:SetWordWrap(false)
                        frame[key] = fs
                    end
                    frame.fpN:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -2, 3)
                    frame.fpF:SetPoint("BOTTOMRIGHT", frame.fpN, "TOPRIGHT", 0, 1)
                end
                frame.fpF:Hide()
                frame.fpN:Hide()
                -- an empty slot (last page) keeps its frame and the button's old index: only a shown
                -- button with an index the merchant really has counts
                local index = merchantTab and button and button:IsShown() and button:GetID()
                local count = GetMerchantNumItems and GetMerchantNumItems() or 0
                local id, unit
                if index and index > 0 and index <= count then id, unit = ItemAt(index) end -- (an "and" chain would drop the 2nd value)
                if id and frame:IsShown() then
                    local pF, rF = ProfitAt("Faction", id, unit)
                    local pN, rN = ProfitAt("Neutral", id, unit)
                    if pF or pN then
                        -- room between the price and the right edge
                        local right = frame:GetRight()
                        local moneyRight = money and money:IsShown() and money:GetRight()
                        local room = (right and moneyRight) and (right - moneyRight - 6) or 60
                        for _, short in ipairs({ false, true }) do
                            frame.fpF:SetText(Colored(pF, rF, "F", short))
                            frame.fpN:SetText(Colored(pN, rN, "N", short))
                            if max(frame.fpF:GetStringWidth(), frame.fpN:GetStringWidth()) <= room then
                                frame.fpF:Show()
                                frame.fpN:Show()
                                break
                            end
                        end
                    end
                end
            end
        end
    end

    -- Panel ---------------------------------------------------------------
    local ROW_H, MAX_ROWS = 15, 14

    local function CreatePanel()
        local p = CreateFrame("Frame", "ForeverPricesVendor", MerchantFrame, "BackdropTemplate")
        p:SetSize(310, 60)
        p:SetPoint("TOPLEFT", MerchantFrame, "TOPRIGHT", 4, -24)
        if p.SetBackdrop then
            p:SetBackdrop({
                bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
                edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                insets = { left = 3, right = 3, top = 3, bottom = 3 },
            })
            p:SetBackdropColor(0, 0, 0, 0.85)
        end
        local title = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        title:SetPoint("TOPLEFT", 10, -9)
        title:SetText("Best flips at this vendor")
        local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
        close:SetSize(20, 20)
        close:SetPoint("TOPRIGHT", -2, -2)
        close:SetScript("OnClick", function()
            DB.settings.vendorPanel = false
            p:Hide()
            Print("Vendor flip panel hidden. /fp vendor shows it again.")
        end)
        p.sub = p:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        p.sub:SetPoint("TOPLEFT", 10, -26)
        p.sub:SetText("Profit each after cut. Click a row (or Alt-click an item) to bulk buy.")
        local hF = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        hF:SetPoint("TOPRIGHT", -86, -42)
        hF:SetText("|cff40ff40Faction AH|r")
        local hN = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        hN:SetPoint("TOPRIGHT", -10, -42)
        hN:SetText("|cffffff40Neutral AH|r")
        p.rows = {}
        for i = 1, MAX_ROWS do
            local r = CreateFrame("Button", nil, p)
            r:SetSize(292, ROW_H)
            r:SetPoint("TOPLEFT", 8, -56 - (i - 1) * ROW_H)
            r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            r.name:SetPoint("LEFT", 2, 0)
            r.name:SetWidth(140)
            r.name:SetJustifyH("LEFT")
            r.name:SetWordWrap(false)
            r.f = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            r.f:SetPoint("RIGHT", -78, 0)
            r.f:SetJustifyH("RIGHT")
            r.n = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            r.n:SetPoint("RIGHT", -2, 0)
            r.n:SetJustifyH("RIGHT")
            r:SetScript("OnEnter", function(self)
                if not self.index then return end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetMerchantItem(self.index)
                GameTooltip:Show()
            end)
            r:SetScript("OnLeave", GameTooltip_Hide)
            r:SetScript("OnClick", function(self)
                if self.index and VendorUI.Bulk then VendorUI.Bulk.Open(self.index) end
            end)
            p.rows[i] = r
        end
        p.empty = p:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        p.empty:SetPoint("TOPLEFT", 10, -58)
        p.empty:SetWidth(290)
        p.empty:SetJustifyH("LEFT")
        panel = p
        return p
    end

    local function Cell(profit, reason, lim, id)
        if not profit then return reason == "odd" and "|cff888888odd price|r" or "|cff666666no data|r" end
        -- a profit under your minimum a flip (each x up to a batch): grey
        if profit > 0 and id and not Flip.OK(id, profit, lim) then return "|cff888888+" .. Money(profit) .. "|r" end
        return (profit > 0 and "|cff40ff40+" or "|cffff6060-") .. Money(math.abs(profit)) .. "|r"
    end

    local function UpdatePanel()
        if not MerchantFrame or not MerchantFrame:IsShown() or DB.settings.vendorPanel == false then
            if panel then panel:Hide() end
            return
        end
        if (MerchantFrame.selectedTab or 1) ~= 1 then
            if panel then panel:Hide() end
            return
        end
        local p = panel or CreatePanel()
        local list = {}
        for index = 1, (GetMerchantNumItems and GetMerchantNumItems() or 0) do
            local id, unit, lim, name = ItemAt(index)
            if id then
                local pF, rF = ProfitAt("Faction", id, unit)
                local pN, rN = ProfitAt("Neutral", id, unit)
                if pF or pN then
                    list[#list + 1] = { index = index, id = id, name = name, lim = lim,
                                        pF = pF, rF = rF, pN = pN, rN = rN, best = max(pF or -1e12, pN or -1e12) }
                end
            end
        end
        table.sort(list, function(a, b) return a.best > b.best end)
        local shown = min(#list, MAX_ROWS)
        for i = 1, MAX_ROWS do
            local r, x = p.rows[i], list[i]
            if i <= shown then
                r.index = x.index
                local name = ColorName(x.id)
                if name:find("loading", 1, true) and x.name then name = x.name end
                local page = math.ceil(x.index / (MERCHANT_ITEMS_PER_PAGE or 10))
                r.name:SetText(name .. format(" |cff888888p%d%s|r", page, x.lim and (", " .. x.lim .. " left") or ""))
                r.f:SetText(Cell(x.pF, x.rF, x.lim, x.id))
                r.n:SetText(Cell(x.pN, x.rN, x.lim, x.id))
                r:Show()
            else
                r:Hide()
            end
        end
        if #list == 0 then
            p.empty:SetText("No AH prices for this vendor's items yet. Scan both auction houses, then come back.")
            p.empty:Show()
        else
            p.empty:SetText(#list > MAX_ROWS and format("|cff888888+%d more (hover items in the window)|r", #list - MAX_ROWS) or "")
            p.empty:SetShown(#list > MAX_ROWS)
            if #list > MAX_ROWS then
                p.empty:ClearAllPoints()
                p.empty:SetPoint("TOPLEFT", 10, -58 - MAX_ROWS * ROW_H)
            end
        end
        local rowsH = (#list == 0 and 30) or (shown * ROW_H + (#list > MAX_ROWS and ROW_H or 0))
        if #list == 0 then p.empty:ClearAllPoints() p.empty:SetPoint("TOPLEFT", 10, -58) end
        p:SetHeight(62 + rowsH)
        p:Show()
    end

    -- Bulk buying: Alt-click an item in the vendor window (or click a row in the flips panel),
    -- type any amount, and it's bought in as many purchases as needed.
    local Bulk = {}
    do
        local win, job
        local BUY_GAP = 0.3 -- seconds between purchases

        local function Have(id)
            local f = (C_Item and C_Item.GetItemCount) or GetItemCount
            local ok, n = pcall(f, id)
            return ok and n or 0
        end

        -- how many more of this item fit in your bags (free slots + room in stacks you already have)
        local function BagRoom(id)
            local maxStack = select(8, GetItemInfo(id)) or 1
            local C = C_Container
            local numSlots = (C and C.GetContainerNumSlots) or GetContainerNumSlots
            local itemInfo = C and C.GetContainerItemInfo
            local room = 0
            for bag = 0, (NUM_BAG_SLOTS or 4) do
                local free, bagType
                if C and C.GetContainerNumFreeSlots then free, bagType = C.GetContainerNumFreeSlots(bag)
                elseif GetContainerNumFreeSlots then free, bagType = GetContainerNumFreeSlots(bag) end
                if free and (bagType == 0 or bagType == nil) then room = room + free * maxStack end
                if numSlots and itemInfo then
                    for slot = 1, numSlots(bag) or 0 do
                        local info = itemInfo(bag, slot)
                        if info and info.itemID == id and info.stackCount then
                            room = room + max(0, maxStack - info.stackCount)
                        end
                    end
                end
            end
            return room, maxStack
        end

        -- what one purchase of this merchant slot gives and costs, and the most per purchase
        local function SlotInfo(index)
            local id = GetMerchantItemID and GetMerchantItemID(index)
            local price, stack, avail, ext = MerchantInfo(index)
            if not id or not price or price <= 0 or ext then return end
            stack = max(stack or 1, 1)
            local perCall = (stack == 1 and GetMerchantItemMaxStack and GetMerchantItemMaxStack(index)) or stack
            return { id = id, index = index, price = price, stack = stack, unit = price / stack,
                     avail = (avail and avail >= 0) and avail or nil, perCall = max(perCall or 1, 1) }
        end

        -- largest amount you can buy now: gold, bag room and stock
        local function MaxBuyable(s)
            local byMoney = floor(GetMoney() / s.price) * s.stack
            local byBags = BagRoom(s.id)
            local n = min(byMoney, byBags)
            if s.avail then n = min(n, s.avail * s.stack) end
            return max(0, n - (n % s.stack))
        end

        local function Qty()
            return win and tonumber(win.qty:GetText()) or 0
        end

        local function Refresh()
            if not win or not win:IsShown() then return end
            local s = win.slot and SlotInfo(win.slot.index)
            if not s or s.id ~= win.slot.id then
                win.info:SetText("|cffff6060This item isn't in this vendor window any more.|r")
                win.buy:Disable()
                return
            end
            win.slot = s
            local q = Qty()
            if s.stack > 1 then q = math.ceil(q / s.stack) * s.stack end -- sold in bundles
            local cost = q / s.stack * s.price
            local room = BagRoom(s.id)
            local L = {}
            L[#L + 1] = format("Price: %s each%s", Money(s.unit), s.stack > 1 and format(" (sold in %ds)", s.stack) or "")
            L[#L + 1] = format("Total: %s%s", q > 0 and Money(cost) or "-", (q > 0 and cost > GetMoney()) and "  |cffff6060not enough gold|r" or "")
            L[#L + 1] = format("You have: %d  |  bag room: %d%s", Have(s.id), room,
                s.avail and format("  |  |cffff8080vendor stock: %d|r", s.avail * s.stack) or "")
            if q > room then L[#L + 1] = "|cffff6060Not enough bag room - it stops when your bags are full.|r" end
            -- what it's worth on each AH (after that AH's cut)
            local res, best = {}, nil
            for _, kind in ipairs({ "Faction", "Neutral" }) do
                local profit, reason = ProfitAt(kind, s.id, s.unit)
                res[kind] = { profit = profit, reason = reason, e = Entry(kind, s.id) }
                if profit and (not best or profit > res[best].profit) then best = kind end
            end
            L[#L + 1] = " "
            L[#L + 1] = format("|cffffd100If sold on...|r  |cff888888(after cut, %d items)|r", max(q, 0))
            for _, kind in ipairs({ "Faction", "Neutral" }) do
                local r = res[kind]
                local line
                if r.profit then
                    line = format("%s: %s each, %s total", AHName(kind), Signed(r.profit), q > 0 and Signed(r.profit * q) or "-")
                    if kind == best and r.profit > 0 then line = line .. "  |cff40ff40best|r" end
                    if r.e and r.e.q and q > r.e.q then
                        line = line .. format("\n    |cff888888only %d listed there - selling %d may take a while|r", r.e.q, q)
                    end
                elseif r.reason == "odd" then
                    line = format("%s: |cff888888price looks off, not counted|r", AHName(kind))
                else
                    line = format("%s: |cff888888no price yet - scan it|r", AHName(kind))
                end
                L[#L + 1] = line
            end
            win.info:SetText(table.concat(L, "\n"))
            win:SetHeight(118 + (win.info:GetStringHeight() or 40))
            if job then
                win.buy:SetText("Stop")
                win.buy:Enable()
            else
                win.buy:SetText(q > 0 and ("Buy " .. q) or "Buy")
                win.buy:SetEnabled(q > 0 and cost <= GetMoney() and room > 0)
            end
        end

        local function Finish(msg)
            if job and job.ticker then job.ticker:Cancel() end
            local j = job
            job = nil
            if j then
                local got = Have(j.id) - j.before
                Print(format("Bulk buy: %s x%d %s%s", NameOf(j.id), max(got, 0), msg or "done",
                    got > 0 and format(" (%s)", Money(j.spent)) or ""))
            end
            if win then win.status:SetText("") Refresh() end
        end

        local function Step()
            local j = job
            if not j then return end
            if not (MerchantFrame and MerchantFrame:IsShown()) then return Finish("- stopped, the vendor window closed") end
            local s = SlotInfo(j.index)
            if not s or s.id ~= j.id then return Finish("- stopped, the vendor's list changed") end
            local got = Have(j.id) - j.before
            if got >= j.want then return Finish() end
            -- wait for earlier purchases to arrive before sending more
            if j.sent - got >= s.perCall * 2 then
                if GetTime() - j.lastSend > 5 then return Finish("- stopped, the vendor stopped answering") end
                return
            end
            local left = j.want - j.sent
            if left <= 0 then
                if GetTime() - j.lastSend > 5 then return Finish() end
                return
            end
            local n = min(left, s.perCall)
            if s.avail then n = min(n, s.avail * s.stack) end
            if n <= 0 then return Finish("- stopped, the vendor is sold out") end
            if s.stack > 1 then n = s.stack end -- bundles: one bundle per purchase
            -- buy what still fits in your bags and gold
            local room = BagRoom(j.id)
            if room < n then
                if j.sent > got then return end -- items still on their way
                n = (s.stack > 1) and 0 or room
                if n <= 0 then return Finish("- stopped, your bags are full") end
            end
            local afford = floor(GetMoney() / s.price) * s.stack
            if afford < n then
                n = (s.stack > 1) and 0 or afford
                if n <= 0 then return Finish("- stopped, out of gold") end
            end
            local cost = n / s.stack * s.price
            if s.stack > 1 then BuyMerchantItem(j.index) else BuyMerchantItem(j.index, n) end
            j.sent, j.spent, j.lastSend = j.sent + n, j.spent + cost, GetTime()
            if win then win.status:SetText(format("Buying... %d / %d", min(got, j.want), j.want)) end
        end

        local function Start()
            local s = win.slot and SlotInfo(win.slot.index)
            local q = Qty()
            if not s or q <= 0 then return end
            if s.stack > 1 then q = math.ceil(q / s.stack) * s.stack end
            job = { id = s.id, index = s.index, want = q, sent = 0, spent = 0, before = Have(s.id), lastSend = GetTime() }
            job.ticker = C_Timer.NewTicker(BUY_GAP, Step)
            Step()
            Refresh()
        end

        local function Create()
            local f = CreateFrame("Frame", "ForeverPricesBulkBuy", MerchantFrame, "BasicFrameTemplateWithInset")
            f:SetSize(300, 190)
            f:SetPoint("TOPLEFT", MerchantFrame, "BOTTOMLEFT", 0, -4)
            f:SetFrameStrata("DIALOG")
            f:EnableMouse(true)
            f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            f.title:SetPoint("TOP", 0, -5)
            f.title:SetText("Bulk buy")
            f.item = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            f.item:SetPoint("TOPLEFT", 12, -32)
            f.item:SetWidth(276)
            f.item:SetJustifyH("LEFT")

            local lbl = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            lbl:SetPoint("TOPLEFT", 12, -56)
            lbl:SetText("Amount:")
            f.qty = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
            f.qty:SetSize(60, 18)
            f.qty:SetPoint("LEFT", lbl, "RIGHT", 10, 0)
            f.qty:SetAutoFocus(false)
            f.qty:SetNumeric(true)
            f.qty:SetMaxLetters(5)
            f.qty:SetScript("OnTextChanged", Refresh)
            f.qty:SetScript("OnEnterPressed", function(self) self:ClearFocus() if not job then Start() end end)
            f.qty:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)

            local prev = f.qty
            for _, n in ipairs({ 20, 100, 200, "Max" }) do
                local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
                b:SetSize(n == "Max" and 42 or 38, 20)
                b:SetPoint("LEFT", prev, "RIGHT", prev == f.qty and 8 or 2, 0)
                b:SetText(tostring(n))
                b:SetScript("OnClick", function()
                    if n == "Max" then
                        local s = win.slot and SlotInfo(win.slot.index)
                        f.qty:SetText(tostring(s and MaxBuyable(s) or 0))
                    else
                        f.qty:SetText(tostring(n))
                    end
                end)
                prev = b
            end

            f.info = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            f.info:SetPoint("TOPLEFT", 12, -82)
            f.info:SetWidth(276)
            f.info:SetJustifyH("LEFT")
            f.info:SetSpacing(2)

            f.buy = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
            f.buy:SetSize(110, 22)
            f.buy:SetPoint("BOTTOMLEFT", 10, 10)
            f.buy:SetScript("OnClick", function()
                if job then Finish("- stopped") else Start() end
            end)
            f.status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            f.status:SetPoint("LEFT", f.buy, "RIGHT", 8, 0)
            f:SetScript("OnHide", function() if job then Finish("- stopped, window closed") end end)
            f:RegisterEvent("BAG_UPDATE_DELAYED")
            f:RegisterEvent("PLAYER_MONEY")
            f:SetScript("OnEvent", Refresh)
            win = f
            return f
        end

        function Bulk.Open(index)
            local s = SlotInfo(index)
            if not s then
                Print("That item can't be bulk bought (it costs something other than gold).")
                return
            end
            local f = win or Create()
            if job then Finish("- stopped") end
            f.slot = s
            local name = ColorName(s.id)
            if name:find("loading", 1, true) then name = GetMerchantItemInfo and GetMerchantItemInfo(index) or name end
            f.item:SetText(name)
            f:Show()
            if Qty() <= 0 then f.qty:SetText(tostring(max(20, s.stack))) end
            f.qty:SetFocus()
            f.qty:HighlightText()
            Refresh()
        end

        function Bulk.Hook()
            for i = 1, MERCHANT_ITEMS_PER_PAGE or 10 do
                local b = _G["MerchantItem" .. i .. "ItemButton"]
                if b and not b.fpBulk then
                    b.fpBulk = true
                    b:HookScript("OnClick", function(self, button)
                        if button == "LeftButton" and IsAltKeyDown() and (MerchantFrame.selectedTab or 1) == 1 then
                            local index = self:GetID()
                            if index and index > 0 then Bulk.Open(index) end
                        end
                    end)
                end
            end
        end
    end
    VendorUI.Bulk = Bulk

    ForeverPricesDebug.VendorUI = VendorUI
    function VendorUI.Refresh()
        pcall(UpdateBadges)
        pcall(UpdatePanel)
        pcall(Bulk.Hook)
    end

    function VendorUI.Setup()
        if MerchantFrame_UpdateMerchantInfo then hooksecurefunc("MerchantFrame_UpdateMerchantInfo", VendorUI.Refresh) end
        if MerchantFrame_UpdateBuybackInfo then hooksecurefunc("MerchantFrame_UpdateBuybackInfo", VendorUI.Refresh) end
    end
end

----------------------------------------------------------------------
-- AH frame buttons
----------------------------------------------------------------------
-- Keep the Auctions tab where you scrolled it. Blizzard jumps the list back to the top whenever your
-- auctions update (every sale). It clears the selection right before that, so the position is saved there
-- and put back after the list has refreshed.
local function KeepAuctionsScroll()
    local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
    local list = af and af.AllAuctionsList
    local box = list and list.ScrollBox
    if not box or list.fpScrollHooked or not box.GetDerivedScrollOffset or not box.ScrollToOffset then return end
    list.fpScrollHooked = true
    local saved
    hooksecurefunc(list, "SetSelectedEntry", function(_, rowData)
        if rowData == nil and DB.settings.keepScroll ~= false then
            local ok, off = pcall(box.GetDerivedScrollOffset, box)
            saved = ok and off or nil
        end
    end)
    hooksecurefunc(list, "Reset", function()
        local off = saved
        saved = nil
        if not off or off <= 0 or DB.settings.keepScroll == false then return end
        local function restore()
            local ok, range = pcall(box.GetDerivedScrollRange, box)
            if ok and range and range > 0 then pcall(box.ScrollToOffset, box, min(off, range), true) end
        end
        restore()
        C_Timer.After(0, restore) -- again once the new rows are laid out
    end)
end

-- Profit table beside the AH: the current search results (or everything scanned here), with the
-- other AH's price and the profit of buying here and selling there. Click a header to sort.
local ProfitTable = {}
do
    local win, rowsData = nil, {}
    local ROWS, ROW_H = 18, 18
    local sortKey, sortDesc, offset = "net", true, 0
    local source = "search" -- or "all"
    local pending
    local COLS = {
        { key = "name", label = "Item", w = 170, left = true },
        { key = "here", label = "Here", w = 72 },
        { key = "there", label = "Other AH", w = 80 },
        { key = "net", label = "Profit each", w = 78 },
        { key = "pct", label = "%", w = 42 },
        { key = "q", label = "Listed", w = 46 },
        { key = "vel", label = "Sells/day", w = 62 },
    }

    local function Build()
        wipe(rowsData)
        if not currentAH or currentAH == "BMAH" then return end
        local here = currentAH
        local there = (here == "Neutral") and "Faction" or "Neutral"
        local cut = CUT[there]
        local function add(id, price, q)
            if not id or not price or price <= 0 then return end
            local sb, usedTypical = SellRef(there, id)
            local eThere = Market(there).items[id]
            local r = { id = id, here = price, q = q or 0, name = NameOf(id) or ("item " .. id) }
            if sb then
                r.there, r.typ = sb, usedTypical
                r.net = sb * (1 - cut) - price
                r.pct = r.net / price
                r.odd = IsOutlier(id, min(price, sb), max(price, sb), (sb >= price) and eThere or Market(here).items[id])
                r.qThere = eThere and (eThere.qn or eThere.q)
            end
            local rate, nObs = Flow.Rate(there, id)
            if rate then r.vel, r.velN = rate * 24, nObs end
            rowsData[#rowsData + 1] = r
        end
        if source == "search" then
            for _, b in ipairs(C_AuctionHouse.GetBrowseResults() or {}) do
                if b.itemKey then add(b.itemKey.itemID, b.minPrice, b.totalQuantity) end
            end
        else
            for id, e in pairs(Market(here).items) do add(id, e.p, e.q) end
        end
        table.sort(rowsData, function(a, b)
            local x, y = a[sortKey], b[sortKey]
            if sortKey == "name" then x, y = x or "", y or "" else x, y = x or -math.huge, y or -math.huge end
            -- odd prices go to the bottom when sorting by profit
            if (sortKey == "net" or sortKey == "pct") and (a.odd ~= b.odd) then return not a.odd end
            if x == y then return (a.name or "") < (b.name or "") end
            if sortDesc then return x > y else return x < y end
        end)
    end

    local function Draw()
        if not win or not win:IsShown() then return end
        local there = (currentAH == "Neutral") and "Faction" or "Neutral"
        win.headers[3].text:SetText(there == "Faction" and "|cff40ff40Faction AH|r" or "|cffffff40Neutral AH|r")
        offset = max(0, min(offset, #rowsData - ROWS))
        for i = 1, ROWS do
            local row, r = win.rows[i], rowsData[offset + i]
            row.r = r
            if r then
                local c = row.cells
                c[1]:SetText(ColorName(r.id))
                c[2]:SetText(Money(r.here))
                c[3]:SetText(r.there and (Money(r.there) .. (r.typ and " |cff888888~|r" or "")) or "|cff666666-|r")
                if r.net then
                    local col = r.odd and "|cff888888" or (r.net > 0 and "|cff40ff40" or "|cffff6060")
                    c[4]:SetText(col .. (r.net >= 0 and "+" or "-") .. "|r" .. Money(math.abs(floor(r.net + 0.5))) .. (r.odd and " |cff888888?|r" or ""))
                    c[5]:SetText(format("%s%d%%|r", col, floor(r.pct * 100 + 0.5)))
                else
                    c[4]:SetText("|cff666666no price|r")
                    c[5]:SetText("")
                end
                c[6]:SetText(Num(r.q))
                c[7]:SetText(r.vel and (r.vel >= 10 and tostring(floor(r.vel + 0.5)) or format("%.1f", r.vel))
                    .. ((r.velN or 0) < 2 and "|cff888888?|r" or "") or "|cff666666-|r")
                row:Show()
            else
                row:Hide()
            end
        end
        local scanned = Market((currentAH == "Neutral") and "Faction" or "Neutral").scan
        win.info:SetText(format("%s items %s. Profit = buy here at the lowest, sell on the %s after its %d%% cut. Other AH prices: %s.",
            Num(#rowsData), source == "search" and "in this search" or "scanned on this AH", LABEL[there],
            floor(CUT[there] * 100 + 0.5), Ago(scanned)))
        for _, h in ipairs(win.headers) do
            local arrow = (h.key == sortKey) and (sortDesc and " v" or " ^") or ""
            h.text:SetText((h.key == "there" and h.text:GetText():gsub(" [v^]$", "") or h.label) .. arrow)
        end
        win.srcBtn:SetText(source == "search" and "Show: this search" or "Show: everything scanned")
    end

    function ProfitTable.Refresh()
        if not win or not win:IsShown() or pending then return end
        pending = true
        C_Timer.After(0.3, function()
            pending = nil
            local ok, err = pcall(function() Build() Draw() end)
            if not ok then Print("Profit table error: " .. tostring(err)) end
        end)
    end

    local function Create()
        local f = CreateFrame("Frame", "ForeverPricesProfitTable", AuctionHouseFrame, "BasicFrameTemplateWithInset")
        local width = 24
        for _, c in ipairs(COLS) do width = width + c.w end
        f:SetSize(width, 90 + ROWS * ROW_H)
        if Chart.dock then f:SetPoint("TOPLEFT", Chart.dock, "TOPRIGHT", 4, 0) else f:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 120, 0) end
        f:SetFrameStrata("HIGH")
        f:EnableMouse(true)
        f:SetMovable(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        local t = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        t:SetPoint("TOP", 0, -5)
        t:SetText("ForeverPrices - Profit table")

        f.srcBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        f.srcBtn:SetSize(170, 20)
        f.srcBtn:SetPoint("TOPLEFT", 10, -28)
        f.srcBtn:SetScript("OnClick", function()
            source = (source == "search") and "all" or "search"
            offset = 0
            ProfitTable.Refresh()
        end)
        f.info = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.info:SetPoint("TOPLEFT", f.srcBtn, "TOPRIGHT", 8, 2)
        f.info:SetPoint("RIGHT", -10, 0)
        f.info:SetJustifyH("LEFT")

        f.headers = {}
        local x = 12
        for i, c in ipairs(COLS) do
            local h = CreateFrame("Button", nil, f)
            h:SetSize(c.w, 18)
            h:SetPoint("TOPLEFT", x, -56)
            h.key, h.label = c.key, c.label
            h.text = h:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            h.text:SetAllPoints()
            h.text:SetJustifyH(c.left and "LEFT" or "RIGHT")
            h.text:SetText(c.label)
            h:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            h:SetScript("OnClick", function()
                if sortKey == c.key then sortDesc = not sortDesc
                else sortKey, sortDesc = c.key, c.key ~= "name" end
                offset = 0
                ProfitTable.Refresh()
            end)
            f.headers[i] = h
            x = x + c.w
        end

        f.rows = {}
        for i = 1, ROWS do
            local row = CreateFrame("Button", nil, f)
            row:SetSize(width - 24, ROW_H)
            row:SetPoint("TOPLEFT", 12, -76 - (i - 1) * ROW_H)
            row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            if i % 2 == 0 then
                local bg = row:CreateTexture(nil, "BACKGROUND")
                bg:SetAllPoints()
                bg:SetColorTexture(1, 1, 1, 0.04)
            end
            row.cells = {}
            local cx = 0
            for k, c in ipairs(COLS) do
                local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                fs:SetPoint("LEFT", cx + (c.left and 2 or 0), 0)
                fs:SetWidth(c.w - 4)
                fs:SetJustifyH(c.left and "LEFT" or "RIGHT")
                fs:SetWordWrap(false)
                row.cells[k] = fs
                cx = cx + c.w
            end
            row:SetScript("OnEnter", function(self)
                local r = self.r
                if not r then return end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetItemByID(r.id)
                GameTooltip:Show()
            end)
            row:SetScript("OnLeave", GameTooltip_Hide)
            row:SetScript("OnClick", function(self)
                local r = self.r
                if not r then return end
                if IsModifiedClick("CHATLINK") then
                    local _, link = GetItemInfo(r.id)
                    if link then ChatEdit_InsertLink(link) end
                    return
                end
                -- put the name in the AH search box; press Search (or Enter) to look it up
                local box = AuctionHouseFrame.SearchBar and AuctionHouseFrame.SearchBar.SearchBox
                if box then box:SetText(r.name) box:SetFocus() box:HighlightText(0, 0) end
            end)
            f.rows[i] = row
        end
        f:EnableMouseWheel(true)
        f:SetScript("OnMouseWheel", function(_, delta)
            offset = offset - delta * 3
            Draw()
        end)
        local hint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        hint:SetPoint("BOTTOMLEFT", 12, 8)
        hint:SetText("Click a row: put it in the search box. Shift-click: link. Scroll for more. ~ = typical price used (current looks like a spike), ? = odd price. Sells/day: other AH, estimated from your scans (? = only 1 scan so far).")
        hint:SetWidth(width - 24)
        hint:SetJustifyH("LEFT")
        f:SetScript("OnShow", function() ProfitTable.Refresh() end)
        f:Hide()
        win = f
        return f
    end

    function ProfitTable.Toggle()
        local f = win or Create()
        f:SetShown(not f:IsShown())
    end
    function ProfitTable.Hide() if win then win:Hide() end end
end

-- "Live" toggle next to the AH refresh buttons (Buy and Sell lists): refreshes the shown item's
-- listings every 1 or 2 seconds, with the same request the Refresh button sends.
local LiveMonitor = {}
do
    local toggles, ticker, last = {}, nil, 0

    local function Interval() return (DB.settings.liveInterval == 1) and 1 or 2 end
    local function IsOn() return DB.settings.live == true end

    -- the list on screen and the item it shows
    local function Current()
        local ah = AuctionHouseFrame
        if not (ah and ah:IsShown()) then return end
        local function on(f) return type(f) == "table" and f.IsShown and f:IsShown() end
        local cb = ah.CommoditiesBuyFrame
        if on(cb) and cb.ItemList and cb.ItemList.itemID then return "commodity", cb.ItemList.itemID end
        local ib = ah.ItemBuyFrame
        if on(ib) and ib.itemKey then return "item", ib.itemKey end
        local cs = ah.CommoditiesSellList
        if on(cs) and cs.itemID then return "commodity", cs.itemID end
        local is, isf = ah.ItemSellList, ah.ItemSellFrame
        if on(is) and type(isf) == "table" and isf.GetItem then
            local loc = isf:GetItem()
            if loc and C_Item.DoesItemExist(loc) then
                local key = C_AuctionHouse.GetItemKeyFromItem(loc)
                if key then return "item", key end
            end
        end
    end

    -- don't refresh while you're in the middle of buying or a scan is running
    local function Busy()
        local ah = AuctionHouseFrame
        if ah.BuyDialog and ah.BuyDialog:IsShown() then return true end
        if StaticPopup1 and StaticPopup1:IsShown() then return true end
        -- other requests while a full scan waits for the server can make it skip the scan (the wait is
        -- at most 20 s now); reading the data afterwards needs no quiet
        if scanState == "browsing" or scanState == "waiting" then return true end
        if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then return true end
    end

    local function Tick()
        if not IsOn() then return end
        local now = GetTime()
        if now - last < Interval() then return end
        local kind, key = Current()
        if not kind or Busy() then return end
        last = now
        scanInfo.liveAt = now
        if kind == "commodity" then
            C_AuctionHouse.RefreshCommoditySearchResults(key)
        else
            C_AuctionHouse.RefreshItemSearchResults(key)
        end
    end

    local function Paint()
        for _, t in ipairs(toggles) do
            t:SetChecked(IsOn())
            t.label:SetText(IsOn() and format("|cff40ff40Live %ds|r", Interval()) or "|cffaaaaaaLive|r")
        end
    end

    local function Attach(list)
        local rf = list and list.RefreshFrame
        if not rf or rf.fpLive then return end
        local cb = CreateFrame("CheckButton", nil, rf, "UICheckButtonTemplate")
        cb:SetSize(20, 20)
        cb:SetPoint("LEFT", rf, "LEFT", 0, 0) -- left end of the row; "N available" sits on the right
        cb.label = cb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        cb.label:SetPoint("LEFT", cb, "RIGHT", 0, 0)
        cb:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        cb:SetScript("OnClick", function(self, button)
            if button == "RightButton" then
                DB.settings.liveInterval = (Interval() == 2) and 1 or 2
                self:SetChecked(IsOn()) -- right-click doesn't toggle
            else
                DB.settings.live = self:GetChecked() and true or false
                last = 0
            end
            Paint()
        end)
        cb:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Monitor live")
            GameTooltip:AddLine(format("Refreshes this item's listings every %d second%s while it's on.", Interval(), Interval() == 1 and "" or "s"), 1, 1, 1, true)
            GameTooltip:AddLine("Pauses while you buy something, and for the few seconds a scan asks the server for data.", 0.7, 0.7, 0.7, true)
            GameTooltip:AddLine("Right-click: switch between 1 and 2 seconds", 0.6, 0.6, 0.6)
            GameTooltip:AddLine("Tap Alt on the Sell tab: turn it on/off", 0.6, 0.6, 0.6)
            GameTooltip:Show()
        end)
        cb:SetScript("OnLeave", GameTooltip_Hide)
        rf.fpLive = cb
        toggles[#toggles + 1] = cb
    end

    -- what Live is refreshing right now (nil when it's off or there's no list on screen)
    Flip.LiveWatching = function() if IsOn() then return Current() end end

    function LiveMonitor.Toggle()
        DB.settings.live = not IsOn()
        last = 0
        Paint()
        Print(IsOn() and format("Live on (every %ds).", Interval()) or "Live off.")
    end

    -- Tapping Alt on the Sell tab toggles Live. A tap = press and release within half a second
    -- with no mouse click in between, so Alt-clicking things doesn't flip it.
    local altDown, altClicked
    local function OnSellTab()
        local ah = AuctionHouseFrame
        return ah and ah:IsShown() and ((ah.CommoditiesSellFrame and ah.CommoditiesSellFrame:IsShown())
            or (ah.ItemSellFrame and ah.ItemSellFrame:IsShown()))
    end
    local keys = CreateFrame("Frame")
    keys:RegisterEvent("MODIFIER_STATE_CHANGED")
    keys:RegisterEvent("GLOBAL_MOUSE_DOWN")
    keys:SetScript("OnEvent", function(_, event, key, state)
        if event == "GLOBAL_MOUSE_DOWN" then
            if altDown then altClicked = true end
            return
        end
        if key ~= "LALT" and key ~= "RALT" then return end
        if state == 1 then
            altDown, altClicked = GetTime(), false
        elseif altDown then
            local quick = GetTime() - altDown < 0.5
            local clicked = altClicked
            altDown = nil
            if quick and not clicked and OnSellTab() and DB.settings.liveAltKey ~= false then LiveMonitor.Toggle() end
        end
    end)

    function LiveMonitor.Setup()
        local ah = AuctionHouseFrame
        if not ah then return end
        if ah.CommoditiesBuyFrame then Attach(ah.CommoditiesBuyFrame.ItemList) end
        if ah.ItemBuyFrame then Attach(ah.ItemBuyFrame.ItemList) end
        Attach(ah.CommoditiesSellList)
        Attach(ah.ItemSellList)
        Paint()
        if not ticker then ticker = C_Timer.NewTicker(0.25, function() pcall(Tick) end) end
    end
end

-- Bulk buy at the AH: "buy N, never above X each". Buying is click-restricted by the game (one
-- purchase per click or key press, for every addon), so each click buys the next cheapest listing.
local AHBulk = {}
do
    local win
    local job = { want = 0, got = 0, max = 0, pending = {}, spent = 0 }

    local function View()
        local ah = AuctionHouseFrame
        if not (ah and ah:IsShown()) then return end
        if ah.ItemBuyFrame and ah.ItemBuyFrame:IsShown() and ah.ItemBuyFrame.itemKey then
            return "item", ah.ItemBuyFrame.itemKey
        end
        local cb = ah.CommoditiesBuyFrame
        if cb and cb:IsShown() and cb.ItemList and cb.ItemList.itemID then return "commodity", cb.ItemList.itemID end
    end

    local function PerItem(id)
        local maxStack = select(8, GetItemInfo(id))
        return maxStack == nil or maxStack <= 1
    end

    -- listings you could buy now at or under the max price, cheapest first
    local function Candidates(itemKey)
        local list, now = {}, GetTime()
        local perItem = PerItem(itemKey.itemID)
        for i = 1, C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0 do
            local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
            if r and r.auctionID and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem
                and not (job.pending[r.auctionID] and now - job.pending[r.auctionID].t < 4) then
                local q = perItem and 1 or (r.quantity or 1) -- one purchase gets one item, or the whole stack
                local each = r.buyoutAmount / q
                -- a grouped row of an item that can't stack is that many separate auctions
                local times = perItem and (r.quantity or 1) or 1
                if each <= job.max then list[#list + 1] = { r = r, q = q, each = each, times = times } end
            end
        end
        table.sort(list, function(a, b) return a.each < b.each end)
        return list
    end

    local function Refresh()
        if not win or not win:IsShown() then return end
        local kind, key = View()
        job.want = tonumber(win.qty:GetText()) or 0
        job.max = (tonumber(win.g:GetText()) or 0) * 10000 + (tonumber(win.s:GetText()) or 0) * 100 + (tonumber(win.c:GetText()) or 0)
        -- "Max each" left empty: no limit, just the cheapest each time
        job.noCap = (win.g:GetText() == "" and win.s:GetText() == "" and win.c:GetText() == "")
        if job.noCap then job.max = math.huge end
        local capText = job.noCap and "No max - cheapest first" or ("At or under " .. Money(job.max) .. " each")
        local L = {}
        if not kind then
            win.info:SetText("|cff888888Open an item's listings (click it in the Buy list) to bulk buy it.|r")
            win.buy:Disable()
            return
        end
        local id = (kind == "item") and key.itemID or key
        if job.id ~= id then job.id, job.got, job.spent = id, 0, 0 wipe(job.pending) end
        if job.max <= 0 or job.want <= 0 then
            win.info:SetText(ColorName(id) .. "\n|cff888888Enter how many (and, if you like, the most you'll pay each).|r")
            win.buy:Disable()
            win.buy:SetText("Buy next")
            return
        end
        if kind == "commodity" then
            -- the game buys commodities in one go: fill the quantity box with what's listed at or under the max
            local avail, cost = 0, 0
            for i = 1, C_AuctionHouse.GetNumCommoditySearchResults(id) or 0 do
                local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
                if r and r.unitPrice and r.unitPrice <= job.max then
                    local q = (r.quantity or 0) - (r.numOwnerItems or 0)
                    local take = max(0, min(q, job.want - avail))
                    avail, cost = avail + take, cost + take * r.unitPrice
                end
            end
            L[#L + 1] = ColorName(id)
            L[#L + 1] = format("%s: %s listed%s", capText, Num(avail), avail < job.want and " (not enough for all)" or "")
            if avail > 0 then L[#L + 1] = format("%s for %s (%s each on average)", Num(avail), Money(cost), Money(floor(cost / avail + 0.5))) end
            win.buy.commodityQty = avail
            -- bought here in two clicks of this button (or two presses of a key bound to /click
            -- ForeverPricesAHBulkBuy), no game dialog: the price, then the purchase - the game wants one
            -- click or key press for each step, from every addon
            local sn = AHBulk.snipe
            if sn and sn.id == id and sn.phase == "quote" then
                win.buy:SetText("Getting the price...")
                win.buy:Disable()
            elseif sn and sn.id == id and sn.phase == "ready" then
                L[#L + 1] = format("|cff40ff40Price held: %s for %s (%s each) - click again to buy.|r", Num(sn.qty), Money(sn.total), Money(floor(sn.unit + 0.5)))
                win.buy:SetText(format("Buy %s for %s", Num(sn.qty), Money(sn.total)))
                win.buy:SetEnabled(sn.total <= GetMoney())
            elseif sn and sn.id == id and sn.phase == "buying" then
                win.buy:SetText("Buying...")
                win.buy:Disable()
            else
                win.buy:SetText(avail > 0 and format("Price %s (then buy)", Num(avail)) or (job.noCap and "Nothing listed" or "Nothing that cheap"))
                win.buy:SetEnabled(avail > 0)
            end
            win.info:SetText(table.concat(L, "\n"))
            return
        end
        win.buy.commodityQty = nil
        local list = Candidates(key)
        local left = max(0, job.want - job.got)
        local fits, cost, listings = 0, 0, 0
        for _, c in ipairs(list) do
            listings = listings + c.times
            for _ = 1, c.times do
                if fits < left then fits, cost = fits + c.q, cost + c.r.buyoutAmount end
            end
        end
        local qj = Queue.JobFor(id)
        if qj then
            job.got, job.spent = qj.got, qj.spent
        end
        L[#L + 1] = ColorName(id)
        L[#L + 1] = format("Bought %d of %d (%s spent)%s", job.got, job.want, Money(job.spent), qj and " |cff33ccff- in the queue|r" or "")
        if left > 0 then
            L[#L + 1] = format("%s: %d listing%s%s", capText, listings, listings == 1 and "" or "s",
                fits > 0 and format(", the next %d cost %s", min(fits, left), Money(cost)) or "")
        end
        local nxt = list[1]
        if left <= 0 then
            win.buy:SetText("Done")
            win.buy:Disable()
        elseif not nxt then
            win.buy:SetText((job.noCap and "Nothing listed" or "Nothing that cheap"))
            win.buy:Disable()
        elseif nxt.r.buyoutAmount > GetMoney() then
            win.buy:SetText("Not enough gold")
            win.buy:Disable()
        elseif qj then
            win.buy:SetText(format("Next: %s (%d left)", Money(nxt.r.buyoutAmount), left))
            win.buy:Enable()
        else
            win.buy:SetText(format("Queue %d, buy first: %s", left, Money(nxt.r.buyoutAmount)))
            win.buy:Enable()
        end
        win.info:SetText(table.concat(L, "\n"))
    end
    AHBulk.Refresh = Refresh

    local function Click()
        local kind, key = View()
        if kind == "commodity" then
            local id = key
            local sn = AHBulk.snipe
            if sn and sn.id == id and sn.phase == "ready" then
                -- second click: buy at the price the game quoted
                if sn.total > GetMoney() then Print("Not enough gold for that.") return end
                sn.phase = "buying"
                C_AuctionHouse.ConfirmCommoditiesPurchase(id, sn.qty)
                Refresh()
                return
            end
            if sn and sn.phase ~= "ready" and GetTime() - (sn.at or 0) < 5 then return end -- still waiting for the game
            -- first click: ask the game for the price of what's listed at or under your max
            local qty = win.buy.commodityQty
            if not qty or qty <= 0 then return end
            AHBulk.snipe = { id = id, qty = qty, max = job.max, phase = "quote", at = GetTime() }
            C_AuctionHouse.StartCommoditiesPurchase(id, qty)
            Refresh()
            return
        end
        if kind ~= "item" or job.got >= job.want then return end
        -- into the queue; this click already buys the first one, the rest go one per click/key/wheel tick
        local qj = Queue.AddBuy(key, job.want - job.got, job.max)
        local did = Queue.Step()
        if qj and did == "buy" and job.want - job.got > 1 then
            Print(format("Bulk buy queued: %d %s. Scroll the mouse wheel over the game world (or click Next step) - one purchase per tick.",
                job.want - job.got, NameOf(key.itemID) or "?"))
        end
        Refresh()
    end

    -- the game confirms each purchase; only then does it count
    function AHBulk.Completed(auctionID)
        local p = job.pending[auctionID]
        if not p then return end
        job.pending[auctionID] = nil
        job.got, job.spent = job.got + p.q, job.spent + p.cost
        if job.got >= job.want then Print(format("Bulk buy done: %d bought for %s.", job.got, Money(job.spent))) end
        Refresh()
    end

    local function Box(parent, w, x, label)
        local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
        eb:SetSize(w, 18)
        eb:SetPoint("LEFT", x, 0)
        eb:SetAutoFocus(false)
        eb:SetNumeric(true)
        eb:SetScript("OnTextChanged", function() Refresh() end)
        eb:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
        if label then
            local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetPoint("LEFT", eb, "RIGHT", 2, 0)
            fs:SetText(label)
        end
        return eb
    end

    local function Create()
        local f = CreateFrame("Frame", "ForeverPricesAHBulk", AuctionHouseFrame, "BasicFrameTemplateWithInset")
        f:SetSize(400, 132)
        f:SetPoint("TOPLEFT", AuctionHouseFrame, "BOTTOMLEFT", 0, -4)
        f:SetFrameStrata("DIALOG")
        f:EnableMouse(true)
        f:SetMovable(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        local t = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        t:SetPoint("TOP", 0, -5)
        t:SetText("Bulk buy")
        local row = CreateFrame("Frame", nil, f)
        row:SetSize(380, 22)
        row:SetPoint("TOPLEFT", 12, -28)
        local l1 = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        l1:SetPoint("LEFT", 0, 0)
        l1:SetText("How many:")
        f.qty = Box(row, 46, 62)
        local l2 = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        l2:SetPoint("LEFT", 128, 0)
        l2:SetText("Max each:")
        f.g = Box(row, 34, 190, "g")
        f.s = Box(row, 24, 240, "s")
        f.c = Box(row, 24, 282, "c")
        f.info = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        f.info:SetPoint("TOPLEFT", 14, -56)
        f.info:SetWidth(372)
        f.info:SetJustifyH("LEFT")
        f.info:SetSpacing(2)
        f.buy = CreateFrame("Button", "ForeverPricesAHBulkBuy", f, "UIPanelButtonTemplate")
        f.buy:SetSize(230, 22)
        f.buy:SetPoint("BOTTOMLEFT", 10, 10)
        f.buy:SetScript("OnClick", Click)
        local reset = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        reset:SetSize(60, 22)
        reset:SetPoint("LEFT", f.buy, "RIGHT", 6, 0)
        reset:SetText("Reset")
        reset:SetScript("OnClick", function()
            local qj = job.id and Queue.JobFor(job.id)
            if qj then qj.want = qj.got end -- stops it; the queue drops finished jobs
            job.got, job.spent = 0, 0 wipe(job.pending) Refresh()
        end)
        local hint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        hint:SetPoint("LEFT", reset, "RIGHT", 6, 0)
        hint:SetWidth(90)
        hint:SetJustifyH("LEFT")
        hint:SetText("then wheel or key")
        f.buy:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Bulk buy")
            GameTooltip:AddLine("Puts the purchase in the queue and buys the first one now. The queue then buys the cheapest listing at or under your max price, one per mouse-wheel tick, key press or click (the game allows one purchase per click for every addon), until you have as many as you asked for. Your own auctions are skipped.", 1, 1, 1, true)
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine("Mouse wheel: scroll over the game world while the queue has work. Or bind a key to the macro  /click ForeverPricesQueueStep", 0.6, 0.9, 1, true)
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine("Commodities (leather, cloth, herbs...): two clicks here, no game dialog - the first gets the price of what's listed at or under your max (yours skipped), the second buys. If the cheap ones went first, nothing is bought. Fastest: a key bound to  /click ForeverPricesAHBulkBuy  - press it twice.", 0.6, 0.9, 1, true)
            GameTooltip:Show()
        end)
        f.buy:SetScript("OnLeave", GameTooltip_Hide)
        f:Hide()
        win = f
        -- its X: closed for this item (it came straight back every 0.3 s) - another item, or the AH opened
        -- again, shows it again
        local function ViewKey()
            local kind, key = View()
            if not kind then return nil end
            return kind == "commodity" and ("c" .. tostring(key)) or ("i" .. tostring(type(key) == "table" and key.itemID or key))
        end
        if type(f.CloseButton) == "table" and f.CloseButton.HookScript then
            f.CloseButton:HookScript("OnClick", function() f.closedFor = ViewKey() end)
        end
        f.CloseFor = function() f.closedFor = ViewKey() f:Hide() end -- (the same, for the test harness)
        AuctionHouseFrame:HookScript("OnHide", function() f.closedFor = nil end)
        AHTicker(0.3, "Bulk buy box", function()
            local kind = View()
            local vk = kind and ViewKey()
            if f.closedFor and vk ~= f.closedFor then f.closedFor = nil end
            if kind and DB.settings.ahBulk ~= false and not f.closedFor then
                if not f:IsShown() then f:Show() end
                Refresh()
            elseif f:IsShown() then
                f:Hide()
            end
        end)
    end
    AHBulk.Setup = function() if not win then Create() end end

    -- the game's answers to a commodity purchase started here
    local snipeEv = CreateFrame("Frame")
    for _, ev in ipairs({ "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED",
        "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_CLOSED" }) do pcall(snipeEv.RegisterEvent, snipeEv, ev) end
    snipeEv:SetScript("OnEvent", function(_, event, unitPrice, totalPrice)
        local sn = AHBulk.snipe
        if not sn then return end
        if event == "COMMODITY_PRICE_UPDATED" and sn.phase == "quote" then
            -- the cheap ones went before the price came back: above your max - let it go
            if sn.max and sn.max < math.huge and (unitPrice or 0) > sn.max then
                pcall(C_AuctionHouse.CancelCommoditiesPurchase)
                AHBulk.snipe = nil
                Print(format("%s: the cheap ones were bought first - now %s each, over your max %s. Nothing bought.", NameOf(sn.id), Money(unitPrice or 0), Money(sn.max)))
            else
                sn.phase, sn.unit, sn.total, sn.at = "ready", unitPrice or 0, totalPrice or 0, GetTime()
                -- not bought within 10 s: let the price go (the game holds it only briefly)
                C_Timer.After(10, function()
                    if AHBulk.snipe == sn and sn.phase == "ready" then
                        pcall(C_AuctionHouse.CancelCommoditiesPurchase)
                        AHBulk.snipe = nil
                        if win and win:IsShown() then Refresh() end
                    end
                end)
            end
        elseif event == "COMMODITY_PRICE_UNAVAILABLE" or event == "COMMODITY_PURCHASE_FAILED" or event == "AUCTION_HOUSE_CLOSED" then
            if event == "COMMODITY_PURCHASE_FAILED" then Print(format("%s: the purchase failed (gone already?).", NameOf(sn.id))) end
            if event == "COMMODITY_PRICE_UNAVAILABLE" then Print(format("%s: no price - nothing left at that price.", NameOf(sn.id))) end
            AHBulk.snipe = nil
        elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
            AHBulk.snipe = nil
        end
        if win and win:IsShown() then Refresh() end
    end)
    BulkCompleted = function(auctionID)
        AHBulk.Completed(auctionID)
        if Queue.Completed then Queue.Completed(auctionID) end
    end
end

----------------------------------------------------------------------
-- Queue: line up bulk buys and cancels, then work through them. The game allows ONE purchase or
-- cancel per click or key press (for every addon), so each step is one click on "Next", one key
-- (/click ForeverPricesQueueStep) or one mouse-wheel tick: while the queue has work and the AH is
-- open, the wheel steps through it (scroll over the game world or an empty part of the screen;
-- over a list the list scrolls instead). The wheel goes back to normal when the queue is empty.
----------------------------------------------------------------------
do
    local jobs, pending, gone = {}, {}, {} -- pending purchases (auctionID -> job info), cancels sent
    local panel

    local function PerItem(id)
        local maxStack = select(8, GetItemInfo(id))
        return maxStack == nil or maxStack <= 1
    end

    local function PendingQty(job)
        local n, now = 0, GetTime()
        for aid, p in pairs(pending) do
            if p.job == job then
                if now - p.t > 10 then pending[aid] = nil else n = n + p.q end
            end
        end
        return n
    end

    local function BuyCandidates(job)
        local list, now = {}, GetTime()
        local perItem = PerItem(job.id)
        for i = 1, C_AuctionHouse.GetNumItemSearchResults(job.key) or 0 do
            local r = C_AuctionHouse.GetItemSearchResultInfo(job.key, i)
            if r and r.auctionID and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem
                and not (pending[r.auctionID] and now - pending[r.auctionID].t < 10) then
                local q = perItem and 1 or (r.quantity or 1)
                if r.buyoutAmount / q <= job.max then list[#list + 1] = { r = r, q = q, each = r.buyoutAmount / q } end
            end
        end
        table.sort(list, function(a, b) return a.each < b.each end)
        return list
    end

    local function CancelLeft(job)
        local list, now = {}, GetTime()
        local soldStatus = Enum.AuctionStatus and Enum.AuctionStatus.Sold
        local still = {}
        for i = 1, C_AuctionHouse.GetNumOwnedAuctions() or 0 do
            local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
            if a and a.auctionID and a.status ~= soldStatus then still[a.auctionID] = true end
        end
        for _, aid in ipairs(job.ids) do
            if still[aid] and not (gone[aid] and now - gone[aid] < 6)
                and (not C_AuctionHouse.CanCancelAuction or C_AuctionHouse.CanCancelAuction(aid)) then
                list[#list + 1] = aid
            end
        end
        return list
    end

    local function Done(job)
        if job.kind == "buy" then return job.got + PendingQty(job) >= job.want end
        return #CancelLeft(job) == 0
    end

    local function JobText(i, job)
        if job.kind == "buy" then
            return format("%d. Buy %s: %d of %d%s%s", i, ColorName(job.id), job.got, job.want,
                job.max < math.huge and (" at most " .. Money(job.max) .. " each") or "", job.note and (" |cff888888" .. job.note .. "|r") or "")
        end
        return format("%d. %s: %d left", i, job.label, #CancelLeft(job))
    end

    local function UpdateBinding()
        if not panel then return end
        if InCombatLockdown and InCombatLockdown() then return end
        local on = #jobs > 0 and AuctionHouseFrame and AuctionHouseFrame:IsShown() and DB.settings.queueWheel ~= false
        if on and not panel.bound then
            SetOverrideBindingClick(panel, true, "MOUSEWHEELUP", "ForeverPricesQueueStep")
            SetOverrideBindingClick(panel, true, "MOUSEWHEELDOWN", "ForeverPricesQueueStep")
            panel.bound = true
        elseif not on and panel.bound then
            ClearOverrideBindings(panel)
            panel.bound = nil
        end
    end

    local function Refresh()
        if not panel then return end
        for i = #jobs, 1, -1 do
            if Done(jobs[i]) and not (jobs[i].kind == "buy" and PendingQty(jobs[i]) > 0) then
                local j = table.remove(jobs, i)
                if j.kind == "buy" then Print(format("Queue: bought %d %s for %s.", j.got, NameOf(j.id) or "?", Money(j.spent))) end
            end
        end
        if #jobs == 0 then
            panel:Hide()
            UpdateBinding()
            return
        end
        local L = {}
        for i = 1, min(5, #jobs) do L[#L + 1] = JobText(i, jobs[i]) end
        if #jobs > 5 then L[#L + 1] = format("|cff888888... and %d more|r", #jobs - 5) end
        panel.list:SetText(table.concat(L, "\n"))
        panel.title:SetText(format("Queue (%d)", #jobs))
        panel.step:SetText(DB.settings.queueWheel ~= false and "Next step (or scroll)" or "Next step")
        panel:Show()
        UpdateBinding()
    end
    Queue.Refresh = Refresh

    -- one action for the first job that has something to do; returns what it did
    function Queue.Step()
        if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then return false end
        for _, job in ipairs(jobs) do
            if job.kind == "cancel" then
                local aid = CancelLeft(job)[1]
                if aid then
                    gone[aid] = GetTime()
                    C_AuctionHouse.CancelAuction(aid)
                    Refresh()
                    return "cancel"
                end
            elseif job.kind == "buy" and job.got + PendingQty(job) < job.want then
                local list = BuyCandidates(job)
                local c = list[1]
                if not c then
                    if (C_AuctionHouse.GetNumItemSearchResults(job.key) or 0) == 0 and C_AuctionHouse.SendSearchQuery then
                        -- its listings aren't loaded (you're looking at another item): ask for them
                        pcall(C_AuctionHouse.SendSearchQuery, job.key, {}, true)
                        job.note = "loading listings..."
                        Refresh()
                        return "search"
                    end
                    job.note = "nothing at or under your max right now"
                elseif c.q > job.want - job.got - PendingQty(job) and not PerItem(job.id) then
                    job.note = "the next listing is a bigger stack than you still want"
                elseif c.r.buyoutAmount > GetMoney() then
                    job.note = "not enough gold for the next one"
                else
                    job.note = nil
                    pending[c.r.auctionID] = { t = GetTime(), q = c.q, cost = c.r.buyoutAmount, job = job }
                    C_AuctionHouse.PlaceBid(c.r.auctionID, c.r.buyoutAmount)
                    Refresh()
                    return "buy"
                end
            end
        end
        Refresh()
        return false
    end

    -- a purchase went through
    function Queue.Completed(auctionID)
        local p = pending[auctionID]
        if not p then return end
        pending[auctionID] = nil
        p.job.got, p.job.spent = p.job.got + p.q, p.job.spent + p.cost
        Refresh()
    end

    local function Create()
        local f = CreateFrame("Frame", "ForeverPricesQueue", AuctionHouseFrame, "BasicFrameTemplateWithInset")
        f:SetSize(330, 150)
        f:SetPoint("TOPRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", 0, -4)
        f:SetFrameStrata("DIALOG")
        f:EnableMouse(true)
        f:SetMovable(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        f.title:SetPoint("TOP", 0, -5)
        f.list = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        f.list:SetPoint("TOPLEFT", 12, -30)
        f.list:SetWidth(306)
        f.list:SetJustifyH("LEFT")
        f.list:SetSpacing(2)
        -- X stops the queue: its jobs are dropped (a hidden queue would keep buying through the wheel)
        if type(f.CloseButton) == "table" then
            f.CloseButton:SetScript("OnClick", function()
                local n = #jobs
                wipe(jobs)
                f:Hide()
                UpdateBinding()
                if n > 0 then Print(format("Queue stopped: %d job%s dropped.", n, n == 1 and "" or "s")) end
            end)
        end
        f.step = CreateFrame("Button", "ForeverPricesQueueStep", f, "UIPanelButtonTemplate")
        f.step:SetSize(160, 22)
        f.step:SetPoint("BOTTOMLEFT", 10, 10)
        f.step:SetScript("OnClick", function() Queue.Step() end)
        f.step:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Next step")
            GameTooltip:AddLine("Does one purchase or one cancel from the queue. The game allows one per click, key press or mouse-wheel tick for every addon, so that's the fastest way through.", 1, 1, 1, true)
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine("Mouse wheel: scroll over the game world (not over a list) - each tick is one step. Or bind a key to a macro:  /click ForeverPricesQueueStep", 0.6, 0.9, 1, true)
            GameTooltip:Show()
        end)
        f.step:SetScript("OnLeave", GameTooltip_Hide)
        local clear = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        clear:SetSize(56, 22)
        clear:SetPoint("LEFT", f.step, "RIGHT", 4, 0)
        clear:SetText("Clear")
        clear:SetScript("OnClick", function() wipe(jobs) Refresh() end)
        local wheel = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
        wheel:SetSize(22, 22)
        wheel:SetPoint("LEFT", clear, "RIGHT", 4, 0)
        wheel:SetChecked(DB.settings.queueWheel ~= false)
        wheel:SetScript("OnClick", function(self)
            DB.settings.queueWheel = self:GetChecked() and true or false
            Refresh()
        end)
        local wl = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        wl:SetPoint("LEFT", wheel, "RIGHT", 0, 0)
        wl:SetText("Wheel")
        f:Hide()
        panel = f
        AHTicker(0.3, "Queue", function() if #jobs > 0 then Refresh() end end)
    end

    function Queue.Setup() if not panel then Create() end end

    -- add a bulk buy of the item whose listings are open (item auctions; commodities buy in one go anyway)
    function Queue.AddBuy(itemKey, want, maxEach)
        Queue.Setup()
        for _, j in ipairs(jobs) do
            if j.kind == "buy" and j.id == itemKey.itemID then
                j.want, j.max = j.got + want, maxEach -- same item again: update it
                Refresh()
                return j
            end
        end
        local j = { kind = "buy", key = itemKey, id = itemKey.itemID, want = want, max = maxEach, got = 0, spent = 0 }
        jobs[#jobs + 1] = j
        Refresh()
        return j
    end

    -- add cancels: a fixed list of your auctions, taken when you click (new postings aren't added)
    function Queue.AddCancel(label, ids)
        Queue.Setup()
        local queued = {}
        for _, j in ipairs(jobs) do
            if j.kind == "cancel" then for _, aid in ipairs(j.ids) do queued[aid] = true end end
        end
        local fresh = {}
        for _, aid in ipairs(ids) do if not queued[aid] then fresh[#fresh + 1] = aid end end
        ids = fresh
        if #ids == 0 then return end
        local j = { kind = "cancel", label = label, ids = ids }
        jobs[#jobs + 1] = j
        Refresh()
        return j
    end

    function Queue.Count() return #jobs end
    function Queue.JobFor(id)
        for _, j in ipairs(jobs) do if j.kind == "buy" and j.id == id then return j end end
    end
    function Queue.Closed()
        wipe(jobs) -- the queued auctions belong to this AH
        wipe(pending)
        if panel then panel:Hide() end
        if panel and panel.bound and not (InCombatLockdown and InCombatLockdown()) then
            ClearOverrideBindings(panel)
            panel.bound = nil
        end
    end
end

local function SetupAHUI()
    KeepAuctionsScroll()
    pcall(AHBulk.Setup)
    pcall(LiveMonitor.Setup)
    pcall(Queue.Setup)
    if ahUI.scan or not AuctionHouseFrame then return end
    local scan = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    scan:SetSize(110, 22)
    scan:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 4, -30)
    scan:SetText("FP Full Scan")
    scan:SetScript("OnClick", StartFullScan)

    local quick = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    quick:SetSize(110, 22)
    quick:SetPoint("TOPLEFT", scan, "BOTTOMLEFT", 0, -4)
    quick:SetText("FP Quick Scan")
    quick:SetScript("OnClick", StartQuickScan)

    -- (Price Gaps, Vendor Flips, Farm and Favorites buttons taken off: the deals window's tabs, the
    -- minimap command panel and /fp still open them)
    local tbl = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    tbl:SetSize(110, 22)
    tbl:SetPoint("TOPLEFT", quick, "BOTTOMLEFT", 0, -4)
    tbl:SetText("FP Profit Table")
    tbl:SetScript("OnClick", ProfitTable.Toggle)
    pcall(Chart.HookAuctionsTab)
    pcall(Chart.SetupFavTab)
    pcall(Flip.TopTabSetup)

    local topBtn = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    topBtn:SetSize(110, 22)
    topBtn:SetPoint("TOPLEFT", tbl, "BOTTOMLEFT", 0, -4)
    topBtn:SetText("FP Top Sellers")
    -- (opens on the tab named for the other AH: what to buy here and take there)
    topBtn:SetScript("OnClick", function() ShowWindow(currentAH == "Neutral" and "topN" or "topF") end)
    topBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Top sellers")
        GameTooltip:AddLine("What sells most, and what to flip. Top: Faction - things to buy on the Neutral AH and sell on the Faction AH. Top: Neutral - the other way round.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    topBtn:SetScript("OnLeave", GameTooltip_Hide)

    local syncBtn = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    syncBtn:SetSize(110, 22)
    syncBtn:SetPoint("TOPLEFT", topBtn, "BOTTOMLEFT", 0, -4)
    syncBtn:SetText("FP Sync now")
    syncBtn:SetScript("OnClick", function() SlashCmdList.FOREVERPRICES("sync now") end)
    syncBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Sync now")
        GameTooltip:AddLine("Saves your data (a quick UI reload) so the sync companion uploads it right away. Your other PC gets it at its next login or /reload.", 1, 1, 1, true)
        if not Sync.self then GameTooltip:AddLine("Not set up on this PC: run companion\\Setup-Sync.bat in the addon's folder (with WoW closed).", 1, 0.5, 0.5, true) end
        GameTooltip:Show()
    end)
    syncBtn:SetScript("OnLeave", GameTooltip_Hide)
    -- only where the sync companion is set up (a friend's copy has none: no button pointing at it)
    if not Sync.self then syncBtn:Hide() end

    -- what your flips made (bought, then sold)
    local flipBtn = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    flipBtn:SetSize(110, 22)
    flipBtn:SetPoint("TOPLEFT", syncBtn, "BOTTOMRIGHT", 4, 0)
    flipBtn:SetText("FP Flip profit")
    flipBtn:SetScript("OnClick", function() ShowWindow("flipped") end)
    flipBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Flip profit")
        GameTooltip:AddLine("How much you made from things you bought and then sold - on an AH or to a vendor. Today, the last 7 days and all, per item.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    flipBtn:SetScript("OnLeave", GameTooltip_Hide)

    -- share your data with another player who has ForeverPrices
    local shareBtn = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    shareBtn:SetSize(110, 22)
    shareBtn:SetPoint("TOPLEFT", flipBtn, "BOTTOMLEFT", 0, -4)
    shareBtn:SetText("FP Share data")
    shareBtn:SetScript("OnClick", function() if PriceHist.Share then PriceHist.Share.Ask() end end)
    shareBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Share data")
        GameTooltip:AddLine("Send your prices, sales and farming data to another player who has ForeverPrices. They get a prompt to accept. It fills in what they're missing; nothing newer of theirs is replaced.", 1, 1, 1, true)
        GameTooltip:AddLine("Prices only go to players on your ruleset (other rulesets have other auction houses).", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    shareBtn:SetScript("OnLeave", GameTooltip_Hide)

    -- Simple mode: plain, short tooltips and panels; the Profit Table and Flip calculator hidden
    local simpleBtn = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    simpleBtn:SetSize(110, 22)
    simpleBtn:SetPoint("TOPLEFT", syncBtn, "BOTTOMLEFT", 0, -4)
    function ahUI.ApplySimple()
        local on = PriceHist.Simple()
        simpleBtn:SetText(on and "Simple mode: ON" or "Simple mode: OFF")
        tbl:SetShown(not on)
        topBtn:ClearAllPoints()
        topBtn:SetPoint("TOPLEFT", on and quick or tbl, "BOTTOMLEFT", 0, -4)
        if on and ProfitTable.Hide then ProfitTable.Hide() end
    end
    simpleBtn:SetScript("OnClick", function()
        DB.settings.simple = not PriceHist.Simple()
        ahUI.ApplySimple()
        Print(PriceHist.Simple() and "Simple mode is ON: short, plain tooltips and panels. Hold Shift to see everything."
            or "Simple mode is OFF: all the details are shown.")
    end)
    simpleBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Simple mode")
        GameTooltip:AddLine("ON: short, plain tooltips and panels. Some advanced tools are hidden (Profit Table, Flip calculator).", 1, 1, 1, true)
        GameTooltip:AddLine("Hold Shift over an item or the Sell calculator to see everything anyway.", 1, 1, 1, true)
        GameTooltip:AddLine("Click to switch it ON or OFF.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    simpleBtn:SetScript("OnLeave", GameTooltip_Hide)
    ahUI.ApplySimple()

    local label = AuctionHouseFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("TOPLEFT", simpleBtn, "BOTTOMLEFT", 0, -6)
    label:SetWidth(160)
    label:SetJustifyH("LEFT")
    ahUI.scan, ahUI.deals, ahUI.label = scan, tbl, label
    ahUI.quick, ahUI.top, ahUI.sync, ahUI.simple, ahUI.flipped, ahUI.share = quick, topBtn, syncBtn, simpleBtn, flipBtn, shareBtn
    CreateCalc()
    CreateOverlayDriver()
    CreateCancelPanel()
    CreateSummaryPanel()
    CreateSellPanel()
    -- all of it in one column at the AH's right side
    if pcall(Chart.DockSetup) and Chart.dock then
        AHTicker(0.2, "Dock", function() Chart.DockLayout() end)
        pcall(Chart.DockLayout)
    end
end

----------------------------------------------------------------------
-- Housekeeping: realm name and pruning old saved data
----------------------------------------------------------------------
local Housekeeping = {}
do
    -- The realm name can be empty right at login; check again shortly after.
    -- WoW Forever gives no realm name, and its realm ID is the same on every ruleset (Normal, Roleplay...:
    -- separate servers with their own auction houses; all characters in WTF\Account\...\93). The ruleset is
    -- the server number in the character's ID ("Player-6952-0BBB51AD": 6952, Roleplay; 6941 Normal), so
    -- each ruleset's data is kept apart under "#6952", "#6941"... (it was all under "" before).
    local function RealmName()
        local r = GetRealmName and GetRealmName() or ""
        if r == "" and GetNormalizedRealmName then r = GetNormalizedRealmName() or "" end
        if r == "" then
            local rs = PriceHist.Ruleset()
            if rs then r = "#" .. rs end
        end
        return r
    end
    Housekeeping.RealmName = RealmName

    -- Data saved under the empty name moves to the real realm (if that realm has nothing yet).
    -- One-off: prices recorded from grouped item search rows were divided by the number of auctions
    -- (Two of Warlords "31 for 1g 55s 98c" = 5s 3c). Those entries are the ones with a lot that didn't
    -- come from a full scan. Put the real per-item price back, and undo today's price-history low.
    function Housekeeping.FixItemLots()
        local fixed = 0
        for _, r in pairs(DB.realms) do
            for _, m in pairs(r) do
                if type(m) == "table" and type(m.items) == "table" then
                    for id, e in pairs(m.items) do
                        if e.lot and e.lp and e.lot > 1 and e.t ~= m.scan then
                            e.p, e.lot, e.lp = e.lp, nil, nil
                            fixed = fixed + 1
                        end
                    end
                    -- today's low in the price history: only items that can't stack were affected
                    local today = floor(time() / 86400)
                    for id, h in pairs(m.hist or {}) do
                        local e = m.items[id]
                        if e and h.d == today and h.dm and h.dm < e.p * 0.5 and select(8, GetItemInfo(id)) == 1 then
                            h.dm = e.p
                            fixed = fixed + 1
                        end
                    end
                end
            end
        end
        -- purchases of Darkmoon cards (can't stack) logged as several items: one purchase was one card
        local function IsCard(name) return name and name:match("^%a+ of %a+$") and (name:match("^Ace ") or name:match("^Two ")
            or name:match("^Three ") or name:match("^Four ") or name:match("^Five ") or name:match("^Six ")
            or name:match("^Seven ") or name:match("^Eight ")) end
        local buys = 0
        local ledger = DB.ledger
        if ledger and ledger.entries then
            for _, e in ipairs(ledger.entries) do
                if e.kind == "buy" and e.qty and e.qty > 1 and e.id and IsCard(e.name) then
                    local wrongQty = e.qty
                    e.qty = 1
                    local lots = ledger.lots and ledger.lots[e.id]
                    for _, lot in ipairs(lots or {}) do
                        if lot.q == wrongQty and math.abs(lot.u * wrongQty - e.total) < 2 then lot.q, lot.u = 1, e.total break end
                    end
                    local s = DB.itemStats and DB.itemStats[e.name]
                    if s and s.bought then s.bought = max(0, s.bought - (wrongQty - 1)) end
                    buys = buys + 1
                end
            end
        end
        if fixed > 0 or buys > 0 then
            Print(format("Fixed %d prices and %d purchases that were wrongly split per auction (e.g. Darkmoon cards).", fixed, buys))
        end
    end

    -- One-off: sales matched to the wrong AH (same item listed on both). The invoice cut is exact,
    -- so it shows where it really sold; fix the entry and the F/N split in the item's stats.
    function Housekeeping.FixSaleAH()
        local led, fixed = DB.ledger, 0
        if not (led and led.entries) then return 0 end
        for _, e in ipairs(led.entries) do
            if e.kind == "sell" and e.confirmed and e.total and e.cut and e.total >= 100 then
                local rate = e.cut / e.total
                local real = (math.abs(rate - 0.05) < 0.02) and "Faction" or ((math.abs(rate - 0.15) < 0.02) and "Neutral" or nil)
                if real and e.ah ~= real then
                    local s = DB.itemStats and DB.itemStats[e.name]
                    if s then
                        if e.ah == "Faction" and (s.salesF or 0) > 0 then s.salesF = s.salesF - 1 end
                        if e.ah == "Neutral" and (s.salesN or 0) > 0 then s.salesN = s.salesN - 1 end
                        if real == "Faction" then s.salesF = (s.salesF or 0) + 1 else s.salesN = (s.salesN or 0) + 1 end
                    end
                    e.ah = real
                    fixed = fixed + 1
                end
            end
        end
        return fixed
    end

    -- The prices saved before rulesets were told apart (under the blank name) don't say which ruleset they
    -- came from - so ask, once: from the one you're on now? Yes: they join its prices. No: they wait for
    -- another ruleset you log into (asked there too). Until then this ruleset starts fresh.
    function Housekeeping.TakeOld(real)
        local old = DB.realms[""]
        if type(old) ~= "table" then return end
        local r = DB.realms[real] or {}
        DB.realms[real] = r
        for k, m in pairs(old) do
            if type(m) == "table" and type(m.items) == "table" then
                if type(r[k]) == "table" and type(r[k].items) == "table" and Sync.MergeMarket then
                    Sync.MergeMarket(r[k], m)
                else
                    r[k] = m
                end
            end
        end
        r.scanClock = r.scanClock or { last = DB.lastReplicate, ask = DB.lastReplicateAsk }
        if DB.valHist and not r.valHist then r.valHist, r.valHistH, DB.valHist, DB.valHistH = DB.valHist, DB.valHistH, nil, nil end
        DB.realms[""] = nil
        DB.realmMoved = real
        Drops.memo = {}
        Flip.topCache = nil
    end
    function Housekeeping.AskOld(real)
        local f = Housekeeping.askFrame
        if not f then
            f = CreateFrame("Frame", "ForeverPricesRulesetAsk", UIParent, "BackdropTemplate")
            f:SetSize(480, 250)
            f:SetPoint("CENTER", 0, 120)
            f:SetFrameStrata("DIALOG")
            f:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background", edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
                tile = true, tileSize = 32, edgeSize = 32, insets = { left = 11, right = 12, top = 12, bottom = 11 } })
            f:EnableMouse(true)
            f.text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
            f.text:SetPoint("TOP", 0, -24)
            f.text:SetWidth(430)
            local function btn(label, x, fn)
                local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
                b:SetSize(190, 34)
                b:SetText(label)
                local fs = b.GetFontString and b:GetFontString()
                if type(fs) == "table" and fs.SetFontObject then fs:SetFontObject(GameFontNormalLarge or GameFontNormal) end
                b:SetPoint("BOTTOM", x, 20)
                b:SetScript("OnClick", fn)
                return b
            end
            f.yes = btn("Yes, this one", -100, function()
                f:Hide()
                Housekeeping.TakeOld(f.real)
                Print("Your saved prices now belong to this ruleset (" .. f.real:gsub("^#", "") .. "). Each ruleset keeps its own from now on.")
            end)
            f.no = btn("No, another one", 100, function()
                f:Hide()
                DB.realmAsked = DB.realmAsked or {}
                DB.realmAsked[f.real] = true
                Print("Kept aside: your saved prices will be offered to the next ruleset you play on. This one (" .. f.real:gsub("^#", "") .. ") starts fresh.")
            end)
            if Flip.UIScale then f:SetScale(Flip.UIScale()) end
            Housekeeping.askFrame = f
        end
        f.real = real
        f.text:SetText(format("|cffffd100ForeverPrices now keeps prices apart for each ruleset|r\n(each ruleset has its own auction houses).\n\nAre the prices you've saved so far from the ruleset you're playing on now (%s)?\n\n|cffaaaaaaIf you've only ever played one ruleset: Yes.|r",
            real:gsub("^#", "")))
        f:Show()
    end

    function Housekeeping.FixRealm()
        local real = RealmName()
        if real == "" then return false end
        DB.realmKnown = true
        PriceHist.Own.Activate(real)
        -- the old prices (blank name): asked once per ruleset which one they're from
        local old = DB.realms[""]
        if type(old) == "table" and next(old) and not DB.realmMoved and not (DB.realmAsked and DB.realmAsked[real]) then
            DB.realms[real] = DB.realms[real] or {}
            realmDB = DB.realms[real]
            C_Timer.After(3, function() Housekeeping.AskOld(real) end)
            return true
        end
        DB.realms[real] = DB.realms[real] or {}
        realmDB = DB.realms[real]
        return true
    end

    function Housekeeping.Prune()
        local now = time()
        local removed = 0
        -- looted/vendor cost records older than 30 days (AH purchases are kept)
        for id, lots in pairs(DB.ledger and DB.ledger.lots or {}) do
            for i = #lots, 1, -1 do
                local lot = lots[i]
                if (lot.src == "loot" or lot.src == "vendor") and now - (lot.t or now) > 30 * 86400 then
                    table.remove(lots, i)
                    removed = removed + 1
                end
            end
            if #lots == 0 then DB.ledger.lots[id] = nil end
        end
        for _, r in pairs(DB.realms) do
            for _, m in pairs(r) do
                if type(m) == "table" and m.items then
                    -- prices from searches that no scan has refreshed in 30 days
                    for id, e in pairs(m.items) do
                        if e.t and now - e.t > 30 * 86400 then m.items[id] = nil removed = removed + 1 end
                    end
                    for id, d in pairs(m.dep or {}) do
                        if d.t and now - d.t > 60 * 86400 then m.dep[id] = nil removed = removed + 1 end
                    end
                    for id, h in pairs(m.hist or {}) do
                        if h.d and (floor(now / 86400) - h.d) > 30 then m.hist[id] = nil removed = removed + 1 end
                    end
                    -- price series whose newest point is over 21 days old
                    for id, str in pairs(m.ser or {}) do
                        local lt = str:match("([^;]+)$")
                        lt = lt and tonumber(lt:match("^(%x+)") or "", 16)
                        if not lt or now - lt * 60 > 21 * 86400 then m.ser[id] = nil removed = removed + 1 end
                    end
                end
            end
        end
        DB.lastPrune = now
        return removed
    end
end

----------------------------------------------------------------------
-- Send mail helper: frequent recipients + "attach trade goods"
----------------------------------------------------------------------
local MailHelper = {}
do
    local panel, pendingTo, pendingItems
    local MAX_NAMES = 10

    -- WoW Forever names are "Firstname Lastname": capitalize each part ("anna larsson" -> "Anna Larsson")
    local function Normalize(name)
        if not name then return nil end
        name = name:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
        if name == "" then return nil end
        return (name:gsub("(%S)(%S*)", function(a, b) return a:upper() .. b:lower() end))
    end
    local function First(name) return name and name:match("^(%S+)") end
    local function IsFull(name) return name and name:find(" ", 1, true) ~= nil end

    -- The game gives your own character's name without the surname ("Anna"). Learn the full name
    -- from mail you've sent ("Anna Larsson").
    local function FullNameOf(first)
        local c = DB.myChars and DB.myChars[first]
        if c and c.full then return c.full end
        local found
        for name in pairs(DB.mailTo or {}) do
            if IsFull(name) and First(name) == first then
                if found and found ~= name then return nil end -- two different surnames: can't tell
                found = name
            end
        end
        if found and c then c.full = found end
        return found
    end

    -- tidy saved names once: capitalize each part, merge duplicates, drop single names
    local function Tidy()
        if DB.mailToV2 or not DB.mailTo then return end
        local new = {}
        for name, r in pairs(DB.mailTo) do
            local n = Normalize(name)
            if IsFull(n) then
                local cur = new[n]
                if cur then
                    cur.n = (cur.n or 0) + (r.n or 0)
                    cur.t = max(cur.t or 0, r.t or 0)
                else
                    new[n] = { n = r.n or 0, t = r.t, hidden = r.hidden }
                end
            end
        end
        DB.mailTo = new
        DB.mailToV2 = true
    end

    -- remember this character, so your alts show up when mailing from another one. Kept by the addon's
    -- name for it (CharName: the first name, or the full name when two of yours share the first name).
    function MailHelper.NoteMe()
        if not UnitName("player") then return end
        local me = CharName()
        DB.myChars = DB.myChars or {}
        local old = DB.myChars[me]
        DB.myChars[me] = { f = UnitFactionGroup("player"), t = time(), full = PriceHist.FullName() or (old and old.full),
            rs = PriceHist.Ruleset() }
    end

    -- two or more of your characters with this first name (told apart by the game's character ID)?
    local function SharedFirst(first)
        local n = 0
        for _, r in pairs(DB.chars or {}) do if r.first == first then n = n + 1 end end
        return n > 1
    end
    -- the name to mail one of your characters with: its full name, if known
    local function MailName(key, c)
        if type(c) == "table" and c.full then return c.full end
        if IsFull(key) and not key:find("(", 1, true) then return key end
        if SharedFirst(First(key)) then return nil end -- (learning it from your mail can't tell them apart)
        return FullNameOf(First(key))
    end
    -- is this name (typed, "Storebror Mindrend" or "Storebror") the character you're on?
    local function IsMe(name)
        name = Normalize(name)
        if not name then return false end
        local key = CharName()
        local c = DB.myChars and DB.myChars[key]
        local full = (type(c) == "table" and c.full) or PriceHist.FullName()
        if full and name == full then return true end
        if IsFull(name) then return name == key end
        return name == First(key) and not SharedFirst(name)
    end
    MailHelper.IsMe = IsMe
    -- one of your characters you can mail from here: same ruleset (no mail between rulesets)
    local function Here(key, c)
        return PriceHist.SameRuleset(type(c) == "table" and c.rs or nil, key)
    end

    local function Recipients()
        Tidy()
        local myKey = CharName()
        local faction = UnitFactionGroup("player")
        local list, seen = {}, {}
        for key, c in pairs(DB.myChars or {}) do
            if key ~= myKey and not IsMe(key) and (type(c) ~= "table" or not c.f or c.f == faction) and Here(key, c) then
                local full = MailName(key, c)
                local r = full and DB.mailTo and DB.mailTo[full]
                -- (no surname known: the first name goes in the To: box; the button says which one it is)
                list[#list + 1] = { name = full or First(key), label = (not full and key ~= First(key)) and key or nil,
                    alt = true, partial = not full, n = (r and r.n) or 0 }
                seen[full or key] = true
            end
        end
        table.sort(list, function(a, b) return (a.label or a.name) < (b.label or b.name) end)
        local others = {}
        for name, r in pairs(DB.mailTo or {}) do
            if not seen[name] and not IsMe(name) and not r.hidden and IsFull(name) then
                others[#others + 1] = { name = name, n = r.n or 0, t = r.t or 0 }
            end
        end
        table.sort(others, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.t > b.t end)
        for _, o in ipairs(others) do
            if #list >= MAX_NAMES then break end
            list[#list + 1] = o
        end
        return list
    end

    -- Is this a crafting material? The game's own "Crafting Reagent" flag (shown in the tooltip on this
    -- client) is the main test; Trade Goods (7) and Reagent (5) classes count too.
    local TRADE_GOODS_NAME = GetItemClassInfo and GetItemClassInfo(7)
    local function Describe(id)
        local _, itemType, _, _, _, classID, subClassID = GetItemInfoInstant(id)
        local info = { GetItemInfo(id) }
        local maxStack = info[8]
        local isReagent = info[17] -- isCraftingReagent (newer clients)
        if classID == nil then classID = info[12] end
        local material = (isReagent == true) or classID == 7 or classID == 5
            or (TRADE_GOODS_NAME and itemType == TRADE_GOODS_NAME)
        return material, maxStack, classID, subClassID, isReagent, itemType
    end
    MailHelper.Describe = Describe

    -- bag items that are stackable crafting materials (cloth, leather, meat, eggs, thread, herbs, ore...) and not bound
    local function TradeGoodSlots()
        local C = C_Container
        local slots = {}
        MailHelper.vendorIt = {}
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
                local info = C.GetContainerItemInfo(bag, slot)
                if info and info.itemID and not info.isBound and not info.isLocked then
                    local material, maxStack = Describe(info.itemID)
                    if material and maxStack and maxStack > 1 then
                        if PriceHist.AHWorth(info.itemID) == false then
                            MailHelper.vendorIt[info.itemID] = true -- a vendor pays about as much: not for the AH
                        else
                            slots[#slots + 1] = { bag = bag, slot = slot, id = info.itemID, count = info.stackCount or 1 }
                        end
                    end
                end
            end
        end
        return slots
    end

    -- /fp mailcheck: what the game says about every stack in your bags (also saved for troubleshooting)
    function MailHelper.Check()
        local C = C_Container
        local out = {}
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
                local info = C.GetContainerItemInfo(bag, slot)
                if info and info.itemID then
                    local material, maxStack, classID, subClassID, isReagent, itemType = Describe(info.itemID)
                    local line = format("%s: class %s/%s (%s), crafting reagent %s, stack %s, bound %s -> %s",
                        (GetItemInfo(info.itemID)) or info.itemID, tostring(classID), tostring(subClassID), tostring(itemType),
                        tostring(isReagent), tostring(maxStack), tostring(info.isBound),
                        (material and maxStack and maxStack > 1 and not info.isBound) and "ATTACH" or "skip")
                    out[#out + 1] = line
                end
            end
        end
        DB.mailCheck = out
        for _, l in ipairs(out) do DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffFP mail|r " .. l) end
        Print("Saved - /reload so it's written to disk.")
    end

    local function FreeAttachSlot()
        for i = 1, ATTACHMENTS_MAX_SEND or 12 do
            if not GetSendMailItem(i) then return i end
        end
    end

    -- left out of the last bag look: a vendor pays about as much as the AH would
    function MailHelper.VendorNote(tt)
        local names = {}
        for id in pairs(MailHelper.vendorIt or {}) do names[#names + 1] = (GetItemInfo(id)) or ("item " .. id) end
        table.sort(names)
        if #names == 0 then return "" end
        if tt then
            tt:AddLine(" ")
            tt:AddLine(format("Left out - sell to a vendor, it pays about what the AH would (%d):", #names), 1, 0.85, 0.1, true)
            for k = 1, min(#names, 8) do tt:AddLine("  " .. names[k], 0.8, 0.8, 0.8) end
            if #names > 8 then tt:AddLine(format("  ... and %d more", #names - 8), 0.6, 0.6, 0.6) end
        end
        return format(" Left out %d a vendor pays about as much for (%s) - vendor those.", #names, table.concat(names, ", ", 1, min(#names, 4)) .. (#names > 4 and ", ..." or ""))
    end

    local attaching
    local function AttachSlots(slots, what, none)
        if attaching then return end
        if GetCursorInfo() then Print("Put down what's on your cursor first.") return end
        if #slots == 0 then Print(none .. MailHelper.VendorNote()) return end
        local i, added = 0, 0
        attaching = true
        local function nextOne()
            i = i + 1
            local s = slots[i]
            local free = FreeAttachSlot()
            if not s or not free or not (SendMailFrame and SendMailFrame:IsShown()) then
                attaching = false
                local left = #slots - added
                if added > 0 then
                    Print(format("Attached %d stacks of %s.%s%s", added, what,
                        (left > 0 and not free) and format(" %d more didn't fit - send this mail, then press it again.", left) or "",
                        MailHelper.VendorNote()))
                end
                if panel then panel.Refresh() end
                return
            end
            C_Container.PickupContainerItem(s.bag, s.slot)
            if GetCursorInfo() then
                ClickSendMailItemButton(free)
                if GetCursorInfo() then ClearCursor() else added = added + 1 end
            end
            C_Timer.After(0.05, nextOne)
        end
        nextOne()
    end
    -- Stacks in your bags holding loot from a farm (looted inside a farm's circle, or opened from such loot);
    -- bound and gray items left out. Farm: the farms they came from, most first.
    local function FarmLootSlots()
        local C = C_Container
        local slots, farmed = {}, {}
        MailHelper.vendorIt = {}
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
                local info = C.GetContainerItemInfo(bag, slot)
                local id = info and info.itemID
                if id and not info.isBound and not info.isLocked and (info.quality or ItemQuality(id) or 1) > 0 then
                    if farmed[id] == nil then
                        farmed[id] = false
                        for _, lot in ipairs(MyLots(id)) do
                            if lot.farm and lot.q > 0 then farmed[id] = lot.farm break end
                        end
                    end
                    if farmed[id] and PriceHist.AHWorth(id) == false then
                        MailHelper.vendorIt[id] = true -- a vendor pays about as much: not for the AH
                    elseif farmed[id] then
                        slots[#slots + 1] = { bag = bag, slot = slot, id = id, count = info.stackCount or 1, farm = farmed[id] }
                    end
                end
            end
        end
        return slots
    end

    local function AttachTradeGoods()
        AttachSlots(TradeGoodSlots(), "trade goods", "No trade goods in your bags to attach.")
    end

    -- Items you've taken out of the mailbox (AH purchases, mostly), remembered so they can be
    -- passed on to another of your characters with one click.
    local RECENT_SECS = 10 * 60
    local function NoteMailItem(index, attach)
        local name, itemID, _, count = GetInboxItem(index, attach)
        if not itemID then
            local link = GetInboxItemLink and GetInboxItemLink(index, attach)
            itemID = link and GetItemInfoInstant(link)
        end
        if not itemID then return end
        DB.mailGot = DB.mailGot or {}
        local now = time()
        -- the same mail asked for again before the server took it (taking many quickly, "open all"):
        -- counted once. A mail is told apart by its expiry (to the tenth of a second) and subject.
        -- (Dec 17: 32 patterns bought, 43 counted.)
        local _, _, _, subject, _, _, daysLeft = GetInboxHeaderInfo(index)
        local key = format("%d|%s|%s|%.6f", itemID, tostring(attach), tostring(subject), daysLeft or 0)
        MailHelper.noted = MailHelper.noted or {}
        if MailHelper.noted[key] and now - MailHelper.noted[key] < 120 then return end
        MailHelper.noted[key] = now
        table.insert(DB.mailGot, 1, { id = itemID, n = count or 1, t = now })
        for k = #DB.mailGot, 1, -1 do -- keep a day, at most 200
            if k > 200 or now - (DB.mailGot[k].t or 0) > 86400 then table.remove(DB.mailGot, k) end
        end
    end
    if TakeInboxItem then
        hooksecurefunc("TakeInboxItem", function(index, attach) pcall(NoteMailItem, index, attach) end)
    end
    if AutoLootMailItem then
        hooksecurefunc("AutoLootMailItem", function(index)
            for a = 1, ATTACHMENTS_MAX_RECEIVE or 16 do
                if GetInboxItem(index, a) then pcall(NoteMailItem, index, a) end
            end
        end)
    end

    local function RecentMailIDs()
        local ids, order, now = {}, {}, time()
        for _, g in ipairs(DB.mailGot or {}) do
            if now - (g.t or 0) <= RECENT_SECS and not ids[g.id] then
                ids[g.id] = true
                order[#order + 1] = g.id
            end
        end
        return ids, order
    end

    local function RecentMailSlots()
        local ids = RecentMailIDs()
        local C = C_Container
        local slots = {}
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
                local info = C.GetContainerItemInfo(bag, slot)
                if info and info.itemID and ids[info.itemID] and not info.isBound and not info.isLocked then
                    slots[#slots + 1] = { bag = bag, slot = slot, id = info.itemID, count = info.stackCount or 1 }
                end
            end
        end
        return slots
    end

    -- is the To: box one of your own characters?
    -- the one of your characters this name is ("Storebror Mindrend", or a first name only you use);
    -- the key it's kept by, or nil
    local function MyCharFor(name)
        name = Normalize(name)
        if not name or IsMe(name) then return nil end
        local first = First(name)
        -- (one on another ruleset isn't yours here: that name on this ruleset is someone else)
        for key, c in pairs(DB.myChars or {}) do
            if (key == name or (type(c) == "table" and c.full == name)) and Here(key, c) then return key end
        end
        if SharedFirst(first) then return nil end -- ("Storebror" alone: which one?)
        for key, c in pairs(DB.myChars or {}) do
            if First(Normalize(key)) == first and Here(key, c) then return key end
        end
        return nil
    end
    MailHelper.MyCharFor = MyCharFor

    -- is the To: box one of your own characters?
    local function ToIsMine()
        local to = SendMailNameEditBox and SendMailNameEditBox:GetText()
        return MyCharFor(to) ~= nil
    end

    local function Create()
        local p = CreateFrame("Frame", "ForeverPricesMailTo", MailFrame, "BasicFrameTemplateWithInset")
        p:SetSize(170, 330)
        p:SetPoint("TOPLEFT", MailFrame, "TOPRIGHT", 4, 0)
        local t = p:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        t:SetPoint("TOP", 0, -5)
        t:SetText("Send mail")

        local attach = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        attach:SetSize(150, 22)
        attach:SetPoint("TOP", 0, -30)
        attach:SetText("Attach trade goods")
        attach:SetScript("OnClick", AttachTradeGoods)
        attach:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine("Attach trade goods")
            GameTooltip:AddLine("Puts every stack of trade goods from your bags into this mail (cloth, leather, meat, eggs, thread, herbs, ore...). Up to 12 per mail; bound items, and ones a vendor pays about as much for, are skipped.", 1, 1, 1, true)
            local slots = TradeGoodSlots()
            local names, seen = {}, {}
            for _, s in ipairs(slots) do
                if not seen[s.id] then seen[s.id] = true names[#names + 1] = (GetItemInfo(s.id)) or ("item " .. s.id) end
            end
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine(format("In your bags now: %d stacks", #slots), 1, 0.82, 0)
            for k = 1, min(#names, 12) do GameTooltip:AddLine("  " .. names[k], 0.8, 0.8, 0.8) end
            if #names > 12 then GameTooltip:AddLine(format("  ... and %d more", #names - 12), 0.6, 0.6, 0.6) end
            MailHelper.VendorNote(GameTooltip)
            GameTooltip:Show()
        end)
        attach:SetScript("OnLeave", GameTooltip_Hide)

        local farm = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        farm:SetSize(150, 22)
        farm:SetPoint("TOP", 0, -54)
        farm:SetText("Attach farm loot")
        farm:SetScript("OnClick", function()
            AttachSlots(FarmLootSlots(), "farm loot", "No loot from a farm in your bags (only what you looted inside a farm's circle counts).")
        end)
        farm:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine("Attach farm loot")
            GameTooltip:AddLine("Puts every stack holding loot from your farms into this mail - what you looted inside a farm's circle (and what came out of clams and the like from there). Up to 12 per mail; bound and gray items, and ones a vendor pays about as much for, are skipped.", 1, 1, 1, true)
            local slots = FarmLootSlots()
            local inBags, order, byFarm = {}, {}, {}
            for _, sl in ipairs(slots) do
                if not inBags[sl.id] then order[#order + 1] = sl.id end
                inBags[sl.id] = (inBags[sl.id] or 0) + sl.count
                byFarm[sl.farm] = true
            end
            local farms = {}
            for npc in pairs(byFarm) do local b = Drops.Base(npc) farms[#farms + 1] = b and b.name or tostring(npc) end
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine(format("Would attach: %d stacks%s", #slots, #farms > 0 and (" (" .. table.concat(farms, ", ") .. ")") or ""), 1, 0.82, 0, true)
            for k = 1, min(#order, 12) do
                GameTooltip:AddLine(format("  %s x%d", (GetItemInfo(order[k])) or ("item " .. order[k]), inBags[order[k]]), 0.8, 0.8, 0.8)
            end
            if #order > 12 then GameTooltip:AddLine(format("  ... and %d more", #order - 12), 0.6, 0.6, 0.6) end
            MailHelper.VendorNote(GameTooltip)
            GameTooltip:Show()
        end)
        farm:SetScript("OnLeave", GameTooltip_Hide)

        local sub = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        sub:SetPoint("TOPLEFT", 12, -86)
        sub:SetText("Send to:")
        p.empty = p:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        p.empty:SetPoint("TOPLEFT", 12, -104)
        p.empty:SetWidth(146)
        p.empty:SetJustifyH("LEFT")
        p.empty:SetText("Names appear here after you send mail. Log in once on each of your characters to list them here too.")

        local recent = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        recent:SetSize(150, 22)
        recent:SetPoint("BOTTOM", 0, 10)
        recent:SetText("Attach recent mail items")
        recent:SetScript("OnClick", function()
            AttachSlots(RecentMailSlots(), "items from your recent mail",
                "Nothing from your recent mail is in your bags.")
        end)
        recent:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine("Attach recent mail items")
            GameTooltip:AddLine("Puts the items you've taken out of the mailbox in the last 10 minutes (usually what you bought on the AH) into this mail - every stack of them in your bags. Up to 12 per mail; bound items are skipped.", 1, 1, 1, true)
            local _, order = RecentMailIDs()
            local slots = RecentMailSlots()
            local inBags = {}
            for _, s in ipairs(slots) do inBags[s.id] = (inBags[s.id] or 0) + s.count end
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine(format("Would attach: %d stacks", #slots), 1, 0.82, 0)
            local shown = 0
            for _, id in ipairs(order) do
                if inBags[id] and shown < 12 then
                    shown = shown + 1
                    GameTooltip:AddLine(format("  %s x%d", (GetItemInfo(id)) or ("item " .. id), inBags[id]), 0.8, 0.8, 0.8)
                end
            end
            GameTooltip:AddLine("Shown when the To: box is one of your characters.", 0.6, 0.6, 0.6, true)
            GameTooltip:Show()
        end)
        recent:SetScript("OnLeave", GameTooltip_Hide)
        recent:Hide()
        p.recent = recent

        p.rows = {}
        for i = 1, MAX_NAMES do
            local b = CreateFrame("Button", nil, p)
            b:SetSize(150, 22)
            b:SetPoint("TOP", 0, -102 - (i - 1) * 24)
            b:SetNormalFontObject("GameFontHighlight")
            b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            b.text:SetPoint("LEFT", 6, 0)
            b.text:SetPoint("RIGHT", -4, 0)
            b.text:SetJustifyH("LEFT")
            b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
            b:SetScript("OnClick", function(self, button)
                if not self.name then return end
                if button == "RightButton" then
                    if not self.alt then
                        DB.mailTo[self.name].hidden = true
                        p.Refresh()
                    end
                    return
                end
                SendMailNameEditBox:SetText(self.name)
                SendMailNameEditBox:ClearFocus()
                if SendMailSubjectEditBox then SendMailSubjectEditBox:SetFocus() end
            end)
            b:SetScript("OnEnter", function(self)
                if not self.name then return end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:AddLine(self.name)
                if self.alt then GameTooltip:AddLine("One of your characters", 0.5, 0.8, 1) end
                if self.partial then GameTooltip:AddLine("Surname not known yet - it's learned the first time you mail this character.", 0.7, 0.7, 0.7, true) end
                if self.n and self.n > 0 then GameTooltip:AddLine(format("Mailed %d time%s", self.n, self.n == 1 and "" or "s"), 1, 1, 1) end
                GameTooltip:AddLine("Click: put in the To: box", 0.6, 0.6, 0.6)
                if not self.alt then GameTooltip:AddLine("Right-click: remove from this list", 0.6, 0.6, 0.6) end
                GameTooltip:Show()
            end)
            b:SetScript("OnLeave", GameTooltip_Hide)
            p.rows[i] = b
        end

        function p.Refresh()
            local list = Recipients()
            for i, b in ipairs(p.rows) do
                local r = list[i]
                if r then
                    b.name, b.alt, b.n, b.partial = r.name, r.alt, r.n, r.partial
                    b.text:SetText((r.alt and "|cff80c0ff" or "|cffffffff") .. (r.label or r.name) .. "|r" ..
                        ((r.n or 0) > 0 and format(" |cff888888(%d)|r", r.n) or ""))
                    b:Show()
                else
                    b.name = nil
                    b:Hide()
                end
            end
            p.empty:SetShown(#list == 0)
            p:SetHeight(max(174, 114 + max(#list, 2) * 24) + 30)
            p.recent:SetShown(ToIsMine())
        end
        panel = p
        return p
    end

    function MailHelper.Setup()
        if MailHelper.done or not (MailFrame and SendMailFrame and SendMailNameEditBox) then return end
        MailHelper.done = true
        local p = Create()
        p:Hide()
        SendMailFrame:HookScript("OnShow", function() p.Refresh() p:Show() end)
        SendMailNameEditBox:HookScript("OnTextChanged", function() if p:IsShown() then p.recent:SetShown(ToIsMine()) end end)
        SendMailFrame:HookScript("OnHide", function() p:Hide() end)
        if SendMailFrame:IsShown() then p.Refresh() p:Show() end
        -- remember who you mail (counted once the mail is really sent)
        hooksecurefunc("SendMail", function(name)
            pendingTo = Normalize(name)
            -- remember the attachments: if it goes to one of your characters, their cost goes too
            pendingItems = {}
            for i = 1, ATTACHMENTS_MAX_SEND or 12 do
                local _, itemID, _, count = GetSendMailItem(i)
                if itemID then pendingItems[#pendingItems + 1] = { id = itemID, n = count or 1 } end
            end
            -- the postage the game charges for it (30c an attached item here). Here the game's mail price
            -- includes gold you put in the mail - that's not postage (10g sent with 24 Linen Cloth made
            -- them cost 41s 90c each): what's attached comes off, and postage is never over 30c an item
            -- plus the stamp.
            local ok, price = pcall(GetSendMailPrice)
            local money = (GetSendMailMoney and GetSendMailMoney()) or 0
            local postage = (ok and type(price) == "number") and (price - (money or 0)) or nil
            local most = 30 * max(1, #pendingItems) + 30
            if not postage or postage < 0 or postage > most then postage = 30 * max(1, #pendingItems) end
            pendingItems.postage = postage
        end)
    end

    function MailHelper.Sent()
        local name = pendingTo
        local items = pendingItems
        pendingTo, pendingItems = nil, nil
        if not name then return end
        -- to one of your own characters: move the attachments' purchase records to them, each unit carrying
        -- an even share of the postage
        local units = 0
        for _, it in ipairs(items or {}) do units = units + (it.n or 1) end
        local postage = items and items.postage or 0
        local mine = MyCharFor(name)
        -- mailed one of yours by its full name: that's its surname
        local mc = mine and DB.myChars and DB.myChars[mine]
        if type(mc) == "table" and IsFull(Normalize(name)) then mc.full = Normalize(name) end
        if items and #items > 0 and mine then
            for c in pairs(DB.myChars or {}) do
                if c == mine then
                    local each = units > 0 and postage / units or 0
                    for _, it in ipairs(items) do pcall(Acq.Move, it.id, it.n, c, each) end
                    if postage > 0 then
                        AddEntry({ kind = "postage", total = postage, to = name, n = units })
                        Print(format("Mailed %d item%s to %s: postage %s (%s each, counted in their cost).", units, units == 1 and "" or "s",
                            (name:gsub("%-.*$", "")), Coins(postage), Coins(floor(each + 0.5))))
                    end
                    break
                end
            end
        end
        Tidy()
        if not IsFull(name) then
            name = FullNameOf(name) -- a single name: only keep it if we know the full one
            if not name then return end
        end
        DB.mailTo = DB.mailTo or {}
        local r = DB.mailTo[name] or { n = 0 }
        r.n, r.t, r.hidden = (r.n or 0) + 1, time(), nil
        DB.mailTo[name] = r
        if panel and panel:IsShown() then panel.Refresh() end
    end
    function MailHelper.Failed() pendingTo, pendingItems = nil, nil end
    if ForeverPricesDebug then ForeverPricesDebug.MailHelper = MailHelper end
end

----------------------------------------------------------------------
-- Settings window (/fp settings) and self-check (/fp check)
----------------------------------------------------------------------
----------------------------------------------------------------------
-- Price chart: an item's lowest price on both AHs scan by scan (lines), with sales per scan
-- (bars underneath), like a stock chart. Hover for the exact point. Open with Alt+Shift+click
-- on an item, the Chart button in the AH calculators, or /fp chart <item>.
----------------------------------------------------------------------
do
    -- One AH at a time, like a stock app: the price now in big letters, how it moved over the range you
    -- pick (green up, red down), a line with a soft fill, a dashed "usual price" line, and a plain verdict:
    -- a dip worth buying, about normal, or pricey. Tabs switch AH; it opens on the AH you're at.
    local W, H, LEFT, PH, VH = 560, 516, 64, 190, 36 -- frame size, left margin, plot height, sales bars height
    local PW = W - LEFT - 20
    local GREEN, RED, GRAY = { 0.25, 0.85, 0.45 }, { 0.95, 0.35, 0.35 }, { 0.6, 0.6, 0.6 }
    local RANGES = { { key = "1d", label = "1 day", secs = 86400 }, { key = "5d", label = "5 days", secs = 5 * 86400 }, { key = "all", label = "All" } }
    local f, plot, vol, lines, fills, grid, xlabels, tabs, rtabs, hover, bars
    local cur = {} -- id, kind, range, pts drawn, ranges

    local function Short(c)
        c = floor(math.abs(c) + 0.5)
        local g, sv, cp = floor(c / 10000), floor((c % 10000) / 100), c % 100
        if g > 0 then return sv > 0 and format("%dg %02ds", g, sv) or format("%dg", g) end
        if sv > 0 then return cp > 0 and format("%ds %02dc", sv, cp) or format("%ds", sv) end
        return format("%dc", cp)
    end
    local function Hex(c) return format("|cff%02x%02x%02x", c[1] * 255, c[2] * 255, c[3] * 255) end

    local function Get(pool, i, make)
        local o = pool[i]
        if not o then o = make() pool[i] = o end
        o:Show()
        return o
    end

    local function Tab(parent, text, w, onClick)
        local b = CreateFrame("Button", nil, parent)
        b:SetSize(w, 20)
        b.bg = b:CreateTexture(nil, "BACKGROUND")
        b.bg:SetAllPoints()
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("CENTER")
        b.text:SetText(text)
        b:SetScript("OnClick", onClick)
        function b:SetOn(on)
            self.bg:SetColorTexture(1, 1, 1, on and 0.18 or 0.05)
            self.text:SetTextColor(on and 1 or 0.7, on and 1 or 0.7, on and 1 or 0.7)
        end
        return b
    end

    local function Build()
        f = CreateFrame("Frame", "ForeverPricesChart", UIParent, "BackdropTemplate")
        f:SetSize(W, H)
        f:SetPoint("CENTER", 0, 60)
        f:SetFrameStrata("DIALOG")
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        if f.SetBackdrop then
            f:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                insets = { left = 3, right = 3, top = 3, bottom = 3 } })
            f:SetBackdropColor(0.09, 0.1, 0.12, 0.97)
            f:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)
        end
        tinsert(UISpecialFrames, "ForeverPricesChart") -- Escape closes it
        local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
        close:SetPoint("TOPRIGHT", 0, 0)
        -- favourite star: watched items get a longer history, the FP Favorites list and price alerts
        f.star = CreateFrame("Button", nil, f)
        f.star:SetSize(18, 18)
        f.star:SetPoint("TOPLEFT", 10, -9)
        f.star.tex = f.star:CreateTexture(nil, "ARTWORK")
        f.star.tex:SetAllPoints()
        if not (f.star.tex.SetAtlas and pcall(f.star.tex.SetAtlas, f.star.tex, "auctionhouse-icon-favorite")) then
            f.star.tex:SetTexture("Interface\\Common\\ReputationStar")
            f.star.tex:SetTexCoord(0, 0.5, 0, 0.5)
        end
        f.star:SetScript("OnClick", function() if cur.id then Chart.ToggleFav(cur.id) Draw() end end)
        f.star:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine(Chart.IsFav(cur.id) and "Favorite - click to remove" or "Add to favorites")
            GameTooltip:AddLine("Favorites are listed together at the AH (FP Favorites), keep a longer price history, and can alert you when the price drops below or rises above a price you set.", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        f.star:SetScript("OnLeave", GameTooltip_Hide)
        f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        f.title:SetPoint("LEFT", f.star, "RIGHT", 6, 0)
        -- AH tabs
        tabs = {}
        tabs.Faction = Tab(f, "Faction AH", 86, function() cur.kind = "Faction" Chart.Redraw() end)
        tabs.Neutral = Tab(f, "Neutral AH", 86, function() cur.kind = "Neutral" Chart.Redraw() end)
        tabs.Neutral:SetPoint("TOPRIGHT", -32, -10)
        tabs.Faction:SetPoint("RIGHT", tabs.Neutral, "LEFT", -4, 0)
        -- the price now, big, and how it moved
        f.price = f:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
        f.price:SetPoint("TOPLEFT", 14, -36)
        f.price:SetTextColor(1, 1, 1)
        f.badge = CreateFrame("Frame", nil, f)
        f.badge:SetSize(70, 22)
        f.badge:SetPoint("LEFT", f.price, "RIGHT", 10, 0)
        f.badge.bg = f.badge:CreateTexture(nil, "BACKGROUND")
        f.badge.bg:SetAllPoints()
        f.badge.text = f.badge:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        f.badge.text:SetPoint("CENTER")
        f.move = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        f.move:SetPoint("LEFT", f.badge, "RIGHT", 8, 0)
        f.sub = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.sub:SetPoint("TOPLEFT", f.price, "BOTTOMLEFT", 0, -4)
        -- range tabs
        rtabs = {}
        for i, r in ipairs(RANGES) do
            local b = Tab(f, r.label, 70, function() cur.range = r.key cur.zoom = nil Chart.Redraw() end)
            b:SetPoint("TOPLEFT", 14 + (i - 1) * 74, -84)
            rtabs[r.key] = b
        end
        plot = CreateFrame("Frame", nil, f)
        plot:SetSize(PW, PH)
        plot:SetPoint("TOPLEFT", LEFT, -114)
        -- zoomed in, the line runs on past the edges: keep it inside the plot
        if plot.SetClipsChildren then pcall(plot.SetClipsChildren, plot, true) end
        -- zoom: the mouse wheel over the chart (around the pointer), drag to move along, right-click: all
        f.zoomInfo = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.zoomInfo:SetPoint("LEFT", f, "TOPLEFT", 14 + #RANGES * 74 + 6, -94)
        f.zoomInfo:SetPoint("RIGHT", f, "TOPRIGHT", -14, -94)
        f.zoomInfo:SetJustifyH("RIGHT")
        plot:EnableMouseWheel(true)
        plot:SetScript("OnMouseWheel", function(_, delta) Chart.Zoom(delta) end)
        plot:SetScript("OnMouseDown", function(_, button)
            if button == "RightButton" then
                if cur.zoom then cur.zoom = nil Chart.Redraw() end
                return
            end
            if not cur.zoom then return end
            local cx = GetCursorPosition()
            cur.drag = { x = cx / (plot:GetEffectiveScale() or 1), z0 = cur.zoom[1], z1 = cur.zoom[2] }
        end)
        plot:SetScript("OnMouseUp", function() cur.drag = nil end)
        f.empty = plot:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        f.empty:SetPoint("CENTER")
        -- sold between scans, like a stock's volume bars
        vol = CreateFrame("Frame", nil, f)
        vol:SetSize(PW, VH)
        vol:SetPoint("TOPLEFT", plot, "BOTTOMLEFT", 0, -20)
        f.volLabel = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.volLabel:SetPoint("RIGHT", vol, "LEFT", -6, 0)
        f.volLabel:SetJustifyH("RIGHT")
        f.verdict = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        f.verdict:SetPoint("TOPLEFT", vol, "BOTTOMLEFT", -LEFT + 14, -14)
        f.verdict:SetWidth(W - 28)
        f.verdict:SetJustifyH("LEFT")
        f.stats = {}
        for i = 1, 12 do
            local col, row = (i - 1) % 3, floor((i - 1) / 3)
            local k = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
            k:SetPoint("TOPLEFT", f.verdict, "BOTTOMLEFT", col * 178, -12 - row * 16)
            local v = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            v:SetPoint("TOPRIGHT", f.verdict, "BOTTOMLEFT", col * 178 + 166, -12 - row * 16)
            v:SetJustifyH("RIGHT")
            f.stats[i] = { k = k, v = v }
        end
        lines, fills, grid, xlabels, bars = {}, {}, {}, {}, {}
        -- hover: a crosshair, a dot on the line and a little box with the price and time
        hover = { v = plot:CreateTexture(nil, "OVERLAY"), dot = plot:CreateTexture(nil, "OVERLAY"),
            box = CreateFrame("Frame", nil, f, "BackdropTemplate") } -- (on the window: the plot clips what's outside it)
        hover.v:SetColorTexture(1, 1, 1, 0.3)
        hover.v:SetWidth(1)
        hover.dot:SetSize(7, 7)
        if hover.box.SetBackdrop then
            hover.box:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
            hover.box:SetBackdropColor(0.05, 0.05, 0.06, 0.95)
            hover.box:SetBackdropBorderColor(0.4, 0.4, 0.45, 1)
        end
        hover.box:SetFrameLevel((plot:GetFrameLevel() or 1) + 5)
        hover.text = hover.box:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        hover.text:SetPoint("CENTER")
        hover.v:Hide() hover.dot:Hide() hover.box:Hide()
        plot:EnableMouse(true)
        plot:SetScript("OnEnter", function(self) self:SetScript("OnUpdate", Chart.Hover) end)
        plot:SetScript("OnLeave", function(self)
            self:SetScript("OnUpdate", nil)
            hover.v:Hide() hover.dot:Hide() hover.box:Hide()
        end)
        f:Hide()
    end

    local function X(t) return (t - cur.t0) / max(1, cur.t1 - cur.t0) * PW end
    local function Y(p) return (p - cur.lo) / max(1, cur.hi - cur.lo) * PH end

    -- Zoom around the pointer: up = in (to half an hour across at the closest), down = out (back to the
    -- whole range tab, which ends the zoom).
    function Chart.Zoom(delta, atX)
        if not (cur.pts and #cur.pts > 0 and cur.f0 and cur.f1) then return end
        local t0, t1 = cur.t0, cur.t1
        local x = atX
        if not x then
            local cx = GetCursorPosition()
            local left = plot:GetLeft()
            x = (cx and left) and (cx / (plot:GetEffectiveScale() or 1) - left) or PW / 2
        end
        local k = min(1, max(0, x / PW))
        local tc = t0 + (t1 - t0) * k
        local span = (t1 - t0) * (delta > 0 and 0.6 or 1 / 0.6)
        local full = cur.f1 - cur.f0
        if span >= full * 0.98 then
            cur.zoom = nil
        else
            span = max(1800, span)
            local z0 = tc - span * k
            z0 = min(max(z0, cur.f0), cur.f1 - span)
            cur.zoom = { z0, z0 + span }
        end
        Chart.Redraw()
    end

    function Chart.Hover()
        if not (cur.pts and #cur.pts > 0) then return end
        local scale = plot:GetEffectiveScale() or 1
        local cx = GetCursorPosition()
        local left = plot:GetLeft()
        if not cx or not left then return end
        -- dragging a zoomed chart: move along the timeline
        if cur.drag and cur.zoom then
            if IsMouseButtonDown and not IsMouseButtonDown("LeftButton") then cur.drag = nil
            else
                local dt = (cx / scale - cur.drag.x) / PW * (cur.drag.z1 - cur.drag.z0)
                local span = cur.drag.z1 - cur.drag.z0
                local z0 = min(max(cur.drag.z0 - dt, cur.f0), cur.f1 - span)
                if math.abs(z0 - cur.zoom[1]) > span / PW then
                    cur.zoom = { z0, z0 + span }
                    Chart.Redraw()
                end
                return
            end
        end
        local x = cx / scale - left
        local best, bestD
        for _, pt in ipairs(cur.all or cur.pts) do
            local px = X(pt.t)
            if px >= -2 and px <= PW + 2 then
                local d = math.abs(px - x)
                if not bestD or d < bestD then best, bestD = pt, d end
            end
        end
        if not best then return end
        local px, py = X(best.t), Y(best.q > 0 and best.p or cur.lo)
        hover.v:ClearAllPoints()
        hover.v:SetPoint("TOP", plot, "TOPLEFT", px, 0)
        hover.v:SetPoint("BOTTOM", plot, "BOTTOMLEFT", px, 0)
        hover.v:Show()
        hover.dot:SetColorTexture(cur.col[1], cur.col[2], cur.col[3], 1)
        hover.dot:ClearAllPoints()
        hover.dot:SetPoint("CENTER", plot, "BOTTOMLEFT", px, py)
        hover.dot:Show()
        hover.text:SetText(format("|cffffffff%s|r  |cff999999%s  -  %d listed%s|r", best.q > 0 and Short(best.p) or "sold out",
            date("%a %d %b %H:%M", best.t), best.q, (best.s or 0) > 0 and format("  -  |cffffffff%d sold|r since the point before", best.s) or ""))
        hover.box:SetSize((hover.text:GetStringWidth() or 120) + 14, 20)
        hover.box:ClearAllPoints()
        local bx = min(max(0, px - hover.box:GetWidth() / 2), PW - hover.box:GetWidth())
        hover.box:SetPoint("BOTTOMLEFT", plot, "TOPLEFT", bx, 2)
        hover.box:Show()
    end

    local function Median(list)
        if #list == 0 then return nil end
        local t = {}
        for i, v in ipairs(list) do t[i] = v end
        table.sort(t)
        return t[floor((#t + 1) / 2)]
    end

    local function Draw()
        for _, o in ipairs(lines) do o:Hide() end
        for _, o in ipairs(fills) do o:Hide() end
        for _, o in ipairs(grid) do o:Hide() end
        for _, o in ipairs(xlabels) do o:Hide() end
        for _, o in pairs(bars) do o:Hide() end -- (stored by scan number: there can be gaps)
        Chart.marks = Chart.marks or {}
        for _, o in ipairs(Chart.marks) do o:Hide() end
        hover.v:Hide() hover.dot:Hide() hover.box:Hide()
        local id, kind = cur.id, cur.kind
        f.title:SetText(ColorName(id))
        f.star.tex:SetDesaturated(not Chart.IsFav(id))
        f.star.tex:SetAlpha(Chart.IsFav(id) and 1 or 0.45)
        f.volLabel:SetText("")
        for k, b in pairs(tabs) do b:SetOn(k == kind) end
        for k, b in pairs(rtabs) do b:SetOn(k == cur.range) end
        local e = Entry(kind, id)
        -- the points in range (sold out = no price at that moment)
        local all = Series.Get(kind, id)
        local now = time()
        local from = 0
        for _, r in ipairs(RANGES) do if r.key == cur.range and r.secs then from = now - r.secs end end
        local pts, inRange = {}, {}
        -- the range tab's whole extent (what zooming out returns to), then the zoomed window in it: the
        -- points in the window, plus the one either side so the line runs on to the edges
        local z = cur.zoom
        local fFirst, fLast
        for _, pt in ipairs(all) do
            if pt.t >= from and pt.q > 0 then fFirst = fFirst or pt.t fLast = pt.t end
        end
        cur.f0, cur.f1 = fFirst, fLast and max(now, fLast)
        if z and not (cur.f0 and z[1] >= cur.f0 - 60 and z[2] <= cur.f1 + 60 and z[2] > z[1]) then z = nil cur.zoom = nil end
        local before, after
        for _, pt in ipairs(all) do
            if pt.t >= from then
                if z and pt.t < z[1] then
                    if pt.q > 0 then before = pt end
                elseif z and pt.t > z[2] then
                    if pt.q > 0 and not after then after = pt end
                else
                    inRange[#inRange + 1] = pt
                    if pt.q > 0 then pts[#pts + 1] = pt end
                end
            end
        end
        if z then
            if before then table.insert(pts, 1, before) end
            if after then pts[#pts + 1] = after end
        end
        cur.pts, cur.all = pts, inRange
        f.zoomInfo:SetText(z and format("|cffffffffZoomed:|r %s - %s  |cff888888(scroll: zoom, drag: move, right-click: all)|r",
            date((z[2] - z[1]) > 86400 and "%a %d %b %H:%M" or "%a %H:%M", z[1]), date("%a %H:%M", z[2]))
            or "|cff888888Scroll over the chart to zoom in|r")
        -- your own trades of it on this AH in range: bought (blue B) and sold (gold S), like a stock chart.
        -- The price each: a purchase's total over its count; a sale's as the mail paid it, else your
        -- listing price each.
        local trades, myName = {}, NameOf(id)
        for _, le in ipairs(DB.ledger and DB.ledger.entries or {}) do
            if (le.kind == "buy" or le.kind == "sell") and le.ah == kind and (le.t or 0) >= from
                and (le.id == id or (not le.id and le.name and le.name == myName)) then
                local each = (le.total and le.qty and le.qty > 0) and le.total / le.qty or le.unit
                if each and each > 0 then
                    trades[#trades + 1] = { t = le.t, p = each, buy = le.kind == "buy", qty = le.qty, char = le.char, est = not (le.total and le.qty) }
                end
            end
        end
        cur.trades = trades
        local priceNow = e and e.p or (pts[#pts] and pts[#pts].p)
        f.price:SetText(priceNow and Short(priceNow) or "-")
        -- watching live right now: what's gone while you looked
        local L = Market(kind).live and Market(kind).live[id]
        local liveTxt = ""
        if L and time() - L.seen < 120 and currentAH == kind then
            liveTxt = format("  |cff40ff40Live:|r |cffffffff%d sold|r in the last %s", L.sold, Duration(max(60, time() - L.start)))
        end
        f.sub:SetText(format("Lowest price on the %s%s%s", LABEL[kind], e and format(" - %d listed - updated %s", e.q or 0, Ago(e.t)) or " - not seen at its last scans", liveTxt))
        for _, st in ipairs(f.stats) do st.k:SetText("") st.v:SetText("") end
        if #pts < 2 then
            f.badge:Hide()
            f.move:SetText("")
            f.empty:SetText(#pts == 1 and "Only one scan in this range so far.\nEach scan of this AH adds a point." or
                "No scans of this item on the " .. LABEL[kind] .. " in this range.\nEach scan of that AH adds a point.")
            f.empty:Show()
            f.verdict:SetText("")
            cur.pts = {}
            return
        end
        f.empty:Hide()
        local first, last = pts[1], pts[#pts]
        local change = (priceNow or last.p) / first.p - 1
        cur.col = change >= 0 and GREEN or RED
        -- badge: how the price moved over the range, like a stock
        f.badge:Show()
        f.badge.bg:SetColorTexture(cur.col[1], cur.col[2], cur.col[3], 0.22)
        f.badge.text:SetText(format("%s %s%.1f%%|r", change >= 0 and "|TInterface\\Buttons\\Arrow-Up-Up:14:14:0:-2|t" or "|TInterface\\Buttons\\Arrow-Down-Up:14:14:0:2|t",
            Hex(cur.col), math.abs(change * 100)))
        f.badge:SetWidth((f.badge.text:GetStringWidth() or 60) + 16)
        local rangeLabel = "since " .. date("%a %d %b", first.t)
        for _, r in ipairs(RANGES) do if r.key == cur.range and r.secs then rangeLabel = "over the last " .. r.label end end
        if z then rangeLabel = "in this window" end
        f.move:SetText(format("%s%s%s|r %s", Hex(cur.col), change >= 0 and "+" or "-", Short(math.abs((priceNow or last.p) - first.p)), rangeLabel))
        -- scale
        local lo, hi, prices = math.huge, 0, {}
        for _, pt in ipairs(pts) do lo, hi = min(lo, pt.p), max(hi, pt.p) prices[#prices + 1] = pt.p end
        local usual = Median(prices)
        -- room for your trades too (the Lowest/Highest numbers stay the market's)
        local mlo, mhi = lo, hi
        for _, tr in ipairs(trades) do
            if tr.t >= first.t then mlo, mhi = min(mlo, tr.p), max(mhi, tr.p) end
        end
        local pad = (hi - lo) * 0.12
        if pad < 1 then pad = max(1, hi * 0.05) end
        cur.t0, cur.t1 = first.t, max(now, last.t)
        if z then cur.t0, cur.t1 = z[1], z[2] end
        pad = max(pad, (mhi - mlo) * 0.08)
        cur.lo, cur.hi = max(0, mlo - pad), mhi + pad
        -- grid with prices on the left
        local ng = 0
        for g = 0, 4 do
            local p = cur.lo + (cur.hi - cur.lo) * g / 4
            ng = ng + 1
            local gl = Get(grid, ng, function() return plot:CreateTexture(nil, "BORDER") end)
            gl:SetColorTexture(1, 1, 1, g == 0 and 0.25 or 0.08)
            gl:ClearAllPoints()
            gl:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", 0, Y(p))
            gl:SetSize(PW, 1)
            ng = ng + 1
            local lb = Get(grid, ng, function() return f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall") end)
            lb:ClearAllPoints()
            lb:SetPoint("RIGHT", plot, "BOTTOMLEFT", -6, Y(p))
            lb:SetText(Short(p))
        end
        -- dates along the bottom
        -- (finer as you zoom in: dates, then days and hours, then hours and minutes; 5 labels when zoomed)
        local nx = z and 4 or 3
        local span = cur.t1 - cur.t0
        for i = 0, nx do
            local t = cur.t0 + span * i / nx
            local lb = Get(xlabels, i + 1, function() return f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall") end)
            lb:ClearAllPoints()
            lb:SetPoint("TOP", plot, "BOTTOMLEFT", min(max(X(t), 20), PW - 20), -4)
            lb:SetText((i == nx and t >= now - 60) and "now" or (span > 2 * 86400 and date("%d %b", t)
                or (span > 6 * 3600 and date("%a %H:%M", t) or date("%H:%M", t))))
        end
        -- the line, and a soft fill under it (thin columns)
        local c = cur.col
        local nl, nf = 0, 0
        local function ylerp(x)
            for i = 2, #pts do
                local x1, x2 = X(pts[i - 1].t), X(pts[i].t)
                if x <= x2 then
                    local k = x2 > x1 and (x - x1) / (x2 - x1) or 1
                    return Y(pts[i - 1].p) + (Y(pts[i].p) - Y(pts[i - 1].p)) * k
                end
            end
            return Y(pts[#pts].p)
        end
        for i = 2, #pts do
            if plot.CreateLine then
                nl = nl + 1
                local ln = Get(lines, nl, function() return plot:CreateLine(nil, "ARTWORK") end)
                ln:SetThickness(2)
                ln:SetColorTexture(c[1], c[2], c[3], 1)
                ln:SetStartPoint("BOTTOMLEFT", plot, X(pts[i - 1].t), Y(pts[i - 1].p))
                ln:SetEndPoint("BOTTOMLEFT", plot, X(pts[i].t), Y(pts[i].p))
            end
        end
        -- the price now runs on to "now" (flat: nothing new seen since the last scan)
        if plot.CreateLine and X(now) - X(last.t) > 2 then
            nl = nl + 1
            local ln = Get(lines, nl, function() return plot:CreateLine(nil, "ARTWORK") end)
            ln:SetThickness(2)
            ln:SetColorTexture(c[1], c[2], c[3], 0.5)
            ln:SetStartPoint("BOTTOMLEFT", plot, X(last.t), Y(last.p))
            ln:SetEndPoint("BOTTOMLEFT", plot, X(now), Y(last.p))
        end
        local x0, x1 = max(0, X(first.t)), min(PW, X(now))
        for x = x0, x1, 3 do
            nf = nf + 1
            local col = Get(fills, nf, function() return plot:CreateTexture(nil, "BACKGROUND") end)
            local y = x > X(last.t) and Y(last.p) or ylerp(x)
            col:SetColorTexture(c[1], c[2], c[3], 0.13)
            col:ClearAllPoints()
            col:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", x, 0)
            col:SetSize(3, max(1, y))
        end
        -- the usual price: a dashed line
        local yu = Y(usual)
        for x = 0, PW - 6, 10 do
            nf = nf + 1
            local d = Get(fills, nf, function() return plot:CreateTexture(nil, "ARTWORK") end)
            d:SetColorTexture(1, 1, 1, 0.35)
            d:ClearAllPoints()
            d:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", x, yu)
            d:SetSize(5, 1)
        end
        ng = ng + 1
        local ul = Get(grid, ng, function() return plot:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall") end)
        ul:ClearAllPoints()
        ul:SetPoint("BOTTOMRIGHT", plot, "BOTTOMRIGHT", -2, yu + 2)
        ul:SetText("usual " .. Short(usual))
        -- sold between points (quick scans: listings gone, which can include some that expired)
        local maxS = 0
        for _, pt in ipairs(inRange) do maxS = max(maxS, pt.s or 0) end
        if maxS > 0 then
            -- full scans' verdict on this item's vanished listings (bought, or relisted/expired)
            local vv = Market(kind).vel and Market(kind).vel[id]
            local noBuyers = vv and (vv.fn or 0) >= 2 and (vv.bf or 1) < 0.1 and not vv.rp
            for i, pt in ipairs(inRange) do
                if (pt.s or 0) > 0 and X(pt.t) >= -2 and X(pt.t) <= PW + 2 then
                    -- a bar to hover: how many, between which scans, at what price
                    local b = Get(bars, i, function()
                        local hb = CreateFrame("Frame", nil, vol)
                        hb.tex = hb:CreateTexture(nil, "ARTWORK")
                        hb.tex:SetColorTexture(0.55, 0.6, 0.7, 0.75)
                        hb:EnableMouse(true)
                        hb:SetScript("OnEnter", function(self)
                            local q = self.pt
                            if not q then return end
                            self.tex:SetColorTexture(0.8, 0.85, 1, 1)
                            GameTooltip:SetOwner(self, "ANCHOR_TOP")
                            GameTooltip:AddLine(format("~%d sold", q.s), 1, 1, 1)
                            GameTooltip:AddLine(self.prevT and format("between %s and %s", date("%a %H:%M", self.prevT), date("%a %H:%M", q.t))
                                or ("up to " .. date("%a %H:%M", q.t)), 0.8, 0.8, 0.8)
                            GameTooltip:AddLine(format("lowest price then: %s, %d listed after", q.q > 0 and Short(q.p) or "sold out", q.q or 0), 0.8, 0.8, 0.8)
                            if self.noBuyers then
                                GameTooltip:AddLine("Full scans saw almost none of this item's vanished listings bought - this is most likely relisted or expired, not sold.", 1, 0.5, 0.5, true)
                            else
                                GameTooltip:AddLine("Listings gone between the two scans (full scans tell sales from expiries; quick scans estimate).", 0.6, 0.6, 0.6, true)
                            end
                            GameTooltip:Show()
                        end)
                        hb:SetScript("OnLeave", function(self)
                            self.tex:SetColorTexture(0.55, 0.6, 0.7, 0.75)
                            GameTooltip:Hide()
                        end)
                        return hb
                    end)
                    b.pt, b.prevT, b.noBuyers = pt, inRange[i - 1] and inRange[i - 1].t, noBuyers
                    b:ClearAllPoints()
                    b:SetPoint("BOTTOM", vol, "BOTTOMLEFT", max(4, X(pt.t)), 0)
                    b:SetSize(10, VH) -- the hover area: the bar's full height, a bit wider than the bar
                    b.tex:ClearAllPoints()
                    b.tex:SetPoint("BOTTOM", b, "BOTTOM", 0, 0)
                    b.tex:SetSize(4, max(1, pt.s / maxS * VH))
                end
            end
            f.volLabel:SetText(format("sold\n|cffffffff%d|r max", maxS))
        else
            f.volLabel:SetText("sold\nnone seen")
        end
        -- your trades: a dot where you bought (B) or sold (S), at the price each; hover for the details
        local nm, nb, ns, sb, ss, qb, qs = 0, 0, 0, 0, 0, 0, 0
        for _, tr in ipairs(trades) do
            if tr.t >= cur.t0 and tr.t <= cur.t1 then
                nm = nm + 1
                local m = Get(Chart.marks, nm, function()
                    local fr = CreateFrame("Frame", nil, plot)
                    fr:SetSize(11, 11)
                    fr.rim = fr:CreateTexture(nil, "ARTWORK")
                    fr.rim:SetAllPoints()
                    fr.rim:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
                    fr.rim:SetVertexColor(0, 0, 0, 0.9)
                    fr.dot = fr:CreateTexture(nil, "OVERLAY")
                    fr.dot:SetPoint("TOPLEFT", 2, -2)
                    fr.dot:SetPoint("BOTTOMRIGHT", -2, 2)
                    fr.dot:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
                    fr.letter = fr:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
                    fr.letter:SetPoint("BOTTOM", fr, "TOP", 0, 0)
                    fr:EnableMouse(true)
                    fr:SetScript("OnEnter", function(self)
                        local t = self.tr
                        if not t then return end
                        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                        GameTooltip:AddLine(format("%s%s|r%s at %s each%s", t.buy and "|cff59a6ff" or "|cffffd100", t.buy and "You bought" or "You sold",
                            t.qty and (" " .. t.qty) or "", Short(t.p), t.est and " |cff888888(your listing price; the mail has the exact amount)|r" or ""), 1, 1, 1, true)
                        GameTooltip:AddLine(format("%s%s", date("%a %d %b %H:%M", t.t), t.char and (" - " .. t.char:gsub("%-$", "")) or ""), 0.7, 0.7, 0.7)
                        GameTooltip:Show()
                    end)
                    fr:SetScript("OnLeave", GameTooltip_Hide)
                    return fr
                end)
                m.tr = tr
                m:SetFrameLevel((plot:GetFrameLevel() or 1) + 5)
                if tr.buy then m.dot:SetVertexColor(0.35, 0.65, 1) else m.dot:SetVertexColor(1, 0.82, 0.1) end
                m.letter:SetText(tr.buy and "|cff59a6ffB|r" or "|cffffd100S|r")
                m:ClearAllPoints()
                m:SetPoint("CENTER", plot, "BOTTOMLEFT", X(tr.t), Y(tr.p))
                local q = tr.qty or 1
                if tr.buy then nb, sb, qb = nb + 1, sb + tr.p * q, qb + q else ns, ss, qs = ns + 1, ss + tr.p * q, qs + q end
            end
        end
        -- the verdict, in plain words
        local vsUsual = (priceNow or last.p) / usual - 1
        local verdict
        if vsUsual <= -0.15 then
            verdict = format("|cff40ff40Dip: %.0f%% below its usual price.|r A good moment to buy, if it climbs back to ~%s you'd make %s each before the AH cut.",
                -vsUsual * 100, Short(usual), Short(usual - (priceNow or last.p)))
        elseif vsUsual >= 0.15 then
            verdict = format("|cffff8080Pricey: %.0f%% above its usual price.|r A better moment to sell than to buy.", vsUsual * 100)
        else
            verdict = format("|cffffd100About normal|r (%s%.0f%% vs usual). No special deal right now.", vsUsual >= 0 and "+" or "-", math.abs(vsUsual * 100))
        end
        if #pts < 5 then verdict = verdict .. " |cff888888(few scans yet - more make this surer)|r" end
        if nb + ns > 0 then
            verdict = verdict .. "\n|cffccccccYou here:|r" .. (nb > 0 and format(" |cff59a6ffbought %d at %s avg|r", qb, Short(sb / qb)) or "")
                .. (nb > 0 and ns > 0 and "," or "") .. (ns > 0 and format(" |cffffd100sold %d at %s avg|r", qs, Short(ss / qs)) or "")
        end
        f.verdict:SetText(verdict)
        -- key numbers
        local v = Market(kind).vel and Market(kind).vel[id]
        local flow = Flow.Text(kind, id)
        local S = {
            { "Lowest", Short(lo) }, { "Highest", Short(hi) }, { "Usual", Short(usual) },
            { "Listed now", e and tostring(e.q or 0) or "-" },
            { "Sells", flow and (flow:match("^(~?[%d%.]+/%a+)") or flow) or "not known yet" },
            { "Buyers paid", (v and v.rp) and Short(v.rp) or "not seen yet" },
            { "Scans shown", tostring(#pts) },
            { "Other AH now", (function() local o = Entry(kind == "Faction" and "Neutral" or "Faction", id) return o and Short(o.p) or "-" end)() },
            { "Range", rangeLabel:gsub("^over the last ", ""):gsub("^since ", "since ") },
        }
        -- how long it takes to sell on this AH: the market (full scans: listing to purchase) and you
        local mkt, mN = Flow.SaleTime(kind, id)
        local st = DB.itemStats and StatsAll and StatsAll()[NameOf(id)]
        local own, oN = SellSpeed(st, kind)
        local rateTxt = st and SellRate(st, kind)
        S[#S + 1] = { "Sells in", mkt and format("~%s%s", Duration(mkt), (mN or 0) < 3 and " |cff888888?|r" or "") or "not seen yet" }
        S[#S + 1] = { "You sell in", own and format("~%s |cff888888(%d)|r", Duration(own), oN) or "-" }
        local kk = kind == "Faction" and "_F" or "_N"
        S[#S + 1] = { "Your sell rate", rateTxt and format("%s |cff888888(%d sold)|r", rateTxt, st["sold" .. kk] or 0)
            or ((st and (st["posted" .. kk] or 0) > 0) and "|cff888888none finished|r" or "-") }
        for i, st in ipairs(f.stats) do
            st.k:SetText(S[i][1])
            st.v:SetText(S[i][2])
        end
    end

    function Chart.Redraw() if f and cur.id then Draw() end end
    function Chart.ZoomWindow() return cur.zoom, cur.f0, cur.f1 end
    function Chart.barsDebug() return bars end
    -- the chart, when it's open, switches to this item (same AH tab and range)
    function Chart.Follow(id)
        if not (f and f:IsShown() and id) or cur.id == id then return end
        cur = { id = id, kind = cur.kind or currentAH or "Faction", range = cur.range or "all" }
        Draw()
    end

    function Chart.Show(id, kind)
        if not id then return end
        if not f then Build() end
        if Flip.Front then Flip.Front("ForeverPricesChart") end -- (asked for: in front, even if it was behind the AH)
        -- the AH you're at first; otherwise the one with more history of this item
        local k = kind or currentAH
        if not k then
            k = (#Series.Get("Neutral", id) > #Series.Get("Faction", id)) and "Neutral" or "Faction"
        end
        cur = { id = id, kind = k, range = (cur and cur.range) or "all" }
        Draw()
        f:Show()
    end

    function Chart.Refresh(id)
        if f and f:IsShown() and cur.id and (not id or id == cur.id) then Draw() end
        if id and Chart.favWin and Chart.favWin:IsShown() and Chart.IsFav(id) then Chart.FavDraw() end
    end

    ------------------------------------------------------------------ favourites and price alerts
    -- DB.favs[id] = { below = copper, above = copper, firedB, firedA } - like a stock watchlist
    function Chart.IsFav(id) return id and DB.favs and DB.favs[id] ~= nil end
    -- Favourites are account-wide (every character, and both PCs through cloud sync: the newer change
    -- wins, removals included - DB.favGone[id] = when). The game's own AH favourites (the star in its
    -- lists, kept per character) follow the same list both ways.
    function Chart.ToggleFav(id, on, quiet)
        DB.favs = DB.favs or {}
        DB.favGone = DB.favGone or {}
        if on == nil then on = not DB.favs[id] end
        if not on and DB.favs[id] then
            DB.favs[id] = nil
            DB.favGone[id] = time()
            if not quiet then Print(ColorName(id) .. " removed from your favorites.") end
        elseif on and not DB.favs[id] then
            DB.favs[id] = { t = time() }
            DB.favGone[id] = nil
            if not quiet then Print(ColorName(id) .. " added to your favorites (all your characters; Favorites tab at the AH, with price alerts).") end
        end
        -- a star you clicked goes to the game's favourites now; ones added by themselves (often several
        -- at once) are copied one at a time by Chart.SyncNative
        if not quiet then Chart.NativeFav(id, on) end
        if not on then for _, done in pairs(DB.favNative or {}) do done[id] = nil end end
        if on and quiet and AuctionHouseFrame and AuctionHouseFrame:IsShown() then
            C_Timer.After(1, function() if Chart.SyncNative then pcall(Chart.SyncNative) end end)
        end
        if Chart.favWin and Chart.favWin:IsShown() then Chart.FavDraw() end
    end

    -- Items you post often become favourites by themselves: posted 3+ separate times (an hour or more
    -- apart) in the last 14 days. One you've removed stays removed.
    function Chart.AutoFav()
        local L = DB.ledger
        if not (L and L.entries) then return end
        local since, times = time() - 14 * 86400, {}
        for _, e in ipairs(L.entries) do
            if e.kind == "post" and e.id and (e.t or 0) >= since then
                local tl = times[e.id]
                if not tl then tl = {} times[e.id] = tl end
                tl[#tl + 1] = e.t
            end
        end
        local added = {}
        for id, tl in pairs(times) do
            if not (DB.favs and DB.favs[id]) and not (DB.favGone and DB.favGone[id]) and ItemQuality(id) ~= 0 then
                table.sort(tl)
                local n, last = 0, nil
                for _, t in ipairs(tl) do
                    if not last or t - last >= 3600 then n, last = n + 1, t end
                end
                if n >= 3 then
                    Chart.ToggleFav(id, true, true)
                    DB.favs[id].auto = true
                    added[#added + 1] = ColorName(id)
                end
            end
        end
        if #added > 0 then
            Print(format("Added to your favorites because you post %s often: %s. (Click the star to remove; it won't come back.)",
                #added == 1 and "it" or "them", table.concat(added, ", ")))
        end
    end

    -- the game's own AH favourite for an item, set to match ours (only while the AH is open)
    function Chart.NativeFav(id, on)
        local A = C_AuctionHouse
        if not (A and A.SetFavoriteItem and A.MakeItemKey and A.IsFavoriteItem and AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
        local ok, key = pcall(A.MakeItemKey, id)
        if not ok or not key then return end
        local okF, isFav = pcall(A.IsFavoriteItem, key)
        if okF and isFav ~= on then
            Chart.mirroring = true
            pcall(A.SetFavoriteItem, key, on)
            Chart.mirroring = false
        end
    end
    -- at the AH: the game's favourites on this character get everything on the account-wide list,
    -- and a star clicked in the game's own lists changes the account-wide list too
    -- Each change to the game's favourites makes the Buy tab search its favourites again; a burst of them
    -- as the AH opens left the window stuck on 'Searching...'. So: a few seconds after it opens, one a
    -- second, commodities only (an equipment key without its item level isn't the one the game stores),
    -- and each item only once per character.
    -- Worth starring in the game's own favourites (what the AH shows when it opens): a batch brings at least
    -- your minimum a flip on one of the AHs (its price after the cut, x up to a batch if it stacks). Your
    -- favourites list keeps everything; only the game's stars follow this, and come back when it rises.
    function Chart.NativeWorth(id)
        local m = DB.settings.minFlip or 0
        if m <= 0 then return true end
        local seen = false
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            local e = Entry(kind, id)
            if e and e.p then
                seen = true
                if Flip.OK(id, e.p * (1 - CUT[kind]), e.q) then return true end
            end
        end
        return not seen -- no price on either AH: left as it is
    end

    function Chart.SyncNative()
        local me = CharName and CharName() or (UnitName("player") or "?")
        DB.favNative = DB.favNative or {}
        DB.favNative[me] = DB.favNative[me] or {}
        local done = DB.favNative[me] -- true: starred by us; "low": unstarred for being under your minimum
        local todo = {}
        for id in pairs(DB.favs or {}) do
            local want = Chart.NativeWorth(id)
            -- ("user": you starred it yourself in the game's lists - yours to keep, whatever it's worth)
            if done[id] ~= "user" and ((want and done[id] ~= true) or (not want and done[id] ~= "low" and done[id] ~= "gear")) then
                local ok, st = pcall(C_AuctionHouse.GetItemCommodityStatus, id)
                if ok and st == 2 then todo[#todo + 1] = { id = id, on = want }
                elseif ok and st == 1 then done[id] = "gear" end -- 1: equipment, left alone
            end
        end
        Chart.syncGen = (Chart.syncGen or 0) + 1
        local gen = Chart.syncGen
        local function step(i)
            if gen ~= Chart.syncGen or not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
            local job = todo[i]
            if not job then return end
            Chart.NativeFav(job.id, job.on)
            done[job.id] = job.on and true or "low"
            C_Timer.After(1, function() step(i + 1) end)
        end
        if #todo > 0 then C_Timer.After(4, function() step(1) end) end
        if not Chart.nativeHooked and C_AuctionHouse and C_AuctionHouse.SetFavoriteItem then
            Chart.nativeHooked = true
            hooksecurefunc(C_AuctionHouse, "SetFavoriteItem", function(itemKey, setFav)
                if Chart.mirroring or type(itemKey) ~= "table" or not itemKey.itemID then return end
                pcall(Chart.ToggleFav, itemKey.itemID, setFav and true or false, true)
                if setFav then
                    local me = CharName and CharName() or (UnitName("player") or "?")
                    DB.favNative = DB.favNative or {}
                    DB.favNative[me] = DB.favNative[me] or {}
                    DB.favNative[me][itemKey.itemID] = "user"
                end
            end)
        end
    end

    -- "1g 50s", "1g50s20c", "75s", "1.5g", "120" (copper) -> copper
    function Chart.ParseMoney(text)
        text = (text or ""):lower():gsub("%s", "")
        if text == "" then return nil end
        local total, any = 0, false
        for num, unit in text:gmatch("([%d%.]+)([gsc]?)") do
            local n = tonumber(num)
            if n then
                any = true
                total = total + n * (unit == "g" and 10000 or (unit == "s" and 100 or 1))
            end
        end
        return any and floor(total + 0.5) or nil
    end

    -- A favourite's price crossed your alert: chat, a raid-warning line and a sound. Fires once per
    -- crossing - armed again when the price goes back past it.
    function Chart.Alerts(kind, id)
        local fav = DB.favs and DB.favs[id]
        local e = fav and Entry(kind, id)
        if not e then return end
        local p = e.p
        local function fire(text)
            Print(text)
            if RaidNotice_AddMessage and RaidWarningFrame then
                pcall(RaidNotice_AddMessage, RaidWarningFrame, text:gsub("|T.-|t", ""), ChatTypeInfo and ChatTypeInfo["RAID_WARNING"] or { r = 1, g = 0.8, b = 0 })
            end
            if PlaySound then pcall(PlaySound, (SOUNDKIT and SOUNDKIT.RAID_WARNING) or 8959) end
        end
        if fav.below then
            if p <= fav.below and not fav.firedB then
                fav.firedB = true
                fire(format("|cff40ff40Buy alert:|r %s is %s on the %s (your alert: below %s).", ColorName(id), Money(p), LABEL[kind], Money(fav.below)))
            elseif p > fav.below * 1.02 then fav.firedB = nil end
        end
        if fav.above then
            if p >= fav.above and not fav.firedA then
                fav.firedA = true
                fire(format("|cffff8080Sell alert:|r %s is %s on the %s (your alert: above %s).", ColorName(id), Money(p), LABEL[kind], Money(fav.above)))
            elseif p < fav.above * 0.98 then fav.firedA = nil end
        end
    end
    -- after a scan: every favourite on that AH
    function Chart.AlertsAll(kind)
        for id in pairs(DB.favs or {}) do pcall(Chart.Alerts, kind, id) end
        if Chart.favWin and Chart.favWin:IsShown() then Chart.FavDraw() end
    end

    -- go to the Buy page and look the item up
    function Chart.Find(id)
        local name = NameOf(id) or GetItemInfo(id)
        if not (name and AuctionHouseFrame) then return end
        if AuctionHouseFrame.SetDisplayMode and AuctionHouseFrameDisplayMode then
            pcall(AuctionHouseFrame.SetDisplayMode, AuctionHouseFrame, AuctionHouseFrameDisplayMode.Buy)
        end
        local bar = AuctionHouseFrame.SearchBar
        local box = bar and bar.SearchBox
        if box then
            box:SetText(name)
            if bar.StartSearch then pcall(bar.StartSearch, bar) end
        end
    end

    -- the FP Favorites list: each favourite with its price now, how that compares to usual, a small
    -- price line, the other AH and your alerts. Click a row: find it on the Buy page.
    local FROWS = 14
    local function Spark(row, kind, id)
        for _, l in ipairs(row.spark) do l:Hide() end
        local pts = {}
        for _, pt in ipairs(Series.Get(kind, id)) do if pt.q > 0 then pts[#pts + 1] = pt end end
        if #pts < 2 or not row.sparkF.CreateLine then return end
        local from = max(1, #pts - 20)
        local lo, hi = math.huge, 0
        for i = from, #pts do lo, hi = min(lo, pts[i].p), max(hi, pts[i].p) end
        if hi <= lo then hi = lo + 1 end
        local up = pts[#pts].p >= pts[from].p
        local n = #pts - from
        for i = from + 1, #pts do
            local k = i - from
            local l = row.spark[k]
            if not l then l = row.sparkF:CreateLine(nil, "ARTWORK") l:SetThickness(1.5) row.spark[k] = l end
            l:SetColorTexture(up and GREEN[1] or RED[1], up and GREEN[2] or RED[2], up and GREEN[3] or RED[3], 1)
            l:SetStartPoint("BOTTOMLEFT", row.sparkF, (k - 1) / n * 60, (pts[i - 1].p - lo) / (hi - lo) * 16)
            l:SetEndPoint("BOTTOMLEFT", row.sparkF, k / n * 60, (pts[i].p - lo) / (hi - lo) * 16)
            l:Show()
        end
    end

    function Chart.FavDraw()
        local w = Chart.favWin
        if not w then return end
        local kind = currentAH or "Faction"
        local other = kind == "Faction" and "Neutral" or "Faction"
        local list = {}
        for id in pairs(DB.favs or {}) do list[#list + 1] = id end
        table.sort(list, function(a, b) return (NameOf(a) or "") < (NameOf(b) or "") end)
        w.title:SetText(format("Favorites - %s", LABEL[kind]))
        w.offset = min(w.offset or 0, max(0, #list - FROWS))
        for i = 1, FROWS do
            local row, id = w.rows[i], list[i + w.offset]
            row.id = id
            if id then
                local e = Entry(kind, id)
                local prices = {}
                for _, pt in ipairs(Series.Get(kind, id)) do if pt.q > 0 then prices[#prices + 1] = pt.p end end
                local usual = Median(prices)
                row.name:SetText(ColorName(id))
                row.price:SetText(e and Short(e.p) or "|cff888888-|r")
                if e and usual and #prices >= 3 then
                    local d = e.p / usual - 1
                    row.vs:SetText(format("%s%s%.0f%%|r", d >= 0 and Hex(GREEN) or Hex(RED), d >= 0 and "+" or "-", math.abs(d * 100)))
                else
                    row.vs:SetText("|cff888888new|r")
                end
                local o = Entry(other, id)
                row.other:SetText(o and Short(o.p) or "|cff888888-|r")
                local fav = DB.favs[id]
                row.alert:SetText((fav.below and ("|cff40ff40<" .. Short(fav.below) .. "|r") or "") .. ((fav.below and fav.above) and " " or "")
                    .. (fav.above and ("|cffff8080>" .. Short(fav.above) .. "|r") or "") .. ((fav.below or fav.above) and "" or "|cff888888set|r"))
                Spark(row, kind, id)
                row:Show()
            else
                row:Hide()
            end
        end
        w.empty:SetShown(#list == 0)
    end

    -- small editor: alert below / above for one favourite
    local function EditAlerts(id, anchor)
        local ed = Chart.alertEd
        if not ed then
            ed = CreateFrame("Frame", "ForeverPricesAlertEdit", UIParent, "BackdropTemplate")
            ed:SetSize(250, 110)
            ed:SetFrameStrata("TOOLTIP")
            if ed.SetBackdrop then
                ed:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                    insets = { left = 3, right = 3, top = 3, bottom = 3 } })
                ed:SetBackdropColor(0.08, 0.08, 0.1, 0.97)
            end
            ed.title = ed:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            ed.title:SetPoint("TOPLEFT", 10, -8)
            local function box(label, y)
                local l = ed:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                l:SetPoint("TOPLEFT", 10, y)
                l:SetText(label)
                local b = CreateFrame("EditBox", nil, ed, "InputBoxTemplate")
                b:SetSize(90, 18)
                b:SetPoint("TOPRIGHT", -12, y + 3)
                b:SetAutoFocus(false)
                b:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
                return b
            end
            ed.below = box("|cff40ff40Buy alert|r: below", -30)
            ed.above = box("|cffff8080Sell alert|r: above", -54)
            local save = CreateFrame("Button", nil, ed, "UIPanelButtonTemplate")
            save:SetSize(70, 20)
            save:SetPoint("BOTTOMRIGHT", -10, 8)
            save:SetText("Save")
            save:SetScript("OnClick", function()
                local fav = DB.favs and DB.favs[ed.id]
                if fav then
                    fav.below, fav.above = Chart.ParseMoney(ed.below:GetText()), Chart.ParseMoney(ed.above:GetText())
                    fav.t = time()
                    fav.firedB, fav.firedA = nil, nil
                    Print(format("Alerts for %s: %s%s", ColorName(ed.id), fav.below and ("buy below " .. Money(fav.below)) or "",
                        fav.above and ((fav.below and ", " or "") .. "sell above " .. Money(fav.above)) or ((fav.below and "") or "none")))
                    pcall(Chart.Alerts, currentAH or "Faction", ed.id)
                end
                ed:Hide()
                Chart.FavDraw()
            end)
            local cancel = CreateFrame("Button", nil, ed, "UIPanelButtonTemplate")
            cancel:SetSize(70, 20)
            cancel:SetPoint("RIGHT", save, "LEFT", -6, 0)
            cancel:SetText("Cancel")
            cancel:SetScript("OnClick", function() ed:Hide() end)
            local hint = ed:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
            hint:SetPoint("BOTTOMLEFT", 10, 12)
            hint:SetText("e.g. 1g 50s - empty: off")
            Chart.alertEd = ed
        end
        local fav = DB.favs[id]
        ed.id = id
        ed.title:SetText(ColorName(id))
        ed.below:SetText(fav.below and GetCoinText and GetCoinText(fav.below, " "):gsub(" Gold", "g"):gsub(" Silver", "s"):gsub(" Copper", "c") or (fav.below and tostring(fav.below) .. "c") or "")
        ed.above:SetText(fav.above and GetCoinText and GetCoinText(fav.above, " "):gsub(" Gold", "g"):gsub(" Silver", "s"):gsub(" Copper", "c") or (fav.above and tostring(fav.above) .. "c") or "")
        ed:ClearAllPoints()
        ed:SetPoint("TOPLEFT", anchor, "TOPRIGHT", 6, 0)
        ed:Show()
    end

    -- A small star on the top-left corner of the item you're pointing at (bags, AH lists, the bank...):
    -- click it to add or remove a favourite as you go. Lit when it's a favourite. It goes away when
    -- the mouse leaves both the item and the star.
    function Chart.HoverStar(tt, id)
        local owner = tt:GetOwner()
        if not (owner and owner.IsMouseOver and owner.GetObjectType and owner:IsVisible()) then return end
        local ot = owner:GetObjectType()
        if ot ~= "Button" and ot ~= "ItemButton" and ot ~= "CheckButton" then return end
        local w, h = owner:GetWidth() or 0, owner:GetHeight() or 0
        if w < 16 or h < 14 or w > 700 then return end
        local st = Chart.hoverStar
        if not st then
            st = CreateFrame("Button", "ForeverPricesHoverStar", UIParent)
            st:SetSize(15, 15)
            st:SetFrameStrata("TOOLTIP")
            st.tex = st:CreateTexture(nil, "OVERLAY")
            st.tex:SetAllPoints()
            if not (st.tex.SetAtlas and pcall(st.tex.SetAtlas, st.tex, "auctionhouse-icon-favorite")) then
                st.tex:SetTexture("Interface\\Common\\ReputationStar")
                st.tex:SetTexCoord(0, 0.5, 0, 0.5)
            end
            function st:Paint()
                local fav = Chart.IsFav(self.id)
                self.tex:SetDesaturated(not fav)
                self.tex:SetAlpha(fav and 1 or (self:IsMouseOver() and 0.9 or 0.55))
            end
            st:SetScript("OnClick", function(self)
                if self.id then Chart.ToggleFav(self.id) self:Paint() end
            end)
            st:SetScript("OnEnter", function(self)
                self:Paint()
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:AddLine(Chart.IsFav(self.id) and "Favorite - click to remove" or "Click: add to favorites")
                GameTooltip:AddLine("Favorites: the Favorites tab at the AH, with price alerts.", 0.7, 0.7, 0.7, true)
                GameTooltip:Show()
            end)
            st:SetScript("OnLeave", function(self) GameTooltip:Hide() self:Paint() end)
            st:SetScript("OnUpdate", function(self)
                local o = self.owner
                if not (o and o:IsVisible() and (o:IsMouseOver() or self:IsMouseOver())) then self:Hide() end
            end)
            Chart.hoverStar = st
        end
        if st.owner == owner and st.id == id and st:IsShown() then return end
        st.owner, st.id = owner, id
        st:ClearAllPoints()
        st:SetPoint("TOPLEFT", owner, "TOPLEFT", -3, 3)
        st:Paint()
        st:Show()
    end

    -- A "Favorites" tab next to Buy / Sell / Auctions, built like the game's own: the AH shows the pages a
    -- tab lists and hides the ones it knows, so our page is shown by the tab and hidden by us when
    -- another tab is picked.
    local FAVMODE = { "ForeverPricesFavs" }
    function Chart.SetupFavTab()
        if Chart.favTab or not (AuctionHouseFrame and AuctionHouseFrame.Tabs and AuctionHouseFrame.SetDisplayMode) then return end
        local AHF = AuctionHouseFrame
        local last = AHF.Tabs[#AHF.Tabs]
        local ok, tab = pcall(CreateFrame, "Button", "ForeverPricesFavTab", AHF, "AuctionHouseFrameDisplayModeTabTemplate")
        if not ok or not tab then return end
        tab:SetText("Favorites")
        tab.displayMode = FAVMODE
        tab:ClearAllPoints()
        tab:SetPoint("LEFT", last, "RIGHT", -15, 0)
        if PanelTemplates_SetNumTabs then PanelTemplates_SetNumTabs(AHF, #AHF.Tabs) end
        if AHF.tabsForDisplayMode then AHF.tabsForDisplayMode[FAVMODE] = #AHF.Tabs end
        if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, tab, 20, nil, 70) end
        Chart.favTab = tab
        Chart.BuildFav()
        AHF.ForeverPricesFavs = Chart.favWin
        hooksecurefunc(AHF, "SetDisplayMode", function(_, mode)
            if mode ~= FAVMODE and Chart.favWin then Chart.favWin:Hide() end
        end)
    end


    -- The AH's Top Sellers tab: like the AH's own Buy page - categories down the left (All, Weapons,
    -- Armor, Consumables, Trade Goods...; pick one to see its sub-categories), the top sellers list on
    -- the right with our sorting. "Top: Faction" = what to buy on the Neutral AH and sell on the
    -- Faction AH (the Neutral AH's list), "Top: Neutral" the other way round.
    local TOPMODE = { "ForeverPricesTopTab" }

    -- copy a frame's own pictures (textures, with their places) onto another frame; returns how many
    function Flip.CloneArt(src, dst)
        if type(src) ~= "table" or type(src.GetRegions) ~= "function" then return 0 end
        local map, list = {}, {}
        for _, r in ipairs({ src:GetRegions() }) do
            if type(r) == "table" and r.IsObjectType and r:IsObjectType("Texture") and r:IsShown() then
                local layer, sub = r:GetDrawLayer()
                local t = dst:CreateTexture(nil, layer or "BACKGROUND", nil, sub)
                local atlas = r.GetAtlas and r:GetAtlas()
                if atlas and atlas ~= "" then
                    t:SetAtlas(atlas)
                else
                    t:SetTexture(r:GetTexture())
                    t:SetTexCoord(r:GetTexCoord())
                end
                t:SetVertexColor(r:GetVertexColor())
                t:SetAlpha(r:GetAlpha() or 1)
                if r.GetHorizTile and t.SetHorizTile then t:SetHorizTile(r:GetHorizTile()) t:SetVertTile(r:GetVertTile()) end
                if r.GetBlendMode then t:SetBlendMode(r:GetBlendMode()) end
                map[r] = t
                list[#list + 1] = r
            end
        end
        for _, r in ipairs(list) do
            local t = map[r]
            local w, h = r:GetSize()
            if w and h and w > 0 and h > 0 then t:SetSize(w, h) end
            local np = r:GetNumPoints() or 0
            if np == 0 then t:SetAllPoints(dst) end
            for i = 1, np do
                local p, rel, rp, x, y = r:GetPoint(i)
                rel = (rel and map[rel]) or dst
                t:SetPoint(p, rel, rp, x, y)
            end
        end
        return #list
    end
    local CAT_ORDER = { 2, 4, 1, 0, 7, 6, 9, 12, 15 } -- the AH's own order: weapons, armor, containers...
    function Flip.TopTabSetup()
        if Flip.topTab or not (AuctionHouseFrame and AuctionHouseFrame.Tabs and AuctionHouseFrame.SetDisplayMode) then return end
        local AHF = AuctionHouseFrame
        local last = AHF.Tabs[#AHF.Tabs]
        local ok, tab = pcall(CreateFrame, "Button", "ForeverPricesTopTabButton", AHF, "AuctionHouseFrameDisplayModeTabTemplate")
        if not ok or not tab then return end
        tab:SetText("Top Sellers")
        tab.displayMode = TOPMODE
        tab:ClearAllPoints()
        tab:SetPoint("LEFT", last, "RIGHT", -15, 0)
        if PanelTemplates_SetNumTabs then PanelTemplates_SetNumTabs(AHF, #AHF.Tabs) end
        if AHF.tabsForDisplayMode then AHF.tabsForDisplayMode[TOPMODE] = #AHF.Tabs end
        if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, tab, 20, nil, 80) end
        Flip.topTab = tab
        -- the Buy page's own category list, shown on this tab as well (same look, same sub-categories)
        Flip.blizzCats = type(AHF.CategoriesList) == "table" and AHF.CategoriesList.IsShown and true or false
        if Flip.blizzCats then table.insert(TOPMODE, 1, "CategoriesList") end
        local w = Flip.BuildTopTab()
        AHF.ForeverPricesTopTab = w
        hooksecurefunc(AHF, "SetDisplayMode", function(self, mode)
            if mode == TOPMODE then Flip.onTopTab = true Flip.TopTabDraw() return end
            if self.displayMode == TOPMODE then return end -- (already switched back here meanwhile)
            -- a category clicked in the game's list while on this tab: the game goes to its Buy page
            -- with it - come straight back here, with the list showing that category
            if Flip.onTopTab and Flip.catClickAt and GetTime() - Flip.catClickAt < 1.5 then
                Flip.catClickAt = nil
                self:SetDisplayMode(TOPMODE)
                return
            end
            Flip.onTopTab = false
            if w then w:Hide() end
        end)
        -- a press on the game's category list while this tab is open (noted before the game acts on it)
        if Flip.blizzCats then
            local ev = CreateFrame("Frame")
            ev:RegisterEvent("GLOBAL_MOUSE_DOWN")
            ev:SetScript("OnEvent", function()
                if not (Flip.onTopTab and w:IsShown()) then return end
                local cl = AHF.CategoriesList
                local fr = GetMouseFoci and (GetMouseFoci() or {})[1] or (GetMouseFocus and GetMouseFocus())
                local depth = 0
                while type(fr) == "table" and depth < 12 do
                    if fr == cl then Flip.catClickAt = GetTime() return end
                    fr = fr.GetParent and fr:GetParent() or nil
                    depth = depth + 1
                end
            end)
        end
    end

    function Flip.BuildTopTab()
        if Flip.topWin then return Flip.topWin end
        local AHF = AuctionHouseFrame
        local area = AHF and AHF.AuctionsFrame
        local w = CreateFrame("Frame", "ForeverPricesTopTab", AHF or UIParent, "BackdropTemplate")
        local brf = AHF and AHF.BrowseResultsFrame
        if Flip.blizzCats and type(brf) == "table" then
            -- where the Buy page has its search bar and results, next to the game's category list
            local bar = type(AHF.SearchBar) == "table" and AHF.SearchBar or brf
            w:SetPoint("TOPLEFT", brf, "TOPLEFT", 0, 0)
            w:SetPoint("TOP", bar, "TOP", 0, 2)
            w:SetPoint("BOTTOMRIGHT", brf, "BOTTOMRIGHT", 0, 0)
        elseif area then w:SetAllPoints(area) else w:SetSize(820, 520) w:SetPoint("CENTER") end
        if w.SetBackdrop and not Flip.blizzCats then
            w:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
            w:SetBackdropColor(0.03, 0.03, 0.04, 0.85)
            w:SetBackdropBorderColor(0.25, 0.25, 0.28, 0.8)
        end
        w:EnableMouse(true)
        w.isTab = true
        -- categories, left
        w.catArea = CreateFrame("Frame", nil, w)
        w.catArea:SetPoint("TOPLEFT", 4, -6)
        w.catArea:SetPoint("BOTTOMLEFT", 4, 6)
        w.catArea:SetWidth(162)
        w.catBtns = {}
        if Flip.blizzCats then w.catArea:Hide() end -- (the game's own list is shown instead)
        -- the list, right
        local L = CreateFrame("Frame", nil, w)
        L:SetPoint("TOPLEFT", Flip.blizzCats and 0 or 170, 0)
        L:SetPoint("BOTTOMRIGHT", 0, 0)
        w.listArea = L
        if Flip.blizzCats then
            -- the Buy page's results list's own art (background, frame edges, header bar), copied
            -- from the game's frames - so it looks the same whatever the game version has
            local src = brf and (brf.ItemList or brf)
            local bg = CreateFrame("Frame", nil, L, "BackdropTemplate")
            -- (below our buttons and the two info lines - right where the game's results begin, they
            -- covered its header bar and first rows)
            bg:SetPoint("TOPLEFT", L, "TOPLEFT", 0, -62)
            bg:SetPoint("BOTTOMRIGHT", src, "BOTTOMRIGHT", 0, 0)
            bg:SetFrameLevel(max(0, (L:GetFrameLevel() or 1) - 1))
            local n = Flip.CloneArt(src, bg)
            if type(src) == "table" and type(src.NineSlice) == "table" then
                local ns = CreateFrame("Frame", nil, bg)
                ns:SetAllPoints(bg)
                n = n + Flip.CloneArt(src.NineSlice, ns)
            end
            -- the header bar: the art of the game's first column header, across the whole width
            local hc = type(src) == "table" and src.HeaderContainer
            local h1 = type(hc) == "table" and hc.GetChildren and select(1, hc:GetChildren())
            if type(h1) == "table" then
                local hb = CreateFrame("Frame", nil, bg)
                hb:SetPoint("TOPLEFT", bg, "TOPLEFT", 4, -2)
                hb:SetPoint("TOPRIGHT", bg, "TOPRIGHT", -26, -2)
                hb:SetHeight(h1:GetHeight() or 19)
                hb:SetFrameLevel(bg:GetFrameLevel() or 0) -- (behind the headings)
                Flip.CloneArt(h1, hb)
                w.headerBar = hb
            end
            if n == 0 and bg.SetBackdrop then -- (nothing to copy: a plain dark list)
                bg:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                    insets = { left = 3, right = 3, top = 3, bottom = 3 } })
                bg:SetBackdropColor(0.02, 0.02, 0.02, 0.85)
            end
            w.listBg = bg
        end
        local function btn(text, x, width, onClick)
            local b = CreateFrame("Button", nil, L, "UIPanelButtonTemplate")
            b:SetSize(width, 24)
            b:SetPoint("TOPLEFT", x, -8)
            b:SetText(text)
            b:SetScript("OnClick", onClick)
            return b
        end
        w.tabs = {}
        local tf = btn("Top: Faction", 4, 118, function() Flip.topKind = "Neutral" Flip.TopTabDraw() end)
        tf.mode, tf.label = "tabN", "Top: Faction"
        local tn = btn("Top: Neutral", 126, 118, function() Flip.topKind = "Faction" Flip.TopTabDraw() end)
        tn.mode, tn.label = "tabF", "Top: Neutral"
        w.tabs = { tf, tn }
        w.topSort = btn("Sort", 0, 170, function()
            Flip.NextSort()
            Flip.TopTabDraw()
        end)
        w.topSort:ClearAllPoints()
        w.topSort:SetPoint("TOPRIGHT", -8, -8)
        w.topSearch = CreateFrame("EditBox", nil, L, "SearchBoxTemplate")
        w.topSearch:SetSize(150, 22)
        w.topSearch:SetPoint("LEFT", tn, "RIGHT", 12, 0)
        w.topSearch:SetAutoFocus(false)
        w.topSearch:HookScript("OnTextChanged", function() if w:IsShown() then Flip.TopTabDraw() end end)
        w.topSearch:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        w.info = L:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        w.info:SetPoint("TOPLEFT", 6, Flip.blizzCats and -35 or -40)
        w.info:SetPoint("RIGHT", -8, 0)
        w.info:SetJustifyH("LEFT")
        w.headers = {}
        for c = 1, 7 do w.headers[c] = L:CreateFontString(nil, "OVERLAY", Flip.blizzCats and "GameFontHighlightSmall" or "GameFontNormal") end
        local sf = CreateFrame("ScrollFrame", nil, L, "UIPanelScrollFrameTemplate")
        if w.listBg then -- (inside the list's frame, under its header bar)
            sf:SetPoint("TOPLEFT", w.listBg, "TOPLEFT", 2, -24)
            sf:SetPoint("BOTTOMRIGHT", w.listBg, "BOTTOMRIGHT", -26, 4)
        else
            sf:SetPoint("TOPLEFT", 0, -110)
            sf:SetPoint("BOTTOMRIGHT", -26, 6)
        end
        local content = CreateFrame("Frame", nil, sf)
        content:SetSize(640, 10)
        sf:SetScrollChild(content)
        w.content, w.rows = content, {}
        function w:Refresh() Flip.TopTabDraw() end
        w:Hide()
        Flip.topWin = w
        -- a category picked in the game's list: show just those
        if Flip.blizzCats then
            AHTicker(0.3, "Top Sellers tab", function()
                if w:IsShown() and Flip.TopSelKey and Flip.TopSelKey() ~= w.catKey then Flip.TopTabDraw() end
            end)
        end
        return w
    end

    -- draw the tab: the list, then the categories (from what's in it)
    -- the game's category list: what's picked there (nil: all), as a test for one of our items
    local function SelectedKey()
        local cl = AuctionHouseFrame and AuctionHouseFrame.CategoriesList
        if type(cl) ~= "table" then return "" end
        return tostring(cl.selectedCategoryIndex) .. ":" .. tostring(cl.selectedSubCategoryIndex) .. ":" .. tostring(cl.selectedSubSubCategoryIndex)
    end
    Flip.TopSelKey = SelectedKey
    function Flip.TopTabFilter()
        if not Flip.blizzCats then return nil end
        local cl = AuctionHouseFrame.CategoriesList
        local ci = cl.selectedCategoryIndex
        local cats = AuctionCategories
        if not ci or type(cats) ~= "table" or not cats[ci] then return nil end
        local c = cats[ci]
        local si, ssi = cl.selectedSubCategoryIndex, cl.selectedSubSubCategoryIndex
        if si and c.subCategories and c.subCategories[si] then
            c = c.subCategories[si]
            if ssi and c.subCategories and c.subCategories[ssi] then c = c.subCategories[ssi] end
        end
        local filters = c.filters
        if type(filters) ~= "table" or #filters == 0 then return nil, c.name end
        return function(d)
            local inv
            for _, flt in ipairs(filters) do
                if flt.classID == d.cID and (flt.subClassID == nil or flt.subClassID == d.sID) then
                    if flt.inventoryType == nil then return true end
                    if inv == nil then
                        inv = C_Item and C_Item.GetItemInventoryTypeByID and C_Item.GetItemInventoryTypeByID(d.id) or false
                    end
                    if inv == flt.inventoryType then return true end
                end
            end
            return false
        end, c.name
    end

    function Flip.TopTabDraw()
        local w = Flip.topWin
        if not w then return end
        w.catKey = SelectedKey()
        if w.listBg then w.headerY = -66 end -- (on the list's header bar, 62 below the top)
        Flip.topKind = Flip.topKind or currentAH or "Faction"
        Flip.ShowTop(Flip.topKind, false, w)
    end

    -- the categories down the left: All, then each category in the list (the AH's order); the one
    -- you picked shows its sub-categories under it
    function Flip.TopTabCats(w, all, cat)
        local groups, order = {}, {}
        for _, d in ipairs(all) do
            local g = groups[d.cID]
            if not g then g = { c = d.cID, name = d.cName, n = 0, subs = {}, sorder = {} } groups[d.cID] = g order[#order + 1] = g end
            g.n = g.n + 1
            if d.sName and d.sName ~= "" and d.sName ~= d.cName then
                local sg = g.subs[d.sID]
                if not sg then sg = { s = d.sID, name = d.sName, n = 0 } g.subs[d.sID] = sg g.sorder[#g.sorder + 1] = sg end
                sg.n = sg.n + 1
            end
        end
        local rank = {}
        for i, c in ipairs(CAT_ORDER) do rank[c] = i end
        table.sort(order, function(a, b)
            local ra, rb = rank[a.c] or 99, rank[b.c] or 99
            if ra ~= rb then return ra < rb end
            return (a.name or "") < (b.name or "")
        end)
        local entries = { { label = format("All |cff888888(%d)|r", #all) } }
        for _, g in ipairs(order) do
            entries[#entries + 1] = { label = format("%s |cff888888(%d)|r", g.name or "?", g.n), set = { c = g.c, name = g.name } }
            if cat and cat.c == g.c and #g.sorder > 1 then
                table.sort(g.sorder, function(a, b) return (a.name or "") < (b.name or "") end)
                for _, sg in ipairs(g.sorder) do
                    entries[#entries + 1] = { label = format("   %s |cff888888(%d)|r", sg.name, sg.n), set = { c = g.c, s = sg.s, name = sg.name }, sub = true }
                end
            end
        end
        local big = Flip.BigLists()
        local bh = big and 26 or 20
        local font = big and GameFontHighlight or GameFontHighlightSmall
        for i, en in ipairs(entries) do
            local b = w.catBtns[i]
            if not b then
                b = CreateFrame("Button", nil, w.catArea)
                local hl = b:CreateTexture(nil, "HIGHLIGHT")
                hl:SetAllPoints()
                hl:SetColorTexture(1, 1, 1, 0.10)
                b.bg = b:CreateTexture(nil, "BACKGROUND")
                b.bg:SetAllPoints()
                b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                b.text:SetPoint("LEFT", 6, 0)
                b.text:SetPoint("RIGHT", -4, 0)
                b.text:SetJustifyH("LEFT")
                if b.text.SetWordWrap then b.text:SetWordWrap(false) end
                w.catBtns[i] = b
            end
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", 0, -(i - 1) * (bh + 2))
            b:SetSize(162, bh)
            if b.text.SetFontObject and font then b.text:SetFontObject(font) end
            local on = (not en.set and not cat) or (en.set and cat and en.set.c == cat.c and en.set.s == cat.s)
            b.bg:SetColorTexture(on and 0.45 or 0.12, on and 0.32 or 0.12, on and 0.05 or 0.14, 0.9)
            b.text:SetText((on and "|cffffd100" or "") .. en.label .. (on and "|r" or ""))
            b:SetScript("OnClick", function()
                DB.settings.topTabCat = en.set
                Flip.TopTabDraw()
            end)
            b:Show()
        end
        for i = #entries + 1, #w.catBtns do w.catBtns[i]:Hide() end
    end

    -- open the tab at the AH (the FP Top Sellers button, /fp top): kind = the list to show
    function Flip.TopTabOpen(kind)
        if not (Flip.topTab and AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return false end
        Flip.topKind = kind
        AuctionHouseFrame:SetDisplayMode(TOPMODE)
        Flip.TopTabDraw()
        return true
    end

    function Chart.FavToggle()
        if Chart.favTab and AuctionHouseFrame and AuctionHouseFrame:IsShown() then
            AuctionHouseFrame:SetDisplayMode(FAVMODE)
            Chart.FavDraw()
            return
        end
        if not Chart.favWin then Chart.BuildFav() end
        local w = Chart.favWin
        if w:IsShown() then w:Hide() else Chart.FavDraw() w:Show() end
    end

    function Chart.BuildFav()
        local w = Chart.favWin
        if not w then
            local AHF = AuctionHouseFrame
            local area = AHF and AHF.AuctionsFrame
            w = CreateFrame("Frame", "ForeverPricesFavorites", AHF or UIParent, "BackdropTemplate")
            if area then
                w:SetAllPoints(area) -- the page area, like the Auctions tab
            else
                w:SetSize(560, 70 + FROWS * 26)
                w:SetPoint("CENTER")
            end
            if w.SetBackdrop then
                w:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
                w:SetBackdropColor(0.03, 0.03, 0.04, 0.6)
                w:SetBackdropBorderColor(0.25, 0.25, 0.28, 0.8)
            end
            w:EnableMouse(true)
            w.title = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            w.title:SetPoint("TOPLEFT", 12, -8)
            local heads = { { "Item", 12 }, { "Price now", 220 }, { "vs usual", 290 }, { "Trend", 350 }, { "Other AH", 420 }, { "Alerts", 486 } }
            for _, h in ipairs(heads) do
                local t = w:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
                t:SetPoint("TOPLEFT", h[2], -30)
                t:SetText(h[1])
            end
            w.rows = {}
            for i = 1, FROWS do
                local row = CreateFrame("Button", nil, w)
                row:SetSize(536, 24)
                row:SetPoint("TOPLEFT", 10, -44 - (i - 1) * 26)
                local hl = row:CreateTexture(nil, "HIGHLIGHT")
                hl:SetAllPoints()
                hl:SetColorTexture(1, 1, 1, 0.07)
                row.name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.name:SetPoint("LEFT", 2, 0)
                row.name:SetWidth(200)
                row.name:SetJustifyH("LEFT")
                row.price = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.price:SetPoint("LEFT", 210, 0)
                row.vs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.vs:SetPoint("LEFT", 280, 0)
                row.sparkF = CreateFrame("Frame", nil, row)
                row.sparkF:SetSize(60, 16)
                row.sparkF:SetPoint("LEFT", 338, 0)
                row.spark = {}
                row.other = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.other:SetPoint("LEFT", 410, 0)
                row.alertBtn = CreateFrame("Button", nil, row)
                row.alertBtn:SetSize(64, 20)
                row.alertBtn:SetPoint("RIGHT", -2, 0)
                row.alert = row.alertBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.alert:SetPoint("RIGHT")
                row.alertBtn:SetScript("OnClick", function(self) if row.id then EditAlerts(row.id, self) end end)
                row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
                row:SetScript("OnClick", function(self, button)
                    if not self.id then return end
                    if button == "RightButton" then Chart.Show(self.id, currentAH) return end
                    Chart.Find(self.id)
                end)
                row:SetScript("OnEnter", function(self)
                    if not self.id then return end
                    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                    GameTooltip:SetItemByID(self.id)
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddLine("Click: find it on the Buy page   Right-click: chart   Alerts column: set alerts", 0.6, 0.8, 1, true)
                    GameTooltip:Show()
                end)
                row:SetScript("OnLeave", GameTooltip_Hide)
                w.rows[i] = row
            end
            w.empty = w:CreateFontString(nil, "OVERLAY", "GameFontDisable")
            w.empty:SetPoint("CENTER")
            w.empty:SetText("No favorites yet.\nClick the star in an item's chart to add it.")
            local hint = w:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
            hint:SetPoint("BOTTOMLEFT", 12, 8)
            hint:SetText("Prices from your scans and searches of this AH. Alerts fire when a scan or search sees the price cross them.")
            w:EnableMouseWheel(true)
            w:SetScript("OnMouseWheel", function(_, d) w.offset = max(0, (w.offset or 0) - d) Chart.FavDraw() end)
            w:SetScript("OnShow", function() Chart.FavDraw() end)
            Chart.favWin = w
            w:Hide()
        end
        return w
    end

    -- Auctions tab: click one of your auctions -> its price now (and how yours compares) + a Chart button
    function Chart.HookAuctionsTab()
        local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
        if Chart.auctionsHooked or not (af and af.SelectAuction) then return end
        Chart.auctionsHooked = true
        local p = CreateFrame("Frame", "ForeverPricesAuctionInfo", af, "BackdropTemplate")
        p:SetSize(250, 96)
        p:SetPoint("TOPLEFT", AuctionHouseFrame, "BOTTOMLEFT", 0, -2)
        if p.SetBackdrop then
            p:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
                insets = { left = 3, right = 3, top = 3, bottom = 3 } })
            p:SetBackdropColor(0.08, 0.08, 0.1, 0.95)
        end
        p.text = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        p.text:SetPoint("TOPLEFT", 10, -8)
        p.text:SetWidth(230)
        p.text:SetJustifyH("LEFT")
        p.text:SetSpacing(2)
        local chart = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        chart:SetSize(70, 20)
        chart:SetPoint("BOTTOMRIGHT", -8, 8)
        chart:SetText("Chart")
        chart:SetScript("OnClick", function() if p.id then Chart.Show(p.id, currentAH) end end)
        local star = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        star:SetSize(80, 20)
        star:SetPoint("RIGHT", chart, "LEFT", -6, 0)
        star:SetScript("OnClick", function() if p.id then Chart.ToggleFav(p.id) Chart.AuctionInfo() end end)
        p.star = star
        p:Hide()
        function Chart.AuctionInfo()
            local id = p.id
            if not id then p:Hide() return end
            local e = Entry(currentAH or "Faction", id)
            local L = {}
            L[#L + 1] = ColorName(id)
            if e then
                L[#L + 1] = format("Lowest now: |cffffffff%s|r  |cff888888(%d listed, %s)|r", Money(e.p), e.q or 0, Ago(e.t))
                if p.mine then
                    local d = p.mine - e.p
                    L[#L + 1] = d <= 0 and format("|cff40ff40Yours (%s) is the cheapest.|r", Money(p.mine))
                        or format("|cffff8080Yours (%s) is %s above the lowest.|r", Money(p.mine), Money(d))
                end
            else
                L[#L + 1] = "|cff888888No price seen yet - looking it up...|r"
            end
            p.text:SetText(table.concat(L, "\n"))
            star:SetText(Chart.IsFav(id) and "Unfavorite" or "Favorite")
            p:Show()
        end
        hooksecurefunc(af, "SelectAuction", function(_, rowData)
            local key = rowData and rowData.itemKey
            p.id = key and key.itemID
            p.mine = rowData and (rowData.buyoutAmount or rowData.bidAmount)
            -- a commodity's price is per unit already; an item's buyout is for the whole stack
            -- (the game rejects an item it hasn't loaded: then it's treated as an item)
            local commodity = false
            if p.id and C_AuctionHouse.GetItemCommodityStatus then
                local ok, st = pcall(C_AuctionHouse.GetItemCommodityStatus, p.id)
                commodity = ok and st == 2
            end
            if p.mine and rowData.quantity and rowData.quantity > 1 and not commodity then
                p.mine = p.mine / rowData.quantity
            end
            -- ask for its current listings (the answer updates the price shown)
            if key and C_AuctionHouse.SendSearchQuery then pcall(C_AuctionHouse.SendSearchQuery, key, {}, true) end
            Chart.AuctionInfo()
        end)
        af:HookScript("OnHide", function() p:Hide() end)
        pcall(Chart.BuildMyAuctions, af)
    end

    -- Auctions tab: everything you have up on this AH, per item - posted, sold, still up
    function Chart.BuildMyAuctions(af)
        local ROWS = 16
        local w = CreateFrame("Frame", "ForeverPricesMyAuctions", af, "BackdropTemplate")
        w:SetSize(400, 104 + ROWS * 18)
        if w.SetBackdrop then
            w:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
            w:SetBackdropColor(0, 0, 0, 0.85)
        end
        w.title = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        w.title:SetPoint("TOPLEFT", 10, -8)
        w.title:SetText("Posted, sold and left")
        w.sum = w:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        w.sum:SetPoint("TOPLEFT", 10, -28)
        w.sum:SetWidth(380)
        w.sum:SetJustifyH("LEFT")
        local heads = { { "Item", 12, "LEFT" }, { "Auctions", 262, "RIGHT" }, { "Posted", 312, "RIGHT" }, { "Sold", 352, "RIGHT" }, { "Left", 390, "RIGHT" } }
        for _, h in ipairs(heads) do
            local t = w:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
            if h[3] == "LEFT" then t:SetPoint("TOPLEFT", h[2], -66) else t:SetPoint("TOPRIGHT", w, "TOPLEFT", h[2], -66) end
            t:SetText(h[1])
        end
        w.rows = {}
        for i = 1, ROWS do
            local r = CreateFrame("Button", nil, w)
            r:SetSize(384, 18)
            r:SetPoint("TOPLEFT", 8, -80 - (i - 1) * 18)
            r.cols = {}
            for c, h in ipairs(heads) do
                local t = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                if c == 1 then
                    t:SetPoint("LEFT", 4, 0) t:SetWidth(200) t:SetJustifyH("LEFT")
                    if t.SetWordWrap then t:SetWordWrap(false) end
                else
                    t:SetPoint("RIGHT", r, "LEFT", h[2] - 8, 0) t:SetJustifyH("RIGHT")
                end
                r.cols[c] = t
            end
            r:SetScript("OnEnter", function(self)
                if not self.id then return end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetItemByID(self.id)
                GameTooltip:Show()
            end)
            r:SetScript("OnLeave", function() GameTooltip:Hide() end)
            r:SetScript("OnClick", function(self) if self.id then Chart.Show(self.id, currentAH) end end)
            w.rows[i] = r
        end
        w.offset = 0
        w:EnableMouseWheel(true)
        w:SetScript("OnMouseWheel", function(self, d)
            self.offset = max(0, min((self.n or 0) - ROWS, (self.offset or 0) - d * 3))
            Chart.MyAuctions()
        end)
        w.note = w:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        w.note:SetPoint("BOTTOMLEFT", 12, 10)
        w.note:SetWidth(316)
        w.note:SetJustifyH("LEFT")
        w.note:SetText("Click an item for its price chart. Scroll for more.")
        w:Hide()
        Chart.myWin = w
        af:HookScript("OnShow", function() w.offset = 0 Chart.MyAuctions() end)
        Chart.MyAuctions()
    end

    function Chart.MyAuctions()
        local w = Chart.myWin
        local af = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
        if not (w and type(af) == "table" and af.IsShown and af:IsShown()) then return end
        -- (in the dock; beside the AH if there's none)
        if not Chart.dock then
            w:ClearAllPoints()
            local pt = _G.ForeverPricesProfitTable
            if pt and pt.IsShown and pt:IsShown() then w:SetPoint("TOPLEFT", pt, "TOPRIGHT", 4, 0)
            else w:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 120, 0) end
        end
        local fit = min(#w.rows, w.fit or #w.rows)
        w:SetHeight(80 + fit * 18 + 28) -- (rows, then the footnote below them)
        local list, tot = PriceHist.MyAuctions(currentAH or "Faction")
        w.n = #list
        w.offset = min(w.offset or 0, max(0, #list - min(#w.rows, w.fit or #w.rows)))
        w.title:SetText("Posted, sold and left - " .. (LABEL[currentAH] or currentAH or "AH"))
        w.sum:SetText(#list == 0 and "Nothing of yours on this AH right now."
            or format("%d auction%s up, %d item%s\n|cffffffff%d|r posted, |cff40ff40%d sold|r, |cffffd100%d left|r", tot.auctions,
                tot.auctions == 1 and "" or "s", #list, #list == 1 and "" or "s", tot.posted, tot.sold, tot.left))
        for i, r in ipairs(w.rows) do
            local d = i <= fit and list[i + w.offset]
            r.id = d and d.id
            if d then
                r.cols[1]:SetText(ColorName(d.id))
                r.cols[2]:SetText(d.auctions > 0 and tostring(d.auctions) or "|cff888888-|r")
                r.cols[3]:SetText(tostring(d.posted))
                r.cols[4]:SetText(d.sold > 0 and ("|cff40ff40" .. d.sold .. "|r") or "|cff8888880|r")
                r.cols[5]:SetText(d.left > 0 and ("|cffffd100" .. d.left .. "|r") or "|cff40ff40all sold|r")
                r:Show()
            else
                r:Hide()
            end
        end
        w:Show()
    end


    -- The dock: every ForeverPrices panel at the AH in one column, fixed to the AH's right side.
    -- The FP buttons at the top, then what belongs to the tab you're on (each panel still decides
    -- for itself when it shows): the selected auction, what cancelling it costs, your auctions,
    -- posted/sold/left (Auctions); the Sell calculator (Sell); the Flip calculator, bulk buy and the
    -- queue (Buy).
    local DOCK_W = 412
    local SECTIONS = { "ForeverPricesAuctionInfo", "ForeverPricesCancel", "ForeverPricesSummary", "ForeverPricesMyAuctions",
        "ForeverPricesCalc", "ForeverPricesSellCalc", "ForeverPricesAHBulk", "ForeverPricesQueue" }
    function Chart.DockSetup()
        if Chart.dock or not AuctionHouseFrame then return end
        local d = CreateFrame("Frame", "ForeverPricesDock", AuctionHouseFrame, "BackdropTemplate")
        d:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 2, 0)
        d:SetWidth(DOCK_W)
        d:SetHeight(AuctionHouseFrame:GetHeight() or 600)
        if d.SetBackdrop then
            d:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                edgeSize = 14, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
            d:SetBackdropColor(0.02, 0.02, 0.03, 0.92)
        end
        d:EnableMouse(true)
        Chart.dock = d
        -- docked panels don't get dragged away
        for _, n in ipairs(SECTIONS) do
            local f = _G[n]
            if type(f) == "table" and f.SetScript then f:SetScript("OnDragStart", nil) f:SetScript("OnDragStop", nil) end
        end
    end

    function Chart.DockLayout()
        local d = Chart.dock
        if not d then return end
        local S = Flip.UIScale() -- (big: the dock, its buttons and every panel in it 1.3 times)
        if math.abs((d:GetScale() or 1) - S) > 0.01 then d:SetScale(S) end
        local W = DOCK_W - 12
        local y = -8
        -- the FP buttons: three in a row
        local btns = {}
        for _, b in ipairs({ ahUI.scan, ahUI.quick, ahUI.top, ahUI.flipped, ahUI.share, ahUI.sync, ahUI.simple, ahUI.deals }) do
            if type(b) == "table" and b.IsShown and b:IsShown() then btns[#btns + 1] = b end
        end
        local bw = floor((W - 8) / 3)
        for i, b in ipairs(btns) do
            local col, row = (i - 1) % 3, floor((i - 1) / 3)
            -- (over the dock: under its dark background they looked washed out)
            if b.GetFrameLevel and (b:GetFrameLevel() or 0) <= (d:GetFrameLevel() or 0) then b:SetFrameLevel((d:GetFrameLevel() or 0) + 3) end
            if b.SetScale and math.abs((b:GetScale() or 1) - S) > 0.01 then b:SetScale(S) end
            b:ClearAllPoints()
            b:SetSize(bw, 24)
            b:SetPoint("TOPLEFT", d, "TOPLEFT", 6 + col * (bw + 4), y - row * 28)
        end
        y = y - math.ceil(#btns / 3) * 28
        local label = ahUI.label
        if type(label) == "table" and label.SetPoint then
            -- (on the dock itself: as the AH's text it was drawn under the dock and hard to read)
            if label.SetParent and label.GetParent and label:GetParent() ~= d then label:SetParent(d) label:SetDrawLayer("OVERLAY") end
            label:ClearAllPoints()
            label:SetPoint("TOPLEFT", d, "TOPLEFT", 8, y - 2)
            label:SetWidth(W - 4)
            y = y - (label:GetStringHeight() or 30) - 8
        end
        -- the panels of this tab, one under the other
        local full = (AuctionHouseFrame:GetHeight() or 600) / S -- (the AH's height in the dock's size)
        for _, n in ipairs(SECTIONS) do
            local f = _G[n]
            if type(f) == "table" and f.IsShown and f:IsShown() then
                if f == Chart.myWin then
                    -- posted/sold/left: as many rows as fit in the AH's height (4 at least)
                    local fit = max(4, min(16, floor((full + y - 6 - 108) / 18)))
                    if f.fit ~= fit then f.fit = fit pcall(Chart.MyAuctions) end
                end
                -- (drawn over the dock; each keeps its parent, which shows and hides it with its tab)
                if f.GetFrameLevel and (f:GetFrameLevel() or 0) <= (d:GetFrameLevel() or 0) then f:SetFrameLevel((d:GetFrameLevel() or 0) + 3) end
                if f.SetScale and math.abs((f:GetScale() or 1) - S) > 0.01 then f:SetScale(S) end
                f:ClearAllPoints()
                f:SetPoint("TOPLEFT", d, "TOPLEFT", 6, y)
                f:SetWidth(W)
                -- the text and buttons use the whole width (they were laid out for narrower boxes)
                for _, k in ipairs({ "body", "text", "sum", "note" }) do
                    if type(f[k]) == "table" and f[k].SetWidth then f[k]:SetWidth(W - 20) end
                end
                for _, b in ipairs(type(f.btns) == "table" and f.btns or {}) do b:SetWidth(W - 20) end
                y = y - (f:GetHeight() or 0) - 4
            end
        end
        -- as tall as what's in it (an empty tab had a big empty box)
        d:SetHeight(-y + 6)
    end

    -- Alt+Shift+click an item (bags, chat links, AH lists) opens its chart
    function Chart.Hook()
        if not HandleModifiedItemClick then return end
        hooksecurefunc("HandleModifiedItemClick", function(link)
            if not (IsAltKeyDown() and IsShiftKeyDown()) or type(link) ~= "string" then return end
            local id = tonumber(link:match("item:(%d+)"))
            if id then Chart.Show(id) end
        end)
    end

    -- /fp chart <link | name | id>
    function Chart.Command(text)
        text = text or ""
        local id = tonumber(text:match("item:(%d+)")) or tonumber(text:match("^%s*(%d+)%s*$"))
        if not id then
            local want = strtrim(text):lower()
            if want ~= "" then
                for i, n in pairs(DB.names) do
                    if type(n) == "string" and n:lower() == want then id = i break end
                end
                if not id then
                    for i, n in pairs(DB.names) do
                        if type(n) == "string" and n:lower():find(want, 1, true) then id = i break end
                    end
                end
            end
        end
        if not id then
            Print("Usage: /fp chart <item link or name> - or Alt+Shift+click an item.")
            return
        end
        Chart.Show(id)
    end

    -- /fp changes: the latest scan of this (or the last visited) AH against the one before
    function Chart.Changes(kind)
        kind = kind or currentAH or "Faction"
        local m = Market(kind)
        if not m.scan or not m.prevScan then Print("Need two scans of " .. LABEL[kind] .. " first.") return end
        local sold, moves = {}, {}
        for id in pairs(m.ser or {}) do
            local s, before, now = Series.SinceLast(kind, id)
            if s and s > 0 then sold[#sold + 1] = { id = id, s = s, v = s * (before or 0) } end
            if s and before and now and before > 0 and now ~= before and (m.items[id] and (m.items[id].q or 0) >= 3) then
                moves[#moves + 1] = { id = id, r = now / before - 1, before = before, now = now }
            end
        end
        table.sort(sold, function(a, b) return a.v > b.v end)
        table.sort(moves, function(a, b) return math.abs(a.r) > math.abs(b.r) end)
        Print(format("%s: last scan (%s) vs the one before (%s earlier)", LABEL[kind], Ago(m.scan),
            ((m.scan - m.prevScan) < 3600) and format("%dm", floor((m.scan - m.prevScan) / 60)) or format("%.1fh", (m.scan - m.prevScan) / 3600)))
        Print("Most sold (by value):")
        for i = 1, min(10, #sold) do
            local x = sold[i]
            Print(format("  %s: %d sold (~%s)", ColorName(x.id), x.s, Money(x.v)))
        end
        if #sold == 0 then Print("  none seen") end
        Print("Biggest price moves (3+ listed):")
        for i = 1, min(10, #moves) do
            local x = moves[i]
            Print(format("  %s: %s -> %s (%s%+.0f%%|r)", ColorName(x.id), Money(x.before), Money(x.now),
                x.r > 0 and "|cffff8080" or "|cff40ff40", x.r * 100))
        end
        if #moves == 0 then Print("  none") end
        Print("Alt+Shift+click an item (or /fp chart <item>) for its price chart.")
    end
end

local Settings = {}
do
    local win

    local function Label(parent, text, x, y, font)
        local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
        fs:SetPoint("TOPLEFT", x, y)
        fs:SetJustifyH("LEFT")
        fs:SetText(text)
        return fs
    end

    local function Check(parent, text, key, x, y, onChange)
        local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
        cb:SetSize(22, 22)
        cb:SetPoint("TOPLEFT", x, y + 4)
        local fs = Label(parent, text, x + 26, y)
        cb:SetScript("OnShow", function(self) self:SetChecked(DB.settings[key] ~= false) end)
        cb:SetScript("OnClick", function(self)
            DB.settings[key] = self:GetChecked() and true or false
            if onChange then onChange() end
        end)
        cb:SetChecked(DB.settings[key] ~= false)
        return cb, fs
    end

    -- number box: get() returns the shown number, set(n) stores it
    local function NumBox(parent, text, x, y, width, get, set, suffix)
        Label(parent, text, x, y)
        local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
        eb:SetSize(width or 50, 18)
        eb:SetPoint("TOPLEFT", x + 220, y + 3)
        eb:SetAutoFocus(false)
        eb:SetScript("OnShow", function(self) self:SetText(tostring(get())) end)
        local function commit(self)
            local n = tonumber(self:GetText())
            if n then set(n) end
            self:SetText(tostring(get()))
            self:ClearFocus()
        end
        eb:SetScript("OnEnterPressed", commit)
        eb:SetScript("OnEditFocusLost", commit)
        eb:SetScript("OnEscapePressed", function(self) self:SetText(tostring(get())) self:ClearFocus() end)
        eb:SetText(tostring(get()))
        if suffix then Label(parent, "|cff888888" .. suffix .. "|r", x + 220 + (width or 50) + 6, y) end
        return eb
    end

    -- 2h / 8h / 24h choice
    local function DurChoice(parent, text, key, x, y)
        Label(parent, text, x, y)
        local buttons = {}
        local function refresh()
            for d, b in ipairs(buttons) do
                local fs = b:GetFontString()
                if d == (DB.settings[key] or 1) then
                    b:LockHighlight()
                    if fs then fs:SetTextColor(1, 1, 1) end
                else
                    b:UnlockHighlight()
                    if fs then fs:SetTextColor(1, 0.82, 0) end
                end
            end
        end
        for d = 1, 3 do
            local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
            b:SetSize(38, 18)
            b:SetPoint("TOPLEFT", x + 220 + (d - 1) * 41, y + 3)
            b:SetText(DUR_LABEL[d])
            b:SetScript("OnClick", function() DB.settings[key] = d refresh() end)
            buttons[d] = b
        end
        parent:HookScript("OnShow", refresh)
        refresh()
    end

    local function Create()
        local f = CreateFrame("Frame", "ForeverPricesSettings", UIParent, "BasicFrameTemplateWithInset")
        f:SetSize(440, 832)
        f:SetPoint("CENTER")
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        f:SetFrameStrata("DIALOG")
        tinsert(UISpecialFrames, "ForeverPricesSettings")
        local t = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        t:SetPoint("TOP", 0, -5)
        t:SetText("ForeverPrices - Settings")

        local x, y = 16, -34
        Label(f, "Show", x, y, "GameFontNormal"); y = y - 20
        Check(f, "Simple mode: short, plain tooltips and panels (hold Shift for all)", "simple", x, y,
            function() if ahUI.ApplySimple then ahUI.ApplySimple() end end); y = y - 22
        Check(f, "Sell tab: list of your bags, click an item to sell it", "sellList", x, y); y = y - 22
        Check(f, "Big: larger text, numbers, pictures and buttons (for phones)", "bigLists", x, y,
            function() if dealsFrame and dealsFrame:IsShown() then dealsFrame:Refresh() end
                if Chart.DockLayout then pcall(Chart.DockLayout) end end); y = y - 22
        Check(f, "Other AH's price next to prices in the AH lists", "showOther", x, y); y = y - 22
        Check(f, "\"Best flips at this vendor\" panel at merchants", "vendorPanel", x, y, function() VendorUI.Refresh() end); y = y - 22
        Check(f, "Open the incoming-mail window when something sells", "mailAutoShow", x, y); y = y - 22
        Check(f, "Max profit: don't buy more than the other AH has listed near its lowest", "depthCap", x, y); y = y - 22
        Check(f, "Hide AH -> AH flips on items vendors sell (unlimited stock)", "hideVendorArb", x, y); y = y - 22
        Check(f, "Auctions tab: keep the scroll position when something sells", "keepScroll", x, y); y = y - 22
        Check(f, "Show the Bulk buy box under the AH when viewing an item", "ahBulk", x, y); y = y - 22
        Check(f, "Scan the AH by itself: on opening, then every minute while you're idle there", "autoScan", x, y); y = y - 22
        Check(f, "Chat alert when one of your auctions gets undercut", "undercutAlerts", x, y); y = y - 22
        Check(f, "Bags: inventory value and green/red profit outlines", "bagValue", x, y, function() pcall(BagValue.Refresh) end); y = y - 22
        Check(f, "Bags: tidy up (Clean Up Bags) after you pick things up", "autoSort", x, y); y = y - 22
        Check(f, "Fast loot (with auto-loot: take everything at once)", "fastLoot", x, y); y = y - 22
        Check(f, "Minimap button (farm list, settings)", "minimapButton", x, y, function() MinimapButton.SetShown(DB.settings.minimapButton ~= false) end); y = y - 30

        Label(f, "Suggestions and lists", x, y, "GameFontNormal"); y = y - 20
        NumBox(f, "Minimum profit %", x, y, 40,
            function() return DB.settings.minPct end, function(n) DB.settings.minPct = max(0, n) end, "%"); y = y - 24
        NumBox(f, "Minimum profit a flip, everywhere (0 = off)", x, y, 50,
            function() return (DB.settings.minFlip or 0) / 100 end, function(n) DB.settings.minFlip = max(0, floor(n * 100 + 0.5)) end, "silver (farms: per 20 kills)"); y = y - 24
        NumBox(f, "  ...a stackable counts each times up to", x, y, 40,
            function() return Flip.Batch() end, function(n) DB.settings.flipBatch = max(1, floor(n)) end, "(4: 20s needs 5s each)"); y = y - 24
        NumBox(f, "Minimum profit per item (copper)", x, y, 50,
            function() return DB.settings.minProfit end, function(n) DB.settings.minProfit = max(0, floor(n)) end, "copper"); y = y - 24
        NumBox(f, "Price gaps: ignore items cheaper than", x, y, 50,
            function() return DB.settings.minPrice / 100 end, function(n) DB.settings.minPrice = max(0, floor(n * 100)) end, "silver"); y = y - 24
        NumBox(f, "Sale money arrives after", x, y, 40,
            function() return floor((DB.settings.mailDelay or 3600) / 60) end, function(n) DB.settings.mailDelay = max(1, floor(n)) * 60 end, "minutes (exact at the AH)"); y = y - 30

        Label(f, "Posting time used for deposits", x, y, "GameFontNormal"); y = y - 22
        DurChoice(f, "Tooltips and Vendor flips", "duration", x, y); y = y - 24
        DurChoice(f, "Flip calculator", "calcDuration", x, y); y = y - 30

        Label(f, "Overpriced-listing filter: largest trusted price spread", x, y, "GameFontNormal"); y = y - 18
        Label(f, "|cff888888A gap bigger than this, for that quality, is treated as one overpriced listing. 0 = no limit.|r", x, y); y = y - 20
        for q = 0, 4 do
            local c = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
            local name = (c and c.hex or "") .. QUALITY_LABEL[q] .. "|r"
            NumBox(f, name, x + 10, y, 40,
                function() return DB.settings.maxRatio[q] or 0 end,
                function(n) DB.settings.maxRatio[q] = (n > 0) and n or nil end, "x"); y = y - 22
        end
        y = y - 8
        Label(f, "|cff888888Changes apply immediately. /fp check shows what's active.|r", x, y)
        f:Hide()
        win = f
        return f
    end

    function Settings.Toggle()
        local f = win or Create()
        f:SetShown(not f:IsShown())
    end

    -- Self-check: which parts are active, and what data there is. Also saved to the data file.
    function Settings.Check()
        local lines = {}
        local function say(fmt, ...) lines[#lines + 1] = format(fmt, ...) end
        local function count(t) local n = 0 for _ in pairs(t or {}) do n = n + 1 end return n end
        say("ForeverPrices check - %s", date("%Y-%m-%d %H:%M"))
        say("Realm: \"%s\" (saved under \"%s\"), faction %s", Housekeeping.RealmName(),
            (function() for k, v in pairs(DB.realms) do if v == realmDB then return k end end return "?" end)(), FactionKey())
        say("Tooltip hook: %s | trade log: %s | vendor/loot tracking: %s | vendor window: %s",
            TooltipDataProcessor and "modern" or "classic", ledger and "on" or "OFF",
            (DB.acqTrace and #DB.acqTrace > 0) and "on" or "not seen yet", MerchantFrame_UpdateMerchantInfo and "on" or "n/a")
        for _, k in ipairs({ "Faction", "Neutral", "BMAH" }) do
            local m = Market(k)
            local depth = 0
            for _, e in pairs(m.items) do if e.qn then depth = depth + 1 end end
            say("%s: last scan %s (%s), %d prices, %d with depth, %d with price history", LABEL[k], Ago(m.scan),
                tostring(m.scanType or "-"), count(m.items), depth, count(m.hist))
        end
        local function rates(kind)
            local r = DB.depRates and DB.depRates[kind]
            if not r then return "not learned yet" end
            return format("2h %.4f / 8h %.4f / 24h %.4f", r[1] or 0, r[2] or 0, r[3] or 0)
        end
        say("Deposit rates learned - Faction AH: %s | Neutral AH: %s", rates("Faction"), rates("Neutral"))
        say("Vendor prices: %d items | vendor sell prices cached: %d", count(DB.vendor), count(DB.sellp))
        local src = { ah = 0, vendor = 0, loot = 0 }
        for _, lots in pairs(ledger and ledger.lots or {}) do
            for _, lot in ipairs(lots) do src[lot.src or "ah"] = src[lot.src or "ah"] + lot.q end
        end
        say("Trade log: %d entries, %d open postings, %d incoming | held cost records: AH %d, vendor %d, loot %d",
            ledger and #ledger.entries or 0, ledger and #ledger.posts or 0, ledger and #ledger.incoming or 0, src.ah, src.vendor, src.loot)
        say("Item stats: %d items", count(DB.itemStats))
        local a = DB.lastAH
        if a then say("Last AH detection: %s by %s (auctioneer %s, faction %s)", tostring(a.kind), tostring(a.how), tostring(a.npc), tostring(a.npcFaction)) end
        local errs = 0
        for label in pairs(reportedErrors) do errs = errs + 1 say("ERROR in %s (see DB.errorLog)", label) end
        if errs == 0 then say("No errors reported this session.") end
        for i = max(1, #(DB.acqTrace or {}) - 3), #(DB.acqTrace or {}) do say("trace: %s", DB.acqTrace[i]) end
        DB.checkReport = lines
        for _, l in ipairs(lines) do DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffFP check|r " .. l) end
        DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffFP check|r Saved - type /reload so it's written to disk.")
    end
end

----------------------------------------------------------------------
-- Slash commands
----------------------------------------------------------------------
local function Status()
    Print("Realm: " .. Housekeeping.RealmName() .. ", faction: " .. FactionKey())
    for _, k in ipairs({ "Faction", "Neutral", "BMAH" }) do
        local m, n = Market(k), 0
        for _ in pairs(m.items) do n = n + 1 end
        Print(format("  %s: last full scan %s, %d items stored", LABEL[k], Ago(m.scan), n))
    end
    local nv = 0
    for _ in pairs(DB.vendor) do nv = nv + 1 end
    Print(format("  Vendor items recorded: %d", nv))
    local o = DB.settings.ahOverride
    Print("  AH type detection: " .. (o or "auto"))
end

SLASH_FOREVERPRICES1, SLASH_FOREVERPRICES2 = "/fp", "/foreverprices"
SlashCmdList.FOREVERPRICES = function(msg)
    local cmd, a1, a2 = strsplit(" ", strtrim(msg or ""):lower())
    if cmd == "sync" then
        if a1 == "now" and not Sync.self then
            -- no companion on this PC: a reload would only save locally - nothing goes to the cloud
            Print("|cffff8080Cloud sync isn't set up on this PC|r - nothing was uploaded. Close WoW, open the folder Interface\\AddOns\\ForeverPrices\\companion and double-click Setup-Sync.bat (sign in to GitHub when asked). Do it on each PC, then start WoW.")
        elseif a1 == "now" then
            DB.charSeen = DB.charSeen or {}
            DB.charSeen[CharName()] = time()
            ReloadUI()
        else
            Sync.Status()
        end
    elseif cmd == "sort" then
        if a1 == "off" then DB.settings.autoSort = false Print("Bags are no longer tidied after pickups.")
        elseif a1 == "on" then DB.settings.autoSort = true Print("Bags are tidied (Clean Up Bags) a couple of seconds after you pick things up.")
        else
            if BagValue.SortSafe() and C_Container and C_Container.SortBags then C_Container.SortBags() Print("Bags tidied.")
            else Print("Not now (combat, an item on the cursor, or a vendor/mail/bank/AH window open). /fp sort on|off: tidy after pickups.") end
        end
    elseif cmd == "farm" and a1 == "unlink" then
        local n = 0
        for _, a in ipairs(Drops.ActiveList()) do
            if DB.farmLinks and DB.farmLinks[a] then n = n + #DB.farmLinks[a] DB.farmLinks[a] = nil end
        end
        Drops.learnGen = (Drops.learnGen or 0) + 1
        Print(n > 0 and format("Removed %d joined camp%s from your active farm.", n, n == 1 and "" or "s") or "Your active farm has nothing joined to it.")
        if Drops.Refresh then Drops.Refresh() end
    elseif cmd == "farm" then
        Drops.Farm()
    elseif cmd == "nodes" then
        Drops.NodeDebug()
    elseif cmd == "sinks" or cmd == "losers" then
        ShowWindow("sinks")
    elseif cmd == "updates" then
        DB.settings.noUpdateNews = (a1 == "off") or nil
        Print(DB.settings.noUpdateNews and "Update news is off: ForeverPrices won't tell you when a new version is out."
            or "Update news is on: chat says when a new version is out (/fp updates off to stop).")
        if not DB.settings.noUpdateNews and PriceHist.Versions then PriceHist.Versions.Join() end
    elseif cmd == "share" then
        -- the name as typed (with its capitals): "/fp share Anna Larsson"
        local name = strtrim(msg or ""):match("^%S+%s+(.+)$")
        if name and PriceHist.Share then PriceHist.Share.Start(name) elseif PriceHist.Share then PriceHist.Share.Ask() end
    elseif cmd == "flipped" or cmd == "flipprofit" or cmd == "profit" then
        ShowWindow("flipped")
    elseif cmd == "simple" then
        DB.settings.simple = not PriceHist.Simple()
        if ahUI.ApplySimple then ahUI.ApplySimple() end
        Print(PriceHist.Simple() and "Simple mode is ON: short, plain tooltips and panels. Hold Shift to see everything."
            or "Simple mode is OFF: all the details are shown.")
    elseif cmd == "top" or cmd == "sellers" then
        -- (the tab names: "faction" = take things to the Faction AH = the Neutral AH's list; with no
        -- name, the tab for the other AH from where you stand)
        local k = (a1 == "neutral" or a1 == "n") and "topF" or ((a1 == "faction" or a1 == "f") and "topN" or (currentAH == "Neutral" and "topN" or "topF"))
        ShowWindow(k)
    elseif cmd == "circles" then
        DB.settings.mapCircles = not DB.settings.mapCircles or nil
        Print(DB.settings.mapCircles and "World map: farm circles always shown."
            or "World map: farms with a learned route show the route and your kill spots, no circles.")
        if Drops.Refresh then Drops.Refresh() end
    elseif cmd == "trend" then
        DB.settings.trendSimple = not DB.settings.trendSimple or nil
        Print(DB.settings.trendSimple and "Mob tooltip %: the simple way (cheapest listing 24 hours ago against now)."
            or "Mob tooltip %: what a kill is really worth now against a day ago (middle values, sales behind it).")
    elseif cmd == "menu" or cmd == "commands" then
        MinimapButton.TogglePanel()
    elseif cmd == "money" or cmd == "made" or cmd == "earned" then
        BagValue.MoneyReport()
    elseif cmd == "gold" then
        pcall(BagValue.NoteGold)
        local list, total = {}, 0
        for name, g in pairs(DB.gold or {}) do if type(g) == "table" and g.m then list[#list + 1] = { name, g } total = total + g.m end end
        table.sort(list, function(a, b) return a[2].m > b[2].m end)
        Print("Gold on all your characters: " .. Money(total))
        for _, x in ipairs(list) do Print(format("  %s: %s |cff888888(%s)|r", x[1], Money(x[2].m), Ago(x[2].t))) end
    elseif cmd == "chart" then
        Chart.Command((msg or ""):gsub("^%s*%S+%s*", ""))
    elseif cmd == "changes" then
        Chart.Changes(a1 == "neutral" and "Neutral" or (a1 == "faction" and "Faction" or nil))
    elseif cmd == "scanlog" then
        for _, e in ipairs(DB.scanLog or {}) do
            Print(format("%s %s %s %s %ss%s", date("%a %H:%M", e.t), e.ah or "?", e.mode or "?", e.ok and "|cff40ff40ok|r" or "|cffff8080failed|r",
                e.secs or "?", e.ok and "" or (" - " .. (e.stage or "") .. (e.thr and (" [" .. e.thr .. "]") or ""))))
        end
    elseif cmd == "quick" then
        StartQuickScan()
    elseif cmd == "scan" then
        StartFullScan()
    elseif cmd == "deals" or cmd == "gaps" then
        ShowWindow("gaps", tonumber(a1), a1 == "net" or a2 == "net")
    elseif cmd == "tovendor" then
        ShowWindow("vsell")
    elseif cmd == "flips" then
        ShowWindow("flips", tonumber(a1))
    elseif cmd == "duration" and (a1 == "2" or a1 == "8" or a1 == "24") then
        DB.settings.duration = ({ ["2"] = 1, ["8"] = 2, ["24"] = 3 })[a1]
        Print("Deposits now calculated for " .. a1 .. "h auctions.")
    elseif cmd == "status" then
        Status()
    elseif cmd == "vendor" then
        DB.settings.vendorPanel = not (DB.settings.vendorPanel ~= false)
        Print("Vendor flip panel: " .. (DB.settings.vendorPanel and "on" or "off"))
        VendorUI.Refresh()
    elseif cmd == "settings" or cmd == "options" or cmd == "config" then
        Settings.Toggle()
    elseif cmd == "check" then
        Settings.Check()
    elseif cmd == "mailcheck" then
        MailHelper.Check()
    elseif cmd == "debug" then
        DebugReport()
    elseif cmd == "mail" then
        if a1 == "auto" and (a2 == "on" or a2 == "off") then
            DB.settings.mailAutoShow = (a2 == "on")
            Print("Open the incoming-mail window automatically on a sale: " .. a2)
        elseif a1 == "delay" and tonumber(a2) then
            DB.settings.mailDelay = floor(tonumber(a2) * 60)
            Print(format("Sale money is expected %s min after the sale (exact time is used when you visit the AH).", a2))
        else
            ShowMailWindow()
        end
    elseif cmd == "other" and (a1 == "on" or a1 == "off") then
        DB.settings.showOther = (a1 == "on")
        Print("Other auction house's price in the AH lists: " .. a1)
    elseif cmd == "outlier" then
        local q = a1 and QUALITY_BY_NAME[a1]
        if q and a2 then
            local r = (a2 == "off") and 0 or tonumber(a2)
            if r then
                DB.settings.maxRatio[q] = r > 0 and r or nil
                Print(format("%s items: %s", a1, r > 0 and format("spreads above %sx are treated as overpriced", a2) or "no limit"))
            end
        else
            Print("Largest price spread trusted between two prices, per quality (/fp outlier <quality> <x|off>):")
            for i = 0, 5 do
                local r = DB.settings.maxRatio[i]
                Print(format("  %s: %s", QUALITY_LABEL[i], r and (r .. "x") or "no limit"))
            end
        end
    elseif cmd == "threshold" and tonumber(a1) then
        DB.settings.minPct = tonumber(a1)
        Print(format("Buy/sell suggestions and price gaps now need %s%% profit or more.", a1))
    elseif cmd == "minflip" then
        -- "20s", "1g50s", "2000c", or a plain number = silver; 0 / off = no minimum
        local rest = (msg:match("^%S+%s+(.+)$") or ""):lower()
        -- an optional second number: how many of a stackable count as one flip ("/fp minflip 20s 4")
        local batch = tonumber(rest:match("%s(%d+)%s*$") or "")
        if batch then rest = rest:gsub("%s%d+%s*$", "") DB.settings.flipBatch = max(1, batch) end
        local txt = rest:gsub("%s", "")
        local c
        if txt == "off" or txt == "0" then c = 0
        elseif tonumber(txt) then c = floor(tonumber(txt) * 100 + 0.5)
        elseif txt ~= "" then
            local g, sv, cp = tonumber(txt:match("([%d%.]+)g")), tonumber(txt:match("([%d%.]+)s")), tonumber(txt:match("([%d%.]+)c"))
            if g or sv or cp then c = floor((g or 0) * 10000 + (sv or 0) * 100 + (cp or 0) + 0.5) end
        end
        if c then
            DB.settings.minFlip = c
            Print(c > 0 and format("Minimum profit a flip: %s - everywhere: AH lists, top sellers, the AH's favourites, tooltip suggestions, the flip calculator and farms (by 20 kills). A stackable counts each x up to %d (so %s each at least; change: /fp minflip %s <count>).",
                    Money(c), Flip.Batch(), Money(math.ceil(c / Flip.Batch())), (txt ~= "" and txt) or "20s")
                or "No minimum profit a flip any more.")
            if Drops and Drops.marketCache then Drops.marketCache = nil end
            if AuctionHouseFrame and AuctionHouseFrame:IsShown() and Chart.SyncNative then pcall(Chart.SyncNative) end
        else
            if batch then
                Print(format("A stackable now counts each x up to %d toward your minimum a flip.", Flip.Batch()))
            else
                Print(format("Minimum profit a flip is %s (a stackable: each x up to %d). Set it with /fp minflip 20s (or 1g50s, 0 for none), and the count with /fp minflip 20s 4.",
                    (DB.settings.minFlip or 0) > 0 and Money(DB.settings.minFlip) or "off", Flip.Batch()))
            end
        end
    elseif cmd == "minprofit" and tonumber(a1) then
        DB.settings.minProfit = floor(tonumber(a1))
        Print("Buy/sell suggestions now need at least " .. Money(DB.settings.minProfit) .. " profit per item.")
    elseif cmd == "minprice" and tonumber(a1) then
        DB.settings.minPrice = floor(tonumber(a1) * 100) -- given in silver
        Print("Minimum buy price for price gaps set to " .. Money(DB.settings.minPrice))
    elseif cmd == "ah" and (a1 == "auto" or a1 == "faction" or a1 == "neutral") then
        DB.settings.ahOverride = (a1 ~= "auto") and a1 or nil
        Print("AH type: " .. a1 .. " (takes effect next time you open the AH)")
    elseif cmd == "reset" then
        DB.realms[Housekeeping.RealmName()] = {}
        realmDB = DB.realms[Housekeeping.RealmName()]
        Print("All stored prices for this realm cleared.")
    else
        Print("Commands - type these in chat. Most are also buttons in /fp menu and /fp settings.")
        Print("  |cffffd100Start here|r")
        Print("  /fp menu - a window with a button for everything (or the book button at the minimap)")
        Print("  /fp settings - turn things on and off")
        Print("  /fp simple - Simple mode on/off (now " .. (PriceHist.Simple() and "ON" or "OFF") .. "): short, plain info. Hold Shift for all of it.")
        Print("  |cffffd100At the auction house|r")
        Print("  /fp quick - look up every price on this AH (you can do this any time)")
        Print("  /fp scan - a full look-up of this AH (the game allows it once every 15 minutes)")
        Print("  /fp top - what sells the most here")
        Print("  /fp deals - items cheaper on one AH than the other")
        Print("  /fp tovendor - AH items you can buy and sell to a vendor for more")
        Print("  /fp sinks - items that keep not selling, and what they cost you")
        Print("  /fp chart <item> - a price chart (or Alt+Shift+click the item)")
        Print("  |cffffd100Money|r")
        Print("  /fp money - what you made today")
        Print("  /fp gold - gold on all your characters")
        Print("  /highscore - your best items; /highscore worst - your worst")
        Print("  /history - your last buys, posts and sales")
        Print("  /fp mail - the window of things you sold that are on the way")
        Print("  |cffffd100Farming|r")
        Print("  /fp farm - the best monsters to kill for gold today")
        Print("  |cffffd100Fine-tuning|r")
        Print("  /fp minflip 20s - hide flips that make less than 20 silver (0 = show all; now " .. ((DB.settings.minFlip or 0) > 0 and Money(DB.settings.minFlip) or "off") .. ")")
        Print("  /fp duration 2|8|24 - how many hours your auctions last (now " .. DUR_LABEL[DB.settings.duration] .. ")")
        Print("  /fp threshold <percent> - the smallest gain to suggest (now " .. DB.settings.minPct .. "%)")
        Print("  /fp minprofit <copper> - the smallest gain per item to suggest (now " .. Money(DB.settings.minProfit) .. ")")
        Print("  /fp minprice <silver> - skip cheap items in the deals list")
        Print("  /fp flips - vendor items that sell for more on the AH")
        Print("  /fp vendor - the flips panel at vendors on/off; /fp other on|off - the other AH's price in AH lists")
        Print("  /fp sync - status of syncing between your PCs; /fp sync now - sync right away")
        Print("  /fp status, /fp changes, /fp scanlog, /fp check - details for checking things")
        Print("  /fp ah auto|faction|neutral - tell it which AH you're at, if it guesses wrong")
        Print("  /fp outlier - how far apart prices may be before one is ignored")
        Print("  /fp reset - forget all prices for this realm")
        Print("Vendors and the Black Market are saved by themselves when you open them.")
    end
end

----------------------------------------------------------------------
-- Windows step back for the AH: click on the auction house and any ForeverPrices window in front of
-- it drops behind it; click on such a window and it comes back in front. Closing the AH puts them
-- back where they were.
----------------------------------------------------------------------
do
    local NAMES = { "ForeverPricesDeals", "ForeverPricesChart", "ForeverPricesCommands", "ForeverPricesFarm",
        "ForeverPricesMail", "ForeverPricesSettings" }
    local BELOW = { LOW = "BACKGROUND", MEDIUM = "LOW", HIGH = "MEDIUM", DIALOG = "HIGH", FULLSCREEN = "DIALOG",
        FULLSCREEN_DIALOG = "FULLSCREEN", TOOLTIP = "FULLSCREEN_DIALOG" }

    -- the frame the click went to: the topmost one under the mouse
    local function Focus()
        if GetMouseFoci then local t = GetMouseFoci() return t and t[1] end
        if GetMouseFocus then return GetMouseFocus() end
    end
    -- which of ours, or the AH, that frame belongs to
    local function Owner(frame)
        local depth = 0
        while type(frame) == "table" and depth < 40 do
            if frame == AuctionHouseFrame then return "ah" end
            for _, n in ipairs(NAMES) do if frame == _G[n] then return frame end end
            frame = frame.GetParent and frame:GetParent() or nil
            depth = depth + 1
        end
    end

    -- a window opened (or asked for) again comes back in front
    function Flip.Front(name)
        local w = _G[name]
        if type(w) == "table" and w.fpBehind then Flip.InFront(w) end
    end
    function Flip.Behind(win)
        if not win.fpStrata then win.fpStrata = win:GetFrameStrata() end
        if not win.fpHooked and win.HookScript then
            win.fpHooked = true
            win:HookScript("OnShow", function(self) if self.fpBehind then Flip.InFront(self) end end)
        end
        local ahStrata = AuctionHouseFrame:GetFrameStrata() or "MEDIUM"
        win:SetFrameStrata(BELOW[ahStrata] or "LOW")
        win.fpBehind = true
    end
    function Flip.InFront(win)
        if win.fpStrata then win:SetFrameStrata(win.fpStrata) end
        win.fpBehind = nil
        if win.Raise then win:Raise() end
    end

    function Flip.OnMouseDown()
        if not (AuctionHouseFrame and AuctionHouseFrame.IsShown and AuctionHouseFrame:IsShown()) then return end
        local who = Owner(Focus())
        if who == "ah" then
            for _, n in ipairs(NAMES) do
                local w = _G[n]
                if type(w) == "table" and w.IsShown and w:IsShown() and not w.fpBehind then Flip.Behind(w) end
            end
        elseif type(who) == "table" and who.fpBehind then
            Flip.InFront(who)
        end
    end

    local ev = CreateFrame("Frame")
    ev:RegisterEvent("GLOBAL_MOUSE_DOWN")
    ev:RegisterEvent("AUCTION_HOUSE_CLOSED")
    ev:SetScript("OnEvent", function(_, event)
        if event == "AUCTION_HOUSE_CLOSED" then
            for _, n in ipairs(NAMES) do
                local w = _G[n]
                if type(w) == "table" and w.fpBehind then Flip.InFront(w) end
            end
        else
            pcall(Flip.OnMouseDown)
        end
    end)
end

----------------------------------------------------------------------
-- Minimap button: left-click opens the farm list, right-click the settings, Shift+click your gold.
-- Drag it around the minimap's edge; it stays where you leave it.
----------------------------------------------------------------------
do
    local btn
    local function Place()
        local a = math.rad(DB.settings.mmAngle or 200)
        local r = (Minimap:GetWidth() or 140) / 2 + 10
        btn:ClearAllPoints()
        btn:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * r, math.sin(a) * r)
    end

    function MinimapButton.Setup()
        if btn or not Minimap or DB.settings.minimapButton == false then return end
        btn = CreateFrame("Button", "ForeverPricesMinimapButton", Minimap)
        btn:SetSize(31, 31)
        btn:SetFrameStrata("MEDIUM")
        btn:SetFrameLevel(8)
        btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        btn:RegisterForDrag("LeftButton")
        btn:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
        local icon = btn:CreateTexture(nil, "BACKGROUND")
        icon:SetSize(20, 20)
        icon:SetPoint("CENTER", 0, 1)
        icon:SetTexture("Interface\\Icons\\INV_Misc_Coin_02")
        local border = btn:CreateTexture(nil, "OVERLAY")
        border:SetSize(53, 53)
        border:SetPoint("TOPLEFT")
        border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
        btn:SetScript("OnClick", function(_, which)
            if which == "RightButton" then Settings.Toggle()
            elseif IsShiftKeyDown() then SlashCmdList.FOREVERPRICES("gold")
            else Drops.Farm() end
        end)
        btn:SetScript("OnDragStart", function(self)
            self:SetScript("OnUpdate", function()
                local mx, my = Minimap:GetCenter()
                local scale = Minimap:GetEffectiveScale()
                local cx, cy = GetCursorPosition()
                cx, cy = cx / scale, cy / scale
                DB.settings.mmAngle = math.deg(math.atan2(cy - my, cx - mx)) % 360
                Place()
            end)
        end)
        btn:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
        btn:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("ForeverPrices")
            GameTooltip:AddLine("Left-click: best mobs to farm", 1, 1, 1)
            GameTooltip:AddLine("Right-click: settings", 1, 1, 1)
            GameTooltip:AddLine("Shift+click: gold on all characters", 1, 1, 1)
            GameTooltip:AddLine("Drag: move around the minimap", 0.6, 0.6, 0.6)
            GameTooltip:Show()
        end)
        btn:SetScript("OnLeave", GameTooltip_Hide)
        Place()
    end

    function MinimapButton.SetShown(on)
        if on then
            if btn then btn:Show() else MinimapButton.Setup() end
            if MinimapButton.cmdBtn then MinimapButton.cmdBtn:Show() end
        else
            if btn then btn:Hide() end
            if MinimapButton.cmdBtn then MinimapButton.cmdBtn:Hide() end
            if MinimapButton.panel then MinimapButton.panel:Hide() end
        end
    end

    -- A second minimap button: a panel with a button for each command (no typing). The ones that need
    -- a value are in the settings window; /fp reset (clears every price) is left out on purpose.
    local GROUPS = {
        { "Farming", {
            { "Farm list", "farm", "Best mobs to farm, your farms, today's winners" },
            { "Clear map", function() Drops.ClearMarks() end, "Stop showing your farms on the maps" },
            { "Map check", "nodes", "What the world map did with the kill nodes" },
            { "Shadow AH", "top", "Top sellers on each auction house in the last 24 hours, from your scans - open it anywhere in the world" },
            { "Map circles", "circles", "Show farm circles even once a route is learned (or hide them again)" },
        } },
        { "Money", {
            { "Money made", "money", "This session and the last 24 hours" },
            { "Money sinks", "sinks", "Items that keep not selling - the deposits they've cost you, and what to try instead" },
            { "Gold", "gold", "Gold on all your characters" },
            { "Incoming mail", "mail", "Sale money on its way to the mailbox" },
            { "History", function() SlashCmdList.FPHISTORY("") end, "Your last purchases, postings and sales" },
            { "Highscore", function() SlashCmdList.FPHIGHSCORE("") end, "Items ranked by lifetime profit" },
        } },
        { "Auction house", {
            { "Full scan", "scan", "Every listing (once per 15 min per account) - at the AH" },
            { "Quick scan", "quick", "Every item's lowest price, no cooldown - at the AH" },
            { "Price gaps", "deals", "Buy on one AH, sell on the other" },
            { "To vendor", "tovendor", "AH listings below what a vendor pays" },
            { "Vendor flips", "flips", "Vendor items that sell for more on the AH" },
            { "Favorites", function() Chart.FavToggle() end, "Your favourite items: prices, alerts and charts" },
            { "Changes", "changes", "What sold and which prices moved since the scan before" },
            { "Scan status", "status", "When each AH was last scanned" },
            { "Scan log", "scanlog", "The last scans and why any failed" },
        } },
        { "Tools", {
            { "Settings", "settings", "All the options" },
            { "Vendor panel", "vendor", "Show/hide the best flips next to merchants" },
            { "Sync status", "sync", "Cloud sync between your PCs" },
            { "Sync now", "sync now", "Save and upload right away (reloads the UI)" },
            { "Check", "check", "Which parts are active (for troubleshooting)" },
            { "All commands", "help", "The typed commands, in chat" },
        } },
    }
    function MinimapButton.TogglePanel()
        local pnl = MinimapButton.panel
        if not pnl then
            pnl = CreateFrame("Frame", "ForeverPricesCommands", UIParent, "BasicFrameTemplateWithInset")
            MinimapButton.panel = pnl
            local COLS, BW, BH, GAP = 2, 128, 22, 4
            pnl:SetFrameStrata("DIALOG")
            pnl:SetMovable(true)
            pnl:EnableMouse(true)
            pnl:RegisterForDrag("LeftButton")
            pnl:SetScript("OnDragStart", pnl.StartMoving)
            pnl:SetScript("OnDragStop", pnl.StopMovingOrSizing)
            pnl:SetClampedToScreen(true)
            local t = pnl:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            t:SetPoint("TOP", 0, -5)
            t:SetText("ForeverPrices")
            local y = -32
            for _, g in ipairs(GROUPS) do
                local h = pnl:CreateFontString(nil, "OVERLAY", "GameFontNormal")
                h:SetPoint("TOPLEFT", 14, y)
                h:SetText(g[1])
                y = y - 18
                for i, c in ipairs(g[2]) do
                    local col, row = (i - 1) % COLS, floor((i - 1) / COLS)
                    local b = CreateFrame("Button", nil, pnl, "UIPanelButtonTemplate")
                    b:SetSize(BW, BH)
                    b:SetPoint("TOPLEFT", 12 + col * (BW + GAP), y - row * (BH + GAP))
                    b:SetText(c[1])
                    b:SetScript("OnClick", function()
                        if type(c[2]) == "function" then pcall(c[2]) else SlashCmdList.FOREVERPRICES(c[2]) end
                    end)
                    b:SetScript("OnEnter", function(self)
                        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                        GameTooltip:AddLine(c[1])
                        GameTooltip:AddLine(c[3], 1, 1, 1, true)
                        if type(c[2]) == "string" then GameTooltip:AddLine("/fp " .. c[2], 0.6, 0.6, 0.6) end
                        GameTooltip:Show()
                    end)
                    b:SetScript("OnLeave", GameTooltip_Hide)
                end
                y = y - math.ceil(#g[2] / COLS) * (BH + GAP) - 8
            end
            pnl:SetSize(12 * 2 + COLS * BW + (COLS - 1) * GAP, -y + 8)
            pnl:SetPoint("TOPRIGHT", Minimap, "BOTTOMLEFT", -10, -10)
            pnl:Hide()
            if UISpecialFrames then table.insert(UISpecialFrames, "ForeverPricesCommands") end -- Escape closes it
        end
        pnl:SetShown(not pnl:IsShown())
    end
    function MinimapButton.SetupCommands()
        if MinimapButton.cmdBtn or not Minimap or DB.settings.minimapButton == false then return end
        local b = CreateFrame("Button", "ForeverPricesCommandsButton", Minimap)
        MinimapButton.cmdBtn = b
        b:SetSize(31, 31)
        b:SetFrameStrata("MEDIUM")
        b:SetFrameLevel(8)
        b:RegisterForClicks("LeftButtonUp")
        b:RegisterForDrag("LeftButton")
        b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
        local icon = b:CreateTexture(nil, "BACKGROUND")
        icon:SetSize(20, 20)
        icon:SetPoint("CENTER", 0, 1)
        icon:SetTexture("Interface\\Icons\\INV_Misc_Book_09")
        local border = b:CreateTexture(nil, "OVERLAY")
        border:SetSize(53, 53)
        border:SetPoint("TOPLEFT")
        border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
        local function PlaceCmd()
            local a = math.rad(DB.settings.mmAngle2 or ((DB.settings.mmAngle or 200) + 25))
            local r = (Minimap:GetWidth() or 140) / 2 + 10
            b:ClearAllPoints()
            b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * r, math.sin(a) * r)
        end
        b:SetScript("OnClick", function() MinimapButton.TogglePanel() end)
        b:SetScript("OnDragStart", function(self)
            self:SetScript("OnUpdate", function()
                local mx, my = Minimap:GetCenter()
                local scale = Minimap:GetEffectiveScale()
                local cx, cy = GetCursorPosition()
                cx, cy = cx / scale, cy / scale
                DB.settings.mmAngle2 = math.deg(math.atan2(cy - my, cx - mx)) % 360
                PlaceCmd()
            end)
        end)
        b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("ForeverPrices commands")
            GameTooltip:AddLine("Click: a button for every command", 1, 1, 1)
            GameTooltip:AddLine("Drag: move around the minimap", 0.6, 0.6, 0.6)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", GameTooltip_Hide)
        PlaceCmd()
    end
end

----------------------------------------------------------------------
-- Mob drops: what each mob type drops and how often, and what a kill is worth at today's prices.
-- Base data: Drops.lua (resolved from the CMaNGOS Classic loot tables). On top of that the addon
-- learns from your own looting on Forever (solo kills, corpses you loot): with enough your own numbers take over,
-- and drops Forever added show up. Hover a mob, Shift-hover an item, or /fp farm for the best farms.
----------------------------------------------------------------------
do
    -- constants of this section (one table: the file is near Lua's limit of 200 names in scope)
    local K = {
        PRIOR = 25,
        RANK = { [1] = "Elite", [2] = "Rare Elite", [3] = "Boss", [4] = "Rare" },
        STEADY = 0.05,
        GAP = 30 * 60,
        PAUSE = 10 * 60, -- out of the farm's circles this long: the session is over
        IDLE = 10 * 60, -- no kill of a farm's mobs this long: the session is over (and a joined camp or a second farm is dropped)
        LEAVE = 1000,
        MM_OUT = { [0] = 233.33, 200, 166.67, 133.33, 100, 66.67 },
        MM_IN = { [0] = 150, 120, 90, 60, 40, 25 },
        BEARING = { "north", "north-west", "west", "south-west", "south", "south-east", "east", "north-east" },
        ROWS = 18,
        NEAR = 1000, -- 'Near me' in the farm list: a farm circle within this many yards
        -- the other faction's home zones (everything else counts as contested)
        HORDE = { ["Durotar"] = true, ["Mulgore"] = true, ["The Barrens"] = true, ["Tirisfal Glades"] = true,
                  ["Silverpine Forest"] = true, ["Orgrimmar"] = true, ["Thunder Bluff"] = true, ["Undercity"] = true },
        ALLIANCE = { ["Elwynn Forest"] = true, ["Dun Morogh"] = true, ["Teldrassil"] = true, ["Darkshore"] = true,
                     ["Westfall"] = true, ["Loch Modan"] = true, ["Redridge Mountains"] = true, ["Stormwind City"] = true,
                     ["Ironforge"] = true, ["Darnassus"] = true },
        -- seconds per kill (fight, loot, walk to the next one) by difficulty; deaths per hour
        KILLSECS = { Easy = 35, Medium = 50, Hard = 80 },
        DEATHS = { Easy = 0.05, Medium = 0.4, Hard = 1.5 },
    }
    local parsed = {}      -- npcID -> parsed base data
    local valCache, valTime = {}, 0
    function Drops.ClearValues() wipe(valCache) end



    local function ParseList(str)
        local out = {}
        if not str or str == "" then return out end
        for part in str:gmatch("[^,]+") do
            local id, bp, n = part:match("^(%d+):(%d+):?(%d*)$")
            if id then out[#out + 1] = { id = tonumber(id), p = tonumber(bp) / 10000, n = (n ~= "" and tonumber(n) / 10) or 1 } end
        end
        return out
    end

    -- the base data for a mob type (nil if it isn't in the bundled table)
    function Drops.Base(npc)
        local c = parsed[npc]
        local gen = Drops.learnGen or 0
        if c ~= nil then
            if c == false then return nil end
            if not c.unknown then return c end
            if c.gen == gen then return c.base end -- not in the database: rebuilt when you've looted more
        end
        local db = ForeverPricesDropsDB and ForeverPricesDropsDB.m
        local str = db and db[npc]
        if not str then
            -- not in the database (a mob WoW Forever added): built from your own kills once there are a few
            if not (DB.loot and DB.loot[npc]) then parsed[npc] = { unknown = true, gen = gen } return nil end
            local base = Drops.LearnedOnly and Drops.LearnedOnly(npc)
            parsed[npc] = { unknown = true, gen = gen, base = base }
            return base
        end
        local f = {}
        for field in (str .. "|"):gmatch("([^|]*)|") do f[#f + 1] = field end
        c = { name = f[1], lo = tonumber(f[2]) or 0, hi = tonumber(f[3]) or 0, rank = tonumber(f[4]) or 0,
              money = tonumber(f[5]) or 0, where = f[6] or "", spawns = tonumber(f[7]) or 0, tail = tonumber(f[8]) or 0,
              drops = ParseList(f[9]), skin = ParseList(f[10]), areas = {} }
        -- expected greens, blues, epics per kill (every drop, the rare world drops included)
        c.kin = (f[13] or "") ~= "" and f[13] or nil -- mobs of one kind (family / faction)
        c.respawn = tonumber(f[14]) -- typical respawn (seconds), from the database
        local qg, qb, qe = (f[12] or ""):match("^(%d+):(%d+):(%d+)$")
        c.qual = { [2] = (tonumber(qg) or 0) / 1e5, [3] = (tonumber(qb) or 0) / 1e5, [4] = (tonumber(qe) or 0) / 1e5 }
        for a in (f[11] or ""):gmatch("[^,]+") do
            local mp, x, y, r, n, mix = a:match("^(%-?%d+):(%-?%d+):(%-?%d+):(%d+):(%d+)~?(.*)$")
            if mp then
                r, n = tonumber(r), tonumber(n)
                -- every mob type spawning in this circle (a farm is a place: all of them count)
                local m, total = {}, 0
                for id, cnt in (mix or ""):gmatch("(%d+)%.(%d+)") do
                    m[#m + 1] = { npc = tonumber(id), n = tonumber(cnt) }
                    total = total + tonumber(cnt)
                end
                if #m == 0 then m[1] = { npc = npc, n = n } total = n end
                c.areas[#c.areas + 1] = { map = tonumber(mp), x = tonumber(x), y = tonumber(y), r = r, n = n, mix = m, total = total,
                    d = total / (math.pi * r * r) * 10000 } -- spawns (all mob types) per 100x100 yards
            end
        end
        -- the area to farm: the most spawns among the dense-enough ones (else just the most spawns)
        for _, a in ipairs(c.areas) do
            if a.total >= 3 and a.d >= 1.5 and (not c.best or a.total > c.best.total) then c.best = a end
        end
        c.best = c.best or c.areas[1]
        parsed[npc] = c
        return c
    end

    -- A mob type the database doesn't have: what you've seen of it - its name and level, money, and where you
    -- killed it (kills within 80 yd of each other make one area). Needs 5 kills looted and 4 in one place.
    function Drops.LearnedOnly(npc)
        local r = DB.loot and DB.loot[npc]
        if not r or (r.n or 0) < 5 or not r.name then return nil end
        local pts = Drops.Spots and Drops.Spots(npc) or {}
        local used, areas = {}, {}
        for i = 1, #pts do
            if not used[i] then
                used[i] = true
                local g, stack = {}, { i }
                while #stack > 0 do
                    local j = table.remove(stack)
                    g[#g + 1] = pts[j]
                    for k = 1, #pts do
                        if not used[k] and pts[k].map == pts[j].map and (pts[k].x - pts[j].x) ^ 2 + (pts[k].y - pts[j].y) ^ 2 <= 6400 then
                            used[k] = true
                            stack[#stack + 1] = k
                        end
                    end
                end
                if #g >= 4 then
                    local sx, sy = 0, 0
                    for _, p in ipairs(g) do sx, sy = sx + p.x, sy + p.y end
                    local cx, cy = sx / #g, sy / #g
                    local ds, cells, nc = {}, {}, 0
                    for _, p in ipairs(g) do
                        ds[#ds + 1] = math.sqrt((p.x - cx) ^ 2 + (p.y - cy) ^ 2)
                        local key = floor(p.x / 15) .. ":" .. floor(p.y / 15)
                        if not cells[key] then cells[key] = true nc = nc + 1 end
                    end
                    table.sort(ds)
                    local rad = max(35, ds[floor(0.9 * (#ds - 1)) + 1] + 25)
                    areas[#areas + 1] = { map = g[1].map, x = cx, y = cy, r = rad, n = nc, total = nc,
                        mix = { { npc = npc, n = nc } }, d = nc / (math.pi * rad * rad) * 10000, learned = true }
                end
            end
        end
        if #areas == 0 then return nil end
        table.sort(areas, function(a, b) return a.total > b.total end)
        local where = ""
        for _, a in ipairs(areas) do
            if a.map == 1 and not where:find("k") then where = where .. "k" end
            if a.map == 0 and not where:find("e") then where = where .. "e" end
        end
        local c = { name = r.name, lo = r.lvl or 0, hi = r.lvl or 0, rank = 0, money = (r.m or 0) / max(1, r.n), where = where,
            spawns = 0, tail = 0, drops = {}, skin = {}, areas = areas, learnedOnly = true, gen = Drops.learnGen or 0 }
        -- its kind, by name: a new "Murloc Something" goes with the murlocs
        local _, byWord = Drops.KinIndex()
        c.kin = byWord[(r.name:match("^(%S+)") or ""):lower()]
        c.best = areas[1]
        return c
    end

    -- density grade of an area: spawns per 100x100 yards
    -- Density = how long 20 kills of the mob kind take in an area. Learned from your own kills (the time
    -- between kills of a kind, by 200-yard square, recent pace weighted most - it keeps learning); until you
    -- have enough there, estimated from the spawns (walking between them, ~20 s a fight, and no faster
    -- than they respawn). high: 20 kills in 10 min or less, medium: up to ~17 min, low: slower.
    K.CELL, K.PACE_HIGH, K.PACE_MED = 200, 30, 50
    function Drops.LearnPace(npc, map, x, y, now)
        local kind = Drops.KindOf(npc)
        Drops.lastKind = Drops.lastKind or {}
        local prev = Drops.lastKind[kind]
        Drops.lastKind[kind] = { t = now, map = map, x = x, y = y }
        if not prev or prev.map ~= map then return end
        local gap = now - prev.t
        if gap <= 0 or gap > 600 then return end -- over 10 minutes: a break, not the pace
        if (prev.x - x) ^ 2 + (prev.y - y) ^ 2 > 160000 then return end -- 400+ yd: moved on somewhere else
        Drops.AddPace(kind, map, (x + prev.x) / 2, (y + prev.y) / 2, gap)
    end
    function Drops.AddPace(kind, map, x, y, gap)
        DB.pace = DB.pace or {}
        local cells = DB.pace[kind] or {}
        DB.pace[kind] = cells
        local cx, cy = floor(x / K.CELL), floor(y / K.CELL)
        local key = map .. ":" .. cx .. ":" .. cy
        local c = cells[key] or { s = 0, n = 0, m = map, x = (cx + 0.5) * K.CELL, y = (cy + 0.5) * K.CELL }
        c.s, c.n = c.s + gap, c.n + 1
        if c.n > 60 then c.s, c.n = c.s / c.n * 40, 40 end -- the recent pace counts most
        cells[key] = c
    end
    -- once: the pace from the kills already saved (their times are to the minute; over a run of kills the
    -- gaps add up to the run's length, so the average holds)
    function Drops.SeedPace()
        if DB.paceSeeded then return end
        DB.paceSeeded = 1
        local byKind = {}
        for npc, str in pairs(DB.spots or {}) do
            local kind = Drops.KindOf(npc)
            for entry in str:gmatch("[^;]+") do
                local mp, x, y, t = entry:match("^(%-?%d+):(%-?%d+):(%-?%d+):(%d+)$")
                if mp then
                    byKind[kind] = byKind[kind] or {}
                    table.insert(byKind[kind], { m = tonumber(mp), x = tonumber(x), y = tonumber(y), t = tonumber(t) * 60 })
                end
            end
        end
        for kind, ev in pairs(byKind) do
            table.sort(ev, function(a, b) return a.t < b.t end)
            for i = 2, #ev do
                local a, b = ev[i - 1], ev[i]
                local gap = b.t - a.t
                if a.m == b.m and gap <= 600 and (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 <= 160000 then
                    Drops.AddPace(kind, b.m, (a.x + b.x) / 2, (a.y + b.y) / 2, gap)
                end
            end
        end
    end
    -- your seconds per kill of a kind in a circle (the squares in and around it), and the kills it's from
    function Drops.LearnedPace(kind, a)
        if not DB.paceSeeded then Drops.SeedPace() end
        local cells = DB.pace and DB.pace[kind]
        if not cells or not a.map or not a.x then return nil, 0 end
        local s, n = 0, 0
        local R = (a.r or 0) + K.CELL * 0.7
        for _, c in pairs(cells) do
            if c.m == a.map and (c.x - a.x) ^ 2 + (c.y - a.y) ^ 2 <= R * R then s, n = s + c.s, n + c.n end
        end
        if n == 0 then return nil, 0 end
        return s / n, n
    end
    -- from the spawns alone: ~20 s a fight plus walking (7 yd/s) to the next one, and no faster than they
    -- respawn (one kill per spawn point per respawn)
    function Drops.EstPace(a, npc)
        local total = a.total or a.n or 0
        if total <= 0 then return 120 end
        local spacing = math.sqrt(math.pi * max(a.r or 50, 30) ^ 2 / total)
        local rs = npc and Drops.Respawn(npc) or nil
        return max(20 + spacing / 7, (rs or 360) / total)
    end
    -- seconds per kill in a circle: your pace there blended in as kills add up (8 kills: half and half)
    function Drops.Pace(a, npc)
        npc = npc or a.kinOf or (a.mix and a.mix[1] and a.mix[1].npc)
        local est = Drops.EstPace(a, npc)
        local learned, n = nil, 0
        if npc then learned, n = Drops.LearnedPace(Drops.KindOf(npc), a) end
        if not learned then return est, 0, est end
        local w = n / (n + 8)
        return learned * w + est * (1 - w), n, est
    end
    -- grade, colour, seconds for 20 kills, your kills it's learned from
    function Drops.Grade(a, npc)
        if not a then return nil end
        local secs, n = Drops.Pace(a, npc)
        if secs <= K.PACE_HIGH then return "high", { 0.2, 1, 0.2 }, secs * 20, n end
        if secs <= K.PACE_MED then return "medium", { 1, 0.85, 0.1 }, secs * 20, n end
        return "low", { 1, 0.25, 0.2 }, secs * 20, n
    end
    -- "~9 min" for 20 kills
    function Drops.T20(secs)
        if not secs then return "?" end
        local m = secs / 60
        return m < 1 and "<1 min" or format("~%d min", floor(m + 0.5))
    end

    -- your own looting record for a mob type
    local function Own(npc)
        return DB.loot and DB.loot[npc]
    end

    -- what one unit of an item fetches: the best AH after its cut, or a vendor (cached a minute)
    -- What an openable item holds (clams, crates, lockboxes): { {id, p, n}, ... }, locked (needs lockpicking)
    local contCache = {}
    function Drops.Contents(id)
        local c = contCache[id]
        if c == nil then
            local str = ForeverPricesDropsDB and ForeverPricesDropsDB.o and ForeverPricesDropsDB.o[id]
            c = false
            if str then
                local locked = str:sub(1, 2) == "L|"
                c = { locked = locked, list = ParseList(locked and str:sub(3) or str) }
            end
            contCache[id] = c
        end
        if not c then return nil end
        return c.list, c.locked
    end
    -- can you open it: locked boxes need a rogue's lockpicking
    local function CanOpen(locked)
        if not locked then return true end
        local _, class = UnitClass and UnitClass("player")
        return class == "ROGUE"
    end
    Drops.CanOpen = CanOpen

    -- what opening one is worth: its contents at their own best value (each content valued without opening further)
    local opening = {}
    function Drops.OpenValue(id)
        local list, locked = Drops.Contents(id)
        if not list or opening[id] then return nil end
        opening[id] = true
        local v = 0
        for _, x in ipairs(list) do
            local each = Drops.UnitValue(x.id) or 0
            v = v + x.p * (x.n or 1) * each
        end
        opening[id] = nil
        return v, locked, list
    end

    function Drops.UnitValue(id)
        if time() - valTime > 60 then wipe(valCache) valTime = time() end
        local v = valCache[id]
        if v then return v[1], v[2], v[3], v[4] end
        local vendor = VendorSellPrice(id) or 0
        local where, ah = PriceHist.BestSell(id)
        if ah and ah > vendor then
            -- an AH price counts for farming only with buyers behind it: purchases seen there (full scans
            -- telling sales from expiries, or your own sales). Listings nobody is seen buying - however many
            -- are up - count at most 3x vendor until a purchase shows up.
            local paid = PriceHist.Evidence(where, id)
            if not paid then
                local other = where == "Faction" and "Neutral" or "Faction"
                paid = PriceHist.Evidence(other, id)
                if paid then where = other end
            end
            local tentative = 1
            if not paid then
                -- buyers seen in one scan comparison only (a few bought): counts at 80% until another confirms
                for _, kind in ipairs({ where, where == "Faction" and "Neutral" or "Faction" }) do
                    local vv = Market(kind).vel and Market(kind).vel[id]
                    if vv and vv.rp and (vv.bu or 0) >= 3 and (vv.bn or 0) >= 1 then paid, where, tentative = vv.rp, kind, 0.8 break end
                end
            end
            if paid then
                local net = min(ah, paid * (1 - CUT[where])) * tentative -- what buyers have actually paid, after the cut
                -- (3rd, 4th: the listing and the buyers' price it came from - which of the two set the value)
                v = net > vendor and { net, where, ah * tentative, paid * (1 - CUT[where]) * tentative } or { vendor, "vendor" }
            else
                local capped = min(ah, vendor * 3)
                v = { max(vendor, capped), capped > vendor and "thin" or "vendor" }
            end
        else
            v = { vendor, "vendor" }
        end
        -- clams and the like: worth what's inside when that's more (and you can open it)
        local opened, locked = Drops.OpenValue(id)
        if opened and opened > v[1] and CanOpen(locked) then v = { opened, "open" } end
        valCache[id] = v
        return v[1], v[2], v[3], v[4]
    end

    -- drops of a mob type, base data blended with your own kills:
    -- { {id, p (chance per kill), n (average count), own (true if you've seen it)}, ... }, kills, base, own
    function Drops.Of(npc)
        local base, own = Drops.Base(npc), Own(npc)
        local kills = own and own.n or 0
        local list, byId = {}, {}
        if base then
            for _, d in ipairs(base.drops) do
                local x = { id = d.id, p = d.p, n = d.n, baseP = d.p }
                byId[d.id] = x
                list[#list + 1] = x
            end
        end
        if kills > 0 then
            for id, o in pairs(own.i or {}) do
                local x = byId[id]
                if not x then
                    x = { id = id, p = 0, n = 1 }
                    byId[id] = x
                    list[#list + 1] = x
                end
                x.own = o.k
            end
            -- blend: the base data weighs like K.PRIOR kills (nothing in the base data: your kills alone).
            -- Items the base data doesn't list (WoW Forever's new items, or ones it has too rare to list)
            -- count at your own rate, only lightly held back while you have few kills.
            local w = (base and not base.learnedOnly) and K.PRIOR or 0
            for _, x in ipairs(list) do
                local o = own.i and own.i[x.id]
                local k = o and o.k or 0
                local wx = x.baseP and w or min(w, 5)
                x.p = (k + (x.baseP or 0) * wx) / (kills + wx)
                x.new = not x.baseP or nil -- learned from your looting alone
                if o and o.k > 0 then x.n = (o.u / o.k * kills + x.n * wx) / (kills + wx) end
            end
        end
        table.sort(list, function(a, b) return a.p > b.p end)
        return list, kills, base, own
    end

    -- expected value of one kill: items (at today's prices), the long tail of rare drops, money
    -- A farm is worth what drops reliably: items you get at least every ~20 kills (K.STEADY) plus money.
    -- Rarer drops (a 1% green) are luck: shown apart, never what ranks a farm.

    Drops.STEADY = K.STEADY

    -- per kill: steady value, rare-drop value, money, skinning, drops list (x.val, x.steady), your kills
    -- World drops WoW Forever added (Waylaid Crates, its scrolls): any mob can drop them, so they're learned
    -- across all your kills as a family - the items sharing a name before ":" (all "Waylaid Crate: ..."),
    -- once seen from 2+ mob types. Chance per kill = kills that gave one / all your looted kills; value =
    -- the average of what you got. Counted as steady: pooled over every kill, it's a dependable trickle.
    function Drops.WorldDrops()
        local gen = Drops.learnGen or 0
        if Drops.worldCache and Drops.worldCache.gen == gen then return Drops.worldCache.fam, Drops.worldCache.of end
        local fam, of, total = {}, {}, 0
        for npc, r in pairs(DB.loot or {}) do
            total = total + (r.n or 0)
            for id, o in pairs(r.i or {}) do
                if id > 30000 then -- not an item of the original game
                    local nm = NameOf(id) or ""
                    local key = nm:match("^([^:]+):") or nm
                    if key ~= "" then
                        local f = fam[key]
                        if not f then f = { key = key, k = 0, u = 0, npcs = {}, nNpc = 0, members = {} } fam[key] = f end
                        f.k, f.u = f.k + (o.k or 0), f.u + (o.u or 0)
                        if not f.npcs[npc] then f.npcs[npc] = true f.nNpc = f.nNpc + 1 end
                        f.members[id] = (f.members[id] or 0) + (o.u or 0)
                    end
                end
            end
        end
        for key, f in pairs(fam) do
            if f.nNpc < 2 or total <= 0 then
                fam[key] = nil
            else
                f.p = f.k / total
                f.n = f.u / max(1, f.k)
                local sum, cnt, top, topN = 0, 0, nil, 0
                for id, n in pairs(f.members) do
                    sum, cnt = sum + n * (Drops.UnitValue(id) or 0), cnt + n
                    if n > topN then top, topN = id, n end
                    of[id] = f
                end
                f.each = cnt > 0 and sum / cnt or 0
                f.id = top
            end
        end
        Drops.worldCache = { gen = gen, fam = fam, of = of }
        return fam, of
    end

    function Drops.PerKill(npc)
        local list0, kills, base, own = Drops.Of(npc)
        local steady, rare = 0, 0
        -- world drop families replace their single items (pooled over all your kills)
        local fam, of = Drops.WorldDrops()
        local list = {}
        for _, x in ipairs(list0) do if not of[x.id] then list[#list + 1] = x end end
        for _, f in pairs(fam) do
            list[#list + 1] = { id = f.id, p = f.p, n = f.n, world = f, new = true }
        end
        for _, x in ipairs(list) do
            local v = x.world and x.world.each or Drops.UnitValue(x.id)
            x.val = x.p * x.n * v
            x.steady = x.world and true or x.p >= K.STEADY
            if x.steady then steady = steady + x.val else rare = rare + x.val end
        end
        local money = (own and own.n and own.n > 0 and own.m) and (own.m / own.n) or (base and base.money or 0)
        rare = rare + (base and base.tail or 0)
        local skin = 0
        if base then for _, x in ipairs(base.skin) do if x.p >= K.STEADY then skin = skin + x.p * x.n * Drops.UnitValue(x.id) end end end
        return steady + money, rare, money, skin, list, kills
    end

    -- A farm area as a whole: every mob type in its circle, weighted by how many of each spawn there.
    -- Returns steady value per kill, rare value, drops (combined, x.p = chance per kill in this area), mix.
    function Drops.AreaPerKill(a, fallbackNpc)
        local mix0 = (a and a.mix) or { { npc = fallbackNpc, n = 1 } }
        -- rares, elites and bosses that happen to spawn there aren't part of the farm (unless it's theirs)
        local mix = {}
        for _, m in ipairs(mix0) do
            local mb = Drops.Base(m.npc)
            if m.npc == fallbackNpc or not mb or (mb.rank or 0) == 0 then mix[#mix + 1] = m end
        end
        if #mix == 0 then mix = mix0 end
        local total = 0
        for _, m in ipairs(mix) do total = total + m.n end
        local steady, rare, byId, list = 0, 0, {}, {}
        for _, m in ipairs(mix) do
            local share = m.n / max(1, total)
            local st, ra, _, _, drops = Drops.PerKill(m.npc)
            steady, rare = steady + st * share, rare + ra * share
            for _, x in ipairs(drops) do
                local y = byId[x.id]
                if not y then y = { id = x.id, p = 0, val = 0, world = x.world, new = x.new, n = x.n } byId[x.id] = y list[#list + 1] = y end
                y.p, y.val = y.p + x.p * share, y.val + (x.val or 0) * share
            end
        end
        for _, y in ipairs(list) do y.steady = y.world and true or y.p >= K.STEADY end
        table.sort(list, function(p, q) return p.val > q.val end)
        return steady, rare, list, mix
    end

    local function Short(c)
        c = floor(c + 0.5)
        return c < 0 and ("|cffff8080-|r" .. Money(-c)) or Money(c)
    end

    ------------------------------------------------------------------ what your farming actually earned
    -- DB.farmStats[npc] = { cur = {v, k, start, last}  (last session: ended by a 30 min break),
    --                       v, k, secs (lifetime value, kills, time spent) }

    function Drops.NoteFarm(npc, value, qc)
        DB.farmStats = DB.farmStats or {}
        local fs = DB.farmStats[npc]
        if not fs then fs = { v = 0, k = 0, secs = 0 } DB.farmStats[npc] = fs end
        local now = time()
        local s = fs.cur
        if not s or now - s.last > K.GAP then
            s = { v = 0, k = 0, start = now, last = now }
            fs.cur = s
            fs.secs = fs.secs + 60 -- the first kill of a session counts as a minute's work
        else
            fs.secs = fs.secs + (now - s.last)
        end
        s.v, s.k, s.last = s.v + value, s.k + 1, now
        fs.v, fs.k = fs.v + value, fs.k + 1
        -- the session counts only loot from while you're inside the circle (30 s grace for a corpse
        -- that dropped just past the edge); loot from a break outside isn't part of it
        -- every active farm you're inside right now gets it: any mob type in that place counts - except
        -- a mob that belongs to one of your active farms (its own type, joined camps, its kind nearby):
        -- that farm gets it, not every overlapping circle
        local rel = Drops.FarmOf and Drops.FarmOf(npc)
        local relIn = rel and DB.farmStats[rel] and DB.farmStats[rel].ps
        if not (relIn and relIn.open and (relIn.inside or (relIn.out and now - relIn.out <= 30))) then rel = nil end
        -- a farm whose session ended for want of kills starts a new one with this kill, if you're inside it
        for farm, rec in pairs(DB.farmStats) do
            local ps = rec.ps
            if ps and not ps.open and ps.idleEnd and ps.inside and (not rel or farm == rel) and Drops.IsActive(farm) then
                ps.idleEnd = nil
                Drops.Presence(farm, true, 0)
            end
        end
        for farm, rec in pairs(DB.farmStats) do
            local ps = rec.ps
            if (not rel or farm == rel) and ps and ps.open and (ps.inside or (ps.out and now - ps.out <= 30)) then
                ps.v, ps.k = ps.v + value, ps.k + 1
                ps.lk = now -- its last kill (a farm with none for a while has gone quiet)
                rec.pv, rec.pk = (rec.pv or 0) + value, (rec.pk or 0) + 1 -- lifetime at this farm (the place)
                -- greens / blues / epics looted here
                if qc and next(qc) then
                    ps.q, rec.pq = ps.q or {}, rec.pq or {}
                    for q, n in pairs(qc) do ps.q[q] = (ps.q[q] or 0) + n rec.pq[q] = (rec.pq[q] or 0) + n end
                end
            end
        end
    end

    -- Time spent inside the farm's circle, per session (fs.ps): the clock runs only while you're
    -- inside; stepping out pauses it, and more than K.PAUSE (10 minutes) out ends the session. Logging out inside keeps
    -- it open: it carries on if you log back in still inside (time offline doesn't count).

    local lastTick, firstTick = nil, true
    local lastPos -- where you were at the last check (for spotting teleports)
    function Drops.Presence(npc, inside, dt)
        DB.farmStats = DB.farmStats or {}
        local fs = DB.farmStats[npc]
        if not fs then fs = { v = 0, k = 0, secs = 0 } DB.farmStats[npc] = fs end
        local ps, now = fs.ps, time()
        -- ended for want of kills: stays ended until your next kill inside it (no empty sessions)
        if ps and not ps.open and ps.idleEnd then ps.inside = inside return end
        -- you left and didn't come back within the hour: that session is over (it keeps what it had:
        -- the time you spent inside and what you looted inside)
        if ps and ps.open and now - (ps.last or ps.start) > K.PAUSE then ps.open = false end
        if inside then
            if not ps or not ps.open then
                if ps then
                    fs.psLast = ps -- the session before, for "last session"
                    -- older sessions stay findable a while: their loot can still sell later
                    fs.hist = fs.hist or {}
                    table.insert(fs.hist, ps)
                    while #fs.hist > 10 do table.remove(fs.hist, 1) end
                end
                ps = { open = true, start = now, secs = 0, v = 0, k = 0 }
                fs.ps = ps
                -- what getting here cost (food, potions on the way) belongs to this session
                if fs.pendCost then
                    for kind, amt in pairs(fs.pendCost) do
                        ps.cost = (ps.cost or 0) + amt
                        ps.costs = ps.costs or {}
                        ps.costs[kind] = (ps.costs[kind] or 0) + amt
                        fs.pcost = (fs.pcost or 0) + amt
                        fs.pcosts = fs.pcosts or {}
                        fs.pcosts[kind] = (fs.pcosts[kind] or 0) + amt
                    end
                    fs.pendCost = nil
                end
            end
            ps.out = nil
            ps.inside = true
            ps.secs = ps.secs + dt
            fs.inside = (fs.inside or 0) + dt
            ps.last = now
        elseif ps and ps.open then
            if firstTick and ps.inside then
                ps.open = false -- logged out inside, logged back in somewhere else
            else
                ps.out = ps.out or now
                if now - ps.out > K.PAUSE then ps.open = false end
            end
            ps.inside = false
        end
    end
    -- the farm session you're in right now (for tagging loot): farm npc, session start
    -- The farms you picked are per character (another character doesn't start out on them):
    -- DB.farmActiveBy["Name-Realm"] = { npcID, ... }
    function Drops.ActiveList()
        DB.farmActiveBy = DB.farmActiveBy or {}
        if DB.settings.farmActive then
            -- from before farms were per character: whose pick it was isn't known, so nobody inherits it
            DB.settings.farmActive = nil
        end
        local key = CharName() .. "-" .. (GetRealmName and GetRealmName() or "")
        local list = DB.farmActiveBy[key]
        if not list then list = {} DB.farmActiveBy[key] = list end
        -- farms added with "Add it" before they joined the farm you were at: several active without
        -- 'Select several' can only have come from there - join them to the first
        -- (once: ticking several farms in the farm list is how you farm several now)
        DB.farmJoinedBy = DB.farmJoinedBy or {}
        if #list > 1 and not DB.settings.farmMulti and not DB.farmJoinedBy[key] then
            DB.farmLinks = DB.farmLinks or {}
            DB.farmLinks[list[1]] = DB.farmLinks[list[1]] or {}
            for i = #list, 2, -1 do
                local n = table.remove(list, i)
                local have = false
                for _, L in ipairs(DB.farmLinks[list[1]]) do if L == n then have = true end end
                if not have then table.insert(DB.farmLinks[list[1]], n) end
            end
            Drops.learnGen = (Drops.learnGen or 0) + 1
        end
        DB.farmJoinedBy[key] = true
        return list
    end
    function Drops.SetActive(list)
        local cur = Drops.ActiveList()
        wipe(cur)
        for _, x in ipairs(list or {}) do cur[#cur + 1] = x end
    end
    function Drops.FarmTag()
        local now = time()
        for _, npc in ipairs(Drops.ActiveList()) do
            local fs = DB.farmStats and DB.farmStats[npc]
            local ps = fs and fs.ps
            if ps and ps.open and (ps.inside or (ps.out and now - ps.out <= 30)) then return npc, ps.start end
        end
    end

    -- items looted in a farm session were sold: swap their estimated value for what they fetched
    function Drops.Realized(npc, start, qty, proceeds, est)
        local fs = DB.farmStats and DB.farmStats[npc]
        if not fs then return end
        local sess
        if fs.ps and fs.ps.start == start then sess = fs.ps end
        if not sess then for _, h in ipairs(fs.hist or {}) do if h.start == start then sess = h end end end
        if sess then
            sess.real, sess.realEst, sess.realQ = (sess.real or 0) + proceeds, (sess.realEst or 0) + est, (sess.realQ or 0) + qty
        end
        fs.preal, fs.prealEst = (fs.preal or 0) + proceeds, (fs.prealEst or 0) + est
    end

    -- a session's value: loot at its estimate, except what has sold - that at what it fetched
    function Drops.SessionValue(ps)
        return ps.v - (ps.realEst or 0) + (ps.real or 0) - (ps.cost or 0)
    end

    function Drops.NewLogin() lastTick, firstTick, lastPos = nil, true, nil end -- (what a login looks like, for tests)
    -- A teleport (Hearthstone, portal, a mage port): a jump no mount or flight path could make, or onto
    -- another continent / into an instance. Landing more than K.LEAVE yards from a farm ends its session
    -- right away instead of waiting the hour.

    -- called on every directions update: which active farms you're inside, how far the nearest area of
    -- each is (nil: another continent), and where you are
    function Drops.TickPresence(insideOf, distOf, px, py, inst)
        local t = GetTime()
        local dt = lastTick and min(2, t - lastTick) or 0 -- loading screens / time offline don't count
        local jumped = false
        if px and lastPos then
            if inst ~= lastPos.inst then
                jumped = true
            else
                local moved = math.sqrt((px - lastPos.x) ^ 2 + (py - lastPos.y) ^ 2)
                local secs = max(0.05, t - lastPos.t)
                if moved > 300 and moved / secs > 100 then jumped = true end -- faster than any mount or taxi
            end
        end
        if px then lastPos = { x = px, y = py, inst = inst, t = t } end
        lastTick = t
        for npc, inside in pairs(insideOf) do
            if jumped and not inside and (not distOf or not distOf[npc] or distOf[npc] > K.LEAVE) then
                local fs = DB.farmStats and DB.farmStats[npc]
                if fs and fs.ps and fs.ps.open then
                    fs.ps.open = false
                    fs.ps.inside = false
                end
            else
                Drops.Presence(npc, inside, dt)
            end
        end
        firstTick = false
    end

    -- "1g 20s in 25 min (38 kills, 2g 88s/hour)"
    local function EarnText(v, k, secs)
        local mins = max(1, secs / 60)
        return format("%s in %s (%d kill%s, %s/hour)", Short(v), mins >= 90 and format("%.1f h", mins / 60) or format("%d min", floor(mins + 0.5)),
            k, k == 1 and "" or "s", Short(v / mins * 60))
    end
    -- "; after 12s repairs, 8s food & drink" (costs already taken off)
    function Drops.CostText(costs)
        if not costs then return "" end
        local parts = {}
        for _, kind in ipairs({ "repairs", "food & drink", "consumables" }) do
            if (costs[kind] or 0) >= 1 then parts[#parts + 1] = Short(costs[kind]) .. " " .. kind end
        end
        return #parts > 0 and ("; |cffff8080after " .. table.concat(parts, ", ") .. "|r") or ""
    end
    -- your earnings at a farm: fs, session text, lifetime text, session still going
    -- (sessions timed inside the farm's circle when you've been there with it active; else by kills)
    function Drops.Earned(npc)
        local fs = DB.farmStats and DB.farmStats[npc]
        if not fs or (fs.k == 0 and not fs.ps and (fs.pk or 0) == 0) then return nil end
        local life
        if (fs.pk or 0) > 0 and (fs.inside or 0) >= 60 then
            life = EarnText(fs.pv - (fs.prealEst or 0) + (fs.preal or 0) - (fs.pcost or 0), fs.pk, fs.inside) .. " at this farm"
                .. Drops.CostText(fs.pcosts)
        else
            life = EarnText(fs.v, fs.k, fs.secs)
        end
        local ps = fs.ps
        if ps and (ps.open or ps.secs >= 60) then
            local ongoing = ps.open and time() - (ps.last or ps.start) <= K.PAUSE
            if not ongoing then ps.open = false end
            local sold = (ps.realQ or 0) > 0 and format("; %d sold for %s (est. %s)", ps.realQ, Short(ps.real), Short(ps.realEst)) or ""
            return fs, EarnText(Drops.SessionValue(ps), ps.k, max(60, ps.secs)) .. " inside the farm" .. sold .. Drops.CostText(ps.costs), life, ongoing, ps
        end
        local s = fs.cur
        local sessSecs = s and (s.last - s.start + 60) or 60
        return fs, s and EarnText(s.v, s.k, sessSecs), life, s and (time() - s.last <= K.GAP)
    end

    -- expected greens/blues/epics per kill at a farm: its mob types weighted by how many of each spawn
    -- there (rares and elites left out, like the value per kill)
    function Drops.QualityPerKill(npc)
        local b = Drops.Base(npc)
        if not b then return nil end
        local out, total = { [2] = 0, [3] = 0, [4] = 0 }, 0
        for _, m in ipairs((b.best and b.best.mix) or { { npc = npc, n = 1 } }) do
            local mb = Drops.Base(m.npc)
            if mb and mb.qual and (mb.rank or 0) == 0 or m.npc == npc then
                mb = mb or b
                for q = 2, 4 do out[q] = out[q] + (mb.qual and mb.qual[q] or 0) * (m.n or 1) end
                total = total + (m.n or 1)
            end
        end
        if total <= 0 then return nil end
        for q = 2, 4 do out[q] = out[q] / total end
        return out
    end

    -- "3.5 green, 0.1 blue per 100 kills (~6/hour at your pace); you: 2 green in 36 kills"
    function Drops.QualityText(npc)
        local QCOL = { [2] = "|cff1eff00", [3] = "|cff0070dd", [4] = "|cffa335ee" }
        local QNAME = { [2] = "green", [3] = "blue", [4] = "epic" }
        local function Avg(x) return x >= 10 and format("%d", floor(x + 0.5)) or (x >= 1 and format("%.1f", x) or (x >= 0.1 and format("%.2f", x) or (x > 0 and format("%.3f", x) or "0"))) end
        local per = Drops.QualityPerKill(npc)
        local fs = DB.farmStats and DB.farmStats[npc]
        local parts = {}
        if per then
            for q = 2, 4 do
                if per[q] > 0 then parts[#parts + 1] = QCOL[q] .. Avg(per[q] * 100) .. " " .. QNAME[q] .. "|r" end
            end
        end
        local exp = #parts > 0 and (table.concat(parts, ", ") .. " |cff888888per 100 kills|r") or "|cff888888none in the data|r"
        -- per hour at your pace here
        if per and fs and (fs.pk or 0) >= 5 and (fs.inside or 0) >= 300 then
            local kph = fs.pk / fs.inside * 3600
            local g = (per[2] + per[3] + per[4]) * kph
            if g > 0 then exp = exp .. format(" |cff888888(~%s an hour at your pace)|r", Avg(g)) end
        end
        local mine = ""
        if fs and (fs.pk or 0) > 0 then
            local got = {}
            for q = 2, 4 do
                local n = fs.pq and fs.pq[q] or 0
                if n > 0 then got[#got + 1] = QCOL[q] .. n .. " " .. QNAME[q] .. "|r" end
            end
            mine = format("; |cffffffffyou:|r %s in %d kills here", #got > 0 and table.concat(got, ", ") or "none yet", fs.pk)
        end
        return exp .. mine
    end

    -- How this mob's drops moved over the last 24 hours (the same window as the farm list's winners - the
    -- last two scans are often minutes apart while the AH scans itself): what its items bring a kill now
    -- against 24 hours ago (each drop's chance x count x its value, the AH ones scaled by how their price
    -- on that AH moved; vendor-priced drops and money stay put). One wild listing can't swing
    -- it: an item's move is held to between -80% and +400%. Sold out since: counted unchanged.
    -- -> % change, items compared, the item that moved the kill's value most (id, its own %)
    function Drops.MobTrendSimple(npc, list)
        if not list then list = select(5, Drops.PerKill(npc)) end
        local before, now, n, top, topD = 0, 0, 0, nil, 0
        for _, x in ipairs(list or {}) do
            if not x.world and (x.val or 0) > 0 then
                local r = 1
                local _, where = Drops.UnitValue(x.id)
                if where == "Faction" or where == "Neutral" then
                    local _, pb, pn = Drops.Today(where, x.id)
                    if pb and pb > 0 then
                        n = n + 1
                        if pn then r = max(0.2, min(5, pn / pb)) end
                    end
                end
                before = before + x.val
                now = now + x.val * r
                local d = math.abs(x.val * r - x.val)
                if r ~= 1 and d > topD then top, topD = { id = x.id, pct = (r - 1) * 100 }, d end
            end
        end
        if n == 0 or before <= 0 then return nil end
        return (now / before - 1) * 100, n, top
    end

    -- What each mob drop is really worth (the value farming counts: buyers' prices after the AH's cut,
    -- else vendor), kept once an hour after a scan for the last 40 hours (all a day-ago comparison needs): DB.valHist[id] = "hour:copper;..."
    -- (hex). Only drops the AH values (vendor-priced ones never move). Done a slice at a time.
    function Drops.RecordValues()
        local hour = floor(time() / 3600)
        -- (per ruleset, with its prices: what a drop is worth depends on that server's auction houses)
        if realmDB.limbo or realmDB.valHistH == hour or Drops.recording then return end
        realmDB.valHistH = hour
        realmDB.valHist = realmDB.valHist or {}
        local VH = realmDB.valHist
        local ids = {}
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            for id in pairs(Market(kind).items or {}) do
                if not ids[id] and Drops.Sources(id) then ids[id] = true ids[#ids + 1] = id end
            end
        end
        Drops.ClearValues()
        Drops.recording = true
        local i = 0
        local function Slice()
            for _ = 1, 150 do
                i = i + 1
                local id = ids[i]
                if not id then Drops.recording = nil return end
                local v, where = Drops.UnitValue(id)
                local str = VH[id]
                if v and v > 0 and (where ~= "vendor" or str) then
                    local pts = {}
                    for pt in (str or ""):gmatch("[^;]+") do
                        local h = tonumber(pt:match("^(%x+):") or "", 16)
                        if h and h > hour - 40 and h < hour then pts[#pts + 1] = pt end
                    end
                    pts[#pts + 1] = format("%x:%x", hour, floor(v + 0.5))
                    VH[id] = table.concat(pts, ";")
                end
            end
            C_Timer.After(0, Slice)
        end
        Slice()
    end
    local function Mid(t)
        if #t == 0 then return nil end
        table.sort(t)
        local n = #t
        return n % 2 == 1 and t[(n + 1) / 2] or (t[n / 2] + t[n / 2 + 1]) / 2
    end
    -- the drop's value a day ago: the middle of what it was worth 20-36 hours ago
    function Drops.ValueAgo(id, now)
        local str = realmDB and realmDB.valHist and realmDB.valHist[id]
        if not str then return nil end
        local vals = {}
        for h, v in str:gmatch("(%x+):(%x+)") do
            local t = tonumber(h, 16) * 3600
            if t >= now - 36 * 3600 and t <= now - 20 * 3600 then vals[#vals + 1] = tonumber(v, 16) end
        end
        return Mid(vals)
    end
    -- until there's a day of that: how its listings moved - the middle price of the last 6 hours' scans
    -- against the middle of 20-36 hours ago (else the last scan before that, up to 3 days back)
    function Drops.ListingMove(kind, id, now)
        local old, new, lastBefore, firstIn = {}, {}, nil, nil
        for _, pt in ipairs(Series.Get(kind, id)) do
            if (pt.q or 0) > 0 then
                if pt.t >= now - 36 * 3600 and pt.t <= now - 20 * 3600 then old[#old + 1] = pt.p end
                if pt.t < now - 20 * 3600 and pt.t >= now - 72 * 3600 then lastBefore = pt.p end
                if pt.t >= now - 86400 and not firstIn then firstIn = pt.p end
                if pt.t >= now - 6 * 3600 then new[#new + 1] = pt.p end
            end
        end
        local e = Market(kind).items and Market(kind).items[id]
        if e and e.t and e.t >= now - 6 * 3600 and (e.q or 0) > 0 then new[#new + 1] = e.p end
        -- (no scan that long ago: the day's first, like the farm list's winners)
        if #old == 0 then old[1] = lastBefore or firstIn end
        local a, b = Mid(old), Mid(new)
        if not a or not b or a <= 0 then return nil end
        return b / a, a, b
    end
    -- How one drop's worth (what farming counts it at) moved over the last 24 hours: its value now over a
    -- day ago (the middle of 20-36 hours back, kept hourly; until a day of that exists, from the middle
    -- listings then and now, each held to what buyers pay - the value is the lower of the two, so a
    -- listing jump only counts as far as the listing is what holds it down: Linen tripling its listings
    -- while buyers still pay 27c didn't make it worth three times more). Held to x0.2..x5.
    -- -> ratio, estimated from listings, the AH it's counted at; nil: vendor-priced or nothing to compare
    function Drops.ValueMove(id, now)
        now = now or time()
        local vn, where, _, paidNow = Drops.UnitValue(id)
        if not vn or vn <= 0 or where == "vendor" then return nil end
        local vb = Drops.ValueAgo(id, now)
        local guess
        if not vb and (where == "Faction" or where == "Neutral") then
            local mv, lOld, lNew = Drops.ListingMove(where, id, now)
            if mv then
                guess = true
                if paidNow and paidNow > 0 then
                    local cut = 1 - (CUT[where] or 0)
                    vb = vn * min(lOld * cut, paidNow) / min(lNew * cut, paidNow)
                else
                    vb = vn / mv
                end
            end
        end
        if not vb or vb <= 0 then return nil end
        return max(0.2, min(5, vn / vb)), guess, where
    end

    -- How a mob's drops moved over the last 24 hours, in what a kill really brings: each drop's chance x
    -- count x its value now, against its value a day ago (middle of 20-36 hours back, so one odd scan
    -- can't make it; listings' move until a day of values is kept). A drop's move is held to -80%..+400%.
    -- Vendor-priced drops and money count, unchanged. 'thin': under half of the moved value has 20+
    -- sales in the last 24 hours behind it. /fp trend: back to the simple way (the last 24 hours'
    -- cheapest listing, first scan against now).
    -- -> % change, drops compared, the drop that moved the kill's value most { id, pct }, estimated, thin
    function Drops.MobTrend(npc, list)
        if DB.settings and DB.settings.trendSimple then return Drops.MobTrendSimple(npc, list) end
        if not list then list = select(5, Drops.PerKill(npc)) end
        local now = time()
        local before, after, n, top, topD, est, cmpV, backed = 0, 0, 0, nil, 0, false, 0, 0
        for _, x in ipairs(list or {}) do
            -- (steady drops only, like 'Worth per kill': a rare drop's price says little about what you farm)
            if not x.world and x.steady and (x.val or 0) > 0 then
                local r = 1
                local mr, guess, where = Drops.ValueMove(x.id, now)
                if mr then
                    n = n + 1
                    est = est or guess or false
                    r = mr
                    local sold = (where == "Faction" or where == "Neutral") and Drops.Today(where, x.id) or 0
                    cmpV = cmpV + x.val
                    if (sold or 0) >= 20 then backed = backed + x.val end
                end
                before = before + x.val / r
                after = after + x.val
                local d = math.abs(x.val - x.val / r)
                if r ~= 1 and d > topD then top, topD = { id = x.id, pct = (r - 1) * 100 }, d end
            end
        end
        if n == 0 or before <= 0 then return nil end
        return (after / before - 1) * 100, n, top, est, cmpV > 0 and backed < cmpV * 0.5
    end

    -- lines for a mob's tooltip
    function Drops.MobTooltip(tt, npc)
        local steady, rare, money, skin, list, kills = Drops.PerKill(npc)
        if steady + rare <= 0 and #list == 0 then return end
        -- top right, beside the name: how its items' worth moved over the last 24 hours
        local pct, nCmp, top, est, thin = Drops.MobTrend(npc, list)
        local right = tt.GetName and tt:GetName() and _G[tt:GetName() .. "TextRight1"]
        if pct and type(right) == "table" and right.SetText then
            local col = thin and "aaaaaa" or (pct >= 0.5 and "40ff40" or (pct <= -0.5 and "ff6060" or "aaaaaa"))
            right:SetText(format("|cff%s%s%.0f%%|r", col, pct >= 0.5 and "+" or "", math.abs(pct) < 0.5 and 0 or pct))
            right:Show()
        end
        tt:AddLine(" ")
        tt:AddDoubleLine("|cffffd100Worth per kill:|r ~" .. Short(steady) .. (rare >= 1 and format(" |cff888888(+%s rare drops)|r", Short(rare)) or ""),
            kills > 0 and format("|cff888888your kills: %d|r", kills) or "|cff888888base data|r", 1, 1, 1, 1, 1, 1)
        if pct then
            local simple = DB.settings and DB.settings.trendSimple
            tt:AddLine(format("|cff888888Last 24 hours:|r %s%s%%|r |cff888888per kill (%s of %d %sdrop%s%s%s%s)|r",
                thin and "|cffaaaaaa" or (pct >= 0.5 and "|cff40ff40" or (pct <= -0.5 and "|cffff6060" or "|cffaaaaaa")),
                math.abs(pct) < 0.5 and "0" or format("%+.0f", pct),
                simple and "cheapest listings" or "value", nCmp, simple and "" or "steady ", nCmp == 1 and "" or "s",
                top and format("; most: %s %+.0f%%", (GetItemInfo(top.id)) or ("item " .. top.id), top.pct) or "",
                est and "; from listing prices until a day of values is kept" or "",
                thin and "; few sales behind it" or ""), 1, 1, 1, true)
        end
        local shift = IsShiftKeyDown()
        local shown = 0
        -- steady drops first (by value), then rare ones
        local byVal = {}
        for _, x in ipairs(list) do byVal[#byVal + 1] = x end
        table.sort(byVal, function(a, b)
            if a.steady ~= b.steady then return a.steady end
            return (a.val or 0) > (b.val or 0)
        end)
        for _, x in ipairs(byVal) do
            if shown >= (shift and 15 or 6) then break end
            if x.p >= 0.001 and (x.steady or shift or shown < 4) then
                shown = shown + 1
                local unit, where = Drops.UnitValue(x.id)
                local label = ColorName(x.id)
                if x.world then
                    -- a world drop family: its average, learned over all your kills
                    unit, where, label = x.world.each, "world", format("|cffffffff%ss|r", x.world.key)
                end
                -- what it's worth per kill (chance x count x price), then the price of one, and where
                tt:AddDoubleLine(format("  %s |cff888888%s%%%s%s|r", label, x.p >= 0.1 and format("%.0f", x.p * 100) or format("%.1f", x.p * 100),
                    x.n > 1.05 and format(" x%.1f", x.n) or "", (x.steady and "" or " rare")
                        .. (x.world and "|r |cff80ccffany mob, from all your kills" or (x.new and "|r |cff80ccfffrom your loot" or ""))),
                    format("%s|cff888888/kill|r |cff666666(%s each, %s)|r", Short(x.val or 0), Short(unit or 0),
                        where == "world" and "average" or (where == "vendor" and "vendor" or (where == "thin" and "AH, no sales seen yet" or (where == "open" and "opened" or LABEL[where] or "AH")))),
                    x.steady and 1 or 0.6, x.steady and 1 or 0.6, x.steady and 1 or 0.6, 1, 1, 1)
            end
        end
        if money >= 1 then tt:AddDoubleLine("  |cff888888money|r", Short(money), 1, 1, 1, 1, 1, 1) end
        if skin >= 1 then tt:AddDoubleLine("  |cff888888skinning adds|r", Short(skin), 1, 1, 1, 1, 1, 1) end
        if not shift and #list > shown then tt:AddLine("  |cff666666Shift: more drops|r") end
        -- a mob of your active farm's area (joined camps, its mob mix): that farm's session
        local farmOf = Drops.FarmOf and Drops.FarmOf(npc)
        local fs, sess, life, ongoing
        if farmOf and farmOf ~= npc then
            fs, sess, life, ongoing = Drops.Earned(farmOf)
            local fb = Drops.Base(farmOf)
            if fs then tt:AddLine(format("|cff80ccffPart of your %s farm|r", fb and fb.name or "?")) end
        else
            fs, sess, life, ongoing = Drops.Earned(npc)
        end
        if fs then
            tt:AddDoubleLine(ongoing and "|cff40ff40This session:|r" or "|cffffd100Last session:|r", sess, 1, 1, 1, 1, 1, 1)
            local pl = fs.psLast
            if pl and pl.secs >= 60 then
                tt:AddDoubleLine("|cff888888Session before:|r", EarnText(Drops.SessionValue(pl), pl.k, pl.secs) .. " inside the farm"
                    .. ((pl.realQ or 0) > 0 and format("; %d sold for %s", pl.realQ, Short(pl.real)) or ""), 1, 1, 1, 0.8, 0.8, 0.8)
            end
            tt:AddDoubleLine("|cffffd100Lifetime:|r", life, 1, 1, 1, 1, 1, 1)
        end
        local qt = Drops.QualityText and Drops.QualityText(farmOf or npc)
        if qt then tt:AddLine("|cffffd100Greens and better:|r " .. qt, 1, 1, 1, true) end
        -- how thick they stand where you are (its nearest camp), and how often you get to kill one
        local area
        local px, py, inst
        if UnitPosition then
            local x, y, _, i = UnitPosition("player")
            if x and not (issecretvalue and (issecretvalue(x) or issecretvalue(i))) then px, py, inst = x, y, i end
        end
        local bb = Drops.Base(npc)
        if bb then
            local bestD
            for _, a in ipairs(bb.areas or {}) do
                if px and a.map == inst then
                    local d = math.sqrt((a.x - px) ^ 2 + (a.y - py) ^ 2) - a.r
                    if not bestD or d < bestD then area, bestD = a, d end
                end
            end
            if not area or (bestD and bestD > 600) then area = bb.best end
        end
        local grade, gcol, t20, learnedN = Drops.Grade(area, npc)
        local g = DB.killGap and DB.killGap[npc]
        local parts = {}
        if grade then
            parts[#parts + 1] = format("|cff%02x%02x%02x%s|r - 20 kills in %s |cff888888(%s)|r", gcol[1] * 255, gcol[2] * 255, gcol[3] * 255,
                grade:sub(1, 1):upper() .. grade:sub(2), Drops.T20(t20),
                learnedN >= 8 and format("your pace here, from %d kills", learnedN)
                or (learnedN > 0 and format("estimate from %d spawns, %d of your kills so far", area.total or area.n or 0, learnedN)
                or format("estimate from %d spawns - learns from your kills", area.total or area.n or 0)))
        end
        if g and g.n >= 3 then
            local gs = floor(g.sum / g.n + 0.5)
            parts[#parts + 1] = format("~%s between your kills |cff888888(%d timed)|r",
                gs < 60 and format("%ds", gs) or format("%dm %02ds", floor(gs / 60), gs % 60), floor(g.n))
        end
        if #parts > 0 then tt:AddLine("|cffffd100Density in zone:|r " .. table.concat(parts, " - "), 1, 1, 1, true) end
    end

    -- which mobs drop an item (reverse index, built on first use)
    local sources
    function Drops.Sources(itemID)
        if not ForeverPricesDropsDB then return nil end
        if not sources then
            sources = {}
            for npc, str in pairs(ForeverPricesDropsDB and ForeverPricesDropsDB.m or {}) do
                local drops = str:match("^[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|([^|]*)")
                for id, bp in (drops or ""):gmatch("(%d+):(%d+)") do
                    id = tonumber(id)
                    local l = sources[id]
                    if not l then l = {} sources[id] = l end
                    l[#l + 1] = { npc = npc, p = tonumber(bp) / 10000 }
                end
            end
            for _, l in pairs(sources) do table.sort(l, function(a, b) return a.p > b.p end) end
        end
        return sources[itemID]
    end

    -- The last 24 hours on an AH, for one item: sold (sales seen between scans; the first scan of the
    -- day also holds the night's), the price at the start of the day (the last one before midnight, else
    -- today's first) and now. nil when it wasn't scanned today.
    function Drops.TodaySimple(kind, id)
        -- (the last 24 hours: since midnight left only the morning's few scans to go on)
        local now = time()
        local start = now - 86400
        local sold, before, nowP, any = 0, nil, nil, false
        for _, pt in ipairs(Series.Get(kind, id)) do
            if pt.t < start then
                before = pt.p
            else
                any = true
                sold = sold + (pt.s or 0)
                before = before or pt.p
                nowP = (pt.q or 0) > 0 and pt.p or nil
            end
        end
        if not any then return nil end
        local e = Market(kind).items[id]
        if e and e.t and e.t >= start and (e.q or 0) > 0 then nowP = e.p end
        return sold, before, nowP
    end

    -- Kept per AH until its next scan (at most 10 minutes; recomputed for an item whose history or
    -- latest price changed since): the Top Sellers list asks this for every item seen on an AH -
    -- thousands, about 435,000 price points - and switching its tab or sort used to read them all again
    -- (0.4-0.8 s of stutter).
    Drops.memo = {}
    function Drops.Today(kind, id)
        if DB.settings and DB.settings.trendSimple then return Drops.TodaySimple(kind, id) end
        local m = Market(kind)
        local str = m.ser and m.ser[id]
        if not str then return nil end
        local now = time()
        local c = Drops.memo[kind]
        if not c or c.scan ~= m.scan or now - c.at > 600 then c = { scan = m.scan, at = now, v = {} } Drops.memo[kind] = c end
        local e = m.items[id]
        local et = e and e.t or 0
        local hit = c.v[id]
        local tail = str:sub(-24) -- (with the length: the same history, its newest points included)
        if hit and hit[4] == #str and hit[5] == et and hit[6] == tail then
            if hit[1] == false then return nil end
            return hit[1], hit[2], hit[3]
        end
        local sold, before, nowP = Drops.TodayRead(kind, id, str, now, e)
        c.v[id] = { sold == nil and false or sold, before, nowP, #str, et, tail }
        return sold, before, nowP
    end
    -- Fill that in the background, a few milliseconds a frame (after a scan, and when the AH opens), so
    -- the Top Sellers list is ready when you open it; then done().
    function Drops.Warm(done)
        Drops.warmToken = (Drops.warmToken or 0) + 1
        local tok = Drops.warmToken
        local ks, ids = {}, {}
        for _, k in ipairs({ "Faction", "Neutral" }) do
            for id in pairs(Market(k).ser or {}) do ks[#ks + 1] = k ids[#ids + 1] = id end
        end
        local i = 0
        local function step()
            if tok ~= Drops.warmToken then return end -- (a newer one took over)
            local stop = debugprofilestop() + 4
            while i < #ids do
                i = i + 1
                pcall(Drops.Today, ks[i], ids[i])
                if i % 50 == 0 and debugprofilestop() > stop then break end
            end
            if i < #ids then C_Timer.After(0, step) elseif done then done() end
        end
        step()
    end

    function Drops.TodayRead(kind, id, str, now, e)
        -- the middle prices, so one odd scan can't make the day's move (Silverleaf showed 49c -> 20c off a
        -- single 49c scan; its middle a day ago was 19c): a day ago = the middle of the scans 20-36 hours
        -- back (else the last one before that, up to 3 days, else the day's first); now = the middle of
        -- the last 6 hours' (else the day's last listed), the latest scan counted in. Sold: every sale seen
        -- in the last 24 hours.
        local start = now - 86400
        local sold, any = 0, false
        local old, new, lastBefore, firstIn, lastIn = {}, {}, nil, nil, nil
        local a36, a20, a72, a6 = now - 36 * 3600, now - 20 * 3600, now - 72 * 3600, now - 6 * 3600
        -- the points read straight from the saved text (as Series.Get does, without a table for each)
        for ts, ps, qs, ss in str:gmatch("(%x+):(%x+):(%x+):(%x+)") do
            local t, p, q = tonumber(ts, 16) * 60, tonumber(ps, 16), tonumber(qs, 16)
            if t >= start then
                any = true
                sold = sold + (tonumber(ss, 16) or 0)
                firstIn = firstIn or p
                if q > 0 then lastIn = p end
            end
            if q > 0 then
                if t >= a36 and t <= a20 then old[#old + 1] = p end
                if t < a20 and t >= a72 then lastBefore = p end
                if t >= a6 then new[#new + 1] = p end
            end
        end
        if not any then return nil end
        if e and e.t and e.t >= now - 6 * 3600 and (e.q or 0) > 0 then new[#new + 1] = e.p end
        local before = Mid(old) or lastBefore or firstIn
        local nowP = Mid(new) or lastIn
        if e and e.t and e.t >= start and (e.q or 0) > 0 and not nowP then nowP = e.p end
        return sold, before, nowP
    end

    -- Farms the AH wants today, counting only drops you can farm in bulk (20%+ a kill, stackable).
    -- Two views (the farm list's Favorites button):
    --   winners (default): the day's movers - items that drop from mobs with real sales today, or a
    --     clear price rise with sales behind it; the more sold and the bigger the rise, the hotter
    --   favourites: only your favourites, with anything sold or any rise today
    -- A mob's score: drop chance x what the item fetches x how hot it is, over its drops.
    -- npc -> { score, items = { { id, kind, sold, pct, out, fav, each, part, p } best first } } (a minute's cache)
    K.FARMABLE = 0.2
    -- farm ease for the AH winners: kills an hour assumed, your share of a day's sales, session hours
    K.EASE_KILLS, K.EASE_SHARE, K.EASE_HOURS = 100, 0.25, 2
    -- Listings vanish, but nobody buys: full scans compared 2+ times showed under 10% of the vanished
    -- listings bought (the rest cancelled, expired or reposted cheaper) and no buyer's price was ever seen.
    -- Its 'sold' numbers are guesses from quick scans - a cornered or dead market (Green Tea Leaf at 5g
    -- after someone bought out the 10s ones). Left out of the AH's picks.
    function Drops.NoBuyers(kind, id)
        local v = Market(kind).vel and Market(kind).vel[id]
        return v and (v.fn or 0) >= 2 and (v.bf or 1) < 0.1 and not v.rp or false
    end
    function Drops.MarketPicks(mode)
        mode = mode or (DB.settings.farmFavMode and "favs" or "winners")
        local now = time()
        local c = Drops.marketCache
        if c and c.mode == mode and now - c.t < 60 then return c.picks end
        local hot = {}
        local ids = {}
        for _, kind in ipairs({ "Faction", "Neutral" }) do
            for id in pairs(Market(kind).ser or {}) do ids[id] = true end
        end
        for id in pairs(ids) do
            local fav = Chart.IsFav and Chart.IsFav(id)
            if (mode ~= "favs" or fav) and Drops.Sources(id) then
                -- only the AH it's counted at (where it really sells - chosen by how reliably a listing sells
                -- there): a jump on the other AH, the Neutral one above all, says nothing about what your
                -- kills bring. Counted at vendor, or AH listings nobody's seen bought: no AH move matters.
                local _, at = Drops.UnitValue(id)
                for _, kind in ipairs({ "Faction", "Neutral" }) do
                    local sold, before, nowP
                    if kind == at then sold, before, nowP = Drops.Today(kind, id) end
                    if sold and before and before > 0 and not Drops.NoBuyers(kind, id) then
                        local out = not nowP and sold > 0
                        -- the rise in what it's worth to you (listings held to what buyers pay), not the
                        -- listings' own: Linen's Neutral listings tripled, buyers there still pay 27c
                        local mr = not (DB.settings and DB.settings.trendSimple) and Drops.ValueMove(id, now)
                        local pct = mr and (mr - 1) * 100 or (nowP and (nowP / before - 1) * 100 or 0)
                        -- a winner is going up (or selling out), with sales behind it - never one that's crashing
                        local want
                        if mode == "favs" then want = sold > 0 or pct > 0
                        else want = out or (pct >= 10 and sold >= 3) or (sold >= 20 and pct >= -5) end
                        if want then
                            -- how hot: the rise (up to +300%, fully counted with 30+ sold behind it - a jump on a
                            -- handful of sales is a thin market) and the volume (up to 100 sold)
                            local w = max(0, min(pct, 300)) / 100 * min(1, sold / 30) + min(1, sold / 100) + (out and 0.5 or 0)
                            local h = hot[id]
                            if not h or w > h.w then hot[id] = { id = id, kind = kind, sold = sold, pct = pct, out = out, fav = fav, w = w } end
                        end
                    end
                end
            end
        end
        -- only what you can farm in bulk: a drop of 20%+ per kill, and stackable (a stack of one is a unique
        -- or one-off item - a treasure map, a quest starter); not loaded yet counts as stackable
        local function stackable(id)
            local stack = select(8, GetItemInfo(id))
            return stack == nil or stack > 1
        end
        local picks = {}
        -- A mob's score: what of its hot drops you could farm AND sell in an hour, lifted by how hot they
        -- are. Farmed: ~100 kills an hour x the drop's count a kill. Sold: the AH's average sales a day
        -- (learned over all your scans, not just today), of which you'd get about a quarter (others sell
        -- too), over a 2-hour session - a rare drop of a busy item and a common drop nobody buys both
        -- rank low. Sellable an hour x its worth x (1 + how hot).
        for id, h in pairs(hot) do
            local each = Drops.UnitValue(id) or 0
            if each > 0 and stackable(id) then
                local rate = Flow.Rate and Flow.Rate(h.kind, id) -- units an hour on that AH
                local perDay = rate and rate * 24 or h.sold
                for _, src in ipairs(Drops.Sources(id)) do
                    local worth = src.p * each
                    if worth >= 1 and src.p >= K.FARMABLE then
                        local farmed = K.EASE_KILLS * src.p
                        local sellable = min(farmed, perDay * K.EASE_SHARE / K.EASE_HOURS)
                        local part = sellable * each * (1 + h.w)
                        local pk = picks[src.npc]
                        if not pk then pk = { score = 0, items = {} } picks[src.npc] = pk end
                        pk.score = pk.score + part
                        pk.items[#pk.items + 1] = { id = id, kind = h.kind, sold = h.sold, pct = h.pct, out = h.out, fav = h.fav, each = each, part = part, p = src.p,
                            farmed = farmed, sellable = sellable, perDay = perDay }
                    end
                end
            end
        end
        for _, pk in pairs(picks) do table.sort(pk.items, function(a, b) return a.part > b.part end) end
        Drops.marketCache = { t = now, picks = picks, mode = mode }
        return picks
    end

    function Drops.ItemTooltip(tt, id)
        local l = Drops.Sources(id)
        if not l or #l == 0 then return end
        local parts = {}
        for i = 1, min(3, #l) do
            local b = Drops.Base(l[i].npc)
            parts[#parts + 1] = format("%s %s%%", b and b.name or ("#" .. l[i].npc), l[i].p >= 0.1 and format("%.0f", l[i].p * 100) or format("%.1f", l[i].p * 100))
        end
        tt:AddLine("|cff888888Drops from: " .. table.concat(parts, ", ") .. (#l > 3 and format(" +%d more", #l - 3) or "") .. "|r", 1, 1, 1, true)
    end

    -- mob type of a unit (nil for players and pets)
    -- in combat the game can hand out a unit's identity as a protected ("secret") value: leave those alone
    local function Secret(v) return issecretvalue and issecretvalue(v) end

    function Drops.NpcOf(unit)
        if not unit or Secret(unit) then return nil end
        local guid = UnitGUID(unit)
        if not guid or Secret(guid) then return nil end
        local kind, _, _, _, _, npc = strsplit("-", guid)
        if kind ~= "Creature" and kind ~= "Vehicle" then return nil end
        return tonumber(npc)
    end

    ------------------------------------------------------------------ learning from your looting
    local seen = {} -- corpses already counted this session
    local function NpcOfGUID(guid)
        if not guid or Secret(guid) then return nil end
        local kind, _, _, _, _, npc = strsplit("-", guid)
        if kind == "Creature" or kind == "Vehicle" then return tonumber(npc) end
    end
    local function Rec(npc, name)
        DB.loot = DB.loot or {}
        local r = DB.loot[npc]
        if not r then r = { n = 0, m = 0, i = {} } DB.loot[npc] = r end
        r.name = r.name or name
        return r
    end

    -- Fast loot (with auto-loot on): every slot taken the moment the loot is ready instead of one by
    -- one; items locked for a group roll are left alone, bind-on-pickup still asks as usual
    function Drops.FastLoot()
        local now = GetTime()
        if Drops.lastFast and now - Drops.lastFast < 0.3 then return end
        Drops.lastFast = now
        for slot = GetNumLootItems(), 1, -1 do
            local _, _, _, _, _, locked = GetLootSlotInfo(slot)
            if not locked then LootSlot(slot) end
        end
    end

    function Drops.OnLoot()
        if IsInGroup and IsInGroup() then return end -- group loot only shows your share: not counted
        if IsFishingLoot and IsFishingLoot() then return end
        local per = {} -- guid -> { items = {id -> units}, money }
        for slot = 1, GetNumLootItems() do
            local link = GetLootSlotLink(slot)
            local id = link and tonumber(link:match("item:(%d+)"))
            local srcs = { GetLootSourceInfo(slot) }
            for k = 1, #srcs, 2 do
                local guid, qty = srcs[k], srcs[k + 1] or 1
                if NpcOfGUID(guid) and not seen[guid] then
                    local x = per[guid]
                    if not x then x = { items = {}, money = 0 } per[guid] = x end
                    if id then x.items[id] = (x.items[id] or 0) + qty
                    elseif GetLootSlotType and GetLootSlotType(slot) == 2 then x.money = x.money + qty end
                end
            end
        end
        -- where you are = where these mobs were (corpses are looted within a few yards)
        local here
        if UnitPosition then
            local px, py, _, inst = UnitPosition("player")
            if px and not Secret(px) and not Secret(inst) then here = format("%d:%d:%d", inst, floor(px + 0.5), floor(py + 0.5)) end
        end
        for guid, x in pairs(per) do
            seen[guid] = true
            local npc = NpcOfGUID(guid)
            if here and npc then Drops.NoteSpot(npc, here) end
            local tg = UnitExists("target") and UnitGUID("target")
            local isTarget = tg and not Secret(tg) and tg == guid
            local r = Rec(npc, isTarget and UnitName("target") or nil)
            if isTarget and UnitLevel then
                local lvl = UnitLevel("target")
                if lvl and not Secret(lvl) and lvl > 0 then r.lvl = lvl end
            end
            r.n, r.m = r.n + 1, r.m + x.money
            local value, qc = x.money, {}
            for id, u in pairs(x.items) do
                local o = r.i[id]
                if not o then o = { k = 0, u = 0 } r.i[id] = o end
                o.k, o.u = o.k + 1, o.u + u
                value = value + u * (Drops.UnitValue(id) or 0)
                local q = ItemQuality(id)
                if q and q >= 2 and q <= 4 then qc[q] = (qc[q] or 0) + u end
            end
            Drops.NoteFarm(npc, value, qc) -- what this corpse was worth at today's prices
            pcall(Drops.NoteKill, npc)
            if Drops.SuggestCheck then pcall(Drops.SuggestCheck, npc) end
        end
    end

    local win -- the farm list window
    ------------------------------------------------------------------ active farms: map, minimap, directions
    -- Drops.ActiveList(): the farms this character picked (one at a time unless multi-select is on)
    local overlay, circles = nil, {}
    local mmPins = {}
    local mmLayer, mmMask -- minimap layer: circles are clipped to the minimap's own shape
    local nav

    local function Active() return Drops.ActiveList() end
    function Drops.IsActive(npc)
        for _, x in ipairs(Active()) do if x == npc then return true end end
        return false
    end

    -- world positions: which order the game's map functions take them in (measured on your character)
    local function Vec(x, y)
        if DB.settings.mapSwapXY then return CreateVector2D(y, x) end
        return CreateVector2D(x, y)
    end
    function Drops.Calibrate()
        if not (C_Map and C_Map.GetBestMapForUnit and UnitPosition and CreateVector2D) then return end
        local mapID = C_Map.GetBestMapForUnit("player")
        local here = mapID and C_Map.GetPlayerMapPosition(mapID, "player")
        local a, b, _, inst = UnitPosition("player")
        if not here or not a or Secret(a) then return end
        local function dist(v)
            local _, pos = C_Map.GetMapPosFromWorldPos(inst, v, mapID)
            if not pos then return math.huge end
            return math.abs(pos.x - here.x) + math.abs(pos.y - here.y)
        end
        local straight, swapped = dist(CreateVector2D(a, b)), dist(CreateVector2D(b, a))
        if math.min(straight, swapped) < 0.02 then DB.settings.mapSwapXY = swapped < straight end
    end

    local function Canvas()
        return WorldMapFrame and WorldMapFrame.ScrollContainer and WorldMapFrame.ScrollContainer.Child
    end

    local function NewCircle(parent, withLabel)
        local c = CreateFrame("Frame", nil, parent)
        c.fill = c:CreateTexture(nil, "ARTWORK")
        c.fill:SetAllPoints()
        c.fill:SetTexture("Interface\\Buttons\\WHITE8X8")
        local mask = c:CreateMaskTexture()
        mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
        mask:SetAllPoints(c.fill)
        c.fill:AddMaskTexture(mask)
        c.dot = c:CreateTexture(nil, "OVERLAY")
        c.dot:SetSize(6, 6)
        c.dot:SetPoint("CENTER")
        c.dot:SetTexture("Interface\\Buttons\\WHITE8X8")
        if withLabel then
            c.label = c:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            c.label:SetPoint("BOTTOM", c, "CENTER", 0, 8)
            -- outlined text with a dark backing, readable on light maps (Durotar, Barrens, Tanaris)
            local font, size = c.label:GetFont()
            if font then c.label:SetFont(font, size or 12, "OUTLINE") end
            c.label:SetShadowColor(0, 0, 0, 1)
            c.label:SetShadowOffset(1, -1)
            c.labelBg = c:CreateTexture(nil, "BORDER")
            c.labelBg:SetTexture("Interface\\Buttons\\WHITE8X8")
            c.labelBg:SetVertexColor(0, 0, 0, 0.55)
            c.labelBg:SetPoint("TOPLEFT", c.label, "TOPLEFT", -3, 2)
            c.labelBg:SetPoint("BOTTOMRIGHT", c.label, "BOTTOMRIGHT", 3, -2)
        end
        -- the circle's edge: a dark line under a coloured one, so it shows on any map colour. Made only
        -- when a circle first shows an edge (the shaded spots never do) - the map used to build and move
        -- 72 lines for every circle, thousands in all, and took seconds to open.
        c.edge, c.edgeDark = {}, {}
        -- lay the edge around the circle's current size; px = one screen pixel in this frame's units
        function c:Edge(r, g, b, a, px)
            if a <= 0 then
                for i = 1, #self.edge do self.edge[i]:Hide() self.edgeDark[i]:Hide() end
                return
            end
            if #self.edge == 0 and self.CreateLine then
                for i = 1, 24 do
                    self.edgeDark[i] = self:CreateLine(nil, "ARTWORK", nil, 1)
                    self.edgeDark[i]:SetTexture("Interface\\Buttons\\WHITE8X8")
                    self.edgeDark[i]:SetVertexColor(0, 0, 0, 0.8)
                    self.edge[i] = self:CreateLine(nil, "ARTWORK", nil, 2)
                    self.edge[i]:SetTexture("Interface\\Buttons\\WHITE8X8")
                end
            end
            local rx, ry = self:GetWidth() / 2, self:GetHeight() / 2
            local n = #self.edge
            for i = 1, n do self.edge[i]:Show() self.edgeDark[i]:Show() end
            for i = 1, n do
                local a1, a2 = (i - 1) / n * 2 * math.pi, i / n * 2 * math.pi
                local x1, y1, x2, y2 = math.cos(a1) * rx, math.sin(a1) * ry, math.cos(a2) * rx, math.sin(a2) * ry
                for _, ln in ipairs({ self.edgeDark[i], self.edge[i] }) do
                    ln:SetStartPoint("CENTER", self, x1, y1)
                    ln:SetEndPoint("CENTER", self, x2, y2)
                end
                self.edgeDark[i]:SetThickness(4 * px)
                self.edge[i]:SetThickness(2 * px)
                self.edge[i]:SetVertexColor(r, g, b, a)
                self.edgeDark[i]:SetAlpha(a > 0 and 1 or 0)
                self.edge[i]:SetAlpha(a > 0 and 1 or 0)
            end
        end
        return c
    end

    -- a farm circle on the minimap: drawn on one layer over the minimap and masked twice -
    -- round itself, and cut to the minimap's shape so nothing spills over its edge
    local function NewMMPin()
        if not mmLayer then
            mmLayer = CreateFrame("Frame", nil, Minimap)
            mmLayer:SetAllPoints(Minimap)
            mmLayer:SetFrameLevel((Minimap:GetFrameLevel() or 1) + 5)
            mmMask = mmLayer:CreateMaskTexture()
            mmMask:SetAllPoints(Minimap)
            local square = GetMinimapShape and GetMinimapShape() == "SQUARE"
            mmMask:SetTexture(square and "Interface\\Buttons\\WHITE8X8" or "Interface\\CharacterFrame\\TempPortraitAlphaMask",
                "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
        end
        local pin = {}
        pin.fill = mmLayer:CreateTexture(nil, "ARTWORK")
        pin.fill:SetTexture("Interface\\Buttons\\WHITE8X8")
        pin.round = mmLayer:CreateMaskTexture()
        pin.round:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
        pin.round:SetAllPoints(pin.fill)
        pin.fill:AddMaskTexture(pin.round)
        pin.fill:AddMaskTexture(mmMask)
        pin.dot = mmLayer:CreateTexture(nil, "OVERLAY")
        pin.dot:SetTexture("Interface\\Buttons\\WHITE8X8")
        pin.dot:SetSize(6, 6)
        pin.dot:AddMaskTexture(mmMask)
        function pin:Hide() self.fill:Hide() self.dot:Hide() end
        function pin:Show() self.fill:Show() self.dot:Show() end
        return pin
    end

    -- every area of every active farm on the world map, coloured by density
    function Drops.DrawMarks()
        for _, c in ipairs(circles) do c:Hide() end
        local canvas = Canvas()
        if #Active() == 0 or not canvas or not WorldMapFrame:IsShown() then return end
        local mapID = WorldMapFrame:GetMapID()
        if not mapID then return end
        if not overlay then
            overlay = CreateFrame("Frame", nil, canvas)
            overlay:SetAllPoints()
            Drops.mapOverlay = overlay
            -- circle labels only while the mouse is inside that circle (the smallest one, when they nest);
            -- nothing here takes the mouse, so dragging and clicking the map work as before
            local acc = 0
            overlay:SetScript("OnUpdate", function(self, el)
                acc = acc + el
                if acc < 0.05 then return end
                acc = 0
                local list = Drops.labelCircles or {}
                local x, y = GetCursorPosition()
                local s = self:GetEffectiveScale()
                if not x or not s or s <= 0 then return end
                x, y = x / s, y / s
                local pick, pr
                for _, c in ipairs(list) do
                    if c:IsShown() then
                        local cx, cy = c:GetCenter()
                        local rx, ry = c:GetWidth() / 2, c:GetHeight() / 2
                        if cx and rx > 0 and ry > 0 and ((x - cx) / rx) ^ 2 + ((y - cy) / ry) ^ 2 <= 1 and (not pr or rx < pr) then pick, pr = c, rx end
                    end
                end
                if pick == Drops.labelShown then return end
                for _, c in ipairs(list) do
                    c.label:SetShown(c == pick)
                    c.labelBg:SetShown(c == pick)
                    if c.tag then c.tag:SetShown(c ~= pick) end
                end
                Drops.labelShown = pick
            end)
        end
        -- far above the map's own layers (explored-area textures and pins are drawn well above the canvas;
        -- at +50 they covered the kill nodes and parts of the labels)
        overlay:SetFrameLevel(min(9000, (canvas:GetFrameLevel() or 1) + 2500))
        local W, H = canvas:GetWidth(), canvas:GetHeight()
        local wy, hy = C_Map.GetMapWorldSize(mapID)
        -- one screen pixel in canvas units (the map canvas is scaled to fit the window)
        local es = overlay.GetEffectiveScale and overlay:GetEffectiveScale() or 1
        local px = (UIParent and UIParent.GetEffectiveScale and UIParent:GetEffectiveScale() or 1) / ((es and es > 0) and es or 1)
        if not W or W <= 0 or not wy or wy <= 0 then return end
        local n = 0
        Drops.labelCircles, Drops.labelShown = {}, nil
        local function Place(level, map, x, y, r)
            local _, pos = C_Map.GetMapPosFromWorldPos(map, Vec(x, y), mapID)
            if not (pos and pos.x >= 0 and pos.x <= 1 and pos.y >= 0 and pos.y <= 1) then return nil end
            n = n + 1
            local c = circles[n] or NewCircle(overlay, true)
            circles[n] = c
            c:SetFrameLevel((overlay:GetFrameLevel() or 1) + level)
            c:SetSize(max(14, r / wy * W * 2), max(14, r / hy * H * 2))
            c:ClearAllPoints()
            c:SetPoint("CENTER", overlay, "TOPLEFT", pos.x * W, -pos.y * H)
            c.label:SetText("")
            if c.tag then c.tag:Hide() end
            c.labelBg:Hide()
            c.dot:SetVertexColor(0, 0, 0, 0)
            c:Edge(0, 0, 0, 0, px)
            c:Show()
            return c
        end
        -- (drawn first and on their own: a problem with a circle can't take them along)
        local function DrawNodes()
            -- kill nodes: small marks where you've killed the active farms' mobs (bigger and brighter the
            -- more kills there); hover for what and when
            Drops.mapNodes = Drops.mapNodes or {}
            local nn = 0
            for _, npc in ipairs(Active()) do
                for _, node in ipairs(Drops.KillNodes(npc)) do
                    local _, pos = C_Map.GetMapPosFromWorldPos(node.map, Vec(node.x, node.y), mapID)
                    if pos and pos.x >= 0 and pos.x <= 1 and pos.y >= 0 and pos.y <= 1 then
                        nn = nn + 1
                        local m = Drops.mapNodes[nn]
                        if not m then
                            m = Drops.NodeFrame(overlay)
                            Drops.mapNodes[nn] = m
                        end
                        m:SetParent(overlay)
                        m:SetFrameLevel((overlay:GetFrameLevel() or 1) + 8) -- above the circles and their labels
                        local size = (6 + min(4, node.n - 1)) * px -- small: 6 to 10 screen pixels, dark rim included
                        m:SetSize(size, size)
                        m.tex:ClearAllPoints()
                        m.tex:SetPoint("TOPLEFT", 1.5 * px, -1.5 * px)
                        m.tex:SetPoint("BOTTOMRIGHT", -1.5 * px, 1.5 * px)
                        m:ClearAllPoints()
                        m:SetPoint("CENTER", overlay, "TOPLEFT", pos.x * W, -pos.y * H)
                        m.tex:SetVertexColor(Drops.NodeState(node))
                        m.node = node
                        m:Show()
                    end
                end
            end
            for i = nn + 1, #Drops.mapNodes do Drops.mapNodes[i]:Hide() end
            -- the route: a blue loop through the busiest stops, numbered in walking order
            local rf = Drops.routeFrame
            if not rf then
                rf = CreateFrame("Frame", nil, overlay)
                rf.lines, rf.under, rf.nums = {}, {}, {}
                Drops.routeFrame = rf
            end
            rf:SetParent(overlay)
            rf:SetAllPoints(overlay)
            rf:SetFrameLevel((overlay:GetFrameLevel() or 1) + 6) -- above the circles, under the nodes
            local nl, nnum = 0, 0
            for _, npc in ipairs(Active()) do
                local route = Drops.Route(npc)
                local pts = {}
                for _, sp in ipairs(route and route.stops or {}) do
                    local _, pos = C_Map.GetMapPosFromWorldPos(sp.map, Vec(sp.x, sp.y), mapID)
                    if pos and pos.x >= 0 and pos.x <= 1 and pos.y >= 0 and pos.y <= 1 then pts[#pts + 1] = { x = pos.x * W, y = -pos.y * H, sp = sp } end
                end
                if #pts >= 2 then
                    for i, a in ipairs(pts) do
                        local b = pts[i % #pts + 1]
                        nl = nl + 1
                        local under, ln = rf.under[nl], rf.lines[nl]
                        if not ln and rf.CreateLine then
                            under = rf:CreateLine(nil, "ARTWORK", nil, 1)
                            under:SetTexture("Interface\\Buttons\\WHITE8X8")
                            under:SetVertexColor(0, 0, 0, 0.7)
                            ln = rf:CreateLine(nil, "ARTWORK", nil, 2)
                            ln:SetTexture("Interface\\Buttons\\WHITE8X8")
                            ln:SetVertexColor(0.35, 0.75, 1, 0.95)
                            rf.under[nl], rf.lines[nl] = under, ln
                        end
                        if ln then
                            for _, L in ipairs({ under, ln }) do
                                L:SetStartPoint("TOPLEFT", rf, a.x, a.y)
                                L:SetEndPoint("TOPLEFT", rf, b.x, b.y)
                                L:Show()
                            end
                            under:SetThickness(4 * px)
                            ln:SetThickness(2 * px)
                        end
                        nnum = nnum + 1
                        local fs = rf.nums[nnum]
                        if not fs then
                            fs = rf:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
                            local font, size = fs:GetFont()
                            if font then fs:SetFont(font, size or 10, "OUTLINE") end
                            fs:SetTextColor(0.5, 0.85, 1)
                            rf.nums[nnum] = fs
                        end
                        fs:ClearAllPoints()
                        fs:SetPoint("BOTTOMLEFT", rf, "TOPLEFT", a.x + 4 * px, a.y + 2 * px)
                        fs:SetText(tostring(a.sp.i))
                        fs:Show()
                    end
                end
            end
            for i = nl + 1, #rf.lines do rf.lines[i]:Hide() rf.under[i]:Hide() end
            for i = nnum + 1, #rf.nums do rf.nums[i]:Hide() end
        end
        local okN, errN = pcall(DrawNodes)
        if not okN then Drops.MapError("kill nodes", errN) end
        -- every kill spot you have (all mob types), for what each circle holds
        local allSpots = {}
        for snpc in pairs(DB.spots or {}) do
            for _, sp in ipairs(Drops.Spots(snpc)) do sp.npc = snpc allSpots[#allSpots + 1] = sp end
        end
        -- One circle per patch of a farm: spots that touch are merged into one outlined circle with one label
        -- (how many mobs are in it, and how dense they stand overall). Inside it, each spot is shaded by its
        -- own density - green where they stand thick, yellow thinner, red sparse - like a heat map.
        for _, npc in ipairs(Active()) do
          local okC, errC = pcall(function()
            local b = Drops.Base(npc)
            -- A farm you've killed enough at to have a route (3+ stops): the route and your kill spots say
            -- where they are better than circles - no circles or shaded zones then, only an unseen hover area
            -- over the route carrying the farm's name (and its details while the mouse is in it). Farms still
            -- learning keep their circles, the way to find them at first. /fp circles: always show them.
            local route = not DB.settings.mapCircles and Drops.Route(npc)
            if route and #route.stops >= 3 then
                local map = route.stops[1].map
                local cx, cy, ns = 0, 0, #route.stops
                for _, sp in ipairs(route.stops) do cx, cy = cx + sp.x / ns, cy + sp.y / ns end
                local R, who, total = 25, {}, 0
                for _, sp in ipairs(route.stops) do
                    R = max(R, math.sqrt((sp.x - cx) ^ 2 + (sp.y - cy) ^ 2) + 25)
                    for _, nd in ipairs(sp.nodes or {}) do
                        for wn, k in pairs(nd.who or {}) do who[wn] = (who[wn] or 0) + k total = total + k end
                    end
                end
                local kinds = {}
                for wn, k in pairs(who) do kinds[#kinds + 1] = { npc = wn, n = k } end
                table.sort(kinds, function(p, q) return p.n > q.n end)
                local lead = kinds[1] and kinds[1].npc or npc
                local function NameOfNpc(id)
                    local lb = Drops.Base(id)
                    return (lb and lb.name) or (DB.loot and DB.loot[id] and DB.loot[id].name) or ("npc " .. id)
                end
                local c = Place(2, map, cx, cy, R)
                if c then
                    c.fill:SetVertexColor(0, 0, 0, 0)
                    c:Edge(0, 0, 0, 0, px)
                    c.dot:SetVertexColor(0, 0, 0, 0)
                    local parts = {}
                    for i = 1, min(4, #kinds) do parts[#parts + 1] = format("%s %d", NameOfNpc(kinds[i].npc), kinds[i].n) end
                    if #kinds > 4 then parts[#parts + 1] = format("+%d more", #kinds - 4) end
                    c.label:SetText(format("|cffffd100%s farm|r |cffffffff(your route: %d stops, ~%d yd a loop, ~%s walking)|r\n|cffcccccckilled here: %s|r",
                        NameOfNpc(lead), ns, floor(route.len + 0.5), Duration and Duration(floor(route.walk + 0.5)) or (floor(route.walk + 0.5) .. "s"),
                        table.concat(parts, ", ")))
                    c.label:Hide()
                    c.labelBg:Hide()
                    if not c.tag then
                        c.tag = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
                        c.tag:SetPoint("BOTTOM", c, "CENTER", 0, 6)
                        local font, size = c.tag:GetFont()
                        if font then c.tag:SetFont(font, size or 10, "OUTLINE") end
                    end
                    c.tag:SetText(format("|cffffd100%s farm|r", NameOfNpc(lead)))
                    c.tag:Show()
                    table.insert(Drops.labelCircles, c)
                end
                return
            end
            -- learned spots as themselves (where you or the data found the mobs), not stretched around the farm
            local list = {}
            for _, A in ipairs(Drops.AreasOf(npc)) do
                if (A.kind == "ring" or A.kind == "expand") and A.sx then
                    list[#list + 1] = { map = A.map, x = A.sx, y = A.sy, r = A.sr, total = A.total, n = A.n, d = A.sd or A.d,
                        kind = A.src == "kills" and "new" or "spot" }
                else
                    list[#list + 1] = A
                end
            end
            local parent = {}
            local function root(i) while parent[i] ~= i do parent[i] = parent[parent[i]] i = parent[i] end return i end
            for i = 1, #list do parent[i] = i end
            for i = 1, #list do
                for j = i + 1, #list do
                    local A, B = list[i], list[j]
                    if A.map == B.map and math.sqrt((A.x - B.x) ^ 2 + (A.y - B.y) ^ 2) <= A.r + B.r then
                        parent[root(i)] = root(j)
                    end
                end
            end
            local groups, order = {}, {}
            for i, A in ipairs(list) do
                local k = root(i)
                if not groups[k] then groups[k] = {} order[#order + 1] = k end
                table.insert(groups[k], A)
            end
            for _, k in ipairs(order) do
                local g = groups[k]
                -- the circle around the whole patch
                local E = { x = 0, y = 0, r = 0 }
                for _, A in ipairs(g) do E.x, E.y = E.x + A.x / #g, E.y + A.y / #g end
                local spotArea = 0
                local mobs, kills, best, onlyNew, mixN = 0, 0, false, true, 1
                -- count each place once: a spot whose centre lies in a bigger, already counted one is the
                -- same mobs seen again (another mob type listing the same camp)
                local byTotal = {}
                for _, A in ipairs(g) do byTotal[#byTotal + 1] = A end
                table.sort(byTotal, function(p, q) return (p.total or p.n or 0) > (q.total or q.n or 0) end)
                local counted = {}
                for _, A in ipairs(byTotal) do
                    E.r = max(E.r, math.sqrt((A.x - E.x) ^ 2 + (A.y - E.y) ^ 2) + A.r)
                    local dup = false
                    for _, C in ipairs(counted) do
                        if (A.x - C.x) ^ 2 + (A.y - C.y) ^ 2 <= C.r * C.r then dup = true break end
                    end
                    if not dup and A.kind ~= "ring" and A.kind ~= "expand" then
                        counted[#counted + 1] = A
                        spotArea = spotArea + math.pi * A.r * A.r
                        if A.kind == "new" then kills = kills + (A.n or 0)
                        else mobs = mobs + (A.total or A.n or 0) end
                    end
                    if A.kind ~= "new" and A.kind ~= "spot" then mixN = max(mixN, A.mix and #A.mix or 1) end
                    if A.kind ~= "new" then onlyNew = false end
                    if A == b.best then best = true end
                end
                if mobs == 0 and kills == 0 then
                    for _, A in ipairs(g) do mobs = max(mobs, A.total or A.n or 0) end
                end
                local count = mobs + kills
                -- how thick they stand where they are (the spots, not the empty ground the outline also takes in)
                if spotArea <= 0 then spotArea = math.pi * E.r * E.r end
                local held = Drops.CircleMobs(counted, g[1].map, E, allSpots, npc)
                local lead = held[1] and held[1].npc or npc
                local grade, col, t20 = Drops.Grade({ map = g[1].map, x = E.x, y = E.y, r = E.r, total = count, n = count,
                    mix = b.best and b.best.mix }, lead)
                -- the spots inside, shaded by their own density (outer/expanded rings only faintly)
                for _, A in ipairs(g) do
                    local outer = A.kind == "ring" or A.kind == "expand"
                    local _, ac = Drops.Grade(A, A.kinOf or npc)
                    local c = Place(1, A.map, A.x, A.y, A.r)
                    if c then c.fill:SetVertexColor(ac[1], ac[2], ac[3], outer and 0.08 or 0.22) end
                end
                -- the outline and its one label
                local c = Place(2, g[1].map, E.x, E.y, E.r)
                if c then
                    c.fill:SetVertexColor(col[1], col[2], col[3], 0)
                    c:Edge(col[1], col[2], col[3], 1, px)
                    c.dot:SetVertexColor(col[1], col[2], col[3], 1)
                    c.dot:SetSize(8 * px, 8 * px)
                    -- named after the mob that leads there (spawns, and more and more your own kills), with
                    -- every kind found in it underneath
                    local lb = Drops.Base(lead)
                    local lname = (lb and lb.name) or (DB.loot and DB.loot[lead] and DB.loot[lead].name) or b.name
                    local what = format("%s%s farm|r |cffffffff(~%d mobs within ~%d yd%s, 20 kills %s)|r", best and "|cffffd100" or "|cffcccccc", lname,
                        mobs, floor(E.r + 0.5), kills > 0 and format(", +%d kills seen", kills) or "", Drops.T20(t20))
                    local parts = {}
                    for i = 1, min(4, #held) do
                        local h = held[i]
                        parts[#parts + 1] = format("%s %s%s", h.name, h.spawns >= 0.5 and tostring(floor(h.spawns + 0.5)) or "",
                            h.kills > 0 and format(" |cff888888(%d killed)|r", h.kills) or "")
                    end
                    if #held > 4 then parts[#parts + 1] = format("+%d more", #held - 4) end
                    if #parts > 0 then what = what .. "\n|cffcccccc" .. table.concat(parts, ", ") .. "|r" end
                    c.label:SetText(what)
                    c.label:Hide() -- shown while the mouse is over the circle
                    c.labelBg:Hide()
                    -- the short name always shows, so you can see at a glance which farm is where
                    if not c.tag then
                        c.tag = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
                        c.tag:SetPoint("BOTTOM", c, "CENTER", 0, 6)
                        local font, size = c.tag:GetFont()
                        if font then c.tag:SetFont(font, size or 10, "OUTLINE") end
                    end
                    c.tag:SetText(format("%s%s farm|r", best and "|cffffd100" or "|cffffffff", lname))
                    c.tag:Show()
                    table.insert(Drops.labelCircles, c)
                end
            end
          end)
          if not okC then Drops.MapError("farm circles", errC) end
        end
    end
    -- One draw for a burst of map events (opening the map fires several at once), and none at all
    -- when nothing it shows has changed since the last one (same map and size, same farms, no new kills;
    -- at most every 30 s anyway, for the kill nodes' respawn colours).
    function Drops.SafeDraw(force)
        if force then Drops.drawForce = true end
        if Drops.drawPending then return end
        Drops.drawPending = true
        C_Timer.After(0, function()
            Drops.drawPending = nil
            force = Drops.drawForce
            Drops.drawForce = nil
            local canvas = Canvas and Canvas()
            local sig = table.concat({ tostring(WorldMapFrame and WorldMapFrame.GetMapID and WorldMapFrame:GetMapID()),
                canvas and floor(canvas:GetWidth() or 0) or 0, canvas and floor(canvas:GetHeight() or 0) or 0,
                Drops.learnGen or 0, table.concat(Active(), ","), floor(time() / 30) }, "|")
            if not force and sig == Drops.drawSig then return end
            Drops.drawSig = sig
            local t0 = debugprofilestop and debugprofilestop()
            local ok, err = pcall(Drops.DrawMarks)
            if not ok then Drops.MapError("drawing", err) end
            -- how long the map took to draw, the last few times (to see whether it is still slow)
            if t0 then
                DB.mapDrawMs = DB.mapDrawMs or {}
                table.insert(DB.mapDrawMs, floor(debugprofilestop() - t0 + 0.5))
                while #DB.mapDrawMs > 10 do table.remove(DB.mapDrawMs, 1) end
            end
        end)
    end
    -- /fp nodes: what the world map did with the kill nodes (open the map first)
    function Drops.NodeDebug()
        local canvas = Canvas()
        Print(format("Map open: %s, map %s, active farms: %d", tostring(WorldMapFrame and WorldMapFrame:IsShown()),
            tostring(WorldMapFrame and WorldMapFrame.GetMapID and WorldMapFrame:GetMapID()), #Active()))
        local total = 0
        for _, npc in ipairs(Active()) do total = total + #Drops.KillNodes(npc) end
        Print("Kill nodes for the active farms: " .. total)
        if WorldMapFrame and WorldMapFrame:IsShown() then pcall(Drops.DrawMarks) end
        local shown, vis, first = 0, 0, nil
        for _, m in ipairs(Drops.mapNodes or {}) do
            if m:IsShown() then shown = shown + 1 first = first or m end
            if m:IsVisible() then vis = vis + 1 end
        end
        Print(format("Placed on the map: %d (visible %d)", shown, vis))
        if canvas and overlay then
            local top, topName = 0, "?"
            for _, ch in ipairs({ canvas:GetChildren() }) do
                if ch ~= overlay and ch:IsShown() and ch:GetFrameLevel() > top then top, topName = ch:GetFrameLevel(), ch:GetName() or (ch.GetDebugName and ch:GetDebugName()) or "unnamed" end
            end
            Print(format("Layers: map canvas %d, addon layer %d (strata %s), highest other map layer %d (%s)", canvas:GetFrameLevel(), overlay:GetFrameLevel(),
                overlay:GetFrameStrata(), top, tostring(topName)))
            Print(format("Scale: canvas %.3f, screen %.3f, canvas size %dx%d", overlay:GetEffectiveScale(), UIParent:GetEffectiveScale(), canvas:GetWidth(), canvas:GetHeight()))
        end
        if first then
            local cx, cy = first:GetCenter()
            Print(format("First node: size %.1f, at %s,%s, level %d, alpha %.2f, colour alpha %.2f", first:GetWidth(), tostring(cx and floor(cx)), tostring(cy and floor(cy)),
                first:GetFrameLevel(), first:GetEffectiveAlpha(), select(4, first.tex:GetVertexColor()) or -1))
        end
        for _, e in ipairs(DB.errorLog or {}) do
            if type(e) == "string" and e:find("World map", 1, true) then Print("|cffff8080" .. e .. "|r") end
        end
    end
    -- What a farm circle holds, by kind of mob (coyotes together, fleshrippers together), the leader first:
    -- { npc = the kind's most common mob, name, spawns (the database's), kills (yours inside the circle), score }.
    -- The leader is the kind with the biggest share - of the spawns at first, of your kills more and more
    -- as they add up (20 kills inside: half and half), so a camp you find full of Goretusks becomes the
    -- Goretusk farm.
    function Drops.CircleMobs(areas, map, E, allSpots, fallback)
        local spawnBy, killBy = {}, {}
        for _, A in ipairs(areas) do
            if A.kind ~= "new" and A.kind ~= "spot" then
                if A.mix and #A.mix > 0 then
                    for _, m in ipairs(A.mix) do spawnBy[m.npc] = (spawnBy[m.npc] or 0) + (m.n or 0) end
                else
                    local who = A.kinOf or fallback
                    spawnBy[who] = (spawnBy[who] or 0) + (A.total or A.n or 0)
                end
            end
        end
        local r2 = E.r * E.r
        for _, sp in ipairs(allSpots or {}) do
            if sp.map == map and (sp.x - E.x) ^ 2 + (sp.y - E.y) ^ 2 <= r2 then killBy[sp.npc] = (killBy[sp.npc] or 0) + 1 end
        end
        local kinds, S, K = {}, 0, 0
        local function add(n, sv, kv)
            local key = Drops.KindOf(n)
            local k = kinds[key]
            if not k then k = { spawns = 0, kills = 0, by = {} } kinds[key] = k end
            k.spawns, k.kills = k.spawns + sv, k.kills + kv
            k.by[n] = (k.by[n] or 0) + sv + kv
            S, K = S + sv, K + kv
        end
        for n, v in pairs(spawnBy) do add(n, v, 0) end
        for n, v in pairs(killBy) do add(n, 0, v) end
        local w = K / (K + 20)
        local out = {}
        for _, k in pairs(kinds) do
            local top, tv = nil, -1
            for n, v in pairs(k.by) do if v > tv then top, tv = n, v end end
            local b = Drops.Base(top)
            out[#out + 1] = { npc = top, name = (b and b.name) or (DB.loot and DB.loot[top] and DB.loot[top].name) or ("#" .. top),
                spawns = k.spawns, kills = k.kills,
                score = (S > 0 and k.spawns / S or 0) * (1 - w) + (K > 0 and k.kills / K or 0) * w }
        end
        table.sort(out, function(a, b) return a.score > b.score end)
        return out
    end
    -- a map drawing problem: written to the error log once a session (the map itself carries on)
    Drops.mapErrSeen = {}
    function Drops.MapError(what, err)
        if Drops.mapErrSeen[what] then return end
        Drops.mapErrSeen[what] = true
        DB.errorLog = DB.errorLog or {}
        table.insert(DB.errorLog, date("%Y-%m-%d %H:%M:%S") .. " World map " .. what .. ": " .. tostring(err))
        while #DB.errorLog > 20 do table.remove(DB.errorLog, 1) end
    end

    -- yards shown from the centre to the edge of the minimap, per zoom level




    -- where you are: world x (north), y (west), map; nil when the game doesn't say (instances, combat)
    local function Here()
        if not UnitPosition then return nil end
        local px, py, _, inst = UnitPosition("player")
        if not px or Secret(px) or Secret(inst) then return nil end
        return px, py, inst
    end

    -- the nearest area of any active farm on your continent (else the best area of the first one)
    function Drops.Target()
        local px, py, inst = Here()
        local best, bestD, bestNpc
        for _, npc in ipairs(Active()) do
            local b = Drops.Base(npc)
            for _, a in ipairs(Drops.AreasOf(npc)) do
                if px and a.map == inst and ((a.total or a.n) >= 3 or a == b.best) then
                    local d = math.sqrt((a.x - px) ^ 2 + (a.y - py) ^ 2)
                    if not bestD or d < bestD then best, bestD, bestNpc = a, d, npc end
                end
            end
        end
        if not best then
            local npc = Active()[1]
            local b = npc and Drops.Base(npc)
            if b then return b.best, nil, npc end
        end
        return best, bestD, bestNpc
    end

    local function UpdateNav()
        local active = #Active() > 0
        for _, p in ipairs(mmPins) do p:Hide() end
        if not nav then return end
        if not active then nav:Hide() return end
        nav:Show()
        local px, py, inst = Here()
        if px then
            local insideOf, distOf = {}, {}
            for _, npc in ipairs(Active()) do
                local b = Drops.Base(npc)
                insideOf[npc] = false
                for _, a in ipairs(Drops.AreasOf(npc)) do
                    if a.map == inst then
                        local d = math.sqrt((a.x - px) ^ 2 + (a.y - py) ^ 2) - a.r -- from the circle's edge
                        if d <= 0 then insideOf[npc] = true end
                        if not distOf[npc] or d < distOf[npc] then distOf[npc] = max(0, d) end
                    end
                end
            end
            Drops.TickPresence(insideOf, distOf, px, py, inst)
            Drops.lastInside, Drops.lastInsideAt = insideOf, GetTime()
        elseif Drops.lastInside and GetTime() - (Drops.lastInsideAt or 0) < 600 then
            -- in combat the game hides your position: you're where you were when the fight started,
            -- so the clock keeps running (it used to stop for every fight, inflating gold per hour)
            Drops.TickPresence(Drops.lastInside, nil, nil, nil, nil)
        end
        -- minimap pins
        if px and Minimap and Minimap:IsShown() then
            local zoom = Minimap:GetZoom() or 0
            local yards = (IsIndoors and IsIndoors() and K.MM_IN or K.MM_OUT)[zoom] or 233
            local half = (Minimap:GetWidth() or 140) / 2
            local scale = half / yards
            local rotate = GetCVar and GetCVar("rotateMinimap") == "1"
            local f = rotate and GetPlayerFacing and GetPlayerFacing() or 0
            if Secret(f) or not f then f = 0 end
            local n = 0
            for _, npc in ipairs(Active()) do
                local b = Drops.Base(npc)
                -- one faint fill per farm (the circle you're in, else the nearest in view): stacked
                -- fills of a farm's many areas would paint the whole minimap. The others: a dot.
                local shapes = {}
                for _, a in ipairs(Drops.AreasOf(npc)) do
                    if a.map == inst then
                        local north, east = a.x - px, -(a.y - py)
                        local x, y = east, north
                        if rotate then x, y = east * math.cos(f) + north * math.sin(f), -east * math.sin(f) + north * math.cos(f) end
                        local dist = math.sqrt(x * x + y * y)
                        shapes[#shapes + 1] = { a = a, x = x, y = y, dist = dist, edge = dist - a.r }
                    end
                end
                table.sort(shapes, function(p, q) return p.edge < q.edge end)
                local filled = false
                for i, sh in ipairs(shapes) do
                    local a, x, y, dist = sh.a, sh.x, sh.y, sh.dist
                    local onEdge = dist * scale > half - 6
                    if not onEdge or i == 1 then
                        n = n + 1
                        local pin = mmPins[n] or NewMMPin()
                        mmPins[n] = pin
                        local _, col = Drops.Grade(a)
                        local d
                        if onEdge then
                            -- the nearest one out of view: a marker just inside the edge, pointing the way
                            local k = (half - 8) / (dist * scale)
                            x, y = x * k, y * k
                            d = 10
                            pin.fill:SetVertexColor(col[1], col[2], col[3], 0.9)
                            pin.fill:SetSize(d, d)
                        elseif not filled then
                            filled = true
                            d = max(10, a.r * scale * 2)
                            pin.fill:SetVertexColor(col[1], col[2], col[3], 0.15)
                            pin.fill:SetSize(d, d)
                        else
                            pin.fill:SetVertexColor(col[1], col[2], col[3], 0) -- just its centre dot
                            pin.fill:SetSize(8, 8)
                        end
                        pin.fill:ClearAllPoints()
                        pin.fill:SetPoint("CENTER", Minimap, "CENTER", x * scale, y * scale)
                        pin.dot:ClearAllPoints()
                        pin.dot:SetPoint("CENTER", pin.fill, "CENTER")
                        pin.dot:SetVertexColor(col[1], col[2], col[3], (a.kind == "ring" or a.kind == "expand") and 0 or 1)
                        pin:Show()
                    end
                end
            end
        end
        -- kill nodes on the minimap too, those within its range (tiny, so nothing spills past the edge)
        Drops.mmNodes = Drops.mmNodes or {}
        local mn = 0
        if px and Minimap and Minimap:IsShown() and active then
            local zoom = Minimap:GetZoom() or 0
            local yards = (IsIndoors and IsIndoors() and K.MM_IN or K.MM_OUT)[zoom] or 233
            local half = (Minimap:GetWidth() or 140) / 2
            local scale = half / yards
            local rotate = GetCVar and GetCVar("rotateMinimap") == "1"
            local f = rotate and GetPlayerFacing and GetPlayerFacing() or 0
            if Secret(f) or not f then f = 0 end
            for _, fnpc in ipairs(Active()) do
                for _, node in ipairs(Drops.KillNodes(fnpc)) do
                    if node.map == inst then
                        local north, east = node.x - px, -(node.y - py)
                        local x, y = east, north
                        if rotate then x, y = east * math.cos(f) + north * math.sin(f), -east * math.sin(f) + north * math.cos(f) end
                        if math.sqrt(x * x + y * y) * scale <= half - 5 then
                            mn = mn + 1
                            local t = Drops.mmNodes[mn]
                            if not t then
                                t = Drops.NodeFrame(Minimap)
                                Drops.mmNodes[mn] = t
                            end
                            t:SetFrameLevel((Minimap:GetFrameLevel() or 1) + 5)
                            t.node = node
                            t.tex:SetVertexColor(Drops.NodeState(node))
                            local sz = 5 + min(2, (node.n - 1) / 2) -- 5 to 7 pixels, dark rim included
                            t:SetSize(sz, sz)
                            t.tex:ClearAllPoints()
                            t.tex:SetPoint("TOPLEFT", 1, -1)
                            t.tex:SetPoint("BOTTOMRIGHT", -1, 1)
                            t:ClearAllPoints()
                            t:SetPoint("CENTER", Minimap, "CENTER", x * scale, y * scale)
                            t:Show()
                        end
                    end
                end
            end
            -- the next stop on the route: a blue ring (at the edge when it's further than the minimap shows)
            local _, _, tnpc = Drops.Target()
            local nxt = tnpc and Drops.NextStop(Drops.Route(tnpc), px, py)
            Drops.nextStop = nxt
            local ring = Drops.mmNext
            if nxt and nxt.map == inst then
                if not ring then
                    ring = Drops.NodeFrame(Minimap)
                    ring.rim:SetVertexColor(0, 0, 0, 0.9)
                    Drops.mmNext = ring
                end
                local north, east = nxt.x - px, -(nxt.y - py)
                local x, y = east, north
                if rotate then x, y = east * math.cos(f) + north * math.sin(f), -east * math.sin(f) + north * math.cos(f) end
                local dist = math.sqrt(x * x + y * y) * scale
                local k = dist > half - 7 and (half - 7) / dist or 1
                ring:SetFrameLevel((Minimap:GetFrameLevel() or 1) + 7)
                ring:SetSize(9, 9)
                ring.tex:ClearAllPoints()
                ring.tex:SetPoint("TOPLEFT", 2, -2)
                ring.tex:SetPoint("BOTTOMRIGHT", -2, 2)
                ring.tex:SetVertexColor(0.35, 0.75, 1, 1)
                ring.node = nxt.nodes[1]
                ring:ClearAllPoints()
                ring:SetPoint("CENTER", Minimap, "CENTER", x * scale * k, y * scale * k)
                ring:Show()
            elseif ring then
                ring:Hide()
            end
        elseif Drops.mmNext then
            Drops.mmNext:Hide()
        end
        for i = mn + 1, #Drops.mmNodes do Drops.mmNodes[i]:Hide() end
        -- directions to the nearest active farm
        local a, d, npc = Drops.Target()
        local b = npc and Drops.Base(npc)
        if not a or not b then nav.text:SetText("") nav.arrow:Hide() return end
        if not d then
            local where = a.map == 1 and "Kalimdor" or (a.map == 0 and "the Eastern Kingdoms" or "a dungeon")
            nav.text:SetText(format("|cffffd100%s|r farm\nin %s", b.name, where))
            nav.arrow:Hide()
            return
        end
        local grade, _, t20 = Drops.Grade(a, npc)
        if d <= a.r then
            local fs = DB.farmStats and DB.farmStats[npc]
            local ps = fs and fs.ps
            local sess2 = ""
            if ps and ps.open then
                local m = floor(ps.secs / 60)
                sess2 = format("\nHere %s: %s (%d kills)", m >= 60 and format("%dh %02dm", floor(m / 60), m % 60) or format("%d min", m), Short(Drops.SessionValue(ps)), ps.k)
            end
            -- the next stop on your route, and the arrow pointing there
            local nxt, route2 = Drops.nextStop, Drops.Route(npc)
            local stopLine = ""
            nav.arrow:Hide()
            if nxt and route2 and px then
                local sn, se = nxt.x - px, -(nxt.y - py)
                local sd = math.sqrt(sn * sn + se * se)
                local sb = math.atan2(-se, sn)
                local sec = floor(((sb / (2 * math.pi)) * 8 + 0.5)) % 8 + 1
                local ready, left = Drops.StopReady(nxt)
                stopLine = format("\n|cff59bfffNext stop %d/%d: %d yd %s|r%s", nxt.i or 0, #route2.stops, floor(sd + 0.5), K.BEARING[sec],
                    ready and "" or format(" |cff888888(respawn ~%ds)|r", floor(left + 0.5)))
                local fz = GetPlayerFacing and GetPlayerFacing()
                if fz and not Secret(fz) and sd > 10 then
                    nav.arrow:SetVertexColor(0.35, 0.75, 1)
                    nav.arrow:SetRotation(sb - fz)
                    nav.arrow:Show()
                end
            end
            nav.text:SetText(format("|cff40ff40At the %s farm|r\n20 kills in %s (%s)%s%s", b.name, Drops.T20(t20), grade, sess2, stopLine))
            return
        end
        local north, east = a.x - px, -(a.y - py)
        local bearing = math.atan2(-east, north) -- counter-clockwise from north, like your facing
        local sector = floor(((bearing / (2 * math.pi)) * 8 + 0.5)) % 8 + 1
        nav.text:SetText(format("|cffffd100%s|r farm\n%d yd %s", b.name, floor(d - a.r), K.BEARING[sector]))
        local f = GetPlayerFacing and GetPlayerFacing()
        if f and not Secret(f) then
            nav.arrow:SetVertexColor(1, 0.82, 0.2)
            nav.arrow:SetRotation(bearing - f)
            nav.arrow:Show()
        else
            nav.arrow:Hide()
        end
    end

    local function BuildNav()
        nav = CreateFrame("Frame", "ForeverPricesFarmNav", UIParent)
        nav:SetSize(230, 34)
        -- left of the minimap (below it is where the quest tracker sits); drag it elsewhere if you like
        nav:SetPoint("RIGHT", Minimap or UIParent, "LEFT", -14, -10)
        nav:SetMovable(true)
        nav:EnableMouse(true)
        nav:RegisterForDrag("LeftButton")
        nav:SetScript("OnDragStart", function(self) self.moved = true self:StartMoving() end)
        nav:SetScript("OnDragStop", nav.StopMovingOrSizing)
        local bg = nav:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(0, 0, 0, 0.45)
        nav.arrow = nav:CreateTexture(nil, "OVERLAY")
        nav.arrow:SetSize(26, 26)
        nav.arrow:SetPoint("RIGHT", -2, 0)
        nav.arrow:SetTexture("Interface\\Minimap\\MinimapArrow")
        nav.arrow:SetVertexColor(1, 0.82, 0.2)
        nav.text = nav:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nav.text:SetPoint("RIGHT", -30, 0)
        nav.text:SetWidth(194)
        nav.text:SetJustifyH("RIGHT")
        nav.text:SetSpacing(2)
        -- the box grows with the text instead of the text running over
        hooksecurefunc(nav.text, "SetText", function(self)
            nav:SetHeight(max(30, (self:GetStringHeight() or 12) + 10))
        end)
        nav:SetScript("OnMouseUp", function(self, btn)
            if btn == "RightButton" then Drops.ClearMarks() return end
            if self.moved then self.moved = nil return end -- that was a drag
            Drops.FarmOpen(true)
        end)
        nav:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine("Active farms")
            for _, npc in ipairs(Active()) do
                local b = Drops.Base(npc)
                if b then GameTooltip:AddLine("  " .. b.name, 1, 1, 1) end
            end
            for _, npc in ipairs(Active()) do
                local route = Drops.Route(npc)
                local b = Drops.Base(npc)
                if route then
                    local rs = Drops.Respawn(npc) or 360
                    GameTooltip:AddLine(format("%s route: %d stops, ~%d yd, ~%s a loop walking (respawn ~%s)", b and b.name or "?", #route.stops,
                        floor(route.len + 0.5), Duration(floor(route.walk + 0.5)), Duration(floor(rs + 0.5))), 0.35, 0.75, 1, true)
                end
            end
            GameTooltip:AddLine("The blue loop on the world map runs through your busiest kill spots; 'Next stop' skips spots still respawning.", 0.6, 0.6, 0.6, true)
            GameTooltip:AddLine("Click: your farms and the ones nearby (tick to farm them). Drag to move. Right-click: stop showing the farms.", 0.6, 0.6, 0.6, true)
            GameTooltip:Show()
        end)
        nav:SetScript("OnLeave", GameTooltip_Hide)
        nav:Hide()
        C_Timer.NewTicker(0.2, function() if #Active() > 0 then pcall(UpdateNav) end end)
    end

    -- the game's own map pin (and its on-screen directions) on the nearest area, where the client has them
    local function SetWaypoint()
        if not (C_Map and C_Map.SetUserWaypoint and UiMapPoint) then return end
        local a = Drops.Target()
        if not a then return end
        local mapID, pos = C_Map.GetMapPosFromWorldPos(a.map, Vec(a.x, a.y))
        if mapID and pos and (not C_Map.CanSetUserWaypointOnMap or C_Map.CanSetUserWaypointOnMap(mapID)) then
            pcall(C_Map.SetUserWaypoint, UiMapPoint.CreateFromCoordinates(mapID, pos.x, pos.y))
            if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then pcall(C_SuperTrack.SetSuperTrackedUserWaypoint, true) end
        end
    end

    -- a farm you stop showing ends its session
    local function EndSession(npc)
        local fs = DB.farmStats and DB.farmStats[npc]
        if fs and fs.ps then fs.ps.open = false end
    end

    -- click on a farm: make it active (or, with multi-select, add/remove it), show it, point the way
    function Drops.ShowOnMap(npc, name)
        local b = Drops.Base(npc)
        if not b or not b.best then Print("No spawn locations known for " .. (name or "this mob") .. ".") return end
        if not (C_Map and C_Map.GetMapPosFromWorldPos and WorldMapFrame) then Print("The map can't be marked on this client.") return end
        pcall(Drops.Calibrate)
        -- a click adds it to your farms (ticked); untick a farm in the list to stop it
        local act = Active()
        if not Drops.IsActive(npc) then act[#act + 1] = npc Drops.actT[npc] = time() Drops.ResetSuggest() pcall(Drops.AutoJoin, npc) end
        if not nav then BuildNav() end
        local mapID = C_Map.GetMapPosFromWorldPos(b.best.map, Vec(b.best.x, b.best.y))
        if not WorldMapFrame:IsShown() then
            if ToggleWorldMap then ToggleWorldMap() else ShowUIPanel(WorldMapFrame) end
        end
        if mapID then WorldMapFrame:SetMapID(mapID) end
        SetWaypoint()
        Drops.Refresh()
        local mixN = b.best.mix and #b.best.mix or 1
        Print(format("Active farm: %s%s - %d mobs in the best area (%s density). Loot from every mob there counts. Directions are next to the minimap; right-click them or Clear map to stop.",
            b.name, mixN > 1 and format(" (+%d other mob types)", mixN - 1) or "", b.best.total or b.best.n, (Drops.Grade(b.best))))
    end

    -- the tick box in the farm list: farm this one too / stop farming it (others stay as they are)
    function Drops.ToggleActive(npc, on)
        local act = Active()
        if on then
            local b = Drops.Base(npc)
            if not b or not b.best then Print("No spawn locations known for " .. (b and b.name or "this mob") .. ".") return false end
            pcall(Drops.Calibrate)
            if not Drops.IsActive(npc) then act[#act + 1] = npc Drops.actT[npc] = time() end
            pcall(Drops.AutoJoin, npc) -- your usual partners for it come along
            if not nav then BuildNav() end
        else
            EndSession(npc)
            for i = #act, 1, -1 do if act[i] == npc then table.remove(act, i) end end
        end
        Drops.ResetSuggest() -- your farms changed: nearby mobs may be offered again
        Drops.Refresh()
        return true
    end

    Drops.UpdateNav = function() return UpdateNav() end
    function Drops.Refresh()
        Drops.SafeDraw(true)
        pcall(UpdateNav)
        if win and win:IsShown() then Drops.FarmDraw() end
    end

    -- Farming something else too: you keep looting a mob type outside your active farms but close to them
    -- (3 corpses within 15 min, within ~500 yd) and it has a farm where you are -> offer to add that farm,
    -- so its loot counts as well. Asked once per mob type per character until you change your farms.
    Drops.suggest = {}
    function Drops.ShowPrompt(npc, b, into)
        local prompt = Drops.prompt
        if not prompt then
            prompt = CreateFrame("Frame", "ForeverPricesFarmSuggest", UIParent, "BackdropTemplate")
            Drops.prompt = prompt
            prompt:SetSize(260, 74)
            prompt:SetFrameStrata("DIALOG")
            if prompt.SetBackdrop then
                prompt:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    tile = true, tileSize = 16, edgeSize = 14, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
                prompt:SetBackdropColor(0, 0, 0, 0.85)
            end
            prompt.text = prompt:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            prompt.text:SetPoint("TOPLEFT", 10, -8)
            prompt.text:SetPoint("TOPRIGHT", -10, -8)
            prompt.text:SetJustifyH("LEFT")
            local function button(label, x, fn)
                local bt = CreateFrame("Button", nil, prompt, "UIPanelButtonTemplate")
                bt:SetSize(80, 20)
                bt:SetPoint("BOTTOM", x, 8)
                bt:SetText(label)
                bt:SetScript("OnClick", fn)
                return bt
            end
            button("Add it", -45, function()
                local n, into = prompt.npc, prompt.into
                prompt:Hide()
                if n and into then
                    -- joins the farm you're at: one area, one session, one counter
                    DB.farmLinks = DB.farmLinks or {}
                    DB.farmLinks[into] = DB.farmLinks[into] or {}
                    local have = false
                    for _, L in ipairs(DB.farmLinks[into]) do if L == n then have = true end end
                    if not have then table.insert(DB.farmLinks[into], n) Drops.LinkedNow(into, n) end
                    Drops.learnGen = (Drops.learnGen or 0) + 1
                    local nb, ib = Drops.Base(n), Drops.Base(into)
                    Print(format("The %s camps are now part of your %s farm: their loot and time count in the same session. (/fp farm unlink undoes it.)",
                        nb and nb.name or "?", ib and ib.name or "?"))
                    Drops.Refresh()
                end
            end)
            button("No", 45, function()
                if prompt.npc then
                    Drops.suggest[prompt.npc] = { no = true }
                    if prompt.into then
                        DB.farmNoLink = DB.farmNoLink or {}
                        DB.farmNoLink[prompt.into] = DB.farmNoLink[prompt.into] or {}
                        DB.farmNoLink[prompt.into][prompt.npc] = true
                    end
                end
                prompt:Hide()
            end)
        end
        prompt.npc, prompt.into = npc, into
        local ib = into and Drops.Base(into)
        prompt.text:SetText(format("It looks like you're farming |cffffd100%s|r as well.\nAdd its camps to your %s farm, so their loot counts too?", b.name, ib and ib.name or "current"))
        prompt:ClearAllPoints()
        if nav and nav:IsShown() then prompt:SetPoint("TOPRIGHT", nav, "BOTTOMRIGHT", 0, -6)
        else prompt:SetPoint("TOP", UIParent, "TOP", 0, -160) end
        prompt:Show()
    end
    function Drops.SuggestCheck(npc)
        local act = Active()
        if #act == 0 or Drops.IsActive(npc) then return end
        local px, py, inst = Here()
        if not px then return end
        -- already part of an active farm: one of its own mob types, or inside its own circles? (Not the
        -- spots it learned from other mobs sharing its drops - murlocs and crawlers both drop clams, but a
        -- murloc camp next to a crawler beach is its own farm, worth offering by name.)
        local near, nearD = nil, nil
        for _, a in ipairs(act) do
            for _, L in ipairs(Drops.Links(a)) do if L == npc then return end end
            for _, ar in ipairs(Drops.OwnAreas(a)) do
                if ar.map == inst then
                    local d = math.sqrt((ar.x - px) ^ 2 + (ar.y - py) ^ 2) - ar.r
                    if d <= 0 then return end -- inside: it counts already
                    if d <= 500 and (not nearD or d < nearD) then near, nearD = a, d end
                end
            end
        end
        if not near then return end
        -- does the mob have a farm right here?
        local b = Drops.Base(npc)
        if not b then return end
        local here = false
        for _, ar in ipairs(b.areas or {}) do
            if ar.map == inst and math.sqrt((ar.x - px) ^ 2 + (ar.y - py) ^ 2) <= ar.r + 60 then here = true break end
        end
        if not here then return end
        local sg = Drops.suggest[npc]
        if sg and sg.no then return end
        -- one of your usual partners for this farm: joined without asking
        if Drops.AutoJoin(near, npc) then Drops.Refresh() return end
        local now = time()
        if not sg or now - sg.t > 900 then sg = { n = 0, t = now } Drops.suggest[npc] = sg end
        sg.n = sg.n + 1
        if sg.n >= 3 and not sg.asked then
            sg.asked = true
            Drops.ShowPrompt(npc, b, near)
        end
    end
    Drops.ResetSuggest = function() wipe(Drops.suggest) if Drops.prompt then Drops.prompt:Hide() end end

    function Drops.ClearMarks()
        Drops.ResetSuggest()
        for _, npc in ipairs(Active()) do EndSession(npc) end
        wipe(Active())
        if C_Map and C_Map.ClearUserWaypoint then pcall(C_Map.ClearUserWaypoint) end
        Drops.Refresh()
    end

    function Drops.HookMap()
        if not WorldMapFrame or WorldMapFrame.fpHooked then return end
        WorldMapFrame.fpHooked = true
        if WorldMapFrame.OnMapChanged then hooksecurefunc(WorldMapFrame, "OnMapChanged", function() Drops.SafeDraw() end) end
        WorldMapFrame:HookScript("OnShow", function() Drops.SafeDraw() end)
        local canvas = Canvas()
        if canvas then canvas:HookScript("OnSizeChanged", function() Drops.SafeDraw() end) end
    end

    -- after a reload: the farms you had active come back
    function Drops.RestoreActive()
        if #Active() > 0 then
            pcall(Drops.HookMap)
            if not nav then BuildNav() end
            Drops.Refresh()
        end
    end



    ------------------------------------------------------------------ learning where farm mobs also are
    -- Every corpse you loot is noted where you stood (DB.spots[npc] = "map:x:y;..."). For a farm, the
    -- spots of its mob types (and of mobs with the same main drops) outside its circle are grouped;
    -- each found group becomes, by how far it is and how dense compared with the farm:
    --   "expand": next to the farm, about as dense -> one bigger circle in the same colour
    --   "ring":   close by (within ~250 yd) but denser/sparser -> an outer circle in its own colour
    --   "new":    further away -> a new spot of the farm, with its own circle
    -- The database's spawn spots of the farm's mob types close by are used the same way.
    function Drops.NoteSpot(npc, here)
        DB.spots = DB.spots or {}
        here = here .. ":" .. floor(time() / 60) -- when (minutes), for the kill nodes on the map
        local str = DB.spots[npc]
        str = str and (str .. ";" .. here) or here
        local _, n = str:gsub(";", "")
        if n >= 300 then str = str:sub((str:find(";", 1, true) or 0) + 1) end -- the latest 300
        DB.spots[npc] = str
        local mp, x, y = here:match("^(%-?%d+):(%-?%d+):(%-?%d+)")
        if mp then pcall(Drops.LearnPace, npc, tonumber(mp), tonumber(x), tonumber(y), time()) end
        DB.lastKillKind = DB.lastKillKind or {}
        DB.lastKillKind[Drops.KindOf(npc)] = time()
        Drops.learnGen = (Drops.learnGen or 0) + 1
    end

    function Drops.Spots(npc)
        local out = {}
        for entry in ((DB.spots and DB.spots[npc]) or ""):gmatch("[^;]+") do
            local mp, x, y, t = entry:match("^(%-?%d+):(%-?%d+):(%-?%d+):?(%d*)$")
            if mp then out[#out + 1] = { map = tonumber(mp), x = tonumber(x), y = tonumber(y), t = tonumber(t) and tonumber(t) * 60 or nil } end
        end
        return out
    end

    -- Kill nodes of a farm, like a gathering addon's: where you've killed its mobs (its own type, joined
    -- camps, its kind and mob mix), within 150 yd of its circles. Kills within 12 yd make one node:
    -- { map, x, y, n = kills, t = last, who = { [npc] = n } }
    function Drops.KillNodes(farm)
        local gen = Drops.learnGen or 0
        Drops.nodeCache = Drops.nodeCache or {}
        local c = Drops.nodeCache[farm]
        if c and c.gen == gen then return c.nodes end
        local mobs = { [farm] = true }
        for _, L in ipairs(Drops.Links(farm)) do mobs[L] = true end
        local areas = Drops.AreasOf(farm)
        for _, a in ipairs(areas) do
            if a.kinOf then mobs[a.kinOf] = true end
            for _, m in ipairs(a.mix or {}) do mobs[m.npc] = true end
        end
        local nodes = {}
        for npc in pairs(mobs) do
            for _, sp in ipairs(Drops.Spots(npc)) do
                local near = false
                for _, a in ipairs(areas) do
                    if a.map == sp.map and (a.x - sp.x) ^ 2 + (a.y - sp.y) ^ 2 <= (a.r + 150) ^ 2 then near = true break end
                end
                if near then
                    local node
                    for _, nd in ipairs(nodes) do
                        if nd.map == sp.map and (nd.x - sp.x) ^ 2 + (nd.y - sp.y) ^ 2 <= 144 then node = nd break end
                    end
                    if node then
                        node.x, node.y = (node.x * node.n + sp.x) / (node.n + 1), (node.y * node.n + sp.y) / (node.n + 1)
                        node.n = node.n + 1
                    else
                        node = { map = sp.map, x = sp.x, y = sp.y, n = 1, who = {} }
                        nodes[#nodes + 1] = node
                    end
                    node.who[npc] = (node.who[npc] or 0) + 1
                    if sp.t and (not node.t or sp.t > node.t) then node.t = sp.t end
                end
            end
        end
        Drops.nodeCache[farm] = { gen = gen, nodes = nodes }
        return nodes
    end
    -- a node's colour: dim grey while it's still respawning (killed less than a respawn ago), else
    -- yellow to red by how many kills it has given - walk between the bright ones
    function Drops.NodeState(node)
        local top, topN = nil, 0
        for npc, n in pairs(node.who) do if n > topN then top, topN = npc, n end end
        local rs = top and Drops.Respawn(top) or 300
        local left = node.t and (node.t + rs - time()) or 0
        if left > 0 then return 0.55, 0.55, 0.55, 0.45, left end
        local k = min(1, node.n / 6)
        return 1, 0.85 - 0.55 * k, 0.2 - 0.1 * k, 0.6 + 0.4 * k, 0
    end
    -- a node mark: a coloured dot with a dark rim (readable on yellow ground and shaded circles); hover: who
    function Drops.NodeFrame(parent)
        local m = CreateFrame("Frame", nil, parent)
        m.rim = m:CreateTexture(nil, "ARTWORK")
        m.rim:SetAllPoints()
        m.rim:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
        m.rim:SetVertexColor(0, 0, 0, 0.85)
        m.tex = m:CreateTexture(nil, "OVERLAY")
        m.tex:SetAllPoints()
        m.tex:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
        m:EnableMouse(true)
        if m.SetPropagateMouseClicks then pcall(m.SetPropagateMouseClicks, m, true) end -- clicks still reach the map
        m:SetScript("OnEnter", function(self) if self.node then Drops.NodeTip(self, self.node) end end)
        m:SetScript("OnLeave", GameTooltip_Hide)
        return m
    end
    -- hover text for a node
    function Drops.NodeTip(owner, node)
        GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
        -- the mobs found here, most killed first: their name is the title
        local who = {}
        for npc, n in pairs(node.who) do
            local b = Drops.Base(npc)
            local own = DB.loot and DB.loot[npc]
            who[#who + 1] = { name = b and b.name or (own and own.name) or ("npc " .. npc), n = n }
        end
        table.sort(who, function(p, q) return p.n > q.n end)
        GameTooltip:AddLine(who[1] and who[1].name or "Kill spot")
        for i, w in ipairs(who) do
            if i > 1 or #who > 1 then GameTooltip:AddDoubleLine("  " .. w.name, "x" .. w.n, 1, 1, 1, 1, 1, 1) end
        end
        GameTooltip:AddLine(format("Killed here: %d time%s", node.n, node.n == 1 and "" or "s"), 0.8, 0.8, 0.8)
        if node.t then GameTooltip:AddLine("Last kill: " .. Duration(max(0, time() - node.t)) .. " ago", 0.6, 0.6, 0.6) end
        local _, _, _, _, left = Drops.NodeState(node)
        if left > 0 then
            GameTooltip:AddLine(format("Respawning: ~%s left", left < 60 and format("%ds", left) or format("%dm %02ds", floor(left / 60), left % 60)), 0.7, 0.7, 0.7)
        else
            GameTooltip:AddLine("Ready: respawned since your last kill here", 0.3, 1, 0.3)
        end
        GameTooltip:Show()
    end

    ------------------------------------------------------------------ farming route
    -- A loop through the busiest spots of a farm: kill nodes within 40 yd make a stop (stops with one kill
    -- dropped, the busiest 10 kept, on the busiest one's map), ordered into the shortest loop found
    -- (nearest neighbour, then 2-opt). { stops = { {map, x, y, n, nodes, i} }, len = yards, walk = secs }
    function Drops.Route(farm)
        local gen = Drops.learnGen or 0
        Drops.routeCache = Drops.routeCache or {}
        local c = Drops.routeCache[farm]
        if c and c.gen == gen then return c.route end
        local sorted = {}
        for _, nd in ipairs(Drops.KillNodes(farm)) do sorted[#sorted + 1] = nd end
        table.sort(sorted, function(a, b) return a.n > b.n end)
        local stops = {}
        for _, nd in ipairs(sorted) do
            local st
            for _, sp in ipairs(stops) do
                if sp.map == nd.map and (sp.x - nd.x) ^ 2 + (sp.y - nd.y) ^ 2 <= 1600 then st = sp break end
            end
            if st then st.n = st.n + nd.n table.insert(st.nodes, nd)
            else stops[#stops + 1] = { map = nd.map, x = nd.x, y = nd.y, n = nd.n, nodes = { nd } } end
        end
        local keep = {}
        for _, sp in ipairs(stops) do if sp.n >= 2 then keep[#keep + 1] = sp end end
        table.sort(keep, function(a, b) return a.n > b.n end)
        local map = keep[1] and keep[1].map
        local pool = {}
        for _, sp in ipairs(keep) do if sp.map == map and #pool < 10 then pool[#pool + 1] = sp end end
        local route
        if #pool >= 2 then
            local function d(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end
            local order = { table.remove(pool, 1) }
            while #pool > 0 do
                local last, bi, bd = order[#order], nil, nil
                for i, sp in ipairs(pool) do local dd = d(last, sp) if not bd or dd < bd then bi, bd = i, dd end end
                order[#order + 1] = table.remove(pool, bi)
            end
            local n = #order
            for _ = 1, 50 do
                local better = false
                for i = 1, n - 2 do
                    for j = i + 2, n do
                        local a, b, cc, dd = order[i], order[i + 1], order[j], order[j % n + 1]
                        if dd ~= a and d(a, b) + d(cc, dd) > d(a, cc) + d(b, dd) + 0.01 then
                            local lo, hi = i + 1, j
                            while lo < hi do order[lo], order[hi] = order[hi], order[lo] lo, hi = lo + 1, hi - 1 end
                            better = true
                        end
                    end
                end
                if not better then break end
            end
            local len = 0
            for i = 1, n do order[i].i = i len = len + d(order[i], order[i % n + 1]) end
            local speed = (UnitLevel("player") or 1) >= 40 and 10.5 or 7
            route = { stops = order, len = len, walk = len * 1.3 / speed }
        end
        Drops.routeCache[farm] = { gen = gen, route = route }
        return route
    end
    -- a stop is ready when one of its spots has respawned since your last kill there; else the time left
    function Drops.StopReady(sp)
        local least
        for _, nd in ipairs(sp.nodes) do
            local _, _, _, _, left = Drops.NodeState(nd)
            if left <= 0 then return true, 0 end
            least = least and min(least, left) or left
        end
        return false, least or 0
    end
    -- where to go next from (px, py): on from the stop you're at (or the nearest one), the first stop
    -- along the loop that's ready - stops still respawning are skipped
    function Drops.NextStop(route, px, py)
        if not route or not px then return nil end
        local n = #route.stops
        local k, kd
        for i, sp in ipairs(route.stops) do
            local dd = (sp.x - px) ^ 2 + (sp.y - py) ^ 2
            if not kd or dd < kd then k, kd = i, dd end
        end
        local start = (math.sqrt(kd) <= 45) and (k % n + 1) or k
        for step = 0, n - 1 do
            local sp = route.stops[(start - 1 + step) % n + 1]
            if Drops.StopReady(sp) and math.sqrt((sp.x - px) ^ 2 + (sp.y - py) ^ 2) > 45 then return sp end
        end
        return route.stops[start]
    end

    -- the smallest circle around two circles
    function Drops.Enclose(a, b)
        local dx, dy = b.x - a.x, b.y - a.y
        local d = math.sqrt(dx * dx + dy * dy)
        if d + b.r <= a.r then return a.x, a.y, a.r end
        if d + a.r <= b.r then return b.x, b.y, b.r end
        local R = (d + a.r + b.r) / 2
        local k = (R - a.r) / max(d, 1)
        return a.x + dx * k, a.y + dy * k, R
    end

    -- the extra spots learned for a farm (cached until you loot something new)
    function Drops.Learned(npc)
        Drops.learnCache = Drops.learnCache or {}
        local c = Drops.learnCache[npc]
        if c and c.gen == (Drops.learnGen or 0) then return c.list end
        local b = Drops.Base(npc)
        local list = {}
        local C = b and b.best
        if C then
            -- the farm's mob types, and mobs you've killed that share its main drops
            local types = {}
            for _, m in ipairs(C.mix or { { npc = npc } }) do types[m.npc] = true end
            local _, _, drops = Drops.AreaPerKill(C, npc)
            local main = {}
            for i = 1, min(3, #drops) do if drops[i].steady then main[drops[i].id] = true end end
            for other in pairs(DB.spots or {}) do
                if not types[other] then
                    for _, x in ipairs((Drops.Of(other))) do
                        if main[x.id] and x.p >= K.STEADY then types[other] = true break end
                    end
                end
            end
            local function insideFarm(x, y)
                for _, a in ipairs(b.areas) do
                    if a.map == C.map and (x - a.x) ^ 2 + (y - a.y) ^ 2 <= (a.r + 15) ^ 2 then return true end
                end
            end
            -- your kills outside the farm's circles, grouped (spots within 80 yd belong together)
            local pts = {}
            for t in pairs(types) do
                for _, p in ipairs(Drops.Spots(t)) do
                    if p.map == C.map and not insideFarm(p.x, p.y) then pts[#pts + 1] = p end
                end
            end
            local used, groups = {}, {}
            for i = 1, #pts do
                if not used[i] then
                    used[i] = true
                    local g, stack = {}, { i }
                    while #stack > 0 do
                        local j = table.remove(stack)
                        g[#g + 1] = pts[j]
                        for k = 1, #pts do
                            if not used[k] and (pts[k].x - pts[j].x) ^ 2 + (pts[k].y - pts[j].y) ^ 2 <= 6400 then
                                used[k] = true
                                stack[#stack + 1] = k
                            end
                        end
                    end
                    if #g >= 4 then groups[#groups + 1] = g end
                end
            end
            local found = {}
            for _, g in ipairs(groups) do
                local sx, sy = 0, 0
                for _, p in ipairs(g) do sx, sy = sx + p.x, sy + p.y end
                local cx, cy = sx / #g, sy / #g
                local ds, cells, nc = {}, {}, 0
                for _, p in ipairs(g) do
                    ds[#ds + 1] = math.sqrt((p.x - cx) ^ 2 + (p.y - cy) ^ 2)
                    local key = floor(p.x / 15) .. ":" .. floor(p.y / 15) -- distinct places ~ distinct spawns
                    if not cells[key] then cells[key] = true nc = nc + 1 end
                end
                table.sort(ds)
                local r = max(35, ds[floor(0.9 * (#ds - 1)) + 1] + 25)
                found[#found + 1] = { map = C.map, x = cx, y = cy, r = r, total = nc, n = #g, d = nc / (math.pi * r * r) * 10000, src = "kills" }
            end
            -- the database's spots of the farm's own mob types close by (within 800 yd)
            for t in pairs(types) do
                local tb = t ~= npc and Drops.Base(t)
                for _, a in ipairs(tb and tb.areas or {}) do
                    local dd = math.sqrt((a.x - C.x) ^ 2 + (a.y - C.y) ^ 2)
                    if a.map == C.map and dd <= 800 and not insideFarm(a.x, a.y) and (a.total or a.n) >= 4 then
                        found[#found + 1] = { map = a.map, x = a.x, y = a.y, r = a.r, total = a.total or a.n, n = a.n, d = a.d, src = "data", who = t }
                    end
                end
            end
            -- what each found spot is to the farm
            for _, F in ipairs(found) do
                local dd = math.sqrt((F.x - C.x) ^ 2 + (F.y - C.y) ^ 2)
                local gap = dd - C.r - F.r
                local ratio = F.d / max(0.01, C.d)
                F.gap, F.dist = gap, dd
                if gap <= 60 and ratio >= 0.6 and ratio <= 1.6 then
                    F.kind = "expand"
                elseif gap <= 250 then
                    F.kind = "ring"
                else
                    F.kind = "new"
                end
                if F.kind ~= "new" then
                    -- the circle that holds both the farm and the found spot
                    F.ex, F.ey, F.er = Drops.Enclose(C, F)
                end
                F.learned = true
                list[#list + 1] = F
            end
        end
        Drops.learnCache[npc] = { gen = Drops.learnGen or 0, list = list }
        return list
    end

    -- everything to draw / count for a farm: outer and expanded circles first (underneath), then the
    -- farm's own areas, then new spots. Each: map, x, y, r, total, d, kind, label
    function Drops.AreasOf(npc)
        local b = Drops.Base(npc)
        local out = {}
        if not b then return out end
        local learned = Drops.Learned(npc)
        for _, F in ipairs(learned) do
            if F.kind == "expand" or F.kind == "ring" then
                out[#out + 1] = { map = F.map, x = F.ex, y = F.ey, r = F.er, total = F.total, n = F.n, d = F.kind == "expand" and b.best.d or F.d,
                    kind = F.kind, learned = true, mix = b.best.mix, sx = F.x, sy = F.y, sr = F.r, sd = F.d, src = F.src }
            end
        end
        for _, a in ipairs(b.areas) do out[#out + 1] = a end
        for _, F in ipairs(learned) do
            if F.kind == "new" then out[#out + 1] = F end
        end
        -- its kin's camps around it (other kinds of murloc next to a murloc farm)
        for _, a in ipairs(Drops.KinAreas(npc)) do out[#out + 1] = a end
        -- camps of other mobs you added to this farm ("It looks like you're farming X as well"): one farm
        -- area, one session - their circles count like the farm's own
        for _, L in ipairs(Drops.Links(npc)) do
            local lb = L ~= npc and Drops.Base(L)
            for _, a in ipairs((lb and lb.areas) or {}) do out[#out + 1] = a end
        end
        return out
    end
    -- Kin: mobs of one kind (all murlocs, the Defias, the Riverpaw gnolls; beasts by family - crabs, boars).
    -- kin -> { npc, ... }, and first word -> kin where a whole kind shares it (Murloc, Defias, Riverpaw)
    function Drops.KinIndex()
        if Drops.kinIdx then return Drops.kinIdx, Drops.kinWord end
        local idx, words, word = {}, {}, {}
        for npc, str in pairs(ForeverPricesDropsDB and ForeverPricesDropsDB.m or {}) do
            local kin = str:match("|([^|]*)$")
            if kin and kin ~= "" then
                idx[kin] = idx[kin] or {}
                table.insert(idx[kin], npc)
                local w = (str:match("^(%S+)") or ""):lower()
                words[kin] = words[kin] or {}
                words[kin][w] = (words[kin][w] or 0) + 1
            end
        end
        -- a first word names a kind when most mobs carrying it are of that kind (Murloc, Defias, Riverpaw);
        -- words spread over many kinds (Young, Elder, Dire) don't
        local total, best = {}, {}
        for kin, ws in pairs(words) do
            for w, n in pairs(ws) do
                total[w] = (total[w] or 0) + n
                if not best[w] or n > best[w].n then best[w] = { kin = kin, n = n } end
            end
        end
        for w, bw in pairs(best) do
            if bw.n >= 3 and bw.n >= total[w] * 0.6 and #w >= 4 then word[w] = bw.kin end
        end
        Drops.kinIdx, Drops.kinWord = idx, word
        return idx, word
    end
    -- the camps of a farm's kin within 400 yd of its own circles (a murloc farm takes in the murloc camps
    -- around it, whatever kind of murloc); rares and elites left out
    function Drops.KinAreas(npc)
        local gen = Drops.learnGen or 0
        Drops.kinAreaCache = Drops.kinAreaCache or {}
        local c = Drops.kinAreaCache[npc]
        if c and c.gen == gen then return c.list end
        local list = {}
        local b = Drops.Base(npc)
        if b and b.kin then
            local idx = Drops.KinIndex()
            local members = {}
            for _, m in ipairs(idx[b.kin] or {}) do members[#members + 1] = m end
            for lnpc in pairs(DB.loot or {}) do -- mobs the database doesn't have, of this kind by name
                if not (ForeverPricesDropsDB.m and ForeverPricesDropsDB.m[lnpc]) then
                    local lb = Drops.Base(lnpc)
                    if lb and lb.kin == b.kin then members[#members + 1] = lnpc end
                end
            end
            for _, m in ipairs(members) do
                local mb = m ~= npc and Drops.Base(m)
                if mb and (mb.rank or 0) == 0 then
                    for _, a in ipairs(mb.areas or {}) do
                        for _, own in ipairs(b.areas or {}) do
                            if own.map == a.map and math.sqrt((own.x - a.x) ^ 2 + (own.y - a.y) ^ 2) - own.r - a.r <= 400 then
                                local k = {}
                                for key, v in pairs(a) do k[key] = v end
                                k.kinOf = m
                                list[#list + 1] = k
                                break
                            end
                        end
                    end
                end
            end
        end
        Drops.kinAreaCache[npc] = { gen = gen, list = list }
        return list
    end

    -- other mob types' farms joined to this one (kept for good: next time it's the same place)
    function Drops.Links(npc)
        return (DB.farmLinks and DB.farmLinks[npc]) or {}
    end
    -- the farm's own circles and those of the farms joined to it (not spots borrowed through shared drops)
    function Drops.OwnAreas(npc)
        local out = {}
        for _, n in ipairs({ npc, unpack(Drops.Links(npc)) }) do
            local b = Drops.Base(n)
            for _, a in ipairs((b and b.areas) or {}) do out[#out + 1] = a end
            for _, a in ipairs(Drops.KinAreas(n)) do out[#out + 1] = a end
        end
        return out
    end
    -- the active farm a mob type belongs to: the farm itself, joined to it, or in the mob mix of its circles
    function Drops.FarmOf(npc)
        for _, a in ipairs(Drops.ActiveList()) do
            if a == npc then return a end
            for _, L in ipairs(Drops.Links(a)) do if L == npc then return a end end
            for _, ar in ipairs(Drops.OwnAreas(a)) do
                if ar.kinOf == npc then return a end
                for _, m in ipairs(ar.mix or {}) do if m.npc == npc then return a end end
            end
        end
    end
    ------------------------------------------------------------------ your killing habits
    -- Learned from your own kill spots (each kept with its time): kills less than 10 minutes apart within
    -- 600 yd make one outing. What you kill together in your outings is what you farm together - a farm's
    -- usual partners can be joined to it by themselves, and the farm list shows them first.
    function Drops.Habits()
        local now = time()
        local c = Drops.habitCache
        if c and now - c.t < 60 then return c.groups end
        local ev = {}
        for npc, str in pairs(DB.spots or {}) do
            for entry in str:gmatch("[^;]+") do
                local mp, x, y, t = entry:match("^(%-?%d+):(%-?%d+):(%-?%d+):(%d+)$")
                if mp then ev[#ev + 1] = { npc = npc, map = tonumber(mp), x = tonumber(x), y = tonumber(y), t = tonumber(t) } end
            end
        end
        table.sort(ev, function(a, b) return a.t < b.t end)
        local groups, g = {}, nil
        for _, e in ipairs(ev) do
            if not (g and g.map == e.map and e.t - g.last <= 10 and (e.x - g.x) ^ 2 + (e.y - g.y) ^ 2 <= 360000) then
                g = { map = e.map, x = e.x, y = e.y, t = e.t, last = e.t, m = {} }
                groups[#groups + 1] = g
            end
            g.last = e.t
            g.m[e.npc] = (g.m[e.npc] or 0) + 1
        end
        Drops.habitCache = { t = now, groups = groups }
        return groups
    end
    -- a mob's kind (all coyotes, all murlocs); one without a known kind stands alone
    function Drops.KindOf(npc)
        local b = Drops.Base(npc)
        return (b and b.kin and b.kin ~= "") and b.kin or ("#" .. npc)
    end
    -- is this mob type part of farm F: the farm itself, joined to it, or the same kind as either
    function Drops.InCore(F, npc)
        if npc == F then return true end
        local k = Drops.KindOf(npc)
        if Drops.KindOf(F) == k then return true end
        for _, L in ipairs(Drops.Links(F)) do
            if L == npc or Drops.KindOf(L) == k then return true end
        end
        return false
    end
    -- the kinds you kill in the same outings as farm F, most often first:
    -- { npc = the kind's most killed mob, p = share of F's outings, both = outings together, n = F's outings }
    function Drops.HabitPartners(F)
        local cand, n = {}, 0
        for _, g in ipairs(Drops.Habits()) do
            local inF = false
            for npc in pairs(g.m) do if Drops.InCore(F, npc) then inF = true break end end
            if inF then
                n = n + 1
                local seen = {}
                for npc, k in pairs(g.m) do
                    if not Drops.InCore(F, npc) then
                        local key = Drops.KindOf(npc)
                        local c = cand[key]
                        if not c then c = { both = 0, npcs = {} } cand[key] = c end
                        if not seen[key] then seen[key] = true c.both = c.both + 1 end
                        c.npcs[npc] = (c.npcs[npc] or 0) + k
                    end
                end
            end
        end
        local out = {}
        for _, c in pairs(cand) do
            local top, tn = nil, 0
            for npc, k in pairs(c.npcs) do if k > tn then top, tn = npc, k end end
            out[#out + 1] = { npc = top, p = c.both / n, both = c.both, n = n }
        end
        table.sort(out, function(a, b) return a.p > b.p end)
        return out
    end
    -- join F's habitual partners to it: killed together in half or more of F's outings (4+ times), their
    -- camps within 500 yd of F's, not one you separated before. only = just this mob's kind.
    K.HABIT_JOIN, K.HABIT_MIN, K.HABIT_SHOW = 0.5, 4, 0.25
    function Drops.AutoJoin(F, only)
        local joined = 0
        for _, h in ipairs(Drops.HabitPartners(F)) do
            local n = h.npc
            local b = Drops.Base(n)
            local no = DB.farmNoLink and DB.farmNoLink[F] and DB.farmNoLink[F][n]
            if h.p >= K.HABIT_JOIN and h.both >= K.HABIT_MIN and not no and b and (b.rank or 0) == 0 and #(b.areas or {}) > 0
                and not Drops.IsActive(n) and (not only or Drops.KindOf(only) == Drops.KindOf(n)) then
                local close = false
                for _, a in ipairs(b.areas) do
                    for _, own in ipairs(Drops.OwnAreas(F)) do
                        if own.map == a.map and math.sqrt((own.x - a.x) ^ 2 + (own.y - a.y) ^ 2) - own.r - a.r <= 500 then close = true break end
                    end
                    if close then break end
                end
                if close then
                    DB.farmLinks = DB.farmLinks or {}
                    DB.farmLinks[F] = DB.farmLinks[F] or {}
                    table.insert(DB.farmLinks[F], n)
                    Drops.LinkedNow(F, n)
                    Drops.learnGen = (Drops.learnGen or 0) + 1
                    joined = joined + 1
                    local fb = Drops.Base(F)
                    Print(format("You usually kill %s along with %s (%d of your %d outings there) - their camps are now part of this farm. Untick them under Your farms to separate them.",
                        b.name, fb and fb.name or "?", h.both, h.n))
                end
            end
        end
        return joined > 0
    end
    ------------------------------------------------------------------ farms gone quiet
    -- When a farm's or a joined camp's mobs haven't been killed for K.IDLE (10 min): its session ends; a
    -- joined camp you've stopped killing while you keep farming the rest is separated, and so is a second
    -- (third...) ticked farm while you farm the others. Checked every 30 s. Never your only farm.
    Drops.actT = {} -- when each farm was ticked this session (one you're still walking to isn't dropped)
    function Drops.LinkedNow(F, n)
        DB.farmLinkT = DB.farmLinkT or {}
        DB.farmLinkT[F] = DB.farmLinkT[F] or {}
        DB.farmLinkT[F][n] = time()
    end
    -- your last kill of a mob kind (noted on each looted kill; before that, from the saved kill times)
    function Drops.LastKillOf(npc)
        local kind = Drops.KindOf(npc)
        local t = DB.lastKillKind and DB.lastKillKind[kind]
        if not t then
            for snpc, str in pairs(DB.spots or {}) do
                if Drops.KindOf(snpc) == kind then
                    for m in str:gmatch(":(%d+);") do local v = tonumber(m) * 60 if not t or v > t then t = v end end
                    local m = str:match(":(%d+)$")
                    if m then local v = tonumber(m) * 60 if not t or v > t then t = v end end
                end
            end
            if t then DB.lastKillKind = DB.lastKillKind or {} DB.lastKillKind[kind] = t end
        end
        return t
    end
    -- the last kill at a farm: its own kind or a camp joined to it
    function Drops.FarmLastKill(F)
        local t = Drops.LastKillOf(F)
        for _, L in ipairs(Drops.Links(F)) do
            local lt = Drops.LastKillOf(L)
            if lt and (not t or lt > t) then t = lt end
        end
        return t
    end
    function Drops.CheckIdle()
        local now = time()
        local act = Drops.ActiveList()
        if #act == 0 then return end
        local busy = {} -- farms with a kill in the last K.IDLE
        local anyBusy = false
        for _, F in ipairs(act) do
            local fs = DB.farmStats and DB.farmStats[F]
            local ps = fs and fs.ps
            -- its own mobs, a joined camp's, or anything killed inside its circles
            local t = Drops.FarmLastKill(F)
            if ps and ps.open and ps.lk and (not t or ps.lk > t) then t = ps.lk end
            busy[F] = t and now - t <= K.IDLE
            if busy[F] then anyBusy = true end
            -- no kill there for a while: the session is over
            if ps and ps.open and not busy[F] and now - ps.start > K.IDLE then ps.open = false ps.idleEnd = now end
        end
        if not anyBusy then return end -- not farming anywhere right now (travelling, a break): leave it all
        local changed = false
        for _, F in ipairs(act) do
            if busy[F] then
                -- camps joined to this farm whose mobs you've stopped killing (joined a while ago)
                local links = Drops.Links(F)
                for i = #links, 1, -1 do
                    local n = links[i]
                    local lt = Drops.LastKillOf(n)
                    local joined = DB.farmLinkT and DB.farmLinkT[F] and DB.farmLinkT[F][n] or 0
                    if (not lt or now - lt > K.IDLE) and now - joined > K.IDLE and Drops.KindOf(n) ~= Drops.KindOf(F) then
                        table.remove(links, i)
                        changed = true
                        local nb, fb = Drops.Base(n), Drops.Base(F)
                        Print(format("No %s killed for %s - separated from your %s farm (it joins again when you farm them).",
                            nb and nb.name or "?", lt and Duration(now - lt) or "a long time", fb and fb.name or "?"))
                    end
                end
            end
        end
        if #act > 1 then
            for i = #act, 1, -1 do
                local F = act[i]
                if not busy[F] and now - (Drops.actT[F] or 0) > K.IDLE then
                    local t = Drops.FarmLastKill(F)
                    local ps = DB.farmStats and DB.farmStats[F] and DB.farmStats[F].ps
                    if ps and ps.lk and (not t or ps.lk > t) then t = ps.lk end
                    local fb = Drops.Base(F)
                    Drops.ToggleActive(F, false)
                    changed = true
                    Print(format("%s farm: no kills for %s while you farm elsewhere - unticked (tick it again in the farm list).",
                        fb and fb.name or "?", t and Duration(now - t) or "a long time"))
                end
            end
        end
        if changed then
            Drops.learnGen = (Drops.learnGen or 0) + 1
            if Drops.Refresh then Drops.Refresh() end
        end
    end
    -- separate a joined camp from a farm (and don't join it again by habit)
    function Drops.Unlink(F, n)
        local list = DB.farmLinks and DB.farmLinks[F]
        if list then for i = #list, 1, -1 do if list[i] == n then table.remove(list, i) end end end
        DB.farmNoLink = DB.farmNoLink or {}
        DB.farmNoLink[F] = DB.farmNoLink[F] or {}
        DB.farmNoLink[F][n] = true
        Drops.learnGen = (Drops.learnGen or 0) + 1
        local b, fb = Drops.Base(n), Drops.Base(F)
        Print(format("%s is no longer part of your %s farm.", b and b.name or "?", fb and fb.name or "?"))
        if Drops.Refresh then Drops.Refresh() end
    end
    ------------------------------------------------------------------ getting there, difficulty, upkeep
    -- what a death costs you: the repair bill (learned from your own repairs and deaths once there are
    -- a few; until then an estimate for your level) plus ~2 minutes of not farming
    function Drops.DeathCost(lvl)
        lvl = lvl or UnitLevel("player") or 1
        local r = DB.upkeep
        local repair
        if r and (r.deaths or 0) >= 3 and (r.spent or 0) > 0 then repair = r.spent / r.deaths
        else repair = 2.8 * lvl * lvl end -- ~25s at 30, ~1g at 60 (10% durability on typical gear)
        return repair
    end

    -- the zone an area is in, and how it stands for your faction: "yours", "contested" or "enemy"
    function Drops.Territory(a)
        if a.zone == nil then
            a.zone = false
            if C_Map and C_Map.GetMapPosFromWorldPos and CreateVector2D then
                local ok, mapID = pcall(C_Map.GetMapPosFromWorldPos, a.map, DB.settings.mapSwapXY and CreateVector2D(a.y, a.x) or CreateVector2D(a.x, a.y))
                local info = ok and mapID and C_Map.GetMapInfo and C_Map.GetMapInfo(mapID)
                a.zone = info and info.name or false
            end
        end
        local fac = UnitFactionGroup and UnitFactionGroup("player")
        local zone = a.zone
        if not zone then return nil, "unknown" end
        local mine = fac == "Horde" and K.HORDE or K.ALLIANCE
        local theirs = fac == "Horde" and K.ALLIANCE or K.HORDE
        if theirs[zone] then return zone, "enemy" end
        if mine[zone] then return zone, "yours" end
        return zone, "contested"
    end

    -- how long to get there from where you are (minutes) and how far (yards; nil = other continent)
    function Drops.Travel(a)
        if not a or not UnitPosition then return nil end
        local px, py, _, inst = UnitPosition("player")
        if not px or Secret(px) then return nil end
        local lvl = UnitLevel("player") or 1
        local speed = lvl >= 40 and 10.5 or 7 -- yards a second: mounted from 40, running before
        if a.map ~= inst then return 11, nil end -- boat/zeppelin to the other continent, and on from the dock
        local d = math.sqrt((a.x - px) ^ 2 + (a.y - py) ^ 2)
        return d * 1.3 / speed / 60, d -- roads and terrain: ~30% longer than a straight line
    end

    -- How strong you are, gear included: the level your equipped gear suits (item level by quality,
    -- the main-hand weapon counting double), blended with your character level (40/60) into the level
    -- you effectively fight at - level 30 in level-10 gear fights like ~19, in good blues like ~34.
    -- Returns effective level, gear level, character level (cached until your gear changes).
    K.QUALITY = { [0] = 0.6, [1] = 0.8, [2] = 1.0, [3] = 1.15, [4] = 1.3, [5] = 1.4 }
    K.SLOTS = { 1, 3, 5, 6, 7, 8, 9, 10, 15, 16, 17, 18 } -- armour, back, weapons (no neck/rings/trinkets)
    function Drops.Power()
        local lvl = UnitLevel("player") or 1
        local c = Drops.powerCache
        if c and c.lvl == lvl then return c.eff, c.gear, lvl end
        if not GetInventoryItemLink then return lvl, nil, lvl end
        local sum, weight, missing = 0, 0, false
        local twoHand = false
        local mh = GetInventoryItemLink("player", 16)
        if mh and select(9, GetItemInfo(mh)) == "INVTYPE_2HWEAPON" then twoHand = true end
        for _, slot in ipairs(K.SLOTS) do
            if not (slot == 17 and twoHand) then
                local w = (slot == 16) and 2 or 1
                local link = GetInventoryItemLink("player", slot)
                if link then
                    local _, _, q, ilvl = GetItemInfo(link)
                    if ilvl then
                        sum, weight = sum + ilvl * (K.QUALITY[q or 2] or 1) * w, weight + w
                    else
                        missing = true -- not loaded yet: try again later
                    end
                elseif slot ~= 17 and slot ~= 18 then
                    weight = weight + w -- an empty armour slot or no weapon counts as nothing
                end
            end
        end
        if weight == 0 then return lvl, nil, lvl end
        local gear = max(1, sum / weight - 4)
        local eff = lvl * 0.4 + gear * 0.6
        eff = max(lvl - 12, min(lvl + 6, eff))
        if not missing then Drops.powerCache = { lvl = lvl, eff = eff, gear = gear } end
        return eff, gear, lvl
    end

    -- Easy / Medium / Hard for you (with your gear), and why
    function Drops.Difficulty(b, a)
        local eff, gear, charLvl = Drops.Power()
        local lvl = floor(eff + 0.5)
        local lo, hi, elite, total = 99, 0, 0, 0
        for _, m in ipairs(a and a.mix or { { npc = nil, n = 1 } }) do
            local mb = m.npc and Drops.Base(m.npc) or b
            if mb then
                total = total + m.n
                if m.n >= 2 or mb == b then lo, hi = min(lo, mb.lo), max(hi, mb.hi) end
                if mb.rank == 1 or mb.rank == 2 then elite = elite + m.n end
            end
        end
        if hi == 0 then lo, hi = b.lo, b.hi end
        local score = 0
        local why = {}
        local gap = hi - lvl
        local you = (gear and math.abs(lvl - charLvl) >= 2) and format("you fight like a %d with your gear", lvl) or format("you %d", lvl)
        if gap >= 4 then score = score + 3 why[#why + 1] = format("mobs up to %d, well above you (%s)", hi, you)
        elseif gap >= 2 then score = score + 2 why[#why + 1] = format("mobs up to %d (%s)", hi, you)
        elseif gap >= -2 then score = score + 1 why[#why + 1] = format("mobs %d-%d, your strength (%s)", lo, hi, you)
        else why[#why + 1] = format("mobs %d-%d, below you (%s)", lo, hi, you) end
        if total > 0 and elite / total >= 0.1 then score = score + 2 why[#why + 1] = "elites" end
        if a and a.d >= 5 and gap >= -5 then score = score + 1 why[#why + 1] = "packed tight (adds)" end
        -- (enemy territory isn't counted: PvP is optional everywhere on a PvE server)
        local grade = score >= 3 and "Hard" or (score >= 1 and "Medium" or "Easy")
        return grade, table.concat(why, ", ")
    end

    -- net gold per hour at a farm: your own record there when you've spent 15+ min inside it,
    -- else an estimate (value per kill x kills an hour - deaths x what they cost). Also the parts.
    function Drops.PerHour(npc, b, a, perKill)
        local fs = DB.farmStats and DB.farmStats[npc]
        if fs and (fs.inside or 0) >= 900 and (fs.pk or 0) > 0 then
            local earned = fs.pv - (fs.prealEst or 0) + (fs.preal or 0)
            local deathLoss = (fs.deaths or 0) * Drops.DeathCost()
            return (earned - deathLoss) / fs.inside * 3600, "yours"
        end
        local grade = Drops.Difficulty(b, a)
        local secs = K.KILLSECS[grade]
        -- your own pace there once known (fights and walking included), else fights plus walking
        if a then
            local pace, pn = Drops.Pace(a, npc)
            secs = pn >= 10 and pace or max(secs, pace)
        end
        local deaths = K.DEATHS[grade]
        local kills = 3600 / secs * (1 - deaths * 2 / 60) -- each death: ~2 minutes running back
        -- a camp gives at most one kill per spawn point per respawn (learned, else the database's, else ~6 min)
        local rs = Drops.Respawn(npc)
        if a and a.total then kills = min(kills, a.total * 3600 / max(60, rs or 360)) end
        return perKill * kills - deaths * Drops.DeathCost(), "estimate", kills, deaths
    end

    ------------------------------------------------------------------ your farms as one place
    -- When your ticked farms (and the camps joined to them) share ground, you kill whatever is there:
    -- more mobs close together than any one farm has. Their circles that overlap make one place (the one
    -- you're in, else the one with the most mobs); each mob type there counts once - the most any one
    -- circle holds of it (so overlapping circles don't count the same spawns twice).
    --   per kill: what a kill there brings on average, weighted by how many of each spawn
    --   kills/hour: your own pace for each kind there once known (their rates add up), else fights plus
    --     walking between the mobs of all of them; never faster than they all respawn together
    function Drops.Together()
        local act = Drops.ActiveList()
        if #act == 0 then return nil end
        -- each farm's main circle, and each joined camp's (what each farm's own row is worked out on)
        local areas, owner = {}, {}
        for _, F in ipairs(act) do
            for _, n in ipairs({ F, unpack(Drops.Links(F)) }) do
                local nb = Drops.Base(n)
                local a = nb and nb.best
                if a and a.map and a.x and not owner[a] then areas[#areas + 1] = a owner[a] = n end
            end
        end
        if #areas == 0 then return nil end
        -- places: circles that overlap (or nearly touch), chained
        local function near(a, b) return a.map == b.map and (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 <= ((a.r or 0) + (b.r or 0) + 30) ^ 2 end
        local places = {}
        for _, a in ipairs(areas) do
            local into
            for i = #places, 1, -1 do
                local pl = places[i]
                local hit = false
                for _, b in ipairs(pl) do if near(a, b) then hit = true break end end
                if hit then
                    if into then for _, b in ipairs(pl) do into[#into + 1] = b end table.remove(places, i)
                    else into = pl into[#into + 1] = a end
                end
            end
            if not into then places[#places + 1] = { a } end
        end
        local function Count(pl)
            local spawns, total = {}, 0
            for _, a in ipairs(pl) do
                local per = {}
                for _, m in ipairs(a.mix or { { npc = a.kinOf or owner[a], n = a.total or a.n or 0 } }) do per[m.npc] = (per[m.npc] or 0) + (m.n or 0) end
                for npc, n in pairs(per) do spawns[npc] = max(spawns[npc] or 0, n) end
            end
            -- everything that spawns there (as each farm's own row counts it), rares and elites aside
            for npc, n in pairs(spawns) do
                local mb = Drops.Base(npc)
                if mb and (mb.rank or 0) > 0 and not Drops.IsActive(npc) then spawns[npc] = nil else total = total + n end
            end
            return spawns, total
        end
        local px, py, _, inst = UnitPosition("player")
        if px and issecretvalue and issecretvalue(px) then px = nil end
        local pick, pickN, here
        for _, pl in ipairs(places) do
            local _, n = Count(pl)
            local inside = false
            if px then
                for _, a in ipairs(pl) do
                    if a.map == inst and (a.x - px) ^ 2 + (a.y - py) ^ 2 <= (a.r or 0) ^ 2 then inside = true break end
                end
            end
            if (inside and not here) or (inside == (here or false) and (not pickN or n > pickN)) then pick, pickN, here = pl, n, inside or here end
        end
        local spawns, S = Count(pick)
        if S <= 0 then return nil end
        -- where it is: the spawn-weighted middle, and a circle around all of it
        local cx, cy, wsum, R = 0, 0, 0, 0
        for _, a in ipairs(pick) do
            local w = a.total or a.n or 1
            cx, cy, wsum = cx + a.x * w, cy + a.y * w, wsum + w
        end
        cx, cy = cx / wsum, cy / wsum
        local cover = 0 -- the ground the circles cover (overlaps counted once at most... roughly: capped by the outline)
        for _, a in ipairs(pick) do
            R = max(R, math.sqrt((a.x - cx) ^ 2 + (a.y - cy) ^ 2) + (a.r or 0))
            cover = cover + math.pi * max(a.r or 30, 30) ^ 2
        end
        cover = min(cover, math.pi * R * R)
        local E = { map = pick[1].map, x = cx, y = cy, r = math.sqrt(cover / math.pi), total = S, n = S }
        -- what a kill brings there, and how fast all of them respawn
        local perKill, cap, mix = 0, 0, {}
        for npc, n in pairs(spawns) do
            local st = Drops.PerKill(npc)
            perKill = perKill + st * n / S
            local rs = Drops.Respawn(npc) or 360
            cap = cap + n * 3600 / max(60, rs)
            local mb = Drops.Base(npc)
            mix[#mix + 1] = { npc = npc, name = mb and mb.name or ("#" .. npc), n = n, each = st }
        end
        table.sort(mix, function(a, b) return a.n > b.n end)
        -- the pace: your own for each kind there (rates add up when you kill them all), else an estimate
        local rate, learnedN, seenKind = 0, 0, {}
        for npc in pairs(spawns) do
            local kind = Drops.KindOf(npc)
            if not seenKind[kind] then
                seenKind[kind] = true
                local lp, ln = Drops.LearnedPace(kind, E)
                if lp and ln >= 8 then rate, learnedN = rate + 1 / lp, learnedN + ln end
            end
        end
        local b0 = Drops.Base(act[1])
        local grade = Drops.Difficulty(b0, b0 and b0.best) or "Easy"
        local est = max(K.KILLSECS[grade] or 25, Drops.EstPace(E, nil))
        local secs = rate > 0 and max(1 / rate, (K.KILLSECS[grade] or 25) * 0.6) or est
        local deaths = K.DEATHS[grade] or 0
        local kills = min(3600 / secs * (1 - deaths * 2 / 60), cap)
        return { spawns = S, perKill = perKill, kills = kills, secs = 3600 / max(1, kills), cap = cap, learned = rate > 0, learnedN = learnedN,
            gph = kills * perKill - deaths * Drops.DeathCost(), mix = mix, here = here, grade = grade, farms = #act }
    end

    ------------------------------------------------------------------ respawn times, learned
    -- Each kill is noted (npc, time). A mob of that type the addon hasn't seen before (a new nameplate,
    -- target or mouseover - not a corpse) is a fresh spawn or one that wandered into view. The time from
    -- a kill to a fresh one of its kind piles up around the real respawn time, while wanderers arrive at
    -- any time; with enough of them the pile shows: DB.respawn[npc] = { b = { [15 s bucket] = n }, n }.
    function Drops.NoteKill(npc)
        Drops.kills = Drops.kills or {}
        local list = Drops.kills[npc]
        if not list then list = {} Drops.kills[npc] = list end
        -- time between your kills of this mob type (gaps over 10 min are breaks, not farming)
        local prev = list[#list]
        if prev then
            local gap = time() - 5 - prev
            if gap > 0 and gap <= 600 then
                DB.killGap = DB.killGap or {}
                local g = DB.killGap[npc] or { sum = 0, n = 0 }
                g.sum, g.n = g.sum + gap, g.n + 1
                if g.n > 200 then g.sum, g.n = g.sum / g.n * 100, 100 end -- weighted towards recent farming
                DB.killGap[npc] = g
            end
        end
        list[#list + 1] = time() - 5 -- looting comes a few seconds after the kill
        while #list > 40 do table.remove(list, 1) end
    end
    function Drops.SeeUnit(unit)
        local function Secret(v) return issecretvalue and issecretvalue(v) end
        if not (UnitExists and UnitExists(unit)) then return end
        local guid = UnitGUID(unit)
        if not guid or Secret(guid) then return end
        local npc = tonumber(guid:match("^Creature%-%d+%-%d+%-%d+%-%d+%-(%d+)%-"))
        if not npc then return end
        local dead = UnitIsDead and UnitIsDead(unit)
        if dead == nil or Secret(dead) or dead then return end
        Drops.seen = Drops.seen or {}
        local now = time()
        if Drops.seen[guid] then return end
        Drops.seen[guid] = now
        local kills = Drops.kills and Drops.kills[npc]
        if not kills or #kills == 0 then return end
        DB.respawn = DB.respawn or {}
        local r = DB.respawn[npc]
        if not r then r = { b = {}, n = 0 } DB.respawn[npc] = r end
        for _, kt in ipairs(kills) do
            local gap = now - kt
            if gap >= 20 and gap <= 3600 then
                local bk = floor(gap / 15)
                r.b[bk] = (r.b[bk] or 0) + 1
                r.n = r.n + 1
            end
        end
        -- forget old sightings now and then
        if (Drops.seenN or 0) > 3000 then
            for g, t in pairs(Drops.seen) do if now - t > 7200 then Drops.seen[g] = nil end end
            Drops.seenN = 0
        end
        Drops.seenN = (Drops.seenN or 0) + 1
    end
    -- the learned respawn time (seconds) and how many respawns back it, or nil while unclear
    function Drops.LearnedRespawn(npc)
        local r = DB.respawn and DB.respawn[npc]
        if not r or r.n < 20 then return nil end
        -- the busiest 3-bucket window (45 s) against the average
        local best, bestN, total, nb = nil, 0, 0, 0
        for bk, n in pairs(r.b) do total, nb = total + n, nb + 1 end
        for bk in pairs(r.b) do
            local w = (r.b[bk - 1] or 0) + (r.b[bk] or 0) + (r.b[bk + 1] or 0)
            if w > bestN then best, bestN = bk, w end
        end
        local avg = total / 240 * 3 -- 240 buckets in an hour
        if not best or bestN < 8 or bestN < avg * 2.5 then return nil end
        -- centre of mass of the window
        local sum, cnt = 0, 0
        for k = best - 1, best + 1 do local n = r.b[k] or 0 sum, cnt = sum + (k * 15 + 7.5) * n, cnt + n end
        return sum / cnt, bestN
    end
    -- respawn to use: learned, else the database's
    function Drops.Respawn(npc)
        local l, n = Drops.LearnedRespawn(npc)
        if l then return l, "learned", n end
        local b = Drops.Base(npc)
        if b and b.respawn and b.respawn > 0 then return b.respawn, "database" end
        return nil
    end

    -- deaths and repairs, to learn what dying really costs you (and deaths per farm)
    function Drops.OnDeath()
        DB.upkeep = DB.upkeep or { deaths = 0, spent = 0 }
        DB.upkeep.deaths = DB.upkeep.deaths + 1
        local farm = Drops.FarmTag()
        if farm then
            local fs = DB.farmStats[farm]
            fs.deaths = (fs.deaths or 0) + 1
            fs.ps.deaths = (fs.ps.deaths or 0) + 1
        end
    end
    local repairBefore -- the repair bill when the merchant window opened
    function Drops.OnMerchant() repairBefore = GetRepairAllCost and GetRepairAllCost() end
    function Drops.OnRepair(guild)
        if guild or not repairBefore or repairBefore <= 0 then return end
        DB.upkeep = DB.upkeep or { deaths = 0, spent = 0 }
        DB.upkeep.spent = DB.upkeep.spent + repairBefore
        -- the bill goes to the farms by the share of the wear they caused since your last repair
        local u = DB.upkeep
        local total = u.wear or 0
        if total > 0 then
            for _, w in ipairs(u.wearFarms or {}) do
                Drops.AddCost(w.npc, w.start, repairBefore * min(1, w.pts / total), "repairs")
            end
        end
        u.wear, u.wearFarms = 0, {}
        repairBefore = 0
        Drops.durLast = nil
    end

    ------------------------------------------------------------------ working costs of a farm
    -- what a session cost: repairs for the wear it caused, consumables used (food, drink, potions...)
    -- while a farm is selected - on the way there or inside. Taken off the session's and the farm's earnings.
    -- (npc, start) of the session a cost belongs to: the one you're in, else one still open, else
    -- the first active farm's next session (getting there costs too)
    function Drops.CostTarget()
        local farm, start = Drops.FarmTag()
        if farm then return farm, start end
        local act = Drops.ActiveList()
        for _, npc in ipairs(act) do
            local fs = DB.farmStats and DB.farmStats[npc]
            if fs and fs.ps and fs.ps.open then return npc, fs.ps.start end
        end
        return act[1], nil
    end
    -- what a farm session brought in, item by item: sess.got[id] = count
    function Drops.NoteGot(npc, start, id, n)
        local fs = npc and DB.farmStats and DB.farmStats[npc]
        if not fs or not start then return end
        local sess = (fs.ps and fs.ps.start == start) and fs.ps or nil
        if not sess then for _, h in ipairs(fs.hist or {}) do if h.start == start then sess = h end end end
        if not sess then return end
        sess.got = sess.got or {}
        sess.got[id] = max(0, (sess.got[id] or 0) + n)
        if sess.got[id] == 0 then sess.got[id] = nil end
    end

    -- The latest finished farm session not reported yet: npc, session
    function Drops.LastFinished()
        local bestNpc, best
        for npc, fs in pairs(DB.farmStats or {}) do
            local cands = {}
            if fs.ps and not fs.ps.open then cands[#cands + 1] = fs.ps end
            for _, h in ipairs(fs.hist or {}) do cands[#cands + 1] = h end
            for _, sess in ipairs(cands) do
                if sess.got and next(sess.got) and not sess.reported and (not best or (sess.last or 0) > (best.last or 0)) then
                    bestNpc, best = npc, sess
                end
            end
        end
        return bestNpc, best
    end

    -- The report: what the items you got are worth now (the farm's rules: what buyers pay), with recipes
    -- and greens or better apart as bonus income
    function Drops.FarmReport(npc, sess)
        local regular, bonus, rv, bv = {}, {}, 0, 0
        for id, n in pairs(sess.got or {}) do
            local each = Drops.UnitValue(id) or 0
            local classID = select(6, GetItemInfoInstant(id))
            local q = ItemQuality(id) or 1
            local row = { id = id, n = n, each = each, val = each * n }
            if classID == 9 then row.kind = "recipe" elseif q >= 2 then row.kind = q == 2 and "green" or (q == 3 and "blue" or "epic") end
            if row.kind then bonus[#bonus + 1] = row bv = bv + row.val else regular[#regular + 1] = row rv = rv + row.val end
        end
        table.sort(regular, function(a, b) return a.val > b.val end)
        table.sort(bonus, function(a, b) return a.val > b.val end)
        return { regular = regular, bonus = bonus, regularValue = rv, bonusValue = bv, cost = sess.cost or 0,
            costs = sess.costs, sold = sess.real or 0, soldQ = sess.realQ or 0, secs = sess.secs or 0, kills = sess.k or 0,
            money = sess.money or 0, last = sess.last, npc = npc, name = (Drops.Base(npc) or {}).name or "?" }
    end

    -- shown when you open the AH after a farm session ended
    function Drops.ShowReport()
        local npc, sess = Drops.LastFinished()
        if not npc or not AuctionHouseFrame then return end
        local r = Drops.FarmReport(npc, sess)
        local function Short(c)
            c = floor(c + 0.5)
            return c < 0 and ("|cffff8080-|r" .. Money(-c)) or Money(c)
        end
        local f = _G.ForeverPricesFarmReport
        if not f then
            f = CreateFrame("Frame", "ForeverPricesFarmReport", AuctionHouseFrame, "BasicFrameTemplateWithInset")
            f:SetSize(340, 200)
            f:SetPoint("TOPLEFT", Chart.dock or AuctionHouseFrame, "TOPRIGHT", 4, 0)
            f:SetFrameStrata("DIALOG")
            f:EnableMouse(true)
            f:SetMovable(true)
            f:RegisterForDrag("LeftButton")
            f:SetScript("OnDragStart", f.StartMoving)
            f:SetScript("OnDragStop", f.StopMovingOrSizing)
            f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            f.title:SetPoint("TOP", 0, -5)
            f.body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            f.body:SetPoint("TOPLEFT", 12, -30)
            f.body:SetWidth(316)
            f.body:SetJustifyH("LEFT")
            f.body:SetSpacing(2)
            if type(f.CloseButton) == "table" then
                f.CloseButton:SetScript("OnClick", function()
                    if f.sess then f.sess.reported = true end -- seen: not shown again
                    f:Hide()
                end)
            end
        end
        f.sess = sess
        local L = {}
        local function line(row)
            local tag = row.kind and (" |cff888888" .. row.kind .. "|r") or ""
            L[#L + 1] = format("  %s x%d%s  |cffffffff%s|r", ColorName(row.id), row.n, tag, Short(row.val))
        end
        L[#L + 1] = format("|cff888888%s inside, %d kills, ended %s ago|r", Duration(r.secs), r.kills, Duration(max(0, time() - (r.last or time()))))
        L[#L + 1] = " "
        L[#L + 1] = format("|cffffd100Items you got:|r %s", Short(r.regularValue))
        for i = 1, min(8, #r.regular) do line(r.regular[i]) end
        if #r.regular > 8 then L[#L + 1] = format("  |cff888888... and %d more|r", #r.regular - 8) end
        L[#L + 1] = " "
        if #r.bonus > 0 then
            L[#L + 1] = format("|cff1eff00Bonus - recipes and greens or better:|r %s", Short(r.bonusValue))
            for _, row in ipairs(r.bonus) do line(row) end
        else
            L[#L + 1] = "|cff888888Bonus: no recipes or greens this time.|r"
        end
        L[#L + 1] = " "
        if r.sold > 0 then L[#L + 1] = format("Already sold: %d for %s", r.soldQ, Short(r.sold)) end
        if r.cost > 0 then L[#L + 1] = format("Costs: |cffff8080%s|r%s", Short(r.cost), Drops.CostText(r.costs):gsub("^; ", " (") .. (r.costs and ")" or "")) end
        L[#L + 1] = format("|cffffd100Total:|r %s |cff888888(items %s + bonus %s%s)|r", Short(r.regularValue + r.bonusValue - r.cost),
            Short(r.regularValue), Short(r.bonusValue), r.cost > 0 and (" - costs " .. Short(r.cost)) or "")
        L[#L + 1] = "|cff888888Values: what buyers have been seen paying (after the AH cut), else a vendor.|r"
        f.title:SetText("Last farm: " .. r.name)
        f.body:SetText(table.concat(L, "\n"))
        f:SetHeight(50 + (f.body:GetStringHeight() or 150))
        f:Show()
    end

    function Drops.AddCost(npc, start, amount, kind)
        if not npc or not amount or amount <= 0 then return end
        DB.farmStats = DB.farmStats or {}
        local fs = DB.farmStats[npc]
        if not fs then fs = { v = 0, k = 0, secs = 0 } DB.farmStats[npc] = fs end
        local sess
        if start then
            if fs.ps and fs.ps.start == start then sess = fs.ps end
            if not sess then for _, h in ipairs(fs.hist or {}) do if h.start == start then sess = h end end end
        end
        if not sess then
            -- before the session started (travelling there): held for the next one
            fs.pendCost = fs.pendCost or {}
            fs.pendCost[kind] = (fs.pendCost[kind] or 0) + amount
            return
        end
        sess.cost = (sess.cost or 0) + amount
        sess.costs = sess.costs or {}
        sess.costs[kind] = (sess.costs[kind] or 0) + amount
        fs.pcost = (fs.pcost or 0) + amount
        fs.pcosts = fs.pcosts or {}
        fs.pcosts[kind] = (fs.pcosts[kind] or 0) + amount
    end

    -- durability points lost: all of it counts towards the next repair bill; what's lost with a farm
    -- selected is that farm's share
    function Drops.OnDurability(reset)
        if not GetInventoryItemDurability then return end
        local lost = 0
        for slot = 1, 19 do
            local cur, mx = GetInventoryItemDurability(slot)
            if cur and mx and mx > 0 then lost = lost + (mx - cur) end
        end
        local last = Drops.durLast
        Drops.durLast = lost
        DB.upkeep = DB.upkeep or { deaths = 0, spent = 0 }
        -- wear from before the addon could see it is nobody's farm's
        if not last and (DB.upkeep.wear or 0) < lost then DB.upkeep.wear = lost end
        if reset or not last or lost <= last then return end -- gear swapped, repaired, or first look
        local d = lost - last
        DB.upkeep = DB.upkeep or { deaths = 0, spent = 0 }
        local u = DB.upkeep
        u.wear = (u.wear or 0) + d
        if #Drops.ActiveList() == 0 then return end
        local npc, start = Drops.CostTarget()
        if not npc then return end
        u.wearFarms = u.wearFarms or {}
        local w = u.wearFarms[#u.wearFarms]
        if not (w and w.npc == npc and w.start == start) then
            w = { npc = npc, start = start, pts = 0 }
            u.wearFarms[#u.wearFarms + 1] = w
        end
        w.pts = w.pts + d
    end

    -- consumables used up (bag counts going down) while a farm is selected, away from vendors, mail,
    -- trading, the bank and the AH; things that open (clams) aren't a cost
    function Drops.OnBags()
        local C = C_Container
        if not (C and C.GetContainerNumSlots) then return end
        local now = {}
        for bag = 0, PriceHist.LastBag() do
            for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
                local info = C.GetContainerItemInfo(bag, slot)
                local id = info and info.itemID
                if id then
                    local classID = select(6, GetItemInfoInstant(id))
                    if classID == 0 and not Drops.Contents(id) then now[id] = (now[id] or 0) + (info.stackCount or 1) end
                end
            end
        end
        local before = Drops.bagsLast
        Drops.bagsLast = now
        if not before or #Drops.ActiveList() == 0 then return end
        local busy = false
        for _, f in ipairs({ MerchantFrame, MailFrame, TradeFrame, BankFrame, AuctionHouseFrame }) do
            if f and f:IsShown() then busy = true end
        end
        if busy or (Drops.busyUntil and GetTime() < Drops.busyUntil) then return end
        for id, n in pairs(before) do
            local used = n - (now[id] or 0)
            if used > 0 then
                local cost = CostOf(id, used, false)
                local each = cost and cost / used
                if not each then
                    local v = DB.vendor[id]
                    each = (v and v.p) or Drops.UnitValue(id) or 0
                end
                pcall(CostOf, id, used, true) -- they're gone from your records too
                local sub = select(7, GetItemInfoInstant(id))
                local npc, start = Drops.CostTarget()
                Drops.AddCost(npc, start, used * each, sub == 5 and "food & drink" or "consumables")
            end
        end
    end
    ------------------------------------------------------------------ farm list

    local function Build()
        local f = CreateFrame("Frame", "ForeverPricesFarm", UIParent, "BasicFrameTemplateWithInset")
        f:SetSize(980, 552) -- room for the notes under the last row
        f:SetPoint("CENTER")
        f:SetFrameStrata("MEDIUM") -- under the world map, so a clicked farm shows on top
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        tinsert(UISpecialFrames, "ForeverPricesFarm")
        local t = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        t:SetPoint("TOP", 0, -5)
        t:SetText("ForeverPrices - Best mobs to farm (steady value per kill at today's prices)")
        local function box(label, x, w, init)
            local l = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            l:SetPoint("TOPLEFT", x, -34)
            l:SetText(label)
            local b = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
            b:SetSize(w, 18)
            b:SetPoint("LEFT", l, "RIGHT", 8, 0)
            b:SetAutoFocus(false)
            b:SetText(init)
            b:SetScript("OnEnterPressed", function(self) self:ClearFocus() Drops.FarmRefresh() end)
            b:SetScript("OnEditFocusLost", function() Drops.FarmRefresh() end)
            return b
        end
        -- every level you can farm safely: 1 up to a few above yours (or the range you last typed in)
        local lvl = UnitLevel("player") or 1
        f.lo = box("Level", 14, 28, tostring(DB.settings.farmLo or 1))
        f.hi = box("to", 102, 28, tostring(DB.settings.farmHi or min(63, lvl + 3)))
        f.search = box("Mob or item", 170, 84, "")
        f.search:SetScript("OnTextChanged", function(self, user) if user then f.userSorted = nil Drops.FarmRefresh() end end)
        local function check(label, x, key, default)
            local c = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
            c:SetSize(22, 22)
            c:SetPoint("TOPLEFT", x, -30)
            local v = DB.settings[key]
            if v == nil then v = default end
            c:SetChecked(v)
            c:SetScript("OnClick", function(self) DB.settings[key] = self:GetChecked() and true or false Drops.FarmRefresh() end)
            local l = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            l:SetPoint("LEFT", c, "RIGHT", 0, 0)
            l:SetText(label)
            return c
        end
        f.elite = check("Elites & rares", 330, "farmElite", false)
        f.inst = check("Dungeons", 440, "farmInst", false)
        f.skin = check("+Skinning", 530, "farmSkin", false)
        -- only farms close to you (your ticked farms always show)
        f.near = check("Near me", 615, "farmNear", false)
        -- the AH section: today's winners (default) or only your favourites
        local fb = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        fb:SetSize(110, 20)
        fb:SetPoint("TOPRIGHT", -12, -30)
        local function paint() fb:SetText(DB.settings.farmFavMode and "|cffffd100* Favorites|r" or "Favorites") end
        paint()
        fb:SetScript("OnClick", function()
            DB.settings.farmFavMode = not DB.settings.farmFavMode or nil
            Drops.marketCache = nil
            paint()
            Drops.FarmRefresh()
        end)
        fb:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine(DB.settings.farmFavMode and "Showing your favourites" or "Showing today's winners")
            GameTooltip:AddLine("Click to switch the AH section at the top between the winners (biggest rises with sales behind them, last 24 hours) and only your favourites.", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        fb:SetScript("OnLeave", GameTooltip_Hide)
        f.favMode = fb
        DB.settings.farmMulti = nil -- ticks replaced 'Select several'
        local heads = { { "Mob", 32, "name" }, { "Lvl", 210, "level" }, { "Per kill", 255, "total" }, { "Best drop", 325, "best" },
            { "Spawns", 545, "spawns" }, { "20 kills", 600, "density" }, { "Diff", 670, "diff" }, { "Travel", 730, "travel" },
            { "Net /hour", 790, "gph" }, { "You", 870, "kills" }, { "Earned", 905, "earned" } }
        f.heads = {}
        for k, h in ipairs(heads) do
            -- click a column to sort by it, again to reverse
            local hb = CreateFrame("Button", nil, f)
            hb:SetSize(k == 1 and 172 or (k == 4 and 215 or ((k == 6 or k == 9 or k == 11) and 70 or 50)), 16)
            hb:SetPoint("TOPLEFT", h[2] - 2, -57)
            local fs = hb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            fs:SetPoint("LEFT", 2, 0)
            hb.fs, hb.label, hb.key = fs, h[1], h[3]
            local hl = hb:CreateTexture(nil, "HIGHLIGHT")
            hl:SetAllPoints()
            hl:SetColorTexture(1, 1, 1, 0.08)
            hb:SetScript("OnClick", function(self)
                f.userSorted = true
                if DB.settings.farmSort == self.key then
                    DB.settings.farmDesc = not DB.settings.farmDesc
                else
                    -- names and levels read best A-Z / low-high first, the rest highest first
                    DB.settings.farmSort = self.key
                    DB.settings.farmDesc = not (self.key == "name" or self.key == "level")
                end
                Drops.FarmSort()
            end)
            f.heads[k] = hb
        end
        f.rows = {}
        for i = 1, K.ROWS do
            local r = CreateFrame("Button", nil, f)
            r:SetSize(952, 22)
            r:RegisterForClicks("LeftButtonUp")
            r:SetScript("OnClick", function(self) if self.npc then Drops.ShowOnMap(self.npc, self.name) end end)
            r:SetPoint("TOPLEFT", 12, -74 - (i - 1) * 23)
            local hl = r:CreateTexture(nil, "HIGHLIGHT")
            hl:SetAllPoints()
            hl:SetColorTexture(1, 1, 1, 0.08)
            r.c = {}
            for k, h in ipairs(heads) do
                local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                fs:SetPoint("LEFT", h[2] - 12, 0)
                fs:SetJustifyH("LEFT")
                fs:SetWordWrap(false)
                fs:SetWidth(k == 1 and 172 or (k == 4 and 215 or ((k == 6 or k == 9 or k == 11) and 75 or (k >= 5 and 50 or 60))))
                r.c[k] = fs
            end
            -- ticked = one of your active farms; tick several to farm them together
            local tick = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate")
            tick:SetSize(20, 20)
            tick:SetPoint("LEFT", -2, 0)
            tick:SetScript("OnClick", function(self)
                if r.linkOf then
                    if not self:GetChecked() then Drops.Unlink(r.linkOf, r.npc) end
                elseif r.npc and not Drops.ToggleActive(r.npc, self:GetChecked() and true or false) then self:SetChecked(false) end
                Drops.FarmRefresh()
            end)
            tick:SetScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:AddLine(r.linkOf and "Untick: separate these camps from the farm" or (self:GetChecked() and "Untick: stop farming this" or "Tick: farm this (as well as your other ticked farms)"))
                GameTooltip:AddLine("Ticked farms get their circles, kill nodes and directions, and their loot counts.", 0.8, 0.8, 0.8, true)
                GameTooltip:Show()
            end)
            tick:SetScript("OnLeave", GameTooltip_Hide)
            r.tick = tick
            r:SetScript("OnEnter", function(self)
                if self.together then
                    local T = self.together
                    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                    GameTooltip:AddLine("Your farms as one place")
                    GameTooltip:AddLine(format("Where your ticked farms' circles meet, you kill what's there: %d mobs of %d kinds.", T.spawns, #T.mix), 1, 1, 1, true)
                    for i = 1, min(8, #T.mix) do
                        local m = T.mix[i]
                        GameTooltip:AddDoubleLine(format("  %s |cff888888x%d (%d%%)|r", m.name, m.n, floor(m.n / T.spawns * 100 + 0.5)), Short(m.each) .. " a kill", 1, 1, 1, 1, 1, 1)
                    end
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddDoubleLine("Per kill, on average:", Short(T.perKill), 1, 0.82, 0, 1, 1, 1)
                    GameTooltip:AddDoubleLine("Kills an hour:", format("~%d%s", floor(T.kills + 0.5), T.kills >= T.cap - 0.5 and " (as fast as they respawn)" or ""), 1, 0.82, 0, 1, 1, 1)
                    GameTooltip:AddDoubleLine("Net an hour:", Short(max(0, T.gph)), 1, 0.82, 0, 1, 1, 1)
                    GameTooltip:AddLine(T.learned and format("Pace: your own there (%d kills timed), all kinds together.", T.learnedN)
                        or "Pace: an estimate from how close together they stand - your own kills there take over as they add up.", 0.7, 0.7, 0.7, true)
                    GameTooltip:AddLine(format("At most ~%d kills an hour: every spawn there respawning once.", floor(T.cap + 0.5)), 0.7, 0.7, 0.7, true)
                    GameTooltip:Show()
                    return
                end
                if not self.npc then return end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                local b = Drops.Base(self.npc)
                local own = DB.loot and DB.loot[self.npc]
                GameTooltip:AddLine(b and b.name or (own and own.name) or ("#" .. self.npc))
                if self.linkOf then
                    local fb = Drops.Base(self.linkOf)
                    GameTooltip:AddLine(format("Part of your %s farm: its loot and time count in that farm's session. Untick to separate it.", fb and fb.name or "?"), 0.25, 1, 0.25, true)
                elseif self.habit then
                    GameTooltip:AddLine(format("You killed these in %d of the %d outings at your farms (%d%%) - tick to farm them too.",
                        self.habit.both, self.habit.n, floor(self.habit.p * 100 + 0.5)), 0.5, 0.8, 1, true)
                end
                if self.market then
                    GameTooltip:AddLine("On the AH (last 24 hours):", 0.25, 1, 0.25)
                    for i = 1, min(3, #self.market.items) do
                        local it = self.market.items[i]
                        local _, at = Drops.UnitValue(it.id)
                        GameTooltip:AddDoubleLine(format("  %s%s %s%%", it.fav and "|cffffd100*|r " or "", ColorName(it.id), it.p >= 0.1 and format("%.0f", it.p * 100) or format("%.1f", it.p * 100)),
                            format("counted at %s each (%s)%s", Short(it.each), (at == "Faction" or at == "Neutral") and (at .. " AH") or tostring(at),
                                (function()
                                    local mr = Drops.ValueMove(it.id)
                                    if not mr then return "" end
                                    local pc = (mr - 1) * 100
                                    return format(", |cff%s%s%%|r on a day ago", pc >= 0.5 and "40ff40" or (pc <= -0.5 and "ff6060" or "aaaaaa"),
                                        math.abs(pc) < 0.5 and "0" or format("%+.0f", pc))
                                end)()), 1, 1, 1, 0.8, 0.8, 0.8)
                        -- how easy: what you'd farm of it an hour, what that AH buys a day, what you could sell
                        if it.farmed then
                            local capped = it.sellable < it.farmed - 0.05
                            GameTooltip:AddLine(format("    |cff%s~%s an hour from it|r (%s a kill); the %s buys ~%s a day - %s",
                                capped and "ff9933" or "40ff40", it.farmed >= 10 and format("%d", floor(it.farmed + 0.5)) or format("%.1f", it.farmed),
                                it.p >= 1 and format("%.1f", it.p) or format("%.0f%%", it.p * 100), (it.kind == "Neutral" and "Neutral AH" or "Faction AH"),
                                it.perDay >= 10 and format("%d", floor(it.perDay + 0.5)) or format("%.1f", it.perDay),
                                capped and format("you'd sell ~%s an hour of it (a quarter of its sales over 2 hours)", it.sellable >= 10 and format("%d", floor(it.sellable + 0.5)) or format("%.1f", it.sellable))
                                    or "it all sells"), 0.8, 0.8, 0.8, true)
                        end
                        -- both AHs: the price move, what sold, and how much sells there a day
                        for _, kind in ipairs({ "Faction", "Neutral" }) do
                            local sold, before, nowP = Drops.Today(kind, it.id)
                            local rate = Flow.Text and Flow.Text(kind, it.id)
                            local move
                            if sold and before then
                                if not nowP then move = format("%s -> |cffff8080sold out|r", Short(before))
                                elseif nowP == before then move = Short(nowP) .. " unchanged"
                                else
                                    local pct = (nowP / before - 1) * 100
                                    move = format("%s -> %s |cff%s(%+d%%)|r", Short(before), Short(nowP), pct > 0 and "40ff40" or "ff8080", floor(pct + (pct > 0 and 0.5 or -0.5)))
                                end
                                move = move .. format(", %d sold", sold)
                            else
                                move = "|cff888888not scanned in 24h|r"
                            end
                            GameTooltip:AddDoubleLine(format("    %s AH", kind), move .. (rate and ("; sells " .. rate) or "; |cff888888sales unknown|r"), 0.7, 0.7, 0.7, 1, 1, 1)
                        end
                    end
                end
                if b then
                    GameTooltip:AddLine(format("Level %d%s%s  -  %s", b.lo, b.hi > b.lo and ("-" .. b.hi) or "", K.RANK[b.rank] and (" " .. K.RANK[b.rank]) or "",
                        (b.where:find("i") and "dungeon/raid" or "") .. (b.where:find("k") and " Kalimdor" or "") .. (b.where:find("e") and " Eastern Kingdoms" or "")), 0.8, 0.8, 0.8)
                end
                if b and b.best and b.best.mix and #b.best.mix > 1 then
                    local st = Drops.AreaPerKill(b.best, self.npc)
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddDoubleLine("|cffffd100This farm (all mobs in it):|r", "~" .. Short(st) .. " per kill", 1, 1, 1, 1, 1, 1)
                    for _, m in ipairs(b.best.mix) do
                        local mb = Drops.Base(m.npc)
                        local mst = Drops.PerKill(m.npc)
                        GameTooltip:AddDoubleLine(format("  %s x%d", mb and mb.name or ("#" .. m.npc), m.n), Short(mst) .. " per kill", 0.9, 0.9, 0.9, 0.8, 0.8, 0.8)
                    end
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddLine(b.name .. " itself:", 0.6, 0.6, 0.6)
                end
                if b and b.best then
                    local grade, why = Drops.Difficulty(b, b.best)
                    local zone, stand = Drops.Territory(b.best)
                    local mins, yards = Drops.Travel(b.best)
                    local dcol = { Easy = { 0.25, 1, 0.25 }, Medium = { 1, 0.82, 0 }, Hard = { 1, 0.3, 0.25 } }
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddDoubleLine("Difficulty for you:", grade, 1, 0.82, 0, dcol[grade][1], dcol[grade][2], dcol[grade][3])
                    local eff, gear, charLvl = Drops.Power()
                    if gear then
                        GameTooltip:AddLine(format("  Your gear suits about level %d; with it you fight like a level %d (you're %d).", floor(gear + 0.5), floor(eff + 0.5), charLvl), 0.8, 0.8, 0.8, true)
                    end
                    GameTooltip:AddLine("  " .. why, 0.8, 0.8, 0.8, true)
                    GameTooltip:AddDoubleLine("Where:", format("%s (%s)", zone or "?", stand == "yours" and "your territory" or (stand == "enemy" and "enemy territory" or stand)), 1, 0.82, 0, 1, 1, 1)
                    if mins then
                        GameTooltip:AddDoubleLine("Getting there:", yards and format("~%d min (%d yd from you)", floor(mins + 0.5), floor(yards / 10) * 10)
                            or format("~%d min (other continent: boat/zeppelin)", floor(mins + 0.5)), 1, 0.82, 0, 1, 1, 1)
                    end
                    local st = Drops.AreaPerKill(b.best, self.npc)
                    local gph, src, kills, deaths = Drops.PerHour(self.npc, b, b.best, st)
                    if src == "yours" then
                        GameTooltip:AddDoubleLine("Net per hour:", Short(max(0, gph)) .. " |cff40ff40(your own record here)|r", 1, 0.82, 0, 1, 1, 1)
                    else
                        GameTooltip:AddDoubleLine("Net per hour (estimate):", Short(max(0, gph)), 1, 0.82, 0, 1, 1, 1)
                        GameTooltip:AddLine(format("  ~%d kills an hour; ~%.1f deaths an hour at %s each (repairs)%s", floor(kills + 0.5), deaths,
                            Short(Drops.DeathCost()), (DB.upkeep and (DB.upkeep.deaths or 0) >= 3) and ", from your own repairs" or ""), 0.8, 0.8, 0.8, true)
                    end
                end
                Drops.MobTooltip(GameTooltip, self.npc)
                local learned = Drops.Learned(self.npc)
                if #learned > 0 then
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddLine("Also found (from your kills and nearby spawns):", 1, 0.82, 0)
                    local what = { expand = "farm circle expanded", ring = "outer circle", new = "new spot" }
                    for _, F in ipairs(learned) do
                        local grade, col = Drops.Grade(F)
                        GameTooltip:AddDoubleLine(format("  %s %d yd away", F.src == "kills" and format("%d kills", F.n) or format("%d spawns", F.total), floor(max(0, F.gap) + 0.5)),
                            format("%s density - %s", grade, what[F.kind]), 0.8, 0.8, 0.8, col[1], col[2], col[3])
                    end
                end
                if b and #b.areas > 0 then
                    GameTooltip:AddLine(" ")
                    for i, a in ipairs(b.areas) do
                        local grade, col = Drops.Grade(a)
                        GameTooltip:AddDoubleLine(format("  Area %d%s", i, a == b.best and " (best)" or ""),
                            format("%d mobs (%d %s), %s density", a.total, a.n, b.name, grade), 0.8, 0.8, 0.8, col[1], col[2], col[3])
                    end
                    GameTooltip:AddLine("Click: farm it and show it on the map. The tick box adds or removes it.", 0.4, 0.8, 1, true)
                end
                GameTooltip:Show()
            end)
            r:SetScript("OnLeave", GameTooltip_Hide)
            f.rows[i] = r
        end
        f.offset = 0
        f:EnableMouseWheel(true)
        f:SetScript("OnMouseWheel", function(self, delta)
            self.offset = max(0, min((#(self.disp or self.list or {}) - K.ROWS), self.offset - delta * 3))
            Drops.FarmDraw()
        end)
        local clear = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        clear:SetSize(80, 20)
        clear:SetPoint("BOTTOMRIGHT", -10, 6)
        clear:SetText("Clear map")
        clear:SetScript("OnClick", function() Drops.ClearMarks() end)
        f.foot = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.foot:SetPoint("BOTTOMLEFT", 14, 10)
        f.foot:SetWidth(850)
        f.foot:SetJustifyH("LEFT")
        f:Hide()
        win = f
    end

    function Drops.FarmRefresh()
        if not win then return end
        local lo, hi = tonumber(win.lo:GetText()) or 1, tonumber(win.hi:GetText()) or 63
        -- remember a range you typed in; the default (1 to your level + 3) otherwise
        local lvl = UnitLevel("player") or 1
        DB.settings.farmLo = (lo ~= 1) and lo or nil
        DB.settings.farmHi = (hi ~= min(63, lvl + 3)) and hi or nil
        local q = strtrim(win.search:GetText() or ""):lower()
        local elite, inst, skin = win.elite:GetChecked(), win.inst:GetChecked(), win.skin:GetChecked()
        local nearOnly = win.near:GetChecked()
        -- camps joined to your farms, and the outings where you killed your farms' mobs (for your habits)
        local actives = Drops.ActiveList()
        local linkedTo = {}
        for _, F in ipairs(actives) do for _, L in ipairs(Drops.Links(F)) do if not Drops.IsActive(L) then linkedTo[L] = F end end end
        local picks = Drops.MarketPicks()
        local outings = {}
        if #actives > 0 then
            for _, g in ipairs(Drops.Habits()) do
                for npc in pairs(g.m) do
                    local hit = false
                    for _, F in ipairs(actives) do if Drops.InCore(F, npc) then hit = true break end end
                    if hit then outings[#outings + 1] = g break end
                end
            end
        end
        local list = {}
        local ids = {}
        -- the search also finds items: mobs that drop an item whose name matches
        local itemHits
        if q ~= "" then
            itemHits = {}
            local names = ForeverPricesDropsDB and ForeverPricesDropsDB.n or {}
            for id, nm in pairs(names) do if nm:lower():find(q, 1, true) then itemHits[id] = true end end
            for id, nm in pairs(DB.names or {}) do if type(nm) == "string" and nm:lower():find(q, 1, true) then itemHits[id] = true end end
            if not next(itemHits) then itemHits = nil end
        end
        local hiddenByFilters = 0
        win.belowMin = 0
        for npc in pairs(ForeverPricesDropsDB and ForeverPricesDropsDB.m or {}) do ids[npc] = true end
        for npc in pairs(DB.loot or {}) do ids[npc] = true end
        for npc in pairs(ids) do
            local b = Drops.Base(npc)
            local own = DB.loot and DB.loot[npc]
            local name = b and b.name or (own and own.name) or ("#" .. npc)
            local mlo, mhi = b and b.lo or 0, b and b.hi or 0
            local ok = (not b) or (mhi >= lo and mlo <= hi)
            -- elites, rares and mobs with only a few spawns (named, one-offs) aren't farms unless asked for
            if ok and b and not elite and (b.rank > 0 or (b.spawns > 0 and b.spawns < 4 and not (own and own.n >= 5))) then ok = false end
            if ok and b and not inst and b.where == "i" then ok = false end
            local nameHit = q ~= "" and name:lower():find(q, 1, true)
            local matched -- the searched-for item, when this mob drops it
            if q ~= "" and not nameHit then
                if itemHits then
                    for _, x in ipairs((Drops.Of(npc))) do
                        if itemHits[x.id] and (not matched or x.p > matched.p) then matched = x end
                    end
                end
                if not matched then
                    ok = false
                elseif not ok then
                    hiddenByFilters = hiddenByFilters + 1
                end
            end
            if ok and not b and not (own and own.n >= 5) then ok = false end
            -- your ticked farms always show, whatever the filters
            local act = Drops.IsActive(npc)
            if act and b and b.best then ok = true end
            local linkOf = linkedTo[npc]
            if linkOf and b then ok = true end
            -- killed together with your farms' mobs in your outings
            local habit
            if ok and not act and not linkOf and #outings > 0 then
                local part = false
                for _, F in ipairs(actives) do if Drops.InCore(F, npc) then part = true break end end
                if not part then
                    local kind, both = Drops.KindOf(npc), 0
                    for _, g in ipairs(outings) do
                        for m in pairs(g.m) do if Drops.KindOf(m) == kind then both = both + 1 break end end
                    end
                    if both >= 3 and both / #outings >= K.HABIT_SHOW then habit = { p = both / #outings, both = both, n = #outings } end
                end
            end
            local near -- yards to the edge of its closest circle, when it's on your continent
            if ok and b and (nearOnly or act) then
                for _, ar in ipairs(b.areas or {}) do
                    local _, yd = Drops.Travel(ar)
                    if yd then
                        yd = max(0, yd - (ar.r or 0))
                        if not near or yd < near then near = yd end
                    end
                end
            end
            -- what the AH wants right now (shown wherever it is)
            local market = ok and not act and not linkOf and picks[npc] or nil
            local nearOk = not nearOnly or act or linkOf or (near and near <= K.NEAR)
            if ok and not nearOk and not habit and not market then ok = false end
            if ok then
                local _, _, _, sk, ownDrops, kills = Drops.PerKill(npc)
                -- the farm is the place: every mob type in its best area, weighted by how many spawn there
                local total, rare, drops = Drops.AreaPerKill(b and b.best, npc)
                if not b or not b.best then drops = ownDrops end
                if skin then total = total + sk end
                -- your minimum a flip counts for farms too, by 20 kills (the farm list's own unit): under it,
                -- a farm isn't suggested; your own farms, their camps and a search still show (marked)
                local minF = DB.settings.minFlip or 0
                local below = minF > 0 and total * 20 < minF
                if below and not (matched or act or linkOf) then
                    if total >= 1 then win.belowMin = (win.belowMin or 0) + 1 end
                elseif total >= 1 or matched or act or linkOf then
                    -- best drop: the most valuable steady one (a rare one only if there's nothing steady)
                    local best
                    for _, x in ipairs(drops) do
                        if x.steady and (not best or (x.val or 0) > (best.val or 0)) then best = x end
                    end
                    if not best then for _, x in ipairs(drops) do if not best or (x.val or 0) > (best.val or 0) then best = x end end end
                    if matched then
                        for _, x in ipairs(drops) do if x.id == matched.id then best = x end end
                    elseif market and not habit then
                        -- the drop the AH wants
                        for _, x in ipairs(drops) do if x.id == market.items[1].id then best = x end end
                    end
                    local fs = DB.farmStats and DB.farmStats[npc]
                    local diff = b and b.best and Drops.Difficulty(b, b.best) or nil
                    local travel = b and b.best and Drops.Travel(b.best) or nil
                    local gph, src = nil, nil
                    if b and b.best then gph, src = Drops.PerHour(npc, b, b.best, total) end
                    list[#list + 1] = { npc = npc, name = name, b = b, total = total, rare = rare, best = best, kills = kills, matched = matched,
                        active = act, near = near, linkOf = linkOf, habit = habit, nearOk = nearOk, market = market,
                        diff = diff, travel = travel, gph = gph, gphSrc = src, below = below,
                        earned = fs and ((fs.pv or 0) > 0 and (fs.pv - (fs.prealEst or 0) + (fs.preal or 0)) or fs.v) or 0, area = b and b.best }
                end
            end
        end
        -- one row per place: a mob whose best area is mostly another mob type's camp is shown under that
        -- one (the most common type there), unless that one isn't in the list (filters) or you searched for it
        -- a habit is a kind of mob: shown once, on the one of that kind you kill most in those outings
        local byKind = {}
        for _, x in ipairs(list) do
            if x.habit then
                local kills = 0
                for _, g in ipairs(outings) do kills = kills + (g.m[x.npc] or 0) end
                x.habitKills = kills
                local k = Drops.KindOf(x.npc)
                local cur = byKind[k]
                if not cur or kills > cur.habitKills or (kills == cur.habitKills and x.total > cur.total) then byKind[k] = x end
            end
        end
        -- the AH's picks: the best 8 (not already your farms or habits)
        local mk = {}
        for _, x in ipairs(list) do if x.market and not x.habit then mk[#mk + 1] = x end end
        table.sort(mk, function(a, b) return a.market.score > b.market.score end)
        -- winners are items: at most the 2 best farms for each, so the section shows several of them
        local perItem, kept = {}, 0
        for _, x in ipairs(mk) do
            local it = x.market.items[1] and x.market.items[1].id or 0
            perItem[it] = (perItem[it] or 0) + 1
            if perItem[it] > 2 or kept >= 8 then x.market = nil else kept = kept + 1 end
        end
        local trimmed = {}
        for _, x in ipairs(list) do
            if x.habit and byKind[Drops.KindOf(x.npc)] ~= x then x.habit = nil end
            if x.habit then x.market = nil end
            if x.habit or x.nearOk or x.market then trimmed[#trimmed + 1] = x end
        end
        list = trimmed
        local listed = {}
        for _, x in ipairs(list) do listed[x.npc] = x end
        local keep = {}
        for _, x in ipairs(list) do
            local a = x.area
            local top = a and a.mix and a.mix[1]
            local other = top and top.npc ~= x.npc and listed[top.npc]
            local same = other and other.area and other.area.map == a.map
                and (other.area.x - a.x) ^ 2 + (other.area.y - a.y) ^ 2 <= (max(a.r, other.area.r)) ^ 2
            if not same or x.matched or x.active or x.linkOf or x.habit or x.market then keep[#keep + 1] = x end
        end
        list = keep
        win.list = list
        win.hidden = hiddenByFilters
        win.itemSearch = itemHits ~= nil
        Drops.FarmSort()
    end

    local SORT = {
        name = function(x) return x.name:lower() end,
        level = function(x) return x.b and x.b.lo or 0 end,
        total = function(x) return x.total end,
        best = function(x) return x.best and x.best.val or 0 end,
        spawns = function(x) return x.area and x.area.total or (x.b and x.b.spawns or 0) end,
        kills = function(x) return x.kills or 0 end,
        match = function(x) return x.matched and x.matched.p or 0 end,
        earned = function(x) return x.earned or 0 end,
        diff = function(x) return ({ Easy = 1, Medium = 2, Hard = 3 })[x.diff or ""] or 4 end,
        travel = function(x) return x.travel or 999 end,
        gph = function(x) return x.gph or 0 end,
        -- density of the area to farm (few spawns count as low however close they stand)
        density = function(x) local a = x.b and x.b.best return a and -Drops.Pace(a, x.npc) or -9999 end, -- fastest 20 kills first
    }
    function Drops.FarmListDebug() return win and win.list, win and win.belowMin end -- (test harness)
    function Drops.FarmSort()
        if not win or not win.list then return end
        local key = SORT[DB.settings.farmSort] and DB.settings.farmSort or "total"
        local desc = DB.settings.farmDesc
        if desc == nil then desc = true end
        -- searching for an item: the mobs most likely to drop it first (until you pick a column)
        if win.itemSearch and not win.userSorted then key, desc = "match", true end
        local get = SORT[key]
        table.sort(win.list, function(a, b)
            if a.active ~= b.active then return a.active == true end -- your ticked farms on top
            local va, vb = get(a), get(b)
            if va == vb then return a.total > b.total end -- ties: the better farm first
            if desc then return va > vb end
            return va < vb
        end)
        for _, hb in ipairs(win.heads) do
            hb.fs:SetText(hb.key == key and (hb.label .. (desc and " v" or " ^")) or hb.label)
            hb.fs:SetTextColor(hb.key == key and 1 or 1, hb.key == key and 1 or 0.82, hb.key == key and 1 or 0)
        end
        win.offset = 0
        Drops.FarmDraw()
    end

    function Drops.FarmDraw()
        -- your ticked farms under one header, the rest under 'Suggested farms'
        -- (joined camps under their farm; the farms you usually kill alongside yours next)
        local list, nAct, nLink = {}, 0, 0
        local src = win.list or {}
        for _, x in ipairs(src) do
            if x.active then nAct = nAct + 1 elseif x.linkOf then nLink = nLink + 1 end
        end
        if nAct > 0 then
            list[1] = { header = format("Your farms (%d)%s", nAct, nLink > 0 and format(" - with %d joined camp%s", nLink, nLink == 1 and "" or "s") or "") }
            for _, x in ipairs(src) do
                if x.active then
                    list[#list + 1] = x
                    for _, y in ipairs(src) do if y.linkOf == x.npc then list[#list + 1] = y end end
                end
            end
        end
        -- all of them together, when there's more than one kind of mob to it
        if nAct + nLink > 1 then
            local ok, T = pcall(Drops.Together)
            if ok and T and #T.mix > 1 then list[#list + 1] = { together = T } end
        end
        local habits = {}
        for _, x in ipairs(src) do if x.habit and not x.active and not x.linkOf then habits[#habits + 1] = x end end
        if #habits > 0 then
            table.sort(habits, function(a, b) return a.habit.p > b.habit.p end)
            list[#list + 1] = { header = "Usually farmed with yours (from your own kills)" }
            for _, x in ipairs(habits) do list[#list + 1] = x end
        end
        local wanted = {}
        for _, x in ipairs(src) do if x.market and not x.active and not x.linkOf and not x.habit then wanted[#wanted + 1] = x end end
        if #wanted > 0 then
            table.sort(wanted, function(a, b) return a.market.score > b.market.score end)
            list[#list + 1] = { header = DB.settings.farmFavMode and "Your favourites on the AH (sold or up in the last 24 hours)"
                or "Winners on the AH (biggest rises with sales behind them, last 24 hours)" }
            for _, x in ipairs(wanted) do list[#list + 1] = x end
        end
        local first = true
        for _, x in ipairs(src) do
            if not x.active and not x.linkOf and not x.habit and not x.market then
                if first then
                    first = false
                    list[#list + 1] = { header = win.near:GetChecked() and format("Suggested farms - within %d yd of you", K.NEAR) or "Suggested farms" }
                end
                list[#list + 1] = x
            end
        end
        win.disp = list
        for i = 1, K.ROWS do
            local r, x = win.rows[i], list[win.offset + i]
            r.together = nil
            if x and x.together then
                -- your farms as one place
                local T = x.together
                r.npc, r.name, r.linkOf, r.habit, r.market = nil, nil, nil, nil, nil
                r.together = T
                r.tick:Hide()
                for k = 1, #r.c do r.c[k]:SetText("") end
                r.c[1]:SetWidth(172)
                r.c[1]:SetText(format("|cffffd100= All together %s|r |cff888888(%d kinds)|r", T.here and "here" or "there", #T.mix))
                r.c[3]:SetText("|cffffd100" .. Short(T.perKill) .. "|r")
                r.c[4]:SetText(format("|cff888888~%d kills an hour|r", floor(T.kills + 0.5)))
                r.c[5]:SetText(tostring(T.spawns))
                r.c[6]:SetText(Drops.T20(T.secs * 20) .. (T.learned and "" or "|cff666666?|r"))
                r.c[9]:SetText("|cffffd100" .. Short(max(0, T.gph)) .. "|r")
                r:Show()
            elseif x and x.header then
                r.npc, r.name, r.linkOf, r.habit, r.market = nil, nil, nil, nil, nil
                r.tick:Hide()
                for k = 1, #r.c do r.c[k]:SetText("") end
                r.c[1]:SetWidth(500) -- a header runs across the columns
                r.c[1]:SetText("|cffffd100" .. x.header .. "|r")
                r:Show()
            elseif x then
                r.tick:Show()
                r.tick:ClearAllPoints()
                r.tick:SetPoint("LEFT", x.linkOf and 10 or -2, 0)
                r.c[1]:SetWidth(172)
                r.npc = x.npc
                local b = x.b
                local tag = (b and K.RANK[b.rank]) and (" |cffffd100(" .. K.RANK[b.rank] .. ")|r") or ""
                local others = x.area and x.area.mix and (#x.area.mix - 1) or 0
                r.linkOf, r.habit, r.market = x.linkOf, x.habit, (not x.habit and not x.active and not x.linkOf) and x.market or nil
                r.tick:SetChecked((x.active or x.linkOf) and true or false)
                r.c[1]:SetText((x.linkOf and "    |cff888888+|r " or "") .. ((x.active or x.linkOf) and "|cff40ff40" or "") .. x.name .. ((x.active or x.linkOf) and "|r" or "")
                    .. (x.habit and format(" |cff80ccff%d%%|r", floor(x.habit.p * 100 + 0.5)) or "")
                    .. (r.market and (r.market.items[1].fav and " |cffffd100*|r" or "") .. (r.market.items[1].pct >= 1 and format(" |cff40ff40+%d%%|r", floor(r.market.items[1].pct + 0.5)) or "") or "") .. tag .. (others > 0 and format(" |cff888888+%d|r", others) or ""))
                r.c[2]:SetText(b and (b.hi > b.lo and format("%d-%d", b.lo, b.hi) or tostring(b.lo)) or "?")
                r.c[3]:SetText((x.below and "|cffff9933" or "") .. Short(x.total) .. (x.below and "|r" or "") .. (x.rare >= x.total * 0.25 and x.rare >= 1 and " |cff666666+r|r" or ""))
                r.c[4]:SetText(x.best and format("%s |cff888888%s%%|r", ColorName(x.best.id), x.best.p >= 0.1 and format("%.0f", x.best.p * 100) or format("%.1f", x.best.p * 100)) or "")
                r.c[5]:SetText(x.area and tostring(x.area.total) or (b and b.spawns > 0 and tostring(b.spawns) or ""))
                local grade, col, t20, ln = Drops.Grade(b and b.best, x.npc)
                r.c[6]:SetText(grade and format("|cff%02x%02x%02x%s|r%s", col[1] * 255, col[2] * 255, col[3] * 255, Drops.T20(t20), ln >= 8 and "" or "|cff666666?|r") or "")
                local dcol = { Easy = "|cff40ff40", Medium = "|cffffd100", Hard = "|cffff5040" }
                r.c[7]:SetText(x.diff and (dcol[x.diff] .. x.diff .. "|r") or "")
                r.c[8]:SetText(x.travel and (x.travel < 1 and "here" or format("%d min", floor(x.travel + 0.5))) or "")
                r.c[9]:SetText(x.gph and ((x.gphSrc == "yours" and "|cff40ff40" or "") .. Short(max(0, x.gph)) .. (x.gphSrc == "yours" and "|r" or "")) or "")
                r.c[10]:SetText(x.kills > 0 and tostring(x.kills) or "")
                r.c[11]:SetText(x.earned >= 1 and Short(x.earned) or "")
                r.name = x.name
                r:Show()
            else
                r.npc = nil
                r:Hide()
            end
        end
        local note = (win.hidden or 0) > 0 and format("|cffffd100%d more drop it but are hidden by the level/elite/dungeon filters.|r ", win.hidden) or ""
        local nearNote = win.near:GetChecked() and format("|cffffd100Near me: farms within %d yd of you.|r ", K.NEAR) or ""
        if (DB.settings.minFlip or 0) > 0 then
            nearNote = nearNote .. format("|cffffd100Min %s per 20 kills (/fp minflip): %d farms under it left out; yours under it show their per kill in orange.|r ",
                Money(DB.settings.minFlip), win.belowMin or 0)
        end
        win.foot:SetText(nearNote .. note .. format("%d mobs. Ticked = your farms (on top; tick several to farm them together). 20 kills = how long 20 kills take there (your own pace once you've killed there; ? = still an estimate). Per kill = drops you get at least every ~20 kills, plus money (+r: notable rare drops on top). Earned = what you've looted there. Click a mob to see it on the map; click a column to sort. Values use today's prices (best AH after its cut, or vendor). Your own solo kills refine the chances (\"You\" = kills counted).", #(win.list or {})))
    end

    function Drops.Farm()
        if not ForeverPricesDropsDB then Print("Drop data isn't loaded - restart the game once (new addon file).") return end
        if not win then Build() end
        pcall(Drops.HookMap)
        if win:IsShown() then win:Hide() return end
        win:Show()
        Drops.FarmRefresh()
    end
    -- from the farm box by the minimap: your farms ticked on top, the farms around you below
    function Drops.FarmOpen(near)
        if not ForeverPricesDropsDB then return Drops.Farm() end
        if not win then Build() end
        if win:IsShown() then win:Hide() return end
        if near then DB.settings.farmNear = true win.near:SetChecked(true) end
        Drops.Farm()
    end

    function Drops.Setup()
        C_Timer.NewTicker(30, function() pcall(Drops.CheckIdle) end)
        local function onUnit(tt)
            if not tt.GetUnit then return end
            local _, unit = tt:GetUnit()
            local npc = Drops.NpcOf(unit)
            if npc then
                local friend = UnitIsFriend("player", unit)
                if not Secret(friend) and not friend then Drops.MobTooltip(tt, npc) end
            end
        end
        if TooltipDataProcessor and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Unit then
            TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Unit, function(tt) if tt == GameTooltip then pcall(onUnit, tt) end end)
        else
            GameTooltip:HookScript("OnTooltipSetUnit", function(tt) pcall(onUnit, tt) end)
        end
        local w = CreateFrame("Frame")
        w:RegisterEvent("LOOT_OPENED")
        w:RegisterEvent("LOOT_READY")
        w:RegisterEvent("PLAYER_DEAD")
        w:RegisterEvent("MERCHANT_SHOW")
        w:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
        w:RegisterEvent("PLAYER_LEVEL_UP")
        w:RegisterEvent("UPDATE_INVENTORY_DURABILITY")
        w:RegisterEvent("BAG_UPDATE_DELAYED")
        w:RegisterEvent("NAME_PLATE_UNIT_ADDED")
        w:RegisterEvent("PLAYER_TARGET_CHANGED")
        w:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
        w:SetScript("OnEvent", function(_, e, arg)
            if e == "NAME_PLATE_UNIT_ADDED" then pcall(Drops.SeeUnit, arg)
            elseif e == "PLAYER_TARGET_CHANGED" then pcall(Drops.SeeUnit, "target")
            elseif e == "UPDATE_MOUSEOVER_UNIT" then pcall(Drops.SeeUnit, "mouseover")
            elseif e == "UPDATE_INVENTORY_DURABILITY" then pcall(Drops.OnDurability)
            elseif e == "BAG_UPDATE_DELAYED" then pcall(Drops.OnBags)
            elseif e == "PLAYER_EQUIPMENT_CHANGED" or e == "PLAYER_LEVEL_UP" then Drops.powerCache = nil pcall(Drops.OnDurability, true)
            elseif e == "LOOT_READY" then
                -- fast loot: read the corpse for the drop records first, then take everything at once
                pcall(Drops.OnLoot)
                if arg and DB.settings.fastLoot ~= false then pcall(Drops.FastLoot) end
            elseif e == "LOOT_OPENED" then pcall(Drops.OnLoot)
            elseif e == "PLAYER_DEAD" then pcall(Drops.OnDeath)
            else pcall(Drops.OnMerchant) end
        end)
        if RepairAllItems then hooksecurefunc("RepairAllItems", function(guild) pcall(Drops.OnRepair, guild) end) end
        C_Timer.After(3, function() pcall(Drops.RestoreActive) end)
    end
end

----------------------------------------------------------------------
-- Bags: "Inventory value" in the bottom-left corner (what everything would fetch: the better of the
-- best AH after its cut and a vendor), and a soft outline per item:
--   green: sells for more than you paid (or, with nothing paid on record, is worth more on the AH than
--          at a vendor);  red: would sell for less than you paid. No outline: vendor value only, bound.
----------------------------------------------------------------------
do
    local GREEN, RED, YELLOW = { 0.25, 1, 0.25 }, { 1, 0.2, 0.2 }, { 1, 0.85, 0.1 }
    local valueCache, cacheGen = {}, 0
    local labels = {}

    local function ItemInfo(bag, slot)
        if C_Container and C_Container.GetContainerItemInfo then
            local i = C_Container.GetContainerItemInfo(bag, slot)
            if i then return i.itemID, i.stackCount or 1, i.isBound, i.hasNoValue, i.quality end
        elseif GetContainerItemInfo then
            local _, count, _, quality, _, _, link, _, noValue, id = GetContainerItemInfo(bag, slot)
            return id or (link and tonumber(link:match("item:(%d+)"))), count or 1, nil, noValue, quality
        end
    end
    local function NumSlots(bag)
        if C_Container and C_Container.GetContainerNumSlots then return C_Container.GetContainerNumSlots(bag) or 0 end
        return GetContainerNumSlots and GetContainerNumSlots(bag) or 0
    end

    -- per unit: what it fetches (best of AH after the cut and vendor), where, what you paid on average
    local function Value(id)
        local c = valueCache[id]
        if c then return c end
        local vendor = VendorSellPrice(id) or 0
        local where, ah = PriceHist.BestSell(id)
        ah = ah or 0
        local unit, at = vendor, "vendor"
        if ah > vendor then unit, at = ah, where end
        -- clams and the like: worth what's inside when that's more
        local opened, locked = Drops and Drops.OpenValue and Drops.OpenValue(id)
        if opened and opened > unit and Drops.CanOpen(locked) then unit, at = opened, "open" end
        local paid
        if CostOf then
            local cost, covered = CostOf(id, 1e9)
            if cost and covered and covered > 0 then paid = cost / covered end
        end
        -- what it's worth counting on (the farm's rules: what buyers have been seen paying, else at most
        -- 3x vendor) - the listing price above is only what sellers ask
        local proven, provenAt = unit, at
        if Drops and Drops.UnitValue then proven, provenAt = Drops.UnitValue(id) proven = proven or 0 end
        c = { unit = unit, at = at, ah = ah, vendor = vendor, paid = paid, proven = proven, provenAt = provenAt }
        valueCache[id] = c
        return c
    end

    -- green / red / yellow (sell to a vendor) / nil for one stack
    local function Verdict(id, count, bound, quality, noValue)
        local v = Value(id)
        if noValue or v.vendor <= 0 then
            if bound then return nil end
        elseif quality == 0 then
            return YELLOW -- gray: junk, vendor it
        end
        if bound then return nil end
        -- seen on an AH, but a vendor pays about as much (the AH under 25% more after cut and deposits)
        local vendorIt = v.vendor > 0 and v.at ~= "open" and PriceHist.AHWorth(id, v.ah) == false
            and (Entry("Faction", id) or Entry("Neutral", id))
        if v.paid then
            local carry = Acq and Acq.CarryFor and Acq.CarryFor(id, count) or 0 -- deposits lost on reposts
            local each = v.unit - carry / max(1, count)
            if each < v.paid * 0.98 then return RED end
            if vendorIt then return YELLOW end
            if each > v.paid * 1.02 then return GREEN end
            return nil
        end
        if vendorIt then return YELLOW end
        if v.at ~= "vendor" and PriceHist.AHWorth(id, v.ah) ~= false then return GREEN end
        return nil
    end

    local function Outline(button, color)
        local t = button.fpOutline
        if not color then
            if t then t:Hide() end
            return
        end
        if not t then
            t = button:CreateTexture(nil, "OVERLAY", nil, 7)
            t:SetTexture("Interface\\Buttons\\UI-ActionButton-Border")
            t:SetBlendMode("ADD")
            t:SetPoint("CENTER")
            button.fpOutline = t
        end
        local w = (button:GetWidth() or 37)
        t:SetSize(w * 1.75, w * 1.75)
        t:SetVertexColor(color[1], color[2], color[3], 0.55)
        t.fpColor = (color == GREEN) and "green" or (color == YELLOW and "yellow" or "red")
        t:Show()
    end

    local function Buttons(frame)
        local out = {}
        if frame.EnumerateValidItems then
            for _, b in frame:EnumerateValidItems() do out[#out + 1] = b end
        elseif frame.GetName and frame:GetName() then
            local name = frame:GetName()
            for i = 1, 40 do
                local b = _G[name .. "Item" .. i]
                if b then out[#out + 1] = b end
            end
        end
        return out
    end
    local function BagSlotOf(b)
        local bag = b.GetBagID and b:GetBagID() or (b.GetParent and b:GetParent() and b:GetParent():GetID())
        return bag, b:GetID()
    end

    -- the whole inventory (backpack + bags): value and profit over what you paid
    function BagValue.Total()
        local total, profit, paidUnits, rows, listed = 0, 0, 0, {}, 0
        local byId = {}
        for bag = 0, 5 do
            for slot = 1, NumSlots(bag) do
                local id, count, bound, noValue = ItemInfo(bag, slot)
                if id and not noValue then
                    local x = byId[id]
                    if not x then x = { id = id, count = 0, bound = bound } byId[id] = x end
                    x.count = x.count + (count or 1)
                end
            end
        end
        for id, x in pairs(byId) do
            local v = Value(id)
            local unit = x.bound and v.vendor or v.proven
            local val = unit * x.count
            total = total + val
            listed = listed + (x.bound and v.vendor or max(v.unit, v.proven)) * x.count
            local p
            if v.paid and not x.bound then
                local cost, covered = CostOf(id, x.count)
                if cost and covered then
                    local carry = Acq and Acq.CarryFor and Acq.CarryFor(id, x.count) or 0
                    p = unit * covered - cost - carry
                    profit, paidUnits = profit + p, paidUnits + covered
                end
            end
            rows[#rows + 1] = { id = id, count = x.count, val = val, at = x.bound and "vendor" or v.provenAt, profit = p,
                listedVal = (not x.bound and v.unit > v.proven * 1.1) and v.unit * x.count or nil }
        end
        table.sort(rows, function(a, b) return a.val > b.val end)
        return total, profit, paidUnits, rows, listed
    end

    local function Label(frame)
        local fs = labels[frame]
        if not fs then
            local holder = CreateFrame("Frame", nil, frame)
            holder:SetSize(10, 16)
            holder:SetFrameLevel((frame:GetFrameLevel() or 1) + 5)
            fs = holder:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetPoint("LEFT", holder, "LEFT", 0, 0)
            fs.holder = holder
            holder:EnableMouse(true)
            holder:SetScript("OnEnter", function(self)
                local total, profit, paidUnits, rows, listed = BagValue.Total()
                GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
                GameTooltip:AddLine("Inventory value")
                GameTooltip:AddLine("What your bags are worth counting on - the same rules as farm earnings: what buyers have been seen paying on the AH (after its cut), else at most 3x the vendor price; a vendor when it pays more; bound items at vendor.", 1, 1, 1, true)
                if listed > total * 1.05 then
                    GameTooltip:AddLine(format("At the AH listing prices it would be %s - but that's only what sellers ask; for some of it no buyer has been seen.", Money(floor(listed + 0.5))), 0.6, 0.6, 0.6, true)
                end
                GameTooltip:AddLine(" ")
                for i = 1, min(12, #rows) do
                    local r = rows[i]
                    local where = r.at == "vendor" and "vendor" or (r.at == "open" and "if opened" or LABEL[r.at] or r.at)
                    if r.at == "thin" then where = "no AH buyers seen yet" end
                    GameTooltip:AddDoubleLine(format("%s x%d |cff888888(%s)|r", ColorName(r.id), r.count, where),
                        Money(floor(r.val + 0.5)) .. (r.listedVal and format(" |cff666666(listed %s)|r", Money(floor(r.listedVal + 0.5))) or "") .. (r.profit and format("  %s%s|r", r.profit >= 0 and "|cff40ff40+" or "|cffff4040-", Money(floor(math.abs(r.profit) + 0.5))) or ""),
                        1, 1, 1, 1, 1, 1)
                end
                if #rows > 12 then GameTooltip:AddLine(format("... and %d more", #rows - 12), 0.6, 0.6, 0.6) end
                if paidUnits > 0 then
                    GameTooltip:AddLine(" ")
                    GameTooltip:AddDoubleLine("Profit over what you paid:", (profit >= 0 and "|cff40ff40+" or "|cffff4040-") .. Money(floor(math.abs(profit) + 0.5)) .. "|r", 1, 0.82, 0, 1, 1, 1)
                end
                GameTooltip:AddLine(" ")
                local gold = BagValue.GoldTooltip(GameTooltip)
                GameTooltip:AddDoubleLine("Gold + this inventory:", Money(floor(gold + total + 0.5)), 1, 0.82, 0, 1, 1, 1)
                GameTooltip:AddLine(" ")
                GameTooltip:AddLine("Outlines: green = sells for more than you paid (or is worth more on the AH than at a vendor), red = would sell at a loss, yellow = sell it to a vendor (gray junk, or a vendor pays about what the AH would - the AH under 25% more after its cut and deposits).", 0.6, 0.6, 0.6, true)
                GameTooltip:Show()
            end)
            holder:SetScript("OnLeave", GameTooltip_Hide)
            labels[frame] = fs
        end
        -- bottom-left corner, level with the money on the right
        local mf = frame.MoneyFrame or (frame.GetName and frame:GetName() and _G[frame:GetName() .. "MoneyFrame"])
        local y = 10
        if type(mf) == "table" and mf.GetBottom and mf:GetBottom() and frame:GetBottom() then
            y = (mf:GetBottom() + mf:GetTop()) / 2 - frame:GetBottom() - 8
        end
        fs.holder:ClearAllPoints()
        fs.holder:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 12, y)
        -- room up to the money (and currencies) on the right, so the line never runs into them
        local room = (frame.GetWidth and frame:GetWidth() or 300) - 24
        if type(mf) == "table" and mf.GetLeft and mf:GetLeft() and frame:GetLeft() then
            room = mf:GetLeft() - frame:GetLeft() - 12 - 8
            -- a money frame wider than its coins: measure from where its text starts
            if mf.GetNumChildren and mf:GetNumChildren() > 0 then
                local l
                for _, ch in ipairs({ mf:GetChildren() }) do
                    if ch.IsShown and ch:IsShown() and ch.GetLeft and ch:GetLeft() and ch.GetWidth and (ch:GetWidth() or 0) > 1 then
                        l = l and min(l, ch:GetLeft()) or ch:GetLeft()
                    end
                end
                if l then room = max(room, l - frame:GetLeft() - 12 - 8) end
            end
        end
        fs.room = max(60, room)
        return fs
    end

    function BagValue.Refresh()
        if DB.settings.bagValue == false then
            for _, fs in pairs(labels) do fs.holder:Hide() end
            return
        end
        wipe(valueCache)
        local frames = {}
        if ContainerFrameCombinedBags and ContainerFrameCombinedBags:IsShown() then frames[#frames + 1] = ContainerFrameCombinedBags end
        for i = 1, 13 do
            local f = _G["ContainerFrame" .. i]
            if f and f:IsShown() then frames[#frames + 1] = f end
        end
        local total, profit, paidUnits
        for _, f in ipairs(frames) do
            for _, b in ipairs(Buttons(f)) do
                local bag, slot = BagSlotOf(b)
                local id, count, bound, noValue, quality
                if bag and slot then id, count, bound, noValue, quality = ItemInfo(bag, slot) end
                if id and quality == nil then quality = select(3, GetItemInfo(id)) end
                Outline(b, id and Verdict(id, count or 1, bound, quality, noValue) or nil)
            end
            -- the value line goes on the combined bag, or the backpack
            local isMain = (f == ContainerFrameCombinedBags) or (f.GetID and f:GetID() == 0 and not (ContainerFrameCombinedBags and ContainerFrameCombinedBags:IsShown()))
            if isMain then
                local listed, rowsUnused
                if not total then total, profit, paidUnits, rowsUnused, listed = BagValue.Total() end
                local fs = Label(f)
                -- the longest version that fits beside the money; the rest is in the hover
                local val = Money(floor(total + 0.5))
                local lst = (listed and listed > total * 1.05) and format(" |cff888888(listed %s)|r", Money(floor(listed + 0.5))) or ""
                local pr = paidUnits > 0 and format("  |cff888888(%s%s|r|cff888888 on bought)|r", profit >= 0 and "|cff40ff40+" or "|cffff4040-", Money(floor(math.abs(profit) + 0.5))) or ""
                local tries = { "|cffffd100Inventory value:|r " .. val .. lst .. pr, "|cffffd100Inventory value:|r " .. val .. lst,
                    "|cffffd100Inventory value:|r " .. val, "|cffffd100Value:|r " .. val, val }
                for i, t in ipairs(tries) do
                    fs:SetText(t)
                    if i == #tries or (fs:GetStringWidth() or 0) <= (fs.room or 9999) then break end
                end
                fs.holder:SetWidth(max(10, fs:GetStringWidth() or 10))
                fs.holder:Show()
            end
        end
        for f, fs in pairs(labels) do if not f:IsShown() then fs.holder:Hide() end end
    end

    -- gold per character (this PC's and, through sync, the other PCs'): DB.gold[name] = { m, t, f }
    function BagValue.NoteGold()
        if not GetMoney then return end
        DB.gold = DB.gold or {}
        local fac = UnitFactionGroup and UnitFactionGroup("player")
        DB.gold[CharName()] = { m = GetMoney(), t = time(), f = fac }
        -- each character's gold over time (on every change; changes within a minute merged; a week kept),
        -- and where this session started
        local me, m, now = CharName(), GetMoney(), time()
        DB.goldLog = DB.goldLog or {}
        local log = DB.goldLog[me] or {}
        DB.goldLog[me] = log
        local last = log[#log]
        if not last or last.m ~= m then
            if last and now - last.t < 60 and BagValue.session and last.t > BagValue.session.t then
                last.m, last.t = m, now
            else
                log[#log + 1] = { t = now, m = m }
            end
        end
        while #log > 2 and log[2].t < now - 7 * 86400 do table.remove(log, 1) end
        if not BagValue.session then
            -- a /reload keeps the session that started at your login (saved per character)
            DB.goldSession = DB.goldSession or {}
            local saved = DB.goldSession[me]
            if BagValue.reloaded and saved and now - saved.t < 12 * 3600 then
                BagValue.session = { t = saved.t, m = saved.m, char = me }
            else
                BagValue.session = { t = now, m = m, char = me }
                DB.goldSession[me] = { t = now, m = m }
            end
        end
    end

    -- a character's gold at a moment (the last change before it); nil when the log starts later
    function BagValue.GoldAt(char, t)
        local at
        for _, x in ipairs(DB.goldLog and DB.goldLog[char] or {}) do
            if x.t <= t then at = x.m else break end
        end
        return at
    end

    -- /fp money: what you made this session and in the last 24 hours. Two views, because AH money
    -- reaches you by mail an hour later: your gold (what's in your bags) and your AH trades (by when
    -- they happened: sales after the cut, purchases, deposits lost on expired/cancelled auctions).
    function BagValue.MoneyReport()
        pcall(BagValue.NoteGold)
        local now, me = time(), CharName()
        local function signed(c) return (c >= 0 and "|cff40ff40+" or "|cffff6060-") .. "|r" .. Money(math.abs(floor(c + 0.5))) end
        local function trades(since, onlyMe)
            local r = { soldN = 0, soldNet = 0, pend = 0, boughtN = 0, spent = 0, lost = 0 }
            for _, e in ipairs(ledger and ledger.entries or {}) do
                if (e.t or 0) >= since and (not onlyMe or e.char == me) then
                    if e.kind == "sell" then
                        if e.total then r.soldN, r.soldNet = r.soldN + (e.qty or 1), r.soldNet + e.total - (e.cut or 0)
                        else r.pend = r.pend + 1 end
                    elseif e.kind == "buy" then
                        r.boughtN, r.spent = r.boughtN + (e.qty or 1), r.spent + (e.total or 0)
                    elseif e.kind == "expire" or e.kind == "cancel" then
                        r.lost = r.lost + (e.deposit or 0) + (e.fee or 0)
                    elseif e.kind == "postage" then
                        r.post = (r.post or 0) + (e.total or 0)
                    end
                end
            end
            r.post = r.post or 0
            r.net = r.soldNet - r.spent - r.lost - r.post
            return r
        end
        local function tradeLines(r)
            Print(format("  AH: %s  |cff888888(sold %d for %s after the cut%s, bought %d for %s, deposits lost %s%s)|r",
                signed(r.net), r.soldN, Money(floor(r.soldNet + 0.5)), r.pend > 0 and format(" + %d sale%s whose amount the mail will tell", r.pend, r.pend == 1 and "" or "s") or "",
                r.boughtN, Money(r.spent), Money(r.lost), r.post > 0 and (", postage to your characters " .. Money(r.post)) or ""))
        end
        Print("|cffffd100Money made|r")
        -- this session (this character, since you logged in)
        local S = BagValue.session
        if S and S.char == me then
            local mins = max(1, floor((now - S.t) / 60))
            Print(format("This session |cff888888(%s, %s)|r:", me:gsub("%-$", ""), mins >= 60 and format("%dh %02dm", mins / 60, mins % 60) or format("%dm", mins)))
            Print(format("  Gold: %s  |cff888888(%s now; loot, vendor, AH mail, repairs - everything)|r", signed(GetMoney() - S.m), Money(GetMoney())))
            tradeLines(trades(S.t, true))
            local hrs = (now - S.t) / 3600
            if hrs >= 0.25 then Print(format("  |cff888888That's %s an hour in gold.|r", signed((GetMoney() - S.m) / hrs))) end
        end
        -- the last 24 hours (every character)
        Print("Last 24 hours |cff888888(all your characters)|r:")
        local from, total, partial = now - 86400, 0, {}
        for char, g in pairs(DB.gold or {}) do
            if type(g) == "table" and g.m then
                local at = BagValue.GoldAt(char, from)
                if at then total = total + g.m - at
                else
                    local first = DB.goldLog and DB.goldLog[char] and DB.goldLog[char][1]
                    if first then total = total + g.m - first.m partial[#partial + 1] = char:gsub("%-$", "") end
                end
            end
        end
        Print(format("  Gold: %s%s", signed(total), #partial > 0 and format(" |cff888888(%s: only since the gold log started)|r", table.concat(partial, ", ")) or ""))
        tradeLines(trades(from, false))
        -- AH money still on its way
        local inc = 0
        for _, x in ipairs(ledger and ledger.incoming or {}) do inc = inc + (x.amount or 0) end
        if inc > 0 then Print(format("  |cff888888Not in your gold yet: %s from sales, in or on its way to your mailboxes.|r", Money(inc))) end
    end

    function BagValue.GoldTooltip(tt)
        local list, total = {}, 0
        for name, g in pairs(DB.gold or {}) do
            if type(g) == "table" and g.m then list[#list + 1] = { name = name, g = g } total = total + g.m end
        end
        table.sort(list, function(a, b) return a.g.m > b.g.m end)
        -- sale money in or on its way to each character's mailbox (counted in the total)
        local inc, incN, incOpen, incTotal, now = {}, {}, {}, 0, time()
        for _, x in ipairs(ledger and ledger.incoming or {}) do
            local c = x.char or "?"
            if x.amount then inc[c] = (inc[c] or 0) + x.amount incTotal = incTotal + x.amount
            else incOpen[c] = (incOpen[c] or 0) + 1 end
            incN[c] = (incN[c] or 0) + 1
        end
        tt:AddDoubleLine("Gold, all characters:", Money(total + incTotal), 1, 0.82, 0, 1, 1, 1)
        if incTotal > 0 then
            tt:AddDoubleLine("  |cff888888(in bags " .. Money(total) .. " + incoming " .. Money(incTotal) .. ")|r", " ", 1, 1, 1, 1, 1, 1)
        end
        for _, x in ipairs(list) do
            local col = x.g.f == "Alliance" and "|cff4a8fff" or (x.g.f == "Horde" and "|cffff4a4a" or "|cffffffff")
            tt:AddDoubleLine(format("  %s%s|r |cff666666(%s)|r", col, (x.name:gsub("%-$", "")), Ago(x.g.t)),
                Money(x.g.m) .. (inc[x.name] and inc[x.name] > 0 and (" |cff40ff40+" .. Money(inc[x.name]) .. "|r") or ""), 1, 1, 1, 1, 1, 1)
        end
        if next(incN) then
            tt:AddLine(" ")
            tt:AddDoubleLine("Incoming profits:", Money(incTotal), 0.25, 1, 0.25, 1, 1, 1)
            local chars = {}
            for c in pairs(incN) do chars[#chars + 1] = c end
            table.sort(chars, function(a, b) return (inc[a] or 0) > (inc[b] or 0) end)
            for _, c in ipairs(chars) do
                local inBox, onWay = 0, 0
                for _, x in ipairs(ledger.incoming) do
                    if (x.char or "?") == c then
                        if x.inMailbox or (x.arriveAt or now) <= now then inBox = inBox + 1 else onWay = onWay + 1 end
                    end
                end
                local where = (inBox > 0 and onWay > 0) and format("%d in the mailbox, %d on the way", inBox, onWay)
                    or (inBox > 0 and (inBox == 1 and "in the mailbox" or format("%d in the mailbox", inBox))
                    or (onWay == 1 and "on the way" or format("%d on the way", onWay)))
                tt:AddDoubleLine(format("  %s |cff888888(%s)|r", c:gsub("%-$", ""), where),
                    "+" .. Money(inc[c] or 0) .. ((incOpen[c] or 0) > 0 and format(" |cff888888+%d sale%s, amount with the mail|r", incOpen[c], incOpen[c] == 1 and "" or "s") or ""),
                    1, 1, 1, 0.25, 1, 0.25)
            end
        end
        return total + incTotal
    end

    -- Tidy bags after pickups: the game's own Clean Up Bags, a couple of seconds after the last thing
    -- came in, and only when nothing can be disturbed - not in combat, nothing on the cursor, no loot
    -- window, no vendor / mail / bank / AH / trade open, and the mouse not over your open bags (so items
    -- never move while you're clicking them). Otherwise it waits and tries again.
    function BagValue.WantSort()
        if DB.settings.autoSort == false or not (C_Container and C_Container.SortBags) then return end
        BagValue.sortDue = GetTime() + 2
        if BagValue.sortTicker then return end
        BagValue.sortTicker = C_Timer.NewTicker(1, function()
            local due = BagValue.sortDue
            if not due then
                BagValue.sortTicker:Cancel()
                BagValue.sortTicker = nil
                return
            end
            if GetTime() < due or not BagValue.SortSafe() then return end
            BagValue.sortDue = nil
            if GetTime() - (BagValue.lastSort or 0) < 5 then BagValue.sortDue = BagValue.lastSort + 5 return end
            BagValue.lastSort = GetTime()
            pcall(C_Container.SortBags)
        end)
    end
    function BagValue.SortSafe()
        if InCombatLockdown and InCombatLockdown() then return false end
        if CursorHasItem and CursorHasItem() then return false end
        if UnitCastingInfo and UnitCastingInfo("player") then return false end
        for _, fr in ipairs({ LootFrame, MerchantFrame, MailFrame, BankFrame, AuctionHouseFrame, TradeFrame, GuildBankFrame }) do
            if fr and fr:IsShown() then return false end
        end
        for _, name in ipairs({ "ContainerFrameCombinedBags", "ContainerFrame1", "ContainerFrame2", "ContainerFrame3", "ContainerFrame4", "ContainerFrame5" }) do
            local fr = _G[name]
            if fr and fr:IsShown() and fr:IsMouseOver() then return false end
        end
        return true
    end

    function BagValue.Setup()
        -- Gold is only read when the game really has it: a few seconds into the world, and whenever it
        -- changes. At login it isn't loaded yet and at logout it's already cleared - both read 0, and
        -- logging out used to overwrite every character's gold with 0.
        local gw = CreateFrame("Frame")
        gw:RegisterEvent("PLAYER_MONEY")
        gw:RegisterEvent("PLAYER_ENTERING_WORLD")
        gw:SetScript("OnEvent", function(_, e, initial, reloading)
            if e == "PLAYER_ENTERING_WORLD" then
                if reloading then BagValue.reloaded = true end -- /reload: the session goes on
                C_Timer.After(3, function() pcall(BagValue.NoteGold) end)
            else
                pcall(BagValue.NoteGold)
            end
        end)
        if IsLoggedIn and IsLoggedIn() then C_Timer.After(3, function() pcall(BagValue.NoteGold) end) end
        -- hovering the gold in the bags shows every character's gold
        local function hookMoney(mf)
            if type(mf) ~= "table" or mf.fpGoldHooked then return end
            mf.fpGoldHooked = true
            local function onEnter(self)
                GameTooltip:SetOwner(self, "ANCHOR_TOPRIGHT")
                BagValue.GoldTooltip(GameTooltip)
                GameTooltip:Show()
            end
            for _, b in ipairs({ mf, mf.GoldButton, mf.SilverButton, mf.CopperButton,
                    mf.GetName and mf:GetName() and _G[mf:GetName() .. "GoldButton"] or nil }) do
                if type(b) == "table" and b.HookScript then
                    if b.EnableMouse and b == mf then b:EnableMouse(true) end
                    b:HookScript("OnEnter", onEnter)
                    b:HookScript("OnLeave", GameTooltip_Hide)
                end
            end
        end
        if ContainerFrameCombinedBags then hookMoney(ContainerFrameCombinedBags.MoneyFrame) end
        hookMoney(_G.ContainerFrame1MoneyFrame)
        for i = 1, 13 do local f = _G["ContainerFrame" .. i] if f then hookMoney(f.MoneyFrame) end end
        local function hook(f)
            if f and not f.fpHooked then
                f.fpHooked = true
                f:HookScript("OnShow", function() C_Timer.After(0, function() pcall(BagValue.Refresh) end) end)
            end
        end
        hook(ContainerFrameCombinedBags)
        for i = 1, 13 do hook(_G["ContainerFrame" .. i]) end
        local w = CreateFrame("Frame")
        w:RegisterEvent("BAG_UPDATE_DELAYED")
        w:RegisterEvent("GET_ITEM_INFO_RECEIVED")
        local pending = false
        w:SetScript("OnEvent", function()
            if pending then return end
            pending = true
            C_Timer.After(0.3, function() pending = false pcall(BagValue.Refresh) end)
        end)
    end
end

----------------------------------------------------------------------
-- Undercut alerts: when a scan or a search shows a lower price than one of your auctions (on any
-- of your characters on this ruleset, on that AH), a chat line says so - once per new lower price.
----------------------------------------------------------------------
do
    local MAX_AGE = 49 * 3600 -- older postings have ended (sold or expired) even if no mail said so yet

    -- kind: AH; onlyID: check just that item (after a search), or nil for all (after a scan)
    function Undercut.Check(kind, onlyID)
        local led = DB.ledger
        if not led or not led.posts or DB.settings.undercutAlerts == false then return end
        local now = time()
        local mine = {} -- id -> { min = your lowest price, posts = {...} }
        for _, p in ipairs(led.posts) do
            if p.ah == kind and p.id and p.unit and (not onlyID or p.id == onlyID)
                and (p.qty or 1) > 0 and now - (p.t or 0) < MAX_AGE
                and PriceHist.SameRuleset(p.rs, p.char) then -- (another ruleset's AH is another market)
                local x = mine[p.id]
                if not x then x = { min = math.huge, posts = {} } mine[p.id] = x end
                x.min = min(x.min, floor(p.unit + 0.5))
                x.posts[#x.posts + 1] = p
            end
        end
        -- at the AH the game's list of your auctions is exact: only items you really still have up for
        -- sale (on this character) count
        if kind == currentAH and C_AuctionHouse.GetNumOwnedAuctions and (C_AuctionHouse.GetNumOwnedAuctions() or 0) > 0 then
            local soldStatus = Enum and Enum.AuctionStatus and Enum.AuctionStatus.Sold
            local active = {}
            for i = 1, C_AuctionHouse.GetNumOwnedAuctions() do
                local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
                local id = a and a.itemKey and a.itemKey.itemID
                if id and a.status ~= soldStatus and (not onlyID or id == onlyID) then active[id] = true end
            end
            local me = CharName()
            for id, x in pairs(mine) do
                local onThisChar = false
                for _, p in ipairs(x.posts) do if p.char == me then onThisChar = true end end
                if onThisChar then
                    if not active[id] then mine[id] = nil end -- not up for sale any more
                end
            end
        end
        local hits = {}
        local items = Market(kind).items
        for id, x in pairs(mine) do
            local e = items[id]
            local newest = 0
            for _, p in ipairs(x.posts) do newest = max(newest, p.t or 0) end
            -- a lower price than all of yours, seen after your newest posting of it
            if e and e.p and e.t and e.t >= newest and e.p < x.min then
                local alerted = math.huge
                for _, p in ipairs(x.posts) do if p.undercutAt then alerted = min(alerted, p.undercutAt) end end
                if e.p < alerted then
                    for _, p in ipairs(x.posts) do p.undercutAt = e.p end
                    hits[#hits + 1] = { id = id, now = e.p, mine = x.min }
                end
            end
        end
        if #hits == 0 then return end
        table.sort(hits, function(a, b) return (a.mine - a.now) * 1 > (b.mine - b.now) * 1 end)
        if #hits <= 5 then
            for _, h in ipairs(hits) do
                Print(format("|cffff8040Someone is selling|r %s |cffff8040cheaper than you|r on the %s: %s |cff888888(yours: %s)|r",
                    ColorName(h.id), LABEL[kind], Money(h.now), Money(h.mine)))
            end
        else
            local names = {}
            for i = 1, 6 do names[i] = ColorName(hits[i].id) end
            Print(format("|cffff8040Someone is selling %d of your items cheaper than you|r on the %s: %s ... (the Cancel undercut button lists them)", #hits, LABEL[kind], table.concat(names, ", ")))
        end
    end
end

----------------------------------------------------------------------
-- Cloud sync, in-game side. The companion program (companion\ folder) uploads this PC's saved data
-- to GitHub after each logout or /reload and puts the other PCs' latest data in Sync.lua, which the
-- game loads with the addon. Here it's merged into this PC's data when the addon loads:
--   prices, history, charts, sell speed: newest per item / every point from both PCs
--   trade log: both PCs' entries, no duplicates
--   per character (purchase records, postings, incoming gold, repost deposits): whichever PC played
--     that character last has the up-to-date state, so that one is taken as a whole
--   lifetime stats: each PC keeps its own; tooltips and /highscore show the sum (nothing counted twice)
----------------------------------------------------------------------
do
    local function copy(t)
        if type(t) ~= "table" then return t end
        local c = {}
        for k, v in pairs(t) do c[k] = copy(v) end
        return c
    end

    local function Fill(dst, src)
        for k, v in pairs(src or {}) do if dst[k] == nil then dst[k] = copy(v) end end
    end

    local function MergeMarket(L, R)
        L.items = L.items or {}
        for id, e in pairs(R.items or {}) do
            local l = L.items[id]
            if not l or (e.t or 0) > (l.t or 0) then L.items[id] = copy(e) end
        end
        if R.hist then
            L.hist = L.hist or {}
            for id, h in pairs(R.hist) do
                local l = L.hist[id]
                if not l then
                    L.hist[id] = copy(h)
                elseif (h.d or 0) > (l.d or 0) then
                    local n = copy(h)
                    n.e = n.e or l.e
                    n.n = max(n.n or 1, l.n or 1)
                    L.hist[id] = n
                elseif h.d == l.d and #(h.o or {}) > #(l.o or {}) then
                    l.o = copy(h.o) -- same day: the PC that saw it more often
                    l.e = l.e or h.e
                end
            end
        end
        if R.ser then
            L.ser = L.ser or {}
            for id, str in pairs(R.ser) do L.ser[id] = Series.MergeStr(L.ser[id], str) end
        end
        if R.vel then
            L.vel = L.vel or {}
            for id, v in pairs(R.vel) do
                local l = L.vel[id]
                if not l or (v.n or 0) > (l.n or 0) or ((v.n or 0) == (l.n or 0) and (v.t or 0) > (l.t or 0)) then L.vel[id] = copy(v) end
            end
        end
        if R.dep then
            L.dep = L.dep or {}
            for id, d in pairs(R.dep) do
                local l = L.dep[id]
                if not l or (d.t or 0) > (l.t or 0) then L.dep[id] = copy(d) end
            end
        end
        -- the two latest scans of either PC
        local ts, seen = {}, {}
        for _, t in ipairs({ L.scan or 0, L.prevScan or 0, R.scan or 0, R.prevScan or 0 }) do
            if t > 0 and not seen[t] then seen[t] = true ts[#ts + 1] = t end
        end
        table.sort(ts, function(a, b) return a > b end)
        if ts[1] then
            if ts[1] == R.scan then L.scanType = R.scanType end
            L.scan, L.prevScan = ts[1], ts[2]
        end
    end

    -- when a character was last active in that data (login/logout stamp or its newest log entry)
    local function LastActivity(db, c)
        local t = db.charSeen and db.charSeen[c] or 0
        local led = db.ledger
        for _, e in ipairs(led and led.entries or {}) do
            if e.char == c and (e.t or 0) > t then t = e.t end
        end
        return t
    end

    local function EntryKey(e)
        return format("%s|%s|%s|%s|%s|%s", e.kind or "", e.t or 0, e.id or e.name or "", e.qty or "", e.char or "", e.total or e.unit or "")
    end

    Sync.MergeMarket = MergeMarket

    local function MergeLedger(R)
        local RL = R.ledger
        if type(RL) ~= "table" then return end
        DB.ledger = DB.ledger or {}
        local L = DB.ledger
        L.entries, L.lots, L.posts, L.incoming, L.seenMail = L.entries or {}, L.lots or {}, L.posts or {}, L.incoming or {}, L.seenMail or {}
        -- trade log: union, oldest first, the newest 300
        local have = {}
        for _, e in ipairs(L.entries) do have[EntryKey(e)] = true end
        local added, fresh = 0, {}
        for _, e in ipairs(RL.entries or {}) do
            if not have[EntryKey(e)] then
                local c = copy(e)
                fresh[c] = true
                L.entries[#L.entries + 1] = c
            end
        end
        if next(fresh) then
            table.sort(L.entries, function(a, b) return (a.t or 0) < (b.t or 0) end)
            while #L.entries > 300 do table.remove(L.entries, 1) end
            for _, e in ipairs(L.entries) do if fresh[e] then added = added + 1 end end -- the ones that made it in
        end
        for k, v in pairs(RL.seenMail or {}) do
            if not L.seenMail[k] or (type(v) == "number" and type(L.seenMail[k]) == "number" and v > L.seenMail[k]) then L.seenMail[k] = v end
        end
        -- per character: the newer side wins as a whole
        local chars = {}
        local function note(c) if type(c) == "string" then chars[c] = true end end
        for _, db in ipairs({ DB, R }) do
            for c in pairs(db.charSeen or {}) do note(c) end
            local led = db.ledger or {}
            for _, list in pairs(led.lots or {}) do for _, lot in ipairs(list) do note(lot.char) end end
            for _, x in ipairs(led.posts or {}) do note(x.char) end
            for _, x in ipairs(led.incoming or {}) do note(x.char) end
            for c in pairs(led.carry or {}) do note(c) end
        end
        local took = {}
        for c in pairs(chars) do
            local rt, lt = LastActivity(R, c), LastActivity(DB, c)
            if rt > lt then
                took[#took + 1] = c
                for id, list in pairs(L.lots) do
                    for i = #list, 1, -1 do if list[i].char == c then table.remove(list, i) end end
                    if #list == 0 then L.lots[id] = nil end
                end
                for id, list in pairs(RL.lots or {}) do
                    for _, lot in ipairs(list) do
                        if lot.char == c then
                            L.lots[id] = L.lots[id] or {}
                            table.insert(L.lots[id], copy(lot))
                        end
                    end
                end
                for _, key in ipairs({ "posts", "incoming" }) do
                    local list = L[key]
                    for i = #list, 1, -1 do if list[i].char == c then table.remove(list, i) end end
                    for _, x in ipairs(RL[key] or {}) do if x.char == c then list[#list + 1] = copy(x) end end
                end
                L.carry = L.carry or {}
                L.carry[c] = copy(RL.carry and RL.carry[c])
                DB.mailHold = DB.mailHold or {}
                DB.mailHold[c] = copy(R.mailHold and R.mailHold[c])
                if R.lotsClaimed and R.lotsClaimed[c] then
                    DB.lotsClaimed = DB.lotsClaimed or {}
                    DB.lotsClaimed[c] = true
                end
                DB.charSeen = DB.charSeen or {}
                DB.charSeen[c] = rt
            end
        end
        for _, list in pairs(L.lots) do -- oldest purchase first, as everywhere else
            table.sort(list, function(a, b) return (a.t or 0) < (b.t or 0) end)
        end
        return added, took
    end

    function Sync.MergeDB(R, src, t, selfName)
        -- markets
        -- the realm name can be blank on one PC (not known yet when it saved) and set on the other
        local realKeys = {}
        for rn in pairs(DB.realms) do if rn ~= "" then realKeys[#realKeys + 1] = rn end end
        for rn0, rr in pairs(R.realms or {}) do
            local rn = rn0
            if rn == "" and not DB.realms[""] and #realKeys == 1 then rn = realKeys[1] end
            if rn ~= "" and not DB.realms[rn] and DB.realms[""] and not next(DB.realms, next(DB.realms)) then rn = "" end
            if type(rr) == "table" then
                DB.realms[rn] = DB.realms[rn] or {}
                if type(rr.scanClock) == "table" then
                    local c = DB.realms[rn].scanClock or {}
                    DB.realms[rn].scanClock = c
                    c.last = max(c.last or 0, tonumber(rr.scanClock.last) or 0)
                    c.ask = max(c.ask or 0, tonumber(rr.scanClock.ask) or 0)
                end
                for k, m in pairs(rr) do
                    if type(m) == "table" and type(m.items) == "table" then
                        DB.realms[rn][k] = DB.realms[rn][k] or { items = {} }
                        MergeMarket(DB.realms[rn][k], m)
                    end
                end
            end
        end
        DB.names, DB.quality, DB.sellp, DB.vendor = DB.names or {}, DB.quality or {}, DB.sellp or {}, DB.vendor or {}
        Fill(DB.names, R.names)
        Fill(DB.quality, R.quality)
        Fill(DB.sellp, R.sellp)
        DB.depRates = DB.depRates or {}
        Fill(DB.depRates, R.depRates)
        DB.myChars = DB.myChars or {}
        Fill(DB.myChars, R.myChars)
        for id, v in pairs(R.vendor or {}) do
            local l = DB.vendor[id]
            if not l or (type(v) == "table" and type(l) == "table" and (v.t or 0) > (l.t or 0)) then DB.vendor[id] = copy(v) end
        end
        -- your looting records per mob type: the bigger record (they grow from the same kills after a merge)
        if type(R.loot) == "table" then
            DB.loot = DB.loot or {}
            for npc, r in pairs(R.loot) do
                local l = DB.loot[npc]
                if type(r) == "table" and (not l or (r.n or 0) > (l.n or 0)) then DB.loot[npc] = copy(r) end
            end
        end
        -- what your farming earned per mob type: the bigger lifetime record
        if type(R.farmStats) == "table" then
            DB.farmStats = DB.farmStats or {}
            for npc, r in pairs(R.farmStats) do
                local l = DB.farmStats[npc]
                if type(r) == "table" and (not l or (r.k or 0) > (l.k or 0)) then DB.farmStats[npc] = copy(r) end
            end
        end
        -- where your kills were (for finding more farm spots): the longer record per mob type
        if type(R.spots) == "table" then
            DB.spots = DB.spots or {}
            for npc, str in pairs(R.spots) do
                if type(str) == "string" and #str > #(DB.spots[npc] or "") then DB.spots[npc] = str end
            end
        end
        -- the full-scan cooldown is per account: either PC's scan counts
        DB.lastReplicate = max(DB.lastReplicate or 0, R.lastReplicate or 0)
        DB.lastReplicateAsk = max(DB.lastReplicateAsk or 0, R.lastReplicateAsk or 0)
        -- each ruleset's own records into that ruleset's own (from an older version, where they weren't
        -- kept per ruleset: into the ones in use, as before)
        local O = PriceHist.Own
        local added, took = 0, {}
        local function acc(a, tk)
            added = added + (a or 0)
            for _, x in ipairs(tk or {}) do took[#took + 1] = x end
        end
        for rn, rr in pairs(R.realms or {}) do
            if rn ~= "" and type(rr) == "table" and type(rr.own) == "table" then
                if not DB.ownSplit then
                    local here = Housekeeping.RealmName()
                    O.Split(here ~= "" and here or rn)
                end
                local was = O.active
                O.Activate(rn)
                acc(Sync.MergeOwn(rr.own, src, t, selfName))
                if was then O.Activate(was) else O.StoreBack(true) end
            end
        end
        if R.ledger or R.gold or R.flipLog or R.mailTo or R.itemStats then acc(Sync.MergeOwn(R, src, t, selfName)) end
        DB.peerGen = (DB.peerGen or 0) + 1
        return added, took
    end

    -- one ruleset's own records from another PC (R: that ruleset's records there) into the ones in use
    function Sync.MergeOwn(R, src, t, selfName)
        DB.mailTo = DB.mailTo or {}
        Fill(DB.mailTo, R.mailTo)
        -- favourites: the newer change wins, removals included
        if type(R.favs) == "table" or type(R.favGone) == "table" then
            DB.favs, DB.favGone = DB.favs or {}, DB.favGone or {}
            for id, f in pairs(R.favs or {}) do
                local l, gone = DB.favs[id], DB.favGone[id]
                if type(f) == "table" and (f.t or 0) > (gone or 0) and (not l or (f.t or 0) > (l.t or 0)) then
                    DB.favs[id] = copy(f)
                    DB.favs[id].firedB, DB.favs[id].firedA = nil, nil
                    DB.favGone[id] = nil
                end
            end
            for id, gt in pairs(R.favGone or {}) do
                local l = DB.favs[id]
                if type(gt) == "number" and (not l or (l.t or 0) < gt) then
                    DB.favs[id] = nil
                    DB.favGone[id] = max(DB.favGone[id] or 0, gt)
                end
            end
        end
        -- gold per character: the newer record
        if type(R.gold) == "table" then
            DB.gold = DB.gold or {}
            for name, g in pairs(R.gold) do
                local l = DB.gold[name]
                if type(g) == "table" and (not l or (g.t or 0) > (l.t or 0)) then DB.gold[name] = copy(g) end
            end
        end
        -- your flips: every sale either PC recorded (the same sale on both: once)
        if type(R.flipLog) == "table" then
            DB.flipLog = DB.flipLog or {}
            local function key(x) return format("%s|%s|%s|%s|%s", tostring(x.t), tostring(x.id), tostring(x.ch), tostring(x.q), tostring(x.g)) end
            local have, added = {}, false
            for _, x in ipairs(DB.flipLog) do have[key(x)] = true end
            for _, x in ipairs(R.flipLog) do
                if type(x) == "table" and not have[key(x)] then
                    DB.flipLog[#DB.flipLog + 1] = copy(x)
                    have[key(x)] = true
                    added = true
                end
            end
            if added then table.sort(DB.flipLog, function(a, b) return (a.t or 0) < (b.t or 0) end) end
        end
        if type(R.flipOld) == "table" then
            DB.flipOld = DB.flipOld or {}
            for id, o in pairs(R.flipOld) do
                local l = DB.flipOld[id]
                if type(o) == "table" and (not l or (o.n or 0) > (l.n or 0)) then DB.flipOld[id] = copy(o) end
            end
        end
        if R.scanLog then
            DB.scanLog = DB.scanLog or {}
            local have = {}
            for _, e in ipairs(DB.scanLog) do have[(e.t or 0) .. (e.ah or "") .. (e.mode or "")] = true end
            for _, e in ipairs(R.scanLog) do
                if not have[(e.t or 0) .. (e.ah or "") .. (e.mode or "")] then
                    local c = copy(e)
                    c.pc = c.pc or src
                    table.insert(DB.scanLog, c)
                end
            end
            table.sort(DB.scanLog, function(a, b) return (a.t or 0) < (b.t or 0) end)
            while #DB.scanLog > 30 do table.remove(DB.scanLog, 1) end
        end
        local added, took = MergeLedger(R)
        -- lifetime stats: that PC's own, as a whole (plus third PCs it knows newer than we do)
        DB.peerStats = DB.peerStats or {}
        if type(R.itemStats) == "table" then DB.peerStats[src] = { stats = copy(R.itemStats), t = t } end
        for other, ps in pairs(R.peerStats or {}) do
            if other ~= src and other ~= selfName and type(ps) == "table"
                and (not DB.peerStats[other] or (ps.t or 0) > (DB.peerStats[other].t or 0)) then
                DB.peerStats[other] = copy(ps)
            end
        end
        return added or 0, took or {}
    end

    -- the region this game client is in ("EU", "US"...; nil if the game won't say)
    function Sync.Region()
        if GetCurrentRegionName then
            local ok, n = pcall(GetCurrentRegionName)
            if ok and type(n) == "string" and n ~= "" then return n end
        end
        if GetCurrentRegion then
            local ok, n = pcall(GetCurrentRegion)
            if ok and n then return tostring(n) end
        end
    end

    -- at load: merge what the companion delivered (only data newer than what was merged before)
    -- Only data of the same region: the companion sends every account's file from the other PC, and an
    -- EU account's prices, trades and characters must never end up in a US account (or the other way).
    -- Data without a region (an older version) isn't merged either.
    function Sync.Run()
        local remote = ForeverPricesRemote
        ForeverPricesRemote = nil -- frees the memory once merged
        Sync.self = type(ForeverPricesSelf) == "string" and ForeverPricesSelf or nil
        local here = Sync.Region()
        DB.region = DB.region or here
        if type(remote) ~= "table" then return end
        DB.syncSeen = DB.syncSeen or {}
        Sync.skipped = {}
        for _, r in ipairs(remote) do
            if type(r) == "table" and type(r.db) == "table" and r.src and r.src ~= Sync.self
                and (not here or r.db.region ~= here) then
                Sync.skipped[#Sync.skipped + 1] = { src = r.src, region = r.db.region }
            elseif type(r) == "table" and type(r.db) == "table" and r.src and r.src ~= Sync.self
                and (r.t or 0) > (DB.syncSeen[r.src] or 0) then
                local ok, added, took = pcall(Sync.MergeDB, r.db, r.src, r.t, Sync.self)
                if ok then
                    DB.syncSeen[r.src] = r.t
                    Sync.merged[#Sync.merged + 1] = { src = r.src, t = r.t, added = added, took = took }
                else
                    Sync.err = tostring(added)
                end
            end
        end
    end

    -- at login: what happened (merges, a new version from the updater)
    function Sync.Report()
        local here = Sync.Region()
        DB.region = DB.region or here
        -- this account's saved data played in another region: say so (it shouldn't happen - each
        -- Battle.net account has its own folder)
        if DB.region and here and DB.region ~= here then
            Print(format("|cffff8080Careful:|r this saved data was made in the %s region and you're playing in %s. Prices and trades of both would mix - each region should have its own WoW account folder.", DB.region, here))
        end
        for _, s2 in ipairs(Sync.skipped or {}) do
            Print(format("Sync: left out %s's data - it's from %s, not this region (%s).", s2.src, s2.region and ("the " .. s2.region .. " region") or "an unknown region", here or "?"))
        end
        for _, m in ipairs(Sync.merged) do
            Print(format("Synced with %s (its data from %s): %d trade log entries added%s.", m.src, Ago(m.t), m.added,
                #m.took > 0 and (", newer records for " .. table.concat(m.took, ", ")) or ""))
        end
        if Sync.err then Print("|cffff8080Sync: merging failed:|r " .. Sync.err) end
        local b = ForeverPricesBuild
        if type(b) == "table" and b.commit and DB.lastBuild ~= b.commit then
            if DB.lastBuild then Print(format("Updated to a new version: %s", b.subject or b.commit)) end
            DB.lastBuild = b.commit
        end
    end

    function Sync.Status()
        Print(format("Sync: this PC is %s.", Sync.self or "|cffff8080not set up|r (run companion\\Setup-Sync.bat in the addon folder)"))
        for src, t in pairs(DB.syncSeen or {}) do Print(format("  %s: last merged data from %s", src, Ago(t))) end
        local b = ForeverPricesBuild
        if type(b) == "table" and b.commit then Print(format("  Version: %s (%s)", b.subject or "?", b.commit:sub(1, 7))) end
        Print("  /fp sync now - save and upload right away (reloads the UI)")
    end
end

----------------------------------------------------------------------
-- Share data with another player (who has ForeverPrices too), in game, through addon whispers.
-- You: "FP Share data" (or /fp share Name). They get a prompt: Accept / Decline. On Accept their addon
-- says what it already has (its ruleset, and each AH's latest scans), and yours sends only what helps:
--   market data - only within the same ruleset (WoW Forever's rulesets are separate servers with their
--     own auction houses; layers of one ruleset share it): every item's latest price where yours is
--     newer than their latest full scan, long-term averages of what you saw since their latest scan,
--     and prices and sales from after their latest scan (in 3-hour steps), for the last 24 hours
--   farming data - any ruleset (the same world): mob spots, loot tables, respawn times, farm stats
-- Merging, with no double counting and newest first:
--   latest price: the newer one per item; long-term average: the more recent day's, days seen = the
--   most either saw; prices and sales: only from after the receiver's latest scan of that AH (its own
--   scans have counted the sales before that - adding the other's would count them twice), one point per
--   3 hours, on fixed times (sharing again replaces it, never adds); farming: per mob, whichever saw it more
--   (their kills aren't added to yours: the same kill can't be told apart once shared on)
-- Sending is paced: as fast as the game lets addons whisper (up to 10 a second, about 2 KB), slower when
-- it says so. A few minutes, while you play; up to ~10 for someone who has no data at all.
----------------------------------------------------------------------
do
    local Share = {}
    PriceHist.Share = Share
    local PREFIX = "FPshare1"
    local VERSION = "1"
    local CHUNK = 230              -- characters of data per whisper (the game allows 255)
    local WINDOW = 40              -- whispers sent ahead of the last one the other side confirmed
    local STEP = 180               -- minutes per price/sales point sent (fixed: a repeated share replaces, never adds)
    local MAX_IN = 4 * 1024 * 1024 -- the most we accept (a full share is well under 1 MB)
    local B36 = "0123456789abcdefghijklmnopqrstuvwxyz"

    local function enc(n)
        n = floor((n or 0) + 0.5)
        local neg = n < 0
        if neg then n = -n end
        local s = ""
        repeat
            local d = n % 36
            s = B36:sub(d + 1, d + 1) .. s
            n = floor(n / 36)
        until n == 0
        return neg and ("-" .. s) or s
    end
    local function dec(s) return s and tonumber(s, 36) end

    -- the ruleset this character plays on (Housekeeping.RealmName: "#6952" on WoW Forever)
    local function Ruleset() return Housekeeping.RealmName() or "" end
    local function RulesetText(r)
        if not r or r == "" then return "unknown" end
        return (r:gsub("^#", ""))
    end

    local function Normalize(name)
        if not name then return nil end
        name = name:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
        if name == "" then return nil end
        return (name:gsub("(%S)(%S*)", function(a, b) return a:upper() .. b:lower() end))
    end
    -- a name as shown ("Anna Larsson", not "Anna Larsson-93")
    local function Short(n)
        if not n then return "?" end
        if Ambiguate then local ok, s = pcall(Ambiguate, n, "none") if ok and s then return s end end
        return n
    end
    local function Same(a, b)
        a, b = a and Short(a):lower(), b and Short(b):lower()
        return a and b and a == b
    end

    ---------------------------------------------------------------- sending, paced
    local function SendRaw(target, text)
        if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return false end
        local ok, r = pcall(C_ChatInfo.SendAddonMessage, PREFIX, text, "WHISPER", target)
        if not ok then return false end
        -- (newer clients return a result code, older ones nothing or true/false)
        if r == nil or r == true or r == 0 then return true end
        local E = Enum and Enum.SendAddonMessageResult
        if E and r == E.Success then return true end
        return false
    end

    local out -- the share being sent: { to, chunks, i (next to send), acked, every, nextAt, lastAck, startedAt }
    local inc -- the share being received: { from, parts, have, n, sum, cutoff, ... }
    local asked -- the prompt on screen: { from, ruleset, at }
    local waiting -- our request, not answered yet: { to, at }

    local function Checksum(s)
        local a, b = 1, 0
        for i = 1, #s, 1 do
            a = (a + s:byte(i)) % 65521
            b = (b + a) % 65521
        end
        return enc(b * 65536 + a)
    end

    local function Progress(done, total)
        return format("%d%%", total > 0 and floor(done * 100 / total) or 100)
    end

    local ticker
    local function Tick()
        local now = GetTime()
        if waiting and now - waiting.at > 90 then
            Print(format("No answer from %s about sharing. They need ForeverPrices (a version with sharing) and to be online on the same ruleset - check the name (with the surname: \"Anna Larsson\").", waiting.to))
            waiting = nil
        end
        if asked and now - asked.at > 120 then
            if Share.prompt then Share.prompt:Hide() end
            SendRaw(asked.from, "D")
            asked = nil
        end
        if inc and now - (inc.last or now) > 120 then
            Print(format("Receiving data from %s stopped: nothing came for 2 minutes. Nothing was changed.", inc.from))
            inc = nil
        end
        if not out or not out.sum then return end -- (still preparing)
        -- nothing confirmed for a while: send again from the last confirmed one
        if now - out.lastAck > 20 then
            out.i, out.lastAck = out.acked + 1, now
            out.every = min(out.every * 1.5, 2)
            out.retries = (out.retries or 0) + 1
            if out.retries > 6 then
                Print(format("Sharing with %s stopped: no answer from their game (offline?). Nothing was changed on their side.", out.to))
                out = nil
                return
            end
        end
        if now < out.nextAt then return end
        local n = #out.chunks
        -- a piece they say went missing goes first
        local miss = out.resend and table.remove(out.resend, 1)
        if miss then
            if miss > out.acked and miss < out.i and out.chunks[miss] and not SendRaw(out.to, "P" .. enc(miss) .. ":" .. out.chunks[miss]) then
                table.insert(out.resend, 1, miss)
                out.every = min(out.every * 1.6, 2)
            end
            out.nextAt = now + out.every
            return
        end
        if out.i <= n then
            if out.i - out.acked > WINDOW then return end
            if SendRaw(out.to, "P" .. enc(out.i) .. ":" .. out.chunks[out.i]) then
                out.i = out.i + 1
                out.every = max(0.1, out.every * 0.97)
                out.nextAt = now + out.every
            else
                out.every = min(out.every * 1.6, 2) -- the game said slow down
                out.nextAt = now + 1
            end
        elseif not out.endSent or now - out.endSent > 10 then
            if SendRaw(out.to, "E" .. enc(n) .. ":" .. out.sum) then out.endSent = now end
            out.nextAt = now + 1
        end
        local pct = floor(out.acked * 100 / max(1, n))
        if pct >= (out.said or 0) + 25 and pct < 100 then
            out.said = pct - pct % 25
            local left = (n - out.acked) * out.every
            Print(format("Sharing with %s: %d%% (about %d min left).", out.to, out.said, floor(left / 60 + 0.99)))
        end
    end
    local function Ticking()
        if not ticker then ticker = C_Timer.NewTicker(0.1, function() pcall(Tick) end) end
    end

    ---------------------------------------------------------------- what we have (the receiver's side of "Accept")
    -- per AH (the market's key: Horde, Alliance, Neutral): its latest scan and latest full scan
    local function Summary()
        local parts = { "A", VERSION, Ruleset() }
        local mk = {}
        for key, m in pairs(realmDB or {}) do
            if type(m) == "table" and type(m.items) == "table" and next(m.items) then
                -- (a share that brought newer data counts as a scan here: sharing again sends only what's newer)
                local sc = max(m.scan or 0, m.shared or 0)
                mk[#mk + 1] = key .. "=" .. enc(sc) .. "," .. enc(max(m.fullT or m.scan or 0, m.shared or 0))
            end
        end
        parts[#parts + 1] = table.concat(mk, ";")
        return table.concat(parts, "\t")
    end

    ---------------------------------------------------------------- the farm tables, as text (and back, checked)
    local function SerVal(v, out)
        local t = type(v)
        if t == "table" then
            out[#out + 1] = "{"
            local first = true
            for k, x in pairs(v) do
                local kt, xt = type(k), type(x)
                if (kt == "number" or kt == "string") and (xt == "number" or xt == "string" or xt == "boolean" or xt == "table") then
                    if not first then out[#out + 1] = "," end
                    first = false
                    SerVal(k, out)
                    out[#out + 1] = "="
                    SerVal(x, out)
                end
            end
            out[#out + 1] = "}"
        elseif t == "number" then
            if v == floor(v) and math.abs(v) < 2 ^ 50 then out[#out + 1] = "i" .. enc(v)
            else out[#out + 1] = "f" .. format("%.6g", v) .. ";" end
        elseif t == "boolean" then
            out[#out + 1] = v and "T" or "F"
        else
            v = tostring(v):gsub("[~|%z]", "?")
            out[#out + 1] = "s" .. enc(#v) .. ":" .. v
        end
    end
    -- reads one value at position p; returns value, next position (errors on anything malformed)
    local function DeVal(s, p, depth)
        if depth > 12 then error("too deep") end
        local c = s:sub(p, p)
        if c == "{" then
            local t = {}
            p = p + 1
            if s:sub(p, p) == "}" then return t, p + 1 end
            while true do
                local k, v
                k, p = DeVal(s, p, depth + 1)
                if s:sub(p, p) ~= "=" then error("bad table") end
                v, p = DeVal(s, p + 1, depth + 1)
                if type(k) ~= "number" and type(k) ~= "string" then error("bad key") end
                t[k] = v
                local d = s:sub(p, p)
                if d == "}" then return t, p + 1 end
                if d ~= "," then error("bad table") end
                p = p + 1
            end
        elseif c == "i" then
            local num, e = s:match("^(%-?[0-9a-z]+)()", p + 1)
            if not num then error("bad number") end
            return tonumber(num, 36), e
        elseif c == "f" then
            local num, e = s:match("^([^;]+);()", p + 1)
            local v = num and tonumber(num)
            if not v or v ~= v or v == math.huge or v == -math.huge then error("bad number") end
            return v, e
        elseif c == "T" then return true, p + 1
        elseif c == "F" then return false, p + 1
        elseif c == "s" then
            local len, e = s:match("^([0-9a-z]+):()", p + 1)
            len = len and tonumber(len, 36)
            if not len or len > 4096 then error("bad string") end
            return s:sub(e, e + len - 1), e + len
        end
        error("bad value")
    end

    -- the shape each farm table's entries must have (anything else is left out)
    local function okLoot(v)
        if type(v) ~= "table" or type(v.n) ~= "number" or type(v.i) ~= "table" then return false end
        for id, x in pairs(v.i) do
            if type(id) ~= "number" or type(x) ~= "table" or type(x.u or 0) ~= "number" or type(x.k or 0) ~= "number" then return false end
        end
        return v.name == nil or type(v.name) == "string"
    end
    local function okRespawn(v)
        if type(v) ~= "table" or type(v.n) ~= "number" or type(v.b) ~= "table" then return false end
        for k, x in pairs(v.b) do if type(k) ~= "number" or type(x) ~= "number" then return false end end
        return true
    end
    local function okStats(v)
        if type(v) ~= "table" then return false end
        for k, x in pairs(v) do
            if type(k) ~= "string" or (type(x) ~= "number" and type(x) ~= "table" and type(x) ~= "boolean") then return false end
        end
        return true
    end
    local function nSpots(v) if type(v) ~= "string" then return 0 end local _, c = v:gsub(";", "") return c + 1 end
    local FARM = {
        spots = { ok = function(v) return type(v) == "string" and #v < 60000 end, more = function(a, b) return nSpots(a) > nSpots(b) end },
        loot = { ok = okLoot, more = function(a, b) return (a.n or 0) > (b.n or 0) end },
        respawn = { ok = okRespawn, more = function(a, b) return (a.n or 0) > (b.n or 0) end },
        farmStats = { ok = okStats, more = function() return false end }, -- (only what they don't have: it's their farming)
    }

    ---------------------------------------------------------------- building what we send (spread over frames)
    -- they: their Summary (ruleset, per AH latest scan and full scan)
    local function Build(they, done)
        local co = coroutine.create(function()
            local rec = {}
            local function add(s) rec[#rec + 1] = s end
            add("H" .. VERSION .. "," .. Ruleset() .. "," .. (CharName():gsub("[~,]", "")) .. "," .. enc(time()))
            local sameRules = they.ruleset == Ruleset()
            local now = time()
            local today = floor(now / 86400)
            local counted = { prices = 0, avgs = 0, points = 0, mobs = 0 }
            if sameRules then
                for key, m in pairs(realmDB or {}) do
                    if type(m) == "table" and type(m.items) == "table" and next(m.items) and key ~= "BMAH" then
                        local theirs = they.markets[key]
                        local scanCut = theirs and theirs.scan or 0
                        local fullCut = theirs and theirs.full or 0
                        add("M" .. key .. "," .. enc(m.scan or 0))
                        local k = 0
                        -- latest prices newer than their latest full scan
                        for id, e in pairs(m.items) do
                            if type(id) == "number" and e.p and (e.t or 0) > fullCut then
                                add("i" .. enc(id) .. "," .. enc(e.p) .. "," .. enc(e.q or 0) .. "," .. enc(e.qn or 0) .. "," .. enc((e.t or 0) / 60))
                                counted.prices = counted.prices + 1
                            end
                            k = k + 1
                            if k % 800 == 0 then coroutine.yield() end
                        end
                        -- long-term averages, of days after their latest scan of this AH (theirs is as new otherwise)
                        local fromDay = floor(scanCut / 86400)
                        for id, h in pairs(m.hist or {}) do
                            if type(id) == "number" and h.e and h.d and (scanCut == 0 or h.d > fromDay) then
                                add("h" .. enc(id) .. "," .. enc(h.e) .. "," .. enc(h.n or 1) .. "," .. enc(today - h.d))
                                counted.avgs = counted.avgs + 1
                            end
                            k = k + 1
                            if k % 800 == 0 then coroutine.yield() end
                        end
                        -- prices and sales after their latest scan, last 24 hours, a point per 3 hours (whole
                        -- steps only, the one their scan falls in left out: no step counted by both)
                        local from = max(scanCut, now - 86400)
                        local firstStep = floor(from / 60 / STEP) + 1
                        for id, str in pairs(m.ser or {}) do
                            local lt = type(id) == "number" and Series.LastTime(m, id)
                            if lt and lt > firstStep * STEP * 60 then
                                local steps, order = {}, {}
                                for ts, ps, qs, ss in str:gmatch("(%x+):(%x+):(%x+):(%x+)") do
                                    local st = floor(tonumber(ts, 16) / STEP)
                                    if st >= firstStep then
                                        local b = steps[st]
                                        if not b then b = { s = 0 } steps[st] = b order[#order + 1] = st end
                                        b.p, b.q, b.s = tonumber(ps, 16), tonumber(qs, 16), b.s + tonumber(ss, 16)
                                    end
                                end
                                if #order > 0 then
                                    -- "s<item>,<first step>:<steps on>,<price>,<quantity>,<sold>;..."
                                    local parts, prev = {}, order[1]
                                    for _, st in ipairs(order) do
                                        local b = steps[st]
                                        parts[#parts + 1] = enc(st - prev) .. "," .. enc(b.p) .. "," .. enc(b.q) .. "," .. enc(b.s)
                                        prev = st
                                    end
                                    add("s" .. enc(id) .. "," .. enc(order[1]) .. ":" .. table.concat(parts, ";"))
                                    counted.points = counted.points + #order
                                end
                            end
                            k = k + 1
                            if k % 400 == 0 then coroutine.yield() end
                        end
                    end
                end
            end
            -- farming data
            for name in pairs(FARM) do
                local src = DB[name]
                if type(src) == "table" then
                    for npc, v in pairs(src) do
                        if type(npc) == "number" or type(npc) == "string" then
                            local o = {}
                            SerVal(npc, o)
                            o[#o + 1] = "="
                            SerVal(v, o)
                            add("F" .. name .. "," .. table.concat(o))
                            counted.mobs = counted.mobs + 1
                        end
                    end
                    coroutine.yield()
                end
            end
            return table.concat(rec, "~"), counted, sameRules
        end)
        local function step()
            local ok, payload, counted, sameRules = coroutine.resume(co)
            if not ok then Print("Sharing failed while preparing the data: " .. tostring(payload)) return end
            if coroutine.status(co) == "dead" then done(payload, counted, sameRules) else C_Timer.After(0, step) end
        end
        step()
    end

    ---------------------------------------------------------------- merging what we got (spread over frames)
    local function Merge(payload, cutoffs, done)
        local co = coroutine.create(function()
            local got = { prices = 0, avgs = 0, points = 0, mobs = 0, otherRules = false }
            local now = time()
            local today = floor(now / 86400)
            local m, cut, newPts
            local function flushPts()
                if not (m and newPts) then return end
                m.ser = m.ser or {}
                for id, list in pairs(newPts) do m.ser[id] = Series.MergeStr(m.ser[id], table.concat(list, ";")) end
                newPts = nil
            end
            local sameRules, k = false, 0
            for rec in payload:gmatch("[^~]+") do
                local c, body = rec:sub(1, 1), rec:sub(2)
                if c == "H" then
                    local ver, rules = strsplit(",", body)
                    if ver ~= VERSION then error("a different version of sharing - both of you need the newest ForeverPrices") end
                    sameRules = (rules or "") == Ruleset()
                    got.otherRules = not sameRules
                    got.theirRules = rules
                elseif c == "M" then
                    flushPts()
                    local key, sc = body:match("^([^,]+),?([0-9a-z]*)")
                    if sameRules and key and key ~= "" and #key < 20 then
                        realmDB[key] = realmDB[key] or { items = {} }
                        m = realmDB[key]
                        m.items = m.items or {}
                        sc = dec(sc)
                        if sc and sc <= now + 600 then m.shared = max(m.shared or 0, sc) end
                        cut = cutoffs[key] or 0 -- their points only after your latest scan of this AH
                        newPts = {}
                    else
                        m = nil
                    end
                elseif m and c == "i" then
                    local a, b, q, qn, tm = strsplit(",", body)
                    local id, p, t = dec(a), dec(b), (dec(tm) or 0) * 60
                    if id and id > 0 and id < 1e7 and p and p > 0 and p < 1e12 and t <= now + 600 then
                        local l = m.items[id]
                        if not l or (l.t or 0) < t then
                            m.items[id] = { p = p, q = dec(q) or 0, qn = dec(qn), t = t }
                            got.prices = got.prices + 1
                        end
                    end
                elseif m and c == "h" then
                    local a, e, n, dd = strsplit(",", body)
                    local id, ev, nv, d = dec(a), dec(e), dec(n), today - (dec(dd) or 0)
                    if id and id > 0 and id < 1e7 and ev and ev > 0 and ev < 1e12 and nv and d <= today then
                        m.hist = m.hist or {}
                        local l = m.hist[id]
                        if not l then
                            m.hist[id] = { d = d, e = ev, n = nv, o = {} }
                            got.avgs = got.avgs + 1
                        elseif d > (l.d or 0) then
                            l.e, l.n, l.d, l.o = ev, max(nv, l.n or 1), d, {}
                            got.avgs = got.avgs + 1
                        elseif nv > (l.n or 1) then
                            l.n = nv
                        end
                    end
                elseif m and c == "s" then
                    local a, st0, rest = body:match("^([0-9a-z]+),([0-9a-z]+):(.+)$")
                    local id, st = dec(a), dec(st0)
                    if id and id > 0 and id < 1e7 and st then
                        -- (whole steps after your latest scan only: the step it falls in, your scans counted)
                        local firstStep = floor(cut / 60 / STEP) + 1
                        for d, p, q, sd in rest:gmatch("([0-9a-z]+),([0-9a-z]+),([0-9a-z]+),([0-9a-z]+)") do
                            st = st + (dec(d) or 0)
                            p, q, sd = dec(p), dec(q), dec(sd)
                            local t = st * STEP * 60
                            if p and p > 0 and p < 1e12 and q and sd and st >= firstStep and t <= now + 600 then
                                newPts[id] = newPts[id] or {}
                                local list = newPts[id]
                                list[#list + 1] = format("%x:%x:%x:%x", st * STEP, p, q, sd) -- (on fixed times: sharing again replaces it)
                                got.points = got.points + 1
                            end
                        end
                    end
                elseif c == "F" then
                    local name, rest = body:match("^([%a]+),(.+)$")
                    local f = name and FARM[name]
                    if f then
                        local ok, npc, v = pcall(function()
                            local key, p = DeVal(rest, 1, 0)
                            if rest:sub(p, p) ~= "=" then error("bad") end
                            local val, e = DeVal(rest, p + 1, 0)
                            if e ~= #rest + 1 then error("bad") end
                            return key, val
                        end)
                        if ok and (type(npc) == "number" or type(npc) == "string") and f.ok(v) then
                            DB[name] = DB[name] or {}
                            local l = DB[name][npc]
                            if l == nil or f.more(v, l) then
                                DB[name][npc] = v
                                got.mobs = got.mobs + 1
                            end
                        end
                    end
                end
                k = k + 1
                if k % 600 == 0 then coroutine.yield() end
            end
            flushPts()
            return got
        end)
        local function step()
            local ok, got = coroutine.resume(co)
            if not ok then done(nil, got) return end
            if coroutine.status(co) == "dead" then done(got) else C_Timer.After(0, step) end
        end
        step()
    end

    ---------------------------------------------------------------- the prompts (big buttons)
    local function Box(name, h)
        local f = CreateFrame("Frame", name, UIParent, "BackdropTemplate")
        f:SetSize(460, h)
        f:SetPoint("CENTER", 0, 140)
        f:SetFrameStrata("DIALOG")
        f:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background", edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
            tile = true, tileSize = 32, edgeSize = 32, insets = { left = 11, right = 12, top = 12, bottom = 11 } })
        f:EnableMouse(true)
        f:SetMovable(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        f.text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
        f.text:SetPoint("TOP", 0, -24)
        f.text:SetWidth(410)
        if Flip.UIScale then f:SetScale(Flip.UIScale()) end
        f:Hide()
        return f
    end
    local function Button(parent, text, w, fn)
        local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
        b:SetSize(w, 34)
        b:SetText(text)
        local fs = b.GetFontString and b:GetFontString()
        if type(fs) == "table" and fs.SetFontObject then fs:SetFontObject(GameFontNormalLarge or GameFontNormal) end
        b:SetScript("OnClick", fn)
        return b
    end

    -- "Share data": who with?
    function Share.Ask()
        local f = Share.askBox
        if not f then
            f = Box("ForeverPricesShareAsk", 190)
            f.text:SetText("Share your ForeverPrices data with:\n|cffaaaaaa(a player on your ruleset who has ForeverPrices - name and surname)|r")
            local e = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
            e:SetSize(300, 32)
            e:SetPoint("TOP", 0, -84)
            e:SetAutoFocus(true)
            e:SetFontObject(GameFontHighlightLarge or GameFontHighlight)
            f.edit = e
            local send = Button(f, "Share", 140, function()
                local n = e:GetText()
                f:Hide()
                Share.Start(n)
            end)
            send:SetPoint("BOTTOMRIGHT", f, "BOTTOM", -8, 20)
            local cancel = Button(f, "Cancel", 140, function() f:Hide() end)
            cancel:SetPoint("BOTTOMLEFT", f, "BOTTOM", 8, 20)
            e:SetScript("OnEnterPressed", function() send:Click() end)
            e:SetScript("OnEscapePressed", function() f:Hide() end)
            Share.askBox = f
        end
        f.edit:SetText("")
        f:Show()
    end

    -- they asked: Accept / Decline
    local function Prompt(from, theirRules)
        local f = Share.prompt
        if not f then
            f = Box("ForeverPricesSharePrompt", 220)
            f.accept = Button(f, "Accept", 160, function() f:Hide() Share.Accept() end)
            f.accept:SetPoint("BOTTOMRIGHT", f, "BOTTOM", -8, 20)
            f.decline = Button(f, "Decline", 160, function() f:Hide() Share.Decline() end)
            f.decline:SetPoint("BOTTOMLEFT", f, "BOTTOM", 8, 20)
            Share.prompt = f
        end
        local same = theirRules == Ruleset()
        f.text:SetText(format("|cffffd100%s|r would like to share their ForeverPrices data with you.\n\n%s\nAccept?",
            Short(from),
            same and "|cffccccccPrices, sales and farming spots and loot. It's added to yours: nothing of yours is replaced by anything older.|r"
                or format("|cffccccccThey play on another ruleset (%s, you: %s): only their farming spots and loot would be used - their prices are for another auction house.|r",
                    RulesetText(theirRules), RulesetText(Ruleset()))))
        f:Show()
        if PlaySound and SOUNDKIT and SOUNDKIT.READY_CHECK then pcall(PlaySound, SOUNDKIT.READY_CHECK) end
    end

    ---------------------------------------------------------------- the conversation
    function Share.Start(name)
        name = Normalize(name)
        if not name then Print("Sharing: type the player's name (with the surname, as you'd mail them).") return end
        if out or waiting then Print("Already sharing with " .. ((out and out.to) or waiting.to) .. " - one at a time.") return end
        if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX) end
        if not SendRaw(name, "Q" .. VERSION .. "\t" .. Ruleset() .. "\t" .. (CharName():gsub("\t", " "))) then
            Print("Sharing: couldn't reach " .. name .. ".")
            return
        end
        waiting = { to = name, at = GetTime() }
        Ticking()
        Print(format("Asked %s to accept your ForeverPrices data (they get a prompt).", name))
    end

    function Share.Accept()
        if not asked then return end
        if realmDB and realmDB.limbo then
            Print("ForeverPrices doesn't know your ruleset yet - sharing declined; ask them to try again in a moment.")
            Share.Decline()
            return
        end
        local from = asked.from
        -- the receiving side remembers its latest scan per AH now: their prices and sales count only after it
        local cutoffs = {}
        for key, m in pairs(realmDB or {}) do if type(m) == "table" then cutoffs[key] = max(m.scan or 0, m.shared or 0) end end
        inc = { from = from, parts = {}, have = 0, n = nil, cutoffs = cutoffs, last = GetTime(), size = 0, ruleset = asked.ruleset }
        asked = nil
        SendRaw(from, Summary())
        Ticking()
        Print(format("Receiving ForeverPrices data from %s... (a few minutes; you can keep playing)", Short(from)))
    end

    function Share.Decline()
        if not asked then return end
        SendRaw(asked.from, "D")
        asked = nil
    end

    local function Received()
        local d = inc
        local parts = {}
        for i = 1, d.n do parts[i] = d.parts[i] end
        local payload = table.concat(parts)
        if Checksum(payload) ~= d.sum then
            Print(format("The data from %s arrived damaged - nothing was changed. Ask them to share again.", Short(d.from)))
            SendRaw(d.from, "X")
            inc = nil
            return
        end
        SendRaw(d.from, "F")
        inc = nil
        Print("Got it - adding it to your data...")
        Merge(payload, d.cutoffs, function(got, err)
            if not got then Print("Couldn't use the shared data: " .. tostring(err) .. ". Nothing more was changed.") return end
            if Drops then Drops.memo = {} end
            Flip.topCache = nil
            if got.otherRules then
                Print(format("Added from %s: %d mobs' farming data. (Their prices weren't used: they play on another ruleset - %s; you: %s.)",
                    Short(d.from), got.mobs, RulesetText(got.theirRules), RulesetText(Ruleset())))
            else
                Print(format("Added from %s: %d newer prices, %d long-term averages, %d price and sales records, %d mobs' farming data.",
                    Short(d.from), got.prices, got.avgs, got.points, got.mobs))
            end
        end)
    end

    function Share.OnMessage(prefix, text, channel, sender)
        if prefix ~= PREFIX or channel ~= "WHISPER" or type(text) ~= "string" then return end
        local c = text:sub(1, 1)
        if c == "Q" then
            local ver, rules, name = strsplit("\t", text:sub(2))
            if ver ~= VERSION then
                SendRaw(sender, "V" .. VERSION)
                Print(format("%s tried to share ForeverPrices data, but your versions differ - update ForeverPrices (both of you).", Short(sender)))
                return
            end
            if asked or inc or out or waiting then SendRaw(sender, "B") return end
            asked = { from = sender, ruleset = rules or "", at = GetTime() }
            Ticking()
            Prompt(sender, rules or "")
        elseif c == "A" and waiting and Same(sender, waiting.to) then
            local _, ver, rules, mk = strsplit("\t", text)
            if ver ~= VERSION then Print("Their ForeverPrices has a different version of sharing - both of you need the newest.") waiting = nil return end
            local they = { ruleset = rules or "", markets = {} }
            for key, a, b in (mk or ""):gmatch("([^=;]+)=([0-9a-z]+),([0-9a-z]+)") do
                they.markets[key] = { scan = dec(a) or 0, full = dec(b) or 0 }
            end
            local to = waiting.to
            waiting = nil
            out = { to = sender, chunks = {}, i = 1, acked = 0, every = 0.25, nextAt = 0, lastAck = GetTime() + 30 }
            Print(format("%s accepted. Preparing your data...", to))
            Build(they, function(payload, counted, sameRules)
                local chunks = {}
                for i = 1, #payload, CHUNK do chunks[#chunks + 1] = payload:sub(i, i + CHUNK - 1) end
                out.chunks, out.sum, out.lastAck = chunks, Checksum(payload), GetTime()
                local mins = floor(#chunks * 0.15 / 60 + 0.99)
                Print(format("Sharing with %s: %s%s farming data (%d KB, about %d min). You can keep playing - stay online.",
                    to, sameRules and format("%d prices, %d averages, %d price and sales records, ", counted.prices, counted.avgs, counted.points) or "",
                    sameRules and "and" or "only (you play on different rulesets, so no prices):", floor(#payload / 1024 + 0.5), mins))
            end)
        elseif c == "D" and waiting and Same(sender, waiting.to) then
            Print(waiting.to .. " declined.")
            waiting = nil
        elseif c == "B" and waiting and Same(sender, waiting.to) then
            Print(waiting.to .. " is busy with another share - try again in a few minutes.")
            waiting = nil
        elseif c == "V" and waiting and Same(sender, waiting.to) then
            Print(waiting.to .. " has a different version of ForeverPrices - both of you need the newest.")
            waiting = nil
        elseif c == "N" and out and Same(sender, out.to) then
            local n = dec(text:sub(2))
            if n then out.resend = out.resend or {} out.resend[#out.resend + 1] = n out.lastAck = GetTime() end
        elseif c == "K" and out and Same(sender, out.to) then
            local n = dec(text:sub(2))
            if n and n > out.acked then out.acked, out.lastAck, out.retries = n, GetTime(), 0 end
        elseif c == "F" and out and Same(sender, out.to) then
            Print(format("Shared with %s: done.", out.to))
            out = nil
        elseif c == "X" and out and Same(sender, out.to) then
            Print(format("Sharing with %s failed (the data arrived damaged). Try again.", out.to))
            out = nil
        elseif inc and Same(sender, inc.from) then
            if c == "P" then
                local seq, data = text:match("^P([0-9a-z]+):(.*)$")
                seq = dec(seq)
                if not seq or seq < 1 or seq > 50000 then return end
                inc.last = GetTime()
                if not inc.parts[seq] then
                    inc.parts[seq] = data
                    inc.size = inc.size + #data
                    if inc.size > MAX_IN then
                        Print("The shared data is far bigger than it should be - stopped, nothing was changed.")
                        SendRaw(sender, "X")
                        inc = nil
                        return
                    end
                end
                local h = inc.have
                while inc.parts[h + 1] do h = h + 1 end
                inc.have = h
                -- a gap: ask for that piece (once every few seconds)
                if seq > h + 1 then
                    inc.nacked = inc.nacked or {}
                    local at = inc.nacked[h + 1]
                    if not at or GetTime() - at > 5 then
                        inc.nacked[h + 1] = GetTime()
                        SendRaw(sender, "N" .. enc(h + 1))
                    end
                end
                if h % 10 == 0 or (inc.n and h >= inc.n) then SendRaw(sender, "K" .. enc(h)) end
                if inc.n and h >= inc.n then Received() end
            elseif c == "E" then
                local n, sum = text:match("^E([0-9a-z]+):([0-9a-z]+)$")
                inc.n, inc.sum, inc.last = dec(n), sum, GetTime()
                SendRaw(sender, "K" .. enc(inc.have))
                if inc.n and inc.have >= inc.n then Received() end
            end
        end
    end

    local f = CreateFrame("Frame")
    f:RegisterEvent("CHAT_MSG_ADDON")
    f:RegisterEvent("PLAYER_LOGIN")
    f:SetScript("OnEvent", function(_, event, ...)
        if event == "PLAYER_LOGIN" then
            if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX) end
            return
        end
        local ok, err = pcall(Share.OnMessage, ...)
        if not ok then Print("Sharing: something went wrong (" .. tostring(err) .. ").") end
    end)
    function Share.State()
        if out then return "sending" elseif waiting then return "waiting" elseif inc then return "receiving" elseif asked then return "asked" end
        return "idle"
    end
    if ForeverPricesDebug then ForeverPricesDebug.Share = Share ForeverPricesDebug.RealmDB = function() return realmDB end ForeverPricesDebug.Housekeeping = Housekeeping end
    Share.Enc, Share.Dec, Share.Checksum, Share.SerVal, Share.DeVal = enc, dec, Checksum, SerVal, DeVal
end

----------------------------------------------------------------------
-- "A new update is available": ForeverPrices players tell each other which version they run, in a hidden
-- chat channel (and your guild and group). When someone runs a newer one than yours, it's out - and your
-- PC fetches it by itself (the sync companion within a minute, the friends' auto-update every 15 minutes),
-- so once there's been time for that, chat says to type /reload. The game itself can't see new files on
-- disk until a /reload. A version is the time its code was made (ForeverPricesBuild.ct): the same number
-- in your build and the public download. Nothing is acted on: what others say only decides that message.
----------------------------------------------------------------------
do
    local V = {}
    PriceHist.Versions = V
    local PREFIX, CHANNEL = "FPver1", "ForeverPricesV"
    local newest, told, lastAnswer, answering = 0, nil, 0, false

    local function Mine()
        local b = ForeverPricesBuild
        if type(b) ~= "table" then return 0, nil end
        return tonumber(b.ct) or 0, b.auto
    end
    local function Send(dist, target)
        local ct = Mine()
        if ct <= 0 or not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return end
        pcall(C_ChatInfo.SendAddonMessage, PREFIX, "V" .. ct, dist, target)
    end
    function V.Announce()
        if DB.settings.noUpdateNews then return end
        local id = GetChannelName and GetChannelName(CHANNEL)
        if type(id) == "number" and id > 0 then Send("CHANNEL", id) end
        if IsInGuild and IsInGuild() then Send("GUILD") end
        if IsInGroup and IsInGroup() then Send((IsInRaid and IsInRaid()) and "RAID" or "PARTY") end
    end

    -- a newer version is out (made at ct): say so once it can be on this PC - the newest one that can,
    -- once each
    function V.Tell(ct)
        local mine, auto = Mine()
        if not ct or ct <= mine + 60 or (told and ct <= told) then return end
        local every = tonumber(auto) or (auto and 15)
        local wait = Sync.self and 180 or (every and (every * 60 + 600)) or 0
        local due = ct + wait
        if time() < due then
            C_Timer.After(min(3600, due - time() + 1), function() V.Tell(ct) end)
            return
        end
        if told and told >= ct then return end
        told = ct
        if Sync.self or every then
            Print("|cff40ff40A new update is available.|r Type /reload to get the new version.")
        else
            Print("|cff40ff40A new update is available.|r Double-click \"Update ForeverPrices.bat\" in the ForeverPrices folder (Interface\\AddOns), then type /reload. (\"Turn on auto-update.bat\" does it by itself from then on.)")
        end
    end

    function V.OnMessage(prefix, text, channel)
        if prefix ~= PREFIX or type(text) ~= "string" then return end
        local ct = tonumber(text:match("^V(%d+)$"))
        if not ct or ct > time() + 86400 then return end -- (nothing from the future)
        local mine = Mine()
        if ct > newest then newest = ct end
        V.Tell(ct)
        if ct >= mine then lastAnswer = GetTime() end -- someone has answered already
        -- they're behind: answer in a few seconds, unless someone else does first
        if channel == "CHANNEL" and mine > 0 and ct + 60 < mine and not answering then
            answering = true
            local d = 2 + math.random() * 10
            local asked = GetTime()
            C_Timer.After(d, function()
                answering = false
                if lastAnswer < asked then V.Announce() end
            end)
        end
    end

    -- the channel, out of sight: no chat tab shows it, its join notice hidden
    local function HideChannel()
        for i = 1, (NUM_CHAT_WINDOWS or 10) do
            local cf = _G["ChatFrame" .. i]
            if cf and ChatFrame_RemoveChannel then pcall(ChatFrame_RemoveChannel, cf, CHANNEL) end
        end
    end
    if ChatFrame_AddMessageEventFilter then
        local function hide(_, _, ...)
            for i = 1, select("#", ...) do
                local a = select(i, ...)
                if type(a) == "string" and a:find(CHANNEL, 1, true) then return true end
            end
        end
        ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL_NOTICE", hide)
        ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL_NOTICE_USER", hide)
    end
    function V.Join()
        if DB.settings.noUpdateNews then return end
        if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX) end
        local id = GetChannelName and GetChannelName(CHANNEL)
        if not (type(id) == "number" and id > 0) then
            if JoinTemporaryChannel then pcall(JoinTemporaryChannel, CHANNEL)
            elseif JoinChannelByName then pcall(JoinChannelByName, CHANNEL) end
        end
        C_Timer.After(2, HideChannel)
        C_Timer.After(6, function() pcall(V.Announce) end)
    end

    local f = CreateFrame("Frame")
    f:RegisterEvent("CHAT_MSG_ADDON")
    f:RegisterEvent("PLAYER_ENTERING_WORLD")
    local joined
    f:SetScript("OnEvent", function(_, event, ...)
        if event == "PLAYER_ENTERING_WORLD" then
            if joined then return end
            joined = true
            C_Timer.After(20, function() pcall(V.Join) end)
            -- and once an hour (someone may have missed it)
            if C_Timer.NewTicker then C_Timer.NewTicker(3600, function() pcall(V.Announce) end) end
            return
        end
        pcall(V.OnMessage, ...)
    end)
    function V.Newest() return newest end
end

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_LOGOUT")
ev:RegisterEvent("AUCTION_HOUSE_SHOW")
ev:RegisterEvent("AUCTION_HOUSE_CLOSED")
ev:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE")
for _, e in ipairs({ "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT", "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED" }) do
    pcall(ev.RegisterEvent, ev, e) -- not every client has these
end
ev:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
ev:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
ev:RegisterEvent("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
ev:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED")
ev:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED")
ev:RegisterEvent("BLACK_MARKET_OPEN")
ev:RegisterEvent("BLACK_MARKET_ITEM_UPDATE")
ev:RegisterEvent("MERCHANT_SHOW")
ev:RegisterEvent("MERCHANT_UPDATE")
ev:RegisterEvent("MODIFIER_STATE_CHANGED")
local LEDGER_EVENTS = {
    COMMODITY_PRICE_UPDATED = true, COMMODITY_PURCHASE_SUCCEEDED = true, COMMODITY_PURCHASED = true,
    CHAT_MSG_LOOT = true, BAG_UPDATE_DELAYED = true, PLAYER_MONEY = true,
    COMMODITY_PURCHASE_FAILED = true, AUCTION_HOUSE_PURCHASE_COMPLETED = true, AUCTION_HOUSE_AUCTION_CREATED = true,
    AUCTION_HOUSE_POST_ERROR = true, CHAT_MSG_SYSTEM = true, MAIL_INBOX_UPDATE = true, OWNED_AUCTIONS_UPDATED = true,
    AUCTION_CANCELED = true, AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION = true,
}
for e in pairs(LEDGER_EVENTS) do pcall(ev.RegisterEvent, ev, e) end
ev:RegisterEvent("MAIL_SHOW")
ev:RegisterEvent("MAIL_SEND_SUCCESS")
ev:RegisterEvent("MAIL_FAILED")
ev:RegisterEvent("ITEM_DATA_LOAD_RESULT")
ev:RegisterEvent("GET_ITEM_INFO_RECEIVED")

ev:SetScript("OnEvent", function(_, event, ...)
    if LEDGER_EVENTS[event] then
        local ok, err = pcall(LedgerEvent, event, ...)
        if not ok then Print("Trade log error: " .. tostring(err)) end
        return
    end
    if event == "MAIL_SHOW" then
        local ok, err = pcall(MailHelper.Setup)
        if not ok then Print("Mail helper error: " .. tostring(err)) end
        return
    elseif event == "MAIL_SEND_SUCCESS" then
        pcall(MailHelper.Sent)
        return
    elseif event == "MAIL_FAILED" then
        MailHelper.Failed()
        return
    end
    if event == "ADDON_LOADED" and ... == ADDON then
        ForeverPricesDB = ForeverPricesDB or {}
        DB = ForeverPricesDB
        DB.realms = DB.realms or {}
        DB.names = DB.names or {}
        DB.settings = DB.settings or {}
        DB.settings.minPct = DB.settings.minPct or 5
        DB.settings.minProfit = DB.settings.minProfit or 50 -- copper, per item, for tooltip buy/sell suggestions
        DB.settings.minPrice = DB.settings.minPrice or 100 -- 1 silver
        DB.settings.duration = DB.settings.duration or 3   -- 24h (tooltips, vendor flips)
        DB.settings.calcDuration = DB.settings.calcDuration or 1 -- flip calculator: 2h
        DB.vendor = DB.vendor or {}
        DB.quality = DB.quality or {}
        if DB.settings.showOther == nil then DB.settings.showOther = true end
        if DB.settings.vendorPanel == nil then DB.settings.vendorPanel = true end
        if DB.settings.depthCap == nil then DB.settings.depthCap = true end
        DB.settings.maxRatio = DB.settings.maxRatio or { [0] = 3, [1] = 3, [2] = 3, [3] = 10 } -- epic+: no limit
        pcall(PriceHist.Own.NoteSaved)
        local okSync, errSync = pcall(Sync.Run)
        if not okSync then Sync.err = tostring(errSync) end
        -- this ruleset's own records in use from the start (the character's ID is known by now)
        local rk = Housekeeping.RealmName()
        if rk ~= "" then PriceHist.Own.Activate(rk) end                        -- vendor buy prices, shared across realms
    elseif event == "PLAYER_LOGIN" then
        DB.charSeen = DB.charSeen or {}
        DB.charSeen[CharName()] = time()
        C_Timer.After(3, function() pcall(Sync.Report) end)
        MailHelper.NoteMe()
        if not Housekeeping.FixRealm() then
            if DB.realmKnown then
                -- this client names its ruleset, just not yet: nothing is kept until it does (no scan or
                -- price of one ruleset can end up in another's)
                realmDB = { limbo = true }
            else
                -- (a client that never names it: everything under the blank name, as before)
                DB.realms[""] = DB.realms[""] or {}
                realmDB = DB.realms[""]
            end
            local tries = 0
            local function retry()
                tries = tries + 1
                if not Housekeeping.FixRealm() and tries < 30 then C_Timer.After(2, retry) end
            end
            C_Timer.After(2, retry)
        end
        if time() - (DB.lastPrune or 0) > 86400 then Housekeeping.Prune() end
        -- price history v2 (daily median, even smoothing): the old one was biased low, start it fresh
        if (DB.histVersion or 1) < 2 then
            for _, r in pairs(DB.realms) do
                for _, m in pairs(r) do
                    if type(m) == "table" and m.hist then m.hist = nil end
                end
            end
            DB.histVersion = 2
            Print("Price history restarted with a fairer typical price (it builds up again from today).")
        end
        -- one-off: undercut alerts counted another ruleset's prices against your auctions (Gray Dye on
        -- Normal "undercut" by Roleplay's), so the lowest price each was already alerted at is forgotten;
        -- postings are marked with their ruleset (by their character) from now on
        if not DB.fixUndercutRS and DB.ledger and DB.ledger.posts then
            for _, p in ipairs(DB.ledger.posts) do
                p.undercutAt = nil
                p.rs = p.rs or PriceHist.RulesetOf(p.char)
            end
            DB.fixUndercutRS = true
        end
        if not DB.fixIncomingCut and DB.ledger and DB.ledger.incoming then
            local n = 0
            for _, inc in ipairs(DB.ledger.incoming) do
                if inc.ownedKey and inc.amount and inc.unit and inc.qty and not inc.gross
                    and math.abs(inc.amount - inc.unit * inc.qty) < 1 then
                    inc.gross = inc.amount
                    inc.amount = floor(inc.amount * (1 - (CUT[inc.ah or "Faction"] or 0.05)) + 0.5)
                    n = n + 1
                end
            end
            DB.fixIncomingCut = true
        end
        -- typical prices far below a well-stocked current price came from bad data: restart those
        if not DB.fixTypicalDepth then
            local n = 0
            for _, r in pairs(DB.realms) do
                for _, m in pairs(r) do
                    if type(m) == "table" and m.hist and m.items then
                        for id, h in pairs(m.hist) do
                            local e = m.items[id]
                            if h.e and e and e.p and e.p > h.e * 3 and ((e.qn or 0) >= 3 or (e.q or 0) >= 20) then
                                h.e, h.n = nil, 1
                                n = n + 1
                            end
                        end
                    end
                end
            end
            DB.fixTypicalDepth = true
            if n > 0 then Print(format("Restarted the typical price of %d items whose history was far below their well-stocked current price.", n)) end
        end
        if not DB.fixSaleAH then
            C_Timer.After(9, function()
                local ok, n = pcall(Housekeeping.FixSaleAH)
                if ok then
                    DB.fixSaleAH = true
                    if n and n > 0 then Print(format("Fixed %d sales that were filed under the wrong auction house.", n)) end
                end
            end)
        end
        if not DB.fixItemLots then
            -- a little after login, so the trade log and item info are loaded
            C_Timer.After(8, function()
                local ok, err = pcall(Housekeeping.FixItemLots)
                if ok then DB.fixItemLots = true else Print("Price fix failed: " .. tostring(err)) end
            end)
        end
        -- vendor prices: use this character's own (reputation discounts differ between characters)
        local me = CharName()
        for _, v in pairs(DB.vendor) do
            if v.pc and me and v.pc[me] then v.p = v.pc[me] end
        end
        if not DB.fixCheapestSales then
            -- one-off: sale messages used to be matched to your oldest listing of the item; buyers take
            -- the cheapest, so sales still waiting for their mail get the cheapest listing you had then
            -- (the mail's invoice sets the exact amount when it comes)
            local L = DB.ledger
            for _, e in ipairs(L and L.entries or {}) do
                if e.kind == "sell" and not e.confirmed and e.perItem and e.unit and e.id then
                    local best
                    for _, p in ipairs(L.posts or {}) do
                        if p.id == e.id and p.ah == e.ah and p.char == e.char and (p.t or 0) <= (e.t or 0) and p.unit and p.unit < (best or e.unit) then best = p.unit end
                    end
                    if best then
                        local cut = CUT[e.ah or "Faction"] or 0.05
                        e.unit = best
                        e.profit = best * (1 - cut) - (e.cost or 0)
                    end
                end
            end
            DB.fixCheapestSales = true
        end
        if not DB.flipBackfill and DB.ledger then
            local led = DB.ledger
            -- once: the flips still in the trade log (its last 300 entries, about the last day): AH sales
            -- whose units were bought. Mixed with looted ones they can't be told apart, so only sales
            -- that cost at least a quarter of what they brought (looted units cost nothing)
            for _, e in ipairs(led.entries or {}) do
                if e.kind == "sell" and e.confirmed and e.id and e.qty and e.qty > 0 and (e.cost or 0) > 0 and e.total then
                    local got = e.total - (e.cut or 0) - (e.carry or 0)
                    if e.cost >= got * 0.25 then pcall(Acq.FlipNote, e.id, e.qty, e.cost, got, e.ah, e.t, e.char) end
                end
            end
            -- and the Felcloth Shoulders patterns sold to a vendor on Dec 17 (before vendor sales were
            -- counted): 32 bought on the Faction AH for 47g 96s 79c, 1g 50s each from the vendor
            local pq, pc, pt = 0, 0, 0
            for _, e in ipairs(led.entries or {}) do
                if e.kind == "buy" and e.id == 14508 and e.char == "Heja" and (e.t or 0) >= 1797501000 and (e.t or 0) <= 1797501100 then
                    pq, pc, pt = pq + (e.qty or 0), pc + (e.total or 0), max(pt, e.t)
                end
            end
            if pq == 32 and not (led.lots and led.lots[14508]) then pcall(Acq.FlipNote, 14508, 32, pc, 32 * 15000, "Vendor", pt + 30, "Heja") end
            if DB.flipLog then table.sort(DB.flipLog, function(a, b) return (a.t or 0) < (b.t or 0) end) end
            DB.flipBackfill = true
        end
        if not DB.sinksBuilt then
            -- once: the unsold runs from the trade log so far (its last 300 entries)
            pcall(PriceHist.SinkBackfill)
            DB.sinksBuilt = true
        end
        if not DB.fixMailMoney then
            -- one-off: gold sent in a mail was counted as its postage and spread over the items in it.
            -- A postage record over 30c an item plus the stamp: the real postage is its copper/silver part
            -- under 3s 90c (else 30c an item stack), and what was added to the cost of the items in that
            -- mail (bought before it, moved by it or later) comes off again.
            local L = DB.ledger
            local fixed = 0
            for _, e in ipairs(L and L.entries or {}) do
                if e.kind == "postage" and (e.n or 0) > 0 and (e.total or 0) > 390 and not e.moneyFixed then
                    local real = e.total % 10000
                    if real <= 0 or real > 390 then real = 30 end
                    local extra = (e.total - real) / e.n
                    for _, lots in pairs(L.lots or {}) do
                        for _, lot in ipairs(lots) do
                            if (lot.t or 0) <= e.t and (lot.since or 0) >= e.t and (lot.u or 0) >= extra * 0.9 then
                                lot.u = lot.u - extra
                                fixed = fixed + (lot.q or 0)
                            end
                        end
                    end
                    e.total, e.moneyFixed = real, true
                end
            end
            DB.fixMailMoney = true
            if fixed > 0 then
                C_Timer.After(9, function()
                    Print(format("Fixed items whose cost included gold you'd put in the same mail: %d unit%s back to their real cost.", fixed, fixed == 1 and "" or "s"))
                end)
            end
        end
        if not DB.fixMailTrim then
            -- one-off: items attached to a mail being written left the bags, and the 3-second check that
            -- trims purchase records to what you hold dropped theirs - they reached the other character
            -- costing only postage. Mailed lots with nothing but postage, where another character bought
            -- that item within 2 hours before, get that purchase's price back; that character's sales of
            -- it in the day after, counted below it, are put right (and the item's lifetime stats).
            local L = DB.ledger
            local fixedLots, fixedSales = 0, 0
            for id, lots in pairs(L and L.lots or {}) do
                for _, lot in ipairs(lots) do
                    if lot.src == "mail" and lot.post and lot.u <= lot.post + 0.01 and lot.since then
                        local buy
                        for _, e in ipairs(L.entries or {}) do
                            if e.kind == "buy" and e.id == id and e.char ~= lot.char and (e.qty or 0) > 0 and e.total
                                and e.t <= lot.since and e.t >= lot.since - 7200 then buy = e end
                        end
                        if buy then
                            local u0 = buy.total / buy.qty
                            lot.u = u0 + lot.post
                            fixedLots = fixedLots + lot.q
                            for _, e in ipairs(L.entries or {}) do
                                if e.kind == "sell" and e.id == id and e.char == lot.char and e.confirmed and not e.costEach
                                    and e.cost and (e.qty or 0) > 0 and e.t >= lot.since and e.t <= lot.since + 86400 and not e.mailFixed then
                                    local want = e.qty * lot.u
                                    local delta = want - e.cost
                                    if delta > 1 then
                                        e.cost, e.profit, e.mailFixed = want, (e.profit or 0) - delta, true
                                        local st = DB.itemStats and DB.itemStats[e.name or ""]
                                        if st then
                                            st.profit = (st.profit or 0) - delta
                                            st.saleProfit = (st.saleProfit or 0) - delta
                                            st.cost = (st.cost or 0) + delta
                                        end
                                        fixedSales = fixedSales + 1
                                    end
                                end
                            end
                        end
                    end
                end
            end
            DB.fixMailTrim = true
            if fixedLots > 0 or fixedSales > 0 then
                C_Timer.After(8, function()
                    Print(format("Fixed mailed items that had lost their purchase price: %d units, %d sale%s recounted.", fixedLots, fixedSales, fixedSales == 1 and "" or "s"))
                end)
            end
        end
        if not DB.fixBag1685 then
            -- one-off: a Troll-hide Bag price saved under the faction AH while standing at Booty Bay
            local h = realmDB[FactionKey()]
            if h and h.items and h.items[1685] and h.items[1685].p == 4157 then h.items[1685] = nil end
            DB.fixBag1685 = true
        end
        HookTooltips()
        SetupLedger()
        VendorUI.Setup()
        pcall(Chart.Hook)
        pcall(BagValue.Setup)
        pcall(Drops.Setup)
        pcall(MinimapButton.Setup)
        pcall(MinimapButton.SetupCommands)
    elseif event == "AUCTION_HOUSE_SHOW" then
        currentAH, currentAuctioneer = DetectAHKind()
        if scanInfo.AutoOpened then scanInfo.AutoOpened() end
        SetupAHUI()
        -- the Top Sellers numbers, read in the background (a second or two) so the tab opens smoothly
        C_Timer.After(1, function() pcall(Drops.Warm) end)
        -- a farm session ended since the last report: what you brought back is worth this
        C_Timer.After(0.5, function() pcall(Drops.ShowReport) end)
        C_Timer.After(1, function()
            if Chart.AutoFav then pcall(Chart.AutoFav) end
            if Chart.SyncNative then pcall(Chart.SyncNative) end
        end)
        UpdateAHLabel()
        C_Timer.After(1, CacheDepositsForVendorItems)
        C_Timer.After(1, function() pcall(LearnDepositRates) end)
        -- your own auctions: asked for a moment after the window's own first search, not alongside it
        C_Timer.After(3, function()
            if AuctionHouseFrame and AuctionHouseFrame:IsShown() and C_AuctionHouse.QueryOwnedAuctions then pcall(C_AuctionHouse.QueryOwnedAuctions, {}) end
        end)
    elseif event == "PLAYER_LOGOUT" then
        if DB then DB.charSeen = DB.charSeen or {} DB.charSeen[CharName()] = time() end
        -- (last: each ruleset's records back into its own storage, so they're saved there)
        if DB then pcall(PriceHist.Own.StoreBack) end
    elseif event == "AUCTION_HOUSE_CLOSED" then
        if Queue.Closed then pcall(Queue.Closed) end
        if scanState == "processing" and scanInfo.mode == "full" then
            -- the server already sent it (and its 15 minutes already run): read on if the game keeps the data
            scanInfo.closed = true
            Print("The AH was closed while the full scan was being read - still reading it. If the game dropped the data, you'll see it here.")
        elseif scanState then
            EndScan(false, "the auction house was closed before the scan finished. Keep it open until the bar is done.", scanInfo.auto)
        end
        currentAH = nil
    elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" or event == "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED"
        or event == "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT" or event == "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED" then
        -- a search by you or the AH window (not Live's own refresh): the full scan waits for a quiet moment
        if event == "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT" and GetTime() - (scanInfo.liveAt or -99) > 0.5 then
            scanInfo.lastReq = GetTime()
            if scanState == "waiting" then scanInfo.other = (scanInfo.other or 0) + 1 end
        end
        if scanState == "waiting" and scanInfo.sentAt then
            -- what the game did with the requests while a full scan waits (saved in the scan log)
            local short = event:match("MESSAGE_(.+)$")
            scanInfo.thr = ((scanInfo.thr and #scanInfo.thr < 120) and (scanInfo.thr .. " ") or (scanInfo.thr or "")) .. format("%s@%d", short, floor(GetTime() - scanInfo.sentAt))
            if event == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then
                scanInfo.drops = (scanInfo.drops or 0) + 1
                if GetTime() - scanInfo.sentAt < 15 and scanInfo.resend then C_Timer.After(1, scanInfo.resend) end
            end
        end
    elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
        if scanState == "waiting" then scanInfo.rep = (scanInfo.rep or 0) + 1 end
        -- Fires many times during a scan (as item data loads); only the first one starts processing.
        if scanState == "waiting" then
            ProcessReplicate(scanToken)
        elseif not scanState and scanInfo.late and currentAH == scanInfo.late.ah and time() < scanInfo.late.untilT then
            -- full-scan data that arrived after we stopped waiting: use it
            local n = C_AuctionHouse.GetNumReplicateItems() or 0
            if n > 0 and n ~= scanInfo.late.baseline then
                scanInfo.late = nil
                Print("The full scan data arrived late - processing it now.")
                scanKind, scanState = currentAH, "waiting"
                scanToken = scanToken + 1
                scanInfo.mode, scanInfo.started = "full (late)", GetTime()
                ProcessReplicate(scanToken)
            end
        end
    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
        ProfitTable.Refresh()
        if scanState == "browsing" then
            OnBrowseResults(#(C_AuctionHouse.GetBrowseResults() or {}), true)
        end
    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
        ProfitTable.Refresh()
        if scanState == "browsing" then
            local added = ...
            OnBrowseResults(type(added) == "table" and #added or 0, false)
        end
    elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
        if scanState == "browsing" and browse.waitingThrottle then BrowseRequestMore() end
    elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
        OnCommodityResults(...)
    elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
        OnItemResults(...)
    elseif event == "BLACK_MARKET_OPEN" then
        if C_BlackMarket then C_BlackMarket.RequestItems() end
    elseif event == "BLACK_MARKET_ITEM_UPDATE" then
        ScanBMAH()
    elseif event == "ITEM_DATA_LOAD_RESULT" or event == "GET_ITEM_INFO_RECEIVED" then
        SellPriceLoader.Loaded((...))
        if QueueNameRefresh then QueueNameRefresh() end
    elseif event == "MODIFIER_STATE_CHANGED" then
        local key = ...
        if key and key:find("SHIFT") and GameTooltip:IsShown() and GameTooltip.RefreshData then
            pcall(GameTooltip.RefreshData, GameTooltip)
        end
    elseif event == "MERCHANT_SHOW" or event == "MERCHANT_UPDATE" then
        ScanMerchant()
        VendorUI.Refresh()
    end
end)
