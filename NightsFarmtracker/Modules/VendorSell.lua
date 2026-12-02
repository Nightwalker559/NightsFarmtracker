------------------------------------------------------------------------
-- Night's Farmtracker - Vendor Sell List
-- Opens next to the merchant window and lists the bag items the Vendor-Only
-- Filter and the Gear AH Threshold treat as vendor goods; one button sells
-- them. With the protection on, one click sells at most PROTECT_MAX items,
-- as many as the merchant's buyback list holds, so a wrong click can still be
-- undone. Off, one click sells the whole list. Warband items stay in the bags
-- unless that option is switched off or their upgrade track (Adventurer, ...) is
-- ticked in the Warband track list; soulbound items stay too once "Keep soulbound
-- items" is on, with a track list of their own; unbound Bind on Equip items stay
-- when "Keep BoE items" is on and their quality is ticked. Forever has no Warband and no tracks. The options live in a window
-- (ns.ToggleVendorSellConfig, Settings\SellConfig.lua) that the gear icon of this
-- window and the one in Settings open. Below the sale list come the bag items of
-- the Delete List, deleted one per click by a second button. With "Confirm trade
-- warning" on, the game's "you can no longer trade this" popup of a tradable item
-- is confirmed for the items of a sale run (the popup never gets to show).
------------------------------------------------------------------------
local _, ns = ...

ns.VENDOR_SELL_PROTECT_MAX = 12   -- the buyback list keeps the last 12 sold items
local PROTECT_MAX   = ns.VENDOR_SELL_PROTECT_MAX
local SELL_INTERVAL = 0.1    -- seconds between two sales, so the server keeps up

local pad, hdrH = ns.PAD, ns.WINDOW_HDR_H
local MIN_VIS_H = ns.DROPLIST_MIN_VIS_H
local BTN_H     = 22
local FTR_H     = 8 + BTN_H + 8
local VALUE_W   = 96         -- value column on the right of each row

local FRAME_NAME = "NightsFarmtrackerVendorSellWnd"
local frame, scrollFrame, listFrame
local items, trash, rows = {}, {}, {}   -- bag items to sell (most gold first), to delete, and their active rows
local selling                -- ticker of the running sale
local Rebuild                -- defined below the rows; the sale run calls it when it ends

-- Both options (Settings, Windows & Buttons) are on until switched off.
local function IsOn(dbKey)
    return NightsFarmtrackerDB[dbKey] ~= false
end

------------------------------------------------------------------------
-- What is for sale: the item data NFT's own rules need (the filter and the
-- threshold look at class, quality and binding), built from the bag link.
------------------------------------------------------------------------
local function BagItemData(itemID, link)
    local name, _, quality, _, _, _, itemSubType, _, _, _, sellPrice, classID, subClassID, bindType = C_Item.GetItemInfo(link)
    if not (classID and sellPrice and sellPrice > 0) then return nil end
    return {
        name = name, itemID = itemID, itemLink = link, classID = classID, subClassID = subClassID,
        quality = quality, itemSubType = itemSubType, isVendorTrash = (quality == 0),
        isBoE = (bindType == ns.BIND_ON_EQUIP), isBoP = (bindType == ns.BIND_ON_PICKUP),
        isBoA = ns.BIND_TO_ACCOUNT[bindType] or nil,
        isCosmetic = ns.IsGearClass(classID) and C_Item.IsCosmeticItem(link) or nil,
    }, sellPrice
end

local function BagLocation(bag, slot)
    local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
    return loc ~= nil and loc:IsValid() and loc or nil
end

-- Bound to the Warband, or until equipped (older clients report the latter as
-- plain BoE, so the bag slot is asked as well, like ApplyBagItemInfo does).
local function IsWarband(data, bag, slot)
    if data.isBoA then return true end
    if not C_Item.IsBoundToAccountUntilEquip then return false end
    local loc = BagLocation(bag, slot)
    return loc ~= nil and C_Item.IsBoundToAccountUntilEquip(loc) == true
end

-- Soulbound to this character: Bind on Pickup, or bound by equipping (the bag
-- slot knows). Items bound to the Warband are not meant, the Warband option
-- decides about those.
local function IsSoulbound(data, bag, slot)
    if IsWarband(data, bag, slot) then return false end
    if data.isBoP then return true end
    local loc = BagLocation(bag, slot)
    return loc ~= nil and C_Item.IsBound(loc) == true
end

-- Vendor-Only Filter (items, categories, AH-by-expansion), or Equipment under
-- the Gear AH Threshold. Only real weapons/armor take the threshold path:
-- ns.IsGear also counts every soulbound item, which must not be sold on a
-- missing AH price. Without a price source every piece would count as below
-- the threshold, so that path is off then. Gear bound to this character cannot
-- be auctioned, so a price the AH addon knows for its item ID does not count.
local function IsVendorGood(data, count, bag, slot)
    if ns.IsForceVendor(data.itemID) or ns.IsForceVendorCategory(data) or ns.IsForceVendorExpansion(data) then
        return true
    end
    if not ns.IsGearClass(data.classID) then return false end
    if not ns.HasAnyAH() or NightsFarmtrackerDB.ahSource == "none" then return false end
    local ahPrice = not IsSoulbound(data, bag, slot) and ns.GetAHPriceForID(data.itemID, data.itemLink) or nil
    return ns.IsGearThresholdVendorOnly(data, ahPrice and ahPrice * count, count)
end

-- Upgrade tracks of gear that may be sold although its binding is kept: one list
-- per binding (db.vendorSellWarbandTracks / db.vendorSellSoulboundTracks[key] =
-- true). Matched by the track name the game shows, in the client language or in
-- English.
ns.SELL_TRACKS = {
    { key = "explorer",   locKey = "track_explorer",   en = "Explorer"   },
    { key = "adventurer", locKey = "track_adventurer", en = "Adventurer" },
    { key = "veteran",    locKey = "track_veteran",    en = "Veteran"    },
    { key = "champion",   locKey = "track_champion",   en = "Champion"   },
    { key = "hero",       locKey = "track_hero",       en = "Hero"       },
    { key = "myth",       locKey = "track_myth",       en = "Myth"       },
}

-- Qualities offered for "keep Bind on Equip items" (Common to Epic; gray ones
-- are junk, Legendary and above are never loose BoE drops).
ns.BOE_KEEP_QUALITIES = { 1, 2, 3, 4 }

local trackByName
local function BuildTrackNames()
    trackByName = {}
    for _, t in ipairs(ns.SELL_TRACKS) do
        trackByName[t.en:lower()] = t.key
        trackByName[ns.L[t.locKey]:lower()] = t.key
    end
end

-- Gear whose upgrade track is ticked in the list `dbKey` names. Gear without a
-- track, or with a name we do not know, stays in the bags.
local function IsSellableTrack(link, dbKey)
    local tracks = NightsFarmtrackerDB[dbKey]
    if ns.IS_FOREVER or not (tracks and next(tracks) and C_Item.GetItemUpgradeInfo) then return false end
    local info = C_Item.GetItemUpgradeInfo(link)
    if not (info and info.trackString) then return false end
    if not trackByName then BuildTrackNames() end
    local key = trackByName[info.trackString:lower()]
    return key ~= nil and tracks[key] == true
end

-- Warband or soulbound item the options say to keep, unless its upgrade track is
-- ticked in the list of its binding (an item is never both).
local function IsKeptBound(data, bag, slot, link)
    if IsOn("vendorSellKeepWarband") and IsWarband(data, bag, slot) then
        return not IsSellableTrack(link, "vendorSellWarbandTracks")
    end
    if NightsFarmtrackerDB.vendorSellKeepSoulbound == true and IsSoulbound(data, bag, slot) then
        return not IsSellableTrack(link, "vendorSellSoulboundTracks")
    end
    return false
end

-- Bind on Equip item that is not bound yet, with "Keep BoE items" on and its
-- quality ticked (db.vendorSellKeepBoEQualities[quality] = true). No track exception:
-- an unbound item has no upgrade track to sell by.
local function IsKeptBoE(data, bag, slot)
    local qualities = NightsFarmtrackerDB.vendorSellKeepBoEQualities
    return NightsFarmtrackerDB.vendorSellKeepBoE == true and data.isBoE == true and qualities ~= nil and qualities[data.quality] == true
        and not IsWarband(data, bag, slot) and not IsSoulbound(data, bag, slot)
end

local function InEquipmentSet(bag, slot)
    return C_Container.GetContainerItemEquipmentSetInfo(bag, slot) == true
end

local function CollectItems()
    local list = {}
    ns.ForEachBagItem(function(bag, slot, info)
        if info.hyperlink and not info.isLocked and not info.hasNoValue then
            local data, sellPrice = BagItemData(info.itemID, info.hyperlink)
            if data and IsVendorGood(data, info.stackCount, bag, slot) and not InEquipmentSet(bag, slot)
               and not ns.IsOnDeleteList(info.itemID)
               and not IsKeptBound(data, bag, slot, info.hyperlink)
               and not IsKeptBoE(data, bag, slot) then
                list[#list + 1] = {
                    bag = bag, slot = slot, itemID = info.itemID, link = info.hyperlink, name = data.name,
                    count = info.stackCount, value = sellPrice * info.stackCount,
                    quality = info.quality, icon = info.iconFileID,
                }
            end
        end
    end)
    table.sort(list, function(a, b)
        if a.value ~= b.value then return a.value > b.value end
        if a.bag ~= b.bag then return a.bag < b.bag end
        return a.slot < b.slot
    end)
    return list
end

-- Bag items on the Delete List (not in an equipment set, not locked), by name.
local function CollectTrash()
    local list = {}
    ns.ForEachBagItem(function(bag, slot, info)
        if info.hyperlink and not info.isLocked and ns.IsOnDeleteList(info.itemID)
           and not InEquipmentSet(bag, slot) then
            list[#list + 1] = {
                bag = bag, slot = slot, itemID = info.itemID, link = info.hyperlink,
                name = C_Item.GetItemInfo(info.hyperlink) or ("Item " .. info.itemID),
                count = info.stackCount, quality = info.quality, icon = info.iconFileID,
            }
        end
    end)
    table.sort(list, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.bag ~= b.bag then return a.bag < b.bag end
        return a.slot < b.slot
    end)
    return list
end

-- How many items one click sells.
local function BatchCount()
    local n = #items
    if IsOn("vendorSellProtect") then n = math.min(n, PROTECT_MAX) end
    return n
end

------------------------------------------------------------------------
-- Rows
------------------------------------------------------------------------
local rowPool = ns.NewPool(function(parent)
    local r = CreateFrame("Frame", nil, parent)
    r:SetSize(ns.CONTENT_W, ns.ROW_H)

    ns.AddRowIcon(r):SetPoint("LEFT", ns.ICON_X, 0)

    r.valueText = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.valueText:SetPoint("RIGHT", -4, 0)
    r.valueText:SetWidth(VALUE_W)
    r.valueText:SetJustifyH("RIGHT"); r.valueText:SetFontHeight(ns.FONT_NORMAL)

    r.nameText = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.nameText:SetPoint("LEFT",  r.icon,      "RIGHT", 8, 0)
    r.nameText:SetPoint("RIGHT", r.valueText, "LEFT",  -4, 0)
    r.nameText:SetJustifyH("LEFT"); r.nameText:SetFontHeight(ns.FONT_NORMAL)

    ns.HookRowLinkTooltip(r)
    return r
end, function(r)
    r.itemLink = nil
    r.iconBorder:Hide()
end)

------------------------------------------------------------------------
-- Selling: one item per tick, each checked against its slot first (the bags
-- can change in between); the merchant closing stops the run.
------------------------------------------------------------------------
local CONFIRM_EVENT = "MERCHANT_CONFIRM_TRADE_TIMER_REMOVAL"
local CONFIRM_POPUP = "CONFIRM_MERCHANT_TRADE_TIMER_REMOVAL"

-- The event is synchronous: it fires inside UseContainerItem with the item on the
-- cursor, and the merchant window answers it with a popup whose OK sells that
-- cursor item. Confirming here (and hiding the popup the merchant window just
-- showed) happens in the same frame, so the popup is never drawn. Listened to
-- only while our own sale runs; a manual sale at the vendor still asks.
local function SetConfirmListening(on)
    if not frame then return end
    if on then pcall(frame.RegisterEvent, frame, CONFIRM_EVENT)   -- not every client knows the event
    else pcall(frame.UnregisterEvent, frame, CONFIRM_EVENT) end
end

local function StopSelling()
    if selling then selling:Cancel(); selling = nil end
    SetConfirmListening(false)
end

local function UpdateSellButton()
    local n = BatchCount()
    local btn = frame.sellBtn
    local canSell = n > 0 and not selling
    local text
    if n < #items then
        text = string.format(ns.L["vendor_sell_btn_part"], n, #items)
    else
        text = string.format(ns.L["vendor_sell_btn"], n)
    end
    btn.lbl:SetText(text)
    btn:SetEnabled(canSell)
    btn.lbl:SetTextColor(canSell and 0.85 or 0.4, canSell and 0.85 or 0.4, canSell and 0.85 or 0.4)
end

local function SellClick()
    if selling or not MerchantFrame:IsShown() then return end
    local n = BatchCount()
    if n == 0 then return end
    local queue = {}
    for i = 1, n do queue[i] = items[i] end

    SetConfirmListening(NightsFarmtrackerDB.vendorSellConfirmTrade == true)
    local i = 0
    selling = C_Timer.NewTicker(SELL_INTERVAL, function()
        i = i + 1
        local e = queue[i]
        local info = C_Container.GetContainerItemInfo(e.bag, e.slot)
        if info and info.itemID == e.itemID and not info.isLocked then
            C_Container.UseContainerItem(e.bag, e.slot)
        end
        if i >= n then
            selling = nil
            SetConfirmListening(false)
            Rebuild()   -- the bag events of the run were skipped (see the OnEvent handler)
        end
    end, n)
    UpdateSellButton()
end

------------------------------------------------------------------------
-- Deleting: one click deletes one Delete List item (its whole stack). DeleteCursorItem
-- is restricted to a hardware event, and a click provides exactly one; a second
-- call in the same click is blocked (ADDON_ACTION_BLOCKED). The item is checked
-- against its slot first; should the game refuse, the cursor is cleared again.
------------------------------------------------------------------------
local function UpdateDeleteButton()
    local btn = frame.deleteBtn
    btn:SetShown(#trash > 0)
    if #trash > 0 then
        btn.lbl:SetText(string.format(ns.L["vendor_sell_delete_btn"], #trash))
    end
    -- side by side while there is something to delete, otherwise the sell button takes the whole row
    frame.sellBtn:ClearAllPoints()
    frame.sellBtn:SetPoint("BOTTOMRIGHT", -pad, 8)
    if #trash > 0 then frame.sellBtn:SetPoint("BOTTOMLEFT", frame, "BOTTOM", 2, 8)
    else frame.sellBtn:SetPoint("BOTTOMLEFT", pad, 8) end
end

local function DeleteClick()
    if not MerchantFrame:IsShown() or CursorHasItem() then return end
    for _, e in ipairs(trash) do
        local info = C_Container.GetContainerItemInfo(e.bag, e.slot)
        -- the list can be stale (an item put into an equipment set, taken off the Delete List)
        if info and info.itemID == e.itemID and not info.isLocked
           and ns.IsOnDeleteList(e.itemID) and not InEquipmentSet(e.bag, e.slot) then
            C_Container.PickupContainerItem(e.bag, e.slot)
            DeleteCursorItem()
            if CursorHasItem() then ClearCursor() end
            return
        end
    end
end

------------------------------------------------------------------------
-- List rebuild
------------------------------------------------------------------------
local function AddRow(yOff, e, valueText)
    local r = rowPool.acquire(listFrame)
    r:SetPoint("TOPLEFT", 0, -yOff)
    r.itemLink = e.link
    r.icon:SetTexture(e.icon or ns.FALLBACK_ICON)
    local name = ns.TruncateName(e.name)
    r.nameText:SetText(e.count > 1 and (name .. " |cffffd100x" .. e.count .. "|r") or name)
    ns.ApplyQualityColor(r.nameText, r.iconBorder, e.quality, ns.COL_ITEM_GRAY)
    r.valueText:SetText(valueText)
    rows[#rows + 1] = r
    return yOff + ns.ROW_H
end

function Rebuild()
    rowPool.releaseAll(rows)
    items, trash = CollectItems(), CollectTrash()

    local yOff = 0
    for _, e in ipairs(items) do yOff = AddRow(yOff, e, ns.FormatGold(e.value)) end
    local deleteTag = "|cffff5050" .. ns.L["vendor_sell_delete_tag"] .. "|r"
    for _, e in ipairs(trash) do yOff = AddRow(yOff, e, deleteTag) end

    ns.FitScrollWindow({
        window = frame, scroll = scrollFrame, list = listFrame,
        hdrH = hdrH, ftrH = FTR_H, contentH = yOff, minH = MIN_VIS_H,
    })
    frame.emptyLabel:SetShown(#items == 0 and #trash == 0)
    UpdateSellButton()
    UpdateDeleteButton()
    ns.DockFrame(frame, MerchantFrame, "right")
end

------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------
local function CreateFooterButton(parent, onClick)
    local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
    btn:SetHeight(BTN_H)
    ns.StyleBackdropBox(btn, {0.05, 0.08, 0.09, 1})
    btn.lbl = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    btn.lbl:SetPoint("LEFT", 4, 0)
    btn.lbl:SetPoint("RIGHT", -4, 0)
    btn.lbl:SetWordWrap(false)   -- the buttons share a row, a long label is cut instead of spilling out
    btn.lbl:SetFontHeight(ns.FONT_NORMAL)
    btn:SetScript("OnEnter", function(self)
        if self:IsEnabled() then self:SetBackdropBorderColor(unpack(ns.COL_ACCENT)) end
    end)
    btn:SetScript("OnLeave", function(self) self:SetBackdropBorderColor(unpack(ns.COL_BORDER)) end)
    btn:SetScript("OnClick", onClick)
    return btn
end

local function EnsureFrame()
    if frame then return end
    -- It belongs to the merchant window, not to the docking chains: Esc must
    -- close the merchant in one press, which takes this window with it.
    frame = ns.CreateWindowFrame(FRAME_NAME, ns.L["vendor_sell_title"], { width = ns.FRAME_W, noEsc = true })
    ns.VendorSellFrame = frame

    ns.AddHLine(frame, "TOP", pad, -(hdrH - 1))
    ns.AddHLine(frame, "BOTTOM", pad, FTR_H - 2)

    scrollFrame, listFrame = ns.CreateScrollList(frame, ns.CONTENT_W, ns.ROW_H)
    scrollFrame:SetPoint("TOPLEFT", pad, -hdrH)
    scrollFrame:SetWidth(ns.CONTENT_W)

    frame.emptyLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    frame.emptyLabel:SetPoint("TOP", frame, "TOP", 0, -(hdrH + 14))
    frame.emptyLabel:SetTextColor(0.55, 0.55, 0.55)
    frame.emptyLabel:SetText(ns.L["vendor_sell_empty"])

    -- Gear icon left of the close button: opens the sell list options window
    local cfgBtn = ns.CreateConfigButton(frame, ns.L["vendor_sell_config"])
    cfgBtn:SetPoint("RIGHT", frame.closeBtn, "LEFT", -6, 0)
    cfgBtn:SetScript("OnClick", function() ns.ToggleVendorSellConfig(frame) end)

    frame.sellBtn = CreateFooterButton(frame, SellClick)
    frame.sellBtn:SetPoint("BOTTOMLEFT", pad, 8)
    frame.sellBtn:SetPoint("BOTTOMRIGHT", -pad, 8)

    frame.deleteBtn = CreateFooterButton(frame, DeleteClick)
    frame.deleteBtn:SetPoint("BOTTOMLEFT", pad, 8)
    frame.deleteBtn:SetPoint("BOTTOMRIGHT", frame, "BOTTOM", -2, 8)
    frame.deleteBtn.lbl:SetTextColor(1, 0.4, 0.4)
    frame.deleteBtn:HookScript("OnEnter", function(self) ns.ShowGrayTip(self, ns.L["vendor_sell_delete_tip"]) end)
    frame.deleteBtn:HookScript("OnLeave", function() GameTooltip:Hide() end)

    -- Registered only while the window is open
    -- A sale run changes the bags once per item; the list is rebuilt once at its end
    frame:SetScript("OnEvent", function(_, event)
        if event == CONFIRM_EVENT then
            if selling and CursorHasItem() then SellCursorItem() end
            StaticPopup_Hide(CONFIRM_POPUP)
            RunNextFrame(function() StaticPopup_Hide(CONFIRM_POPUP) end)   -- in case the merchant window's handler runs after ours
        elseif not selling then
            Rebuild()
        end
    end)
    frame:HookScript("OnShow", function(self) self:RegisterEvent("BAG_UPDATE_DELAYED") end)
    frame:HookScript("OnHide", function(self) self:UnregisterEvent("BAG_UPDATE_DELAYED") end)
end

local function OnMerchantShow()
    if NightsFarmtrackerDB.vendorSellEnabled == false then return end
    EnsureFrame()
    Rebuild()
    if #items > 0 or #trash > 0 then frame:Show() end
end

local function OnMerchantHide()
    StopSelling()
    ns.CloseVendorSellConfig()
    if frame then frame:Hide() end
end

-- Called from Settings when one of the window options changed
function ns.RefreshVendorSell()
    if frame and frame:IsShown() then Rebuild() end
end

-- Called from Settings when the feature is switched off
function ns.OnVendorSellDisabled()
    OnMerchantHide()
end

MerchantFrame:HookScript("OnShow", OnMerchantShow)
MerchantFrame:HookScript("OnHide", OnMerchantHide)
