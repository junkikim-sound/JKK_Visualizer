--========================================================
-- @title JKK_Visualizer
-- @author Junki Kim
-- @version 2.0.2
-- @changelog
--   Update the standalone Visualizer to the JKK ReaTools visualization engine.
--   Add a ReaImGui window with docking, View Size, and a built-in preset and color editor.
--   Add Living Fluid to Symbiote and improve waveform, spectrum, and spectrogram rendering.
--   Use a standalone analysis JSFX with independent Scope and Symbiote gain controls.
--   Show new releases and changelogs from the JKK_Visualizer ReaPack repository.
--   Preserve compatible v1.x settings and the separate Editor action.
--   Keep the Editor floating to avoid a ReaImGui texture assertion during dock previews.
-- @provides
--   [effect] JKK_Visualizer.jsfx
--   [nomain] Icons/JKK_Close.png
--   [nomain] Icons/JKK_Nav_Left.png
--   [nomain] Icons/JKK_Nav_Right.png
--   [nomain] Icons/JKK_Settings.png
--   [nomain] Icons/Launcher_Visualizer.png
--   [nomain] Modules/visualizer_chrome.lua
--   [nomain] Modules/visualizer_colorblend.lua
--   [nomain] Modules/visualizer_dependencies.lua
--   [nomain] Modules/visualizer_monitor.lua
--   [nomain] Modules/visualizer_theme_core.lua
--   [nomain] Modules/visualizer_update.lua
--   [nomain] Modules/visualizer_update_worker.lua
--   [nomain] Modules/visualizer_view_size.lua
--   [nomain] visualizer_canvas.lua
--   [nomain] visualizer_livingfluid.lua
--   [nomain] visualizer_theme.lua
--   [nomain] visualizer_window.lua
-- @about
--   Standalone audio visualizer for REAPER. Requires ReaImGui 0.10 or newer.
--   Run JKK_Visualizer and choose Add JKK Visualizer from its context menu.
--   Open the editor from the context menu or the separate JKK_Visualizer Editor action.
-- Huge thanks to Tobokegao (Japan) for helping update (to6okegao@gmail.com)
-- he helped some features(lighter Editor saving, Target FPS setting, Low CPU Mode)
--========================================================

local script_dir=debug.getinfo(1,'S').source:sub(2):match('^(.*[/\\])') or ''
local boot = dofile(script_dir .. 'Modules/visualizer_dependencies.lua')
if not boot.ready() then return end

local SECTION = 'JKK_Visualizer'
if reaper.set_action_options then reaper.set_action_options(1 | 4) end
reaper.SetExtState(SECTION, 'StandaloneRunning', '2', false)
reaper.atexit(function()
    reaper.DeleteExtState(SECTION, 'StandaloneRunning', false)
    reaper.DeleteExtState(SECTION, 'StandaloneOpenEditorUntil', false)
    if reaper.set_action_options then reaper.set_action_options(8) end
end)

reaper.gmem_attach('JKK_Visualizer_Mem')
local Updates = dofile(script_dir .. 'Modules/visualizer_update.lua')
local Chrome = assert(loadfile(script_dir .. 'Modules/visualizer_chrome.lua'))(Updates)
local JKK_Theme = assert(loadfile(script_dir .. 'visualizer_theme.lua'))(Chrome)
local Monitor = dofile(script_dir .. 'Modules/visualizer_monitor.lua')
Updates.watch('visualizer', script_dir .. 'JKK_Visualizer.lua', {key='JKK_Visualizer/JKK_Visualizer.lua'})
Updates.start()

local function add_monitor()
    local _, err = Monitor.ensure(reaper.EnumProjects(-1), true)
    if err then reaper.ShowMessageBox(err, 'JKK Visualizer', 0) end
end

-- Low CPU mode ("PerfLite", off by default; Editor checkbox / ExtState JKK_Visualizer/PerfLite = "1").
-- Spectrum always uses one column per pixel to avoid translucent fill seams.
-- Effects:
-- goniometer stride 2->4, Symbiote vertices 150->90, and no redraw while in standby.
-- Scope caches complete min/max columns and consumes every newly arrived sample in both modes.
PERF_LITE = (reaper.GetExtState("JKK_Visualizer", "PerfLite") == "1")
local function read_perf_lite() PERF_LITE = (reaper.GetExtState("JKK_Visualizer", "PerfLite") == "1") end

Chrome.set_theme(JKK_Theme)
local Window=dofile(script_dir..'visualizer_window.lua').new(reaper,JKK_Theme,Chrome,
    dofile(script_dir..'visualizer_canvas.lua'))
local gfx=Window.canvas
local layout_mode=tonumber(reaper.GetExtState('JKK_Visualizer','VerticalLayout')) or 0
local g_is_standby=false

-- LUFS auto-reset settings (right-click menu, all off by default)
local lufs_reset_threshold_enabled = reaper.GetExtState('JKK_Visualizer','LufsResetThresholdEnabled')=='1'
local lufs_reset_threshold_value = tonumber(reaper.GetExtState('JKK_Visualizer','LufsResetThresholdValue')) or -60.0
local lufs_reset_not_playing_enabled = reaper.GetExtState('JKK_Visualizer','LufsResetNotPlaying')=='1'
local lufs_reset_cursor_moved_enabled = reaper.GetExtState('JKK_Visualizer','LufsResetCursorMoved')=='1'
local lufs_reset_no_item_enabled = reaper.GetExtState('JKK_Visualizer','LufsResetNoItemAtCursor')=='1'
local last_lufs_cursor_pos = reaper.GetCursorPosition()
local lufs_was_below_threshold = false
-- When true, draw_lufs shows "- Inf" directly instead of the engine's last computed value.
-- The JSFX reset (gmem 30) only runs while audio is actually being processed (i.e. during
-- playback), so it can't make the meter go silent the instant playback stops / the item
-- disappears; this flag gives an immediate UI freeze while that reset stays primed for the
-- moment real processing resumes.
local g_lufs_force_inf = false

local symbiote_styles = {
    {id='original', label='Original'},
    {id='living_fluid', label='Living Fluid'},
}
local symbiote_style = reaper.GetExtState('JKK_Visualizer', 'SymbioteStyle')
if symbiote_style == 'ferrofluid' then reaper.SetExtState('JKK_Visualizer','SymbioteStyle','living_fluid',true) end
if symbiote_style ~= 'original' then symbiote_style = 'living_fluid' end
local LivingFluid = dofile(script_dir .. 'visualizer_livingfluid.lua')
local living = LivingFluid.new()

local function menu_items()
    local items = {
        {label='Vertical layout',checked=layout_mode==1,action=function()
            layout_mode=1-layout_mode
            reaper.SetExtState('JKK_Visualizer','VerticalLayout',tostring(layout_mode),true)
        end},
        {label='Open Visualizer Editor',action=JKK_Theme.OpenEditor},
        {label=Window.docked and 'Undock window' or 'Dock window',action=function() Window:toggle_dock() end},
        {label='Add JKK Visualizer...',action=add_monitor},
        {kind='view_size'},
        {kind='separator'},
        {kind='disabled',label='LUFS Reset Setting'},
        {label='Auto-reset: signal below threshold',checked=lufs_reset_threshold_enabled,action=function()
            lufs_reset_threshold_enabled = not lufs_reset_threshold_enabled
            reaper.SetExtState('JKK_Visualizer','LufsResetThresholdEnabled',lufs_reset_threshold_enabled and '1' or '0',true)
        end},
        {kind='slider',label='Threshold##lufs_reset_threshold',enabled=lufs_reset_threshold_enabled,
            min=-90.0,max=-20.0,format='%.0f LUFS',
            get=function() return lufs_reset_threshold_value end,
            set=function(v)
                lufs_reset_threshold_value = v
                reaper.SetExtState('JKK_Visualizer','LufsResetThresholdValue',tostring(v),true)
            end},
        {label='Auto-reset: not playing',checked=lufs_reset_not_playing_enabled,action=function()
            lufs_reset_not_playing_enabled = not lufs_reset_not_playing_enabled
            reaper.SetExtState('JKK_Visualizer','LufsResetNotPlaying',lufs_reset_not_playing_enabled and '1' or '0',true)
        end},
        {label='Auto-reset: edit cursor moved',checked=lufs_reset_cursor_moved_enabled,action=function()
            lufs_reset_cursor_moved_enabled = not lufs_reset_cursor_moved_enabled
            reaper.SetExtState('JKK_Visualizer','LufsResetCursorMoved',lufs_reset_cursor_moved_enabled and '1' or '0',true)
        end},
        {label='Auto-reset: no item under playhead',checked=lufs_reset_no_item_enabled,action=function()
            lufs_reset_no_item_enabled = not lufs_reset_no_item_enabled
            reaper.SetExtState('JKK_Visualizer','LufsResetNoItemAtCursor',lufs_reset_no_item_enabled and '1' or '0',true)
        end},
    }
    items[#items + 1] = {kind='separator'}
    items[#items + 1] = {kind='disabled',label='Symbiote style'}
    for _, style in ipairs(symbiote_styles) do
        items[#items + 1] = {label=style.label,checked=symbiote_style==style.id,action=function()
            symbiote_style=style.id
            reaper.SetExtState('JKK_Visualizer','SymbioteStyle',style.id,true)
        end}
    end
    items[#items+1]={kind='separator'}
    items[#items+1]={kind='disabled',label='Modules'}
    for id,name in ipairs({'LUFS','Gonio','Symbiote','Scope','Spectrum','Spectrogram'}) do
        local module_id=id
        items[#items+1]={label=name,checked=reaper.gmem_read(1150+id)==1,action=function()
            local active=reaper.gmem_read(1150+module_id)==1
            reaper.gmem_write(1150+module_id,active and 0 or 1)
            local values={}
            for i=1,6 do values[i]=tostring(math.floor(reaper.gmem_read(1150+i))) end
            reaper.SetExtState('JKK_Visualizer','ModuleActive',table.concat(values,','),true)
        end}
    end
    return items
end

-- Returns true if any media item in the project covers the given time position.
local function item_exists_at_position(pos)
    local cnt = reaper.CountMediaItems(0)
    for i = 0, cnt - 1 do
        local it = reaper.GetMediaItem(0, i)
        local ip = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
        local il = reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
        if pos >= ip and pos <= ip + il then return true end
    end
    return false
end

-- Polled once per tick while the window is visible.
local function check_lufs_auto_reset()
    g_lufs_force_inf = false

    -- Below-threshold: fire the engine reset once on the way down, then let it measure
    -- normally again (writing the reset every tick would never let new audio accumulate,
    -- since the just-reset value is itself still below the threshold).
    if lufs_reset_threshold_enabled then
        local mom_val = reaper.gmem_read(20)
        local below = mom_val <= lufs_reset_threshold_value
        if below and not lufs_was_below_threshold then
            reaper.gmem_write(30, 1)
        end
        lufs_was_below_threshold = below
    end

    -- Not playing: the JSFX only consumes gmem(30) while it's actually processing audio
    -- (i.e. during playback), so it can't go silent the instant playback stops. Force the
    -- displayed value to "- Inf" immediately here, and keep the reset flag primed so the
    -- engine clears itself the moment real processing resumes.
    if lufs_reset_not_playing_enabled and (reaper.GetPlayState() & 1) == 0 then
        g_lufs_force_inf = true
        reaper.gmem_write(30, 1)
    end

    -- No item under the playhead: same immediate-freeze pattern as above.
    if lufs_reset_no_item_enabled and not item_exists_at_position(reaper.GetPlayPosition()) then
        g_lufs_force_inf = true
        reaper.gmem_write(30, 1)
    end

    -- Edit cursor moved: one-shot reset on change.
    if lufs_reset_cursor_moved_enabled then
        local cur = reaper.GetCursorPosition()
        if cur ~= last_lufs_cursor_pos then
            reaper.gmem_write(30, 1)
        end
        last_lufs_cursor_pos = cur
    end
end

-- 사용자 설정 범위
local g_gain_min, g_gain_max            = 0.0,  2.0
local s_zoom_min, s_zoom_max            = 0.0,  2.5
local spec_ceil_min, spec_ceil_max      = 100,  20
local spec_floor_min, spec_floor_max    = -45, -45
local spec_offset = 0
local g_signal_attack = 0.00001
local g_signal_release = 0.00001

-- 데이터 버퍼 정보
local buf_len = 100000
local fft_size = 4096
local fft_bins = 2048
local ui_order = {1, 2, 3, 4, 6, 5}

-- Display font, LUFS value size and module size ratios (synced with the Editor via gmem/ExtState)
local g_font_name = "Arial"
local g_lufs_font_name = "Arial"
local g_lufs_val_scale = 1.0
local module_ratios = {[1]=0.10, [2]=0.12, [3]=0.12, [4]=0.12, [5]=0.39, [6]=0.15}
local default_ratios = {0.10, 0.12, 0.12, 0.12, 0.39, 0.15}

-- Drag state inside the visualizer window (border resize / module reorder)
local drag_mode = nil          -- "resize" / "arm_reorder" / "reorder"
local drag_resize_k = nil
local drag_src_k = nil
local drag_start_x, drag_start_y = 0, 0
local mouse_was_down = false
g_ui_drag = false

----------------------------------------------------------
-- UI Values Setting
----------------------------------------------------------
    -- 전체 설정
    local base_title_size = 14
    local g_font_scale = 1
    local bg_r, bg_g, bg_b, bg_a = 030/255, 030/255, 030/255, 1.0
    local line_r, line_g, line_b, line_a = 200/255, 200/255, 200/255, 0.3
    local text_r, text_g, text_b, text_a = 180/255, 180/255, 180/255, 1.0
    local midpoint = 0.5
    local steepness = 1.2

    -- Gonio Color
    local dot1_r, dot1_g, dot1_b, dot1_a = 006/255, 143/255, 195/255, 0.1
    local dot2_r, dot2_g, dot2_b, dot2_a = 006/255, 143/255, 195/255, 0.8
    local dot3_r, dot3_g, dot3_b, dot3_a = 227/255, 219/255, 142/255, 1.0
    local gr_peak, gg_peak, gb_peak = 255/255, 000/255, 000/255
        local gonio_peak_hold_time = 2.0
        local gonio_max_peak_dots = 150
        local gonio_peaks = {}
        local phase_smooth = 0

    -- Symbiote Color
    local sym1_r, sym1_g, sym1_b, sym1_a = 006/255, 143/255, 195/255, 0.1
    local sym2_r, sym2_g, sym2_b, sym2_a = 006/255, 143/255, 195/255, 0.8
    local sym3_r, sym3_g, sym3_b, sym3_a = 227/255, 219/255, 142/255, 1.0
        local sym_points = 150
        local sym_noise_speed = 5.0
        local sym_size_ratio = 0.3
        local sym_max_scale = 1.0
        local sym_layers = 25
        local sym_time_accum = 0
        local s_bass_smooth = 0
        local s_width_smooth = 0
        local sym_spikiness = 0

    -- Scope Color
    local scp1_r, scp1_g, scp1_b, scp1_a = 006/255, 143/255, 195/255, 0.1
    local scp2_r, scp2_g, scp2_b, scp2_a = 006/255, 143/255, 195/255, 0.8
    local scp3_r, scp3_g, scp3_b, scp3_a = 227/255, 219/255, 142/255, 1.0
    local scope_speed = 0.1

    -- Spectrum & Waterfall Color
    local sptr1_r, sptr1_g, sptr1_b, sptr1_a = 006/255, 143/255, 195/255, 0.1
    local sptr2_r, sptr2_g, sptr2_b, sptr2_a = 006/255, 143/255, 195/255, 0.8
    local sptr3_r, sptr3_g, sptr3_b, sptr3_a = 227/255, 219/255, 142/255, 1.0
    local peak_r, peak_g, peak_b, peak_a     = 180/255, 180/255, 180/255, 1.0
        local peak_hold_time = 0.5
        local spec_smooth_vals = {}
        local spec_peaks = {}
        local spec_peak_times = {}
        for i = 1, 4096 do
            spec_smooth_vals[i] = -144
            spec_peaks[i] = -144
            spec_peak_times[i] = 0
        end

        -- Waterfall 전용 변수
        local waterfall_canvas_id = 1
        local w_cursor_idx = 0
        local w_last_w, w_last_h = 0, 0
        local w_last_col_data = {}
        local w_scan_speed = 12

----------------------------------------------------------
-- Functions: Features (LUFS, Gonio, Symbiote, Scope, Spectrum, Waterfall)
----------------------------------------------------------
    local lufs_font_fit

    function draw_lufs(x, y, w, h)
        local mom_val = reaper.gmem_read(20)
        local short_val = reaper.gmem_read(21)
        local mom_peak = reaper.gmem_read(22)
        local short_peak = reaper.gmem_read(23)
        if g_lufs_force_inf then
            mom_val, short_val, mom_peak, short_peak = -144, -144, -144, -144
        end

        local base_label_size = 11
        local base_val_size = 24 * g_lufs_val_scale
        local base_peak_size = 13 * g_lufs_val_scale

        gfx.set(bg_r, bg_g, bg_b, bg_a)
        gfx.rect(x, y, w, h, 1)

        -- MOMENTARY / SHORT-TERM side by side as two columns
        local unit_w = w / 2
        local m_cx = x + unit_w * 0.5
        local s_cx = x + unit_w * 1.5

        local m_str = (mom_val <= -100) and "- Inf" or string.format("%.1f", mom_val)
        local s_str = (short_val <= -100) and "- Inf" or string.format("%.1f", short_val)
        local mp_str = (mom_peak <= -100) and "- Inf" or string.format("%.1f", mom_peak)
        -- an older JSFX never writes gmem[23] (stays 0) -> show "- Inf"
        local sp_str = (short_peak <= -100 or short_peak == 0) and "- Inf" or string.format("%.1f", short_peak)

        -- Labels (top)
        gfx.setfont(1, g_font_name, base_label_size * g_font_scale)
        gfx.set(text_r, text_g, text_b, text_a)
        local m_label, s_label = "MOMENTARY", "SHORT-TERM"
        local lw, label_row_height = gfx.measurestr(m_label)
        local slw = gfx.measurestr(s_label)
        local column_text_width = unit_w - 6
        if math.max(lw, slw) > column_text_width then
            m_label, s_label = "MOM", "SHORT"
            lw = gfx.measurestr(m_label)
            slw = gfx.measurestr(s_label)
        end
        local label_y = y + 6
        -- Always reserve the same vertical space for the label row, whether or not it
        -- actually gets drawn this frame: letting that toggle also resize the value
        -- text made the LUFS numbers visibly jump between two sizes whenever the
        -- panel width hovered right at the fit threshold (common on docked windows,
        -- where REAPER can report the client width off by a pixel frame to frame).
        local avail_top = label_y + label_row_height + 2
        if math.max(lw, slw) <= column_text_width then
            gfx.x, gfx.y = m_cx - lw * 0.5, label_y
            gfx.drawstr(m_label)
            gfx.x, gfx.y = s_cx - slw * 0.5, label_y
            gfx.drawstr(s_label)
        end

        -- Docked client dimensions can alternate by one pixel. Keep one fit until
        -- the geometry moves beyond that tolerance, or the font or viewport changes.
        local dpi = reaper.ImGui_GetWindowDpiScale(Window.ctx)
        local fit = lufs_font_fit
        if not fit or math.abs(fit.w - w) > 1 or math.abs(fit.h - h) > 1
            or fit.ctx ~= Window.ctx or fit.dpi ~= dpi
            or fit.label_font ~= g_font_name or fit.label_scale ~= g_font_scale
            or fit.value_font ~= g_lufs_font_name or fit.value_scale ~= g_lufs_val_scale then
            local peak_ratio = base_peak_size / base_val_size
            gfx.setfont(2, g_lufs_font_name, 32, "b")
            local numeric_width, reference_h = gfx.measurestr("-100.0")
            local inf_width = gfx.measurestr("- Inf")
            -- Leave room for the smallest client size accepted by this fit.
            local rows_h = math.max(1, y + h - 11 - avail_top)
            local val_size = math.max(1, math.min(
                rows_h * 0.43 * g_lufs_val_scale,
                32 * rows_h / ((1 + peak_ratio) * math.max(1, reference_h)),
                32 * (column_text_width - 0.5) / math.max(1, numeric_width, inf_width)))
            fit = {
                w = w, h = h, ctx = Window.ctx, dpi = dpi,
                label_font = g_font_name, label_scale = g_font_scale,
                value_font = g_lufs_font_name, value_scale = g_lufs_val_scale,
                value = val_size, peak = math.max(1, val_size * peak_ratio),
            }
            lufs_font_fit = fit
        end
        local val_size, peak_size = fit.value, fit.peak
        gfx.setfont(1, g_lufs_font_name, peak_size, "b")
        local _, peak_h = gfx.measurestr("0")
        local peak_y = y + h - 6 - peak_h
        local avail_h = peak_y - 4 - avail_top
        gfx.setfont(2, g_lufs_font_name, val_size, "b")
        local _, vh = gfx.measurestr("0")
        local val_y = avail_top + math.max(0, (avail_h - vh) * 0.5)

        gfx.set(scp2_r, scp2_g, scp2_b, scp2_a)
        local mw = gfx.measurestr(m_str)
        gfx.x, gfx.y = m_cx - mw * 0.5, val_y
        gfx.drawstr(m_str)
        local sw = gfx.measurestr(s_str)
        gfx.x, gfx.y = s_cx - sw * 0.5, val_y
        gfx.drawstr(s_str)

        -- Peak values, both columns
        gfx.setfont(1, g_lufs_font_name, peak_size, "b")
        gfx.set(scp3_r, scp3_g, scp3_b, scp3_a )
        local mpw = gfx.measurestr(mp_str)
        gfx.x, gfx.y = m_cx - mpw * 0.5, peak_y
        gfx.drawstr(mp_str)
        local spw = gfx.measurestr(sp_str)
        gfx.x, gfx.y = s_cx - spw * 0.5, peak_y
        gfx.drawstr(sp_str)

        -- Center divider
        gfx.set(line_r, line_g, line_b, line_a)
        gfx.line(x + unit_w, y + 12, x + unit_w, y + h - 12)

        if gfx.mouse_cap == 1 and not g_ui_drag then
            if gfx.mouse_x >= x and gfx.mouse_x <= x + w and
               gfx.mouse_y >= y + 24 and gfx.mouse_y <= y + h then
                reaper.gmem_write(30, 1)
                gfx.set(1, 1, 1, 0.15)
                gfx.rect(x, y, w, h, 1)
            end
        end
    end

    function draw_gonio(x, y, w, h, gain)
        local srate = reaper.gmem_read(1)
        if srate <= 0 then srate = 44100 end

        local base_trail = 2000 * (srate / 44100)
        local trail_len = math.floor(base_trail / (g_signal_release / 2))

        local is_hover = (gfx.mouse_x >= x and gfx.mouse_x <= x + w and
                          gfx.mouse_y >= y and gfx.mouse_y <= y + h)
        if is_hover then
            trail_len = trail_len * 3
        end

        local cx, cy = x + w * 0.5, y + h * 0.45
        local dim_limit = math.min(w, h)
        local guide_size = dim_limit * 0.37
        local dot_size = dim_limit * 0.25 * gain
        local now = reaper.time_precise()

        local true_zero_limit = 1.0
        local visual_limit = guide_size / (2 * dot_size)

        gfx.set(line_r, line_g, line_b, line_a * 3 / 2)
        gfx.line(cx - guide_size, cy - guide_size, cx + guide_size, cy + guide_size)
        gfx.line(cx + guide_size, cy - guide_size, cx - guide_size, cy + guide_size)

        local write_idx = reaper.gmem_read(0)

        local gonio_stride = PERF_LITE and 4 or 2
        for i = 0, trail_len, gonio_stride do
            local idx = (write_idx - i - 1) % buf_len
            local l, r = reaper.gmem_read(10000 + idx), reaper.gmem_read(110000 + idx)

            local exp = 0.8
            local l_scaled = (l >= 0 and 1 or -1) * (math.abs(l) ^ exp)
            local r_scaled = (r >= 0 and 1 or -1) * (math.abs(r) ^ exp)

            local peak_intensity = math.max(math.abs(l), math.abs(r))

            if peak_intensity >= true_zero_limit and #gonio_peaks < gonio_max_peak_dots then
                local l_p_scaled = (l >= 0 and 1 or -1) * (math.abs(l) ^ exp)
                local r_p_scaled = (r >= 0 and 1 or -1) * (math.abs(r) ^ exp)

                local cl = math.max(-visual_limit, math.min(visual_limit, l_p_scaled))
                local cr = math.max(-visual_limit, math.min(visual_limit, r_p_scaled))
                local px, py = cx + (cr - cl) * dot_size, cy - (cr + cl) * dot_size
                table.insert(gonio_peaks, {px = px, py = py, time = now})
            end

            local t = math.min(1.0, peak_intensity / visual_limit)
            local gonio_r, gonio_g, gonio_b, gonio_a

            if t < midpoint then
                local local_t = t / midpoint
                local curve = local_t ^ steepness
                gonio_r = dot1_r + (dot2_r - dot1_r) * curve
                gonio_g = dot1_g + (dot2_g - dot1_g) * curve
                gonio_b = dot1_b + (dot2_b - dot1_b) * curve
                gonio_a = dot1_a + (dot2_a - dot1_a) * curve
            else
                local local_t = (t - midpoint) / (1 - midpoint)
                local curve = local_t ^ steepness
                gonio_r = dot2_r + (dot3_r - dot2_r) * curve
                gonio_g = dot2_g + (dot3_g - dot2_g) * curve
                gonio_b = dot2_b + (dot3_b - dot2_b) * curve
                gonio_a = dot2_a + (dot3_a - dot2_a) * curve
            end

            local cl = math.max(-visual_limit, math.min(visual_limit, l_scaled))
            local cr = math.max(-visual_limit, math.min(visual_limit, r_scaled))
            local px, py = cx + (cr - cl) * dot_size, cy - (cr + cl) * dot_size

            gfx.set(gonio_r, gonio_g, gonio_b, (1 - (i / trail_len)))
            gfx.x, gfx.y = px, py
            gfx.setpixel(gonio_r, gonio_g, gonio_b)
        end

        for i = #gonio_peaks, 1, -1 do
            local p = gonio_peaks[i]
            if (now - p.time) > gonio_peak_hold_time then
                table.remove(gonio_peaks, i)
            else
                gfx.set(gr_peak, gg_peak, gb_peak, 1.0)
                gfx.rect(p.px - 1, p.py - 1, 2, 2)
            end
        end

        local idx = (write_idx - 1) % buf_len
        local l = reaper.gmem_read(10000 + idx)
        local r = reaper.gmem_read(110000 + idx)

        local dot_product = l * r
        local mag_l = l * l
        local mag_r = r * r
        local denom = math.sqrt(mag_l * mag_r)

        local current_phase = 0
        if denom > 0.000001 then current_phase = dot_product / denom end

        phase_smooth = phase_smooth + (current_phase - phase_smooth) * 0.1

        -- Phase bar: match the guide width and align to the bottom edge
        local bar_h = 4
        local bar_w = math.min(w * 0.6, guide_size * 2)
        local bar_x = x + (w - bar_w) * 0.5
        local bar_y = y + h - bar_h - 8

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.rect(bar_x, bar_y, bar_w, bar_h, 0)
        gfx.line(bar_x + bar_w * 0.5, bar_y - 2, bar_x + bar_w * 0.5, bar_y + bar_h + 2)

        local indicator_x = bar_x + (bar_w * 0.5) + (phase_smooth * (bar_w * 0.5))

        if phase_smooth >= 0 then
            gfx.set(dot2_r, dot2_g, dot2_b, 0.8)
        else
            gfx.set(1, 0, 0, 0.8)
        end

        gfx.rect(indicator_x - 1, bar_y - 2, 3, bar_h + 4, 1)

        gfx.setfont(1, g_font_name, (base_title_size - 4) * g_font_scale)
        local label_padding = 5

        local tw_minus, th_minus = gfx.measurestr("-1")
        gfx.x = bar_x - tw_minus - label_padding
        gfx.y = bar_y + (bar_h * 1) - (th_minus * 0.5)
        gfx.drawstr("-1")

        local tw_plus, th_plus = gfx.measurestr("+1")
        gfx.x = bar_x + bar_w + label_padding
        gfx.y = bar_y + (bar_h * 1) - (th_plus * 0.5)
        gfx.drawstr("+1")

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.setfont(1, g_font_name, base_title_size * g_font_scale)
        gfx.x, gfx.y = x + 5, y + 5
        gfx.drawstr("Gonio")
    end

    function draw_symbiote(x, y, w, h, gain)
        if math.min(w, h) <= 10 then return end
        local sym_points = PERF_LITE and 90 or sym_points
        local base_attack = 0.3
        local base_release = 0.3

        local sym_base_radius = math.min(w, h) * 0.45 * sym_size_ratio
        local fixed_cx, fixed_cy = x + w * 0.5, y + h * 0.5

        local time = reaper.time_precise()
        local drift_radius = 10.0
        local drift_speed = 0.7

        local drift_x = math.sin(time * drift_speed) * drift_radius
                      + math.cos(time * drift_speed * 1.3) * (drift_radius * 0.5)
        local drift_y = math.cos(time * drift_speed * 0.8) * drift_radius
                      + math.sin(time * drift_speed * 1.7) * (drift_radius * 0.5)

        local cx, cy = fixed_cx + drift_x, fixed_cy + drift_y

        local write_idx = reaper.gmem_read(0)
        local idx = (write_idx - 1) % buf_len
        local l = reaper.gmem_read(10000 + idx)
        local r = reaper.gmem_read(110000 + idx)

        local target_vol = (math.abs(l) + math.abs(r)) * 0.5 * gain
        local target_width = math.abs(l - r) * gain
        s_width_smooth = s_width_smooth + (target_width - s_width_smooth) * 0.1

        local bass_sum = 0
        for k = 2, 16 do
            bass_sum = bass_sum + reaper.gmem_read(300000 + k)
        end
        local current_bass = (bass_sum / 16) * gain * 0.032
        local size_attack = base_attack * g_signal_attack
        local size_release = base_release * g_signal_release

        local smoothing = (current_bass > s_bass_smooth) and size_attack or size_release
        s_bass_smooth = s_bass_smooth + (current_bass - s_bass_smooth) * smoothing

        local spike_raw = 0
        if current_bass > 1.7 then spike_raw = (current_bass - 0.25) * 2 end
        spike_raw = math.min(0.5, spike_raw)

        local spike_attack = size_attack * 1.5
        local spike_release = size_release * 1.0

        local spike_smoothing = (spike_raw > sym_spikiness) and spike_attack or spike_release
        sym_spikiness = sym_spikiness + (spike_raw - sym_spikiness) * math.min(1.0, spike_smoothing)

        local cur_time = reaper.time_precise()
        if not last_time then last_time = cur_time end
        local delta = cur_time - last_time
        sym_time_accum = sym_time_accum + delta * (0.3 + target_vol * 12.0)
        last_time = cur_time

        local max_allowed_r = (math.min(w, h) * 0.5) - 5
        local raw_r_dyn = sym_base_radius * (1 + s_bass_smooth * 0.5)

        local shape_points = {}
        local stretch = 1.0 + (s_width_smooth * 2.0)

        if symbiote_style == 'living_fluid' then
            LivingFluid.draw(living, gfx, fixed_cx, fixed_cy, math.min(w,h), time,
                current_bass, g_signal_attack, g_signal_release, PERF_LITE, {
                    sym1_r,sym1_g,sym1_b,sym1_a, sym2_r,sym2_g,sym2_b,sym2_a,
                    sym3_r,sym3_g,sym3_b,sym3_a})
            gfx.set(line_r, line_g, line_b, line_a)
            gfx.x, gfx.y = x+5, y+5
            gfx.drawstr("Symbiote")
            return
        end
        for i = 0, sym_points do
            local angle = (i / sym_points) * 2 * math.pi
            local n1 = math.sin(angle * 3 + sym_time_accum * sym_noise_speed)
            local n2 = math.cos(angle * 5 - sym_time_accum * (sym_noise_speed * 0.2))
            local wobble = (n1 + n2) * 0.12
            local spike = math.sin(angle * 8 + sym_time_accum) * sym_spikiness * 0.3
            local r_final = raw_r_dyn * (1 + wobble + spike)

            local dx = math.cos(angle) * r_final * stretch
            local dy = math.sin(angle) * r_final * stretch

            local abs_dx = dx + drift_x
            local abs_dy = dy + drift_y
            local dist_from_fixed = math.sqrt(abs_dx*abs_dx + abs_dy*abs_dy)

            if dist_from_fixed > max_allowed_r then
                local scale = max_allowed_r / dist_from_fixed
                local constrained_abs_dx = abs_dx * scale
                local constrained_abs_dy = abs_dy * scale
                dx = constrained_abs_dx - drift_x
                dy = constrained_abs_dy - drift_y
            end
            shape_points[i] = { dx = dx, dy = dy }
        end

        local function outline(scale)
            local previous = shape_points[0]
            for i = 1, sym_points do
                local point = shape_points[i]
                gfx.line(cx + previous.dx * scale, cy + previous.dy * scale,
                    cx + point.dx * scale, cy + point.dy * scale)
                previous = point
            end
        end

        for j = sym_layers, 1, -1 do
            local layer_t = j / sym_layers
            local cur_r, cur_g, cur_b, cur_a
            if layer_t < midpoint then
                local local_t = (layer_t / midpoint) ^ steepness
                cur_r = sym1_r + (sym2_r - sym1_r) * local_t
                cur_g = sym1_g + (sym2_g - sym1_g) * local_t
                cur_b = sym1_b + (sym2_b - sym1_b) * local_t
                cur_a = sym1_a + (sym2_a - sym1_a) * local_t
            else
                local local_t = ((layer_t - midpoint) / (1 - midpoint)) ^ steepness
                cur_r = sym2_r + (sym3_r - sym2_r) * local_t
                cur_g = sym2_g + (sym3_g - sym2_g) * local_t
                cur_b = sym2_b + (sym3_b - sym2_b) * local_t
                cur_a = sym2_a + (sym3_a - sym2_a) * local_t
            end
            gfx.set(cur_r, cur_g, cur_b, cur_a)
            local first_x, first_y, prev_x, prev_y
            for i = 0, sym_points do
                local p = shape_points[i]
                local px, py = cx + p.dx * layer_t, cy + p.dy * layer_t
                if i==0 then first_x,first_y=px,py; prev_x,prev_y=px,py else gfx.triangle(cx,cy,prev_x,prev_y,px,py); prev_x,prev_y=px,py end
            end
            gfx.triangle(cx, cy, prev_x, prev_y, first_x, first_y)
        end

        gfx.set(sym3_r, sym3_g, sym3_b, 1.0)
        outline(1)
        local pp = shape_points[0]
        for i = 1, sym_points do
            local cp = shape_points[i]
            gfx.line(cx+pp.dx, cy+pp.dy+1, cx+cp.dx, cy+cp.dy+1)
            pp = cp
        end

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.x, gfx.y = x + 5, y + 5
        gfx.drawstr("Symbiote")
    end

    local scope_snapshot, scope_hold = {}, false
    local scope_stream
    function draw_scope(x, y, w, h, zoom)
        local cy = y + h * 0.5

        local is_hover = (gfx.mouse_x >= x and gfx.mouse_x <= x + w and
                          gfx.mouse_y >= y and gfx.mouse_y <= y + h)
        local is_user_frozen = is_hover and (gfx.mouse_cap & 1 == 1) and not g_ui_drag
        local is_frozen = is_user_frozen or g_is_standby

        local srate = reaper.gmem_read(1)
        if srate <= 0 then srate = 44100 end
        local scope_speed_scaled = (is_hover and 0.3 or scope_speed) * (srate / 44100)
        local sample_count = math.max(1, math.min(buf_len, math.floor(buf_len * scope_speed_scaled)))
        local columns = math.max(1, math.floor(w))
        local samples_per_column = math.max(1, math.ceil(sample_count / columns))
        local write_idx = math.floor(reaper.gmem_read(0)) % buf_len
        local now = reaper.time_precise()
        -- Anchor each min/max bucket to the sample timeline. Rebuilding buckets
        -- from the moving left edge changes their sample membership every frame,
        -- making an existing waveform shimmer instead of simply scrolling.
        local reset = not scope_stream or scope_stream.columns ~= columns
            or scope_stream.step ~= samples_per_column or scope_stream.srate ~= srate
            or now - scope_stream.time >= buf_len / srate
        if reset then
            scope_stream = {columns=columns,step=samples_per_column,srate=srate,
                absolute=write_idx,index=write_idx,time=now,buckets={}}
            scope_stream.absolute = write_idx - math.min(buf_len, (columns + 1) * samples_per_column)
            scope_hold = false
        end
        local stream = scope_stream
        local end_sample = reset and write_idx
            or stream.absolute + (write_idx - stream.index) % buf_len
        for sample = stream.absolute, end_sample - 1 do
            local bucket_id = math.floor(sample / samples_per_column)
            local slot = bucket_id % (columns + 2)
            local bucket = stream.buckets[slot]
            local value = reaper.gmem_read(10000 + sample % buf_len)
            if not bucket or bucket.id ~= bucket_id then
                bucket = bucket or {}
                bucket.id,bucket.min,bucket.max = bucket_id,value,value
                stream.buckets[slot] = bucket
            else
                bucket.min = math.min(bucket.min, value)
                bucket.max = math.max(bucket.max, value)
            end
        end
        stream.absolute,stream.index,stream.time = end_sample,write_idx,now
        -- Only publish completed buckets; the rightmost visible column must not
        -- keep changing while its samples are still arriving. Click still freezes
        -- a copied view, independently of the live ring-buffer lifetime.
        if not is_frozen or not scope_hold then
            local last_bucket = math.floor(end_sample / samples_per_column) - 1
            for m = 0, columns - 1 do
                local id = last_bucket - columns + 1 + m
                local bucket = stream.buckets[id % (columns + 2)]
                local point = scope_snapshot[m] or {}
                point.min = bucket and bucket.id == id and bucket.min or 0
                point.max = bucket and bucket.id == id and bucket.max or 0
                scope_snapshot[m] = point
            end
        end
        scope_hold = is_frozen

        for m = 0, columns - 1 do
            local point = scope_snapshot[m]
            local max_v, min_v = point.max, point.min
            local abs_peak = math.max(math.abs(max_v), math.abs(min_v))

            local draw_max = max_v * zoom * 0.5
            local draw_min = min_v * zoom * 0.5

            local y_top = cy - (draw_max * h)
            local y_bottom = cy - (draw_min * h)

            y_top = math.max(y, math.min(y + h, y_top))
            y_bottom = math.max(y, math.min(y + h, y_bottom))

            local t = math.min(1.0, abs_peak * zoom)
            local local_t = t ^ steepness
            local scp_r, scp_g, scp_b, scp_a

            if t < midpoint then
                local local_t = t / midpoint
                local curve = local_t ^ steepness
                scp_r = scp1_r + (scp2_r - scp1_r) * curve
                scp_g = scp1_g + (scp2_g - scp1_g) * curve
                scp_b = scp1_b + (scp2_b - scp1_b) * curve
                scp_a = scp1_a + (scp2_a - scp1_a) * curve
            else
                local local_t = (t - midpoint) / (1 - midpoint)
                local curve = local_t ^ steepness
                scp_r = scp2_r + (scp3_r - scp2_r) * curve
                scp_g = scp2_g + (scp3_g - scp2_g) * curve
                scp_b = scp2_b + (scp3_b - scp2_b) * curve
                scp_a = scp2_a + (scp3_a - scp2_a) * curve
            end

            gfx.set(scp_r, scp_g, scp_b, scp_a)

            if math.abs(y_bottom - y_top) < 1 then
                gfx.rect(x + m, y_top, 1, 1)
            else
                gfx.line(x + m, y_top, x + m, y_bottom)
            end
        end

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.x, gfx.y = x + 5, y + 5
        gfx.drawstr("Scope")

        if is_user_frozen then
            gfx.set(227/255, 219/255, 142/255, 1.0)
            local fw, fh = gfx.measurestr("FREEZE")
            gfx.x, gfx.y = x + w - fw - 5, y + 5
            gfx.drawstr("FREEZE")
        end
    end

    local function freq_to_note(freq)
        if freq <= 0 then return "N/A" end
        local n = 12 * (math.log(freq / 440, 2)) + 69
        local midi_int = math.floor(n + 0.5)
        local names = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
        local note_idx = (midi_int % 12) + 1
        local octave = math.floor(midi_int / 12) - 1
        return names[note_idx] .. octave
    end

    local spectrum_columns, spectrum_srate
    function draw_spectrum(x, y, w, h, ceil, floor)
        local base_area_decay = 2.0
        local base_peak_decay = 1.0
        local area_decay_rate = base_area_decay * g_signal_release
        local peak_decay_rate = base_peak_decay * g_signal_release

        local is_hover = (gfx.mouse_x >= x and gfx.mouse_x <= x + w and
                      gfx.mouse_y >= y and gfx.mouse_y <= y + h)
        local is_user_frozen = is_hover and (gfx.mouse_cap & 1 == 1) and not g_ui_drag
        local is_frozen = is_user_frozen or g_is_standby
        if is_hover and not is_frozen then
            area_decay_rate = 1.0 * g_signal_release
        end

        local range = ceil - floor
        local srate = reaper.gmem_read(1)
        if srate == 0 then srate = 48000 end
        local now = reaper.time_precise()
        local target_max_hz = 48000
        -- Only bins 0..2047 are published by the Visualizer FX (no mirrored spectrum).
        local max_k = math.min(fft_bins - 1, target_max_hz * fft_size / srate)
        local k_max_log = math.log(max_k)

        gfx.set(line_r, line_g, line_b, line_a)

        local pox, poy = x, y + h
        -- One solid, background-composited column per screen pixel. Independent
        -- antialiased translucent triangles leave dark seams at their shared edges.
        local columns = math.max(1, math.ceil(w))
        if columns ~= spectrum_columns or srate ~= spectrum_srate then
            spec_smooth_vals, spec_peaks, spec_peak_times = {}, {}, {}
            spectrum_columns, spectrum_srate = columns, srate
        end
        for px = 0, columns - 1 do
            local k = math.exp(((px + 0.5) / columns) * k_max_log)
            local k_int = math.floor(k)
            local k_frac = k - k_int

            local k_idx = px + 1

            local mag1 = reaper.gmem_read(300000 + k_int)
            local mag2 = reaper.gmem_read(300000 + math.min(fft_bins - 1, k_int + 1))
            local mag = mag1 + (mag2 - mag1) * k_frac

            local pure_db = 20 * math.log(mag + 0.0000001, 10)
            local raw_db = pure_db - spec_offset
            if pure_db < -120 then
                raw_db = floor - 10
            end

            local db = raw_db

            local smooth_db = spec_smooth_vals[k_idx] or (floor - 10)

            if not is_frozen then
                if raw_db >= smooth_db then
                    local attack_coef = math.min(1.0, 0.8 * g_signal_attack)
                    smooth_db = smooth_db + (raw_db - smooth_db) * attack_coef
                else
                    smooth_db = smooth_db - area_decay_rate
                end
                spec_smooth_vals[k_idx] = smooth_db
            end

            local current_peak = spec_peaks[k_idx] or -144
            local last_time = spec_peak_times[k_idx] or 0

            if not is_frozen then
                if db >= current_peak then
                    spec_peaks[k_idx] = db
                    spec_peak_times[k_idx] = now
                else
                    if (now - last_time) > peak_hold_time then
                        spec_peaks[k_idx] = current_peak - peak_decay_rate
                    end
                end
            end
            local peak_db = spec_peaks[k_idx] or current_peak

            local t_raw = (smooth_db - floor) / range
            t_raw = math.max(0, math.min(1, t_raw))
            local t = t_raw ^ 1.5

            local dy = y + h - (t * h)

            local pt_raw = (peak_db - floor) / range
            local pt = math.max(0, math.min(1, pt_raw)) ^ 1.5
            local pdy = y + h - (pt * h)

            local dx = x + px
            local sptr_r, sptr_g, sptr_b, sptr_a

            if t < midpoint then
                local local_t = t / midpoint
                local curve = local_t ^ steepness
                sptr_r = sptr1_r + (sptr2_r - sptr1_r) * curve
                sptr_g = sptr1_g + (sptr2_g - sptr1_g) * curve
                sptr_b = sptr1_b + (sptr2_b - sptr1_b) * curve
                sptr_a = sptr1_a + (sptr2_a - sptr1_a) * curve
            else
                local local_t = (t - midpoint) / (1 - midpoint)
                local curve = local_t ^ steepness
                sptr_r = sptr2_r + (sptr3_r - sptr2_r) * curve
                sptr_g = sptr2_g + (sptr3_g - sptr2_g) * curve
                sptr_b = sptr2_b + (sptr3_b - sptr2_b) * curve
                sptr_a = sptr2_a + (sptr3_a - sptr2_a) * curve
            end

            gfx.set(sptr_r * sptr_a + bg_r * (1 - sptr_a),
                    sptr_g * sptr_a + bg_g * (1 - sptr_a),
                    sptr_b * sptr_a + bg_b * (1 - sptr_a), 1)
            gfx.rect(dx, dy, math.min(1, x + w - dx), y + h - dy, 1)

            gfx.set(peak_r, peak_g, peak_b, peak_a)
            if px > 0 then
                gfx.line(pox, poy, dx + 0.5, pdy)
            end

            pox, poy = dx + 0.5, pdy
        end

        gfx.set(line_r, line_g, line_b, line_a)
        local freqs = {100, 1000, 10000}
        local labels = {"100", "1k", "10k"}
        for i, freq in ipairs(freqs) do
            local k = freq * (fft_size) / srate
            if k > 0 then
                local x_norm = math.log(k) / k_max_log
                if x_norm > 0 and x_norm < 1 then
                    local gx = x + x_norm * w
                    gfx.line(gx, y, gx, y + h)
                    gfx.x, gfx.y = gx + 2, y + h - 22
                    gfx.drawstr(labels[i])
                end
            end
        end

        if gfx.mouse_x >= x and gfx.mouse_x <= x + w and gfx.mouse_y >= y and gfx.mouse_y <= y + h then
            local x_norm = (gfx.mouse_x - x) / w
            local k_val = math.exp(x_norm * k_max_log)
            local hz = k_val * srate / fft_size

            local note = freq_to_note(hz)
            local info_text = string.format("%.0f Hz (%s)", hz, note)

            gfx.setfont(1, g_font_name, (base_title_size) * g_font_scale)
            local tw, th = gfx.measurestr(info_text)
            local tx, ty = gfx.mouse_x + 10, gfx.mouse_y - 20

            if tx + tw > gfx.w then tx = gfx.mouse_x - tw - 10 end
            if ty < 0 then ty = gfx.mouse_y + 20 end

            gfx.set(bg_r, bg_g, bg_b, 0.9)
            gfx.rect(tx - 4, ty - 2, tw + 8, th + 4, 1)

            gfx.set(line_r, line_g, line_b, 0.5)
            gfx.rect(tx - 4, ty - 2, tw + 8, th + 4, 0)

            gfx.set(1, 1, 1, 1)
            gfx.x, gfx.y = tx, ty
            gfx.drawstr(info_text)

            gfx.set(line_r, line_g, line_b, 0.3)
            gfx.line(gfx.mouse_x, y, gfx.mouse_x, y + h)

            gfx.setfont(1, g_font_name, base_title_size * g_font_scale)
        end

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.x, gfx.y = x + 5, y + 5
        gfx.drawstr("Spectrum")

        if is_user_frozen then
            gfx.set(227/255, 219/255, 142/255, 1.0)
            local fw, fh = gfx.measurestr("FREEZE")
            gfx.x, gfx.y = x + w - fw - 5, y + 5
            gfx.drawstr("FREEZE")
        end
    end

    function draw_spectrogram(x, y, w, h, gain, floor_db)
        local is_hover = (gfx.mouse_x >= x and gfx.mouse_x <= x + w and
                          gfx.mouse_y >= y and gfx.mouse_y <= y + h)
        local is_user_frozen = is_hover and (gfx.mouse_cap & 1 == 1) and not g_ui_drag
        local is_frozen = is_user_frozen or g_is_standby

        local current_scan_speed = math.max(1, math.floor(w_scan_speed * 0.5 + 0.5))
        if is_hover and not is_frozen then
            current_scan_speed = math.max(1, math.floor(current_scan_speed * 0.25 + 0.5))
        end

        if w ~= w_last_w or h ~= w_last_h then
            gfx.dest = waterfall_canvas_id
            gfx.setimgdim(waterfall_canvas_id, -1, -1)
            gfx.setimgdim(waterfall_canvas_id, w, h)
            gfx.set(bg_r, bg_g, bg_b, 1)
            gfx.rect(0, 0, w, h, 1)
            w_last_w, w_last_h = w, h
            w_last_col_data = {}
            w_cursor_idx = 0
        end

        -- Match the ring to physical texels: half-pixel writes previously
        -- overwrote the same texel twice and introduced hard time bands.
        local RES_W = math.max(1, math.floor(w))
        local RES_H = math.max(1, math.floor(h))
        local block_w = w / RES_W
        local block_h = h / RES_H
        local scale_exponent = 3.0

        local srate = reaper.gmem_read(1)
        if srate <= 0 then srate = 48000 end
        local min_hz = 50
        local min_bin = min_hz * fft_size / srate
        local num_bins = fft_size / 2
        local bin_range = num_bins - min_bin

        local val_threshold = 1.0
        local val_gain = gain * 0.5
        local thresh_db = -100 + (val_threshold * 80)
        local gain_boost = val_gain * 60

        if not is_frozen then
            local col_data = {}
            for y_px = 0, RES_H - 1 do
                local norm_y = (RES_H - 1 - y_px) / RES_H
                local idx_float = min_bin + (bin_range * (norm_y ^ scale_exponent))
                local i1 = math.floor(idx_float)
                local t = idx_float - i1
                local i2 = math.min(num_bins - 1, i1 + 1)

                local p1 = reaper.gmem_read(300000 + i1)
                local p2 = reaper.gmem_read(300000 + i2)

                local raw = p1 + (p2 - p1) * t
                if raw < 1e-10 then raw = 1e-10 end
                col_data[y_px] = raw
            end

            -- Small [1 2 1]/4 blur in linear magnitude, before dB/color mapping.
            -- Edge replication preserves a constant signal and avoids dark borders.
            local blurred = {}
            for row = 0, RES_H - 1 do
                local a = col_data[math.max(0, row - 1)]
                local b = col_data[row]
                local c = col_data[math.min(RES_H - 1, row + 1)]
                blurred[row] = 20 * math.log((a + 2 * b + c) * 0.25, 10)
            end
            col_data = blurred

            if w_last_col_data[0] == nil then
                w_last_col_data = col_data
            end

            gfx.dest = waterfall_canvas_id
            for s = 0, current_scan_speed - 1 do
                local current_idx = (w_cursor_idx + s) % RES_W
                local screen_x = current_idx * block_w
                local horiz_t = (s + 1) / current_scan_speed
                horiz_t = horiz_t * horiz_t * (3 - 2 * horiz_t)

                gfx.set(bg_r, bg_g, bg_b, 1)
                gfx.rect(screen_x, 0, block_w, h, 1)

                for y_px = 0, RES_H - 1 do
                    local prev_db = w_last_col_data[y_px] or col_data[y_px]
                    local interp_db = prev_db * (1 - horiz_t) + col_data[y_px] * horiz_t

                    if interp_db > thresh_db - 6 then
                        -- Feather the noise-floor boundary instead of switching
                        -- directly from background to a quarter-strength color.
                        local fade = math.min(1, (interp_db - thresh_db + 6) / 6)
                        fade = fade * fade * (3 - 2 * fade)
                        local effective_db = math.max(0, interp_db - thresh_db) + gain_boost
                        local intensity = fade * effective_db / 60.0
                        if intensity > 0 then
                            if intensity > 1 then intensity = 1 end
                            local c_r, c_g, c_b, c_a
                            local w_sptr2_a = sptr2_a * 0.7
                            if intensity < 0.5 then
                                local t_c = intensity * 2.0
                                c_r = sptr1_r + (sptr2_r - sptr1_r) * t_c
                                c_g = sptr1_g + (sptr2_g - sptr1_g) * t_c
                                c_b = sptr1_b + (sptr2_b - sptr1_b) * t_c
                                c_a = sptr1_a + (w_sptr2_a - sptr1_a) * t_c
                            else
                                local t_c = (intensity - 0.5) * 2.0
                                c_r = sptr2_r + (sptr3_r - sptr2_r) * t_c
                                c_g = sptr2_g + (sptr3_g - sptr2_g) * t_c
                                c_b = sptr2_b + (sptr3_b - sptr2_b) * t_c
                                c_a = w_sptr2_a + (sptr3_a - w_sptr2_a) * t_c
                            end
                            gfx.set(c_r, c_g, c_b, c_a)
                            gfx.rect(screen_x, y_px * block_h, block_w, block_h, 1)
                        end
                    end
                end
            end
            w_last_col_data = col_data
        end

        gfx.dest = -1
        gfx.set(1, 1, 1, 1)

        local advance = is_frozen and 0 or current_scan_speed
        local split_x = ((w_cursor_idx + advance) % RES_W) * block_w

        gfx.blit(waterfall_canvas_id, 1, 0, split_x, 0, w - split_x, h, x, y, w - split_x, h)
        gfx.blit(waterfall_canvas_id, 1, 0, 0, 0, split_x, h, x + w - split_x, y, split_x, h)

        local function draw_freq_line(hz_val, label_text)
            local target_bin = hz_val * fft_size / srate
            if target_bin < min_bin then return end
            local norm_y = ((target_bin - min_bin) / bin_range) ^ (1 / scale_exponent)
            local line_y = y + (1 - norm_y) * h

            gfx.set(line_r, line_g, line_b, line_a / 2)
            gfx.line(x, line_y, x + w, line_y)

            gfx.set(text_r, text_g, text_b, text_a / 3)
            gfx.x = x + 5; gfx.y = line_y - 12
            gfx.drawstr(label_text)
        end

        draw_freq_line(10000, "10k")
        draw_freq_line(1000, "1k")
        draw_freq_line(100, "100")

        if is_hover then
            local norm_y = 1 - ((gfx.mouse_y - y) / h)
            local idx_float = min_bin + (bin_range * (norm_y ^ scale_exponent))
            local hz = idx_float * srate / fft_size
            local note = freq_to_note(hz)
            local info_text = string.format("%.0f Hz (%s)", hz, note)

            gfx.setfont(1, g_font_name, base_title_size * g_font_scale)
            local tw, th = gfx.measurestr(info_text)
            local tx, ty = gfx.mouse_x + 10, gfx.mouse_y - 20
            if tx + tw > gfx.w then tx = gfx.mouse_x - tw - 10 end
            if ty < 0 then ty = gfx.mouse_y + 20 end

            gfx.set(bg_r, bg_g, bg_b, 0.9)
            gfx.rect(tx - 4, ty - 2, tw + 8, th + 4, 1)
            gfx.set(line_r, line_g, line_b, 0.5)
            gfx.rect(tx - 4, ty - 2, tw + 8, th + 4, 0)

            gfx.set(text_r, text_g, text_b, text_a)
            gfx.x, gfx.y = tx, ty
            gfx.drawstr(info_text)

            gfx.set(line_r, line_g, line_b, 0.3)
            gfx.line(x, gfx.mouse_y, x + w, gfx.mouse_y)
        end

        gfx.set(line_r, line_g, line_b, line_a)
        gfx.x, gfx.y = x + 5, y + 5
        gfx.drawstr("Spectrogram")

        if is_user_frozen then
            gfx.set(227/255, 219/255, 142/255, 1.0)
            local fw, fh = gfx.measurestr("FREEZE")
            gfx.x, gfx.y = x + w - fw - 5, y + 5
            gfx.drawstr("FREEZE")
        elseif not is_frozen then
            w_cursor_idx = (w_cursor_idx + current_scan_speed) % RES_W
        end
    end

----------------------------------------------------------
-- Functions: Color Setting
----------------------------------------------------------
    local MEM_BG    = 1000
    local MEM_LINE  = 1010
    local MEM_TEXT  = 1020
    local MEM_ZERO  = 1030
    local MEM_MID   = 1040
    local MEM_PEAK  = 1050

    local standby_frames, standby_sig = 0, nil

    function update_settings_from_gmem()
        if JKK_Theme.SyncVisualizer() then
            standby_frames=0; w_last_w=0; Window.dirty=true
        end
            local att = reaper.gmem_read(4)
            local rel = reaper.gmem_read(5)
            if att > 0 then g_signal_attack = att else g_signal_attack = 1.0 end
            if rel > 0 then g_signal_release = rel else g_signal_release = 1.0 end

            local lufs_scale = reaper.gmem_read(1301)
            g_lufs_val_scale = (lufs_scale > 0) and lufs_scale or 1.0
            for i = 1, 6 do
                local rv = reaper.gmem_read(1200 + i)
                if rv > 0.001 then module_ratios[i] = rv end
            end
            local config = JKK_Theme.GetConfig()
            g_font_name = config.font_base_family
            g_lufs_font_name = config.font_heading_family

        if reaper.gmem_read(1100) > 0 then
            reaper.gmem_write(1100, 0)
        end

            bg_r = reaper.gmem_read(1000); bg_g = reaper.gmem_read(1001); bg_b = reaper.gmem_read(1002); bg_a = reaper.gmem_read(1003)
            line_r = reaper.gmem_read(1010); line_g = reaper.gmem_read(1011); line_b = reaper.gmem_read(1012); line_a = reaper.gmem_read(1013)
            text_r = reaper.gmem_read(1020); text_g = reaper.gmem_read(1021); text_b = reaper.gmem_read(1022); text_a = reaper.gmem_read(1023)

            local c1_r = reaper.gmem_read(1030); local c1_g = reaper.gmem_read(1031); local c1_b = reaper.gmem_read(1032); local c1_a = reaper.gmem_read(1033)
            local c2_r = reaper.gmem_read(1040); local c2_g = reaper.gmem_read(1041); local c2_b = reaper.gmem_read(1042); local c2_a = reaper.gmem_read(1043)
            local c3_r = reaper.gmem_read(1050); local c3_g = reaper.gmem_read(1051); local c3_b = reaper.gmem_read(1052); local c3_a = reaper.gmem_read(1053)
            local c4_r = reaper.gmem_read(1060); local c4_g = reaper.gmem_read(1061); local c4_b = reaper.gmem_read(1062); local c4_a = reaper.gmem_read(1063)

            dot1_r, dot1_g, dot1_b, dot1_a = c1_r, c1_g, c1_b, c1_a
            dot2_r, dot2_g, dot2_b, dot2_a = c2_r, c2_g, c2_b, c2_a
            dot3_r, dot3_g, dot3_b, dot3_a = c3_r, c3_g, c3_b, c3_a
            gr_peak, gg_peak, gb_peak      = c3_r, c3_g, c3_b

            sym1_r, sym1_g, sym1_b, sym1_a = c1_r, c1_g, c1_b, c1_a
            sym2_r, sym2_g, sym2_b, sym2_a = c2_r, c2_g, c2_b, c2_a
            sym3_r, sym3_g, sym3_b, sym3_a = c3_r, c3_g, c3_b, c3_a

            scp1_r, scp1_g, scp1_b, scp1_a = c1_r, c1_g, c1_b, c1_a
            scp2_r, scp2_g, scp2_b, scp2_a = c2_r, c2_g, c2_b, c2_a
            scp3_r, scp3_g, scp3_b, scp3_a = c3_r, c3_g, c3_b, c3_a

            sptr1_r, sptr1_g, sptr1_b, sptr1_a = c1_r, c1_g, c1_b, c1_a
            sptr2_r, sptr2_g, sptr2_b, sptr2_a = c2_r, c2_g, c2_b, c2_a
            sptr3_r, sptr3_g, sptr3_b, sptr3_a = c3_r, c3_g, c3_b, c3_a
            peak_r, peak_g, peak_b, peak_a = c4_r, c4_g, c4_b, c4_a

            for i=1, 6 do
                local order_val = reaper.gmem_read(1100 + i)
                if order_val > 0 then ui_order[i] = order_val end
            end

            local scale_val = reaper.gmem_read(1300)
            if scale_val > 0 then
                g_font_scale = scale_val
            else
                g_font_scale = 1.0
            end
    end

    local function read_number(key, low, high)
        local value = tonumber(reaper.GetExtState(SECTION, key))
        if value and value >= low and value <= high then return value end
    end

    local function read_list(key)
        local values = {}
        for value in (reaper.GetExtState(SECTION, key) .. ','):gmatch('(.-),') do
            values[#values + 1] = value
            if #values == 6 then break end
        end
        return values
    end

    local order, active, ratios = read_list('ModuleOrder'), read_list('ModuleActive'), read_list('ModuleRatios')
    local seen, valid_order = {}, {}
    for _, value in ipairs(order) do
        local id = math.tointeger(tonumber(value) or 0)
        if id and id >= 1 and id <= 6 and not seen[id] then
            seen[id] = true
            valid_order[#valid_order + 1] = id
        end
    end
    for id = 1, 6 do
        if not seen[id] then valid_order[#valid_order + 1] = id end
        local ratio = tonumber(ratios[id])
        reaper.gmem_write(1200 + id, ratio and ratio > 0.001 and ratio < math.huge and ratio or default_ratios[id])
        reaper.gmem_write(1150 + id, active[id] == '0' and 0 or 1)
    end
    for index, id in ipairs(valid_order) do reaper.gmem_write(1100 + index, id) end
    for _, slot in ipairs({2,6,7,8,9}) do
        reaper.gmem_write(slot, read_number('Gain_' .. slot, 0, 1) or 0.5)
    end
    for slot, key in pairs({[4]='Attack', [5]='Release'}) do
        local value = read_number(key, 0.1, 1) or read_number('MEM_' .. slot, 0.1, 1) or 1
        reaper.gmem_write(slot, value)
    end
    reaper.gmem_write(3, 0.25)
    Monitor.load_gains(reaper.EnumProjects(-1))

----------------------------------------------------------
-- UI Loops
----------------------------------------------------------
    local last_signal_time = reaper.time_precise()
    g_is_standby = false
    -- Redraw rate: ExtState TargetFps (effective fps, default 30 = every tick). defer() runs at ~30 Hz,
    -- so we render once every N ticks (30->1, 15->2, 10->3). The ExtState is re-read about every 2 s.
    local function read_render_every()
        local fps = tonumber(reaper.GetExtState("JKK_Visualizer", "TargetFps")) or 30
        local n = math.floor(30 / fps + 0.5)
        if n < 1 then n = 1 elseif n > 6 then n = 6 end
        return n
    end
    local render_every = read_render_every()
    local tick_count = 0

    local run
    local function draw_cycle()
        reaper.gmem_attach('JKK_Visualizer_Mem')
        local request = tonumber(reaper.GetExtState(SECTION, 'StandaloneOpenEditorUntil'))
        if request then
            reaper.DeleteExtState(SECTION, 'StandaloneOpenEditorUntil', false)
            if request >= reaper.time_precise() then JKK_Theme.OpenEditor() end
        end
        JKK_Theme.DrawEditor()
        update_settings_from_gmem()
        local visible=Window:begin()
        if not visible then
            Window:finish(menu_items())
            if Window.open then reaper.defer(run) end
            return
        end
        tick_count=tick_count+1
        check_lufs_auto_reset()
        if tick_count%60==0 then render_every=read_render_every();read_perf_lite() end
        if tick_count%render_every~=0 and not Window.redraw and gfx.count>0 then
            gfx.replay();Window:finish(menu_items())
            if Window.open then reaper.defer(run) end
            return
        end
        local wheel_val = gfx.mouse_wheel
        gfx.mouse_wheel = 0

        local reset_gain = gfx.middle_clicked
        if (wheel_val ~= 0 or reset_gain) and gfx.mouse_y >= 0 and gfx.mouse_y < 30
            and gfx.mouse_x >= 0 and gfx.mouse_x <= gfx.w then
            local sensitivity = 0.02
            local change = (wheel_val / 120) * sensitivity
            if math.abs(change) < 0.01 then change = (wheel_val > 0) and 0.02 or -0.02 end

            local target_gmems = {2, 6, 7, 8, 9}
            for _, mem in ipairs(target_gmems) do
                local current_gain = reaper.gmem_read(mem)
                current_gain = math.max(0.0, math.min(1.0, current_gain + change))
                current_gain = reset_gain and 0.5 or current_gain
                reaper.gmem_write(mem, current_gain)
                reaper.SetExtState(SECTION,"Gain_"..mem,tostring(current_gain),true)
            end
        end

        local current_time = reaper.time_precise()
        local mom_val = reaper.gmem_read(20)
        local is_mouse_in = (gfx.mouse_x >= 0 and gfx.mouse_x <= gfx.w and gfx.mouse_y >= 0 and gfx.mouse_y <= gfx.h)

        if mom_val > -100 or is_mouse_in then
            last_signal_time = current_time
        end

        g_is_standby = (current_time - last_signal_time) > 2.0

        -- While in standby keep the last frame and skip drawing (resumes on window size/dock change or mouse activity)
        local wnd_sig = gfx.w * 7919 + gfx.h * 31 + (Window.docked and 1 or 0)
        local fluid_visible = symbiote_style == 'living_fluid' and reaper.gmem_read(1153) == 1
        if PERF_LITE and g_is_standby and (not fluid_visible or current_time - (living.last_update or 0) < 0.09)
           and standby_frames >= 2 and wnd_sig == standby_sig
           and not Window.redraw and not is_mouse_in and gfx.mouse_cap == 0 and drag_mode == nil then
            gfx.replay();Window:finish(menu_items())
            if Window.open then reaper.defer(run) end
            return
        end
        if g_is_standby then standby_frames = standby_frames + 1 else standby_frames = 0 end
        standby_sig = wnd_sig

        gfx.begin_frame()
        gfx.set(bg_r, bg_g, bg_b, bg_a)
        gfx.rect(0, 0, gfx.w, gfx.h)

        local content=Window:draw(JKK_Theme)
        local title_height=content.y
        local content_height=content.h

        local vert = (layout_mode == 1)
        local BORDER_HIT = 5   -- hit width for border drag (px)
        local HEADER_H = 24    -- header height that starts a reorder drag (px)
        local MIN_PX = 40      -- minimum module size (px)

        -- Layout: compute every module rectangle before drawing
        local function compute_layout()
            local total_ratio = 0
            local active_count = 0
            for i = 1, 6 do
                local mod_id = ui_order[i]
                if reaper.gmem_read(1150 + mod_id) == 1 then
                    total_ratio = total_ratio + module_ratios[mod_id]
                    active_count = active_count + 1
                end
            end
            if total_ratio == 0 then total_ratio = 1 end

            local rects = {}
            local cur = 0
            local drawn = 0
            for i = 1, 6 do
                local mod_id = ui_order[i]
                if reaper.gmem_read(1150 + mod_id) == 1 then
                    drawn = drawn + 1
                    local ratio = module_ratios[mod_id] / total_ratio
                    local x, y, w, h
                    if vert then
                        x, y, w = content.x, cur + title_height, content.w
                        h = math.floor(content_height * ratio)
                        if drawn == active_count then h = content_height - cur end
                        cur = cur + h
                    else
                        x, y, h = content.x + cur, title_height, content_height
                        w = math.floor(content.w * ratio)
                        if drawn == active_count then w = content.w - cur end
                        cur = cur + w
                    end
                    rects[drawn] = {order_pos = i, mod_id = mod_id, x = x, y = y, w = w, h = h}
                end
            end
            return rects
        end

        local rects = compute_layout()

        local mx, my = gfx.mouse_x, gfx.mouse_y
        local mouse_down = (gfx.mouse_cap & 1) == 1
        local in_window = (mx >= content.x and mx <= content.x+content.w and my >= content.y and my <= content.y+content.h)

        -- Hover test for borders / headers (borders take priority)
        local hover_border = nil
        local hover_header = nil
        if in_window then
            for k = 1, #rects - 1 do
                local bpos = vert and rects[k+1].y or rects[k+1].x
                local mpos = vert and my or mx
                if math.abs(mpos - bpos) <= BORDER_HIT then
                    hover_border = k
                    break
                end
            end
            if not hover_border then
                for k = 1, #rects do
                    local r = rects[k]
                    if mx >= r.x and mx < r.x + r.w and my >= r.y and my < r.y + HEADER_H then
                        hover_header = k
                        break
                    end
                end
            end
        end

        -- Drag state transitions
        if mouse_down and not mouse_was_down then
            if hover_border then
                drag_mode = "resize"
                drag_resize_k = hover_border
            elseif hover_header then
                drag_mode = "arm_reorder"
                drag_src_k = hover_header
                drag_start_x, drag_start_y = mx, my
            end
        elseif mouse_down and drag_mode == "arm_reorder" then
            if math.abs(mx - drag_start_x) + math.abs(my - drag_start_y) > 6 then
                drag_mode = "reorder"
            end
        end

        -- Resizing: redistribute the ratio between the two adjacent modules
        if drag_mode == "resize" and mouse_down then
            local k = drag_resize_k
            local r1, r2 = rects[k], rects[k+1]
            if r1 and r2 then
                local span = vert and (r1.h + r2.h) or (r1.w + r2.w)
                if span > MIN_PX * 2 then
                    local origin = vert and r1.y or r1.x
                    local mpos = vert and my or mx
                    local new1 = math.max(MIN_PX, math.min(span - MIN_PX, mpos - origin))
                    local combined = module_ratios[r1.mod_id] + module_ratios[r2.mod_id]
                    module_ratios[r1.mod_id] = combined * (new1 / span)
                    module_ratios[r2.mod_id] = combined - module_ratios[r1.mod_id]
                    reaper.gmem_write(1200 + r1.mod_id, module_ratios[r1.mod_id])
                    reaper.gmem_write(1200 + r2.mod_id, module_ratios[r2.mod_id])
                    rects = compute_layout()
                end
            end
        end

        -- Button released: commit the reorder / save the ratios
        if not mouse_down and mouse_was_down then
            if drag_mode == "reorder" then
                local target_k = nil
                for k = 1, #rects do
                    local r = rects[k]
                    if mx >= r.x and mx < r.x + r.w and my >= r.y and my < r.y + r.h then
                        target_k = k
                        break
                    end
                end
                if target_k and drag_src_k and target_k ~= drag_src_k and rects[drag_src_k] then
                    local item = table.remove(ui_order, rects[drag_src_k].order_pos)
                    table.insert(ui_order, rects[target_k].order_pos, item)
                    for k = 1, 6 do reaper.gmem_write(1100 + k, ui_order[k]) end
                    reaper.SetExtState("JKK_Visualizer", "ModuleOrder", table.concat(ui_order, ","), true)
                    rects = compute_layout()
                end
            elseif drag_mode == "resize" then
                local t = {}
                for i = 1, 6 do t[i] = string.format("%.4f", module_ratios[i]) end
                reaper.SetExtState("JKK_Visualizer", "ModuleRatios", table.concat(t, ","), true)
            end
            drag_mode = nil
        end
        mouse_was_down = mouse_down
        g_ui_drag = (drag_mode ~= nil)

        -- Draw the modules
        local s2 = reaper.gmem_read(3)

        for k = 1, #rects do
            local r = rects[k]
            local mod_id, x, y, w, h = r.mod_id, r.x, r.y, r.w, r.h

            if (wheel_val ~= 0 or reset_gain) and my >= y + 30 and mx >= x and mx <= x + w and my <= y + h then
                local target_gmem = nil
                if mod_id == 2 then target_gmem = 2
                elseif mod_id == 3 then target_gmem = 6
                elseif mod_id == 4 then target_gmem = 7
                elseif mod_id == 5 then target_gmem = 8
                elseif mod_id == 6 then target_gmem = 9
                end

                if target_gmem then
                    local current_gain = reaper.gmem_read(target_gmem)
                    local sensitivity = 0.02
                    local change = (wheel_val / 120) * sensitivity
                    if math.abs(change) < 0.01 then change = (wheel_val > 0) and 0.02 or -0.02 end

                    current_gain = math.max(0.0, math.min(1.0, current_gain + change))
                    current_gain = reset_gain and 0.5 or current_gain
                    reaper.gmem_write(target_gmem, current_gain)
                    reaper.SetExtState(SECTION,"Gain_"..target_gmem,tostring(current_gain),true)
                end
            end

            local mod_raw_gain = 0.5
            if mod_id == 2 then mod_raw_gain = reaper.gmem_read(2)
            elseif mod_id == 3 then mod_raw_gain = reaper.gmem_read(6)
            elseif mod_id == 4 then mod_raw_gain = reaper.gmem_read(7)
            elseif mod_id == 5 then mod_raw_gain = reaper.gmem_read(8)
            elseif mod_id == 6 then mod_raw_gain = reaper.gmem_read(9)
            end

            local specific_gain = g_gain_min + (g_gain_max - g_gain_min) * mod_raw_gain
            local specific_zoom = s_zoom_min + (s_zoom_max - s_zoom_min) * mod_raw_gain
            local specific_ceil = spec_ceil_min + (spec_ceil_max - spec_ceil_min) * mod_raw_gain
            local floor = spec_floor_min + (spec_floor_max - spec_floor_min) * s2

            if w >= 1 and h >= 1 then
                gfx.setfont(1, g_font_name, base_title_size * g_font_scale)
                if mod_id == 1 then draw_lufs(x, y, w, h)
                elseif mod_id == 2 then draw_gonio(x, y, w, h, specific_gain)
                elseif mod_id == 3 then draw_symbiote(x, y, w, h, specific_gain)
                elseif mod_id == 4 then draw_scope(x, y, w, h, specific_zoom)
                elseif mod_id == 5 then draw_spectrum(x, y, w, h, specific_ceil, floor)
                elseif mod_id == 6 then draw_spectrogram(x, y, w, h, mod_raw_gain, floor)
                end
            end

            if k > 1 then
                gfx.set(line_r, line_g, line_b, line_a)
                if vert then
                    gfx.line(0, y, gfx.w, y)
                else
                    gfx.line(x, 0, x, gfx.h)
                end
            end
        end

        -- Drag overlays
        if drag_mode == "reorder" then
            gfx.setcursor(32646, "")
            for k = 1, #rects do
                local r = rects[k]
                if k ~= drag_src_k and mx >= r.x and mx < r.x + r.w and my >= r.y and my < r.y + r.h then
                    gfx.set(1, 1, 1, 0.08)
                    gfx.rect(r.x, r.y, r.w, r.h, 1)
                    gfx.set(1, 1, 1, 0.5)
                    gfx.rect(r.x, r.y, r.w - 1, r.h - 1, 0)
                end
            end
            local sr = rects[drag_src_k]
            if sr then
                gfx.set(0, 0, 0, 0.35)
                gfx.rect(sr.x, sr.y, sr.w, sr.h, 1)
                local module_names = {"LUFS", "Gonio", "Symbiote", "Scope", "Spectrum", "Spectrogram"}
                local label = module_names[sr.mod_id] or "?"
                gfx.setfont(1, g_font_name, base_title_size * g_font_scale)
                local tw, th = gfx.measurestr(label)
                local bx, by = mx + 12, my - th - 12
                gfx.set(bg_r, bg_g, bg_b, 0.9)
                gfx.rect(bx - 6, by - 4, tw + 12, th + 8, 1)
                gfx.set(1, 1, 1, 0.9)
                gfx.rect(bx - 6, by - 4, tw + 12, th + 8, 0)
                gfx.x, gfx.y = bx, by
                gfx.drawstr(label)
            end
        elseif hover_border or drag_mode == "resize" then
            gfx.setcursor(vert and 32645 or 32644, "")
            local k = (drag_mode == "resize") and drag_resize_k or hover_border
            local r2 = rects[k + 1]
            if r2 then
                gfx.set(1, 1, 1, 0.25)
                if vert then
                    gfx.rect(content.x, r2.y - 1, content.w, 3, 1)
                else
                    gfx.rect(r2.x - 1, content.y, 3, content.h, 1)
                end
            end
        elseif hover_header then
            gfx.setcursor(32646, "")
            local r = rects[hover_header]
            gfx.set(1, 1, 1, 0.06)
            gfx.rect(r.x, r.y, r.w, HEADER_H, 1)
        end

        Window:finish(menu_items())
        if Window.open then reaper.defer(run) end
    end

    run=draw_cycle

    local function exit_cleanup()
        JKK_Theme.CloseEditor()
        reaper.SetExtState("JKK_Visualizer", "VerticalLayout", tostring(layout_mode), true)
    end

reaper.atexit(exit_cleanup)
reaper.defer(run)
