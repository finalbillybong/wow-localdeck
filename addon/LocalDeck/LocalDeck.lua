-- LocalDeck: a 6x4 action bar bound to the LocalDeck keypad.
-- Deck keys arrive as ALT-CTRL-SHIFT + F1..F12 (] instead of F4) / 1..0 - =  (sent by the PC companion app).
-- Drag spells, items or macros onto the bar. Shift+drag to take them off.
-- Layout is saved per character (LocalDeckCharDB) and read by the PC tool for printing keycaps.

local ADDON = ...
local ROWS, COLS = 4, 6
local MOD = "ALT-CTRL-SHIFT-"
local KEYS = {
    "F1", "F2", "F3", "]", "F5", "F6",   -- not F4: Alt+F4 quits WoW
    "F7", "F8", "F9", "F10", "F11", "F12",
    "1", "2", "3", "4", "5", "6",
    "7", "8", "9", "0", "-", "=",
}

local bar, handle
local buttons = {}
local pendingCombat = false

---------------------------------------------------------------- API compatibility
-- Newer clients hand addons "secret" values for some cooldown/usable info: they can be passed
-- to the game's own widgets but not compared or added. Check before touching one.
local function Secret(...)
    if not issecretvalue then return false end
    for i = 1, select("#", ...) do
        if issecretvalue((select(i, ...))) then return true end
    end
    return false
end

local function SpellInfo(id)
    if C_Spell and C_Spell.GetSpellInfo then
        local i = C_Spell.GetSpellInfo(id)
        if i then return i.name, i.iconID end
    elseif GetSpellInfo then
        local name, _, icon = GetSpellInfo(id)
        return name, icon
    end
end

local function SpellCooldown(spell)
    if C_Spell and C_Spell.GetSpellCooldown then
        local c = C_Spell.GetSpellCooldown(spell)
        if c then return c.startTime, c.duration end
    elseif GetSpellCooldown then
        local s, d = GetSpellCooldown(spell)
        return s, d
    end
end

local function SpellBaseCooldown(id)
    -- the game's own cooldown for the spell, in seconds (follows patches)
    local f = (C_Spell and C_Spell.GetSpellBaseCooldown) or GetSpellBaseCooldown
    if not f then return end
    local ok, ms = pcall(f, id)
    if ok and not Secret(ms) and type(ms) == "number" then return math.floor(ms / 1000 + 0.5) end
end

local function SpellUsable(spell)
    if C_Spell and C_Spell.IsSpellUsable then return C_Spell.IsSpellUsable(spell) end
    if IsUsableSpell then return IsUsableSpell(spell) end
    return true
end

local function ItemInfo(id)
    local name = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or (GetItemInfo and GetItemInfo(id))
    local icon = (C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)) or (GetItemIcon and GetItemIcon(id))
    return name, icon
end

local function ItemCooldown(id)
    if C_Container and C_Container.GetItemCooldown then return C_Container.GetItemCooldown(id) end
    if GetItemCooldown then return GetItemCooldown(id) end
end

local function ItemUseSpell(id)
    local f = (C_Item and C_Item.GetItemSpell) or GetItemSpell
    if f then return f(id) end      -- name, spellID
end

local function ItemExtras(id)
    local useName, useId = ItemUseSpell(id)
    local base = useId and SpellBaseCooldown(useId)
    return useName, useId, (base and base > 0) and base or nil   -- 0 may just mean a shared item cooldown
end

local function PickupSpellID(id)
    if C_Spell and C_Spell.PickupSpell then C_Spell.PickupSpell(id) else PickupSpell(id) end
end

local function PickupItemID(id)
    if C_Item and C_Item.PickupItem then C_Item.PickupItem(id) else PickupItem(id) end
end

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffLocalDeck|r: " .. msg)
end

---------------------------------------------------------------- slot data
-- slot = { kind = "spell"|"item"|"macro", id = number, name = string, icon = fileID }

local function SlotFromCursor()
    local kind, a, b, c = GetCursorInfo()
    if kind == "spell" then
        local spellID = c or b   -- (spell, index, bookType, spellID)
        if type(spellID) ~= "number" then return end
        local name, icon = SpellInfo(spellID)
        return { kind = "spell", id = spellID, name = name, icon = icon, baseCd = SpellBaseCooldown(spellID) }
    elseif kind == "item" then
        local name, icon = ItemInfo(a)
        local useName, useId, base = ItemExtras(a)
        return { kind = "item", id = a, name = name, icon = icon, useSpell = useName, useSpellId = useId, baseCd = base }
    elseif kind == "macro" then
        local name, icon = GetMacroInfo(a)
        if name then return { kind = "macro", id = a, name = name, icon = icon } end
    end
end

local function PickupSlot(slot)
    if not slot then return end
    if slot.kind == "spell" then PickupSpellID(slot.id)
    elseif slot.kind == "item" then PickupItemID(slot.id)
    elseif slot.kind == "macro" then
        local idx = GetMacroIndexByName(slot.name)
        if idx and idx > 0 then PickupMacro(idx) end
    end
end

local function RefreshSlotInfo(slot)
    -- keep names/icons current (new spell ranks, item cache, renamed macros)
    if not slot then return end
    if slot.kind == "spell" then
        local name, icon = SpellInfo(slot.id)
        slot.name, slot.icon = name or slot.name, icon or slot.icon
        slot.baseCd = SpellBaseCooldown(slot.id) or slot.baseCd
    elseif slot.kind == "item" then
        local name, icon = ItemInfo(slot.id)
        slot.name, slot.icon = name or slot.name, icon or slot.icon
        local useName, useId, base = ItemExtras(slot.id)
        slot.useSpell, slot.useSpellId = useName or slot.useSpell, useId or slot.useSpellId
        slot.baseCd = base or slot.baseCd
    elseif slot.kind == "macro" then
        local idx = GetMacroIndexByName(slot.name)
        if idx and idx > 0 then
            local _, icon = GetMacroInfo(idx)
            slot.icon = icon or slot.icon
        end
    end
end

---------------------------------------------------------------- buttons
-- Deck keys click the buttons with a made-up mouse button, DECK_CLICK. The action is set
-- only for that button, so mouse clicks and drags on the bar never cast anything.
local DECK_CLICK = "DeckKey"
local TYPE_ATTRS = { "*type-" .. DECK_CLICK, "type-" .. DECK_CLICK }

local function SetType(b, v)
    for _, a in ipairs(TYPE_ATTRS) do b:SetAttribute(a, v) end
end

local function ApplyAttributes(b)
    if InCombatLockdown() then pendingCombat = true; return end
    local slot = LocalDeckCharDB.slots[b.index]
    b:SetAttribute("type", nil); SetType(b, nil); b:SetAttribute("spell", nil)
    b:SetAttribute("item", nil); b:SetAttribute("macro", nil); b:SetAttribute("macrotext", nil)
    if slot then
        if slot.ground and LocalDeckDB.atCursor ~= false and (slot.kind == "spell" or slot.kind == "item") then
            -- ground-targeted: drop it where the mouse points, no extra click
            SetType(b, "macro")
            b:SetAttribute("macrotext", slot.kind == "spell" and ("/cast [@cursor] " .. (slot.name or slot.id))
                or ("/use [@cursor] item:" .. slot.id))
        elseif slot.kind == "spell" then
            SetType(b, "spell"); b:SetAttribute("spell", slot.name or slot.id)
        elseif slot.kind == "item" then
            SetType(b, "item"); b:SetAttribute("item", "item:" .. slot.id)
        elseif slot.kind == "macro" then
            SetType(b, "macro"); b:SetAttribute("macro", slot.name)
        end
    end
end

-- Press the same deck key again to undo it (out of combat): cancels its targeting circle,
-- or turns tracking (Find Minerals, Find Herbs...) back off.
local lastTargeter

local function UndoFor(b)
    if LocalDeckDB.pressAgain == false then return end
    if SpellIsTargeting() and lastTargeter == b.index then return "/stopspelltarget" end
    local slot = LocalDeckCharDB.slots[b.index]
    if slot and slot.kind == "spell" and GetTrackingTexture and CancelTrackingBuff then
        local tex = GetTrackingTexture()
        if tex and tex == slot.icon then return "tracking" end
    end
end

local function UpdateButton(b)
    local slot = LocalDeckCharDB.slots[b.index]
    if slot then
        b.icon:SetTexture(slot.icon or "Interface\\Icons\\INV_Misc_QuestionMark")
        b.icon:Show()
    else
        b.icon:Hide()
    end
    b.empty:SetShown(not slot and not LocalDeckDB.hideEmpty)
end

local function UpdateCooldown(b)
    local slot = LocalDeckCharDB.slots[b.index]
    local start, dur
    if slot then
        if slot.kind == "spell" then start, dur = SpellCooldown(slot.name or slot.id)
        elseif slot.kind == "item" then start, dur = ItemCooldown(slot.id) end
    end
    if Secret(start, dur) then
        -- can't read it, but the cooldown swipe can still show it
        if not pcall(b.cd.SetCooldown, b.cd, start, dur) then b.cd:Clear() end
    elseif start and dur and dur > 1.5 then
        b.cd:SetCooldown(start, dur)
    else
        b.cd:Clear()
    end
end

local function RecordCast(spellID)
    -- just after you cast something: note the cooldown it really started (talents, gear,
    -- patches, items with no cooldown at all) so the deck lights match the game
    local castName = SpellInfo(spellID)
    for i = 1, ROWS * COLS do
        local slot = LocalDeckCharDB.slots[i]
        if slot then
            local start, dur
            if slot.kind == "spell" and (slot.id == spellID or (castName and slot.name == castName)) then
                start, dur = SpellCooldown(slot.name or slot.id)
            elseif slot.kind == "item" and (slot.useSpellId == spellID or (castName and slot.useSpell == castName)) then
                start, dur = ItemCooldown(slot.id)
            end
            if start and not Secret(start, dur) then
                slot.seenCd = (dur and dur > 1.5) and math.floor(dur + 0.5) or 0
            end
        end
    end
end

local function UpdateUsable(b)
    local slot = LocalDeckCharDB.slots[b.index]
    if slot and slot.kind == "spell" then
        local usable, noMana = SpellUsable(slot.name or slot.id)
        if Secret(usable, noMana) then
            b.icon:SetVertexColor(1, 1, 1)
        elseif usable then b.icon:SetVertexColor(1, 1, 1)
        elseif noMana then b.icon:SetVertexColor(0.4, 0.4, 1)
        else b.icon:SetVertexColor(0.4, 0.4, 0.4) end
    else
        b.icon:SetVertexColor(1, 1, 1)
    end
end

local function UpdateAll()
    for _, b in ipairs(buttons) do
        UpdateButton(b); UpdateCooldown(b); UpdateUsable(b)
    end
end

local function SetSlot(b, slot)
    LocalDeckCharDB.slots[b.index] = slot
    ApplyAttributes(b); UpdateButton(b); UpdateCooldown(b); UpdateUsable(b)
end

local function PlaceFromCursor(b)
    if InCombatLockdown() then Print("can't change the bar in combat"); return end
    local new = SlotFromCursor()
    if not new then return end
    local old = LocalDeckCharDB.slots[b.index]
    ClearCursor()
    SetSlot(b, new)
    PickupSlot(old)     -- swap: old contents go onto the cursor
end

local function ShowTooltip(b)
    GameTooltip:SetOwner(b, "ANCHOR_RIGHT")
    local slot = LocalDeckCharDB.slots[b.index]
    if slot and slot.kind == "spell" then GameTooltip:SetSpellByID(slot.id)
    elseif slot and slot.kind == "item" then GameTooltip:SetItemByID(slot.id)
    elseif slot then GameTooltip:SetText(slot.name or "Macro")
    else GameTooltip:SetText("Empty") end
    local row, col = math.floor((b.index - 1) / COLS) + 1, (b.index - 1) % COLS + 1
    GameTooltip:AddLine(("Deck row %d, key %d"):format(row, col), 0.2, 0.8, 1)
    if slot then GameTooltip:AddLine("Shift+drag to remove", 0.6, 0.6, 0.6) end
    GameTooltip:Show()
end

local function CreateButton(i)
    local b = CreateFrame("Button", "LocalDeckButton" .. i, bar, "SecureActionButtonTemplate")
    b.index = i
    b:SetSize(LocalDeckDB.size, LocalDeckDB.size)
    -- Both registrations: modern secure templates act once, on down or up per the
    -- ActionButtonUseKeyDown setting.
    b:RegisterForClicks("AnyUp", "AnyDown")
    b:RegisterForDrag("LeftButton")

    local bg = b:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(); bg:SetColorTexture(0, 0, 0, 0.45)
    b.empty = b:CreateTexture(nil, "BORDER")
    b.empty:SetPoint("TOPLEFT", -6, 6); b.empty:SetPoint("BOTTOMRIGHT", 6, -6)
    b.empty:SetTexture("Interface\\Buttons\\UI-EmptySlot-Disabled")

    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetAllPoints(); b.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

    b.cd = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
    b.cd:SetAllPoints()

    b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    b:SetPushedTexture("Interface\\Buttons\\UI-Quickslot-Depress")

    -- Dropping something on the button by clicking it (instead of drag-release)
    b:SetScript("PreClick", function(self, button, down)
        if InCombatLockdown() then return end
        if down and GetCursorInfo() then
            self.placing = true
            PlaceFromCursor(self)
        end
        if self.placing then SetType(self, nil); return end  -- don't cast while placing
        if button ~= DECK_CLICK then return end
        if down then
            self.undo = UndoFor(self)
            if self.undo == "tracking" then CancelTrackingBuff() end
        end
        if self.undo == "tracking" then
            SetType(self, nil)
        elseif self.undo then
            SetType(self, "macro"); self:SetAttribute("macro", nil); self:SetAttribute("macrotext", self.undo)
        end
    end)
    b:SetScript("PostClick", function(self, button, down)
        if down then return end
        if self.placing then
            self.placing = nil
            ApplyAttributes(self)
            return
        end
        if button ~= DECK_CLICK then return end
        if self.undo then
            self.undo = nil
            lastTargeter = nil
            ApplyAttributes(self)
        elseif SpellIsTargeting() then
            lastTargeter = self.index
            -- it wants a ground click: from now on put it straight at the mouse pointer
            local slot = LocalDeckCharDB.slots[self.index]
            if slot and not slot.ground and LocalDeckDB.atCursor ~= false and not InCombatLockdown()
                and (slot.kind == "spell" or slot.kind == "item") then
                slot.ground = true
                ApplyAttributes(self)
                Print((slot.name or "that") .. " will now drop where your mouse is pointing - "
                    .. "press the key again to cancel this one")
            end
        else
            lastTargeter = nil
        end
    end)
    b:SetScript("OnReceiveDrag", PlaceFromCursor)
    b:SetScript("OnDragStart", function(self)
        if InCombatLockdown() or not IsShiftKeyDown() then return end
        local slot = LocalDeckCharDB.slots[self.index]
        if not slot then return end
        SetSlot(self, nil)
        PickupSlot(slot)
    end)
    b:SetScript("OnEnter", ShowTooltip)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)

    local row, col = math.floor((i - 1) / COLS), (i - 1) % COLS
    local step = LocalDeckDB.size + LocalDeckDB.gap
    b:SetPoint("TOPLEFT", bar, "TOPLEFT", col * step, -row * step)
    buttons[i] = b
end

---------------------------------------------------------------- bar
local function SavePosition()
    local point, _, relPoint, x, y = bar:GetPoint()
    LocalDeckDB.pos = { point, relPoint, x, y }
end

local function ApplyLock()
    handle:SetShown(not LocalDeckDB.locked)
end

local function ApplyVisibility()
    if InCombatLockdown() then pendingCombat = true; return end
    bar:SetShown(LocalDeckDB.shown)
end

local function ApplyBindings()
    if InCombatLockdown() then pendingCombat = true; return end
    ClearOverrideBindings(bar)
    for i, key in ipairs(KEYS) do
        SetOverrideBindingClick(bar, true, MOD .. key, "LocalDeckButton" .. i, DECK_CLICK)
    end
end

local function CreateBar()
    local step = LocalDeckDB.size + LocalDeckDB.gap
    bar = CreateFrame("Frame", "LocalDeckBar", UIParent)
    bar:SetSize(COLS * step - LocalDeckDB.gap, ROWS * step - LocalDeckDB.gap)
    bar:SetScale(LocalDeckDB.scale)
    bar:SetMovable(true); bar:SetClampedToScreen(true)
    local p = LocalDeckDB.pos
    if p then bar:SetPoint(p[1], UIParent, p[2], p[3], p[4]) else bar:SetPoint("CENTER", 0, -150) end

    handle = CreateFrame("Frame", nil, bar)
    handle:SetPoint("BOTTOMLEFT", bar, "TOPLEFT", 0, 2)
    handle:SetPoint("BOTTOMRIGHT", bar, "TOPRIGHT", 0, 2)
    handle:SetHeight(14)
    local t = handle:CreateTexture(nil, "BACKGROUND")
    t:SetAllPoints(); t:SetColorTexture(0.1, 0.5, 0.8, 0.6)
    local label = handle:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("CENTER"); label:SetText("LocalDeck - drag to move (lock in /ld)")
    handle:EnableMouse(true); handle:RegisterForDrag("LeftButton")
    handle:SetScript("OnDragStart", function() bar:StartMoving() end)
    handle:SetScript("OnDragStop", function() bar:StopMovingOrSizing(); SavePosition() end)

    for i = 1, ROWS * COLS do CreateButton(i) end
    ApplyLock()
end

local function ApplyCombatLog()
    -- the LocalDeck app reads Logs/WoWCombatLog*.txt to see which casts really happened
    if LocalDeckDB.combatLog ~= false and LoggingCombat and not LoggingCombat() then
        LoggingCombat(true)
    end
end

local function Setup()
    for i = 1, ROWS * COLS do
        RefreshSlotInfo(LocalDeckCharDB.slots[i])
        ApplyAttributes(buttons[i])
    end
    ApplyBindings(); ApplyVisibility(); UpdateAll()
    ApplyCombatLog()
    LocalDeckCharDB.character = {
        name = UnitName("player"), realm = GetRealmName(),
        class = select(2, UnitClass("player")), level = UnitLevel("player"),
    }
end

---------------------------------------------------------------- settings panel
local panel, category, lightsPanel, lightsCategory
local widgets = {}

local function NotInCombat()
    if InCombatLockdown() then Print("can't change that in combat"); return false end
    return true
end

local function SetScale(v)
    v = math.floor(v * 20 + 0.5) / 20          -- 0.05 steps
    LocalDeckDB.scale = v
    if not InCombatLockdown() then bar:SetScale(v) end
end

local function ResetPosition()
    if not NotInCombat() then return end
    bar:ClearAllPoints(); bar:SetPoint("CENTER", 0, -150); SavePosition()
end

local function ClearAll()
    if not NotInCombat() then return end
    for _, b in ipairs(buttons) do SetSlot(b, nil) end
    Print("all slots cleared")
end

StaticPopupDialogs["LOCALDECK_CLEAR_ALL"] = {
    text = "Remove every spell from the LocalDeck bar for this character?",
    button1 = YES, button2 = NO,
    OnAccept = ClearAll,
    timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}

local function Checkbox(parent, label, tip, get, set)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(26, 26)
    local text = cb:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    text:SetPoint("LEFT", cb, "RIGHT", 4, 1); text:SetText(label)
    local sub = cb:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    sub:SetPoint("TOPLEFT", text, "BOTTOMLEFT", 0, -2)
    sub:SetWidth(520); sub:SetJustifyH("LEFT"); sub:SetWordWrap(true); sub:SetText(tip)
    cb.sub = sub          -- lay the next widget out below the (possibly wrapped) description
    cb:SetScript("OnClick", function(self)
        set(self:GetChecked() and true or false)
        self:SetChecked(get())                    -- reflect refusals (e.g. in combat)
    end)
    cb.Refresh = function() cb:SetChecked(get()) end
    table.insert(widgets, cb)
    return cb
end

local function Slider(parent, label, minV, maxV, step, get, set, fmt)
    fmt = fmt or function(v) return ("%.2f"):format(v) end
    local holder = CreateFrame("Frame", nil, parent)
    holder:SetSize(260, 44)
    local title = holder:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    title:SetPoint("TOPLEFT"); title:SetText(label)
    local value = holder:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    value:SetPoint("LEFT", title, "RIGHT", 8, 0)

    local s = CreateFrame("Slider", nil, holder, BackdropTemplateMixin and "BackdropTemplate" or nil)
    s:SetOrientation("HORIZONTAL")
    s:SetSize(240, 17)
    s:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 2, -8)
    s:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
    if s.SetBackdrop then
        s:SetBackdrop({
            bgFile = "Interface\\Buttons\\UI-SliderBar-Background",
            edgeFile = "Interface\\Buttons\\UI-SliderBar-Border",
            tile = true, tileSize = 8, edgeSize = 8,
            insets = { left = 3, right = 3, top = 6, bottom = 6 },
        })
    end
    s:SetMinMaxValues(minV, maxV); s:SetValueStep(step)
    if s.SetObeyStepOnDrag then s:SetObeyStepOnDrag(true) end
    s:EnableMouseWheel(true)
    s:SetScript("OnMouseWheel", function(self, d) self:SetValue(self:GetValue() + d * step) end)
    s:SetScript("OnValueChanged", function(_, v)
        if holder.refreshing then return end
        set(v); value:SetText(fmt(get()))
    end)
    holder.Refresh = function()
        holder.refreshing = true
        s:SetValue(get()); value:SetText(fmt(get()))
        holder.refreshing = nil
    end
    table.insert(widgets, holder)
    return holder
end

local function Button(parent, label, width, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, 24); b:SetText(label)
    b:SetScript("OnClick", onClick)
    return b
end

local function CreatePanel()
    panel = CreateFrame("Frame", "LocalDeckSettingsPanel")
    panel.name = "LocalDeck"

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16); title:SetText("LocalDeck")
    local intro = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    intro:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
    intro:SetWidth(560); intro:SetJustifyH("LEFT")
    intro:SetText("A 6x4 bar laid out like your LocalDeck. Drag spells, items or macros onto it; "
        .. "Shift+drag to remove. Deck keys work even when the bar is hidden. "
        .. "Type /reload after changing the layout so it is saved for keycap printing.")

    local show = Checkbox(panel, "Show bar", "Hide it once it's set up - the deck keys keep working.",
        function() return LocalDeckDB.shown end,
        function(v) if NotInCombat() then LocalDeckDB.shown = v; ApplyVisibility() end end)
    show:SetPoint("TOPLEFT", intro, "BOTTOMLEFT", -2, -18)

    local lock = Checkbox(panel, "Lock position", "Hides the blue drag strip above the bar.",
        function() return LocalDeckDB.locked end,
        function(v) LocalDeckDB.locked = v; ApplyLock() end)
    lock:SetPoint("TOPLEFT", show.sub, "BOTTOMLEFT", -30, -10)

    local empty = Checkbox(panel, "Show empty slots", "Outline slots that have nothing on them.",
        function() return not LocalDeckDB.hideEmpty end,
        function(v) LocalDeckDB.hideEmpty = not v; UpdateAll() end)
    empty:SetPoint("TOPLEFT", lock.sub, "BOTTOMLEFT", -30, -10)

    local clog = Checkbox(panel, "Combat log for deck lights",
        "Turns on WoW's combat log so the deck lights a key only when the cast really happened, "
        .. "including casts from your keyboard. When off, lights start on the deck key press.",
        function() return LocalDeckDB.combatLog ~= false end,
        function(v) LocalDeckDB.combatLog = v; if v then ApplyCombatLog() elseif LoggingCombat then LoggingCombat(false) end end)
    clog:SetPoint("TOPLEFT", empty.sub, "BOTTOMLEFT", -30, -10)

    local again = Checkbox(panel, "Press again to cancel",
        "Pressing a deck key a second time cancels its targeting circle, or turns tracking "
        .. "(Find Minerals, Find Herbs...) back off. Out of combat only.",
        function() return LocalDeckDB.pressAgain ~= false end,
        function(v) LocalDeckDB.pressAgain = v end)
    again:SetPoint("TOPLEFT", clog.sub, "BOTTOMLEFT", -30, -10)

    local cursor = Checkbox(panel, "Ground spells at the mouse pointer",
        "Things that ask you to click the ground (a sleeping bag, Flare...) drop straight where your "
        .. "mouse is pointing - keep it on the ground near you. Learned the first time you use each one.",
        function() return LocalDeckDB.atCursor ~= false end,
        function(v)
            if not NotInCombat() then return end
            LocalDeckDB.atCursor = v
            for _, b in ipairs(buttons) do ApplyAttributes(b) end
        end)
    cursor:SetPoint("TOPLEFT", again.sub, "BOTTOMLEFT", -30, -10)

    local scale = Slider(panel, "Bar scale", 0.5, 2.5, 0.05,
        function() return LocalDeckDB.scale end,
        function(v) if InCombatLockdown() then return end SetScale(v) end)
    scale:SetPoint("TOPLEFT", cursor.sub, "BOTTOMLEFT", -26, -20)

    local reset = Button(panel, "Reset position", 140, ResetPosition)
    reset:SetPoint("TOPLEFT", scale, "BOTTOMLEFT", -2, -16)
    local clear = Button(panel, "Clear all slots", 140, function()
        if NotInCombat() then StaticPopup_Show("LOCALDECK_CLEAR_ALL") end
    end)
    clear:SetPoint("LEFT", reset, "RIGHT", 10, 0)
    local lightsBtn = Button(panel, "Deck lights...", 140, function()
        if lightsCategory and Settings and Settings.OpenToCategory then
            Settings.OpenToCategory(lightsCategory:GetID())
        elseif InterfaceOptionsFrame_OpenToCategory then
            InterfaceOptionsFrame_OpenToCategory(lightsPanel)
        end
    end)
    lightsBtn:SetPoint("LEFT", clear, "RIGHT", 10, 0)

    -- keycaps: the PC app makes the print sheet when it sees the request in the saved file
    local kch = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    kch:SetPoint("TOPLEFT", reset, "BOTTOMLEFT", 2, -22); kch:SetText("Keycaps")
    local capSize = Slider(panel, "Keycap icon size", 8, 25, 0.5,
        function() return LocalDeckDB.keycapSize or 14 end,
        function(v) LocalDeckDB.keycapSize = v end,
        function(v) return ("%.1f mm"):format(v) end)
    capSize:SetPoint("TOPLEFT", kch, "BOTTOMLEFT", 0, -10)
    local printBtn = Button(panel, "Print keycaps", 140, function()
        if InCombatLockdown() then Print("can't reload in combat - try again after the fight"); return end
        LocalDeckCharDB.printRequest = time()
        ReloadUI()
    end)
    printBtn:SetPoint("LEFT", capSize, "RIGHT", 20, -6)
    local pt = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    pt:SetPoint("TOPLEFT", capSize, "BOTTOMLEFT", 0, -4); pt:SetWidth(540); pt:SetJustifyH("LEFT")
    pt:SetText("Saves the bar (a quick /reload) and the LocalDeck app on your PC makes a print sheet of "
        .. "this character's icons in Documents/LocalDeck and opens it. Measure the top of a keycap for the size.")

    local keys = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    keys:SetPoint("TOPLEFT", pt, "BOTTOMLEFT", 0, -18)
    keys:SetWidth(560); keys:SetJustifyH("LEFT")
    keys:SetText("Deck keys arrive as Alt+Ctrl+Shift + F1-F12 (top two rows, with ] in place of F4) and 1-0, -, = (bottom two rows), "
        .. "sent by the LocalDeck companion app on your PC.")

    panel:SetScript("OnShow", function() for _, w in ipairs(widgets) do w.Refresh() end end)

    if Settings and Settings.RegisterCanvasLayoutCategory then
        category = Settings.RegisterCanvasLayoutCategory(panel, "LocalDeck")
        Settings.RegisterAddOnCategory(category)
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(panel)
    end
end

---------------------------------------------------------------- deck lights settings
-- Saved in LocalDeckDB.lights (account-wide) and read by the LocalDeck app on the PC.
-- Only values you change are stored; the app uses its own defaults for the rest.
local LIGHT_DEFAULTS = {
    cooling = "rainbow", cooling_speed_ms = 1500, ready = "icon", ready_colour = "00ff00",
    ready_flash = "ffffff", flash_colour = "ffffff", no_cooldown = "dim", empty = "000000",
    brightness = 90, press_blip = true, warn_secs = 0,
}

local function LGet(k)
    local v = LocalDeckDB.lights and LocalDeckDB.lights[k]
    if v == nil then return LIGHT_DEFAULTS[k] end
    return v
end

local function MarkLightsChanged()
    if lightsPanel and lightsPanel.MarkChanged then lightsPanel.MarkChanged() end
end

local function LSet(k, v)
    LocalDeckDB.lights = LocalDeckDB.lights or {}
    LocalDeckDB.lights[k] = v
    MarkLightsChanged()
end

local function HexToRGB(hex)
    hex = hex or "ffffff"
    return tonumber(hex:sub(1, 2), 16) / 255, tonumber(hex:sub(3, 4), 16) / 255, tonumber(hex:sub(5, 6), 16) / 255
end

local function RGBToHex(r, g, b)
    return ("%02x%02x%02x"):format(math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
end

local function PickColour(hex, onChange)
    -- onChange(hex) while picking; onChange(original) if cancelled
    local r, g, b = HexToRGB(hex)
    local function apply() onChange(RGBToHex(ColorPickerFrame:GetColorRGB())) end
    local function cancel() onChange(hex) end
    if ColorPickerFrame.SetupColorPickerAndShow then
        ColorPickerFrame:SetupColorPickerAndShow({ r = r, g = g, b = b, hasOpacity = false,
            swatchFunc = apply, cancelFunc = cancel })
    else
        ColorPickerFrame.hasOpacity, ColorPickerFrame.opacityFunc = false, nil
        ColorPickerFrame.func, ColorPickerFrame.cancelFunc = apply, cancel
        ColorPickerFrame.previousValues = { r, g, b }
        ColorPickerFrame:SetColorRGB(r, g, b)
        ColorPickerFrame:Hide(); ColorPickerFrame:Show()
    end
end

local function Cycle(parent, label, options, get, set)
    -- a button that steps through options: left click forward, right click back
    local holder = CreateFrame("Frame", nil, parent)
    holder:SetSize(290, 26)
    local text = holder:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    text:SetPoint("LEFT"); text:SetWidth(120); text:SetJustifyH("LEFT"); text:SetText(label)
    local b = CreateFrame("Button", nil, holder, "UIPanelButtonTemplate")
    b:SetSize(130, 22); b:SetPoint("LEFT", text, "RIGHT", 4, 0)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    local function index()
        local v = get()
        for i, o in ipairs(options) do if o[1] == v then return i end end
        return 1
    end
    b:SetScript("OnClick", function(_, button)
        local i = index() + (button == "RightButton" and -1 or 1)
        if i > #options then i = 1 elseif i < 1 then i = #options end
        set(options[i][1]); holder.Refresh()
    end)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(label); GameTooltip:AddLine("Left click: next  -  Right click: previous", 1, 1, 1)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    holder.button = b
    holder.Refresh = function() b:SetText(options[index()][2]) end
    table.insert(widgets, holder)
    return holder
end

local function Swatch(parent, tip, get, set)
    local b = CreateFrame("Button", nil, parent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    b:SetSize(22, 22)
    if b.SetBackdrop then
        b:SetBackdrop({ edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 10,
            insets = { left = 2, right = 2, top = 2, bottom = 2 } })
    end
    local t = b:CreateTexture(nil, "ARTWORK")
    t:SetPoint("TOPLEFT", 3, -3); t:SetPoint("BOTTOMRIGHT", -3, 3)
    b:SetScript("OnClick", function()
        PickColour(get(), function(hex) set(hex); b.Refresh() end)
    end)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetText(tip)
        GameTooltip:AddLine("#" .. get(), 1, 1, 1); GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b.Refresh = function() t:SetColorTexture(HexToRGB(get())) end
    table.insert(widgets, b)
    return b
end

local function KeyColourGrid(parent)
    -- the 6x4 deck: left click a key to choose its light colour, right click to go back to automatic
    local grid = CreateFrame("Frame", nil, parent)
    local SZ, GAP = 30, 6
    grid:SetSize(COLS * (SZ + GAP), ROWS * (SZ + GAP))
    local cells = {}
    for i = 1, ROWS * COLS do
        local c = CreateFrame("Button", nil, grid)
        c:SetSize(SZ, SZ)
        c:SetPoint("TOPLEFT", ((i - 1) % COLS) * (SZ + GAP), -math.floor((i - 1) / COLS) * (SZ + GAP))
        c:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        c.border = c:CreateTexture(nil, "BACKGROUND")
        c.border:SetPoint("TOPLEFT", -3, 3); c.border:SetPoint("BOTTOMRIGHT", 3, -3)
        c.icon = c:CreateTexture(nil, "ARTWORK"); c.icon:SetAllPoints()
        c.auto = c:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        c.auto:SetPoint("BOTTOM", 0, 1); c.auto:SetText("auto")
        c:SetScript("OnClick", function(_, button)
            local slot = LocalDeckCharDB.slots[i]
            if not slot then return end
            if button == "RightButton" then
                slot.colour = nil; MarkLightsChanged(); grid.Refresh()
            else
                PickColour(slot.colour, function(hex) slot.colour = hex; MarkLightsChanged(); grid.Refresh() end)
            end
        end)
        c:SetScript("OnEnter", function(self)
            local slot = LocalDeckCharDB.slots[i]
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if not slot then GameTooltip:SetText("Empty key"); GameTooltip:Show(); return end
            GameTooltip:SetText(slot.name or "?")
            GameTooltip:AddLine(slot.colour and ("Light colour #" .. slot.colour) or "Light colour: automatic (from the icon)", 1, 1, 1)
            GameTooltip:AddLine("Left click: choose colour  -  Right click: automatic", 0.7, 0.7, 0.7)
            GameTooltip:Show()
        end)
        c:SetScript("OnLeave", function() GameTooltip:Hide() end)
        cells[i] = c
    end
    grid.Refresh = function()
        for i, c in ipairs(cells) do
            local slot = LocalDeckCharDB.slots[i]
            if slot then
                c.icon:SetTexture(slot.icon or "Interface\\Icons\\INV_Misc_QuestionMark"); c.icon:SetDesaturated(false)
                c.icon:SetAlpha(1)
                if slot.colour then c.border:SetColorTexture(HexToRGB(slot.colour)) else c.border:SetColorTexture(0.25, 0.25, 0.25) end
                c.auto:SetShown(not slot.colour)
            else
                c.icon:SetColorTexture(0.08, 0.08, 0.08); c.auto:Hide()
                c.border:SetColorTexture(0.15, 0.15, 0.15)
            end
        end
    end
    table.insert(widgets, grid)
    return grid
end

local function CreateLightsPanel()
    lightsPanel = CreateFrame("Frame", "LocalDeckLightsPanel")
    lightsPanel.name, lightsPanel.parent = "Deck lights", "LocalDeck"
    local p = lightsPanel

    local title = p:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16); title:SetText("LocalDeck - Deck lights")
    local intro = p:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    intro:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
    intro:SetWidth(560); intro:SetJustifyH("LEFT")
    intro:SetText("How the keys on the deck light up. WoW only hands addon settings to the PC app when it "
        .. "saves them, so press Apply to deck (a quick /reload) after changing anything here.")

    local cooling = Cycle(p, "While on cooldown", {
        { "rainbow", "Rainbow" }, { "pulse", "Pulse spell colour" }, { "blink", "Blink spell colour" },
        { "dim", "Dim spell colour" }, { "off", "Light off" },
    }, function() return LGet("cooling") end, function(v) LSet("cooling", v) end)
    cooling:SetPoint("TOPLEFT", intro, "BOTTOMLEFT", 0, -16)

    local ready = Cycle(p, "When ready", {
        { "icon", "Spell colour" }, { "fixed", "One colour" }, { "off", "Light off" },
    }, function() return LGet("ready") end, function(v) LSet("ready", v) end)
    ready:SetPoint("TOPLEFT", cooling, "BOTTOMLEFT", 0, -8)
    local readySw = Swatch(p, "Colour for 'One colour'", function() return LGet("ready_colour") end,
        function(v) LSet("ready_colour", v) end)
    readySw:SetPoint("LEFT", ready.button, "RIGHT", 6, 0)

    local nocd = Cycle(p, "No-cooldown spells", {
        { "dim", "Dim" }, { "full", "Full brightness" }, { "off", "Light off" },
    }, function() return LGet("no_cooldown") end, function(v) LSet("no_cooldown", v) end)
    nocd:SetPoint("TOPLEFT", ready, "BOTTOMLEFT", 0, -8)

    local empty = Cycle(p, "Empty keys", {
        { "000000", "Light off" }, { "141414", "Dim white" },
    }, function() return LGet("empty") end, function(v) LSet("empty", v) end)
    empty:SetPoint("TOPLEFT", nocd, "BOTTOMLEFT", 0, -8)

    local flash = Checkbox(p, "Flash when ready", "A short flash as the cooldown ends.",
        function() return LGet("ready_flash") ~= "off" end,
        function(v) LSet("ready_flash", v and LGet("flash_colour") or "off") end)
    flash:SetPoint("TOPLEFT", empty, "BOTTOMLEFT", -2, -12)
    flash.sub:SetWidth(280)
    local flashSw = Swatch(p, "Flash colour", function() return LGet("flash_colour") end, function(v)
        LSet("flash_colour", v); if LGet("ready_flash") ~= "off" then LSet("ready_flash", v) end
    end)
    flashSw:SetPoint("LEFT", flash, "RIGHT", 130, 0)

    local blip = Checkbox(p, "Blip on key press", "A quick white blip whenever you press a deck key.",
        function() return LGet("press_blip") end, function(v) LSet("press_blip", v) end)
    blip:SetPoint("TOPLEFT", flash.sub, "BOTTOMLEFT", -30, -10)
    blip.sub:SetWidth(280)

    -- right column
    local speed = Slider(p, "Cooldown effect speed", 300, 5000, 100,
        function() return LGet("cooling_speed_ms") end, function(v) LSet("cooling_speed_ms", v) end,
        function(v) return ("%.1f s"):format(v / 1000) end)
    speed:SetPoint("TOPLEFT", intro, "BOTTOMLEFT", 330, -16)
    local bright = Slider(p, "Brightness", 10, 160, 5,
        function() return LGet("brightness") end, function(v) LSet("brightness", v) end,
        function(v) return ("%d"):format(v) end)
    bright:SetPoint("TOPLEFT", speed, "BOTTOMLEFT", 0, -14)
    local warn = Slider(p, "Almost-ready warning", 0, 15, 1,
        function() return LGet("warn_secs") end, function(v) LSet("warn_secs", v) end,
        function(v) return v == 0 and "off" or ("last %d s"):format(v) end)
    warn:SetPoint("TOPLEFT", bright, "BOTTOMLEFT", 0, -14)
    local warnTip = p:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    warnTip:SetPoint("TOPLEFT", warn, "BOTTOMLEFT", 0, -2); warnTip:SetWidth(240); warnTip:SetJustifyH("LEFT")
    warnTip:SetText("The key blinks fast for the last few seconds of its cooldown.")

    -- per-key colours
    local kh = p:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    kh:SetPoint("TOPLEFT", blip.sub, "BOTTOMLEFT", -28, -20); kh:SetText("Key colours (this character)")
    local grid = KeyColourGrid(p)
    grid:SetPoint("TOPLEFT", kh, "BOTTOMLEFT", 4, -10)
    local gt = p:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    gt:SetPoint("TOPLEFT", grid, "TOPRIGHT", 14, 0); gt:SetWidth(330); gt:SetJustifyH("LEFT")
    gt:SetText("Laid out like the deck. Left click a key to pick its light colour, right click to go back "
        .. "to automatic (the strongest colour in the spell's icon). Your colour is used for ready, "
        .. "pulse, blink and dim.")

    local apply = Button(p, "Apply to deck", 140, function()
        if InCombatLockdown() then Print("can't reload in combat - try again after the fight"); return end
        ReloadUI()
    end)
    apply:SetPoint("TOPLEFT", grid, "BOTTOMLEFT", -4, -18)
    local reset = Button(p, "Reset to defaults", 140, function()
        LocalDeckDB.lights = {}
        for _, w in ipairs(widgets) do w.Refresh() end
        p.MarkChanged()
    end)
    reset:SetPoint("LEFT", apply, "RIGHT", 10, 0)
    local status = p:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    status:SetPoint("LEFT", reset, "RIGHT", 12, 0)
    p.MarkChanged = function() status:SetText("|cffffd100Changed - press Apply to deck|r") end

    p:SetScript("OnShow", function() for _, w in ipairs(widgets) do w.Refresh() end end)

    if category and Settings and Settings.RegisterCanvasLayoutSubcategory then
        lightsCategory = Settings.RegisterCanvasLayoutSubcategory(category, p, "Deck lights")
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(p)
    end
end

local function OpenSettings()
    if InCombatLockdown() then Print("settings open after combat"); return end
    if category and Settings and Settings.OpenToCategory then
        Settings.OpenToCategory(category:GetID())
    elseif InterfaceOptionsFrame_OpenToCategory then
        InterfaceOptionsFrame_OpenToCategory(panel)
        InterfaceOptionsFrame_OpenToCategory(panel)   -- classic quirk: first call may land on the wrong page
    end
end

-- Addon compartment (the addons button by the minimap)
function LocalDeck_OnAddonCompartmentClick() OpenSettings() end

SLASH_LOCALDECK1, SLASH_LOCALDECK2 = "/localdeck", "/ld"
SlashCmdList.LOCALDECK = OpenSettings

---------------------------------------------------------------- events
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("SPELL_UPDATE_COOLDOWN")
ev:RegisterEvent("BAG_UPDATE_COOLDOWN")
ev:RegisterEvent("SPELL_UPDATE_USABLE")
ev:RegisterEvent("SPELLS_CHANGED")
ev:RegisterEvent("UPDATE_MACROS")
ev:RegisterEvent("GET_ITEM_INFO_RECEIVED")
ev:RegisterUnitEvent("UNIT_POWER_FREQUENT", "player")
ev:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
ev:SetScript("OnEvent", function(_, event, arg1, ...)
    if event == "ADDON_LOADED" and arg1 == ADDON then
        LocalDeckDB = LocalDeckDB or {}
        local d = LocalDeckDB
        if d.shown == nil then d.shown = true end
        if d.locked == nil then d.locked = false end
        d.size, d.gap, d.scale = d.size or 36, d.gap or 4, d.scale or 1
        LocalDeckCharDB = LocalDeckCharDB or {}
        LocalDeckCharDB.slots = LocalDeckCharDB.slots or {}
        CreateBar()
        CreatePanel()
        CreateLightsPanel()
    elseif event == "PLAYER_LOGIN" then
        Setup()
        Print("ready - /ld or Options > AddOns > LocalDeck for settings")
    elseif not bar then
        return
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        local spellID = select(2, ...)   -- unit, castGUID, spellID
        if spellID then C_Timer.After(0.3, function() RecordCast(spellID) end) end
    elseif event == "PLAYER_REGEN_ENABLED" then
        if pendingCombat then
            pendingCombat = false
            for _, b in ipairs(buttons) do ApplyAttributes(b) end
            ApplyBindings(); ApplyVisibility()
        end
    elseif event == "SPELL_UPDATE_COOLDOWN" or event == "BAG_UPDATE_COOLDOWN" then
        for _, b in ipairs(buttons) do UpdateCooldown(b) end
    elseif event == "SPELL_UPDATE_USABLE" or event == "UNIT_POWER_FREQUENT" then
        for _, b in ipairs(buttons) do UpdateUsable(b) end
    else -- SPELLS_CHANGED, UPDATE_MACROS, GET_ITEM_INFO_RECEIVED
        for i, b in ipairs(buttons) do RefreshSlotInfo(LocalDeckCharDB.slots[i]); UpdateButton(b) end
    end
end)
