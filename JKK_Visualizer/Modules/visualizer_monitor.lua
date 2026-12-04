-- @noindex
local r = reaper
local M = {}
local monitoring = 0x1000000
local relative_path = 'JKK_Visualizer/JKK_Visualizer/JKK_Visualizer.jsfx'
local gains = {2, 7, 6, 8, 3}

local function find(track, count, flags)
    for i = 0, count - 1 do
        local index = i | flags
        local ok, identifier = r.TrackFX_GetNamedConfigParm(track, index, 'fx_ident')
        if ok and identifier:lower():gsub('\\', '/'):match('jkk_visualizer%.jsfx$') then
            return index
        end
    end
end

local function find_instance(track)
    local index = find(track, r.TrackFX_GetRecCount(track), monitoring)
    if index then return index, 'Monitoring FX' end
    return find(track, r.TrackFX_GetCount(track), 0), 'Master Track FX'
end

local function active(track, index)
    return r.TrackFX_GetEnabled(track, index) and not r.TrackFX_GetOffline(track, index)
end

function M.load_gains(project)
    local track = r.GetMasterTrack(project)
    local index = find_instance(track)
    if not index or not active(track, index) then return end
    for slider, slot in ipairs(gains) do
        r.gmem_write(slot, r.TrackFX_GetParamNormalized(track, index, slider - 1))
    end
end

function M.ensure(project, add)
    local track = r.GetMasterTrack(project)
    local index, chain = find_instance(track)
    if index then
        if not active(track, index) then
            return nil, 'Enable JKK_Visualizer and bring it online in ' .. chain .. '.'
        end
        if chain == 'Master Track FX' then
            return true, 'JKK_Visualizer is already on the Master Track. To use it in Monitoring FX, remove that instance manually first.'
        end
        return true
    end
    if not add then return nil, 'Add JKK Visualizer from the Visualizer context menu.' end
    local installed = r.GetResourcePath() .. '/Effects/' .. relative_path
    if not r.file_exists(installed) then
        return nil, 'Copy the package Effects folder into the REAPER resource path, then restart REAPER.\n\nExpected file:\n' .. installed
    end
    local settings = {}
    for _, slot in ipairs(gains) do settings[slot] = r.gmem_read(slot) end
    local fx = r.TrackFX_AddByName(track, 'JS: ' .. relative_path, true, 1)
    if fx < 0 then
        return nil, 'Restart REAPER and look for JS: JKK_Visualizer in the Monitoring FX browser.'
    end
    fx = fx | monitoring
    for slider, slot in ipairs(gains) do
        r.TrackFX_SetParamNormalized(track, fx, slider - 1, settings[slot])
    end
    for _, slot in ipairs(gains) do r.gmem_write(slot, settings[slot]) end
    return true
end

return M
