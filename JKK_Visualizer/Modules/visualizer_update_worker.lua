-- @noindex
local dir = debug.getinfo(1, 'S').source:sub(2):match('^(.+[/\\])') or ''
dofile(dir .. 'visualizer_update.lua').run_worker()
