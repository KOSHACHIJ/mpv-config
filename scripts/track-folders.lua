-- External subtitle and audio folders
-- Expand ** using a bounded search, a per-directory cache and file-local paths.
-- Supports Cyrillic, common Unicode separators and the SoftSub and SoftSubs names.
-- Hidden folders are skipped. Matching of literal multi-word patterns is unchanged.
-- Original fuzzydir by sibwaf — https://github.com/sibwaf/mpv-scripts/blob/master/fuzzydir.lua
-- Adapted parts retain their upstream licenses.
-- See LICENSES/SOURCES.md in the mpv configuration folder.

local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local options = require 'mp.options'
local o = {
    enabled = true,
    sub_patterns = 'sub,subs,subtitle,subtitles,softsub,softsubs,russub,engsub,ukrsub,субтитри,субтитры,саби,сабы,написи,надписи',
    audio_patterns = 'sound,audio,dub,voice,voices,озвучка,озвучення,звук,дубляж',
    max_search_depth = 3, max_match_depth = 4, max_scanned_dirs = 300,
    max_paths = 200, discovery_threshold = 50, cache_size = 8, cache_ttl = 60,
}
local windows = package.config:sub(1,1) == '\\'
local keys = {'sub-file-paths', 'audio-file-paths'}
local cache, serial = {}, 0
local function clear_cache() cache = {} end
options.read_options(o, 'track-folders', clear_cache)
local function limit(n, minimum) return math.max(minimum, math.floor(tonumber(n) or minimum)) end
local function normalize(p)
    if windows then p = p:gsub('\\','/') end
    local root = p:match('^%a:/$') or p == '/' or (windows and p == '//')
    if not root then p = p:gsub('/+$','') end
    while p:sub(1,2) == './' do p = p:sub(3) end
    return p == '' and '.' or p
end
local function absolute(p)
    return p:sub(1,1) == '/' or (windows and p:match('^%a:/'))
end
local function join(a,b)
    if a == '.' or a == '' then return normalize(b) end
    return normalize(utils.join_path(a,b))
end
-- Lowercase Latin and Cyrillic letters. string.lower() does not handle UTF-8.
local function fold(s)
    s = s:gsub('[A-Z]',function(c) return string.char(c:byte()+32) end)
    return (s:gsub('[\208\210][\128-\191]',function(c)
        local a,b = c:byte(1,2)
        if a == 210 then return b == 144 and '\210\145' or c end    -- U+0490
        if b <= 143 then return string.char(209,b+16) end           -- U+0400..U+040F
        if b <= 159 then return string.char(208,b+32) end           -- U+0410..U+041F
        if b <= 175 then return string.char(209,b-32) end           -- U+0420..U+042F
        return c
    end))
end
local function patterns(s)
    local t = {}
    for p in s:gmatch('[^,]+') do
        p = fold(p:match('^%s*(.-)%s*$'))
        if p ~= '' then t[#t+1] = p end
    end
    return t
end
-- A single token matches a complete word. For example, sub matches Rus Sub.
-- Multiword phrases use literal substring search.
local WORD = '[%w\128-\255]+'
-- Also split on common Unicode punctuation without splitting UTF-8 letters.
local separators = {}
for symbol in ('–—‐‑‒―−…·•«»“”„‘’‹›【】〈〉《》「」『』〔〕（）［］｛｝、。／，：'):gmatch('[\194-\244][\128-\191]*') do
    separators[symbol] = true
end
local function split_symbols(symbol)
    if separators[symbol] or symbol == '\194\160' or symbol == '\227\128\128'
        or symbol == '\226\128\175' or symbol:match('^\226\128[\128-\139]$') then
        return ' '
    end
    return symbol
end
local function matches(name, pats)
    name = fold(name)
    local words = {}
    local separated = name:gsub('[\194-\244][\128-\191]*', split_symbols)
    for w in separated:gmatch(WORD) do words[w] = true end
    for _,p in ipairs(pats) do
        if words[p] or (p:match(WORD) ~= p and name:find(p,1,true)) then return true end
    end
    return false
end
-- Only a final path component "**" is a request to search recursively.
local function wildcard(p)
    local parent,leaf = utils.split_path(normalize(p))
    if leaf == '**' then return normalize(parent or '.') end
end
local function needs_expansion(list)
    for _,p in ipairs(list) do if wildcard(p) then return true end end
    return false
end

local function build(base, raw_paths)
    local listings, reads = {}, 0
    local budget = limit(o.max_scanned_dirs,0)
    local cap = limit(o.max_paths,0)
    local search_depth = limit(o.max_search_depth,0)
    local match_depth = limit(o.max_match_depth,0)
    local threshold = limit(o.discovery_threshold,0)
    local truncated = false
    local function read(rel)
        local path = absolute(rel) and normalize(rel) or join(base,rel)
        if listings[path] ~= nil then return listings[path] or nil end
        if reads >= budget then truncated = true; return nil end
        reads = reads + 1
        local dirs = utils.readdir(path,'dirs')
        if dirs then table.sort(dirs) end
        listings[path] = dirs or false
        return dirs
    end
    local function expand(raw, pats)
        local result, seen, generated = {}, {}, 0
        -- Explicit paths are preserved, even if they exceed the generated cap.
        local explicit = {}
        for _,p in ipairs(raw) do
            if not wildcard(p) then explicit[normalize(p)] = true end
        end
        local function add(p, is_generated)
            p = normalize(p)
            if seen[p] then return true end
            if is_generated and not explicit[p] then
                if generated >= cap then truncated = true; return false end
                generated = generated + 1
            end
            seen[p] = true; result[#result+1] = p
            return true
        end
        for _,p in ipairs(raw) do
            local parent = wildcard(p)
            if not parent then add(p,false)
            else
                add(parent,true)
                -- A matching anchor (Subs/**) is already a match at depth 0.
                local _,leaf = utils.split_path(parent)
                local matched = matches(leaf or '',pats)
                local queue, head = {}, 1
                if (matched and match_depth > 0) or (not matched and search_depth > 0) then
                    queue[1] = {rel=parent,depth=1,md=matched and 0 or nil}
                end
                local visited = {[parent]=true}
                while head <= #queue and generated < cap do
                    local item = queue[head]; head = head + 1
                    local dirs = read(item.rel)
                    if dirs then
                        for _,name in ipairs(dirs) do
                            if name:sub(1,1) ~= '.' then
                                local rel = join(item.rel,name)
                                local md = item.md
                                if md ~= nil then md = md+1
                                elseif matches(name,pats) then md = 0 end
                                local descend = false
                                if md ~= nil and md <= match_depth then
                                    if not add(rel,true) then break end
                                    descend = md < match_depth
                                elseif md == nil then
                                    descend = item.depth < search_depth and (threshold == 0 or #dirs <= threshold)
                                end
                                if descend and not visited[rel] then
                                    visited[rel] = true
                                    queue[#queue+1] = {rel=rel,depth=item.depth+1,md=md}
                                end
                            end
                        end
                    end
                end
                if head <= #queue then truncated = true end
            end
        end
        return result
    end
    local sub = expand(raw_paths[1],patterns(o.sub_patterns))
    local audio = expand(raw_paths[2],patterns(o.audio_patterns))
    msg.verbose(('track-folders: %d directory reads, %d subtitle paths, %d audio paths'):format(reads,#sub,#audio))
    if truncated then msg.debug('track-folders: scan limit reached') end
    return {sub,audio}
end
-- Read current per-file/profile settings at hook time. Never leave the
-- expanded list in the global configuration or touch a literal-only list.
local function apply(paths, enabled)
    for i,k in ipairs(keys) do
        if enabled[i] then
            local ok,err = mp.set_property_native('file-local-options/'..k,paths[i])
            if not ok then msg.warn(k..' update failed: '..tostring(err)) end
        end
    end
end
-- Evict the least recently used root. Cache hits do not extend the TTL.
local function remember(key, paths, size)
    cache[key] = {paths=paths, time=mp.get_time(), used=serial}
    local count, oldest, age = 0, nil, math.huge
    for k, entry in pairs(cache) do
        count = count + 1
        if entry.used < age then oldest, age = k, entry.used end
    end
    if count > size then cache[oldest] = nil end
end

local function expand_all()
    local path = mp.get_property('path')
    if not o.enabled or not path or path == '' or path == '-' or path:match('^%a[%w+.-]*://') then
        return
    end
    local raw, enabled = {}, {}
    for i,k in ipairs(keys) do
        raw[i] = mp.get_property_native('options/'..k) or {}
        enabled[i] = needs_expansion(raw[i])
    end
    if not enabled[1] and not enabled[2] then return end
    local base = normalize(utils.split_path(path))
    if not absolute(base) then base = join(mp.get_property('working-directory') or '.',base) end
    -- NUL cannot occur in a file name. Keep the subtitle/audio boundary
    -- explicit even when profile changes only rearrange the same paths.
    local key = table.concat({base, tostring(#raw[1]), table.concat(raw[1],'\0'),
        tostring(#raw[2]), table.concat(raw[2],'\0')},'\0')
    local size = limit(o.cache_size,0)
    local ttl = math.max(0,tonumber(o.cache_ttl) or 0)
    serial = serial+1
    local entry = cache[key]
    if size > 0 and ttl > 0 and entry and mp.get_time()-entry.time < ttl then
        entry.used = serial
        apply(entry.paths,enabled)
        return
    end
    local paths = build(base,raw)
    if size > 0 and ttl > 0 then
        remember(key, paths, size)
    end
    apply(paths,enabled)
end
mp.register_script_message('refresh', function()
    clear_cache()
    msg.info('Track folder cache cleared. Next file will rescan.')
end)
mp.add_hook('on_load',50,expand_all)
