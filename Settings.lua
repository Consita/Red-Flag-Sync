local ADDON_NAME, ns = ...
local RS = ns.RS
if not RS then return end -- Red Flag missing (Sync.lua already told the user)

local frame

local function Text(parent, font, ...)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlight")
    if ... then fs:SetPoint(...) end
    fs:SetJustifyH("LEFT")
    return fs
end

local function Button(parent, label, width, ...)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, 22)
    b:SetText(label)
    if ... then b:SetPoint(...) end
    return b
end

local function FormatDate(t)
    return t and date("%Y-%m-%d %H:%M", t) or "never"
end

local function Create()
    local f = CreateFrame("Frame", "RedFlagSyncSettings", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(380, 440)
    f:SetPoint("CENTER", 380, 0)
    f:SetFrameStrata("HIGH")
    f:SetToplevel(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:SetClampedToScreen(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:Hide()
    tinsert(UISpecialFrames, "RedFlagSyncSettings")

    if f.TitleText then
        f.TitleText:SetText("Red Flag Sync")
    else
        Text(f, "GameFontHighlight", "TOP", 0, -5):SetText("Red Flag Sync")
    end

    local x = 18
    f.guild = Text(f, "GameFontNormalLarge", "TOPLEFT", x, -36)
    f.guild:SetWidth(340)

    local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    cb:SetSize(26, 26)
    cb:SetPoint("TOPLEFT", x - 4, -62)
    Text(cb, "GameFontHighlight", "LEFT", cb, "RIGHT", 2, 1):SetText("Sync with guild members")
    cb:SetScript("OnClick", function(self)
        RS.db.global.settings.sync = self:GetChecked() and true or false
        RS:UpdateSettings()
    end)
    f.syncCheck = cb

    local syncNow = Button(f, "Sync Now", 100, "TOPLEFT", x, -94)
    syncNow:SetScript("OnClick", function() RS:RequestSync(true) end)
    local open = Button(f, "Open Guild List", 130, "LEFT", syncNow, "RIGHT", 6, 0)
    open:SetScript("OnClick", function() RedFlagAPI.ShowList("guild", "players") end)

    f.status = Text(f, "GameFontHighlightSmall", "TOPLEFT", x, -126)
    f.status:SetWidth(340)

    -- The guild rule: set by the Guild Master, the same for every member.
    -- Pickers cycle: All ranks -> Guild Master only -> next rank & above -> ... -> All ranks
    f.ruleHeader = Text(f, "GameFontNormal", "TOPLEFT", x, -172)
    f.ruleHeader:SetText("Guild rule")
    f.ruleBy = Text(f, "GameFontDisableSmall", "LEFT", f.ruleHeader, "RIGHT", 8, 0)
    local function RankPicker(key, label, y)
        Text(f, "GameFontHighlight", "TOPLEFT", x, y):SetText(label)
        local btn = Button(f, "", 170, "TOPLEFT", x + 160, y + 4)
        btn:SetScript("OnClick", function()
            local num = GuildControlGetNumRanks and GuildControlGetNumRanks() or 0
            if not RS:IsGuildMasterMe() or num == 0 then return end
            local r = RS:GuildRule()
            local v = { view = r.view, edit = r.edit, remove = RS.RemoveLimit(r) }
            if v[key] == nil then
                v[key] = 0
            elseif v[key] + 1 >= num - 1 then
                v[key] = nil -- "lowest rank & above" would equal all ranks
            else
                v[key] = v[key] + 1
            end
            RS:SetGuildRule(v.view, v.edit, v.remove)
        end)
        btn.key = key
        return btn
    end
    f.viewBtn = RankPicker("view", "Who sees the list:", -196)
    f.editBtn = RankPicker("edit", "Who can add & edit:", -224)
    f.removeBtn = RankPicker("remove", "Who can remove:", -252)

    local info = Text(f, "GameFontDisableSmall", "TOPLEFT", x, -284)
    info:SetWidth(340)
    info:SetSpacing(2)
    info:SetText(
        "Each guild has its own guild list. The Guild Master sets the guild rule; it is the same " ..
        "for every member, so everyone keeps the same list. Officers (every rank named \"Officer\", " ..
        "e.g. Officer Alt) pass it on while the Guild Master is offline.\n\n" ..
        "Who sees the list: who receives the guild list and community notes.\n" ..
        "Who can add & edit: whose new entries and note changes count.\n" ..
        "Who can remove: whose removals count.\n" ..
        "Everyone else can read the list but not change it.\n\n" ..
        "Without a rule, every member can see and change the list.\n\n" ..
        "Only members of this guild who run Red Flag Sync take part, and nothing is ever posted " ..
        "in chat. Personal lists and personal notes are never sent.")
    -- grow the window to fit the text (font sizes differ between UI setups)
    f:SetHeight(284 + info:GetStringHeight() + 24)

    frame = f
end

function RS:UpdateSettings()
    if not frame or not frame:IsShown() then return end
    local key = self:CurrentGuildKey()
    frame.guild:SetText(key and ("Guild list <" .. (strsplit("-", key)) .. ">") or "|cffff8040No guild|r")
    frame.syncCheck:SetChecked(self.db.global.settings.sync and true or false)

    local d = self:GuildData(false)
    local r = self:GuildRule()
    local gm = self:IsGuildMasterMe()
    local shown = { view = r.view, edit = r.edit, remove = self.RemoveLimit(r) }
    for _, btn in ipairs({ frame.viewBtn, frame.editBtn, frame.removeBtn }) do
        btn:SetText(self:RankText(shown[btn.key]))
        btn:SetEnabled(gm and true or false)
    end
    frame.ruleBy:SetText(gm and "(you are the Guild Master)" or "(set by the Guild Master)")

    local ok, reason = self:SyncAllowed()
    frame.status:SetText((ok and "|cff40ff40Sync active.|r" or ("|cffff8040" .. reason .. "|r"))
        .. "\nLast full sync: " .. FormatDate(d and d.lastSync)
        .. self:MyPermissionText())
end

-- what my rank may do with the guild list (empty when everything)
function RS:MyPermissionText()
    local add, remove = self:MeCanEdit(), self:MeCanRemove()
    if add and remove then return "" end
    if add then return "\n|cffffd100You can add and edit, but not remove.|r" end
    if remove then return "\n|cffffd100You can remove, but not add or edit.|r" end
    return "\n|cffffd100You can read the guild list but not change it.|r"
end

function RS:ToggleSettings()
    if not frame then Create() end
    if frame:IsShown() then
        frame:Hide()
    else
        frame:Show()
        self:UpdateSettings()
    end
end
