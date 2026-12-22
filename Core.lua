--[[
  Spell Resources — rage, energy, focus, and mana cost numbers on Cooldown
  Manager spell bars, buff bars, and optionally action bars.

  An action button shows the rank placed on it, including the rank written
  in a macro's first /cast. A Cooldown Manager icon shows the rank the
  player has trained, because those viewers often store rank 1.
]]

local ADDON_NAME, ns = ...

local issecretvalue = issecretvalue
local canaccessvalue = canaccessvalue
local issecrettable = issecrettable
local canaccesstable = canaccesstable
local C_Timer = C_Timer
local C_TooltipInfo = C_TooltipInfo

local POWER_MANA = Enum and Enum.PowerType and Enum.PowerType.Mana or 0
local POWER_RAGE = Enum and Enum.PowerType and Enum.PowerType.Rage or 1
local POWER_FOCUS = Enum and Enum.PowerType and Enum.PowerType.Focus or 2
local POWER_ENERGY = Enum and Enum.PowerType and Enum.PowerType.Energy or 3

local TRACKED_POWER = {
	[POWER_MANA] = true,
	[POWER_RAGE] = true,
	[POWER_FOCUS] = true,
	[POWER_ENERGY] = true,
}

local POWER_TINT = {
	[POWER_MANA] = { 0.25, 0.50, 1.00 },
	[POWER_RAGE] = { 0.90, 0.20, 0.20 },
	[POWER_FOCUS] = { 1.00, 0.55, 0.20 },
	[POWER_ENERGY] = { 1.00, 0.95, 0.20 },
}

local PERCENT_KEY = {
	[POWER_MANA] = "percentMana",
	[POWER_RAGE] = "percentRage",
	[POWER_FOCUS] = "percentFocus",
	[POWER_ENERGY] = "percentEnergy",
}

local FONT_PATH_FALLBACK = "Fonts\\FRIZQT__.TTF"
local REFRESH_THROTTLE = 0.08

local driver = CreateFrame("Frame")
local overlays = {} -- [button] = FontString
local overlaySpellIDs = {} -- [button] = spellID last shown
local trackedButtons = {}
local painted = {} -- [button] = true when the current refresh gave it text
local cooldownSpellCache = {} -- [cooldownID] = spellID
local refreshSerial = 0
local refreshQueued = false
local layoutDirty = true

local function Print(msg)
	print("|cff8b5cf6Joipov|r Spell Resources: " .. tostring(msg or ""))
end

ns.Print = Print

-- Login line. Name and version come from the TOC, so they never drift.
function ns.Welcome()
	local title = C_AddOns.GetAddOnMetadata(ADDON_NAME, "Title") or "Spell Resources"
	local version = C_AddOns.GetAddOnMetadata(ADDON_NAME, "Version") or "?"
	print(string.format("|cff8b5cf6Joipov|r %s (|cff22d3eev%s|r). Type |cffffffff/rco|r to open settings.", title, version))
end

local function DB()
	return ns.db
end

--- Blizzard default font, or the host addon's configured UI font when that addon is loaded.
--- Cached; ApplySettings clears it.
local cachedFontPath, cachedFontFlags

local function ResolveFont()
	if cachedFontPath then
		return cachedFontPath, cachedFontFlags
	end
	if EllesmereUI and EllesmereUI.GetFontPath then
		local path = EllesmereUI.GetFontPath()
		if type(path) == "string" and path ~= "" then
			local flags = ""
			if EllesmereUI.GetFontOutlineFlag then
				flags = EllesmereUI.GetFontOutlineFlag() or ""
			end
			if flags == "" or flags == nil then
				flags = "OUTLINE"
			elseif not tostring(flags):find("OUTLINE", 1, true) then
				flags = tostring(flags) .. ",OUTLINE"
			end
			cachedFontPath, cachedFontFlags = path, flags
			return path, flags
		end
	end
	local path = (STANDARD_TEXT_FONT and STANDARD_TEXT_FONT ~= "" and STANDARD_TEXT_FONT) or FONT_PATH_FALLBACK
	cachedFontPath, cachedFontFlags = path, "OUTLINE"
	return path, "OUTLINE"
end

local function SecretBlocked(value)
	return issecretvalue and issecretvalue(value) and not (canaccessvalue and canaccessvalue(value))
end

local function CanIndex(value)
	if value == nil or SecretBlocked(value) then
		return false
	end
	if issecrettable and issecrettable(value) and not (canaccesstable and canaccesstable(value)) then
		return false
	end
	return true
end

local function ReadableNumber(value)
	if value == nil or SecretBlocked(value) or type(value) ~= "number" then
		return nil
	end
	return value
end

local function ReadableString(value)
	if type(value) ~= "string" or SecretBlocked(value) then
		return nil
	end
	return value
end

--- Spellbook name -> the rank the player has trained. Cooldown Manager icons
--- often store rank 1, and this map upgrades those. An action button keeps
--- the rank placed on it.
local knownByName = {}
local knownMaxRankByName = {}
local knownRankByName = {}
local knownMaxRankByLowerName = {}
local knownRankByLowerName = {}
local knownRanksReady = false

-- Rank costs read from the spell tooltip. The client's GetSpellPowerCost
-- returns nothing for older ranks once a higher rank is trained.
local rankCostCache = {}

-- Action-slot costs read from the action's own tooltip. This is the only
-- reliable path for macros on custom bars, whose macro body and spell id
-- are not exposed by GetMacroBody/GetMacroSpell.
local actionCostCache = {}
local actionScanner

local function SpellSubtext(spellID)
	if not (C_Spell and C_Spell.GetSpellSubtext) then
		return nil
	end
	local sub = C_Spell.GetSpellSubtext(spellID)
	if type(sub) ~= "string" or sub == "" or SecretBlocked(sub) then
		return nil
	end
	return sub
end

--- "Rank 3" / "Rang 3" style subtext. Other subtext (Solar, Lunar) is identity.
local function RankNumber(spellID)
	local sub = SpellSubtext(spellID)
	if not sub or not sub:match("^%a+%s+%d+$") then
		return nil
	end
	return tonumber(sub:match("(%d+)"))
end

local function NonRankSubtext(spellID)
	local sub = SpellSubtext(spellID)
	if not sub or sub:match("^%a+%s+%d+$") then
		return nil
	end
	return sub
end

local function SameRankFamily(a, b)
	if not (C_Spell and C_Spell.GetSpellName) then
		return false
	end
	local nameA = C_Spell.GetSpellName(a)
	local nameB = C_Spell.GetSpellName(b)
	if type(nameA) ~= "string" or nameA == "" or SecretBlocked(nameA) then
		return false
	end
	if nameA ~= nameB then
		return false
	end
	local subA = NonRankSubtext(a)
	local subB = NonRankSubtext(b)
	if subA and subB and subA ~= subB then
		return false
	end
	return true
end

local function SpellKnown(known)
	return not SecretBlocked(known) and known and true or false
end

local function PlayerKnowsSpell(spellID)
	spellID = ReadableNumber(spellID)
	if not spellID then
		return false
	end
	if SpellKnown(C_SpellBook.IsSpellKnown(spellID)) then
		return true
	end
	return SpellKnown(IsPlayerSpell(spellID))
end

local function AddKnownRank(spellID)
	spellID = ReadableNumber(spellID)
	if not spellID or spellID <= 0 then
		return
	end
	local name = ReadableString(C_Spell.GetSpellName(spellID))
	if not name then
		return
	end
	local rank = RankNumber(spellID)
	if rank then
		local ranks = knownRankByName[name]
		if not ranks then
			ranks = {}
			knownRankByName[name] = ranks
		end
		ranks[rank] = spellID
		local best = knownMaxRankByName[name]
		if not best or (RankNumber(best) or 0) < rank then
			knownMaxRankByName[name] = spellID
		end
	else
		knownMaxRankByName[name] = knownMaxRankByName[name] or spellID
	end
end

local function RebuildKnownRanks()
	wipe(knownByName)
	wipe(knownMaxRankByName)
	wipe(knownRankByName)
	wipe(knownMaxRankByLowerName)
	wipe(knownRankByLowerName)
	wipe(rankCostCache)
	knownRanksReady = false
	if not (C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and C_SpellBook.GetSpellBookSkillLineInfo and C_SpellBook.GetSpellBookItemInfo) then
		return
	end
	local bank = Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player
	if not bank or not (C_Spell and C_Spell.GetSpellName) then
		return
	end
	local futureType = Enum and Enum.SpellBookItemType and Enum.SpellBookItemType.FutureSpell
	local lines = C_SpellBook.GetNumSpellBookSkillLines()
	if SecretBlocked(lines) or type(lines) ~= "number" or lines <= 0 then
		return
	end
	for index = 1, lines do
		local line = C_SpellBook.GetSpellBookSkillLineInfo(index)
		local offset = CanIndex(line) and ReadableNumber(line.itemIndexOffset)
		local count = offset and ReadableNumber(line.numSpellBookItems)
		if offset and count then
			local last = offset + count
			for slot = offset + 1, last do
				local item = C_SpellBook.GetSpellBookItemInfo(slot, bank)
				local itemType = CanIndex(item) and item.itemType
				local isFuture = false
				if itemType ~= nil and not SecretBlocked(itemType) then
					isFuture = itemType == futureType or itemType == "FUTURESPELL"
				end
				if CanIndex(item) and not isFuture then
					local actionID = ReadableNumber(item.actionID)
					local castID = ReadableNumber(item.spellID)
					if actionID and actionID <= 0 then
						actionID = nil
					end
					if castID and castID <= 0 then
						castID = nil
					end
					-- actionID is the rank the client puts on an action button;
					-- spellID is the rank in this slot. Keep both so a macro
					-- that names a rank can find it.
					AddKnownRank(actionID)
					AddKnownRank(castID)
				end
			end
		end
	end
	for name, id in pairs(knownMaxRankByName) do
		knownByName[name] = id
		knownMaxRankByLowerName[string.lower(name)] = id
	end
	for name, ranks in pairs(knownRankByName) do
		knownRankByLowerName[string.lower(name)] = ranks
	end
	-- The spellbook can be empty for the first frames after login. Leave the
	-- map unready so the next refresh builds it again.
	if next(knownByName) == nil then
		return
	end
	knownRanksReady = true
end

local function EnsureKnownRanks()
	if not knownRanksReady then
		RebuildKnownRanks()
	end
end

function ns.InvalidateKnownRanks()
	knownRanksReady = false
	wipe(rankCostCache)
	wipe(actionCostCache)
end

--- Spellbook id for a name and an optional rank. Used by macro text.
local function KnownSpellByName(name, rank)
	EnsureKnownRanks()
	local ranks = knownRankByName[name]
	local max = knownMaxRankByName[name]
	if not ranks and not max then
		local lower = string.lower(name)
		ranks = knownRankByLowerName[lower]
		max = knownMaxRankByLowerName[lower]
	end
	if rank then
		return ranks and ranks[rank] or nil
	end
	return max
end

--- Rank the player has trained, when `spellID` is an older rank of that spell.
local function CurrentRankSpellID(spellID)
	EnsureKnownRanks()
	if not (C_Spell and C_Spell.GetSpellName) then
		return nil
	end
	local name = C_Spell.GetSpellName(spellID)
	if type(name) ~= "string" or name == "" or SecretBlocked(name) then
		return nil
	end

	local function accept(id)
		id = ReadableNumber(id)
		if not id or id <= 0 or id == spellID or not SameRankFamily(spellID, id) then
			return nil
		end
		local passedRank = RankNumber(spellID)
		local nextRank = RankNumber(id)
		if passedRank and nextRank and nextRank > passedRank then
			return id
		end
		if not PlayerKnowsSpell(spellID) and PlayerKnowsSpell(id) then
			return id
		end
		return nil
	end

	local fromBook = accept(knownByName[name])
	if fromBook then
		return fromBook
	end
	if C_SpellBook and C_SpellBook.FindSpellOverrideByID then
		local upgraded = accept(C_SpellBook.FindSpellOverrideByID(spellID))
		if upgraded then
			return upgraded
		end
	end
	if C_Spell.GetOverrideSpell then
		local upgraded = accept(C_Spell.GetOverrideSpell(spellID))
		if upgraded then
			return upgraded
		end
	end
	if C_Spell.GetSpellIDForSpellIdentifier then
		local upgraded = accept(C_Spell.GetSpellIDForSpellIdentifier(name))
		if upgraded then
			return upgraded
		end
	end

	-- Talent replacement can change the name. Only use it when the stored id
	-- is not the spell the player currently knows.
	if PlayerKnowsSpell(spellID) then
		return nil
	end
	local function knownUpgrade(id)
		id = ReadableNumber(id)
		if id and id > 0 and id ~= spellID and PlayerKnowsSpell(id) then
			return id
		end
		return nil
	end
	if C_SpellBook and C_SpellBook.FindSpellOverrideByID then
		local upgraded = knownUpgrade(C_SpellBook.FindSpellOverrideByID(spellID))
		if upgraded then
			return upgraded
		end
	end
	if C_Spell.GetOverrideSpell then
		local upgraded = knownUpgrade(C_Spell.GetOverrideSpell(spellID))
		if upgraded then
			return upgraded
		end
	end
	return nil
end

local function ReadCostEntry(entry)
	if not CanIndex(entry) then
		return nil
	end
	local powerType = ReadableNumber(entry.type)
	if not powerType or not TRACKED_POWER[powerType] then
		return nil
	end

	-- A secret amount cannot be read or shown. Say so apart from "no cost",
	-- so a spell that had a cost does not lose its text in combat.
	local secretAmount = SecretBlocked(entry.cost) or SecretBlocked(entry.minCost)
	local cost = ReadableNumber(entry.cost)
	local minCost = ReadableNumber(entry.minCost)
	-- Important: cost may be 0 while minCost is the real flat cost (0 is truthy in Lua).
	local amount = nil
	if cost and cost > 0 then
		amount = cost
	elseif minCost and minCost > 0 then
		amount = minCost
	end
	if not amount then
		return nil, nil, nil, secretAmount or nil
	end

	local costPercent = ReadableNumber(entry.costPercent) or 0
	local costPerSec = ReadableNumber(entry.costPerSec) or 0
	-- A per-second cost has no single cast total. A percent cost still carries
	-- the client's resolved flat amount, so it is a normal cost here.
	if costPerSec ~= 0 then
		return nil
	end

	return amount, powerType, costPercent ~= 0
end

--- Best tracked cost in a SpellPowerCostInfo list.
local function BestCostEntry(costs)
	if not CanIndex(costs) then
		return nil
	end
	-- Prefer an entry whose required aura is currently met; otherwise still
	-- use a flat cost so stance abilities (Shield Block, Disarm) show.
	local fallbackAmount, fallbackType, fallbackPercent, anySecret
	for i = 1, #costs do
		local amount, powerType, isPercent, secretAmount = ReadCostEntry(costs[i])
		if secretAmount then
			anySecret = true
		end
		if amount then
			local entry = costs[i]
			local requiredAuraID = ReadableNumber(entry.requiredAuraID)
			if requiredAuraID and requiredAuraID > 0 and entry.hasRequiredAura == false then
				fallbackAmount = fallbackAmount or amount
				fallbackType = fallbackType or powerType
				if fallbackPercent == nil then
					fallbackPercent = isPercent
				end
			else
				return amount, powerType, isPercent
			end
		end
	end
	if fallbackAmount then
		return fallbackAmount, fallbackType, fallbackPercent
	end
	return nil, nil, nil, anySecret or nil
end

-- Spells whose cost read was blocked by a combat secret, by spell id. A
-- secret amount can never be rendered, so the last readable text stands.
local secretCostSpells = {}
local lastDisplay = {}

local function DirectSpellCost(spellID)
	local getCosts = (C_Spell and C_Spell.GetSpellPowerCost) or GetSpellPowerCost
	if not getCosts then
		return nil
	end
	-- The entry fields can be secret in combat; read the list as one call,
	-- as the tooltip reads below already do.
	local ok, costs = pcall(getCosts, spellID)
	if not ok then
		return nil
	end
	local amount, powerType, isPercent, secretAmount = BestCostEntry(costs)
	if amount then
		secretCostSpells[spellID] = nil
	elseif secretAmount then
		secretCostSpells[spellID] = true
	end
	return amount, powerType, isPercent
end

local function TooltipForSpell(spellID)
	if not (C_TooltipInfo and C_TooltipInfo.GetSpellByID) then
		return nil
	end
	-- dontOverride keeps a lower rank from being replaced by the trained rank.
	-- This is a fallback: a failure here must not stop the overlay refresh.
	local ok, data = pcall(C_TooltipInfo.GetSpellByID, spellID, false, true, true)
	if ok and CanIndex(data) then
		return data
	end
	if C_Spell and C_Spell.GetSpellLink and C_TooltipInfo and C_TooltipInfo.GetHyperlink then
		local link = ReadableString(C_Spell.GetSpellLink(spellID))
		if link then
			local linkOk, linkData = pcall(C_TooltipInfo.GetHyperlink, link)
			if linkOk and CanIndex(linkData) then
				return linkData
			end
		end
	end
	return nil
end

--- The cost on the spell's own tooltip. This is the rank's cost even when
--- GetSpellPowerCost returns nothing for an older rank.
local function TooltipSpellCost(spellID)
	if not ns.MatchCostText then
		return nil
	end
	local data = TooltipForSpell(spellID)
	if not data then
		return nil
	end
	local lines = data.lines
	if type(lines) ~= "table" or not CanIndex(lines) then
		return nil
	end
	-- The cost is near the title. Keep the scan short so a description line
	-- that starts with a number and a resource word is not mistaken for it.
	local count = #lines
	if count > 10 then
		count = 10
	end
	for i = 1, count do
		local line = lines[i]
		if CanIndex(line) then
			local text = ReadableString(line.leftText)
			if text then
				local amount, powerType = ns.MatchCostText(text)
				if powerType then
					-- A percent-of-base line has no flat amount. Stop here so
					-- a later description line is not read as the cost.
					if amount and amount > 0 then
						return amount, powerType
					end
					return nil
				end
			end
		end
	end
	return nil
end

--- Tooltip cost, cached until the spellbook or a setting changes.
local function RankCost(spellID)
	if not ns.MatchCostText then
		return nil
	end
	local cached = rankCostCache[spellID]
	if cached then
		return cached[1], cached[2]
	end
	local amount, powerType = TooltipSpellCost(spellID)
	if amount then
		rankCostCache[spellID] = { amount, powerType }
		return amount, powerType
	end
	return nil
end

--- A spell's exact rank cost for the mouse probe and diagnostics.
function ns.TooltipSpellResourceCost(spellID)
	spellID = ReadableNumber(spellID)
	if not spellID or spellID <= 0 then
		return nil
	end
	return RankCost(spellID)
end

--- Spellbook cast of the same name, when `spellID` itself has no flat cost
--- (buff-slot aura ids are often "known" and still have no mana cost).
local function SpellbookCastID(spellID)
	EnsureKnownRanks()
	if not (C_Spell and C_Spell.GetSpellName) then
		return nil
	end
	local name = C_Spell.GetSpellName(spellID)
	if type(name) ~= "string" or name == "" or SecretBlocked(name) then
		return nil
	end
	local known = ReadableNumber(knownByName[name])
	if not known or known <= 0 or known == spellID or not SameRankFamily(spellID, known) then
		return nil
	end
	return known
end

--- Cost of this spell id. No rank rewrite.
function ns.RawSpellResourceCost(spellID)
	spellID = ReadableNumber(spellID)
	if not spellID or spellID <= 0 then
		return nil
	end
	return DirectSpellCost(spellID)
end

--- Flat cost. `exact` keeps the spell on an action button, including a lower
--- rank. Cooldown Manager icons omit it: those viewers often store rank 1,
--- and that cheap cost must not replace the rank the player casts.
function ns.GetSpellResourceCost(spellID, exact)
	spellID = ReadableNumber(spellID)
	if not spellID or spellID <= 0 then
		return nil
	end

	if not exact then
		local current = CurrentRankSpellID(spellID)
		if current then
			return DirectSpellCost(current) or RankCost(current)
		end
		local amount, powerType = DirectSpellCost(spellID)
		if amount then
			return amount, powerType
		end
		amount, powerType = RankCost(spellID)
		if amount then
			return amount, powerType
		end
		local book = SpellbookCastID(spellID)
		if book then
			return DirectSpellCost(book) or RankCost(book)
		end
		return nil
	end

	-- Keep the client's effective cost first. It is what worked before and
	-- includes temporary discounts. The tooltip is only the fallback for
	-- ranks the client has no power-cost data for.
	local amount, powerType = DirectSpellCost(spellID)
	if amount then
		return amount, powerType
	end
	return RankCost(spellID)
end

--- Absolute cost of this spell id for a tooltip. Percent-of-base costs are
--- included once the client has resolved them.
function ns.ResolvedSpellCost(spellID)
	spellID = ReadableNumber(spellID)
	if not spellID or spellID <= 0 then
		return nil
	end
	local amount, powerType = DirectSpellCost(spellID)
	if amount then
		return amount, powerType
	end
	return RankCost(spellID)
end

local function DisplayCost(cost, powerType)
	local db = DB()
	if not db or not db.enabled then
		return nil
	end
	local percentKey = PERCENT_KEY[powerType]
	if percentKey and db[percentKey] then
		local maxPower = ReadableNumber(UnitPowerMax("player", powerType))
		if maxPower and maxPower > 0 then
			local pct = math.floor((cost / maxPower) * 100 + 0.5)
			return tostring(pct) .. "%", powerType
		end
	end
	return tostring(math.floor(cost + 0.5)), powerType
end

local function ActionTooltipCost(action)
	local cached = actionCostCache[action]
	if cached then
		return cached[1], cached[2]
	end
	if not (GameTooltip and GameTooltip.SetAction and ns.MatchCostText) then
		return nil
	end
	if not actionScanner then
		actionScanner = CreateFrame("GameTooltip", "ResourceCostOverlayActionScanner", nil, "GameTooltipTemplate")
		actionScanner:SetOwner(WorldFrame, "ANCHOR_NONE")
	end
	local ok = pcall(actionScanner.SetAction, actionScanner, action)
	if not ok then
		actionScanner:Hide()
		return nil
	end
	local count = actionScanner:NumLines()
	if SecretBlocked(count) or type(count) ~= "number" then
		actionScanner:Hide()
		return nil
	end
	local frameName = actionScanner:GetName()
	for i = 1, count do
		local line = _G[frameName .. "TextLeft" .. i]
		local text = ReadableString(line and line:GetText())
		if text then
			local amount, powerType = ns.MatchCostText(text)
			if powerType then
				if amount and amount > 0 then
					actionCostCache[action] = { amount, powerType }
					actionScanner:Hide()
					return amount, powerType
				end
				break
			end
		end
	end
	actionScanner:Hide()
	return nil
end

--- Cost text for an action slot, read from the tooltip the client shows
--- for that slot. Works for macros and explicit spell ranks.
function ns.ComputeActionDisplay(action)
	local db = DB()
	if not db or not db.enabled or not action or action <= 0 then
		return nil
	end
	local cost, powerType = ActionTooltipCost(action)
	if not cost or not powerType then
		return nil
	end
	return DisplayCost(cost, powerType)
end

--- Full cost display only.
function ns.ComputeDisplay(spellID, exact)
	local db = DB()
	if not db or not db.enabled then
		return nil
	end

	local cost, powerType = ns.GetSpellResourceCost(spellID, exact)
	if not cost or not powerType then
		-- A cost that went secret in combat is unreadable, not gone: keep
		-- the last readable text for the same spell until it can be read
		-- again. A spell that never had a cost has nothing cached.
		if spellID and secretCostSpells[spellID] then
			local cached = lastDisplay[spellID .. ":" .. tostring(exact)]
			if cached then
				return cached[1], cached[2]
			end
		end
		return nil
	end

	local text, displayPower = DisplayCost(cost, powerType)
	if text and spellID then
		lastDisplay[spellID .. ":" .. tostring(exact)] = { text, displayPower }
	end
	return text, displayPower
end

local function ApplyTextStyle(fs, powerType)
	local db = DB()
	if not db or not fs then
		return
	end

	local size = db.fontSize or 9
	local path, flags = ResolveFont()
	local fontKey = path .. ":" .. size .. ":" .. flags
	if fs.fontKey ~= fontKey then
		fs:SetFont(path, size, flags)
		fs.fontKey = fontKey
	end

	local r, g, b = db.colorR or 1, db.colorG or 1, db.colorB or 1
	if db.tintByResource and powerType and POWER_TINT[powerType] then
		local c = POWER_TINT[powerType]
		r, g, b = c[1], c[2], c[3]
	end
	if fs.colorR ~= r or fs.colorG ~= g or fs.colorB ~= b then
		fs:SetTextColor(r, g, b, 1)
		fs.colorR, fs.colorG, fs.colorB = r, g, b
	end
end

local function LayoutOverlay(fs)
	local db = DB()
	if not fs or not db then
		return
	end
	local anchor = db.anchor or "BOTTOMLEFT"
	fs:ClearAllPoints()
	fs:SetPoint(anchor, fs:GetParent(), anchor, db.offsetX or 1, db.offsetY or 1)
end

function ns.EnsureOverlay(button)
	if not button then
		return nil
	end
	local fs = overlays[button]
	if fs then
		local holder = fs:GetParent()
		if holder and holder ~= button and holder.SetFrameLevel and button.GetFrameLevel then
			holder:SetFrameLevel((button:GetFrameLevel() or 0) + 30)
		end
		return fs
	end

	local holder = CreateFrame("Frame", nil, button)
	holder:SetAllPoints(button)
	holder:EnableMouse(false)
	if holder.EnableMouseMotion then
		holder:EnableMouseMotion(false)
	end
	holder:SetFrameLevel((button:GetFrameLevel() or 0) + 30)

	fs = holder:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
	fs:SetJustifyH("CENTER")
	fs:SetJustifyV("MIDDLE")
	fs:Hide()
	overlays[button] = fs
	LayoutOverlay(fs)
	ApplyTextStyle(fs, nil)
	return fs
end

-- `shownText` is the text on screen, nil while hidden. It lets a refresh leave
-- an unchanged label alone.
local function ClearText(fs)
	if fs.shownText ~= nil then
		fs.shownText = nil
		fs:SetText("")
		fs:Hide()
	end
end

function ns.HideOverlay(button)
	local fs = overlays[button]
	if fs then
		ClearText(fs)
	end
end

function ns.ClearAllOverlays()
	for _, fs in pairs(overlays) do
		ClearText(fs)
	end
end

function ns.CacheCooldownSpell(cooldownID, spellID)
	cooldownID = ReadableNumber(cooldownID)
	spellID = ReadableNumber(spellID)
	if cooldownID and spellID and spellID > 0 then
		cooldownSpellCache[cooldownID] = spellID
	end
end

function ns.GetCachedCooldownSpell(cooldownID)
	cooldownID = ReadableNumber(cooldownID)
	if not cooldownID then
		return nil
	end
	return cooldownSpellCache[cooldownID]
end

local function GetEcmeModule()
	if not EllesmereUI or not EllesmereUI._ModuleNS then
		return nil
	end
	return EllesmereUI._ModuleNS["EllesmereUICooldownManager"]
end

local function AddSpellCandidate(list, seen, spellID)
	spellID = ReadableNumber(spellID)
	if spellID and spellID > 0 and not seen[spellID] then
		seen[spellID] = true
		list[#list + 1] = spellID
	end
end

local function AddSpellCandidateList(list, seen, spellIDs)
	if type(spellIDs) ~= "table" or not CanIndex(spellIDs) then
		return
	end
	for i = 1, #spellIDs do
		AddSpellCandidate(list, seen, spellIDs[i])
	end
end

local function AddCooldownInfoCandidates(list, seen, info)
	if not CanIndex(info) then
		return
	end
	AddSpellCandidate(list, seen, info.overrideSpellID)
	AddSpellCandidateList(list, seen, info.linkedSpellIDs)
	AddSpellCandidate(list, seen, info.spellID)
end

--- First id in list that has a flat tracked resource cost.
function ns.PickCostSpellID(spellIDs)
	if type(spellIDs) ~= "table" then
		return nil
	end
	for i = 1, #spellIDs do
		local spellID = ReadableNumber(spellIDs[i])
		if spellID and spellID > 0 and ns.GetSpellResourceCost(spellID) then
			return spellID
		end
	end
	return nil
end

local function ReadCooldownID(child, fc)
	local cdID = ReadableNumber(child.cooldownID)
	if not cdID and CanIndex(child.cooldownInfo) then
		cdID = ReadableNumber(child.cooldownInfo.cooldownID)
	end
	if not cdID and CanIndex(fc) then
		cdID = ReadableNumber(fc.cachedCdID)
	end
	return cdID
end

--- Spell bars already carry a cast id with a cost. Buff viewers often expose a
--- spec aura (no cost) or a secret id while the aura is up, so walk aura,
--- canonical, and linked ids and keep the first one that has a flat cost.
function ns.ResolveCdmSpellID(child)
	if not child then
		return nil
	end

	local list = {}
	local seen = {}
	local eui = GetEcmeModule()
	local fc
	if eui and eui._ecmeFC then
		fc = eui._ecmeFC[child]
	end

	-- Missing-buff placeholders belong to the host addon. Their live spell
	-- getters and cooldown links are secret or shared while any other aura is
	-- up. The icon's spell is the plain id stored on the frame.
	if child._isPlaceholderFrame then
		AddSpellCandidate(list, seen, child._phSpellID)
		if CanIndex(fc) then
			AddSpellCandidate(list, seen, fc.spellID)
		end
		return ns.PickCostSpellID(list)
	end

	if eui and type(eui.GetCanonicalSpellIDForFrame) == "function" then
		local ok, sid = pcall(eui.GetCanonicalSpellIDForFrame, child)
		if ok then
			AddSpellCandidate(list, seen, sid)
		end
	end

	if CanIndex(fc) then
		AddSpellCandidate(list, seen, fc.resolvedSid)
		AddSpellCandidate(list, seen, fc.spellID)
		AddSpellCandidate(list, seen, fc.baseSpellID)
		AddSpellCandidateList(list, seen, fc.linkedSpellIDs)
	end

	local cdID = ReadCooldownID(child, fc)
	if cdID and eui and type(eui._cdmCleanSidByCDID) == "table" then
		AddSpellCandidate(list, seen, eui._cdmCleanSidByCDID[cdID])
	end

	if type(child.GetAuraSpellID) == "function" then
		AddSpellCandidate(list, seen, child:GetAuraSpellID())
	end
	if type(child.GetSpellID) == "function" then
		AddSpellCandidate(list, seen, child:GetSpellID())
	end

	if cdID then
		AddSpellCandidate(list, seen, ns.GetCachedCooldownSpell(cdID))
		if C_CooldownViewer and C_CooldownViewer.GetCooldownViewerCooldownInfo then
			local info = C_CooldownViewer.GetCooldownViewerCooldownInfo(cdID)
			AddCooldownInfoCandidates(list, seen, info)
		end
	end
	AddCooldownInfoCandidates(list, seen, child.cooldownInfo)

	local picked = ns.PickCostSpellID(list)
	if picked and cdID then
		ns.CacheCooldownSpell(cdID, picked)
	end
	return picked
end

local function ReadMacroBody(identifier)
	if GetMacroBody then
		local ok, body = pcall(GetMacroBody, identifier)
		if ok then
			body = ReadableString(body)
			if body and body ~= "" then
				return body
			end
		end
	end
	if GetMacroInfo then
		local ok, _, _, body = pcall(GetMacroInfo, identifier)
		if ok then
			body = ReadableString(body)
			if body and body ~= "" then
				return body
			end
		end
	end
	return nil
end

local function MacroBody(macroIndex)
	return ReadMacroBody(macroIndex)
end

local function MacroSpell(identifier)
	if not GetMacroSpell then
		return nil
	end
	local ok, first, second, third = pcall(GetMacroSpell, identifier)
	if not ok then
		return nil
	end
	local sid = ReadableNumber(first) or ReadableNumber(second) or ReadableNumber(third)
	if sid and sid > 0 then
		return sid
	end
	return nil
end

--- Some host bars report a macro id GetMacroBody does not accept. The macro
--- name is on the button's text region, and GetMacroBody accepts a name.
local function MacroBodyForButton(button)
	if not (button and button.GetRegions and GetMacroBody) then
		return nil
	end
	local regions = { button:GetRegions() }
	for i = 1, #regions do
		local region = regions[i]
		if region and region.GetText then
			local text = ReadableString(region:GetText())
			if text and text ~= "" then
				local ok, body = pcall(GetMacroBody, text)
				if ok then
					body = ReadableString(body)
					if body and body ~= "" then
						return body
					end
				end
			end
		end
	end
	return nil
end

--- Spellbook id for a macro's /cast name, including an explicit rank.
local function ResolveSpellToken(token)
	if not token then
		return nil
	end
	-- /use 13 and /use 14 name an inventory slot, not a spell. A numeric
	-- identifier must never be resolved as a spell id.
	if token:match("^%d+$") then
		return nil
	end
	local name, rank = ns.SplitRankSuffix(token)
	if not name or name == "" then
		return nil
	end
	local id = KnownSpellByName(name, rank)
	if id and (rank or PlayerKnowsSpell(id)) then
		return id
	end
	if C_Spell and C_Spell.GetSpellIDForSpellIdentifier then
		local ok, resolved = pcall(C_Spell.GetSpellIDForSpellIdentifier, token)
		local candidate = ok and ReadableNumber(resolved) or nil
		if not candidate and rank then
			ok, resolved = pcall(C_Spell.GetSpellIDForSpellIdentifier, name)
			candidate = ok and ReadableNumber(resolved) or nil
		end
		if candidate and candidate > 0 and PlayerKnowsSpell(candidate) then
			if rank then
				if RankNumber(candidate) == rank then
					return candidate
				end
			else
				return candidate
			end
		end
	end
	return nil
end

--- Classic returns name, rank, spellID; some clients return a numeric id first.
function ns.ResolveMacroSpellID(macroIndex)
	macroIndex = ReadableNumber(macroIndex)
	if not macroIndex or macroIndex <= 0 then
		return nil
	end

	local body = MacroBody(macroIndex)
	local token, rank
	if body then
		token = ns.FirstCastToken(body)
		if token then
			rank = select(2, ns.SplitRankSuffix(token))
		end
	end

	-- An explicit rank is the one the player wrote, even when the client
	-- reports the macro at its trained rank.
	if rank then
		local exact = ResolveSpellToken(token)
		if exact then
			return exact
		end
	end

	-- A no-rank macro already resolves to the spell it casts. Do not replace
	-- that id with a spellbook rank: the client can report a rank the player
	-- has not trained, which hides a button that used to work.
	local sid = MacroSpell(macroIndex)
	if sid then
		return sid
	end

	-- No rank: if the client did not resolve the macro, leave it to the
	-- action-slot name fallback. A body-parsed name must not replace the
	-- spell id the client already had working.
	if rank and token then
		local parsed = ResolveSpellToken(token)
		if parsed then
			return parsed
		end
	end
	return nil
end

--- Last-resort spell id from the macro body, after GetMacroSpell and the
--- macro name have both failed.
function ns.ResolveMacroBodySpellID(macroIndex)
	macroIndex = ReadableNumber(macroIndex)
	if not macroIndex or macroIndex <= 0 then
		return nil
	end
	local body = MacroBody(macroIndex)
	local token = body and ns.FirstCastToken(body)
	if not token then
		return nil
	end
	return ResolveSpellToken(token)
end

--- Cost of the spell written in the macro body. Passing the name with its
--- rank to GetSpellPowerCost avoids resolving the rank id at all.
function ns.ComputeMacroDisplay(macroIndex, button)
	local db = DB()
	if not db or not db.enabled then
		return nil
	end
	macroIndex = ReadableNumber(macroIndex)
	if not macroIndex or macroIndex <= 0 then
		return nil
	end
	local body = MacroBody(macroIndex)
	if not body then
		body = MacroBodyForButton(button)
	end
	local token = body and ns.FirstCastToken(body)
	if not token or token:match("^%d+$") then
		return nil
	end
	local getCosts = C_Spell and C_Spell.GetSpellPowerCost
	if not getCosts then
		return nil
	end
	local function CostFromIdentifier(identifier)
		local ok, costs = pcall(getCosts, identifier)
		if not ok then
			return nil
		end
		return BestCostEntry(costs)
	end
	local amount, powerType = CostFromIdentifier(token)
	local name, rank = ns.SplitRankSuffix(token)
	if not amount and rank then
		local word = token:match("%((%a+)%s+%d+%)")
		if word then
			amount, powerType = CostFromIdentifier(name .. " (" .. word .. " " .. rank .. ")")
		end
	end
	if not amount then
		local id = ResolveSpellToken(token)
		if id then
			amount, powerType = DirectSpellCost(id)
			if not amount then
				amount, powerType = RankCost(id)
			end
		end
	end
	if not amount then
		return nil
	end
	return DisplayCost(amount, powerType)
end

local function ReadActionInfo(action)
	local ok, rawType, rawID = pcall(GetActionInfo, action)
	if not ok then
		return nil
	end
	return ReadableString(rawType), ReadableNumber(rawID)
end

local function SlotFromName(button)
	local name = button.GetName and button:GetName()
	if type(name) ~= "string" then
		return nil
	end
	local slot = name:match("^EABButton(%d+)$") or name:match("^ActionButton(%d+)$")
	if slot then
		return tonumber(slot)
	end
	return nil
end

--- Action slot a button currently fires. Host bars resolve this into
--- `button.action` and/or the secure `action` attribute.
function ns.ActionSlot(button)
	if not button then
		return nil
	end
	local action
	if button.GetAttribute then
		action = ReadableNumber(button:GetAttribute("action"))
	end
	if not action or action <= 0 then
		action = ReadableNumber(button.action)
	end
	-- Some host bars put a spell id in these fields. A real action slot is
	-- 1-180; fall back to the slot in the button name when it is not.
	if action and action > 0 and action <= 180 then
		return action
	end
	local slot = SlotFromName(button)
	if slot then
		local ok, actionType = pcall(GetActionInfo, slot)
		if ok and actionType then
			return slot
		end
	end
	if action and action > 0 then
		return action
	end
	return nil
end

function ns.ResolveActionSpellID(button)
	local action = ns.ActionSlot(button)
	if not action then
		return nil
	end

	local actionType, id = ReadActionInfo(action)
	if not actionType or not id then
		return nil
	end

	if actionType == "spell" then
		return id
	end
	if actionType == "macro" then
		local sid = ns.ResolveMacroSpellID(id)
		if sid and sid > 0 then
			return sid
		end
		-- Last resort, kept from the version that worked: some macros do not
		-- expose a body or a cast spell. Only accept a known spell.
		if GetActionText and C_Spell and C_Spell.GetSpellIDForSpellIdentifier then
			local name = ReadableString(GetActionText(action))
			if name then
				local ok, resolved = pcall(C_Spell.GetSpellIDForSpellIdentifier, name)
				local candidate = ok and ReadableNumber(resolved) or nil
				if candidate and candidate > 0 and PlayerKnowsSpell(candidate) then
					return candidate
				end
			end
		end
		return ns.ResolveMacroBodySpellID(id)
	end
	-- Some Forever slots report an unusual spell-like type. Never feed an item
	-- or macro id to GetSpellInfo: an unrelated spell could own that number.
	if actionType ~= "item" and actionType ~= "macro" and C_Spell and C_Spell.GetSpellInfo then
		local info = C_Spell.GetSpellInfo(id)
		if CanIndex(info) then
			local sid = ReadableNumber(info.spellID) or id
			if sid and sid > 0 and C_Spell.DoesSpellExist and C_Spell.DoesSpellExist(sid) then
				-- Only accept if it actually has a resource cost candidate.
				if ns.GetSpellResourceCost(sid) then
					return sid
				end
			end
		end
	end
	return nil
end

--- Spell id currently shown on a tracked button, for the mouse probe.
function ns.ButtonSpellID(button)
	return button and overlaySpellIDs[button] or nil
end

function ns.ShowOverlayText(button, text, powerType)
	if not button then
		return
	end
	local db = DB()
	if not db or not db.enabled or not text then
		ns.HideOverlay(button)
		return
	end
	local fs = ns.EnsureOverlay(button)
	if not fs then
		return
	end
	if layoutDirty then
		LayoutOverlay(fs)
	end
	ApplyTextStyle(fs, powerType)
	if fs.shownText ~= text then
		fs:SetText(text)
		if fs.shownText == nil then
			fs:Show()
		end
		fs.shownText = text
	end
	painted[button] = true
end

function ns.UpdateButtonOverlay(button, spellID, exact)
	if not button then
		return
	end

	overlaySpellIDs[button] = spellID

	local db = DB()
	if not db or not db.enabled or not spellID then
		ns.HideOverlay(button)
		return
	end

	local text, powerType = ns.ComputeDisplay(spellID, exact)
	ns.ShowOverlayText(button, text, powerType)
end

function ns.MarkLayoutDirty()
	layoutDirty = true
end

function ns.SetTrackedButtons(list)
	trackedButtons = list or {}
end

function ns.RefreshAll()
	local db = DB()
	if not db or not db.enabled then
		ns.ClearAllOverlays()
		return
	end

	-- Walking CDM viewers and up to 180 action buttons is for new frames, not
	-- for aura or cost text. layoutDirty is set on structural events.
	if layoutDirty and ns.CollectTargets then
		ns.CollectTargets()
	end

	wipe(painted)

	for i = 1, #trackedButtons do
		local entry = trackedButtons[i]
		local button = entry and entry.button
		if button then
			if entry.kind == "cdm" then
				local spellID = entry.spellID or ns.ResolveCdmSpellID(button)
				ns.UpdateButtonOverlay(button, spellID, false)
			else
				local action = ns.ActionSlot(button)
				local actionType, actionID
				if action then
					actionType, actionID = ReadActionInfo(action)
				end

				-- For a macro, the spell written after /cast is the spell the
				-- player actually casts. Its name+rank goes straight to
				-- GetSpellPowerCost, even when GetMacroSpell returns nothing.
				local text, powerType
				if actionType == "macro" and actionID then
					text, powerType = ns.ComputeMacroDisplay(actionID, button)
				end
				if text then
					overlaySpellIDs[button] = nil
					ns.ShowOverlayText(button, text, powerType)
				else
					local spellID = ns.ResolveActionSpellID(button)
					if spellID then
						ns.UpdateButtonOverlay(button, spellID, true)
					elseif action then
						-- Last resort: the action's own tooltip. It follows
						-- #showtooltip, so it may show the trained rank for a
						-- macro that casts a lower rank.
						text, powerType = ns.ComputeActionDisplay(action)
						ns.ShowOverlayText(button, text, powerType)
					end
				end
			end
		end
	end

	-- Whatever this pass gave no text is stale: an untracked button, or a
	-- spell without a cost.
	for button, fs in pairs(overlays) do
		if not painted[button] then
			ClearText(fs)
		end
	end

	layoutDirty = false
end

-- First delayed request arms one timer. Further requests before it fires do
-- nothing. An immediate refresh runs now and drops a timer that has not fired.
function ns.RequestRefresh(immediate)
	if immediate then
		refreshSerial = refreshSerial + 1
		refreshQueued = false
		ns.RefreshAll()
		return
	end
	if refreshQueued then
		return
	end
	refreshQueued = true
	local serial = refreshSerial
	local function Fire()
		if serial ~= refreshSerial or not refreshQueued then
			return
		end
		refreshQueued = false
		ns.RefreshAll()
	end
	if C_Timer and C_Timer.After then
		C_Timer.After(REFRESH_THROTTLE, Fire)
	else
		Fire()
	end
end

-- Delayed refresh for the noisy events (paging, spec, equipment, aura). They
-- coalesce into one refresh through RequestRefresh.
local function RefreshSoon()
	wipe(actionCostCache)
	ns.MarkLayoutDirty()
	ns.RequestRefresh(false)
end

local function InvalidateAndRefresh()
	ns.InvalidateKnownRanks()
	RefreshSoon()
end

local function Prepare()
	ns.InvalidateKnownRanks()
	if ns.InitOptions then
		ns.InitOptions()
	end
	if ns.CreateMinimapButton then
		ns.CreateMinimapButton()
	end
	if ns.HookTargets then
		ns.HookTargets()
	end
	ns.RequestRefresh(true)
end

-- Only needed while the addon is on. { event, unit } pairs are unit events.
local REFRESH_EVENTS = {
	"SPELLS_CHANGED",
	"ACTIONBAR_SLOT_CHANGED",
	"ACTIONBAR_PAGE_CHANGED",
	"UPDATE_BONUS_ACTIONBAR",
	"UPDATE_SHAPESHIFT_FORM",
	"PLAYER_EQUIPMENT_CHANGED",
	"PLAYER_SPECIALIZATION_CHANGED",
	"TRAIT_CONFIG_UPDATED",
	{ "UNIT_AURA", "player" },
	{ "UNIT_MAXPOWER", "player" },
}

local eventsOn = false

local function UpdateEvents()
	local db = DB()
	local active = db and db.enabled and true or false
	if active == eventsOn then
		return
	end
	eventsOn = active
	if active then
		-- Spells and costs may have changed while the events were off.
		ns.InvalidateKnownRanks()
	end
	for i = 1, #REFRESH_EVENTS do
		local entry = REFRESH_EVENTS[i]
		local isUnit = type(entry) == "table"
		local event = isUnit and entry[1] or entry
		if not active then
			driver:UnregisterEvent(event)
		elseif isUnit and driver.RegisterUnitEvent then
			driver:RegisterUnitEvent(event, entry[2])
		else
			driver:RegisterEvent(event)
		end
	end
end

local handlers = {}

function handlers.ADDON_LOADED(name)
	if name ~= ADDON_NAME then
		return
	end
	ns.db = ns.LoadDB(_G.ResourceCostOverlayDB)
	_G.ResourceCostOverlayDB = ns.db
	driver:UnregisterEvent("ADDON_LOADED")
	UpdateEvents()
end

function handlers.PLAYER_LOGIN()
	ns.Welcome()
	Prepare()
end

function handlers.PLAYER_ENTERING_WORLD(isLogin)
	if isLogin then
		return
	end
	Prepare()
end

-- The host addon repaints missing-buff placeholders shortly after the aura event.
-- One shared delay, so a burst of auras arms a single refresh.
local auraQueued = false
local function QueueAuraRefresh()
	if auraQueued then
		return
	end
	auraQueued = true
	C_Timer.After(0.3, function()
		auraQueued = false
		ns.RequestRefresh(false)
	end)
end

function handlers.UNIT_AURA(unit)
	if unit and unit ~= "player" then
		return
	end
	QueueAuraRefresh()
end

function handlers.UNIT_MAXPOWER(unit)
	if unit and unit ~= "player" then
		return
	end
	RefreshSoon()
end

handlers.SPELLS_CHANGED = InvalidateAndRefresh
handlers.PLAYER_SPECIALIZATION_CHANGED = InvalidateAndRefresh
handlers.TRAIT_CONFIG_UPDATED = InvalidateAndRefresh
handlers.ACTIONBAR_SLOT_CHANGED = RefreshSoon
handlers.ACTIONBAR_PAGE_CHANGED = RefreshSoon
handlers.UPDATE_BONUS_ACTIONBAR = RefreshSoon
handlers.UPDATE_SHAPESHIFT_FORM = RefreshSoon
handlers.PLAYER_EQUIPMENT_CHANGED = RefreshSoon

driver:RegisterEvent("ADDON_LOADED")
driver:RegisterEvent("PLAYER_LOGIN")
driver:RegisterEvent("PLAYER_ENTERING_WORLD")

driver:SetScript("OnEvent", function(_, event, arg1)
	local handler = handlers[event]
	if handler then
		handler(arg1)
	end
end)

function ns.SetEnabled(enabled)
	local db = DB()
	if not db then
		return
	end
	db.enabled = enabled and true or false
	UpdateEvents()
	ns.MarkLayoutDirty()
	ns.RequestRefresh(true)
end

-- Every settings row lands here, the enable checkbox included.
function ns.ApplySettings()
	UpdateEvents()
	cachedFontPath, cachedFontFlags = nil, nil
	ns.MarkLayoutDirty()
	ns.RequestRefresh(true)
end
