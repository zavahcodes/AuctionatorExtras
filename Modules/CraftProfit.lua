-------------------------------------------------------------------------------
--  Craft Profit: an in-game report of which professions and crafts make the
--  most gold, from TSM Desktop prices (Modules/TSMPrices.lua, ns.TSMValue).
--
--  Recipes: the .toc loads ForeverRecipes' generated data files
--  (Data/Recipes.lua, Data/Sources.lua) by relative path, the same way as
--  TSM's AppData.lua. They are plain "local _, ns = ...; ns.X = {...}" tables,
--  so they land in our namespace and ForeverRecipes does not need to be
--  enabled (only installed). This file runs right after them: it keeps a
--  compact copy of what it needs and drops the rest so it can be collected.
--
--  Math (same as the CraftProfit PC program):
--    cost   = sum of reagents, each at min(NPC vendor, realm market value,
--             falling back to region market value)
--    sale   = realm market value x output count, minus the 5% AH cut
--    rank   = per profession, sum of its 10 best no-cooldown recipes by
--             profit x min(sold/day x share, cap)
--    gold/day for cooldown crafts = profit x min(24h / cooldown,
--             sold/day x share / output count)
--  Cooldowns are read from the client (GetSpellBaseCooldown).
-------------------------------------------------------------------------------
local _, ns = ...

local AH_CUT = 0.05
local TOP_RECIPES = 10

local PROFESSION_NAMES = {
    [164] = "Blacksmithing", [165] = "Leatherworking", [171] = "Alchemy", [185] = "Cooking",
    [197] = "Tailoring", [202] = "Engineering", [333] = "Enchanting", [186] = "Mining",
    [129] = "First Aid", [356] = "Fishing", [182] = "Herbalism", [393] = "Skinning", [40] = "Poisons",
}
local ALCHEMY = 171
-- Transmutes that do not use the shared transmute timer (1h, own cooldown).
local OWN_TIMER_TRANSMUTES = { [11479] = true, [11480] = true }
-- Used only when the client returns no cooldown for these (hours, by English name).
local KNOWN_COOLDOWNS = {
    ["Mooncloth"] = 95,
    ["Transmute: Arcanite"] = 47, ["Transmute: Legionite"] = 47,
    ["Transmute: Undeath to Water"] = 23, ["Transmute: Water to Undeath"] = 23,
    ["Transmute: Life to Earth"] = 23, ["Transmute: Earth to Life"] = 23,
    ["Transmute: Fire to Earth"] = 23, ["Transmute: Earth to Water"] = 23,
    ["Transmute: Air to Fire"] = 23, ["Transmute: Water to Air"] = 23,
    ["Transmute: Elemental Fire"] = 1 / 6,
}
-- Crafts that are not profession recipes. Salt Shaker: an item (made by
-- engineers, usable with Leatherworking 250) that refines Deeprock Salt.
local EXTRA_CRAFTS = {
    { key = "saltShaker", name = "Refined Deeprock Salt (Salt Shaker)", skill = 165, level = 250,
      reagents = { 8150, 1 }, product = 15409, count = 1,
      cooldownItem = 15846, cooldownSpell = 19566, fallbackHours = 71,
      note = "Needs a Salt Shaker (buy it on the AH) and Leatherworking 250." },
}

-------------------------------------------------------------------------------
--  Compact the ForeverRecipes data (runs once, at load)
-------------------------------------------------------------------------------
local recipes = {}            -- { id, skill, level, reagents = {id, qty, ...}, product, count }
local vendorPrices = { Horde = {}, Alliance = {} } -- [itemID] = unit price (copper)
local recipeNames = ns.RecipeNames or {}           -- English names, by spell ID
local itemNames = ns.ItemNames or {}               -- English names, by item ID

for id, data in pairs(ns.Recipes or {}) do
    local product = data[4]
    if type(product) == "table" and product[1] then
        recipes[#recipes + 1] = {
            id = id, skill = data[1], level = type(data[2]) == "table" and data[2][1] or 0,
            reagents = type(data[3]) == "table" and data[3] or {},
            product = product[1], count = product[2] or 1,
        }
    end
end

-- Same seller rules as ForeverRecipes' VendorPrice (Pricing/Crafting.lua),
-- without reputation/talent discounts.
local FACTION_GROUP = { Horde = 4, Alliance = 2 }
for itemID, sellers in pairs(ns.VendorSellers or {}) do
    for _, seller in ipairs(sellers) do
        local price, stack = seller.price or seller[2], seller.stack or seller[3] or 1
        if price and price > 0 then
            local unit = price / math.max(1, stack)
            for faction, group in pairs(FACTION_GROUP) do
                local allowed = not (seller.faction == "A" and faction ~= "Alliance")
                    and not (seller.faction == "H" and faction ~= "Horde")
                    and not ((seller.factionGroup == 2 or seller.factionGroup == 4) and seller.factionGroup ~= group)
                    and not (seller.enemyGroup and seller.enemyGroup > 0 and bit.band(seller.enemyGroup, group) ~= 0)
                local prices = vendorPrices[faction]
                if allowed and (not prices[itemID] or unit < prices[itemID]) then prices[itemID] = unit end
            end
        end
    end
end

local hasRecipeData = #recipes > 0

-- Drop everything else from the ForeverRecipes files.
for _, key in ipairs({ "Recipes", "RecipeMeta", "FactionRecipeLines", "RecipeItems", "Trainers",
    "AutomaticRecipes", "AutomaticQuests", "Sellers", "Drops", "OtherDrops", "QuestRewards", "VendorBuy",
    "VendorSellers", "RecipePrice", "RecipeVendorCosts", "MerchantFavorItems", "SourceMeta",
    "RecipeItemBinding", "SeasonalRecipes", "SeasonalNpcs" }) do
    ns[key] = nil
end

-------------------------------------------------------------------------------
--  Names and cooldowns
-------------------------------------------------------------------------------
local function ItemName(itemID)
    local name = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(itemID)
    return name or itemNames[itemID] or ("item:" .. itemID)
end

local function RecipeName(recipe)
    if recipe.name then return recipe.name end
    local name = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(recipe.id)
    if not name and GetSpellInfo then name = GetSpellInfo(recipe.id) end
    return name or recipeNames[recipe.id] or ItemName(recipe.product)
end

local professionNameCache = {}
local function ProfessionName(skill)
    if professionNameCache[skill] then return professionNameCache[skill] end
    local name
    if C_TradeSkillUI and C_TradeSkillUI.GetTradeSkillDisplayName then
        local ok, display = pcall(C_TradeSkillUI.GetTradeSkillDisplayName, skill)
        if ok and type(display) == "string" and display ~= "" then name = display end
    end
    name = name or PROFESSION_NAMES[skill] or tostring(skill)
    professionNameCache[skill] = name
    return name
end

local GetBaseCooldown = (C_Spell and C_Spell.GetSpellBaseCooldown) or GetSpellBaseCooldown

-- Spell cooldown in hours, or nil when it has none (under a minute).
local function SpellCooldownHours(spellID)
    if not (GetBaseCooldown and spellID) then return nil end
    local ok, ms = pcall(GetBaseCooldown, spellID)
    if ok and type(ms) == "number" and ms >= 60000 then return ms / 3600000 end
    return nil
end

local cooldownCache = {}
local function CooldownHours(recipe)
    local cached = cooldownCache[recipe]
    if cached ~= nil then return cached or nil end
    local hours
    if recipe.cooldownItem then
        local spellID = C_Item and C_Item.GetItemSpell and select(2, C_Item.GetItemSpell(recipe.cooldownItem))
        hours = SpellCooldownHours(spellID) or SpellCooldownHours(recipe.cooldownSpell)
        if not hours or hours < 1 then hours = recipe.fallbackHours end
    else
        hours = SpellCooldownHours(recipe.id) or KNOWN_COOLDOWNS[recipeNames[recipe.id] or ""]
    end
    cooldownCache[recipe] = hours or false
    return hours
end

local function SharedGroup(recipe)
    local english = recipeNames[recipe.id] or ""
    if recipe.skill == ALCHEMY and english:find("^Transmute") and not OWN_TIMER_TRANSMUTES[recipe.id] then
        return "transmute"
    end
    return nil
end

-------------------------------------------------------------------------------
--  Calculation
-------------------------------------------------------------------------------
local cache -- { recipes = {...}, professions = {...}, cooldowns = {...} }

local function Value(field, itemID)
    local v = ns.TSMValue and ns.TSMValue(field, itemID)
    return v and v > 0 and v or nil
end

local function Evaluate(recipe, vendor, share, cap)
    local sell = Value("marketValue", recipe.product)
    if not sell then return nil end
    local cost, reagents = 0, {}
    local list = recipe.reagents
    for i = 1, #list - 1, 2 do
        local itemID, qty = list[i], list[i + 1]
        local unit, source = vendor[itemID], "NPC"
        local ah = Value("marketValue", itemID) or Value("regionMarketValue", itemID)
        if ah and (not unit or ah < unit) then unit, source = ah, "AH" end
        if not unit then return nil end
        cost = cost + unit * qty
        reagents[#reagents + 1] = { itemID = itemID, qty = qty, unit = unit, source = source }
    end
    local net = sell * (1 - AH_CUT) * recipe.count
    local profit = net - cost
    local sold = (Value("regionSoldPerDay", recipe.product) or 0) / 1000
    local row = {
        recipe = recipe, name = RecipeName(recipe), prof = ProfessionName(recipe.skill), level = recipe.level,
        product = recipe.product, count = recipe.count, sell = sell, net = net, cost = cost, profit = profit,
        pct = cost > 0 and profit / cost * 100 or 0, sold = sold,
        rate = (Value("regionSalePercent", recipe.product) or 0) / 1000,
        auctions = Value("numAuctions", recipe.product) or 0, minBuyout = Value("minBuyout", recipe.product),
        reagents = reagents, cooldown = CooldownHours(recipe), group = SharedGroup(recipe), note = recipe.note,
    }
    row.daily = (not row.cooldown and profit > 0) and profit * math.min(sold * share, cap) or 0
    return row
end

local function Compute()
    if cache then return cache end
    local share, cap = (ns.db.craftShare or 20) / 100, ns.db.craftCap or 5
    local vendor = vendorPrices[UnitFactionGroup("player") == "Alliance" and "Alliance" or "Horde"]

    local rows = {}
    local function Add(recipe)
        local row = Evaluate(recipe, vendor, share, cap)
        if row then rows[#rows + 1] = row end
    end
    for _, recipe in ipairs(recipes) do Add(recipe) end
    for _, recipe in ipairs(EXTRA_CRAFTS) do Add(recipe) end

    -- Professions (no-cooldown recipes with profit, >= 1 sold/day, listed on the AH)
    local byProf = {}
    for _, row in ipairs(rows) do
        local p = byProf[row.prof]
        if not p then
            p = { prof = row.prof, priced = 0, profitable = 0, liquid = {}, daily = 0 }
            byProf[row.prof] = p
        end
        p.priced = p.priced + 1
        if row.profit > 0 then p.profitable = p.profitable + 1 end
        if not row.cooldown and row.profit > 0 and row.sold >= 1 and row.auctions >= 1 then
            p.liquid[#p.liquid + 1] = row
        end
    end
    local professions = {}
    for _, p in pairs(byProf) do
        table.sort(p.liquid, function(a, b) return a.daily > b.daily end)
        p.best = {}
        for i = 1, math.min(TOP_RECIPES, #p.liquid) do
            p.best[i] = p.liquid[i]
            p.daily = p.daily + p.liquid[i].daily
        end
        p.numLiquid = #p.liquid
        local names = {}
        for i = 1, math.min(3, #p.best) do names[i] = p.best[i].name end
        p.bestText = table.concat(names, ", ")
        professions[#professions + 1] = p
    end
    table.sort(professions, function(a, b) return a.daily > b.daily end)

    -- Cooldown crafts
    local cooldowns = {}
    for _, row in ipairs(rows) do
        if row.cooldown and row.profit > 0 then
            local crafts = 24 / row.cooldown
            local demand = row.sold * share / math.max(row.count, 1)
            row.crafts, row.limited = crafts, false
            if crafts > demand then row.crafts, row.limited = demand, true end
            row.perDay = row.profit * row.crafts
            cooldowns[#cooldowns + 1] = row
        end
    end
    table.sort(cooldowns, function(a, b) return a.perDay > b.perDay end)
    local seenGroup = {}
    for _, row in ipairs(cooldowns) do
        if row.group then
            row.groupBest = not seenGroup[row.group]
            seenGroup[row.group] = true
        end
    end

    cache = { recipes = rows, professions = professions, cooldowns = cooldowns }
    return cache
end

-------------------------------------------------------------------------------
--  Formatting
-------------------------------------------------------------------------------
local function Money(copper)
    if not copper then return "-" end
    local negative = copper < 0
    copper = math.floor(math.abs(copper) + 0.5)
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    local text
    if g > 0 then
        text = string.format("%s|cffffd700g|r %02d|cffc7c7cfs|r", BreakUpLargeNumbers and BreakUpLargeNumbers(g) or g, s)
    elseif s > 0 then
        text = string.format("%d|cffc7c7cfs|r %02d|cffeda55fc|r", s, c)
    else
        text = string.format("%d|cffeda55fc|r", c)
    end
    return negative and ("-" .. text) or text
end

local function Hours(h)
    if not h then return "" end
    if h < 1 then return string.format("%d min", math.floor(h * 60 + 0.5)) end
    if h >= 48 then return string.format("%gh (%.1fd)", math.floor(h * 10 + 0.5) / 10, h / 24) end
    return string.format("%gh", math.floor(h * 10 + 0.5) / 10)
end

local GREEN, RED, GREY = { 0.3, 0.85, 0.4 }, { 1, 0.4, 0.35 }, { 0.65, 0.65, 0.65 }
local function ProfitColor(row) return row.profit > 0 and GREEN or RED end

-------------------------------------------------------------------------------
--  Tooltips
-------------------------------------------------------------------------------
local function RecipeTooltip(owner, row)
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:SetItemByID(row.product)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(row.name .. (row.count ~= 1 and string.format(" (x%g)", row.count) or ""), 1, 0.82, 0)
    for _, r in ipairs(row.reagents) do
        GameTooltip:AddDoubleLine(string.format("%gx %s", r.qty, ItemName(r.itemID)),
            Money(r.unit * r.qty) .. " |cff999999" .. r.source .. "|r", 1, 1, 1, 1, 1, 1)
    end
    GameTooltip:AddDoubleLine("Cost", Money(row.cost), 1, 0.82, 0, 1, 1, 1)
    GameTooltip:AddDoubleLine("Sale (after 5% cut)", Money(row.net), 1, 0.82, 0, 1, 1, 1)
    local c = ProfitColor(row)
    GameTooltip:AddDoubleLine("Profit", Money(row.profit), 1, 0.82, 0, c[1], c[2], c[3])
    if row.cooldown then
        GameTooltip:AddDoubleLine("Cooldown", Hours(row.cooldown), 1, 0.82, 0, 1, 1, 1)
    end
    if row.note then GameTooltip:AddLine(row.note, 0.7, 0.7, 0.7, true) end
    GameTooltip:Show()
end

local function ProfessionTooltip(owner, p)
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:AddLine(p.prof, 1, 0.82, 0)
    GameTooltip:AddLine("Best no-cooldown recipes (estimated gold/day)", 0.7, 0.7, 0.7)
    for _, row in ipairs(p.best) do
        GameTooltip:AddDoubleLine(string.format("%s  |cff999999%.1f sold/day|r", row.name, row.sold),
            Money(row.daily), 1, 1, 1, 1, 1, 1)
    end
    if #p.best == 0 then GameTooltip:AddLine("None with profit and demand.", 1, 1, 1) end
    GameTooltip:Show()
end

-------------------------------------------------------------------------------
--  List widget: header with sortable columns, fixed rows, wheel + scroll bar
-------------------------------------------------------------------------------
local ROW_HEIGHT, NUM_ROWS, HEADER_HEIGHT = 20, 19, 22

local function ListUpdate(list)
    local data = list.data or {}
    local maxOffset = math.max(0, #data - NUM_ROWS)
    list.offset = math.max(0, math.min(list.offset, maxOffset))
    for i, rowFrame in ipairs(list.rows) do
        local d = data[list.offset + i]
        rowFrame.data = d
        rowFrame:SetShown(d ~= nil)
        if d then
            for c, col in ipairs(list.columns) do
                local cell = rowFrame.cells[c]
                cell:SetText(col.text(d))
                local color = col.color and col.color(d)
                if color then cell:SetTextColor(color[1], color[2], color[3]) else cell:SetTextColor(1, 1, 1) end
            end
        end
    end
    if list.scrollBar then
        list.syncing = true
        pcall(function()
            list.scrollBar:SetVisibleExtentPercentage(#data > 0 and math.min(1, NUM_ROWS / #data) or 1)
            list.scrollBar:SetScrollPercentage(maxOffset > 0 and list.offset / maxOffset or 0)
        end)
        list.syncing = false
        list.scrollBar:SetShown(maxOffset > 0)
    end
end

local function ListSort(list)
    local col = list.columns[list.sortColumn]
    if not (col and list.data) then return end
    local key, dir = col.sort or col.text, list.sortAscending
    table.sort(list.data, function(a, b)
        local x, y = key(a), key(b)
        if x == y then return false end
        if type(x) ~= type(y) then x, y = tostring(x), tostring(y) end
        if dir then return x < y end
        return x > y
    end)
    for i, header in ipairs(list.headers) do
        local arrow = (i == list.sortColumn) and (dir and " ^" or " v") or ""
        header.label:SetText(list.columns[i].title .. arrow)
    end
end

local function ListSetData(list, data)
    list.data = data
    list.offset = 0
    ListSort(list)
    ListUpdate(list)
end

local function CreateList(parent, columns, defaultSort, onEnter)
    local list = CreateFrame("Frame", nil, parent)
    list.columns, list.rows, list.headers, list.offset = columns, {}, {}, 0
    list.sortColumn, list.sortAscending = defaultSort, false

    local x = 0
    for i, col in ipairs(columns) do
        local header = CreateFrame("Button", nil, list)
        header:SetPoint("TOPLEFT", x, 0)
        header:SetSize(col.width, HEADER_HEIGHT)
        header.label = header:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        header.label:SetPoint("LEFT", 4, 0)
        header.label:SetPoint("RIGHT", -4, 0)
        header.label:SetJustifyH(col.align or "LEFT")
        header.label:SetText(col.title)
        header:SetHighlightTexture("Interface\\Buttons\\UI-Listbox-Highlight2", "ADD")
        header:GetHighlightTexture():SetAlpha(0.3)
        header:SetScript("OnClick", function()
            if list.sortColumn == i then
                list.sortAscending = not list.sortAscending
            else
                list.sortColumn, list.sortAscending = i, col.ascending == true
            end
            ListSort(list)
            ListUpdate(list)
        end)
        list.headers[i] = header
        x = x + col.width
    end
    local line = list:CreateTexture(nil, "ARTWORK")
    line:SetColorTexture(1, 1, 1, 0.15)
    line:SetPoint("TOPLEFT", 0, -HEADER_HEIGHT)
    line:SetPoint("TOPRIGHT", 0, -HEADER_HEIGHT)
    line:SetHeight(1)

    for r = 1, NUM_ROWS do
        local row = CreateFrame("Button", nil, list)
        row:SetHeight(ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 0, -HEADER_HEIGHT - 2 - (r - 1) * ROW_HEIGHT)
        row:SetPoint("RIGHT", list, "RIGHT", -16, 0)
        local bg = row:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(1, 1, 1, r % 2 == 0 and 0.04 or 0)
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row.cells = {}
        local cx = 0
        for c, col in ipairs(columns) do
            local cell = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            cell:SetPoint("LEFT", cx + 4, 0)
            cell:SetWidth(col.width - 8)
            cell:SetJustifyH(col.align or "LEFT")
            cell:SetWordWrap(false)
            row.cells[c] = cell
            cx = cx + col.width
        end
        row:SetScript("OnEnter", function(self) if self.data and onEnter then onEnter(self, self.data) end end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        list.rows[r] = row
    end

    list:EnableMouseWheel(true)
    list:SetScript("OnMouseWheel", function(self, delta)
        self.offset = self.offset - delta * 3
        ListUpdate(self)
    end)

    local ok, bar = pcall(CreateFrame, "EventFrame", nil, list, "MinimalScrollBar")
    if ok and bar and bar.RegisterCallback then
        bar:SetPoint("TOPRIGHT", list, "TOPRIGHT", -2, -HEADER_HEIGHT - 4)
        bar:SetPoint("BOTTOMRIGHT", list, "BOTTOMRIGHT", -2, 4)
        bar:RegisterCallback("OnScroll", function(...)
            if list.syncing then return end
            local pct = select(select("#", ...), ...)
            if type(pct) ~= "number" then return end
            local maxOffset = math.max(0, #(list.data or {}) - NUM_ROWS)
            list.offset = math.floor(pct * maxOffset + 0.5)
            ListUpdate(list)
        end, list)
        list.scrollBar = bar
    end
    return list
end

-------------------------------------------------------------------------------
--  Window
-------------------------------------------------------------------------------
local frame, lists, tabs, filters, statusText, emptyText, footer
local activeTab = 1

local PROFESSION_COLUMNS = {
    { title = "Profession", width = 150, text = function(p) return p.prof end, ascending = true },
    { title = "Est. gold/day", width = 120, align = "RIGHT", text = function(p) return Money(p.daily) end,
      sort = function(p) return p.daily end },
    { title = "Priced", width = 60, align = "RIGHT", text = function(p) return p.priced end },
    { title = "Profitable", width = 75, align = "RIGHT", text = function(p) return p.profitable end },
    { title = "With demand", width = 85, align = "RIGHT", text = function(p) return p.numLiquid end },
    { title = "Best recipes", width = 370, text = function(p) return p.bestText end, ascending = true },
}

local function CooldownNote(row)
    local notes = {}
    if row.group then notes[#notes + 1] = row.groupBest and "shared timer, best" or "shared timer, doesn't stack" end
    if row.limited then notes[#notes + 1] = string.format("demand-limited (~%.0f/day)", row.crafts) end
    if row.note then notes[#notes + 1] = row.note end
    return table.concat(notes, "; ")
end

local COOLDOWN_COLUMNS = {
    { title = "Craft", width = 200, text = function(r) return r.name end, ascending = true },
    { title = "Profession", width = 95, text = function(r) return r.prof end, ascending = true },
    { title = "Cooldown", width = 75, text = function(r) return Hours(r.cooldown) end, sort = function(r) return r.cooldown end },
    { title = "Profit/craft", width = 95, align = "RIGHT", text = function(r) return Money(r.profit) end,
      sort = function(r) return r.profit end, color = ProfitColor },
    { title = "Gold/day", width = 95, align = "RIGHT", text = function(r) return Money(r.perDay) end,
      sort = function(r) return r.perDay end },
    { title = "Sold/day", width = 60, align = "RIGHT", text = function(r) return string.format("%.1f", r.sold) end,
      sort = function(r) return r.sold end },
    { title = "AH", width = 40, align = "RIGHT", text = function(r) return r.auctions end },
    { title = "Notes", width = 200, text = CooldownNote, color = function() return GREY end },
}

local RECIPE_COLUMNS = {
    { title = "Recipe", width = 205, text = function(r) return r.name end, ascending = true },
    { title = "Profession", width = 95, text = function(r) return r.prof end, ascending = true },
    { title = "Skill", width = 40, align = "RIGHT", text = function(r) return r.level end },
    { title = "Sale", width = 90, align = "RIGHT", text = function(r) return Money(r.net) end, sort = function(r) return r.net end },
    { title = "Cost", width = 90, align = "RIGHT", text = function(r) return Money(r.cost) end, sort = function(r) return r.cost end },
    { title = "Profit", width = 90, align = "RIGHT", text = function(r) return Money(r.profit) end,
      sort = function(r) return r.profit end, color = ProfitColor },
    { title = "%", width = 50, align = "RIGHT", text = function(r) return string.format("%.0f%%", r.pct) end,
      sort = function(r) return r.pct end },
    { title = "Sold/day", width = 60, align = "RIGHT", text = function(r) return string.format("%.1f", r.sold) end,
      sort = function(r) return r.sold end },
    { title = "Sell %", width = 50, align = "RIGHT", text = function(r) return string.format("%.0f%%", r.rate * 100) end,
      sort = function(r) return r.rate end },
    { title = "AH", width = 40, align = "RIGHT", text = function(r) return r.auctions end },
    { title = "CD", width = 50, text = function(r) return r.cooldown and Hours(r.cooldown) or "" end,
      sort = function(r) return r.cooldown or 0 end },
}

local function FilteredRecipes(data)
    local out = {}
    local prof = filters.profession
    local minSold = tonumber(filters.minSold:GetText()) or 0
    local query = (filters.search:GetText() or ""):lower()
    local losses = filters.losses:GetChecked()
    for _, row in ipairs(data.recipes) do
        if (not prof or row.prof == prof) and row.sold >= minSold and (losses or row.profit > 0)
            and (query == "" or row.name:lower():find(query, 1, true)) then
            out[#out + 1] = row
        end
    end
    return out
end

local function Refresh()
    if not (frame and frame:IsShown()) then return end
    local hasTSM, realmTime = false, 0
    if ns.TSMDataInfo then hasTSM, realmTime = ns.TSMDataInfo() end
    local problem
    if not hasRecipeData then
        problem = "No recipe data. Craft Profit reads ForeverRecipes' data files: install the ForeverRecipes addon "
            .. "(it doesn't need to be enabled) and /reload."
    elseif not hasTSM then
        problem = "No TSM Desktop data for this realm. Sync the TSM Desktop app (TradeSkillMaster_AppHelper) and /reload."
    end
    emptyText:SetText(problem or "")
    emptyText:SetShown(problem ~= nil)
    for i, list in ipairs(lists) do list:SetShown(not problem and i == activeTab) end
    filters.bar:SetShown(not problem and activeTab == 3)
    for i, tab in ipairs(tabs) do
        if i == activeTab then tab:LockHighlight() else tab:UnlockHighlight() end
    end
    if problem then statusText:SetText("") return end

    local data = Compute()
    statusText:SetText(string.format("%s  |cff999999TSM data %s  -  %d recipes priced|r", GetRealmName() or "",
        realmTime > 0 and date("%Y-%m-%d %H:%M", realmTime) or "?", #data.recipes))
    footer:SetText(string.format("Sale = realm market value minus 5%% AH cut. Cost = cheapest of NPC vendor / AH per "
        .. "reagent. Sold/day = TSM region average. Estimates assume you capture %d%% of daily sales (max %d/day per "
        .. "recipe). Hover a row for details.", ns.db.craftShare or 20, ns.db.craftCap or 5))
    if activeTab == 1 then
        ListSetData(lists[1], data.professions)
    elseif activeTab == 2 then
        ListSetData(lists[2], data.cooldowns)
    else
        ListSetData(lists[3], FilteredRecipes(data))
    end
end

local function ProfessionMenu(button)
    local names = {}
    for _, p in ipairs(Compute().professions) do names[#names + 1] = p.prof end
    table.sort(names)
    local function Select(value)
        filters.profession = value
        button:SetText(value or "All professions")
        Refresh()
    end
    if MenuUtil and MenuUtil.CreateContextMenu then
        MenuUtil.CreateContextMenu(button, function(_, root)
            root:CreateRadio("All professions", function() return filters.profession == nil end, function() Select(nil) end)
            for _, name in ipairs(names) do
                root:CreateRadio(name, function() return filters.profession == name end, function() Select(name) end)
            end
        end)
    else
        -- No menu API: cycle through the professions.
        local nextValue = names[1]
        for i, name in ipairs(names) do
            if name == filters.profession then nextValue = names[i + 1] end
        end
        Select(nextValue)
    end
end

local function CreateEditBox(parent, width, label, anchor, text)
    local title = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    title:SetPoint("LEFT", anchor, "RIGHT", 16, 0)
    title:SetText(label)
    local box = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    box:SetSize(width, 20)
    box:SetPoint("LEFT", title, "RIGHT", 10, 0)
    box:SetAutoFocus(false)
    box:SetText(text or "")
    box:SetScript("OnEscapePressed", box.ClearFocus)
    box:SetScript("OnEnterPressed", box.ClearFocus)
    box:SetScript("OnTextChanged", function(_, userInput) if userInput then Refresh() end end)
    return box
end

local function CreateWindow()
    frame = CreateFrame("Frame", "AuctionatorExtrasCraftProfitFrame", UIParent, "BasicFrameTemplateWithInset")
    frame:SetSize(910, 590)
    frame:SetPoint("CENTER")
    frame:SetFrameStrata("HIGH")
    frame:SetToplevel(true)
    frame:SetMovable(true)
    frame:SetClampedToScreen(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    frame:SetScript("OnShow", Refresh)
    frame:Hide()
    table.insert(UISpecialFrames, frame:GetName())

    local title = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetPoint("TOP", 0, -5)
    title:SetText("Craft Profit")

    tabs = {}
    for i, name in ipairs({ "Professions", "Cooldowns", "Recipes" }) do
        local tab = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
        tab:SetSize(120, 22)
        tab:SetPoint("TOPLEFT", 14 + (i - 1) * 124, -32)
        tab:SetText(name)
        tab:SetScript("OnClick", function() activeTab = i; Refresh() end)
        tabs[i] = tab
    end
    statusText = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    statusText:SetPoint("RIGHT", frame, "TOPRIGHT", -16, -43)
    statusText:SetJustifyH("RIGHT")

    -- Recipe filters
    filters = { bar = CreateFrame("Frame", nil, frame) }
    filters.bar:SetPoint("TOPLEFT", 14, -60)
    filters.bar:SetPoint("TOPRIGHT", -14, -60)
    filters.bar:SetHeight(24)
    local profButton = CreateFrame("Button", nil, filters.bar, "UIPanelButtonTemplate")
    profButton:SetSize(150, 22)
    profButton:SetPoint("LEFT", 0, 0)
    profButton:SetText("All professions")
    profButton:SetScript("OnClick", ProfessionMenu)
    filters.minSold = CreateEditBox(filters.bar, 40, "Min sold/day", profButton, tostring(ns.db.craftMinSold or 1))
    filters.minSold:HookScript("OnTextChanged", function(self)
        local v = tonumber(self:GetText())
        if v then ns.db.craftMinSold = v end
    end)
    filters.search = CreateEditBox(filters.bar, 160, "Search", filters.minSold, "")
    filters.losses = CreateFrame("CheckButton", nil, filters.bar, "UICheckButtonTemplate")
    filters.losses:SetSize(22, 22)
    filters.losses:SetPoint("LEFT", filters.search, "RIGHT", 16, 0)
    filters.losses:SetScript("OnClick", Refresh)
    local lossesLabel = filters.bar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    lossesLabel:SetPoint("LEFT", filters.losses, "RIGHT", 2, 0)
    lossesLabel:SetText("Show losses")

    local function Place(list, top)
        list:SetPoint("TOPLEFT", 14, top)
        list:SetPoint("BOTTOMRIGHT", -12, 44)
    end
    lists = {
        CreateList(frame, PROFESSION_COLUMNS, 2, ProfessionTooltip),
        CreateList(frame, COOLDOWN_COLUMNS, 5, RecipeTooltip),
        CreateList(frame, RECIPE_COLUMNS, 6, RecipeTooltip),
    }
    Place(lists[1], -62)
    Place(lists[2], -62)
    Place(lists[3], -90)

    emptyText = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    emptyText:SetPoint("CENTER")
    emptyText:SetWidth(600)

    footer = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    footer:SetPoint("BOTTOMLEFT", 16, 12)
    footer:SetPoint("BOTTOMRIGHT", -16, 12)
    footer:SetJustifyH("LEFT")
    footer:SetWordWrap(true)
end

local function Toggle()
    if not frame then CreateWindow() end
    frame:SetShown(not frame:IsShown())
end

-------------------------------------------------------------------------------
--  Module registration
-------------------------------------------------------------------------------
ns.RegisterModule({
    key = "craftProfit",
    name = "Craft Profit",
    defaults = {
        craftShare = 20,
        craftCap = 5,
        craftMinSold = 1,
    },
    options = {
        { type = "slider", key = "craftShare", label = "Share of daily sales (%)", min = 5, max = 100, step = 5,
          tooltip = "Craft Profit estimates gold/day assuming you sell this percentage of the units the region "
              .. "sells per day (TSM's region sold/day)." },
        { type = "slider", key = "craftCap", label = "Max units/day per recipe", min = 1, max = 20, step = 1,
          tooltip = "Upper limit of units per recipe and day in the profession ranking." },
        { type = "button", label = "Craft profit report", buttonText = "Open",
          tooltip = "Opens the Craft Profit window (also /aucx crafts). Needs TSM Desktop data and the "
              .. "ForeverRecipes addon installed.",
          onClick = Toggle },
    },
    Refresh = function()
        cache = nil
        Refresh()
    end,
})

ns.RegisterSlash("crafts", Toggle)
