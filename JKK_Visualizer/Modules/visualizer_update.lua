-- @noindex
local M = {}
local r = reaper
local dir = debug.getinfo(1, 'S').source:sub(2):match('^(.+[/\\])') or ''
local section = 'JKK_Visualizer_Update'
local changelog_section = section .. '_Changelog'
local repository = 'JKK_Visualizer'
local index_url = 'https://raw.githubusercontent.com/junkikim-sound/JKK_Visualizer/master/index.xml'
local max_bytes = 4 * 1024 * 1024
local watches = {}

function M.mode()
    return r.GetExtState(section, 'mode') == 'off' and 'off' or 'dot'
end

local function version_parts(version)
    if not version:match('^%d[%d.]*$') or version:sub(-1) == '.' or version:find('..', 1, true) then return end
    local parts = {}
    for part in version:gmatch('%d+') do
        parts[#parts + 1] = part:gsub('^0+', '')
    end
    return parts
end

local function is_newer(a, b)
    for i = 1, math.max(#a, #b) do
        local left, right = a[i] or '', b[i] or ''
        if #left ~= #right then return #left > #right end
        if left ~= right then return left > right end
    end
    return false
end

local function platform_matches(platform, host)
    if not platform or platform == 'all' then return true end
    if platform == host then return true end
    if platform == 'win' then return host:match('^win') ~= nil end
    if platform == 'darwin' then return host:match('^darwin') ~= nil end
    if platform == 'linux' then return host:match('^linux') ~= nil end
    return false
end

local entities = {amp = '&', quot = '"', apos = "'", lt = '<', gt = '>'}
local function decode(value)
    local parts, pos = {}, 1
    while true do
        local amp = value:find('&', pos, true)
        if not amp then
            parts[#parts + 1] = value:sub(pos)
            return table.concat(parts)
        end
        local last = value:find(';', amp + 1, true)
        if not last then return nil end
        local entity = value:sub(amp + 1, last - 1)
        local character = entities[entity]
        if not character then
            local decimal = entity:match('^#(%d+)$')
            local hex = entity:match('^#x(%x+)$')
            local code = decimal and tonumber(decimal, 10) or hex and tonumber(hex, 16)
            if not code or code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF)
                or (code < 32 and code ~= 9 and code ~= 10 and code ~= 13) then return nil end
            character = utf8.char(code)
        end
        parts[#parts + 1] = value:sub(pos, amp - 1) .. character
        pos = last + 1
    end
end

local function attributes(xml, pos)
    local values = {}
    while true do
        local _, last, attributes_end = xml:find('^%s*(/?>)', pos)
        if last then return values, last + 1, attributes_end == '/>' end
        local _, close, key, quote = xml:find('^%s+([%w_.:-]+)%s*=%s*(["\'])', pos)
        if not close or values[key] then return nil end
        local quote_end = xml:find(quote, close + 1, true)
        if not quote_end then return nil end
        local value = xml:sub(close + 1, quote_end - 1)
        if value:find('<', 1, true) then return nil end
        values[key] = decode(value)
        if not values[key] then return nil end
        pos = quote_end + 1
    end
end

local function tooltip_changelog(chunks)
    local text = table.concat(chunks):gsub('\r\n', '\n'):gsub('\r', '\n')
    local result = text:match('^%s*(.-)%s*$')
    if result ~= '' then return result end
end

-- Read the repository's XML structure without loading a platform-specific XML library.
-- Reject a partial or malformed tree before exposing any version to the UI.
function M.parse_index(xml, host)
    if type(xml) ~= 'string' or #xml > max_bytes or not utf8.len(xml)
        or xml:find('[%z\1-\8\11\12\14-\31]') then return nil end
    local stack, versions, changelogs, latest_parts, seen = {}, {}, {}, {}, {}
    local pos, root = xml:sub(1, 3) == '\239\187\191' and 4 or 1, false
    while pos <= #xml do
        local parent = stack[#stack]
        local first = xml:find('<', pos, true) or (#xml + 1)
        local content = xml:sub(pos, first - 1)
        local decoded = decode(content)
        if not decoded or content:find(']]>', 1, true) then return nil end
        if parent and parent.changelog_chunks then
            parent.changelog_chunks[#parent.changelog_chunks + 1] = decoded
        end
        if content:find('%S') then
            if not parent or parent.structural then return nil end
            parent.text = true
        end
        if first > #xml then break end
        if xml:sub(first, first + 3) == '<!--' then
            local last = xml:find('--', first + 4, true)
            if not last or xml:sub(last + 2, last + 2) ~= '>' then return nil end
            pos = last + 3
        elseif xml:sub(first, first + 8) == '<![CDATA[' then
            local last = xml:find(']]>', first + 9, true)
            if not last or not parent or parent.structural then return nil end
            local cdata = xml:sub(first + 9, last - 1)
            if parent.changelog_chunks then
                parent.changelog_chunks[#parent.changelog_chunks + 1] = cdata
            end
            if cdata:find('%S') then parent.text = true end
            pos = last + 3
        elseif xml:sub(first, first + 4) == '<?xml' and not root and first <= 4 then
            local last = xml:find('?>', first + 5, true)
            if not last then return nil end
            pos = last + 2
        elseif xml:sub(first, first + 1) == '</' then
            local _, last, name = xml:find('^</([%a_][%w_.:-]*)%s*>', first)
            if not last or not parent or parent.tag ~= name then return nil end
            if name == 'source' and parent.compatible and parent.text then
                stack[#stack - 1].compatible = true
            elseif parent.changelog_chunks then
                stack[#stack - 1].changelog = tooltip_changelog(parent.changelog_chunks)
            elseif name == 'version' and parent.compatible and parent.parts then
                local old = latest_parts[parent.key]
                if not old or is_newer(parent.parts, old) then
                    versions[parent.key] = parent.version
                    changelogs[parent.key] = parent.changelog
                    latest_parts[parent.key] = parent.parts
                end
            end
            stack[#stack] = nil
            pos = last + 1
        else
            local _, last, name = xml:find('^<([%a_][%w_.:-]*)', first)
            if not last or #stack >= 32 or (parent and (parent.tag == 'source' or parent.changelog_chunks)) then
                return nil
            end
            local attr, next_pos, empty = attributes(xml, last + 1)
            if not attr then return nil end
            local node = {tag = name, structural = true}
            if not parent then
                if root or name ~= 'index' or attr.name ~= repository or attr.version ~= '1' then return nil end
                root = true
            elseif parent.tag == 'index' and name == 'category' then
                if not attr.name or attr.name == '' then return nil end
                node.category = attr.name
            elseif parent.tag == 'category' and name == 'reapack' then
                if not attr.name or not attr.type then return nil end
                local key = parent.category .. '/' .. attr.name
                if seen[key] then return nil end
                seen[key] = true
                if attr.type == 'script' then node.key = key end
            elseif parent.tag == 'reapack' and name == 'version' then
                if not attr.name or attr.name == '' then return nil end
                node.key = parent.key
                if node.key then
                    node.version = attr.name
                    node.parts = version_parts(attr.name)
                end
            elseif parent.tag == 'version' and name == 'source' then
                node.structural = false
                node.compatible = platform_matches(attr.platform, host) and (not attr.type or attr.type == 'script')
                    and (not attr.file or attr.file == 'JKK_Visualizer.lua')
                    and (not attr.main or attr.main ~= '')
            elseif parent.tag == 'version' and name == 'changelog' then
                node.structural = false
                node.changelog_chunks = {}
            elseif name == 'metadata' or name == 'changelog' or not parent.structural then
                if name == 'source' or name == 'version' then return nil end
                node.structural = false
            else
                return nil
            end
            if not empty then stack[#stack + 1] = node end
            pos = next_pos
        end
    end
    if root and #stack == 0 then return versions, changelogs end
end

function M.start()
    if M.mode() == 'off' then return end
    if r.GetExtState(section, 'state') ~= '' then return end
    r.SetExtState(section, 'state', 'starting', false)
    local path = dir .. 'visualizer_update_worker.lua'
    local ok, command = pcall(r.AddRemoveReaScript, true, 0, path, true)
    local started = ok and command and command > 0 and pcall(r.Main_OnCommand, command, 0)
    if not started then
        r.SetExtState(section, 'state', 'failed', false)
        if ok and command and command > 0 then pcall(r.AddRemoveReaScript, false, 0, path, true) end
    end
end

local function launch_download(base, windows, mac)
    local args = ('-q --silent --show-error --fail --proto =https --connect-timeout 5 --max-time 12 --max-filesize %d'):format(max_bytes)
    local script = windows and (base .. '.ps1') or (base .. '.sh')
    local file = io.open(script, 'wb')
    if not file then return nil end
    local body
    if windows then
        body = ([[
$base = $PSCommandPath.Substring(0, $PSCommandPath.Length - 4)
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
if (Test-Path -LiteralPath $curl) {
    $status = & $curl %s --output "$base.part" --write-out '%%{http_code}' '%s' 2>$null
    if ($LASTEXITCODE -eq 0 -and $status -eq '200') {
        [IO.File]::Move("$base.part", "$base.xml")
    }
}
[IO.File]::WriteAllText("$base.done", '')
]]):format(args, index_url)
    else
        body = ([[
base=${0%%.sh}
status=$(%s %s --output "$base.part" --write-out '%%{http_code}' '%s') &&
    [ "$status" = 200 ] && mv -f -- "$base.part" "$base.xml"
: > "$base.done"
]]):format(mac and '/usr/bin/curl' or 'curl', args, index_url)
    end
    local wrote = file:write(body)
    local closed = file:close()
    if not wrote or not closed then os.remove(script); return nil end
    local command
    if windows then
        command = 'powershell.exe -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' .. script .. '"'
    else
        command = '/bin/sh "' .. script:gsub('([\\"$`])', '\\%1') .. '"'
    end
    r.ExecProcess(command, -2)
    return script
end

function M.run_worker()
    local _, path = r.get_action_context()
    if r.GetExtState(section, 'state') ~= 'starting' then return end
    r.SetExtState(section, 'state', 'running', false)
    local base, script
    r.atexit(function()
        if base then
            for _, suffix in ipairs({'.part', '.xml', '.done'}) do os.remove(base .. suffix) end
        end
        if script then os.remove(script) end
        if r.GetExtState(section, 'state') == 'running' then r.SetExtState(section, 'state', 'failed', false) end
        r.AddRemoveReaScript(false, 0, path, true)
    end)
    local os_name = r.GetOS():lower()
    local app = r.GetAppVersion():lower()
    local windows = os_name:match('^win') ~= nil
    local mac = os_name:match('^osx') ~= nil or os_name:match('^macos') ~= nil
    local host = os_name
    if mac then
        host = 'darwin64'
        if os_name:find('arm64', 1, true) or app:find('arm64', 1, true) then host = 'darwin-arm64'
        elseif os_name:find('32', 1, true) then host = 'darwin32' end
    elseif windows and app:find('arm64ec', 1, true) then
        host = 'win-arm64ec'
    end
    local temp = windows and (os.getenv('TEMP') or os.getenv('TMP')) or (os.getenv('TMPDIR') or '/tmp')
    if not temp or temp == '' then return end
    base = temp .. '/jkk_update_' .. r.genGuid():gsub('[^%w]', '')
    script = launch_download(base, windows, mac)
    if not script then return end
    local deadline, next_poll = r.time_precise() + 20, 0
    local function poll()
        local now = r.time_precise()
        if now >= deadline then return end
        if now >= next_poll then
            next_poll = now + 0.2
            if r.file_exists(base .. '.done') then
                local file = io.open(base .. '.xml', 'rb')
                if not file then return end
                local xml = file:read(max_bytes + 1)
                file:close()
                local ok, versions, changelogs = pcall(M.parse_index, xml, host)
                if not ok or not versions then return end
                for key, version in pairs(versions) do
                    r.SetExtState(section, key, version, false)
                    r.SetExtState(changelog_section, key, changelogs[key] or '', false)
                end
                r.SetExtState(section, 'state', 'ready', false)
                return
            end
        end
        r.defer(poll)
    end
    r.defer(poll)
end

function M.watch(id, path, package_info)
    if not id or not path then return end
    local key = package_info and package_info.key or path:gsub('\\', '/'):match('([^/]+/[^/]+%.lua)$')
    if key then watches[id] = watches[id] or { path = path, key = key, next_read = 0,
        installed = package_info and package_info.installed } end
end

local function read_notice(watch)
    local latest = r.GetExtState(section, watch.key)
    local latest_parts = version_parts(latest)
    if not latest_parts then return end
    local file = io.open(watch.path, 'rb')
    if not file then return end
    local header = file:read(8192) or ''
    file:close()
    local installed = watch.installed or ('\n' .. header:gsub('^\239\187\191', '')):match('\n[ \t]*%-%-[ \t]*@version[ \t]+([^%s]+)')
    local installed_parts = installed and version_parts(installed)
    if installed_parts and is_newer(latest_parts, installed_parts) then
        local title = ('\n' .. header):match('\n[ \t]*%-%-[ \t]*@description[ \t]+([^\r\n]+)')
        return { installed = installed, latest = latest, title = title,
            changelog = r.GetExtState(changelog_section, watch.key) }
    end
end

local function watched_notice(id)
    local watch = watches[id]
    if not watch or r.GetExtState(section, 'state') ~= 'ready' then return end
    local now = r.time_precise()
    if now >= watch.next_read then
        watch.next_read = now + 5
        local ok, notice = pcall(read_notice, watch)
        watch.notice = ok and notice or nil
    end
    return watch.notice
end

function M.notice(id)
    if M.mode() == 'dot' then return watched_notice(id) end
end

function M.tooltip(notice)
    local heading = ('Version Update: %s -> %s'):format(notice.installed, notice.latest)
    if notice.changelog and notice.changelog ~= '' then return heading .. '\n' .. notice.changelog end
    return heading
end

function M.open()
    if not r.ReaPack_BrowsePackages then
        r.ShowMessageBox('Install ReaPack from https://reapack.com/ to browse the Visualizer package.',
            'JKK Visualizer', 0)
        return
    end
    if r.ReaPack_GetRepositoryInfo then
        local ok, found, _, enabled = pcall(r.ReaPack_GetRepositoryInfo, repository, '')
        if ok and not found then
            r.ShowMessageBox('Open Extensions → ReaPack → Import repositories and add this URL.\n\n'
                .. index_url, 'JKK Visualizer', 0)
            return
        elseif ok and (enabled == false or enabled == 0) then
            r.ShowMessageBox('Enable JKK_Visualizer in Extensions → ReaPack → Manage repositories.',
                'JKK Visualizer', 0)
            return
        end
    end
    r.ReaPack_BrowsePackages('JKK_Visualizer')
end

return M
