-- @title JKK_Visualizer Editor
-- @author Junki Kim
-- @version 2.0.0
-- @changelog
--   Open or focus the built-in editor in JKK_Visualizer Standalone 2.x.
-- @about
--   Opens the built-in editor in the Standalone 2.0 Visualizer.
local r = reaper
local section = 'JKK_Visualizer'
local _, own_path = r.get_action_context()
local dir = own_path:match('^(.*[/\\])') or ''
local main_path = dir .. 'JKK_Visualizer.lua'
local request_key = 'StandaloneOpenEditorUntil'

local function tell(message)
    r.ShowMessageBox(message, 'JKK Visualizer Editor', 0)
end

local main = io.open(main_path, 'rb')
if not main then
    tell('Install JKK_Visualizer.lua beside this Editor action.')
    return
end
local header = main:read(2048) or ''
main:close()
if not header:match('@version%s+2%.') then
    tell('This Editor action requires JKK Visualizer Standalone 2.x.')
    return
end
local running = r.GetExtState(section, 'StandaloneRunning') == '2'
local expiry = tonumber(r.GetExtState(section, request_key))
if not running and expiry and expiry > r.time_precise() then return end
if not dofile(dir .. 'Modules/visualizer_dependencies.lua').ready() then return end

if not running then
    -- Resolve the sibling Main action by path without committing an action-list write.
    local command = r.AddRemoveReaScript(true, 0, main_path, false)
    if not command or command <= 0 then
        tell('Load JKK_Visualizer.lua in the Main Action List first.')
        return
    end
    local deadline = r.time_precise() + 3
    r.SetExtState(section, request_key, tostring(deadline), false)
    r.Main_OnCommand(command, 0)
    local function wait_for_main()
        if r.GetExtState(section, request_key) == '' then return end
        if r.time_precise() < deadline then r.defer(wait_for_main); return end
        if tonumber(r.GetExtState(section, request_key)) == deadline then
            r.DeleteExtState(section, request_key, false)
            tell('Visualizer did not open. Run its Main action to check the installation.')
        end
    end
    r.defer(wait_for_main)
else
    r.SetExtState(section, request_key, tostring(r.time_precise() + 3), false)
end
