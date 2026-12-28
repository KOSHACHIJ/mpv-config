-- Chapters and playlist navigation
-- Use adjacent chapters first, then wrap the playlist and flash the uosc timeline.
-- Going back restarts the current chapter first, like mpv itself (see chapter-seek-threshold).
-- Original idea by Hakkin — https://gist.github.com/Hakkin/4f978a5c87c31f7fe3ae
-- mpv API — https://mpv.io/manual/master/#lua-scripting
-- Adapted parts retain their original terms. The reference gist lists no explicit license.
-- See LICENSES/SOURCES.md in the mpv configuration folder.

local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local options = require 'mp.options'
local o = { wrap_playlist = true, skip_directories = true,
    flash_timeline = true, allow_rapid_switching = true, restart_chapter = true }
options.read_options(o, 'chapter-playlist')

local state = 'idle'
local active_id, pending_id

local function entry_id(i)
    if not i or i < 0 then return nil end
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
-- True when a step back should return to the start of the current chapter.
-- mpv's chapter-seek-threshold sets the distance, a negative value disables this.
local function past_chapter_start(chapter)
    if not o.restart_chapter or chapter < 0 then return false end
    local threshold = mp.get_property_number('chapter-seek-threshold', 5)
    local start = mp.get_property_number('chapter-list/' .. chapter .. '/time')
    local pos = mp.get_property_number('time-pos')
    return threshold >= 0 and start ~= nil and pos ~= nil and pos - start > threshold
end
-- Only seek when the selected and playing entries still describe the same file.
local function step_chapter(pos, direction)
    if state ~= 'ready' or pending_id or not active_id then return false end
    if mp.get_property_number('playlist-playing-pos', pos) ~= pos
        or entry_id(pos) ~= active_id then return false end

    local count = mp.get_property_number('chapters', 0)
    local chapter = mp.get_property_number('chapter', -1)
    local target = chapter + direction
    if direction < 0 and past_chapter_start(chapter) then target = chapter end
    if target < 0 or target >= count then return false end
    local ok, err = mp.set_property_number('chapter', target)
    if ok then flash() else msg.warn(tostring(err)) end
    -- A failed seek should never accidentally switch files.
    return true
end

local function navigate(direction)
    if (pending_id or state == 'loading') and not o.allow_rapid_switching then return end
    local pos = mp.get_property_number('playlist-pos', -1)
    local total = mp.get_property_number('playlist-count', 0)
    if pos < 0 or pos >= total or step_chapter(pos, direction) then return end
    if total < 2 then return end
    if pending_id then
        local requested = find_id(pending_id,pos,total)
        if requested then pos = requested else pending_id = nil end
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
    active_id = e.playlist_entry_id or entry_id(mp.get_property_number('playlist-playing-pos'))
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
    local playing = mp.get_property_number('playlist-playing-pos',pos)
    local id = entry_id(playing)
    if not id or playing ~= pos or (active_id and id ~= active_id) then return end
    state = 'ready'
    active_id = id
    local requested = pending_id == id
    pending_id = nil
    if requested then flash() end
end)
mp.register_event('end-file', function(e)
    local id = e.playlist_entry_id
    if id == pending_id then pending_id = nil end
    if id == active_id then active_id = nil; state = 'idle' end
end)
-- Use the observable property instead of the deprecated 'idle' event.
mp.observe_property('idle-active','bool',function(_,idle)
    if not idle then return end
    active_id, pending_id = nil, nil
    state = 'idle'
end)
-- input.conf owns the shortcuts. Register only the actions here.
mp.add_key_binding(nil, 'chapter_next', function() navigate(1) end)
mp.add_key_binding(nil, 'chapter_prev', function() navigate(-1) end)
