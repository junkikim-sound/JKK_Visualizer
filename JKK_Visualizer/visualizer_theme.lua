-- @noindex
-- Visualizer-only Theme Manager profile. Shared UI, independent settings and presets.
local dir = debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])') or ''
local r = reaper
local section = 'JKK_Visualizer_Theme'
local slots = {base_bg=1000, grid=1010, text_main=1020, weak=1030, accent_main=1040, strong=1050, peak_line=1060}
local function pack(a,b,c,d) return r.ImGui_ColorConvertDouble4ToU32(a,b,c,d or 1) end
local chrome=...
local core=assert(loadfile(dir .. 'Modules/visualizer_theme_core.lua'))
local default_ui=core({section=section, defaults_only=true, chrome=chrome})
local function ui_theme() return default_ui end
-- Layout sizes are kept together so the font step buttons can be resized directly.
local layout={window_width=400, window_height=610, label_width=125, font_step_width=28, font_size_width=28, gap=4, footer_height=28}
local fonts={'Arial','Segoe UI','Malgun Gothic','Pretendard','Consolas','Roboto','Helvetica',
    'Verdana','Tahoma','Trebuchet MS','AppleGothic','SF Pro','Times New Roman','Georgia',
    'Courier New','Comic Sans MS','Impact','Lucida Console','Gothic A1','NanumGothic'}
local function heading(ctx,title,first)
    if not first then r.ImGui_Spacing(ctx); r.ImGui_Separator(ctx); r.ImGui_Spacing(ctx) end
    r.ImGui_TextColored(ctx,ui_theme().GetColor('accent'),title)
end
-- Only the closed preview is centered. Popup entries always stay left aligned.
local function combo(ctx,id,preview,width,entries,on_select)
    local x,y=r.ImGui_GetCursorScreenPos(ctx)
    local dl=r.ImGui_GetWindowDrawList(ctx)
    local frame=r.ImGui_GetFrameHeight(ctx)
    local text_color=r.ImGui_GetStyleColor(ctx,r.ImGui_Col_Text())
    local line=r.ImGui_GetTextLineHeightWithSpacing(ctx)
    local _,padding_y=r.ImGui_GetStyleVar(ctx,r.ImGui_StyleVar_WindowPadding())
    local work_h=800
    if r.ImGui_GetWindowViewport and r.ImGui_Viewport_GetWorkSize and r.ImGui_ValidatePtr then
        local ok,v=pcall(r.ImGui_GetWindowViewport,ctx)
        if ok and v and r.ImGui_ValidatePtr(v,'ImGui_Viewport*') then
            local valid,_,h=pcall(r.ImGui_Viewport_GetWorkSize,v)
            if valid and h and h>0 then work_h=h end
        end
    end
    local max_rows=math.max(3,math.floor((work_h*0.65-2*padding_y-16)/line))
    local columns=math.max(1,math.ceil(#entries/max_rows))
    local rows=math.ceil(#entries/columns)
    local cell_width=100
    for _,entry in ipairs(entries) do cell_width=math.max(cell_width,select(1,r.ImGui_CalcTextSize(ctx,entry.label))+24) end
    local popup_width=math.max(width,columns*cell_width+20)
    -- Let the combo fit its actual table height; a forced minimum left blank space below the last row.
    local bottom_padding = 2
    local popup_height = rows * r.ImGui_GetTextLineHeight(ctx)
        + padding_y * 2 + bottom_padding

    r.ImGui_SetNextWindowSizeConstraints(
        ctx, popup_width, popup_height, popup_width, popup_height
    )
    r.ImGui_SetNextItemWidth(ctx,width)
    local opened=r.ImGui_BeginCombo(ctx,id,'',r.ImGui_ComboFlags_HeightLargest())
    local tw,th=r.ImGui_CalcTextSize(ctx,preview)
    local right=x+width-frame
    r.ImGui_DrawList_PushClipRect(dl,x+3,y,right,y+frame,true)
    r.ImGui_DrawList_AddText(dl,math.max(x+3,x+(width-frame-tw)/2),y+(frame-th)/2,text_color,preview)
    r.ImGui_DrawList_PopClipRect(dl)
    if opened then
        r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_SelectableTextAlign(),0,0)
        r.ImGui_PushStyleVar(ctx,r.ImGui_StyleVar_CellPadding(),0,0)
        if r.ImGui_BeginTable(ctx,id..'_choices',columns,r.ImGui_TableFlags_SizingStretchSame()) then
            for row=1,rows do
                r.ImGui_TableNextRow(ctx)
                for col=1,columns do
                    r.ImGui_TableSetColumnIndex(ctx,col-1)
                    local entry=entries[(col-1)*rows+row]
                    if entry then
                        if entry.heading then r.ImGui_TextDisabled(ctx,entry.label)
                        elseif r.ImGui_Selectable(ctx,entry.label..'##'..id..'_'..col..'_'..row,entry.label==preview) then
                            on_select(entry.label); r.ImGui_CloseCurrentPopup(ctx)
                        end
                    end
                end
            end
            r.ImGui_EndTable(ctx)
        end
        r.ImGui_PopStyleVar(ctx,2)
        r.ImGui_EndCombo(ctx)
    end
end
local function settings_table(ctx,id,draw)
    if r.ImGui_BeginTable(ctx,id,2,r.ImGui_TableFlags_SizingStretchProp()) then
        r.ImGui_TableSetupColumn(ctx,'Label',r.ImGui_TableColumnFlags_WidthFixed(),layout.label_width)
        r.ImGui_TableSetupColumn(ctx,'Control',r.ImGui_TableColumnFlags_WidthStretch(),1)
        draw()
        r.ImGui_EndTable(ctx)
    end
end
local function row_label(ctx,label)
    r.ImGui_TableNextRow(ctx)
    r.ImGui_TableSetColumnIndex(ctx,0)
    r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_Text(ctx,label)
    r.ImGui_TableSetColumnIndex(ctx,1)
end
local function font_row(ctx,c,label,role,save)
    row_label(ctx,label)
    local w=r.ImGui_GetContentRegionAvail(ctx)
    local button=layout.font_step_width
    local input=layout.font_size_width
    local gap=layout.gap
    local size_key='font_'..role..'_size'
    local family_key='font_'..role..'_family'
    local size=math.floor(c[size_key]+0.5)
    local function set_size(value) c[size_key]=math.max(8,math.min(72,value)); save() end
    r.ImGui_PushID(ctx,role)
    if r.ImGui_Button(ctx,'-',button,r.ImGui_GetFrameHeight(ctx)) then set_size(size-1) end
    r.ImGui_SameLine(ctx,0,gap); r.ImGui_SetNextItemWidth(ctx,input)
    local changed,value=r.ImGui_InputInt(ctx,'##size',size,0,0)
    if changed then set_size(value) end
    r.ImGui_SameLine(ctx,0,gap)
    if r.ImGui_Button(ctx,'+',button,r.ImGui_GetFrameHeight(ctx)) then set_size(size+1) end
    r.ImGui_SameLine(ctx,0,gap)
    local entries,known={},false
    for _,name in ipairs(fonts) do entries[#entries+1]={label=name}; if name==c[family_key] then known=true end end
    if not known then table.insert(entries,1,{label=c[family_key]}) end
    combo(ctx,'##family',c[family_key],math.max(60,w-button*2-input-gap*3),entries,function(name)c[family_key]=name;save()end)
    r.ImGui_PopID(ctx)
end
local theme = core({
    section=section, chrome=chrome, title='JKK Visualizer Editor', id='visualizer_editor',
    fixed_size={width=layout.window_width,height=layout.window_height},
    ui_theme=ui_theme,
    heading=heading,
    preset_combo=function(ctx,id,selected,width,groups,load)
        local entries={}
        for _,group in ipairs(groups) do
            if #group.items>0 then
                entries[#entries+1]={label=group.name,heading=true}
                for _,name in ipairs(group.items) do entries[#entries+1]={label=name} end
            end
        end
        combo(ctx,id,selected,width,entries,load)
    end,
    footer=function(ctx,width,reset)
        r.ImGui_Spacing(ctx); r.ImGui_Separator(ctx); r.ImGui_Spacing(ctx)
        local y=r.ImGui_GetCursorPosY(ctx)
        local _,remaining=r.ImGui_GetContentRegionAvail(ctx)
        r.ImGui_SetCursorPosY(ctx,math.max(y,y+remaining-layout.footer_height))
        if r.ImGui_Button(ctx,'Reset All to Default',width,layout.footer_height) then reset() end
    end,
    configure=function(defaults, presets)
        local function extend(c)
            for k,v in pairs(defaults) do if c[k]==nil then c[k]=v end end
            c.grid = (c.text_main & 0xFFFFFF00) | 76
            c.weak = (c.accent_main & 0xFFFFFF00) | 40
            c.strong = c.btn_highlight
            c.peak_line = c.text_main
            c.font_heading_size = 13
            return c
        end
        extend(defaults)
        for _, c in pairs(presets) do extend(c) end
    end,
    draw=function(ctx,c,save)
        heading(ctx,'FONTS (SIZE & FAMILY)')
        settings_table(ctx,'##fonts',function()
            font_row(ctx,c,'Labels & Scale','base',save)
            font_row(ctx,c,'LUFS Values','heading',save)
        end)
        heading(ctx,'VISUALIZER COLORS')
        settings_table(ctx,'##colors',function()
            for _,row in ipairs({{'Background','base_bg'},{'Grid & Lines','grid'},
                {'Text & Labels','text_main'},{'Weak Signal','weak'},{'Normal Signal','accent_main'},
                {'Strong Signal','strong'},{'Spectrum Peak Line','peak_line'}}) do
                row_label(ctx,row[1])
                local col=c[row[2]]
                local hex=string.format('#%06X',(col>>8)&0xFFFFFF)
                local frame=r.ImGui_GetFrameHeight(ctx)
                local text_width=r.ImGui_CalcTextSize(ctx,hex)
                local width=r.ImGui_GetContentRegionAvail(ctx)
                local x=r.ImGui_GetCursorPosX(ctx)
                r.ImGui_SetCursorPosX(ctx,x+math.max(0,width-frame-text_width-8))
                r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_TextDisabled(ctx,hex)
                r.ImGui_SameLine(ctx,0,8); r.ImGui_SetNextItemWidth(ctx,frame)
                local changed,value=r.ImGui_ColorEdit4(ctx,'##'..row[2],col,
                    r.ImGui_ColorEditFlags_NoInputs() | r.ImGui_ColorEditFlags_NoLabel() |
                    r.ImGui_ColorEditFlags_AlphaBar() | r.ImGui_ColorEditFlags_AlphaPreviewHalf())
                if changed then c[row[2]]=value;save() end
            end
        end)
        heading(ctx,'RESPONSE & PERFORMANCE')
        settings_table(ctx,'##performance',function()
            for _,row in ipairs({{'Response Speed','Attack',4},{'Decay Speed','Release',5}}) do
                row_label(ctx,row[1]);r.ImGui_SetNextItemWidth(ctx,-1)
                local value=tonumber(r.GetExtState('JKK_Visualizer',row[2])) or 1
                local changed,new=r.ImGui_SliderDouble(ctx,'##'..row[2],value,0.1,1,'%.2fx')
                if changed then
                    r.gmem_write(row[3],new)
                    if type(r.JKK_Visualizer_SetParam)=='function' then r.JKK_Visualizer_SetParam(row[3],new) end
                    r.SetExtState('JKK_Visualizer',row[2],tostring(new),true)
                end
            end
            -- Centers a label-less checkbox within the value column (same width as the Target FPS combo).
            local function center_checkbox()
                local avail=r.ImGui_GetContentRegionAvail(ctx)
                local box=r.ImGui_GetFrameHeight(ctx)
                r.ImGui_SetCursorPosX(ctx,r.ImGui_GetCursorPosX(ctx)+math.max(0,(avail-box)*0.5))
            end
            local has_native = type(r.JKK_Visualizer_Open) == 'function'
            row_label(ctx,'Target FPS')
            local use_native_fps = has_native and r.GetExtState('JKK_Visualizer','UseNativeEngine') ~= '0'
            local fps=tonumber(r.GetExtState('JKK_Visualizer','TargetFps')) or (use_native_fps and 60 or 30)
            local fps_opts = has_native and {120,60,30,15,10,6,5} or {30,15,10,6,5}
            local entries={}
            for _,n in ipairs(fps_opts) do entries[#entries+1]={label=tostring(n)} end
            combo(ctx,'##fps',tostring(fps),r.ImGui_GetContentRegionAvail(ctx),entries,
                function(value)r.SetExtState('JKK_Visualizer','TargetFps',value,true)end)
            row_label(ctx,'Low CPU Mode')
            center_checkbox()
            local changed,lite=r.ImGui_Checkbox(ctx,'##low_cpu',r.GetExtState('JKK_Visualizer','PerfLite')=='1')
            if changed then r.SetExtState('JKK_Visualizer','PerfLite',lite and '1' or '0',true) end
            if has_native then
                row_label(ctx,'New Engine')
                center_checkbox()
                local use_native=r.GetExtState('JKK_Visualizer','UseNativeEngine')~='0'
                local ch_eng,en_eng=r.ImGui_Checkbox(ctx,'##new_engine',use_native)
                if ch_eng then r.SetExtState('JKK_Visualizer','UseNativeEngine',en_eng and '1' or '0',true) end
            end
        end)
    end,
})
-- Migrate each intact legacy color and font when there is no saved profile.
if r.GetExtState(section,'Migrated')~='1' then
    if theme.GetRevision()==0 and not r.HasExtState(section,'base_bg') then
        local c=theme.GetConfig()
        local migrated=false
        for key,mem in pairs(slots) do
            local rgba={}
            for i=0,3 do
                local v=tonumber(r.GetExtState('JKK_Visualizer','MEM_'..(mem+i)))
                if not v or v<0 or v>1 then break end
                rgba[i+1]=v
            end
            if #rgba==4 then c[key]=pack(table.unpack(rgba)); migrated=true end
        end
        local name=r.GetExtState('JKK_Visualizer','FontName')
        if name~='' then c.font_base_family=name; c.font_heading_family=name; migrated=true end
        for key,legacy in pairs({font_base_size='FontScale',font_heading_size='LufsValScale'}) do
            local value=tonumber(r.GetExtState('JKK_Visualizer',legacy))
            if value and value>0 and value<math.huge then
                c[key]=math.max(8,math.min(72,13*value))
                migrated=true
            end
        end
        if migrated then theme.SaveConfig() end
    end
    r.SetExtState(section,'Migrated','1',true)
end
local last_revision
function theme.SyncVisualizer(force)
    local rev=theme.GetRevision()
    if not force and last_revision==rev then return false end
    local c=theme.GetConfig()
    local set_native = type(r.JKK_Visualizer_SetParam) == 'function' and r.JKK_Visualizer_SetParam or nil
    for key,mem in pairs(slots) do
        local v1,v2,v3,v4=r.ImGui_ColorConvertU32ToDouble4(c[key])
        r.gmem_write(mem,v1); r.SetExtState('JKK_Visualizer','MEM_'..mem,tostring(v1),true)
        r.gmem_write(mem+1,v2); r.SetExtState('JKK_Visualizer','MEM_'..(mem+1),tostring(v2),true)
        r.gmem_write(mem+2,v3); r.SetExtState('JKK_Visualizer','MEM_'..(mem+2),tostring(v3),true)
        r.gmem_write(mem+3,v4); r.SetExtState('JKK_Visualizer','MEM_'..(mem+3),tostring(v4),true)
        if set_native then
            set_native(mem, v1); set_native(mem+1, v2); set_native(mem+2, v3); set_native(mem+3, v4)
        end
    end
    r.gmem_write(1300,c.font_base_size/13)
    r.gmem_write(1301,c.font_heading_size/13)
    if set_native then
        set_native(1300, c.font_base_size/13)
        set_native(1301, c.font_heading_size/13)
    end
    for key,value in pairs({FontName=c.font_base_family,FontScale=c.font_base_size/13,LufsValScale=c.font_heading_size/13}) do
        if r.GetExtState('JKK_Visualizer',key)~=tostring(value) then
            r.SetExtState('JKK_Visualizer',key,tostring(value),true)
        end
    end
    last_revision=rev
    return true
end
-- Use the original default chrome independently of visualization presets.
for _,key in ipairs({"ApplyTheme","PushFont","PopFont","PushButton","PopButton","PushText","PopText","GetColor","NavButton"}) do
    theme[key]=function(...) return ui_theme()[key](...) end
end
_G.JKK_Theme=theme
return theme
