--========================================================
-- @title JKK_WindowChrome
-- @author Junki Kim
-- @noindex
-- Shared borderless window chrome for standalone JKK scripts.
-- The host script owns Begin/End and its open/close lifecycle.
--========================================================
local R = reaper
local M = {}
local module_dir = (debug.getinfo(1, 'S').source or ''):match('^@(.+[\\/])') or ''
local ViewSize = dofile(module_dir .. 'visualizer_view_size.lua')
local updates = ...
local theme
function M.set_theme(value) theme = value end
M.view_size_controls = ViewSize.draw

local images = setmetatable({}, {__mode='k'})
local title_clicks = setmetatable({}, {__mode='k'})

local function title_accent(theme)
    return (theme and type(theme.GetColor) == 'function' and theme.GetColor('accent')) or 0xE3DB8EFF
end

local function show_update_tooltip(ctx, updates, notice)
    if type(notice) ~= 'table' then return end
    local tooltip = notice.summary or (updates and updates.tooltip(notice))
    if not tooltip then return end
    R.ImGui_PushStyleVar(ctx, R.ImGui_StyleVar_WindowPadding(), 14, 10)
    if R.ImGui_BeginTooltip(ctx) then
        local heading, changelog = tooltip:match('^([^\n]+)\n?(.*)$')
        if notice.target then heading = notice.target .. ' | ' .. heading end
        R.ImGui_TextColored(ctx, title_accent(theme), heading)
        if changelog ~= '' then R.ImGui_TextColored(ctx, 0xFFFFFFFF, changelog) end
        R.ImGui_EndTooltip(ctx)
    end
    R.ImGui_PopStyleVar(ctx, 1)
end

-- All update entry points share the header tooltip's colors and padding.
function M.update_tooltip(ctx, notice)
    show_update_tooltip(ctx, updates, notice)
end

local function icon(ctx, size, tint)
    local name = 'Visualizer'
    local path = module_dir .. '../Icons/Launcher_Visualizer.png'
    if not R.file_exists(path) then return false end
    local cache = images[ctx]
    if not cache then cache={};images[ctx]=cache end
    local image = cache[name]
    if not image or (R.ImGui_ValidatePtr and not R.ImGui_ValidatePtr(image, 'ImGui_Image*')) then
        local ok
        ok,image=pcall(R.ImGui_CreateImage,path)
        if not ok or not image then return false end
        R.ImGui_Attach(ctx,image)
        cache[name]=image
    end
    local x,y=R.ImGui_GetCursorScreenPos(ctx)
    local line=R.ImGui_GetFrameHeight(ctx)
    local top=y+(line-size)/2
    R.ImGui_DrawList_AddImage(R.ImGui_GetWindowDrawList(ctx),image,
        x,top,x+size,top+size,0,0,1,1,tint or 0xFFFFFFFF)
    R.ImGui_Dummy(ctx,size,line)
    R.ImGui_SameLine(ctx,0,7)
    return true
end

function M.flags()
    return R.ImGui_WindowFlags_NoTitleBar() | R.ImGui_WindowFlags_NoCollapse()
end

local function blend(a,b,t)
    if not R.ImGui_ColorConvertU32ToDouble4 then return a end
    local ar,ag,ab,aa=R.ImGui_ColorConvertU32ToDouble4(a)
    local br,bg,bb,ba=R.ImGui_ColorConvertU32ToDouble4(b)
    return R.ImGui_ColorConvertDouble4ToU32(ar+(br-ar)*t,ag+(bg-ag)*t,ab+(bb-ab)*t,aa+(ba-aa)*t)
end

-- One implementation for Search and every standalone/auxiliary header.
-- Normal: seamless icon. Hover: Search's rounded rectangular highlight.
function M.close_button(ctx, id, width, height, palette, scale)
    height = height or width
    local x,y = R.ImGui_GetCursorScreenPos(ctx)
    local clicked = R.ImGui_InvisibleButton(ctx,id,width,height)
    local hovered = R.ImGui_IsItemHovered(ctx)
    local dl = R.ImGui_GetWindowDrawList(ctx)
    local function color(key,fallback)
        return theme and theme.GetColor and theme.GetColor(key) or fallback
    end
    local text=color('text_main',R.ImGui_GetStyleColor(ctx,R.ImGui_Col_Text()))
    local base=color('base_bg',R.ImGui_GetStyleColor(ctx,R.ImGui_Col_WindowBg()))
    local ctrl=color('control_bg',base)
    palette=palette or {text=text,muted=blend(text,base,.42),row_hover=blend(base,ctrl,.55)}
    scale=scale or 1
    if hovered then
        R.ImGui_DrawList_AddRectFilled(dl,x,y,x+width,y+height,palette.row_hover,4*scale)
    end
    local tint=hovered and palette.text or palette.muted
    local cache = images[ctx]
    if not cache then cache={};images[ctx]=cache end
    local icon = cache.close
    local path = module_dir .. '../Icons/JKK_Close.png'
    if R.ImGui_CreateImage and R.file_exists and R.file_exists(path) and
        (not icon or (R.ImGui_ValidatePtr and not R.ImGui_ValidatePtr(icon,'ImGui_Image*'))) then
        local ok,value = pcall(R.ImGui_CreateImage,path)
        if ok and value then icon=value;R.ImGui_Attach(ctx,icon);cache.close=icon end
    end
    local size=math.min(width,height)
    local left,top=x+(width-size)/2,y+(height-size)/2
    if icon then
        local pad=size*.18
        R.ImGui_DrawList_AddImage(dl,icon,left+pad,top+pad,left+size-pad,top+size-pad,0,0,1,1,tint)
    else
        local pad=size*.30
        R.ImGui_DrawList_AddLine(dl,left+pad,top+pad,left+size-pad,top+size-pad,tint,1.8*scale)
        R.ImGui_DrawList_AddLine(dl,left+size-pad,top+pad,left+pad,top+size-pad,tint,1.8*scale)
    end
    return clicked
end

function M.center_on_double_click(ctx, left, top, width, height)
    if not (R.my_getViewport and R.ImGui_PointConvertNative and
        R.ImGui_IsMouseDoubleClicked(ctx, 0) and R.ImGui_IsWindowHovered(ctx) and
        R.ImGui_IsMouseHoveringRect(ctx, left, top, left + width, top + height)) then return end
    if R.ImGui_IsWindowDocked and R.ImGui_IsWindowDocked(ctx) then return end

    local mx, my = R.GetMousePosition()
    local x1, y1, x2, y2 = R.my_getViewport(mx, my, mx + 1, my + 1, mx, my, mx + 1, my + 1, true)
    if not (x2 > x1 and y2 > y1) then return end
    local cx, cy = R.ImGui_PointConvertNative(ctx, (x1 + x2) / 2, (y1 + y2) / 2, false)
    local w, h = R.ImGui_GetWindowSize(ctx)
    R.ImGui_SetWindowPos(ctx, cx - w / 2, cy - h / 2)
end

function M.update_available(id)
    return updates and updates.notice(id)
end

-- Keep left mouse handling on the window background so that title dragging
-- and the existing double-click handlers work even while the dot is visible.
function M.title(ctx, title, id, max_width, color, notice, row_height)
    notice = notice or M.update_available(id)
    if not notice then
        R.ImGui_Text(ctx, title)
        return
    end
    local x, y = R.ImGui_GetCursorScreenPos(ctx)
    local text_width, height = R.ImGui_CalcTextSize(ctx, title)
    local radius = math.max(2, height * 0.17)
    local dot_space = radius * 3 + 2
    local width = math.max(1, math.min(max_width or math.huge, text_width + dot_space))
    if width < dot_space then
        R.ImGui_Text(ctx, title)
        return
    end
    local nav = R.ImGui_ButtonFlags_EnableNav and R.ImGui_ButtonFlags_EnableNav() or 0
    if nav ~= 0 and R.ImGui_ConfigFlags_NavEnableKeyboard then
        local flags_key = R.ImGui_ConfigVar_Flags()
        local flags = math.tointeger(R.ImGui_GetConfigVar(ctx, flags_key)) or 0
        local keyboard = R.ImGui_ConfigFlags_NavEnableKeyboard()
        if flags & keyboard == 0 then R.ImGui_SetConfigVar(ctx, flags_key, flags | keyboard) end
    end
    local button_height = row_height or height
    local activated = R.ImGui_InvisibleButton(ctx, '##jkk_update_title_' .. id, width, button_height,
        nav | R.ImGui_ButtonFlags_MouseButtonMiddle())
    y = y + (button_height - height) * 0.5
    local dl = R.ImGui_GetWindowDrawList(ctx)
    local dot_x, dot_y = x + width - radius - 1, y + radius + 1
    local text_end = x + width - dot_space
    R.ImGui_DrawList_PushClipRect(dl, x, y, text_end, y + height, true)
    R.ImGui_DrawList_AddText(dl, x, y, color or R.ImGui_GetStyleColor(ctx, R.ImGui_Col_Text()), title)
    R.ImGui_DrawList_PopClipRect(dl)
    R.ImGui_DrawList_AddCircleFilled(dl, dot_x, dot_y, radius, 0xED5454FF)

    local hovered, focused = R.ImGui_IsItemHovered(ctx), R.ImGui_IsItemFocused(ctx)
    if hovered and (R.ImGui_IsMouseHoveringRect(ctx, x, y, text_end, y + height)
        or R.ImGui_IsMouseHoveringRect(ctx, dot_x-radius, dot_y-radius, dot_x+radius, dot_y+radius)) then
        show_update_tooltip(ctx, updates, notice)
    end
    local clicks = title_clicks[ctx]
    if not clicks then clicks = {}; title_clicks[ctx] = clicks end
    local click = clicks[id]
    if not click then click = {}; clicks[id] = click end
    local now = R.time_precise()
    if activated and focused and not R.ImGui_IsMouseReleased(ctx, 2) then
        click.pending = nil
        pcall(updates.open)
    elseif R.ImGui_IsMouseDoubleClicked(ctx, 0) then
        click.down, click.pending = nil, nil
    elseif hovered and R.ImGui_IsMouseClicked(ctx, 0) then
        click.down = now
    elseif R.ImGui_IsMouseDragging(ctx, 0) then
        click.down = nil
    elseif R.ImGui_IsMouseReleased(ctx, 0) then
        if click.down and hovered then
            local interval = R.ImGui_ConfigVar_MouseDoubleClickTime
                and R.ImGui_GetConfigVar(ctx, R.ImGui_ConfigVar_MouseDoubleClickTime()) or 0.3
            click.pending = click.down + interval
        end
        click.down = nil
    end
    if click.pending and now >= click.pending then
        click.pending = nil
        pcall(updates.open)
    end
end

function M.settings_button(ctx, id, width, height)
    height = height or width
    local x,y = R.ImGui_GetCursorScreenPos(ctx)
    local popup = '##jkk_view_size_popup_' .. tostring(id)
    if R.ImGui_InvisibleButton(ctx, '##jkk_view_size_button_' .. tostring(id), width, height) then
        R.ImGui_OpenPopup(ctx, popup)
    end
    local hovered = R.ImGui_IsItemHovered(ctx)
    local text = theme and theme.GetColor and theme.GetColor('text_main')
        or R.ImGui_GetStyleColor(ctx, R.ImGui_Col_Text())
    local base = theme and theme.GetColor and theme.GetColor('base_bg')
        or R.ImGui_GetStyleColor(ctx, R.ImGui_Col_WindowBg())
    local control = theme and theme.GetColor and theme.GetColor('control_bg') or base
    -- Match Search's P.muted / P.text and P.row_hover exactly.
    local color = hovered and text or blend(text, base, .42)
    local cache = images[ctx]
    if not cache then cache={};images[ctx]=cache end
    local icon = cache.view_settings
    local path = module_dir .. '../Icons/JKK_Settings.png'
    if R.ImGui_CreateImage and R.file_exists and R.file_exists(path)
        and (not icon or (R.ImGui_ValidatePtr and not R.ImGui_ValidatePtr(icon,'ImGui_Image*'))) then
        local ok,value = pcall(R.ImGui_CreateImage,path)
        if ok and value then icon=value;R.ImGui_Attach(ctx,icon);cache.view_settings=icon end
    end
    local dl = R.ImGui_GetWindowDrawList(ctx)
    if hovered then
        R.ImGui_DrawList_AddRectFilled(dl,x,y,x+width,y+height,blend(base,control,.55),4)
    end
    if icon then
        local size = math.min(width,height) * .64
        local left,top = x+(width-size)*.5,y+(height-size)*.5
        R.ImGui_DrawList_AddImage(dl,icon,left,top,left+size,top+size,0,0,1,1,color)
    else
        for i=1,3 do
            local top=y+height*(.25+i*.125)
            R.ImGui_DrawList_AddLine(dl,x+width*.25,top,x+width*.75,top,color,1.5)
        end
    end
    local line_h = R.ImGui_GetTextLineHeight(ctx)
    local frame_h = R.ImGui_GetFrameHeight(ctx)
    local _, spacing_y = R.ImGui_GetStyleVar(ctx, R.ImGui_StyleVar_ItemSpacing())
    local _, padding_y = R.ImGui_GetStyleVar(ctx, R.ImGui_StyleVar_WindowPadding())
    local minimum_h = math.ceil(line_h + frame_h * 2 + (spacing_y or 4) * 3 + (padding_y or 8) * 2 + 2)
    R.ImGui_SetNextWindowSizeConstraints(ctx,260,minimum_h,600,16384)
    local flags = R.ImGui_WindowFlags_AlwaysAutoResize() | R.ImGui_WindowFlags_NoResize()
        | R.ImGui_WindowFlags_NoScrollbar() | R.ImGui_WindowFlags_NoScrollWithMouse()
    if R.ImGui_BeginPopup(ctx,popup,flags) then
        ViewSize.draw(ctx)
        R.ImGui_EndPopup(ctx)
    end
end

-- Returns true when the user presses the custom close button.
-- No BeginChild/EndChild or window scope is introduced, so it can be used
-- safely in each standalone script's existing ImGui_Begin/End scope.
-- subtitle (optional): muted text right after the title (e.g. "Selected 3 Items").
-- Callers that omit it get exactly the previous header.
function M.header(ctx, title, id, scale)
    if R.ImGui_IsWindowDocked and R.ImGui_IsWindowDocked(ctx) then return false end
    local theme = theme
    -- Renderer uses 14 px. Follow the configured heading family/size from
    -- that baseline (the default Theme heading size is 15 px).
    scale = scale or 1
    local title_font = theme and type(theme.PushFont) == 'function'
    if title_font then theme.PushFont(ctx, scale * 14 / 15, 'heading') end
    local avail_w = select(1, R.ImGui_GetContentRegionAvail(ctx))
    local start_x = R.ImGui_GetCursorPosX(ctx)
    local header_x, header_y = R.ImGui_GetCursorScreenPos(ctx)
    local frame_height = R.ImGui_GetFrameHeight(ctx)
    local button_size = math.floor(frame_height)
    local gap = 4 * scale
    local controls_width = button_size * 2 + gap
    local title_row_height = frame_height
    M.center_on_double_click(ctx, header_x, header_y, avail_w - controls_width, button_size)

    R.ImGui_AlignTextToFramePadding(ctx)
    -- Match ReaTools panel headings (e.g. Controller) using the active
    -- JKK Theme's Important Text / text_accent color, not a fixed swatch.
    local title_color = title_accent(theme)
    icon(ctx, math.max(12 * scale, R.ImGui_GetTextLineHeight(ctx) + 3 * scale), title_color)
    R.ImGui_AlignTextToFramePadding(ctx)
    R.ImGui_PushStyleColor(ctx, R.ImGui_Col_Text(), title_color)
    local title_x = R.ImGui_GetCursorPosX(ctx)
    M.title(ctx, tostring(title):upper(), id, start_x + avail_w - controls_width - title_x - 2,
        title_color, nil, title_row_height)
    R.ImGui_PopStyleColor(ctx, 1)
    R.ImGui_SameLine(ctx, 0, 0)
    R.ImGui_SetCursorPosX(ctx, start_x + math.max(0, avail_w - controls_width))
    M.settings_button(ctx, id, button_size, button_size)
    R.ImGui_SameLine(ctx, 0, gap)
    R.ImGui_SetCursorPosX(ctx, start_x + math.max(0, avail_w - button_size))
    local close = M.close_button(ctx, '##jkk_header_close_' .. tostring(id), button_size, button_size)
    if title_font then theme.PopFont(ctx) end
    R.ImGui_Separator(ctx)
    return close
end

-- Canvas overlays reserve no layout space. Prepare before canvas input and draw
-- after canvas rendering so the notice stays on top, including cached frames.
function M.prepare_update_overlay(ctx, id, state, x, y, w, h)
    if state.dismissed then return end
    local notice = M.update_available(id)
    if not notice then return end
    local label = 'Update available'
    local text_w, text_h = R.ImGui_CalcTextSize(ctx, label)
    local height = math.min(h - 8, math.max(22, text_h + 8))
    local width = math.min(w - 8, text_w + height + 30)
    if height < 16 or width < height + 24 then return end
    local left, top = x + w - width - 4, y + h - height - 4
    local hovered = R.ImGui_IsWindowHovered(ctx)
        and R.ImGui_IsMouseHoveringRect(ctx, left, top, left + width, top + height)
    -- A drag that began on the audio canvas keeps ownership until release.
    local down = false
    for button = 0, 2 do
        down = down or R.ImGui_IsMouseDown(ctx, button)
        if not hovered and R.ImGui_IsMouseClicked(ctx, button) then state.canvas_pressed = true end
    end
    if state.canvas_pressed then
        hovered = false
        if not down then state.canvas_pressed = nil end
    end
    local close_hovered = hovered and R.ImGui_IsMouseHoveringRect(ctx,
        left + width - height, top, left + width, top + height)
    local was_pressed = state.pressed
    if hovered and R.ImGui_IsMouseClicked(ctx, 0) then
        state.pressed = close_hovered and 'close' or 'open'
    end
    local action
    if R.ImGui_IsMouseReleased(ctx, 0) then
        if hovered and state.pressed == (close_hovered and 'close' or 'open') then action = state.pressed end
        state.pressed = nil
    end
    return {x=left, y=top, w=width, h=height, text_h=text_h, label=label,
        hovered=hovered, close_hovered=close_hovered, blocked=hovered or was_pressed or state.pressed,
        action=action, state=state, notice=notice}
end

function M.draw_update_overlay(ctx, overlay)
    if not overlay then return end
    local o, dl = overlay, R.ImGui_GetWindowDrawList(ctx)
    R.ImGui_DrawList_AddRectFilled(dl, o.x, o.y, o.x+o.w, o.y+o.h, 0x202026EB, 5)
    R.ImGui_DrawList_AddCircleFilled(dl, o.x+9, o.y+o.h/2, 2.5, 0xED5454FF)
    R.ImGui_DrawList_PushClipRect(dl, o.x+18, o.y, o.x+o.w-o.h-2, o.y+o.h, true)
    R.ImGui_DrawList_AddText(dl, o.x+18, o.y+(o.h-o.text_h)/2, 0xF2F2F2FF, o.label)
    R.ImGui_DrawList_PopClipRect(dl)
    local cx, cy, pad = o.x+o.w-o.h/2, o.y+o.h/2, 3
    local tint = o.close_hovered and 0xFFFFFFFF or 0xAAAAAAFF
    R.ImGui_DrawList_AddLine(dl, cx-pad, cy-pad, cx+pad, cy+pad, tint, 1.5)
    R.ImGui_DrawList_AddLine(dl, cx+pad, cy-pad, cx-pad, cy+pad, tint, 1.5)
    if o.hovered then
        R.ImGui_SetMouseCursor(ctx, R.ImGui_MouseCursor_Hand())
        if o.close_hovered then
            R.ImGui_PushStyleVar(ctx, R.ImGui_StyleVar_WindowPadding(), 14, 10)
            if R.ImGui_BeginTooltip(ctx) then
                R.ImGui_Text(ctx, 'Dismiss for this session')
                R.ImGui_EndTooltip(ctx)
            end
            R.ImGui_PopStyleVar(ctx, 1)
        else
            M.update_tooltip(ctx, o.notice)
        end
    end
    if o.action == 'close' then o.state.dismissed = true end
    if o.action == 'open' then
            if updates and updates.open then updates.open() end
    end
end

return M
