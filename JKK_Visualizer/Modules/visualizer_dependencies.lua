-- @noindex
local r = reaper
local M = {}

function M.ready()
    local required = {
        'GetVersion', 'CreateContext', 'ValidatePtr', 'CreateFont',
        'CreateImage', 'CreateImageFromSize', 'Image_SetPixels_Array', 'Attach',
        'DrawList_AddImage', 'SetNextWindowDockID', 'GetWindowDockID', 'IsWindowDocked',
    }
    local available = r.set_action_options ~= nil
    for _, name in ipairs(required) do
        available = available and type(r['ImGui_' .. name]) == 'function'
    end
    if available then
        local _, _, version = r.ImGui_GetVersion()
        local major, minor = (version or ''):match('^(%d+)%.(%d+)')
        if major and (tonumber(major) > 0 or tonumber(minor) >= 10) then return true end
    end
    local message = 'JKK Visualizer needs ReaImGui 0.10 or newer and a current REAPER build. Install or update ReaImGui from ReaPack → Browse packages, then restart REAPER.'
    if r.ReaPack_BrowsePackages then
        if r.ShowMessageBox(message .. '\n\nOpen the package browser?', 'JKK Visualizer', 4) == 6 then
            r.ReaPack_BrowsePackages('ReaImGui')
        end
    else
        r.ShowMessageBox(message .. '\n\nhttps://reapack.com/ or https://codeberg.org/cfillion/reaimgui/releases', 'JKK Visualizer', 0)
    end
    return false
end

return M
