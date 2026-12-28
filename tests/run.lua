-- Unit tests for the pure parts of Spell Resources.
--   luajit tests/run.lua
--   lua5.1 tests/run.lua
-- Core.lua is run against stand-in frames. Targets.lua, Options.lua,
-- and MinimapButton.lua are not loaded. Database.lua,
-- SpellText.lua, Efficiency.lua, and Coefficients.lua are plain Lua.

local root = (arg and arg[0] or "tests/run.lua"):match("^(.*)[/\\]tests[/\\]") or "."

local ns = {}
local function load(file)
	local chunk, err = loadfile(root .. "/" .. file)
	assert(chunk, err)
	chunk("ResourceCostOverlay", ns)
end

load("Database.lua")
load("Profile.lua")
load("SpellText.lua")
load("Efficiency.lua")
load("Coefficients.lua")

local passed, failed = 0, 0

local function eq(actual, expected, label)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label or "value", tostring(expected), tostring(actual)), 2)
	end
end

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed = passed + 1
	else
		failed = failed + 1
		print("FAIL " .. name .. ": " .. tostring(err))
	end
end

test("LoadDB fills defaults", function()
	local db = ns.LoadDB(nil)
	eq(db.enabled, true, "enabled")
	eq(db.showActionBars, false, "showActionBars")
	eq(db.showCdmSpellBars, true, "showCdmSpellBars")
	eq(db.showCdmBuffBars, true, "showCdmBuffBars")
	eq(db.percentMana, true, "percentMana")
	eq(db.percentRage, false, "percentRage")
	eq(db.showMinimapButton, true, "showMinimapButton")
	eq(db.anchor, "BOTTOMLEFT", "anchor")
	eq(db.fontSize, 9, "fontSize")
	eq(db.showEfficiency, true, "showEfficiency")
	eq(db.showThroughput, true, "showThroughput")
	eq(db.showNotes, true, "showNotes")
	eq(db.showNotesShiftOnly, true, "showNotesShiftOnly")
	eq(db.showEfficiencyShiftOnly, false, "showEfficiencyShiftOnly")
	eq(db.showCoefficients, true, "showCoefficients")
	eq(db.showCoefficientsShiftOnly, false, "showCoefficientsShiftOnly")
	eq(db.version, ns.DB_VERSION, "version")
end)

test("LoadDB rejects an unknown anchor", function()
	eq(ns.LoadDB({ version = ns.DB_VERSION, anchor = "MIDDLE" }).anchor, "BOTTOMLEFT")
	eq(ns.LoadDB({ version = ns.DB_VERSION, anchor = "TOP" }).anchor, "TOP")
end)

test("LoadDB clamps offsets and font size", function()
	local db = ns.LoadDB({ version = ns.DB_VERSION, offsetX = 100, offsetY = -100, fontSize = 100 })
	eq(db.offsetX, 40, "offsetX")
	eq(db.offsetY, -40, "offsetY")
	eq(db.fontSize, 32, "fontSize")
end)

test("LoadDB migrates the old single percent toggle", function()
	local db = ns.LoadDB({ version = 7, showAsPercent = true })
	eq(db.percentMana, true, "percentMana")
	eq(db.percentRage, false, "percentRage")
	eq(db.showAsPercent, nil, "showAsPercent")
end)

test("LoadDB splits the old Cooldown Manager toggle", function()
	local db = ns.LoadDB({ version = 6, showCooldownManager = false })
	eq(db.showCdmSpellBars, false, "spell bars")
	eq(db.showCdmBuffBars, false, "buff bars")
	eq(db.showCooldownManager, nil, "old key")
end)

local function near(actual, expected, label)
	if type(actual) ~= "number" or math.abs(actual - expected) > 0.02 then
		error(string.format("%s: expected %s, got %s", label or "value", tostring(expected), tostring(actual)), 2)
	end
end

local function ratioKind(ratios, kind)
	for i = 1, #ratios do
		if ratios[i].kind == kind then
			return ratios[i]
		end
	end
	return nil
end

test("a direct heal reports heal per mana and healing per second", function()
	local lines = { "Heals a friendly target for 2000 to 2200." }
	local cast = { kind = "cast", seconds = 2.5 }
	local ratios = ns.ResourceRatios(lines, 700, "Greater Heal", nil, nil)
	local heal = ratioKind(ratios, "heal")
	near(heal.ratio, 3, "heal/mana")
	local rates = ns.ThroughputRates(lines, cast, "Greater Heal", nil, "mana", nil)
	near(rates.hps, 840, "hps")
	eq(rates.dps, nil, "no dps")
	local suffix = ns.FormatResourceSuffix(lines, 700, "mana", "Greater Heal", nil, nil)
	eq(type(suffix) == "string" and suffix:find("3.00 heal/mana", 1, true) ~= nil, true, "suffix")
	local rate = ns.FormatThroughputSuffix(lines, cast, "mana", "Greater Heal", nil, nil)
	eq(type(rate) == "string" and rate:find("840 hps", 1, true) ~= nil, true, "hps suffix")
end)

test("a direct damage cast reports damage per mana and damage per second", function()
	local lines = { "Causes 100 to 120 Frost damage to the target." }
	local cast = { kind = "cast", seconds = 2 }
	local ratios = ns.ResourceRatios(lines, 50, "Frostbolt", nil, nil)
	near(ratioKind(ratios, "damage").ratio, 2.2, "dmg/mana")
	local rates = ns.ThroughputRates(lines, cast, "Frostbolt", nil, "mana", nil)
	near(rates.dps, 55, "dps")
end)

test("a heal over time is the full heal, paced by its duration", function()
	local lines = { "Heals the target for 45 every 3 sec for 15 sec." }
	local cast = { kind = "instant", seconds = 0 }
	local ratios = ns.ResourceRatios(lines, 100, "Renew", nil, nil)
	near(ratioKind(ratios, "heal").ratio, 2.25, "heal/mana")
	local rates = ns.ThroughputRates(lines, cast, "Renew", nil, "mana", nil)
	near(rates.hps, 15, "hps")
end)

test("impact damage plus damage over time refreshes instead of stacking", function()
	local lines = { "Burns all enemies in the area for 120 damage and an additional 80 damage over 8 sec." }
	local cast = { kind = "cast", seconds = 3 }
	local ratios = ns.ResourceRatios(lines, 300, "Flamestrike", nil, nil)
	local damage = ratioKind(ratios, "damage")
	near(damage.ratio, 200 / 300, "dmg/mana")
	eq(damage.aoe, true, "per target")
	local rates = ns.ThroughputRates(lines, cast, "Flamestrike", nil, "mana", nil)
	near(rates.dps, 50, "dps")
	eq(rates.dpsAoe, true, "dps per target")
	local suffix = ns.FormatResourceSuffix(lines, 300, "mana", "Flamestrike", nil, nil)
	eq(type(suffix) == "string" and suffix:find("per target", 1, true) ~= nil, true, "label")
end)

test("a next swing counts only its bonus", function()
	local lines = { "A strong attack that increases melee damage by 157." }
	local stats = { melee = 500 }
	local ratios = ns.ResourceRatios(lines, 15, "Heroic Strike", stats, nil)
	near(ratioKind(ratios, "damage").ratio, 157 / 15, "bonus")
	local rates = ns.ThroughputRates(lines, { kind = "nextswing" }, "Heroic Strike", stats, "rage", nil)
	eq(rates, nil, "no rate")
end)

test("cleave's next swing does not add the whole weapon hit", function()
	local lines = { "Inflicts 100% weapon damage plus 5 to an enemy and its nearest ally." }
	local stats = { melee = 100 }
	local ratios = ns.ResourceRatios(lines, 20, "Cleave", stats, nil)
	local damage = ratioKind(ratios, "damage")
	near(damage.ratio, 5 / 20, "bonus only")
	eq(damage.aoe, true, "per target")
end)

test("SpellKey strips ranks so Cleave Rank 3 is still a next swing", function()
	eq(ns.SpellKey("Cleave (Rank 3)"), "cleave")
	eq(ns.SpellKey("Heroic Strike Rank 8"), "heroic strike")
	local lines = { "Inflicts 100% weapon damage plus 5 to an enemy and its nearest ally." }
	local stats = { melee = 100 }
	local ratios = ns.ResourceRatios(lines, 20, "Cleave (Rank 3)", stats, nil)
	near(ratioKind(ratios, "damage").ratio, 5 / 20, "bonus only")
end)

test("forgone rage raises the cost of next-swing abilities", function()
	local lines = { "A strong attack that increases melee damage by 157." }
	local stats = { melee = 500, swingRage = 12.456, swingSpeed = 3.6, twoHand = true }
	local ratios = ns.ResourceRatios(lines, 15, "Heroic Strike", stats, nil, "rage")
	near(ratioKind(ratios, "damage").ratio, 157 / (15 + 12.456), "with forgone rage")
	eq(#ratios.notes > 0, true, "has notes")
	eq(ratios.notes[1]:find("bonus damage", 1, true) ~= nil, true, "bonus note")
end)

test("DoT-heavy spells rate DPS over cast plus duration", function()
	-- Immolate-style: 11 impact, 20 over 15 sec, 2 sec cast. DoT share > 45%.
	local lines = { "Burns the enemy for 11 Fire damage and an additional 20 Fire damage over 15 sec." }
	local cast = { kind = "cast", seconds = 2 }
	local rates = ns.ThroughputRates(lines, cast, "Immolate", nil, "mana", nil)
	near(rates.dps, 20 / 17, "dot over cast+duration")
	eq(rates.notes[1]:find("over time", 1, true) ~= nil, true, "dot note")
end)

test("an absorb shield includes mana spent while it holds", function()
	local lines = { "Absorbs 200 damage, draining 2 mana per damage absorbed." }
	local ratios = ns.ResourceRatios(lines, 100, "Mana Shield", nil, nil)
	near(ratioKind(ratios, "absorb").ratio, 200 / 500, "absorb/mana")
end)

test("a finisher uses current combo points, or the highest line", function()
	local lines = { "1 point: 10 damage", "5 points: 50 damage" }
	local atMax = ns.ResourceRatios(lines, 35, "Eviscerate", nil, nil)
	local maxRatio = ratioKind(atMax, "damage")
	near(maxRatio.ratio, 50 / 35, "max")
	eq(maxRatio.comboPoints, 5, "5 CP")
	local atOne = ns.ResourceRatios(lines, 35, "Eviscerate", nil, 1)
	near(ratioKind(atOne, "damage").ratio, 10 / 35, "1 CP")
	eq(ns.ThroughputRates(lines, { kind = "instant", seconds = 0 }, "Eviscerate", nil, "energy", nil), nil, "no rate")
end)

test("an area spell is labeled per target", function()
	local lines = { "Causes 100 Fire damage to all enemies in the area." }
	local ratios = ns.ResourceRatios(lines, 25, "Arcane Explosion", nil, nil)
	eq(ratioKind(ratios, "damage").aoe, true, "aoe")
end)

test("yards and other units are not throughput", function()
	local onlyYards = ns.ResourceRatios({ "The spell reaches 30 yards." }, 10, "Far Sight", nil, nil)
	eq(#onlyYards, 0, "no ratio")
	local lines = { "Heals a friendly target within 40 yards for 500." }
	local ratios = ns.ResourceRatios(lines, 100, "Flash Heal", nil, nil)
	near(ratioKind(ratios, "heal").ratio, 5, "heal")
end)

test("a channel uses its length", function()
	local lines = { "Heals the target for 900 over 3 sec." }
	local rates = ns.ThroughputRates(lines, { kind = "channeled" }, "Penance", nil, "mana", nil)
	near(rates.hps, 300, "hps")
end)

test("an instant uses the global cooldown, and energy is faster", function()
	local lines = { "Deals 300 damage." }
	local cast = { kind = "instant", seconds = 0 }
	near(ns.ThroughputRates(lines, cast, "Strike", nil, "mana", nil).dps, 200, "mana gcd")
	near(ns.ThroughputRates(lines, cast, "Strike", nil, "energy", nil).dps, 300, "energy gcd")
end)

test("a cooldown suppresses the per second rate", function()
	local lines = { "Deals 300 damage." }
	local cast = { kind = "instant", seconds = 0, cooldown = 8 }
	eq(ns.ThroughputRates(lines, cast, "Strike", nil, "focus", nil), nil, "no rate")
	near(ratioKind(ns.ResourceRatios(lines, 40, "Strike", nil, nil), "damage").ratio, 7.5, "still a ratio")
end)

test("an explicit rank splits from the spell name", function()
	local name, rank = ns.SplitRankSuffix("Renew(Rank 1)")
	eq(name, "Renew", "name")
	eq(rank, 1, "rank")
	name, rank = ns.SplitRankSuffix("Lesser Heal")
	eq(name, "Lesser Heal", "unranked name")
	eq(rank, nil, "no rank")
	name, rank = ns.SplitRankSuffix("Lesser Heal(Rank 3)")
	eq(name, "Lesser Heal", "two-word name")
	eq(rank, 3, "two-word rank")
end)

test("a macro body yields its first cast spell", function()
	local body = "#showtooltip Renew\n/cast [@mouseover,help,nodead][help,nodead][@player] Renew(Rank 1)"
	eq(ns.FirstCastToken(body), "Renew(Rank 1)", "macro token")
	eq(ns.FirstCastToken("#showtooltip Lesser Heal\n/cast Lesser Heal"), "Lesser Heal", "two-word spell")
	eq(ns.FirstCastToken("/cast [mod:shift] Renew(Rank 1); Renew"), "Renew(Rank 1)", "first branch")
	eq(ns.FirstCastToken("/castsequence reset=target Renew, Heal"), "Renew", "castsequence")
	eq(ns.FirstCastToken("/cast !Shoot"), "Shoot", "auto repeat")
	eq(ns.FirstCastToken("#showtooltip\n/use 13"), "13", "item use")
	eq(ns.FirstCastToken("/say hello"), nil, "no cast")
end)

test("LoadDB turns the minimap button on and moves it off the 220 angle", function()
	local db = ns.LoadDB({ version = 8, showMinimapButton = false, minimapAngle = 220 })
	eq(db.showMinimapButton, true, "showMinimapButton")
	eq(db.minimapIcon.minimapPos, 245, "minimapPos")
	eq(db.minimapAngle, nil, "old key")
end)

test("LoadDB migrates tooltip notes defaults", function()
	local db = ns.LoadDB({ version = 10 })
	eq(db.showNotes, true, "showNotes")
	eq(db.showNotesShiftOnly, true, "showNotesShiftOnly")
	eq(db.showCoefficients, true, "showCoefficients")
	eq(db.version, 12, "version")
end)

test("coefficient cast seconds follow Forever rules", function()
	near(ns.CoefficientCastSeconds({ kind = "instant" }), 1.5, "instant")
	near(ns.CoefficientCastSeconds({ kind = "cast", seconds = 1.5 }), 1.5, "1.5s")
	near(ns.CoefficientCastSeconds({ kind = "cast", seconds = 3.5 }), 3.5, "3.5s")
	near(ns.CoefficientCastSeconds({ kind = "cast", seconds = 5 }), 3.5, "capped")
	near(ns.CoefficientCastSeconds({ kind = "channeled" }, { duration = 3 }), 3, "channel")
end)

test("direct coefficient shares from cast time", function()
	local direct = { low = 100, high = 120 }
	local share = ns.EstimateCoefficientShares({ kind = "cast", seconds = 3.5 }, direct, nil)
	near(share, 1, "3.5s = 100%")
	share = ns.EstimateCoefficientShares({ kind = "instant" }, direct, nil)
	near(share, 1.5 / 3.5, "instant ~42.9%")
	share = ns.EstimateCoefficientShares({ kind = "cast", seconds = 1.5 }, direct, nil)
	near(share, 1.5 / 3.5, "1.5s ~42.9%")
end)

test("periodic coefficient shares from duration", function()
	local periodic = { low = 50, high = 50, duration = 15 }
	local _, share = ns.EstimateCoefficientShares({ kind = "instant" }, nil, periodic)
	near(share, 1, "15s = 100%")
	periodic = { low = 50, high = 50, duration = 12 }
	_, share = ns.EstimateCoefficientShares({ kind = "instant" }, nil, periodic)
	near(share, 12 / 15, "12s = 80%")
end)

test("hybrid coefficient split uses classic squares", function()
	local direct = { low = 100, high = 120 }
	local periodic = { low = 20, high = 20, duration = 15, ticks = 5 }
	local directShare, periodicShare = ns.EstimateCoefficientShares(
		{ kind = "cast", seconds = 3.5 },
		direct,
		periodic
	)
	-- castPart=1, timePart=1 → each share 0.5
	near(directShare, 0.5, "direct half")
	near(periodicShare, 0.5, "periodic half")
end)

test("channel duration feeds the coefficient cast", function()
	local periodic = { low = 80, high = 80, duration = 3, ticks = 3 }
	local share = ns.EstimateCoefficientShares({ kind = "channeled" }, { low = 10, high = 10 }, periodic)
	-- castPart = 3/3.5, timePart = 3/15; hybrid squares
	local castPart, timePart = 3 / 3.5, 3 / 15
	local total = castPart + timePart
	near(share, castPart * castPart / total, "channel hybrid direct")
end)

test("spell coefficient rows estimate frostbolt and split base from spell power", function()
	local lines = { "Causes 200 to 230 Frost damage to the target." }
	local cast = { kind = "cast", seconds = 3 }
	local stats = { spellDamage = { [5] = 100 }, secret = {} }
	local result = ns.SpellCoefficients(lines, cast, "Frostbolt", stats)
	eq(result ~= nil, true, "has result")
	eq(#result.rows, 1, "one row")
	near(result.rows[1].share, 3 / 3.5, "share")
	eq(result.rows[1].estimate, true, "estimate")
	eq(result.rows[1].text:find("~85.7%", 1, true) ~= nil, true, "percent text")
	-- bonus = floor(100 * 3/3.5) = 85; base 115 to 145
	eq(result.rows[1].text:find("115 to 145", 1, true) ~= nil, true, "base range")
	eq(result.rows[1].text:find("85", 1, true) ~= nil, true, "bonus")
end)

test("healing power coefficient for a direct heal", function()
	local lines = { "Heals a friendly target for 500 to 600." }
	local cast = { kind = "cast", seconds = 2.5 }
	local stats = { spellHealing = 200, secret = {} }
	local result = ns.SpellCoefficients(lines, cast, "Heal", stats)
	eq(result.rows[1].text:find("Healing Power", 1, true) ~= nil, true, "healing label")
	near(result.rows[1].share, 2.5 / 3.5, "share")
end)

test("attack power coefficient from description percent", function()
	local lines = { "Instantly attack for 15% of your attack power." }
	local stats = { ap = 300, secret = {} }
	local result = ns.SpellCoefficients(lines, { kind = "instant" }, "Strike", stats)
	eq(result ~= nil, true, "has result")
	local found
	for i = 1, #result.rows do
		if result.rows[i].kind == "attack" then
			found = result.rows[i]
		end
	end
	eq(found ~= nil, true, "ap row")
	near(found.share, 0.15, "15%")
	eq(found.estimate, false, "exact")
	eq(found.text:find("+45", 1, true) ~= nil, true, "ap bonus")
end)

test("dot amount parsing finds duration and ticks", function()
	local direct, periodic = ns.ReadCoefficientAmounts({
		"Corrupts the target, causing 90 Shadow damage over 18 sec.",
	})
	eq(direct, nil, "no direct")
	eq(periodic.low, 90, "amount")
	eq(periodic.duration, 18, "duration")
	eq(periodic.ticks, nil, "over = whole duration")
	local _, share = ns.EstimateCoefficientShares({ kind = "instant" }, nil, periodic)
	near(share, 18 / 15, "no DoT cap")
end)

test("profile export roundtrips settings", function()
	ns.db = ns.LoadDB({
		version = ns.DB_VERSION,
		offsetX = 8,
		percentRage = true,
		minimapIcon = { minimapPos = 33 },
	})
	local str = ns.ExportProfile()
	eq(str:sub(1, 24), "!JPV:ResourceCostOverlay", "prefix")
	ns.db = ns.LoadDB(nil)
	eq(ns.db.offsetX, 1, "reset")
	eq(ns.ImportProfile(str), true, "import")
	eq(ns.db.offsetX, 8, "offsetX")
	eq(ns.db.percentRage, true, "percentRage")
	eq(ns.db.minimapIcon.minimapPos, 33, "minimapPos")
end)

test("profile import rejects another addon", function()
	ns.db = ns.LoadDB(nil)
	eq(ns.ImportProfile("!JPV:GearStats!{offsetX=8}"), nil, "other")
end)

test("profile import reads data and never runs code", function()
	ns.db = ns.LoadDB(nil)
	local head = "!JPV:ResourceCostOverlay!"
	for _, payload in ipairs({
		"{[\"x\"]=(function() return 1 end)()}",
		"{[\"x\"]=(\"y\"):rep(9)}",
		"{[\"x\"]=1}, 2",
		"{[\"x\"]=1",
		"{[\"x\"]=\"open}",
		"{[\"x\"]=nan}",
		"",
	}) do
		eq(ns.ImportProfile(head .. payload), nil, payload)
	end

	local text = "quote \" slash \\ line\nreturn\r zero\0" .. "1 {[]=,}"
	local before, seen = ns.LoadDB, nil
	ns.LoadDB = function(data)
		seen = data
		return data
	end
	ns.db = { text = text, small = -0.00001, [3] = { on = true, off = false, empty = {} } }
	local ok = ns.ImportProfile(ns.ExportProfile())
	ns.LoadDB = before
	eq(ok, true, "import")
	eq(seen.text, text, "text")
	eq(seen.small, -0.00001, "small")
	eq(seen[3].on, true, "on")
	eq(seen[3].off, false, "off")
	eq(next(seen[3].empty), nil, "empty")
end)

-- A stand-in for any client frame, texture, or font string. It counts calls,
-- and keeps scripts, alpha, shown state, and text.
local function MockFrame()
	local f = { calls = {}, scripts = {}, events = {}, shown = true, alpha = 1 }
	local own = {
		SetScript = function(self, name, fn) self.scripts[name] = fn end,
		GetScript = function(self, name) return self.scripts[name] end,
		SetAlpha = function(self, value) self.alpha = value end,
		Show = function(self) self.shown = true end,
		Hide = function(self) self.shown = false end,
		SetText = function(self, value) self.text = value end,
		RegisterEvent = function(self, event) self.events[event] = true end,
		RegisterUnitEvent = function(self, event) self.events[event] = true end,
		UnregisterEvent = function(self, event) self.events[event] = nil end,
		GetFrameLevel = function() return 1 end,
		IsMoving = function() return false end,
		HasFocus = function() return false end,
	}
	return setmetatable(f, { __index = function(_, key)
		if type(key) ~= "string" or not key:match("^%u") then
			return nil
		end
		return function(self, ...)
			self.calls[key] = (self.calls[key] or 0) + 1
			if own[key] then
				return own[key](self, ...)
			end
			if key:match("^Create") then
				return MockFrame()
			end
			return nil
		end
	end })
end

test("a refresh only touches labels that changed", function()
	local costs = { [11] = 50, [22] = 80 }
	local driver
	_G.issecretvalue = function() return false end
	_G.canaccessvalue = function() return true end
	_G.issecrettable = function() return false end
	_G.canaccesstable = function() return true end
	_G.wipe = function(t)
		for key in pairs(t) do
			t[key] = nil
		end
	end
	_G.CreateFrame = function()
		local f = MockFrame()
		driver = driver or f
		return f
	end
	_G.C_Spell = { GetSpellPowerCost = function(id)
		return { { type = 0, cost = costs[id] or 0 } }
	end }
	local core = setmetatable({}, { __index = ns })
	core.db = ns.LoadDB(nil)
	core.db.percentMana = false
	local chunk = assert(loadfile(root .. "/Core.lua"))
	chunk("ResourceCostOverlay", core)

	local a, b = MockFrame(), MockFrame()
	local labelA, labelB = core.EnsureOverlay(a), core.EnsureOverlay(b)
	local both = {
		{ button = a, kind = "cdm", spellID = 11 },
		{ button = b, kind = "cdm", spellID = 22 },
	}
	core.SetTrackedButtons(both)
	core.RefreshAll()
	eq(labelA.text, "50", "first label")
	eq(labelB.text, "80", "second label")
	eq(labelA.shown, true, "shown")

	local before = labelA.calls.SetText
	costs[22] = 40
	core.RefreshAll()
	eq(labelA.calls.SetText, before, "unchanged label is left alone")
	eq(labelB.text, "40", "changed label updates")

	core.SetTrackedButtons({ both[1] })
	core.RefreshAll()
	eq(labelB.shown, false, "untracked label is hidden")
	eq(labelA.shown, true, "tracked label stays")

	core.SetTrackedButtons(both)
	core.RefreshAll()
	eq(labelB.shown, true, "label comes back")
	eq(labelB.text, "40", "with its text")

	core.SetEnabled(false)
	eq(labelA.shown, false, "disabled hides labels")
	eq(driver.events.UNIT_AURA, nil, "no aura events while disabled")
	eq(driver.events.PLAYER_LOGIN, true, "login event stays")
	core.SetEnabled(true)
	eq(driver.events.UNIT_AURA, true, "aura events return")
	eq(labelA.shown, true, "labels return")

	-- The settings checkbox writes the db and calls ApplySettings.
	core.db.enabled = false
	core.ApplySettings()
	eq(driver.events.UNIT_AURA, nil, "checkbox off drops events")
	core.db.enabled = true
	core.ApplySettings()
	eq(driver.events.UNIT_AURA, true, "checkbox on restores events")
end)

test("an icon with an older rank shows the trained rank's cost", function()
	local scans = 0
	_G.C_TooltipInfo = { GetSpellByID = function()
		scans = scans + 1
		return { lines = { { leftText = "Free Spell" }, { leftText = "Instant" } } }
	end }
	_G.Enum = { SpellBookSpellBank = { Player = 0 }, SpellBookItemType = { Spell = 1 } }
	_G.C_Spell = {
		GetSpellName = function(id) return (id == 11 or id == 22) and "Renew" or "Free Spell" end,
		GetSpellSubtext = function(id) return id == 11 and "Rank 1" or id == 22 and "Rank 2" or nil end,
		GetSpellPowerCost = function(id)
			return { { type = 0, cost = id == 11 and 50 or id == 22 and 100 or 0 } }
		end,
	}
	_G.C_SpellBook = {
		GetNumSpellBookSkillLines = function() return 1 end,
		GetSpellBookSkillLineInfo = function() return { itemIndexOffset = 0, numSpellBookItems = 1 } end,
		GetSpellBookItemInfo = function() return { itemType = 1, spellID = 22, actionID = 22, name = "Renew", subName = "Rank 2" } end,
	}
	local core = setmetatable({}, { __index = ns })
	core.db = ns.LoadDB(nil)
	core.db.percentMana = false
	assert(loadfile(root .. "/Tooltip.lua"))("ResourceCostOverlay", core)
	assert(loadfile(root .. "/Core.lua"))("ResourceCostOverlay", core)
	eq(core.ComputeDisplay(11, false), "100", "trained rank")
	eq(core.ComputeDisplay(11, true), "50", "exact rank")

	eq(core.ComputeDisplay(33, true), nil, "free")
	eq(core.ComputeDisplay(33, true), nil, "still free")
	eq(scans, 1, "a tooltip without a cost is read once")
	eq(core.MatchCostText("30 Mana per sec"), nil, "a per-second cost is not a cast cost")
end)

if failed > 0 then
	print(string.format("%d passed, %d failed", passed, failed))
	os.exit(1)
end
print(string.format("%d passed", passed))
