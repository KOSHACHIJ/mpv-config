-- fuzzydir-filtered v2.0
-- Based on fuzzydir.lua by sibwaf (https://github.com/sibwaf/mpv-scripts)
-- and fuzzydir-filtered.lua. No external dependencies.
local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local options = require 'mp.options'
local o = {
    enabled = true, sub_patterns = 'sub', audio_patterns = 'sound,audio',
    max_search_depth = 3, max_match_depth = 4, max_scanned_dirs = 300,
    max_paths = 200, discovery_threshold = 50, cache_size = 8, cache_ttl = 60,
}
local windows = package.config:sub(1,1) == '\\'
local keys = {'sub-file-paths', 'audio-file-paths'}
local original = {}
for i,k in ipairs(keys) do original[i] = mp.get_property_native('options/'..k) or {} end
local cache, serial = {}, 0
local function clear_cache() cache = {} end
options.read_options(o, 'fuzzydir-filtered', clear_cache)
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
local function patterns(s)
    local t = {}
    for p in s:gmatch('[^,]+') do
        p = p:match('^%s*(.-)%s*$'):lower()
        if p ~= '' then t[#t+1] = p end
    end
    return t
end
local function matches(name, pats)
    name = name:lower()
    for _,p in ipairs(pats) do if name:find(p,1,true) then return true end end
    return false
end
local function build(base)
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
            local _,leaf = utils.split_path(p)
            if leaf ~= '**' then explicit[normalize(p)] = true end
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
            local parent,leaf = utils.split_path(p)
            if leaf ~= '**' then add(p,false)
            else
                parent = normalize(parent or '.')
                add(parent,true)
                local queue, head = {{rel=parent, depth=1}}, 1
                local visited = {[parent]=true}
                while head <= #queue and generated < cap do
                    local item = queue[head]; head = head + 1
                    local dirs = read(item.rel)
                    if dirs then
                        for _,name in ipairs(dirs) do
                            if name ~= '.' and name ~= '..' then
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
    local sub = expand(original[1],patterns(o.sub_patterns))
    local audio = expand(original[2],patterns(o.audio_patterns))
    msg.verbose(('fuzzydir-filtered: %d directory reads, %d subtitle paths, %d audio paths'):format(reads,#sub,#audio))
    if truncated then msg.debug('fuzzydir-filtered: scan limit reached') end
    return {sub,audio}
end
local function apply(paths)
    for i,k in ipairs(keys) do mp.set_property_native('options/'..k,paths[i]) end
end
local function expand_all()
    local path = mp.get_property('path')
    if not o.enabled or not path or path == '' or path == '-' or path:match('^%a[%w+.-]*://') then
        apply(original); return
    end
    local base = normalize(utils.split_path(path))
    if not absolute(base) then base = join(mp.get_property('working-directory') or '.',base) end
    local now = mp.get_time()
    local size = limit(o.cache_size,0)
    local ttl = math.max(0,tonumber(o.cache_ttl) or 0)
    serial = serial+1
    local entry = cache[base]
    if size > 0 and ttl > 0 and entry and now-entry.time < ttl then
        entry.used = serial; apply(entry.paths); return
    end
    local paths = build(base)
    if size > 0 and ttl > 0 then
        cache[base] = {paths=paths,time=mp.get_time(),used=serial}
        local count, oldest, age = 0,nil,math.huge
        for k,v in pairs(cache) do
            count=count+1
            if v.used < age then oldest,age=k,v.used end
        end
        if count > size then cache[oldest]=nil end
    end
    apply(paths)
end
mp.register_script_message('refresh', function() clear_cache(); msg.info('fuzzydir-filtered: cache cleared; next file will rescan') end)
mp.add_hook('on_load',50,expand_all)
