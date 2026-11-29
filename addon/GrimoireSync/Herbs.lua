-- Herb pins (0.1): records every herb you pick (zone + map position) and draws them as pins on the world map (M).
-- Real Forever positions from your own picking, so no guessing from Classic data. Stored in GrimoireSyncDB.herbs[mapID].
-- Commands: /herbs (count + toggle pins), /herbs clear (forget everything).
-- Kept in its own file and wrapped in pcall everywhere: a herb-map bug must never break the main sync addon.
local HERB_REQ = { Peacebloom = 1, Silverleaf = 1, Earthroot = 15, Mageroyal = 50, Briarthorn = 70, Stranglekelp = 85, Bruiseweed = 100,
  ["Wild Steelbloom"] = 115, ["Grave Moss"] = 120, Kingsblood = 125, Liferoot = 150, Fadeleaf = 160, Goldthorn = 170,
  ["Khadgar's Whisker"] = 185, Wintersbite = 195, Firebloom = 205, ["Purple Lotus"] = 210, ["Arthas' Tears"] = 220, Sungrass = 230,
  Blindweed = 235, ["Ghost Mushroom"] = 245, Gromsblood = 250, ["Golden Sansam"] = 260, Dreamfoil = 270, ["Mountain Silversage"] = 280,
  Plaguebloom = 285, Icecap = 290, ["Black Lotus"] = 300 }
local MERGE = 0.8      -- map-% distance: a node picked again within this is the same spawn spot
local MAXPER = 600     -- per zone, so a long farming session can't bloat the SavedVariables

local function herbs() GrimoireSyncDB = GrimoireSyncDB or {}; GrimoireSyncDB.herbs = GrimoireSyncDB.herbs or {}; return GrimoireSyncDB.herbs end
local function say(m) print("|cff8fdc5aGrimoire herbs|r " .. m) end

local function spellNameOf(id)
  if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
  if GetSpellInfo then return (GetSpellInfo(id)) end
end
-- Herb Gathering has one spell id per rank, so match on the name.
local function isHerbSpell(id) local n = id and spellNameOf(id); return n == "Herb Gathering" end

local function pos()
  if not (C_Map and C_Map.GetBestMapForUnit and C_Map.GetPlayerMapPosition) then return end
  local id = C_Map.GetBestMapForUnit("player"); if not id then return end
  local p = C_Map.GetPlayerMapPosition(id, "player"); if not p then return end
  local x, y = p.x, p.y
  if (not x) and p.GetXY then x, y = p:GetXY() end
  if not x or (x == 0 and y == 0) then return end
  return id, math.floor(x * 1000 + 0.5) / 10, math.floor(y * 1000 + 0.5) / 10
end

local function record(name)
  local map, x, y = pos(); if not map or not name or name == "" then return end
  local list = herbs()[map] or {}; herbs()[map] = list
  for _, h in ipairs(list) do
    if h.name == name and math.abs(h.x - x) < MERGE and math.abs(h.y - y) < MERGE then h.n = (h.n or 1) + 1; h.t = time(); return end
  end
  if #list >= MAXPER then table.remove(list, 1) end
  list[#list + 1] = { name = name, x = x, y = y, n = 1, t = time() }
end

-- UNIT_SPELLCAST_SENT carries the node's name as its target; SUCCEEDED confirms the pick (interrupted casts don't count).
local pending
local ev = CreateFrame("Frame")
ev:RegisterEvent("UNIT_SPELLCAST_SENT"); ev:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
ev:SetScript("OnEvent", function(_, event, unit, a, b, c)
  if unit ~= "player" then return end
  if event == "UNIT_SPELLCAST_SENT" then
    -- (unit, target, castGUID, spellID); take the number as the spell id in case a client orders them differently
    local spell = tonumber(c) or tonumber(b)
    if isHerbSpell(spell) then pending = { target = a, spell = spell } else pending = nil end
  elseif pending then
    local spell = tonumber(c) or tonumber(b)
    if spell == pending.spell then local t = pending.target; pending = nil; pcall(record, t); pcall(_G.GrimoireHerbsRefresh) end
  end
end)

-- ---- World map pins ----
local function herbSkill()
  if not GetNumSkillLines then return nil end
  for i = 1, GetNumSkillLines() do local n, hdr, _, rank = GetSkillLineInfo(i); if not hdr and n == "Herbalism" then return rank end end
end
-- Node colours as in game: orange (< req+25), yellow (< +50), green (< +100), grey after that (no more skill).
local function tint(name, skill)
  local req = HERB_REQ[name]; if not req or not skill then return 0.8, 0.8, 0.8, 0.9 end
  local d = skill - req
  if d < 0 then return 1, 0.3, 0.3, 0.9 end          -- can't pick it yet
  if d < 25 then return 1, 0.54, 0.24, 1 end
  if d < 50 then return 0.91, 0.78, 0.42, 1 end
  if d < 100 then return 0.37, 0.82, 0.42, 1 end
  return 0.6, 0.6, 0.6, 0.55
end

local pool, shown = {}, 0
local function canvas()
  local m = WorldMapFrame; if not m then return end
  return (m.GetCanvas and m:GetCanvas()) or (m.ScrollContainer and m.ScrollContainer.Child)
end
local function pin(parent)
  shown = shown + 1
  local b = pool[shown]
  if not b then
    b = CreateFrame("Button", nil, parent); b:SetSize(11, 11); b:SetFrameLevel(parent:GetFrameLevel() + 40)
    b.tex = b:CreateTexture(nil, "OVERLAY"); b.tex:SetAllPoints(); b.tex:SetTexture("Interface\\COMMON\\Indicator-Gray")
    b:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:AddLine(self.h.name, 1, 1, 1)
      GameTooltip:AddLine(string.format("picked %d× · (%.1f, %.1f)%s", self.h.n or 1, self.h.x, self.h.y, HERB_REQ[self.h.name] and (" · skill " .. HERB_REQ[self.h.name]) or ""), 0.7, 0.7, 0.7)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    pool[shown] = b
  end
  b:SetParent(parent); b:Show(); return b
end
local function refresh()
  for i = 1, #pool do pool[i]:Hide() end
  shown = 0
  if GrimoireSyncDB and GrimoireSyncDB.herbPins == false then return end
  local cv, mapID = canvas(), WorldMapFrame and WorldMapFrame.GetMapID and WorldMapFrame:GetMapID()
  local list = cv and mapID and herbs()[mapID]; if not list then return end
  local w, h, skill = cv:GetWidth(), cv:GetHeight(), herbSkill()
  for _, e in ipairs(list) do
    local b = pin(cv); b.h = e
    b:ClearAllPoints(); b:SetPoint("CENTER", cv, "TOPLEFT", e.x / 100 * w, -e.y / 100 * h)
    b.tex:SetVertexColor(tint(e.name, skill))
  end
end
function _G.GrimoireHerbsRefresh() if WorldMapFrame and WorldMapFrame:IsShown() then refresh() end end

-- WorldMapFrame can load late on some clients, so hook it when it exists and retry once the addon for it loads.
local hooked = false
local function hook()
  if hooked or not WorldMapFrame then return end
  hooked = true
  WorldMapFrame:HookScript("OnShow", function() pcall(refresh) end)
  if WorldMapFrame.OnMapChanged then hooksecurefunc(WorldMapFrame, "OnMapChanged", function() pcall(refresh) end) end
end
local boot = CreateFrame("Frame")
boot:RegisterEvent("PLAYER_ENTERING_WORLD"); boot:RegisterEvent("ADDON_LOADED")
boot:SetScript("OnEvent", function() pcall(hook) end)

SLASH_GRIMOIREHERBS1 = "/herbs"
SlashCmdList.GRIMOIREHERBS = function(msg)
  msg = (msg or ""):lower()
  if msg:match("clear") then GrimoireSyncDB = GrimoireSyncDB or {}; GrimoireSyncDB.herbs = {}; pcall(_G.GrimoireHerbsRefresh); say("all recorded herbs forgotten."); return end
  GrimoireSyncDB = GrimoireSyncDB or {}
  if msg:match("toggle") or msg:match("hide") or msg:match("show") then
    GrimoireSyncDB.herbPins = not (GrimoireSyncDB.herbPins ~= false)   -- nil/true = shown, so this flips shown <-> hidden
    pcall(_G.GrimoireHerbsRefresh); say("map pins " .. (GrimoireSyncDB.herbPins == false and "hidden" or "shown") .. "."); return
  end
  local zones, total = 0, 0
  for _, l in pairs(herbs()) do zones = zones + 1; total = total + #l end
  say(total .. " herb spots recorded in " .. zones .. " zones. Pins show on the world map (M). /herbs toggle hides them, /herbs clear forgets them.")
end
