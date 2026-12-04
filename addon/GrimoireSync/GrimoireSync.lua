-- Grimoire Sync: snapshots the current character into GrimoireSyncDB.last so the
-- Forsaken Grimoire page can import it. WoW only writes SavedVariables to disk on
-- logout or /reload, so the page sees changes after one of those.
-- Every API call is wrapped in pcall: Forever is a new client and Classic APIs may differ.

GrimoireSyncDB = GrimoireSyncDB or {}

-- Spellbook names that mean a class quest / milestone is done. Values match the page's checklist ids
-- (each class has its own checklist, so ids only need to be unique within a class).
-- English client only; other locales simply won't auto-tick these. The field is still called
-- `demons` in the snapshot so older page versions keep reading it.
local DEMON_SPELLS = {
  -- Warlock
  ["Summon Imp"] = "cq-imp",
  ["Summon Voidwalker"] = "cq-vw",
  ["Summon Succubus"] = "cq-succ",
  ["Summon Incubus"] = "cq-succ",
  ["Summon Felhunter"] = "cq-fh",
  ["Summon Felsteed"] = "cq-felsteed",
  ["Summon Dreadsteed"] = "cq-dread",
  ["Inferno"] = "cq-inferno",
  -- Paladin (Forsaken mount names are from beta guides; both spellings are listed)
  ["Holy Strike"] = "pm-hs",
  ["Consecration"] = "pm-cons",
  ["Redemption"] = "pq-redemp",
  ["Summon Warhorse"] = "pq-warhorse",
  ["Summon Forsaken Warhorse"] = "pq-warhorse",
  ["Summon Charger"] = "pq-charger",
  ["Summon Forsaken Charger"] = "pq-charger",
}

-- pcall wrapper that passes back EVERY return value. The old version kept only three, which silently
-- dropped GetSpellTabInfo's slot count (4th) and GetSkillLineInfo's rank (7th): that's why demons and
-- professions always came back empty. GetItemInfo needs 11 values.
local function safe(fn, ...)
  local r = { pcall(fn, ...) }
  if r[1] then return unpack(r, 2, table.maxn(r)) end
end


-- Spellbook iterator that works on both API generations: Classic globals (GetSpellTabInfo /
-- GetSpellBookItemName) and the modern C_SpellBook. The level-14 snapshot came back with zero demons,
-- which points at the Classic globals being missing or different on the Forever client.
local function eachBookSpell(fn)
  if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and C_SpellBook.GetSpellBookSkillLineInfo then
    local bank = (Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player) or 0
    for t = 1, safe(C_SpellBook.GetNumSpellBookSkillLines) or 0 do
      local info = safe(C_SpellBook.GetSpellBookSkillLineInfo, t)
      if info then
        for i = (info.itemIndexOffset or 0) + 1, (info.itemIndexOffset or 0) + (info.numSpellBookItems or 0) do
          local name, sub = safe(C_SpellBook.GetSpellBookItemName, i, bank)
          if name then fn(name, sub) end
        end
      end
    end
    return
  end
  local getName = GetSpellBookItemName or GetSpellName
  for t = 1, safe(GetNumSpellTabs) or 0 do
    local _, _, offset, num = safe(GetSpellTabInfo, t)
    for i = (offset or 0) + 1, (offset or 0) + (num or 0) do
      local name, sub = safe(getName, i, BOOKTYPE_SPELL or "spell")
      if name then fn(name, sub) end
    end
  end
end

-- Walk the spellbook tabs; returns a list of checklist ids for known demons.
local function scanDemons()
  local found, seen = {}, {}
  eachBookSpell(function(name)
    local id = DEMON_SPELLS[name]
    if id and not seen[id] then seen[id] = true; found[#found + 1] = id end
  end)
  return found
end

-- Primary + secondary profession ranks from the skill pane (Classic-style API).
-- Caps go in profMax (separate table so older page versions still read `profs` as name -> rank);
-- a skill sitting at its cap means "visit the trainer for the next tier".
local profMax = {}
local function scanProfessions()
  local out = {}
  local n = safe(GetNumSkillLines) or 0
  for i = 1, n do
    local name, isHeader, _, rank, _, _, maxRank = safe(GetSkillLineInfo, i)
    if name and not isHeader and rank and maxRank and maxRank > 1 then
      out[name] = rank; profMax[name] = maxRank
    end
  end
  if next(out) == nil and GetProfessions then
    local list = { safe(GetProfessions) }
    for i = 1, 6 do
      local idx = list[i]
      if idx then
        local pname, _, rank, maxRank = safe(GetProfessionInfo, idx)
        if pname then out[pname] = rank; profMax[pname] = maxRank end
      end
    end
  end
  return out
end

-- Recipe difficulty -> one letter. o/y/g give skill (orange always, yellow usually, green rarely), x = grey.
-- Old API returns strings; C_TradeSkillUI returns Enum.TradeskillRelativeDifficulty (0 optimal .. 3 trivial).
local DIFF = { optimal = "o", medium = "y", easy = "g", trivial = "x", [0] = "o", [1] = "y", [2] = "g", [3] = "x" }
local function itemIdOf(link) return link and tonumber(link:match("item:(%d+)")) end

-- Reads the open profession window: every learned recipe with its colour, what it makes and its reagents.
-- Stored per profession in GrimoireSyncDB.crafts so the page can say what to craft for skill-ups.
-- Tries the Classic globals first, then C_TradeSkillUI (the Forever client has the C_ table).
local function scanTradeSkill()
  local prof, rank, maxRank, list = nil, nil, nil, {}
  if GetNumTradeSkills and GetTradeSkillLine then
    prof, rank, maxRank = safe(GetTradeSkillLine)
    for i = 1, safe(GetNumTradeSkills) or 0 do
      local name, kind, avail = safe(GetTradeSkillInfo, i)
      if name and kind ~= "header" and kind ~= "subheader" then
        local r = {}
        for j = 1, safe(GetTradeSkillNumReagents, i) or 0 do
          local rn, _, cnt = safe(GetTradeSkillReagentInfo, i, j)
          r[#r + 1] = { name = rn, id = itemIdOf(safe(GetTradeSkillReagentItemLink, i, j)), n = cnt }
        end
        list[#list + 1] = { name = name, d = DIFF[kind] or kind, can = avail, id = itemIdOf(safe(GetTradeSkillItemLink, i)), r = r }
      end
    end
  end
  if #list == 0 and C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs then
    local line = C_TradeSkillUI.GetBaseProfessionInfo and safe(C_TradeSkillUI.GetBaseProfessionInfo)
    if line then prof, rank, maxRank = line.professionName, line.skillLevel, line.maxSkillLevel end
    for _, rid in ipairs(safe(C_TradeSkillUI.GetAllRecipeIDs) or {}) do
      local ri = safe(C_TradeSkillUI.GetRecipeInfo, rid)
      if ri and ri.learned ~= false then
        local sch = C_TradeSkillUI.GetRecipeSchematic and safe(C_TradeSkillUI.GetRecipeSchematic, rid, false)
        local r = {}
        for _, slot in ipairs((sch and sch.reagentSlotSchematics) or {}) do
          local rg = slot.reagents and slot.reagents[1]
          if rg and rg.itemID and slot.reagentType ~= 0 then   -- 0 = optional/modifying slot (retail); Classic has none
            r[#r + 1] = { id = rg.itemID, name = safe(GetItemInfo, rg.itemID), n = slot.quantityRequired }
          end
        end
        local d = ri.relativeDifficulty; if d == nil then d = ri.difficulty end
        list[#list + 1] = { name = ri.name, d = DIFF[d] or tostring(d), can = ri.numAvailable,
                            id = sch and sch.outputItemID, r = r }
      end
    end
  end
  if not prof or #list == 0 then return end
  GrimoireSyncDB.crafts = GrimoireSyncDB.crafts or {}
  GrimoireSyncDB.crafts[prof] = { rank = rank, max = maxRank, t = time(), list = list }
end

-- One-off API probe: which talent/profession functions exist on this client and what they return.
-- Written to GrimoireSyncDB.probe so the right scanner can be picked (Forever's talents came back empty).
local function probe()
  local out = {}
  for _, k in ipairs({ "GetNumTalentTabs", "GetTalentTabInfo", "GetNumTalents", "GetTalentInfo", "UnitCharacterPoints",
                       "GetUnspentTalentPoints", "GetActiveTalentGroup", "GetNumSkillLines", "GetSkillLineInfo",
                       "GetProfessions", "GetProfessionInfo", "C_SpecializationInfo", "C_ClassTalents", "C_Traits",
                       "C_SpellBook", "C_TradeSkillUI", "C_Container", "C_Item", "C_TooltipInfo", "C_Talent" }) do
    out[k] = type(_G[k])
  end
  out.numTalentTabs = safe(GetNumTalentTabs)
  out.numTalentTabsInspectFalse = safe(GetNumTalentTabs, false, false)
  out.tab1 = { safe(GetTalentTabInfo, 1) }
  out.talent11 = { safe(GetTalentInfo, 1, 1) }
  out.numSkillLines = safe(GetNumSkillLines)
  out.skill1 = { safe(GetSkillLineInfo, 1) }
  out.profs = { safe(GetProfessions) }
  out.charPoints = { safe(UnitCharacterPoints, "player") }
  if C_ClassTalents and C_ClassTalents.GetActiveConfigID then out.configID = safe(C_ClassTalents.GetActiveConfigID) end
  -- list members of the talent namespaces that exist, so the right call can be written without guessing
  for _, ns in ipairs({ "C_ClassTalents", "C_Traits", "C_SpecializationInfo", "C_Talent" }) do
    if type(_G[ns]) == "table" then
      local names = {}
      for k in pairs(_G[ns]) do names[#names + 1] = k end
      table.sort(names); out[ns .. "_fns"] = table.concat(names, ",")
    end
  end
  GrimoireSyncDB.probe = out
end



-- Forever has no Classic talent API (probe, Nov 7: GetTalentTabInfo = nil); talents live in the modern
-- trait system. Walk the active config's tree(s): node -> active entry -> definition -> spell name.
-- Tabs are grouped by subtree when the client uses them, else everything is one "Talents" tab.
local function spellName(id)
  if not id then return end
  if C_Spell and C_Spell.GetSpellName then return safe(C_Spell.GetSpellName, id) end
  if C_Spell and C_Spell.GetSpellInfo then local i = safe(C_Spell.GetSpellInfo, id); return i and i.name end
  if GetSpellInfo then return (safe(GetSpellInfo, id)) end
end
local function scanTraits()
  if not (C_ClassTalents and C_ClassTalents.GetActiveConfigID and C_Traits and C_Traits.GetConfigInfo) then return end
  local configID = safe(C_ClassTalents.GetActiveConfigID)
  local cfg = configID and safe(C_Traits.GetConfigInfo, configID)
  if not cfg or not cfg.treeIDs then return end
  local out, groups, order, sample = { tabs = {}, ranks = {}, free = 0 }, {}, {}, nil
  -- Full tree as the client has it (every talent, not just spent ones), so the page's talent plan can be
  -- checked against Forever's real names, max ranks, positions and tooltips instead of Classic memory.
  local tree = {}
  for _, treeID in ipairs(cfg.treeIDs) do
    for _, nodeID in ipairs(safe(C_Traits.GetTreeNodes, treeID) or {}) do
      local node = safe(C_Traits.GetNodeInfo, configID, nodeID)
      if node and not sample then
        -- keep one node's field names in the probe, to refine tab grouping later
        local keys = {}; for k in pairs(node) do keys[#keys + 1] = k end; table.sort(keys)
        sample = table.concat(keys, ",")
      end
      local rank = node and (node.activeRank or node.currentRank or 0) or 0
      local entryID = node and ((node.activeEntry and node.activeEntry.entryID) or (node.entryIDs and node.entryIDs[1]))
      if node and node.isVisible ~= false and entryID then
        local e = safe(C_Traits.GetEntryInfo, configID, entryID)
        local d = e and e.definitionID and safe(C_Traits.GetDefinitionInfo, e.definitionID)
        local sid = d and (d.spellID or d.overriddenSpellID)
        local nm = d and (d.overrideName or spellName(sid))
        if nm then
          local req = {}
          for _, edge in ipairs(node.visibleEdges or {}) do req[#req + 1] = edge.targetNode end
          local desc = C_Traits.GetTraitDescription and safe(C_Traits.GetTraitDescription, entryID, math.max(1, rank))
          tree[#tree + 1] = { id = nodeID, name = nm, spell = sid, max = node.maxRanks, rank = rank,
                              x = node.posX, y = node.posY, to = req, desc = desc }
        end
      end
      if rank > 0 and entryID then
        local entry = safe(C_Traits.GetEntryInfo, configID, entryID)
        local def = entry and entry.definitionID and safe(C_Traits.GetDefinitionInfo, entry.definitionID)
        local name = def and (def.overrideName or spellName(def.spellID or def.overriddenSpellID))
        if name then out.ranks[name] = (out.ranks[name] or 0) + rank end
        local g = (node.subTreeID and node.subTreeID ~= 0) and node.subTreeID or "all"
        if not groups[g] then groups[g] = 0; order[#order + 1] = g end
        groups[g] = groups[g] + rank
      end
    end
    -- unspent points: the tree's currency (quantity = what's left to spend)
    for _, cur in ipairs(safe(C_Traits.GetTreeCurrencyInfo, configID, treeID, false) or {}) do
      out.free = out.free + (cur.quantity or 0)
    end
  end
  for _, g in ipairs(order) do
    local nm = "Talents"
    if g ~= "all" and C_Traits.GetSubTreeInfo then
      local st = safe(C_Traits.GetSubTreeInfo, configID, g); nm = st and st.name or ("Tree " .. g)
    end
    out.tabs[#out.tabs + 1] = { name = nm, spent = groups[g] }
  end
  if #out.tabs == 0 then out.tabs[1] = { name = "Talents", spent = 0 } end
  local _, cls = safe(UnitClass, "player")
  if cls and #tree > 0 then
    GrimoireSyncDB.tree = GrimoireSyncDB.tree or {}
    GrimoireSyncDB.tree[cls] = { time = time(), nodes = tree }
  end
  GrimoireSyncDB.probe = GrimoireSyncDB.probe or {}
  GrimoireSyncDB.probe.traitNodeFields = sample
  GrimoireSyncDB.probe.traitTrees = #cfg.treeIDs
  return out
end

-- Talents: { tabs = { {name=, spent=} ... }, ranks = { ["Talent Name"] = rank }, free = unspent points }.
-- Only talents with at least one point are listed, to keep the file small.
local function scanTalents()
  local out = { tabs = {}, ranks = {} }
  local nTabs = safe(GetNumTalentTabs) or 0
  for t = 1, nTabs do
    local a, b, c = safe(GetTalentTabInfo, t)
    -- Classic returns (name, icon, pointsSpent); newer clients return (id, name, desc, icon, pointsSpent).
    local tabName, spent = a, c
    if type(a) == "number" then tabName = b; spent = select(5, safe(GetTalentTabInfo, t)) end
    out.tabs[#out.tabs + 1] = { name = tabName, spent = tonumber(spent) or 0 }
    for i = 1, safe(GetNumTalents, t) or 0 do
      local name, _, _, _, rank = safe(GetTalentInfo, t, i)
      if name and (rank or 0) > 0 then out.ranks[name] = rank end
    end
  end
  out.free = safe(UnitCharacterPoints, "player")
  if nTabs == 0 then return scanTraits() or out end
  return out
end

-- Every spell in the spellbook with its highest known rank ("Rank 3" -> 3; no rank -> 1).
local function scanSpells()
  local out = {}
  eachBookSpell(function(name, sub)
    local r = tonumber(sub and sub:match("(%d+)")) or 1
    if r > (out[name] or 0) then out[name] = r end
  end)
  return out
end

local function countCompletedQuests()
  -- Forever may only ship the modern API; try the old global first, then C_QuestLog.
  local t = safe(GetQuestsCompleted)
  if type(t) ~= "table" and C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs then
    t = safe(C_QuestLog.GetAllCompletedQuestIDs)
  end
  if type(t) ~= "table" then return nil end
  local c, ids = 0, {}
  -- Old API: {[questId]=true}; modern API: {questId, ...}. Accept both shapes.
  for k, v in pairs(t) do
    c = c + 1
    local id = (v == true) and k or v
    if type(id) == "number" then ids[#ids + 1] = id end
  end
  table.sort(ids)
  -- One comma string, not a table: keeps SavedVariables small and lets tools/quest-data.mjs read it with one regex.
  -- The page uses it to rank zones by quests you have NOT done yet ("where to go next").
  return c, table.concat(ids, ",")
end


-- ---------- inventory (for the page's Item worth calculator) ----------
-- Each item is recorded with its tooltip lines, so the page parses stats itself (easier to fix the
-- parser on the page than to ship a new addon). Red tooltip text (wrong class, armor type, level)
-- is prefixed with "!" so the page knows what this character can't use. A right-hand column
-- (armor type, weapon speed) follows a tab.
local GetItemInfo = GetItemInfo or (C_Item and C_Item.GetItemInfo)
-- Forever (1.60) only has the C_Item version of this one; without the fallback the shopping list silently did nothing.
local GetItemInfoInstant = GetItemInfoInstant or (C_Item and C_Item.GetItemInfoInstant)
local tip
local tipCache = {}   -- link -> lines; item links are stable within a session
local function tipLines(link)
  if tipCache[link] then return tipCache[link] end
  if not tip then
    tip = CreateFrame("GameTooltip", "GrimoireSyncTip", nil, "GameTooltipTemplate")
  end
  tip:SetOwner(WorldFrame, "ANCHOR_NONE")
  tip:ClearLines()
  if not pcall(tip.SetHyperlink, tip, link) then return {} end
  local out = {}
  local function red(fs) local r, g, b = fs:GetTextColor(); return r > .9 and g < .3 and b < .3 end
  for i = 2, math.min(tip:NumLines() or 0, 30) do
    local L, R = _G["GrimoireSyncTipTextLeft" .. i], _G["GrimoireSyncTipTextRight" .. i]
    local lt = L and L:GetText()
    if lt and lt ~= "" then
      local line = (red(L) and "!" or "") .. lt
      local rt = R and R:IsShown() and R:GetText()
      if rt and rt ~= "" then line = line .. "\t" .. (red(R) and "!" or "") .. rt end
      out[#out + 1] = line
    end
  end
  tip:Hide()
  -- Only cache once the item data is in (an uncached item shows a near-empty tooltip).
  if #out > 0 and GetItemInfo(link) then tipCache[link] = out end
  return out
end

-- ---- Auction House prices (0.7; scan reworked in 0.9) ----
-- GrimoireSyncDB.ah = { full = time of last full scan, t = last update, n = items priced, listings,
--                       p = { [itemID] = lowest buyout per unit, copper }, at = { [itemID] = when that price was seen } }
-- READ-ONLY by design: it only reads listings Blizzard already sends to the AH window. Nothing here bids,
-- buys, posts or cancels (those need a hardware click anyway).
-- How the full scan works, and why (sources: warcraft.wiki.gg C_AuctionHouse.ReplicateItems / GetReplicateItemInfo,
-- and forever-crafter's Scanner.lua, an addon written for this same Forever client):
--   * ReplicateItems() is throttled to one successful call per 15 min, account-wide.
--   * REPLICATE_ITEM_LIST_UPDATE can arrive in parts, so reading starts 2s after the LAST one (0.7-0.8 read on the first).
--   * Listings are read 2000 per frame (C_Timer.After(0)) so a big AH doesn't freeze the game.
--   * Index base isn't documented for Forever: read 0..n and skip empty slots.
--   * Only count/buyout/itemID are reliable right away; names load later (handled by the shopping pass below itemRec).
local function ahDB()
  GrimoireSyncDB.ah = GrimoireSyncDB.ah or {}
  local db = GrimoireSyncDB.ah
  db.p = db.p or {}; db.at = db.at or {}
  return db
end
-- Store a batch of {itemID = unit price}. Each batch is the current market for those items, so it replaces older prices.
local function ahStore(mins)
  local db, now, n = ahDB(), time(), 0
  for id, u in pairs(mins) do db.p[id] = math.floor(u + 0.5); db.at[id] = now; n = n + 1 end
  if n > 0 then
    db.t = now
    local c = 0; for _ in pairs(db.p) do c = c + 1 end
    db.n = c
  end
  return n
end
local function ahMin(mins, id, total, count)
  if not id or not total or total <= 0 then return end
  local u = total / math.max(count or 1, 1)
  if not mins[id] or u < mins[id] then mins[id] = u end
end
local function ahSay(msg) print("|cff8fdc5aGrimoire Sync|r " .. msg) end

-- Shopping candidates: what the Market card can recommend. classID/subclassID (Classic numbering, GetItemInfoInstant):
-- 0 Consumable (1 potion), 1 Container (0 bag, 1 soul bag), 2 Weapon, 4 Armor, 7 Tradeskill (9 herb).
local GEAR_OK = {
  WARLOCK = { [4] = { [0] = true, [1] = true }, [2] = { [7] = true, [10] = true, [15] = true, [19] = true } },
  PALADIN = { [4] = { [0] = true, [1] = true, [2] = true, [3] = true, [4] = true, [6] = true, [7] = true },
              [2] = { [0] = true, [1] = true, [4] = true, [5] = true, [6] = true, [7] = true, [8] = true } },
}
local SKIP_LOC = { [""] = true, INVTYPE_BODY = true, INVTYPE_TABARD = true, INVTYPE_AMMO = true, INVTYPE_QUIVER = true, INVTYPE_BAG = true }
local function shopCat(id, cls)
  if not GetItemInfoInstant then return end
  local _, _, _, loc, _, classID, subID = safe(GetItemInfoInstant, id)
  if not classID then return end
  if classID == 1 and (subID == 0 or subID == 1) then return "b" end
  if classID == 0 and subID == 1 then return "p" end
  if classID == 7 and subID == 9 then return "h" end
  local ok = GEAR_OK[cls] and GEAR_OK[cls][classID]
  if ok and ok[subID] and not SKIP_LOC[loc or ""] then return "g" end
end

local ahOpen, ahState, ahKind, ahUpdates = false, "idle", nil, 0   -- ahState: idle | waiting | reading
local ahShopBegin   -- assigned after itemRec: turns candidates into full item records
local AH_BATCH = 2000

-- Reads the whole result list in batches: prices for every item + shopping candidates, then hands off.
local function ahRead()
  if ahState ~= "waiting" then return end
  ahState = "reading"
  local modern = ahKind == "modern"
  local total = modern and (safe(C_AuctionHouse.GetNumReplicateItems) or 0) or (safe(GetNumAuctionItems, "list") or 0)
  if total <= 0 then ahState = "idle"; ahSay("the scan came back empty (the 15-minute limit, most likely). Try again later.") return end
  local _, cls = safe(UnitClass, "player")
  local L = safe(UnitLevel, "player") or 1
  local money = math.max(safe(GetMoney) or 0, 10000)
  local mins, cands, count = {}, {}, 0
  local i, last = (modern and 0 or 1), total
  ahSay(("reading %d auctions..."):format(total))
  local function step()
    if not ahOpen then ahState = "idle"; ahSay("AH closed before the scan finished; nothing saved. Scan again in 15 min.") return end
    local stop = math.min(i + AH_BATCH - 1, last)
    while i <= stop do
      local r
      if modern then r = { safe(C_AuctionHouse.GetReplicateItemInfo, i) } else r = { safe(GetAuctionItemInfo, "list", i) } end
      local cnt, q, lvl, buyout, id = r[3], r[4], r[6], r[10], r[17]
      if id and buyout and buyout > 0 then
        count = count + 1
        local unit = buyout / math.max(cnt or 1, 1)
        if not mins[id] or unit < mins[id] then mins[id] = unit end
        -- Candidate: affordable, not grey. The level window (loose: lvl means item level on the modern AH) only
        -- applies to gear and potions; herbs and bags are low item level but still worth listing (0.9 lost them).
        if unit <= money and (q == nil or q >= 1) then
          local cat = shopCat(id, cls)
          if cat and (cat == "b" or cat == "h" or not lvl or lvl == 0 or (lvl <= L + 10 and lvl >= L - 12)) then
            local link = modern and safe(C_AuctionHouse.GetReplicateItemLink, i) or safe(GetAuctionItemLink, "list", i)
            local key = link or ("id:" .. id)
            local c = cands[key]
            if not c or unit < c.p then cands[key] = { id = id, link = link, cat = cat, p = unit } end
          end
        end
      end
      i = i + 1
    end
    if i <= last then C_Timer.After(0, function() local ok, err = pcall(step) if not ok then ahState = "idle"; ahSay("scan failed: " .. tostring(err)) end end) return end
    ahState = "idle"
    local items = ahStore(mins)
    local db = ahDB(); db.full = time(); db.listings = count
    ahSay(("scanned %d auctions, %d items priced."):format(count, items))
    if ahShopBegin then
      local ok, err = pcall(ahShopBegin, cands, cls, L)
      if not ok then GrimoireSyncDB.ahShopDbg = { t = time(), err = tostring(err) }; ahSay("shopping list failed: " .. tostring(err)) end
    end
  end
  local ok, err = pcall(step)
  if not ok then ahState = "idle"; ahSay("scan failed: " .. tostring(err)) end
end

local function ahStartScan()
  if not ahOpen then ahSay("open the Auction House first, then type /grimoire scan.") return end
  if ahState ~= "idle" then ahSay("a scan is already running.") return end
  if not (C_Timer and C_Timer.After) then ahSay("this client has no C_Timer; full scan not supported.") return end
  if C_AuctionHouse and C_AuctionHouse.ReplicateItems then
    ahKind = "modern"
    if not pcall(C_AuctionHouse.ReplicateItems) then ahSay("this client refused the full scan.") return end
  elseif QueryAuctionItems and CanSendAuctionQuery then
    local _, canAll = safe(CanSendAuctionQuery)
    if not canAll then ahSay("full scan is on cooldown (one every 15 minutes). Browsing still records prices.") return end
    ahKind = "classic"
    if not pcall(QueryAuctionItems, "", nil, nil, 0, nil, nil, true) then ahSay("this client refused the full scan.") return end
  else
    ahSay("this client has no full-scan API. Prices from what you browse are still recorded.") return
  end
  ahState, ahUpdates = "waiting", 0
  ahSay("scan requested. Keep the Auction House open until it says done (up to a minute).")
  -- No update at all within 60s: read whatever is there, or report the throttle.
  C_Timer.After(60, function()
    if ahState ~= "waiting" then return end
    local n = ahKind == "modern" and (safe(C_AuctionHouse.GetNumReplicateItems) or 0) or 0
    if n > 0 then ahRead() else ahState = "idle"; ahSay("no answer from the AH, probably the 15-minute limit. Try again later.") end
  end)
end

-- Passive capture from normal browsing/searching on the modern AH (only when no full scan is running).
local function ahBrowse()
  local res = safe(C_AuctionHouse.GetBrowseResults); if type(res) ~= "table" then return end
  local mins = {}
  for _, r in ipairs(res) do
    local id = r.itemKey and r.itemKey.itemID
    if id and r.minPrice and r.minPrice > 0 then ahMin(mins, id, r.minPrice, 1) end
  end
  ahStore(mins)
end
local function ahCommodity(id)
  local r = id and safe(C_AuctionHouse.GetCommoditySearchResultInfo, id, 1)   -- results come sorted, cheapest first
  if r and r.unitPrice then ahStore({ [id] = r.unitPrice }) end
end
local function ahItemSearch(key)
  if type(key) ~= "table" or not key.itemID then return end
  local n, best = safe(C_AuctionHouse.GetNumItemSearchResults, key) or 0, nil
  for i = 1, math.min(n, 50) do
    local r = safe(C_AuctionHouse.GetItemSearchResultInfo, key, i)
    local b = r and r.buyoutAmount
    if b and b > 0 and (not best or b < best) then best = b end
  end
  if best then ahStore({ [key.itemID] = best }) end
end
local function ahClassicPage()
  local mins = {}
  for i = 1, safe(GetNumAuctionItems, "list") or 0 do
    local _, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, id = safe(GetAuctionItemInfo, "list", i)
    ahMin(mins, id, buyout, count)
  end
  ahStore(mins)
end

local AH_EVENTS = { REPLICATE_ITEM_LIST_UPDATE = true, AUCTION_ITEM_LIST_UPDATE = true,
                    AUCTION_HOUSE_BROWSE_RESULTS_UPDATED = true, AUCTION_HOUSE_BROWSE_RESULTS_ADDED = true,
                    COMMODITY_SEARCH_RESULTS_UPDATED = true, ITEM_SEARCH_RESULTS_UPDATED = true }
local function ahEvent(event, arg1)
  if event == "AUCTION_HOUSE_SHOW" then ahOpen = true return end
  if event == "AUCTION_HOUSE_CLOSED" then ahOpen = false; if ahState == "waiting" then ahState = "idle" end return end
  if event == "REPLICATE_ITEM_LIST_UPDATE" then
    -- Also fires ~2000x per frame while item data caches during reading: only the waiting state cares.
    if ahState == "waiting" and ahKind == "modern" then
      ahUpdates = ahUpdates + 1
      local mine = ahUpdates
      C_Timer.After(2, function() if mine == ahUpdates then ahRead() end end)
    end
    return
  end
  if event == "AUCTION_ITEM_LIST_UPDATE" then
    -- Old AH: the getAll answer arrives in one go; outside a scan, one search page = current market for those items.
    if ahKind == "classic" and ahState == "waiting" then ahRead() elseif ahState == "idle" then ahClassicPage() end
    return
  end
  if ahState ~= "idle" then return end
  if event == "COMMODITY_SEARCH_RESULTS_UPDATED" then ahCommodity(arg1) return end
  if event == "ITEM_SEARCH_RESULTS_UPDATED" then ahItemSearch(arg1) return end
  ahBrowse()
end

-- Scanned price for one item (copper per unit) and when it was seen, for itemRec().
local function ahPriceOf(id)
  local db = GrimoireSyncDB.ah
  if id and db and db.p and db.p[id] then return db.p[id], db.at and db.at[id] end
end

-- One item record. bound comes from the container API (Soulbound isn't in a hyperlink tooltip).
local function itemRec(link, count, bound)
  local name, _, quality, ilvl, reqLevel, itype, subType, _, equipLoc, tex, sellPrice = safe(GetItemInfo, link)
  local id = tonumber(link:match("item:(%d+)"))
  local r = { id = id, n = count or 1, name = name, q = quality, ilvl = ilvl, req = reqLevel,
              type = itype, sub = subType, loc = equipLoc, sell = sellPrice, bound = bound and true or nil,
              tex = tonumber(tex),   -- icon file id: the page builds the icon URL from it (Wowhead lacks Forever items)
              tip = tipLines(link) }
  -- Auction price per unit (copper): our own AH scan first (aht = when seen), else Auctionator or TSM if installed.
  r.ah, r.aht = ahPriceOf(id)
  if not r.ah and id and Auctionator and Auctionator.API and Auctionator.API.v1 then
    r.ah = safe(Auctionator.API.v1.GetAuctionPriceByItemLink, "GrimoireSync", link)
        or safe(Auctionator.API.v1.GetAuctionPriceByItemID, "GrimoireSync", id)
  end
  if not r.ah and TSM_API and TSM_API.GetCustomPriceValue and TSM_API.ToItemString then
    local is = safe(TSM_API.ToItemString, link)
    r.ah = is and safe(TSM_API.GetCustomPriceValue, "DBMarket", is) or nil
  end
  return r
end

-- ---- AH shopping data (0.8; loading reworked in 0.9) ----
-- Turns scan candidates into full item records (name, tooltip, icon, exact cheapest listing) for the page's Market
-- card: gear this class can wear near its level, bags (tooltip gives the slot count), potions, herbs.
-- Stored per class: GrimoireSyncDB.ahShop[classFile] = { t, lvl, items = { itemRec + cat } }.
-- Item data loads asynchronously (warcraft.wiki.gg ItemMixin: some items never answer), so: request every item,
-- then build records 100 per frame; items still without a name are re-requested and retried every 5s, up to
-- 12 rounds (~1 min). Progress is saved after each round, so a /reload at any time sends what is there.
-- 0.8.x failed here: it gave up after one try at 6s and kept 0 of 2825. A link that never resolves now falls back
-- to the plain item ID (loses a random-suffix name like "of the Owl", keeps the item and its price).
-- GrimoireSyncDB.ahShopDbg records counts and one probe so a failure can be read from the file.
local SHOP_MAX = 400   -- trim above this (the saved file is pushed to the public repo on every sync)
ahShopBegin = function(cands, cls, L)
  local list = {}
  for _, c in pairs(cands) do list[#list + 1] = c end
  if #list == 0 then ahSay("shopping list: no matching listings.") return end
  local function request(c)
    if C_Item and C_Item.RequestLoadItemDataByID then safe(C_Item.RequestLoadItemDataByID, c.id) end
    if c.link then safe(GetItemInfo, c.link) end
    safe(GetItemInfo, c.id)
  end
  for _, c in ipairs(list) do request(c) end
  local c1 = list[1]
  local dbg = { t = time(), cand = #list, probe = { link = c1.link, id = c1.id } }
  GrimoireSyncDB.ahShopDbg = dbg
  ahSay(("shopping list: loading %d items, up to a minute. You can close the AH and keep playing."):format(#list))

  local items, pending, tries = {}, list, 0
  local function build(c)
    local r = c.link and itemRec(c.link, 1)
    if not (r and r.name) then
      local _, lk = safe(GetItemInfo, c.id)
      if lk then r = itemRec(lk, 1) end
    end
    return r and r.name and r or nil
  end
  local function save()
    -- Size caps with separate budgets, so neither crowds out the other (a big-AH test lost all gear to herbs):
    -- gear: per slot type the 25 highest item levels (cheaper first on ties); the page scores them with your stat
    -- weights, and keeping the cheapest instead (0.9) dropped the real upgrades. Bags/potions/herbs: the 150 cheapest.
    if #items > SHOP_MAX then
      local gear, other, perLoc, keep = {}, {}, {}, {}
      for _, r in ipairs(items) do if r.cat == "g" then gear[#gear + 1] = r else other[#other + 1] = r end end
      table.sort(gear, function(a, b) if (a.ilvl or 0) ~= (b.ilvl or 0) then return (a.ilvl or 0) > (b.ilvl or 0) end return a.ah < b.ah end)
      table.sort(other, function(a, b) return a.ah < b.ah end)
      for _, r in ipairs(gear) do
        local k = r.loc or "?"
        perLoc[k] = (perLoc[k] or 0) + 1
        if perLoc[k] <= 25 then keep[#keep + 1] = r end
      end
      for k = 1, math.min(#other, 150) do keep[#keep + 1] = other[k] end
      items = keep
    end
    GrimoireSyncDB.ahShop = GrimoireSyncDB.ahShop or {}
    if cls then GrimoireSyncDB.ahShop[cls] = { t = time(), lvl = L, items = items } end
  end
  local function fail(err) dbg.err = tostring(err); ahSay("shopping list failed: " .. tostring(err)) end
  local round
  round = function()
    tries = tries + 1
    if tries == 1 then   -- what the first candidate resolves to, for debugging from the saved file
      dbg.probe.byLink = c1.link and (safe(GetItemInfo, c1.link)) or nil
      dbg.probe.byId = (safe(GetItemInfo, c1.id))
    end
    local still, i = {}, 1
    local step
    step = function()
      local stop = math.min(i + 99, #pending)
      for k = i, stop do
        local c = pending[k]
        local r = build(c)
        if not r then still[#still + 1] = c; request(c)
        else
          local req = r.req or 0
          -- Gear: required level up to 3 above you (buy ahead), and not junk from 6+ levels ago. Potions: drinkable soon.
          local keep = (c.cat ~= "g" or (req <= L + 3 and (req >= L - 6 or (r.ilvl or 0) >= L)))
                       and not (c.cat == "p" and req > L + 3)
          if keep then r.cat = c.cat; r.ah = math.floor(c.p + 0.5); r.aht = time(); items[#items + 1] = r end
        end
      end
      i = stop + 1
      if i <= #pending then C_Timer.After(0, function() local ok, err = pcall(step) if not ok then fail(err) end end) return end
      pending = still
      save()
      dbg.tries, dbg.left, dbg.kept = tries, #still, #items
      if #still > 0 and tries < 12 then
        C_Timer.After(5, function() local ok, err = pcall(round) if not ok then fail(err) end end)
      else
        ahSay(("shopping list ready: %d items (gear, bags, potions, herbs)%s. Type /reload to send it to the site.")
          :format(#items, #still > 0 and (", " .. #still .. " never loaded") or ""))
      end
    end
    step()
  end
  C_Timer.After(3, function() local ok, err = pcall(round) if not ok then fail(err) end end)
end

-- Container API moved into C_Container in newer clients; support both shapes.
local function slotInfo(bag, slot)
  if C_Container and C_Container.GetContainerItemInfo then
    local t = safe(C_Container.GetContainerItemInfo, bag, slot)
    if t then return t.hyperlink, t.stackCount, t.isBound end
    return
  end
  local _, count, _, _, _, _, link, _, _, _, bound = safe(GetContainerItemInfo, bag, slot)
  return link, count, bound
end
local function numSlots(bag)
  if C_Container and C_Container.GetContainerNumSlots then return safe(C_Container.GetContainerNumSlots, bag) or 0 end
  return safe(GetContainerNumSlots, bag) or 0
end

local function scanBags(bags)
  local out = {}
  for _, bag in ipairs(bags) do
    for slot = 1, numSlots(bag) do
      local link, count, bound = slotInfo(bag, slot)
      if link then
        local r = itemRec(link, count, bound); r.bag = bag
        out[#out + 1] = r
      end
    end
  end
  return out
end

local function scanGear()
  local out = {}
  for slot = 1, 19 do
    local link = safe(GetInventoryItemLink, "player", slot)
    if link then out[tostring(slot)] = itemRec(link, 1, true) end
  end
  return out
end

-- Bank is only readable while the bank window is open, so it's kept per class between visits.
local function scanBank()
  local _, classFile = safe(UnitClass, "player")
  if not classFile then return end
  local bags = { -1 }
  for b = (NUM_BAG_SLOTS or 4) + 1, (NUM_BAG_SLOTS or 4) + (NUM_BANKBAGSLOTS or 6) do bags[#bags + 1] = b end
  GrimoireSyncDB.bank = GrimoireSyncDB.bank or {}
  GrimoireSyncDB.bank[classFile] = { time = time(), items = scanBags(bags) }
end

local invState
local probed
local function scanInventory()
  if not probed then probed = true; pcall(probe) end
  local bags = {}
  for b = 0, NUM_BAG_SLOTS or 4 do bags[#bags + 1] = b end
  local bagInfo = {}
  for _, b in ipairs(bags) do
    local name = b == 0 and "Backpack" or (C_Container and C_Container.GetBagName and safe(C_Container.GetBagName, b)) or (GetBagName and safe(GetBagName, b))
    local free, fam
    if C_Container and C_Container.GetContainerNumFreeSlots then free, fam = safe(C_Container.GetContainerNumFreeSlots, b)
    else free, fam = safe(GetContainerNumFreeSlots, b) end
    local size = numSlots(b)
    if size > 0 then bagInfo[#bagInfo + 1] = { bag = b, name = name, size = size, free = free, fam = fam } end
  end
  invState = { time = time(), bags = scanBags(bags), gear = scanGear(), bagInfo = bagInfo }
end

local pendingLevel -- PLAYER_LEVEL_UP passes the new level before UnitLevel updates

-- Where the player stands: uiMapID, its name ("Orgrimmar") and x/y in 0-100 map coords (1 decimal).
-- nil inside instances, where the map API has no position.
local function playerPos()
  if not (C_Map and C_Map.GetBestMapForUnit and C_Map.GetPlayerMapPosition) then return nil end
  local id = safe(C_Map.GetBestMapForUnit, "player"); if not id then return nil end
  local p = safe(C_Map.GetPlayerMapPosition, id, "player"); if not p then return nil end
  local x, y = p.x, p.y
  if (not x) and p.GetXY then x, y = p:GetXY() end
  if not x or (x == 0 and y == 0) then return nil end
  local info = safe(C_Map.GetMapInfo, id)
  return { map = id, name = info and info.name, x = math.floor(x * 1000 + 0.5) / 10, y = math.floor(y * 1000 + 0.5) / 10 }
end

-- NPCs you interact with (trainer, vendor, bank, flight master, AH, stable, titled gossip NPCs), so the page
-- can pin their real Forever positions on the city/zone maps. Account-wide: both characters fill one list.
local npcTip
local function npcTitle()
  if C_TooltipInfo and C_TooltipInfo.GetUnit then
    local d = safe(C_TooltipInfo.GetUnit, "npc")
    local l = d and d.lines and d.lines[2]
    if l and l.leftText then return l.leftText end
  end
  npcTip = npcTip or CreateFrame("GameTooltip", "GrimoireSyncNpcTip", nil, "GameTooltipTemplate")
  npcTip:SetOwner(WorldFrame, "ANCHOR_NONE"); npcTip:ClearLines(); pcall(npcTip.SetUnit, npcTip, "npc")
  local fs = _G["GrimoireSyncNpcTipTextLeft2"]
  return fs and fs:GetText()
end
local NPC_EVENTS = { TRAINER_SHOW = "t", MERCHANT_SHOW = "v", BANKFRAME_OPENED = "b", TAXIMAP_OPENED = "f",
                     AUCTION_HOUSE_SHOW = "a", PET_STABLE_SHOW = "s", GOSSIP_SHOW = "n" }
local function noteNpc(event)
  local name = safe(UnitName, "npc"); if not name then return end
  local pos = playerPos(); if not pos or not pos.name then return end   -- you stand next to them: close enough
  local title = npcTitle()
  if title and (title:match("^Level ") or title:match("^%?%?")) then title = nil end   -- no <title> line
  local kind = NPC_EVENTS[event]
  if kind == "n" and not title then return end   -- plain quest givers would only clutter the map
  GrimoireSyncDB.npcs = GrimoireSyncDB.npcs or {}
  GrimoireSyncDB.npcs[name .. "@" .. pos.name] = { name = name, title = title, k = kind, map = pos.name, x = pos.x, y = pos.y, t = time() }
end

-- ---- Quest log (0.6) ----
-- scanQuestLog(): every quest in the log with its level, zone header, done state and objective progress.
-- Positions come from what you did, so they are real Forever coordinates:
--   qpos[id].got  = where you stood when you accepted it (the giver; often also the turn-in)
--   qpos[id].prog = up to 8 spots where an objective counter went up (where the mobs/items are)
-- If Questie is loaded, its database adds the turn-in NPC and objective spawns (Classic data, may be off).
local function questObjectives(qid, idx)
  local out = {}
  if C_QuestLog and C_QuestLog.GetQuestObjectives and qid then
    for _, o in ipairs(safe(C_QuestLog.GetQuestObjectives, qid) or {}) do
      out[#out + 1] = { text = o.text, done = o.finished and true or false, have = o.numFulfilled, need = o.numRequired, type = o.type }
    end
  end
  if #out == 0 and GetNumQuestLeaderBoards and idx then
    for j = 1, safe(GetNumQuestLeaderBoards, idx) or 0 do
      local text, typ, done = safe(GetQuestLogLeaderBoard, j, idx)
      if text then
        local have, need = text:match("(%d+)%s*/%s*(%d+)")
        out[#out + 1] = { text = text, done = done and true or false, have = tonumber(have), need = tonumber(need), type = typ }
      end
    end
  end
  return out
end

-- Questie (optional). Module and query names are from Questie's source; everything is pcall'd, so a
-- different Questie version just means no extra data.
local function questieDB()
  if not (QuestieLoader and QuestieLoader.ImportModule) then return end
  local db = safe(QuestieLoader.ImportModule, QuestieLoader, "QuestieDB")
  local zdb = safe(QuestieLoader.ImportModule, QuestieLoader, "ZoneDB")
  if db and db.QueryNPCSingle and db.QueryQuestSingle then return db, zdb end
end
-- Questie spawns are {[areaId] = {{x, y}, ...}}; keep up to `max` points from the zone with the most.
local function spawnPts(zdb, spawns, max, out)
  if type(spawns) ~= "table" then return end
  local bestA, bestN = nil, 0
  for a, pts in pairs(spawns) do if type(pts) == "table" and #pts > bestN then bestA, bestN = a, #pts end end
  if not bestA then return end
  local ui = zdb and zdb.GetUiMapIdByAreaId and safe(zdb.GetUiMapIdByAreaId, zdb, bestA)
  local info = ui and safe(C_Map.GetMapInfo, ui)
  if not (info and info.name) then return end
  local pts, step, n = spawns[bestA], math.max(1, math.floor(bestN / max)), 0
  for i = 1, #pts, step do
    local p = pts[i]
    if p and p[1] and p[1] >= 0 then
      out[#out + 1] = { map = info.name, x = math.floor(p[1] * 10 + 0.5) / 10, y = math.floor(p[2] * 10 + 0.5) / 10 }
      n = n + 1; if n >= max then break end
    end
  end
end
local function questieInfo(db, zdb, qid)
  local r = {}
  local fin = safe(db.QueryQuestSingle, qid, "finishedBy")
  local npc = fin and fin[1] and fin[1][1]
  if npc then
    local pts = {}
    spawnPts(zdb, safe(db.QueryNPCSingle, npc, "spawns"), 1, pts)
    if pts[1] then r.to = pts[1]; r.to.name = safe(db.QueryNPCSingle, npc, "name") end
  end
  local obj = safe(db.QueryQuestSingle, qid, "objectives")
  if type(obj) == "table" then
    local pts = {}
    for _, c in ipairs(obj[1] or {}) do spawnPts(zdb, safe(db.QueryNPCSingle, c[1], "spawns"), 4, pts) end
    for _, o in ipairs(obj[2] or {}) do if db.QueryObjectSingle then spawnPts(zdb, safe(db.QueryObjectSingle, o[1], "spawns"), 4, pts) end end
    for _, it in ipairs(obj[3] or {}) do
      if db.QueryItemSingle then
        for _, npcId in ipairs(safe(db.QueryItemSingle, it[1], "npcDrops") or {}) do
          spawnPts(zdb, safe(db.QueryNPCSingle, npcId, "spawns"), 3, pts); if #pts >= 10 then break end
        end
      end
    end
    if #pts > 0 then r.pts = pts end
  end
  return r
end

local questState, lastProgress = nil, {}
local function scanQuestLog()
  local list, header, collapsed = {}, nil, 0
  local n = (C_QuestLog and C_QuestLog.GetNumQuestLogEntries and safe(C_QuestLog.GetNumQuestLogEntries))
            or safe(GetNumQuestLogEntries) or 0
  local db, zdb = questieDB()
  GrimoireSyncDB.qpos = GrimoireSyncDB.qpos or {}
  local here = playerPos()
  for i = 1, n do
    local title, level, isHeader, isCollapsed, complete, qid
    local info = C_QuestLog and C_QuestLog.GetInfo and safe(C_QuestLog.GetInfo, i)
    if info then
      title, level, isHeader, isCollapsed, qid = info.title, info.level, info.isHeader, info.isCollapsed, info.questID
      if not isHeader and qid and C_QuestLog.IsComplete then complete = safe(C_QuestLog.IsComplete, qid) and 1 or nil end
      if not isHeader and qid and C_QuestLog.IsFailed and safe(C_QuestLog.IsFailed, qid) then complete = -1 end
    else
      local _
      title, level, _, isHeader, isCollapsed, complete, _, qid = safe(GetQuestLogTitle, i)
    end
    if isHeader then
      header = title
      if isCollapsed then collapsed = collapsed + 1 end   -- quests under a collapsed header aren't listed
    elseif title then
      local obj = questObjectives(qid, i)
      local q = { id = qid, title = title, level = level, zone = header, obj = obj,
                  done = complete == 1 or complete == true, failed = complete == -1 }
      -- Objective counter went up since the last scan: remember where you were (that's where it drops/spawns).
      if qid and here then
        local sum = 0; for _, o in ipairs(obj) do sum = sum + (tonumber(o.have) or 0) + (o.done and 1 or 0) end
        local qp = GrimoireSyncDB.qpos[qid] or {}
        if lastProgress[qid] and sum > lastProgress[qid] then
          qp.prog = qp.prog or {}
          table.insert(qp.prog, { map = here.name, x = here.x, y = here.y })
          if #qp.prog > 8 then table.remove(qp.prog, 1) end
        end
        lastProgress[qid] = sum
        GrimoireSyncDB.qpos[qid] = qp
      end
      if db and qid then
        local ok, qi = pcall(questieInfo, db, zdb, qid)
        if ok and qi then q.to, q.pts = qi.to, qi.pts end
      end
      list[#list + 1] = q
    end
  end
  -- Forget positions of quests that left the log (turned in or abandoned) so the file doesn't grow forever.
  local inLog = {}; for _, q in ipairs(list) do if q.id then inLog[q.id] = true end end
  for id in pairs(GrimoireSyncDB.qpos) do if not inLog[id] then GrimoireSyncDB.qpos[id] = nil end end
  for _, q in ipairs(list) do if q.id then q.pos = GrimoireSyncDB.qpos[q.id] end end
  questState = { t = time(), list = list, collapsed = collapsed, questie = db and true or false }
end
-- QUEST_ACCEPTED: you're standing at the giver. arg is questID on modern clients, log index on old ones.
local function noteQuestAccepted(a1, a2)
  local qid = (type(a2) == "number" and a2) or a1
  if not qid then return end
  if not a2 and GetQuestLogTitle and a1 and a1 < 100 then qid = select(8, safe(GetQuestLogTitle, a1)) or qid end
  local here = playerPos(); if not here then return end
  GrimoireSyncDB.qpos = GrimoireSyncDB.qpos or {}
  local qp = GrimoireSyncDB.qpos[qid] or {}
  qp.got = { map = here.name, x = here.x, y = here.y, npc = safe(UnitName, "npc") }
  GrimoireSyncDB.qpos[qid] = qp
end

local function snapshot(event)
  local _, classFile = safe(UnitClass, "player")
  local _, raceFile = safe(UnitRace, "player")
  local level = pendingLevel or safe(UnitLevel, "player")
  -- During logout (and sometimes very early at login) unit data reads as 0/empty. A snapshot taken then
  -- would overwrite good values with zeros, so skip it: the file still gets the last good snapshot.
  local xpMax = safe(UnitXPMax, "player")
  if (not xpMax or xpMax == 0) and (level or 0) < 60 then return end
  local nDone, qdone = countCompletedQuests()
  GrimoireSyncDB.last = {
    v = 1,
    -- name/realm are stripped by tools/sync.ps1 before anything is pushed to the public repo
    who = safe(UnitName, "player"),
    realm = safe(GetRealmName),
    class = classFile,
    race = raceFile,
    level = level,
    xp = safe(UnitXP, "player"),
    xpMax = xpMax,
    zone = safe(GetRealZoneText),
    subzone = safe(GetSubZoneText),
    pos = playerPos(),
    npcs = GrimoireSyncDB.npcs,
    money = safe(GetMoney),
    quests = nDone,
    qdone = qdone,   -- 1.4.1: completed quest ids "1,2,3" (per character; feeds the page's zone ranking)
    demons = scanDemons(),
    profs = scanProfessions(),
    profMax = profMax,
    crafts = GrimoireSyncDB.crafts,
    qlog = questState,
    talents = scanTalents(),
    spells = scanSpells(),
    pets = GrimoireSyncDB.pets,   -- 1.3: each demon's spells, read when it's summoned
    time = time(),
    inv = invState,
    -- AH scan summary only; the full price table stays in GrimoireSyncDB.ah (account-wide, read by the page too).
    ahInfo = GrimoireSyncDB.ah and { full = GrimoireSyncDB.ah.full, t = GrimoireSyncDB.ah.t, n = GrimoireSyncDB.ah.n } or nil,
  }
  -- SavedVariables are account-wide, so `last` gets overwritten by whichever character logged in last.
  -- Keep a copy per class too, so the Warlock and the Paladin each keep their own snapshot on the page.
  if classFile then
    GrimoireSyncDB.byClass = GrimoireSyncDB.byClass or {}
    GrimoireSyncDB.byClass[classFile] = GrimoireSyncDB.last
  end
end

-- ---- Pawn-style upgrade line on item tooltips (1.0) ----
-- Adds "Grimoire: +12% upgrade (Head)" to item tooltips (bags, loot, quest rewards, vendors, AH, chat links).
-- Same maths as the page: score = sum of stat x weight; % = (new - what it replaces) / what it replaces.
-- WEIGHTS mirror DEFAULT_WEIGHTS in index.html (keep them in sync); a Warlock's crit/hit come from liveWeights(). Weights you edit on the page stay on the page
-- (the addon can't read the browser). Display only: it never equips, sells or moves anything. /grimoire tips toggles it.
local WEIGHTS = {
  WARLOCK = { sta=.5, int=.4, spi=.45, sp=1, shadow=1, fire=.15, scrit=0, shit=0, mp5=1, hp5=.5, armor=.01, rdps=1.75, res=.05 },
  PALADIN = { sta=.5, int=.25, spi=.1, str=1, agi=.6, sp=.3, holy=.3, heal=.05, scrit=2, shit=2, crit=12, hit=12, ap=.5,
              mp5=.8, hp5=.5, armor=.02, mdps=7, res=.05 },
}
-- Paladin plate before 40 is still shown: the page's "keep for later" logic covers that case.
local CAN_WEAR = {
  WARLOCK = { Cloth=1, Miscellaneous=1, Daggers=1, Staves=1, ["One-Handed Swords"]=1, Wands=1, Wand=1, ["Fishing Poles"]=1 },
  PALADIN = { Cloth=1, Leather=1, Mail=1, Plate=1, Shields=1, Librams=1, Miscellaneous=1, ["One-Handed Maces"]=1,
              ["Two-Handed Maces"]=1, ["One-Handed Swords"]=1, ["Two-Handed Swords"]=1, ["One-Handed Axes"]=1,
              ["Two-Handed Axes"]=1, Polearms=1, ["Fishing Poles"]=1 },
}
local UP_SLOTS = { INVTYPE_HEAD={1}, INVTYPE_NECK={2}, INVTYPE_SHOULDER={3}, INVTYPE_CHEST={5}, INVTYPE_ROBE={5},
  INVTYPE_WAIST={6}, INVTYPE_LEGS={7}, INVTYPE_FEET={8}, INVTYPE_WRIST={9}, INVTYPE_HAND={10}, INVTYPE_FINGER={11,12},
  INVTYPE_TRINKET={13,14}, INVTYPE_CLOAK={15}, INVTYPE_WEAPON={16}, INVTYPE_WEAPONMAINHAND={16}, INVTYPE_2HWEAPON={16},
  INVTYPE_WEAPONOFFHAND={17}, INVTYPE_SHIELD={17}, INVTYPE_HOLDABLE={17}, INVTYPE_RANGED={18}, INVTYPE_RANGEDRIGHT={18},
  INVTYPE_THROWN={18}, INVTYPE_RELIC={18} }
local UP_NAMES = { [1]="Head", [2]="Neck", [3]="Shoulder", [5]="Chest", [6]="Waist", [7]="Legs", [8]="Feet", [9]="Wrist",
  [10]="Hands", [11]="Ring", [12]="Ring", [13]="Trinket", [14]="Trinket", [15]="Back", [16]="Main hand", [17]="Off hand", [18]="Ranged" }
-- Lua port of the page's STAT_RX, matched against the lower-cased line (Lua patterns have no /i).
-- First match wins, like the page, so the specific wordings come before the generic ones.
local STAT_PATS = {
  { "^%+(%d+) stamina$", "sta" }, { "^%+(%d+) intellect$", "int" }, { "^%+(%d+) spirit$", "spi" },
  { "^%+(%d+) strength$", "str" }, { "^%+(%d+) agility$", "agi" }, { "^(%d+) armor$", "armor" },
  { "damage and healing done by magical spells and effects by up to (%d+)", "sp" },
  { "spell power by up to (%d+)", "sp" }, { "spell power by (%d+)", "sp" },
  { "spell damage by up to (%d+)", "sp" }, { "spell damage by (%d+)", "sp" },
  { "^%+(%d+) spell power", "sp" }, { "^%+(%d+) spell damage", "sp" },
  { "damage done by shadow spells and effects by up to (%d+)", "shadow" }, { "^%+(%d+) shadow spell damage", "shadow" },
  { "damage done by fire spells and effects by up to (%d+)", "fire" }, { "^%+(%d+) fire spell damage", "fire" },
  { "damage done by holy spells and effects by up to (%d+)", "holy" },
  { "healing done by spells and effects by up to (%d+)", "heal" }, { "^%+(%d+) spell healing", "heal" }, { "^%+(%d+) healing", "heal" },
  { "critical strike with spells by (%d+)%%", "scrit" }, { "chance to hit with spells by (%d+)%%", "shit" },
  { "chance to get a critical strike by (%d+)%%", "crit" }, { "chance to hit by (%d+)%%", "hit" },
  { "%+(%d+) ranged attack power", "ap" }, { "%+(%d+) attack power", "ap" },
  { "restores (%d+) mana per 5 sec", "mp5" }, { "restores (%d+) health per 5 sec", "hp5" },
  { "^%+(%d+) shadow resistance$", "res" }, { "^%+(%d+) fire resistance$", "res" }, { "^%+(%d+) frost resistance$", "res" },
  { "^%+(%d+) nature resistance$", "res" }, { "^%+(%d+) arcane resistance$", "res" }, { "^%+(%d+) all resistances$", "res" },
}
local ENCH = { stamina="sta", intellect="int", spirit="spi", strength="str", agility="agi", armor="armor" }

-- Tooltip lines (from tipLines) -> stats table, plus whether something other than the level is red.
local function statsOf(lines)
  local st, blocked = {}, false
  for _, raw in ipairs(lines) do
    local left, right = raw:match("^([^\t]*)\t?(.*)$")
    local redL, redR = left:sub(1, 1) == "!", right:sub(1, 1) == "!"
    if redL then left = left:sub(2) end
    if (redL or redR) and not left:find("^Requires Level") then blocked = true end
    local L = left:lower()
    local dps = L:match("%((%d+%.?%d*) damage per second%)")
    if dps then st.dps = (st.dps or 0) + tonumber(dps) end
    if L:find("^use:") then
      -- on-use effects aren't passive stats
    elseif L:find("^enchanted:") then
      for k, v in L:gmatch("(%a+) %+(%d+)") do if ENCH[k] then st[ENCH[k]] = (st[ENCH[k]] or 0) + tonumber(v) end end
      for v, k in L:gmatch("%+(%d+) (%a+)") do if ENCH[k] then st[ENCH[k]] = (st[ENCH[k]] or 0) + tonumber(v) end end
    else
      local h, d = L:match("healing done by up to (%d+) and damage done by up to (%d+)")   -- Forever's split wording
      if h then st.heal = (st.heal or 0) + tonumber(h); st.sp = (st.sp or 0) + tonumber(d)
      else
        for _, p in ipairs(STAT_PATS) do
          local v = L:match(p[1]); if v then st[p[2]] = (st[p[2]] or 0) + tonumber(v); break end
        end
      end
    end
  end
  return st, blocked
end

local scoreCache = {}   -- link -> score; a link's stats never change, and equipped links are looked up fresh each time
local function scoreOf(link, w)
  if not link then return 0 end
  if scoreCache[link] then return scoreCache[link] end
  local lines = tipLines(link)
  if #lines == 0 then return nil end   -- item data not loaded yet: don't cache a fake 0
  local st = statsOf(lines)
  local _, _, sub, loc = safe(GetItemInfoInstant, link)
  local s = 0
  for k, v in pairs(st) do
    if k == "dps" then
      -- Ranged-slot DPS only counts for wands (a caster can't shoot a bow); melee DPS uses the melee weight.
      if loc == "INVTYPE_RANGED" or loc == "INVTYPE_RANGEDRIGHT" or loc == "INVTYPE_THROWN" then
        s = s + v * ((sub == "Wands" or sub == "Wand") and (w.rdps or 0) or 0)
      else s = s + v * (w.mdps or 0) end
    else s = s + v * (w[k] or 0) end
  end
  s = math.floor(s * 10 + .5) / 10
  scoreCache[link] = s
  return s
end

-- Crit/hit priced from the live character, same formula as tunedWeights() on the page (see the comment there):
-- 1% more Shadow Bolt damage = D/85.7 pts, D = rank's base average + 0.857 x shadow spell damage;
-- crit = 0.2 x that (50% bonus, ~40% of damage can crit); hit = that until 4% spell hit, then 0.
-- Recomputed at most every 5s (gear, spells and talents only change between fights).
local SB_AVG = { 15.5, 29, 56.5, 98, 160, 226.5, 309.5, 394, 481, 544 }
local liveW, liveT, liveCls = nil, -1, nil
local function liveWeights(classFile)
  local w = WEIGHTS[classFile]
  if classFile ~= "WARLOCK" or not w then return w end
  local now = GetTime and GetTime() or time()
  if liveW and liveCls == classFile and now - liveT < 5 then return liveW end
  local last = GrimoireSyncDB.last or {}
  local rank = tonumber(last.spells and last.spells["Shadow Bolt"]) or 4
  local sp = tonumber(safe(GetSpellBonusDamage, 6)) or 0   -- school 6 = Shadow, includes gear and +all spell damage
  local talHit = (last.talents and last.talents.ranks and tonumber(last.talents.ranks.Suppression)) or 0   -- Forever: +1%/rank
  local hit = math.max(tonumber(safe(GetSpellHitModifier)) or 0, talHit)
  local pct = ((SB_AVG[rank] or 98) + 0.857 * sp) * 0.01 / 0.857
  local t = {}; for k, v in pairs(w) do t[k] = v end
  t.scrit = math.floor(pct * 20 + .5) / 100
  t.shit = hit >= 4 and 0 or math.floor(pct * 100 + .5) / 100
  -- scores depend on the weights, so a change in crit/hit value drops the score cache
  if not liveW or liveW.scrit ~= t.scrit or liveW.shit ~= t.shit then for k in pairs(scoreCache) do scoreCache[k] = nil end end
  liveW, liveT, liveCls = t, now, classFile
  return t
end

local GREY, GREEN = { .6, .6, .6 }, { .12, 1, 0 }
-- Returns text, {r,g,b} for the tooltip line, or nil when the item isn't gear this class can wear.
local function upgradeLine(link)
  local _, classFile = safe(UnitClass, "player")
  local w, wear = liveWeights(classFile), CAN_WEAR[classFile]
  if not w then return end
  local _, itype, sub, loc = safe(GetItemInfoInstant, link)
  local slots = loc and UP_SLOTS[loc]
  if not slots or (itype ~= "Armor" and itype ~= "Weapon") or not wear[sub] then return end
  local mine = scoreOf(link, w); if not mine then return end
  local _, blocked = statsOf(tipLines(link))
  if blocked then return end   -- red text other than the level: wrong class, unlearned skill, etc.
  local function eq(s) return safe(GetInventoryItemLink, "player", s) end
  -- What it would replace, mirroring the page: a 2H replaces main + off hand, a ring/trinket the weaker of the pair.
  local base, slot, empty
  if loc == "INVTYPE_2HWEAPON" then
    local a, b = eq(16), eq(17)
    if a == link then return ("Grimoire: score %.1f (equipped)"):format(mine), GREY end
    base = (scoreOf(a, w) or 0) + (scoreOf(b, w) or 0); slot = 16; empty = not a and not b
  elseif slots[1] == 17 then
    local mh, o = eq(16), eq(17)
    if o == link then return ("Grimoire: score %.1f (equipped)"):format(mine), GREY end
    local _, _, _, mloc = safe(GetItemInfoInstant, mh or "")
    if mh and mloc == "INVTYPE_2HWEAPON" then return ("Grimoire: score %.1f (you hold a two-hander)"):format(mine), GREY end
    base = scoreOf(o, w) or 0; slot = 17; empty = not o
  elseif #slots == 2 then
    local a, b = eq(slots[1]), eq(slots[2])
    if a == link or b == link then return ("Grimoire: score %.1f (equipped)"):format(mine), GREY end
    if not a or not b then base, slot, empty = 0, slots[1], true
    else
      local sa, sb = scoreOf(a, w) or 0, scoreOf(b, w) or 0
      if sa <= sb then base, slot = sa, slots[1] else base, slot = sb, slots[2] end
    end
  else
    local o = eq(slots[1])
    if o == link then return ("Grimoire: score %.1f (equipped)"):format(mine), GREY end
    base = scoreOf(o, w) or 0; slot = slots[1]; empty = not o
  end
  local d = math.floor((mine - base) * 10 + .5) / 10
  local where = UP_NAMES[slot] or "slot"
  local _, _, _, _, req = safe(GetItemInfo, link)
  local lvl = safe(UnitLevel, "player") or 0
  local later = (req and req > lvl) and (" at level %d"):format(req) or ""
  if empty then
    if mine <= 0 then return end
    return ("Grimoire: fills empty %s (+%.1f)%s"):format(where, mine, later), GREEN
  end
  -- Pawn's %: gain relative to what you wear. A 0-score item in the slot makes % meaningless, so show points.
  if base <= 0 then
    if d <= 0 then return ("Grimoire: no gain over your %s"):format(where), GREY end
    return ("Grimoire: +%.1f pts (%s)%s"):format(d, where, later), GREEN
  end
  local pct = math.floor(d / base * 100 + .5)
  if pct >= 1 then return ("Grimoire: +%d%% upgrade (%s)%s"):format(pct, where, later), GREEN end
  if pct <= -1 then return ("Grimoire: %d%% vs your %s"):format(pct, where), GREY end
  return ("Grimoire: same as your %s"):format(where), GREY
end


-- ---- The page's bag verdict on the tooltip (1.1) ----
-- Mirrors verdict() in index.html for things that aren't an upgrade: keep / quest item / auction vs vendor /
-- profession mat / consumable. Same numbers as the page: AH keeps 5% plus a 1s listing fee, and the AH only
-- wins when it beats the vendor by 30% + 5s (the walk and the wait have to be worth it).
-- Not mirrored: "Give to <partner>" (needs the other character's gear; the page still shows it).
local KEEP_IDS = { [6265] = "Soul Shard: Drain Soul ammo, keep a few", [6948] = "Hearthstone" }
local AH_FEE = 100
local function coin(c)
  c = math.floor((c or 0) + .5)
  local g, sv, cp = math.floor(c / 10000), math.floor(c % 10000 / 100), c % 100
  local out = {}
  if g > 0 then out[#out + 1] = g .. "g" end
  if sv > 0 then out[#out + 1] = sv .. "s" end
  if g == 0 and cp > 0 then out[#out + 1] = cp .. "c" end
  return #out > 0 and table.concat(out, " ") or "0c"
end
-- Stack size and Soulbound for the hovered bag slot. The tooltip owner is the bag button; the link check
-- guards against owners that aren't bag slots (their IDs would point at a random slot).
local function hoveredSlot(tt, link)
  local ok, owner = pcall(tt.GetOwner, tt); if not ok or not owner then return end
  local bag = owner.GetBagID and safe(owner.GetBagID, owner)
  if not bag and owner.GetParent then local par = owner:GetParent(); bag = par and par.GetID and safe(par.GetID, par) end
  local slot = owner.GetID and safe(owner.GetID, owner)
  if not bag or not slot then return end
  local l, count, bound = slotInfo(bag, slot)
  if l == link then return count, bound end
end
-- Fallback for Soulbound: read the visible tooltip (hyperlink tooltips from tipLines() never show it).
local function tipSays(tt, text)
  local nm = tt.GetName and tt:GetName(); if not nm then return false end
  for i = 2, math.min(tt:NumLines() or 0, 6) do
    local fs = _G[nm .. "TextLeft" .. i]; local t = fs and fs:GetText()
    if t == text then return true end
  end
  return false
end
local GOLD, WHITE = { 1, .82, 0 }, { .9, .9, .9 }
-- Returns text, colour or nil.
local function verdictLine(tt, link)
  local id = itemIdOf(link); if not id then return end
  if KEEP_IDS[id] then return "Grimoire: keep. " .. KEEP_IDS[id], WHITE end
  local name, _, q, _, _, itype, sub, _, _, _, sellPrice = safe(GetItemInfo, link)
  if not name then return end
  local lines = tipLines(link)
  local quest, bop = itype == "Quest", false
  for _, l in ipairs(lines) do
    if l:find("^Quest Item") or l:find("^This Item Begins a Quest") then quest = true end
    if l:find("^Binds when picked up") then bop = true end
  end
  if quest then return "Grimoire: quest item, keep it", WHITE end
  local n, bound = hoveredSlot(tt, link)
  n = n or 1
  if bound == nil then bound = tipSays(tt, "Soulbound") end
  local ah, at = ahPriceOf(id)
  local vendor = (sellPrice or 0) * n
  local net = ah and (math.floor(ah * n * .95) - AH_FEE) or 0
  local each = n > 1 and (" for " .. n) or ""
  local old = (ah and at and time() - at > 3 * 86400) and " (AH price " .. math.floor((time() - at) / 86400) .. "d old)" or ""
  local sellTxt, col
  if not bound and not bop and ah and net > vendor * 1.3 + 500 then
    sellTxt, col = ("AH ~%s%s after the cut (vendor %s)%s"):format(coin(net), each, coin(vendor), old), GOLD
  elseif vendor > 0 then
    sellTxt, col = ("vendor %s%s"):format(coin(vendor), each), WHITE
  else
    sellTxt, col = "no sale value, destroy when you need the space", { .6, .6, .6 }
  end
  local profs = (GrimoireSyncDB.last and GrimoireSyncDB.last.profs) or {}
  local alch, fa = tonumber(profs.Alchemy) or 0, tonumber(profs["First Aid"]) or 0
  if q == 0 then return "Grimoire: junk, " .. sellTxt, col end
  if itype == "Consumable" then return "Grimoire: use it, or " .. sellTxt, col end
  if sub == "Herb" and alch > 0 and alch < 300 then
    return ("Grimoire: Alchemy mat (you're %d), brew while it gives skill; else %s"):format(alch, sellTxt), col end
  if sub == "Cloth" and fa > 0 and fa < 300 then
    for _, c in ipairs({ "Linen", "Wool", "Silk", "Mageweave", "Runecloth" }) do
      if name:find(c, 1, true) then
        return ("Grimoire: bandages for First Aid (you're %d); extras: %s"):format(fa, sellTxt), col end
    end
  end
  return "Grimoire: " .. (col == GOLD and "sell on the " or "") .. sellTxt, col
end

-- Only the tooltips the player looks at. Our own scanning tooltips (GrimoireSyncTip...) must be skipped,
-- because tipLines() calls SetHyperlink on them from inside this hook.
local function onItemTooltip(tt)
  if GrimoireSyncDB.noTips then return end
  if tt ~= GameTooltip and tt ~= ItemRefTooltip then return end
  local okL, _, link = pcall(tt.GetItem, tt)
  if not okL or not link then return end
  local ok, text, col = pcall(upgradeLine, link)
  if not ok then text = nil end
  if text then tt:AddLine(text, col[1], col[2], col[3]) end
  -- An upgrade (green) already says what to do with it, and what you wear isn't for sale; anything else
  -- also gets the keep/sell verdict.
  if not (text and (col == GREEN or text:find("(equipped)", 1, true))) then
    local ok2, vt, vc = pcall(verdictLine, tt, link)
    if ok2 and vt then tt:AddLine(vt, vc[1], vc[2], vc[3], true); text = vt end
  end
  if text then tt:Show() end
end
-- Newer clients route item tooltips through TooltipDataProcessor; older ones fire OnTooltipSetItem.
if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
  TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, onItemTooltip)
else
  for _, tt in ipairs({ GameTooltip, ItemRefTooltip }) do
    if tt and tt.HookScript then pcall(tt.HookScript, tt, "OnTooltipSetItem", onItemTooltip) end
  end
end


-- ---- Quest mobs on the unit tooltip (1.2) ----
-- Point at a mob (no need to target it): if it's part of a quest in your log, the tooltip shows the quest and
-- your live progress, e.g. "Elixir of Pain" / "  - Gnoll Paw: 3/8". Kill targets and mobs that DROP an
-- objective item both count. Which mob is which comes from MobQuests.lua (QuestieDB, built by
-- tools/mob-quests.mjs); the progress comes from your quest log (questState, rescanned 1s after each change).
-- Finished objectives and completed quests are hidden, so a mob with no line left has nothing for you.
local function npcIdOf(unit)
  local g = unit and safe(UnitGUID, unit)
  if not g then return end
  -- not "g and g:match(...)": `and` keeps only the first capture, which lost the id
  local kind, id = g:match("^(%a+)%-%d+%-%d+%-%d+%-%d+%-(%d+)")
  if kind == "Creature" or kind == "Vehicle" then return tonumber(id) end
end
-- Pick the log objective an entry refers to: the one naming the mob/item, else the only open one of that type.
local function pickObjective(objs, wantType, name)
  local open = {}
  for _, o in ipairs(objs or {}) do
    if o.type == wantType and o.text then
      if name and o.text:lower():find(name:lower(), 1, true) then return o end
      if not o.done then open[#open + 1] = o end
    end
  end
  if #open == 1 then return open[1] end
end
-- -> { {title=, lines={...}} } for quests in your log that still need something from this mob.
local function mobQuests(unit)
  local id = npcIdOf(unit)
  local entries = id and GrimoireSyncMQ and GrimoireSyncMQ[id]
  if not entries or not questState then return end
  local byId = {}
  for _, q in ipairs(questState.list or {}) do if q.id then byId[q.id] = q end end
  local mob = safe(UnitName, unit)
  local out, seen, order = {}, {}, {}
  for _, e in ipairs(entries) do
    local q = byId[e[1]]
    if q and not q.done and not q.failed then
      local o
      if e[2] == 0 then o = pickObjective(q.obj, "monster", mob)
      else
        local itemName = safe(GetItemInfo, e[2])
        if not itemName and C_Item and C_Item.RequestLoadItemDataByID then safe(C_Item.RequestLoadItemDataByID, e[2]) end
        o = pickObjective(q.obj, "item", itemName)
      end
      if o and not o.done and not seen[o] then
        seen[o] = true
        if not out[q.id] then out[q.id] = { title = q.title, lines = {}, objs = {} }; order[#order + 1] = q.id end
        table.insert(out[q.id].lines, o.text)
        table.insert(out[q.id].objs, o)
      end
    end
  end
  local list = {}
  for _, qid in ipairs(order) do list[#list + 1] = out[qid] end
  return list
end
local function onUnitTooltip(tt)
  if GrimoireSyncDB.noTips or tt ~= GameTooltip then return end
  local okU, _, unit = pcall(tt.GetUnit, tt)
  if not okU or not unit then return end
  local ok, list = pcall(mobQuests, unit)
  if not ok or not list or #list == 0 then return end
  for _, q in ipairs(list) do
    tt:AddLine(q.title, 1, .82, 0)                                    -- quest title in quest-log yellow
    for _, l in ipairs(q.lines) do tt:AddLine("  - " .. l, .9, .9, .9) end
  end
  tt:Show()
end
if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Unit then
  TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Unit, onUnitTooltip)
elseif GameTooltip and GameTooltip.HookScript then
  pcall(GameTooltip.HookScript, GameTooltip, "OnTooltipSetUnit", onUnitTooltip)
end

-- ---- Trainer reminder, demon books, nameplate quest marks (1.3) ----
local function say(msg) print("|cff8fdc5aGrimoire|r " .. msg) end

-- Warlock trainer, level -> spells (mirrors TRAIN_WL in index.html; keep in sync). "Name N" = rank N.
local TRAIN = {
  [4]="Corruption 1|Curse of Weakness 1", [6]="Life Tap 1|Shadow Bolt 2", [8]="Bane of Agony 1|Fear 1",
  [10]="Drain Soul 1|Create Healthstone 1|Demon Skin 2|Immolate 2", [12]="Health Funnel 1|Curse of Weakness 2|Shadow Bolt 3",
  [14]="Curse of Recklessness 1|Drain Life 1|Corruption 2", [16]="Unending Breath 1|Life Tap 2",
  [18]="Create Soulstone 1|Searing Pain 1|Bane of Agony 2",
  [20]="Curse of the Elements 1|Demon Armor 1|Ritual of Summoning 1|Rain of Fire 1|Health Funnel 2|Immolate 3|Shadow Bolt 4",
  [22]="Eye of Kilrogg 1|Curse of Weakness 3|Drain Life 2|Create Healthstone 2",
  [24]="Drain Mana 1|Sense Demons 1|Corruption 3|Drain Soul 2|Shadowburn 2",
  [26]="Curse of Tongues 1|Detect Invisibility 1|Life Tap 3|Searing Pain 2",
  [28]="Banish 1|Create Firestone 1|Bane of Agony 3|Curse of Recklessness 2|Health Funnel 3|Shadow Bolt 5",
  [30]="Subjugate Demon 1|Hellfire 1|Drain Life 3|Curse of the Elements 2|Create Soulstone 2|Demon Armor 2|Immolate 4",
  [32]="Shadow Ward 1|Curse of Weakness 4|Fear 2|Shadowburn 3|Conflagrate 2",
  [34]="Corruption 4|Drain Mana 2|Create Healthstone 3|Searing Pain 3|Rain of Fire 2",
  [36]="Create Spellstone 1|Life Tap 4|Health Funnel 4|Create Firestone 2|Shadow Bolt 6",
  [38]="Bane of Agony 4|Drain Soul 3|Drain Life 4|Siphon Life 2|Detect Invisibility 2",
  [40]="Howl of Terror 1|Curse of the Elements 3|Create Soulstone 3|Demon Armor 3|Immolate 5|Shadowburn 4|Conflagrate 3",
  [42]="Death Coil 1|Curse of Weakness 5|Curse of Recklessness 3|Shadow Ward 2|Searing Pain 4|Hellfire 2",
  [44]="Corruption 5|Drain Mana 3|Health Funnel 5|Subjugate Demon 2|Shadow Bolt 7",
  [46]="Life Tap 5|Drain Life 5|Create Healthstone 4|Create Firestone 3|Rain of Fire 3",
  [48]="Soul Fire 1|Bane of Agony 5|Siphon Life 3|Banish 2|Create Spellstone 2|Shadowburn 5|Conflagrate 4",
  [50]="Curse of the Elements 4|Curse of Tongues 2|Death Coil 2|Create Soulstone 4|Demon Armor 4|Detect Invisibility 3|Immolate 6|Searing Pain 5|Incinerate 2",
  [52]="Curse of Weakness 6|Drain Soul 4|Health Funnel 6|Shadow Ward 3|Shadow Bolt 8",
  [54]="Corruption 6|Drain Life 6|Drain Mana 4|Howl of Terror 2|Conflagrate 5|Hellfire 3",
  [56]="Life Tap 6|Fear 3|Curse of Recklessness 4|Create Firestone 4|Shadowburn 6|Soul Fire 2",
  [58]="Bane of Agony 6|Siphon Life 4|Death Coil 3|Create Healthstone 5|Subjugate Demon 3|Searing Pain 6|Rain of Fire 4",
  [60]="Bane of Doom 1|Summoning Portal 1|Ritual of Doom 1|Corruption 7|Health Funnel 7|Create Soulstone 5|Demon Armor 5|Shadow Ward 4|Create Spellstone 3|Immolate 7|Immolate 8|Shadow Bolt 9|Shadow Bolt 10|Conflagrate 6|Incinerate 3",
}
-- Same skip rules as trainSkip() on the page (Affliction build): true = fine to leave at the trainer.
local RARE = { ["Curse of Weakness"]=1, ["Curse of Recklessness"]=1, ["Curse of Tongues"]=1, ["Drain Mana"]=1,
               ["Detect Invisibility"]=1, ["Subjugate Demon"]=1, ["Shadow Ward"]=1 }
local function trainSkip(name, rank)
  if name == "Shadowburn" or name == "Conflagrate" or name == "Incinerate" then return true end
  if name == "Create Firestone" or name == "Rain of Fire" or name == "Hellfire" then return true end
  if name == "Eye of Kilrogg" or name == "Sense Demons" then return true end
  if rank > 1 and (name == "Searing Pain" or RARE[name]) then return true end
  return false
end
local function label(name, rank) return rank > 1 and (name .. " (rank " .. rank .. ")") or name end

-- -> buy (spells at levels <= `level` you don't have, not skippable), skip (same but skippable), sorted by level.
-- `upto` limits to one trainer level (the level-up message); nil = everything up to `level`.
local function trainerTodo(level, known, only)
  local hasRanks = false
  for _, r in pairs(known) do if r > 1 then hasRanks = true break end end
  local buy, skip = {}, {}
  for lvl = 2, level, 2 do
    if TRAIN[lvl] and (not only or lvl == only) then
      for s in TRAIN[lvl]:gmatch("[^|]+") do
        local name, rank = s:match("^(.-) (%d+)$"); rank = tonumber(rank)
        local have = known[name] or 0
        -- no rank text on this client: only "never learned" can be told apart
        local missing = hasRanks and have < rank or (not hasRanks and have == 0)
        if missing then table.insert(trainSkip(name, rank) and skip or buy, label(name, rank)) end
      end
    end
  end
  return buy, skip
end

-- Demon books (Grimoires) by level, from Classic data. [verify on Forever] The vendor next to your trainer sells them.
local PET_BOOKS = {
  Imp = { {"Firebolt",{1,8,18,28,38,48,58}}, {"Blood Pact",{4,14,26,38,50}}, {"Fire Shield",{14,24,34,44,54}}, {"Phase Shift",{12}} },
  Voidwalker = { {"Torment",{10,20,30,40,50,60}}, {"Sacrifice",{16,24,32,40,48,56}}, {"Consume Shadows",{18,26,34,42,50,58}}, {"Suffering",{24,36,48,60}} },
  Succubus = { {"Lash of Pain",{20,28,36,44,52,60}}, {"Soothing Kiss",{22,34,46,58}}, {"Seduction",{26}}, {"Lesser Invisibility",{32}} },
  Felhunter = { {"Devour Magic",{30,38,46,54}}, {"Tainted Blood",{32,40,48,56}}, {"Spell Lock",{36,52}}, {"Paranoia",{42}} },
}
PET_BOOKS.Incubus = PET_BOOKS.Succubus
local PET_SKIP = { ["Lesser Invisibility"] = true, ["Paranoia"] = true, ["Phase Shift"] = true }

-- Reads the summoned demon's spellbook into GrimoireSyncDB.pets[family] = {spells = {name = rank}, t}.
-- Only the demon that's out can be read, so each one shows up after you've summoned it once.
local function scanPet()
  local fam = safe(UnitCreatureFamily, "pet"); if not fam then return end
  local out, n = {}, 0
  local function add(name, sub)
    if not name then return end
    local r = tonumber(sub and sub:match("(%d+)")) or 1
    if r > (out[name] or 0) then out[name] = r end
    n = n + 1
  end
  if C_SpellBook and C_SpellBook.HasPetSpells and C_SpellBook.GetSpellBookItemName and Enum and Enum.SpellBookSpellBank then
    for i = 1, safe(C_SpellBook.HasPetSpells) or 0 do add(safe(C_SpellBook.GetSpellBookItemName, i, Enum.SpellBookSpellBank.Pet)) end
  else
    local getName = GetSpellBookItemName or GetSpellName
    for i = 1, safe(HasPetSpells) or 0 do add(safe(getName, i, BOOKTYPE_PET or "pet")) end
  end
  if n == 0 then return end   -- spellbook not loaded yet right after the summon: keep the last good scan
  GrimoireSyncDB.pets = GrimoireSyncDB.pets or {}
  GrimoireSyncDB.pets[fam] = { spells = out, t = time() }
end

-- -> list of "Lash of Pain (rank 2) for Succubus" you can use now, plus demons never scanned.
local function petTodo(level, demonsKnown)
  local pets, books, unseen = GrimoireSyncDB.pets or {}, {}, {}
  local ranked = false
  -- the demon spellbook only says "Rank N" from rank 2 on; if YOUR spells carry ranks, trust its ranks too
  for _, r in pairs(demonsKnown) do if r > 1 then ranked = true end end
  for _, p in pairs(pets) do for _, r in pairs(p.spells or {}) do if r > 1 then ranked = true end end end
  for _, fam in ipairs({ "Imp", "Voidwalker", "Succubus", "Felhunter" }) do
    local p = pets[fam] or (fam == "Succubus" and pets.Incubus)
    if p then
      for _, b in ipairs(PET_BOOKS[fam]) do
        local best = 0
        for i, lv in ipairs(b[2]) do if lv <= level then best = i end end
        local have = p.spells[b[1]] or 0
        if best > 0 and not PET_SKIP[b[1]] and (ranked and have < best or have == 0) then
          books[#books + 1] = label(b[1], best) .. " for " .. fam
        end
      end
    elseif demonsKnown["Summon " .. fam] then unseen[#unseen + 1] = fam end
  end
  return books, unseen
end

-- Chat summary. `only` = the level you just reached (level-up message); nil = full list (trainer opened, /grimoire train).
local function trainerReport(level, only)
  local _, cls = safe(UnitClass, "player"); if cls ~= "WARLOCK" then return end
  local known = scanSpells()
  if only and not TRAIN[only] then
    say(("Level %d. No new spells; next trainer visit at %d."):format(only, only + 1))
  else
    local buy, skip = trainerTodo(level, known, only)
    if #buy > 0 then say("Trainer, buy: |cffffffff" .. table.concat(buy, ", ") .. "|r")
    elseif only then say(("Level %d: nothing to buy at the trainer for this build."):format(only))
    else say("Trainer: you have everything this build needs.") end
    if #skip > 0 then say("Skip (this build won't use them): |cff999999" .. table.concat(skip, ", ") .. "|r") end
  end
  if only then   -- spells from earlier visits you walked past
    local all = trainerTodo(level - 1, known)
    if #all > 0 then say("Still missing from earlier visits: |cffffffff" .. table.concat(all, ", ") .. "|r") end
  end
  local books, unseen = petTodo(level, known)
  if #books > 0 then say("Demon books (vendor next to the trainer): |cffffffff" .. table.concat(books, ", ") .. "|r") end
  if #unseen > 0 then say("Summon your " .. table.concat(unseen, " / ") .. " once so I can check its spells.") end
end

-- Nameplate mark: "3/8" plus a quest icon left of the health bar of mobs you still need.
-- Needs enemy nameplates on (V). Display only, like the tooltip line.
local function plateMark(unit)
  local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit and safe(C_NamePlate.GetNamePlateForUnit, unit)
  if not plate then return end
  local m = plate.GrimoireQ
  local list = not GrimoireSyncDB.noPlates and mobQuests(unit)
  if not list or #list == 0 then if m then m:Hide() end return end
  if not m then
    m = CreateFrame("Frame", nil, plate)
    m:SetSize(48, 16)
    local uf = plate.UnitFrame
    local anchor = (uf and (uf.healthBar or uf.HealthBar)) or plate
    -- Left of the bar, growing outward: Classic plates print the mob's level just RIGHT of the health bar,
    -- so the old right-side anchor drew "3/8" on top of it. Layout: [3/8][icon]|health bar|level
    m:SetPoint("RIGHT", anchor, "LEFT", -3, 0)
    m.icon = m:CreateTexture(nil, "OVERLAY")
    m.icon:SetSize(14, 14); m.icon:SetPoint("RIGHT")
    m.icon:SetTexture("Interface\\GossipFrame\\AvailableQuestIcon")
    m.text = m:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    m.text:SetPoint("RIGHT", m.icon, "LEFT", -1, 0)
    m.text:SetJustifyH("RIGHT")
    plate.GrimoireQ = m
  end
  local o = list[1].objs[1]
  m.text:SetText((o and o.have and o.need) and (o.have .. "/" .. o.need) or "")
  m:Show()
end
local function refreshPlates()
  if not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
  for _, p in ipairs(safe(C_NamePlate.GetNamePlates) or {}) do
    local u = p.namePlateUnitToken or (p.UnitFrame and p.UnitFrame.unit)
    if u then pcall(plateMark, u) end
  end
end

local f13 = CreateFrame("Frame")
for _, e in ipairs({ "PLAYER_LEVEL_UP", "TRAINER_SHOW", "UNIT_PET", "PET_BAR_UPDATE", "NAME_PLATE_UNIT_ADDED",
                     "NAME_PLATE_UNIT_REMOVED", "QUEST_LOG_UPDATE" }) do
  pcall(f13.RegisterEvent, f13, e)
end
local petPending, platePending = false, false
local function later(sec, fn) if C_Timer and C_Timer.After then C_Timer.After(sec, fn) else fn() end end
f13:SetScript("OnEvent", function(_, event, arg1)
  if event == "NAME_PLATE_UNIT_ADDED" then pcall(plateMark, arg1) return end
  if event == "NAME_PLATE_UNIT_REMOVED" then
    local p = C_NamePlate and safe(C_NamePlate.GetNamePlateForUnit, arg1)
    if p and p.GrimoireQ then p.GrimoireQ:Hide() end   -- plates are recycled for other mobs
    return
  end
  if event == "QUEST_LOG_UPDATE" then
    -- the main frame rescans the log 1s after the burst; redraw just after that
    if not platePending then platePending = true; later(1.3, function() platePending = false; refreshPlates() end) end
    return
  end
  if event == "UNIT_PET" or event == "PET_BAR_UPDATE" then
    if event == "UNIT_PET" and arg1 ~= "player" then return end
    if not petPending then petPending = true; later(1, function() petPending = false; pcall(scanPet) end) end
    return
  end
  if event == "PLAYER_LEVEL_UP" then
    local lvl = tonumber(arg1)
    if lvl then later(3, function() pcall(trainerReport, lvl, lvl) end) end   -- 3s: let the new level settle first
    return
  end
  if event == "TRAINER_SHOW" then
    -- profession trainers fire this too
    if IsTradeskillTrainer and safe(IsTradeskillTrainer) then return end
    pcall(trainerReport, safe(UnitLevel, "player") or 1)
  end
end)

local f = CreateFrame("Frame")
-- PLAYER_ENTERING_WORLD instead of LOGIN: unit data is ready by then. XP/money events keep the
-- snapshot current, so nothing needs to be read at logout (when the values are already gone).
for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "PLAYER_LEVEL_UP", "ZONE_CHANGED_NEW_AREA", "PLAYER_XP_UPDATE",
                     "PLAYER_MONEY", "SKILL_LINES_CHANGED", "LEARNED_SPELL_IN_TAB", "QUEST_TURNED_IN",
                     "CHARACTER_POINTS_CHANGED", "SPELLS_CHANGED",
                     "TRAIT_CONFIG_UPDATED", "PLAYER_TALENT_UPDATE" }) do
  pcall(f.RegisterEvent, f, e)
end
-- Inventory events fire in bursts while looting, so the rescan is debounced to once per second.
-- AUCTION_HOUSE_CLOSED / MERCHANT_CLOSED: re-read Auctionator prices after a scan, and bags after selling.
local INV_EVENTS = { BAG_UPDATE_DELAYED = true, PLAYER_EQUIPMENT_CHANGED = true, BANKFRAME_OPENED = true,
                     PLAYERBANKSLOTS_CHANGED = true, AUCTION_HOUSE_CLOSED = true, MERCHANT_CLOSED = true }
for e in pairs(INV_EVENTS) do pcall(f.RegisterEvent, f, e) end
pcall(f.RegisterEvent, f, "BANKFRAME_CLOSED")
for e in pairs(NPC_EVENTS) do pcall(f.RegisterEvent, f, e) end
-- Profession window: LIST_UPDATE fires again once recipes load and after each craft (colours change).
local CRAFT_EVENTS = { TRADE_SKILL_SHOW = true, TRADE_SKILL_LIST_UPDATE = true, TRADE_SKILL_UPDATE = true }
for e in pairs(CRAFT_EVENTS) do pcall(f.RegisterEvent, f, e) end
-- Quest log: QUEST_LOG_UPDATE fires in bursts (every kill, every loot), so the rescan is debounced to 1s.
local QUEST_EVENTS = { QUEST_LOG_UPDATE = true, QUEST_ACCEPTED = true, QUEST_REMOVED = true }
for e in pairs(QUEST_EVENTS) do pcall(f.RegisterEvent, f, e) end
local questPending = false
local function queueQuest()
  if questPending then return end
  questPending = true
  local run = function() questPending = false; pcall(scanQuestLog); pcall(snapshot, "quests") end
  if C_Timer and C_Timer.After then C_Timer.After(1, run) else run() end
end
pcall(f.RegisterEvent, f, "GET_ITEM_INFO_RECEIVED")
-- AH price events; pcall because each client has only one of the two AH APIs.
for e in pairs(AH_EVENTS) do pcall(f.RegisterEvent, f, e) end
local bankOpen, invPending = false, false
-- pcall: one odd item must not throw a Lua error popup from a timer callback.
local function invRescan()
  invPending = false
  pcall(scanInventory)
  if bankOpen then pcall(scanBank) end
  pcall(snapshot, "inventory")
end
local function queueInv()
  if invPending then return end
  invPending = true
  if C_Timer and C_Timer.After then C_Timer.After(1, invRescan) else invRescan() end
end
f:SetScript("OnEvent", function(_, event, arg1, arg2)
  if AH_EVENTS[event] then pcall(ahEvent, event, arg1) return end
  -- AH open/close also feed the NPC map and the bag rescan below, so they fall through.
  if event == "AUCTION_HOUSE_SHOW" or event == "AUCTION_HOUSE_CLOSED" then pcall(ahEvent, event) end
  if QUEST_EVENTS[event] then
    if event == "QUEST_ACCEPTED" then pcall(noteQuestAccepted, arg1, arg2) end
    queueQuest(); return
  end
  if CRAFT_EVENTS[event] then pcall(scanTradeSkill); pcall(snapshot, event); return end
  if NPC_EVENTS[event] then pcall(noteNpc, event) end
  if event ~= "BANKFRAME_OPENED" and NPC_EVENTS[event] then return end
  if event == "BANKFRAME_CLOSED" then
    if bankOpen then pcall(scanBank) end   -- catch a deposit made in the last second
    bankOpen = false
    return
  end
  if event == "GET_ITEM_INFO_RECEIVED" then if invState then queueInv() end return end
  if event == "BANKFRAME_OPENED" then bankOpen = true end
  if INV_EVENTS[event] then queueInv() return end
  if event == "PLAYER_LEVEL_UP" then pendingLevel = arg1 else pendingLevel = nil end
  -- First scan a few seconds after login: item data for bag contents may still be loading.
  if event == "PLAYER_ENTERING_WORLD" and C_Timer and C_Timer.After then C_Timer.After(4, queueInv); C_Timer.After(5, queueQuest) end
  snapshot(event)
end)

SLASH_GRIMOIRESYNC1 = "/grimoire"
SlashCmdList.GRIMOIRESYNC = function(msg)
  if msg and msg:lower():match("^%s*scan") then ahStartScan() return end
  if msg and msg:lower():match("^%s*train") then pcall(trainerReport, safe(UnitLevel, "player") or 1) return end
  if msg and msg:lower():match("^%s*plates") then
    GrimoireSyncDB.noPlates = not GrimoireSyncDB.noPlates
    refreshPlates()
    print("|cff8fdc5aGrimoire Sync|r quest marks on nameplates " .. (GrimoireSyncDB.noPlates and "off" or "on") .. ".")
    return
  end
  if msg and msg:lower():match("^%s*tips") then
    GrimoireSyncDB.noTips = not GrimoireSyncDB.noTips
    print("|cff8fdc5aGrimoire Sync|r upgrade lines on tooltips " .. (GrimoireSyncDB.noTips and "off" or "on") .. ".")
    return
  end
  snapshot()
  local s = GrimoireSyncDB.last
  if not s then print("|cff8fdc5aGrimoire Sync|r no data yet, try again in a few seconds.") return end
  local nInv = s.inv and #s.inv.bags or 0
  print(("|cff8fdc5aGrimoire Sync|r %s level %s in %s, %d class milestone(s), %d bag item(s). Type /reload to write the file now.")
    :format(tostring(s.class), tostring(s.level), tostring(s.zone), #s.demons, nInv))
  local ah = GrimoireSyncDB.ah
  print(ah and ah.n and ("  AH prices: %d items. Open the AH and type /grimoire scan to refresh."):format(ah.n)
        or "  No AH prices yet: open the Auction House and type /grimoire scan.")
end
