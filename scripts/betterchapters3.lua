-- betterchapters3.lua: chapter navigation and circular playlist navigation.
local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local options = require 'mp.options'
local o = { wrap_playlist = true, skip_directories = true,
    flash_timeline = true, allow_rapid_switching = true }
options.read_options(o, 'betterchapters3')

local state = 'idle'
local active_id, pending_id

local function entry_id(i)
    return mp.get_property_number('playlist/' .. i .. '/id')
end
local function flash()
    if o.flash_timeline then
        mp.commandv('script-message-to', 'uosc', 'flash-elements', 'timeline')
    end
end
local function is_directory(i)
    if not o.skip_directories then return false end
    local name = mp.get_property('playlist/' .. i .. '/filename')
    if not name or name:match('^%a[%w+.-]*://') then return false end
    local info = utils.file_info(name)
    return info and info.is_dir == true
end
local function find_id(id, pos, total)
    if not id then return nil end
    if pos >= 0 and pos < total and entry_id(pos) == id then return pos end
    for i = 0, total - 1 do
        if entry_id(i) == id then return i end
    end
end
local function navigate(direction)
    if (pending_id or state == 'loading') and not o.allow_rapid_switching then return end
    local pos = mp.get_property_number('playlist-pos', -1)
    local total = mp.get_property_number('playlist-count', 0)
    if state == 'ready' and not pending_id and entry_id(pos) == active_id then
        local count = mp.get_property_number('chapters', 0)
        local chapter = mp.get_property_number('chapter', -1)
        local target = chapter < 0 and (direction > 0 and 0 or -1) or chapter + direction
        if target >= 0 and target < count then
            local ok, err = mp.set_property_number('chapter', target)
            if ok then flash() else msg.warn(tostring(err)) end
            return
        end
    end
    if total < 2 or pos < 0 or pos >= total then return end
    if pending_id then
        pos = find_id(pending_id, pos, total) or pos
    end
    for step = 1, total - 1 do
        local target = pos + direction * step
        if o.wrap_playlist then target = target % total
        elseif target < 0 or target >= total then break end
        if not is_directory(target) then
            local id = entry_id(target)
            if not id then return end
            local previous = pending_id
            pending_id = id
            local ok, err = mp.commandv('playlist-play-index', target)
            if not ok then pending_id = previous; msg.warn(tostring(err)) end
            return
        end
    end
end

mp.register_event('start-file', function(e)
    active_id = e.playlist_entry_id
    state = 'loading'
    -- A superseded start event may arrive before the latest requested file.
    -- Keep the request until the selected entry changes or finishes loading.
    local pos = mp.get_property_number('playlist-pos', -1)
    if pending_id and active_id ~= pending_id and entry_id(pos) ~= pending_id then
        pending_id = nil
    end
end)
mp.register_event('file-loaded', function()
    local pos = mp.get_property_number('playlist-pos', -1)
    local id = entry_id(pos)
    if active_id and id ~= active_id then return end
    state = 'ready'
    active_id = id
    if pending_id == id and id ~= nil then
        pending_id = nil
        flash()
    elseif pending_id then
        pending_id = nil
    end
end)
mp.register_event('end-file', function(e)
    local id = e.playlist_entry_id
    if id == pending_id then pending_id = nil end
    if id == active_id then active_id = nil; state = 'idle' end
end)
mp.register_event('idle', function()
    active_id, pending_id = nil, nil
    state = 'idle'
end)
mp.add_key_binding(']', 'chapter_next', function() navigate(1) end)
mp.add_key_binding('[', 'chapter_prev', function() navigate(-1) end)
