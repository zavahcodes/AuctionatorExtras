-------------------------------------------------------------------------------
--  Sold per day: a "Sold/day" line on item tooltips with TSM's region average
--  of units sold per day (DBRegionSoldPerDay, "Region Avg Daily Sold" in TSM).
--  It is an average over recent days for the whole region, not the last 24h
--  of this realm: TSM Desktop data has no per-realm sales.
--
--  The value comes from the TSM Desktop data decoded in Modules/TSMPrices.lua
--  (ns.TSMSoldPerDay); without TSM data no line is shown.
-------------------------------------------------------------------------------
local _, ns = ...

if not (TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall
    and Enum and Enum.TooltipDataType) then
    return
end

local LABEL = "Sold/day"

ns.RegisterModule({
    key = "soldPerDay",
    name = "Sales",
    defaults = {
        soldPerDay = true,
    },
    options = {
        { type = "checkbox", key = "soldPerDay", label = "Show sold per day",
          tooltip = "Adds a Sold/day line to item tooltips: TSM's region average of units sold per day "
              .. "(Region Avg Daily Sold), not the last 24 hours of this realm. "
              .. "Needs TSM Desktop data (TradeSkillMaster_AppHelper)." },
    },
})

local function FormatCount(n)
    if n < 10 then return string.format("%.1f", n) end
    local rounded = math.floor(n + 0.5)
    return BreakUpLargeNumbers and BreakUpLargeNumbers(rounded) or tostring(rounded)
end

local function OnItemTooltip(tooltip)
    if not ns.db.soldPerDay or not ns.TSMSoldPerDay or tooltip:IsForbidden() or not tooltip.GetItem then return end
    local _, link = tooltip:GetItem()
    if not link then return end
    local itemID = C_Item.GetItemInfoInstant(link)
    local sold = ns.TSMSoldPerDay(itemID)
    if not sold then return end

    if ns.TooltipBlockStart then ns.TooltipBlockStart(tooltip) end
    tooltip:AddDoubleLine(LABEL, WHITE_FONT_COLOR:WrapTextInColorCode(FormatCount(sold)))
end

TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip)
    local ok, err = pcall(OnItemTooltip, tooltip)
    if not ok then geterrorhandler()(err) end
end)
