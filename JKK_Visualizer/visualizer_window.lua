-- @noindex
-- ReaImGui host for the Visualizer canvas.
local dir=debug.getinfo(1,"S").source:sub(2):match("^(.*[/\\])") or ""
local ViewSize=dofile(dir.."Modules/visualizer_view_size.lua")
local M={};local Window={};Window.__index=Window
function M.new(r,theme,chrome,canvas)
    local ctx=r.ImGui_CreateContext('JKK Visualizer')
    return setmetatable({r=r,ctx=ctx,theme=theme,chrome=chrome,canvas=canvas.new(r,ctx),open=true,docked=false,dirty=true,update_overlay_state={}},Window)
end
function Window:toggle_dock()
    self.pending_dock=self.docked and 0 or self.last_dock or ~0
    self.dirty=true
end
function Window:begin()
    local r,ctx,g=self.r,self.ctx,self.canvas
    local scale=ViewSize.factor()
    local restored_size=false
    if r.ImGui_ValidatePtr then
        local checked,valid=pcall(r.ImGui_ValidatePtr,ctx,'ImGui_Context*')
        if not checked or not valid then
            ctx=r.ImGui_CreateContext('JKK Visualizer')
            self.ctx=ctx
            g.rebind(ctx)
            self.dirty=true
            if self.pending_dock==nil and self.docked then self.pending_dock=self.last_dock end
            if not self.docked and self.last_width then
                r.ImGui_SetNextWindowSize(ctx,self.last_width,self.last_height,r.ImGui_Cond_Always())
                restored_size=true
            end
        end
    end
    g.flush_fonts()
    local compact=self.docked
    if self.pending_dock~=nil then compact=self.pending_dock~=0 end
    if not restored_size then r.ImGui_SetNextWindowSize(ctx,800,180,r.ImGui_Cond_FirstUseEver()) end
    r.ImGui_SetNextWindowSizeConstraints(ctx,compact and 1 or 260,compact and 1 or 100,16384,16384)
    if self.pending_dock~=nil then r.ImGui_SetNextWindowDockID(ctx,self.pending_dock);self.pending_dock=nil end
    self.vars,self.colors=self.theme.ApplyTheme(ctx,scale)
    -- The shared theme owns header/bezel colors; the renderer paints audio
    -- background colors only inside the clipped content canvas.
    r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_WindowPadding(),compact and 0 or 8*scale,compact and 0 or 8*scale)
    r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_WindowBorderSize(),compact and 0 or 1)
    self.vars=self.vars+2
    self.theme.PushFont(ctx,scale,'base')
    local visible,open=r.ImGui_Begin(ctx,'JKK Visualizer',self.open,
        self.chrome.flags()|r.ImGui_WindowFlags_NoScrollbar()|r.ImGui_WindowFlags_NoScrollWithMouse())
    self.visible=visible;self.open=self.open and open
    if not visible then return false end
    self.docked=r.ImGui_IsWindowDocked(ctx)
    local dock=r.ImGui_GetWindowDockID(ctx)
    if self.docked then
        self.last_dock=dock
    else
        self.last_width,self.last_height=r.ImGui_GetWindowSize(ctx)
    end
    if not self.docked and self.chrome.header(ctx,'JKK Visualizer','visualizer',scale) then self.open=false end
    local w,h=r.ImGui_GetContentRegionAvail(ctx);w,h=math.max(1,math.floor(w)),math.max(1,math.floor(h))
    local x,y=r.ImGui_GetCursorScreenPos(ctx)
    self.redraw=self.dirty or g.w~=w or g.h~=h or self.scale~=scale;self.dirty=false
    self.scale=scale
    g.frame(x,y,w,h)
    r.ImGui_InvisibleButton(ctx,'##visualizer',w,h,r.ImGui_ButtonFlags_MouseButtonLeft()|r.ImGui_ButtonFlags_MouseButtonRight()|r.ImGui_ButtonFlags_MouseButtonMiddle())
    local hovered=r.ImGui_IsItemHovered(ctx,r.ImGui_HoveredFlags_AllowWhenBlockedByActiveItem())
    local mx,my=r.ImGui_GetMousePos(ctx);local cap=0
    if r.JS_Mouse_GetState then
        cap=r.JS_Mouse_GetState(1|2|64)
        local nx,ny=r.GetMousePosition();mx,my=r.ImGui_PointConvertNative(ctx,nx,ny,false)
    else
        for _,b in ipairs({{0,1},{1,2},{2,64}}) do if r.ImGui_IsMouseDown(ctx,b[1]) then cap=cap|b[2] end end
    end
    -- Popups consume input so clicking their rows cannot resize/reorder modules.
    local popup=r.ImGui_IsPopupOpen(ctx,'visualizer_menu')
    self.update_overlay = self.docked and self.chrome.prepare_update_overlay(ctx, 'visualizer',
        self.update_overlay_state, x, y, w, h)
    if self.update_overlay and self.update_overlay.blocked then
        cap=0;hovered=false;mx,my=-1e6,-1e6
    end
    if popup then cap=0;hovered=false;mx,my=-1e6,-1e6 end
    g.middle_clicked=hovered and r.ImGui_IsMouseClicked(ctx,2)
    g.mouse_x,g.mouse_y,g.mouse_cap,g.mouse_wheel=mx-x,my-y,cap,hovered and r.ImGui_GetMouseWheel(ctx)*120 or 0
    self.redraw=self.redraw or cap~=0 or g.mouse_wheel~=0 or self.last_hover~=hovered
    self.last_hover=hovered
    if hovered and r.ImGui_IsMouseClicked(ctx,1) then r.ImGui_OpenPopup(ctx,'visualizer_menu') end
    if r.ImGui_IsWindowFocused(ctx,r.ImGui_FocusedFlags_RootAndChildWindows()) and not popup then
        if r.ImGui_IsKeyPressed(ctx,r.ImGui_Key_Escape(),false) and not self.docked then self.open=false end
        if r.ImGui_IsKeyPressed(ctx,r.ImGui_Key_Space(),false) then r.Main_OnCommand(40044,0) end
    end
    local dl=r.ImGui_GetWindowDrawList(ctx)
    r.ImGui_DrawList_PushClipRect(dl,x,y,x+w,y+h,true)
    return true
end
function Window:draw() return {x=0,y=0,w=self.canvas.w,h=self.canvas.h} end
function Window:finish(items)
    local r,ctx=self.r,self.ctx
    local scale=self.scale or 1
    if self.visible then
        self.canvas.finish()
        -- Fonts created mid-frame were measured with fallback metrics; redraw once they are ready.
        if self.canvas.new_fonts then self.canvas.new_fonts=false;self.dirty=true end
        r.ImGui_DrawList_PopClipRect(r.ImGui_GetWindowDrawList(ctx))
        self.chrome.draw_update_overlay(ctx, self.update_overlay)
        -- Explicit spacing remains readable even inside a zero-padding docker.
        r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_WindowPadding(),12*scale,10*scale)
        r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_ItemSpacing(),8*scale,6*scale)
        if r.ImGui_BeginPopup(ctx,'visualizer_menu') then
            local menu = type(items)=='function' and items() or items
            -- kind: 'separator' | 'disabled' | 'view_size' | 'slider' | 'submenu' (item.items) | menu item (default)
            local function draw_items(list)
                for _,item in ipairs(list) do
                    local kind=item.kind or 'menuitem'
                    if kind=='separator' then
                        r.ImGui_Separator(ctx)
                    elseif kind=='disabled' then
                        r.ImGui_MenuItem(ctx,item.label,nil,false,false)
                    elseif kind=='view_size' then
                        if r.ImGui_BeginMenu(ctx,'View Size') then
                            self.chrome.view_size_controls(ctx)
                            r.ImGui_EndMenu(ctx)
                        end
                    elseif kind=='submenu' then
                        if r.ImGui_BeginMenu(ctx,item.label) then
                            draw_items(item.items)
                            r.ImGui_EndMenu(ctx)
                        end
                    elseif kind=='slider' then
                        local en=item.enabled
                        if en==false then r.ImGui_BeginDisabled(ctx,true) end
                        r.ImGui_Indent(ctx,21*scale)
                        r.ImGui_SetNextItemWidth(ctx,140*scale)
                        local changed,val=r.ImGui_SliderDouble(ctx,item.label,item.get(),item.min,item.max,item.format)
                        if changed then item.set(val);self.dirty=true end
                        r.ImGui_Unindent(ctx,21*scale)
                        if en==false then r.ImGui_EndDisabled(ctx) end
                    else
                        if r.ImGui_MenuItem(ctx,item.label,nil,item.checked or false) then item.action();self.dirty=true end
                    end
                end
            end
            draw_items(menu)
            r.ImGui_EndPopup(ctx)
        end
        r.ImGui_PopStyleVar(ctx,2)
        r.ImGui_End(ctx)
    end
    self.theme.PopFont(ctx)
    r.ImGui_PopStyleColor(ctx,self.colors)
    r.ImGui_PopStyleVar(ctx,self.vars)
end
return M
