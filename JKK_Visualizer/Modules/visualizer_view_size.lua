-- @noindex
local r = reaper
local M = {}
local section, key = 'JKK_Visualizer', 'ViewSize'
local function percent()
    local value = tonumber(r.GetExtState(section, key)) or 100
    return math.max(50, math.min(180, math.floor(value / 5 + 0.5) * 5))
end

function M.factor()
    return percent() / 100
end

function M.draw(ctx)
    local value = percent()
    local function set(new)
        r.SetExtState(section, key, tostring(new), true)
    end
    local button = 2 * r.ImGui_GetTextLineHeight(ctx)
    r.ImGui_PushID(ctx, 'view_size')
    r.ImGui_BeginDisabled(ctx, value <= 50)
    if r.ImGui_Button(ctx, '-', button) then set(value - 5) end
    r.ImGui_EndDisabled(ctx)
    r.ImGui_SameLine(ctx)
    local label = ('%d%%'):format(value)
    local label_width = r.ImGui_CalcTextSize(ctx, label)
    local cell_width = r.ImGui_CalcTextSize(ctx, '180%')
    local left = r.ImGui_GetCursorPosX(ctx)
    local start = left + (cell_width - label_width) * 0.5
    r.ImGui_SetCursorPosX(ctx, start)
    r.ImGui_AlignTextToFramePadding(ctx)
    r.ImGui_Text(ctx, label)
    r.ImGui_SameLine(ctx)
    r.ImGui_SetCursorPosX(ctx, r.ImGui_GetCursorPosX(ctx) + left + cell_width - start - label_width)
    r.ImGui_BeginDisabled(ctx, value >= 180)
    if r.ImGui_Button(ctx, '+', button) then set(value + 5) end
    r.ImGui_EndDisabled(ctx)
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, 'Reset') then set(100) end
    r.ImGui_PopID(ctx)
end

return M
