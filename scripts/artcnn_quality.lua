-- ArtCNN Quality | select a preset once per video track.
-- The choice uses release labels and stream metadata. Image processing stays in GLSL.
-- Keep this script self-contained so an existing installation can replace it in place.
-- Related shader sources and terms are listed in LICENSES/SOURCES.md.

local mp = require "mp"
local utils = require "mp.utils"
local options = require "mp.options"

local cfg = {
    standard_paths = "", web_paths = "", legacy_paths = "",
    h264_high = 0.18, hevc_high = 0.11,
    area_power = 0.81, fps_power = 0.80,
    h264_unknown = "legacy", hevc_unknown = "standard",
    tune_filters = true,
}
options.read_options(cfg, "artcnn_quality")

-- This table defines both the files we recognize and the replacements we allow.
local files = {
    luma = {
        ds = "luma-artcnn-ds-ravu.glsl",
        standard = "luma-artcnn-standard-ravu.glsl",
        guard = "luma-artcnn-standard-guard-ravu.glsl",
    },
    deband = {
        normal = "hdeband-edge-aware.glsl",
        light = "hdeband-edge-aware-light.glsl",
    },
    chroma = {
        normal = "chroma-cfl-ravu-directional-v5.glsl",
        light = "chroma-cfl-ravu-directional-v5-light.glsl",
    },
    downscale = {rgb = "rgb-ssim-hermite.glsl"},
}
local roles = {}
for role, variants in pairs(files) do
    for _, name in pairs(variants) do roles[name] = role end
end

local order = {"standard", "web", "legacy"}
local presets = {
    standard = {title = "Standard", luma = "standard", deband = "light", chroma = "light"},
    web = {title = "DS · Web", luma = "ds", deband = "normal", chroma = "normal"},
    legacy = {title = "DS · Legacy", luma = "ds", deband = "light", chroma = "normal"},
}
local labels = {
    {preset = "web", reason = "YouTube",
        "youtube", "youtu be", "yt dlp", "ytdlp", "googlevideo"},
    {preset = "standard", reason = "Blu-ray",
        "bdrip", "bd rip", "bluray", "blu ray", "bdremux", "bd remux", "bdmux",
        "bd", "bdmv", "bdiso", "bd1080p", "bd720p"},
    {preset = "legacy", reason = "DVD / TV",
        "dvdrip", "dvd rip", "dvd", "vhsrip", "tvrip", "satrip"},
}
local codecs = {
    av1 = "web", vp9 = "web", vp8 = "web",
    ffv1 = "standard", rawvideo = "standard", huffyuv = "standard",
    utvideo = "standard", prores = "standard", dnxhd = "standard", magicyuv = "standard",
    mpeg2video = "legacy", mpeg4 = "legacy", vc1 = "legacy",
}
local rules = {
    h264 = {bpp = 0.18, low = "legacy", unknown = "legacy"},
    hevc = {bpp = 0.11, low = "web", unknown = "standard"},
}

local function positive(value)
    local n = tonumber(value)
    if n and n > 0 and n < math.huge then return n end
end

local function bitrate(track)
    local rate = positive(track["demux-bitrate"])
    if rate then return rate, "track" end
    -- Matroska tags can provide a video-only average when the demuxer cannot.
    if type(track.metadata) == "table" then
        local tags = {}
        for key, value in pairs(track.metadata) do
            tags[tostring(key):lower()] = positive(value)
        end
        rate = tags.bps or tags["bps-eng"]
        if rate then return rate, "BPS" end
    end
end

local function exponent(value, fallback)
    if type(value) == "number" and value >= 0 and value <= 1 then return value end
    return fallback
end

local function bitrate_limit(codec, w, h, fps)
    local ref = 1920 * 1080
    local bpp = positive(cfg[codec .. "_high"]) or rules[codec].bpp
    local a = exponent(cfg.area_power, 0.81)
    local b = exponent(cfg.fps_power, 0.80)
    if a == 1 and b == 1 then return w * h * fps * bpp end
    return (bpp * ref * 24) * ((w * h) / ref)^a * (fps / 24)^b
end

local function by_rate(codec, track)
    -- Use coded dimensions. Resizing the player must never change the decision.
    local w = positive(track["demux-w"]) or positive(mp.get_property_number("width"))
    local h = positive(track["demux-h"]) or positive(mp.get_property_number("height"))
    local fps = positive(track["demux-fps"]) or positive(mp.get_property_number("container-fps"))
    local rate, source = bitrate(track)
    local rule = rules[codec]
    -- Undo tiny Matroska time-base rounding errors, preserving 24000/1001.
    if fps and math.abs(fps - math.floor(fps + 0.5)) < 1e-5 then
        fps = math.floor(fps + 0.5)
    end
    if not (w and h and fps and fps >= 10 and fps <= 120 and rate) then
        local fallback = cfg[codec .. "_unknown"]
        return presets[fallback] and fallback or rule.unknown, codec .. " · incomplete rate or dimensions"
    end

    local limit = bitrate_limit(codec, w, h, fps)
    local details
    if math.abs(rate - limit) < 10000 then
        details = string.format("%.0f bit/s · threshold %.0f bit/s", rate, math.ceil(limit))
    else
        details = string.format("%.2f Mbit/s · threshold %.2f Mbit/s", rate / 1e6, limit / 1e6)
    end
    local info = string.format("%s · %d×%d · %.3f fps · %s\n%s", codec, w, h, fps, source, details)
    return rate >= limit and "standard" or rule.low, info
end

local function media_path()
    local path = mp.get_property("path", ""):lower():gsub("\\", "/")
    if path:match("^%a[%w+.-]*://") then
        if path:match("^file://") then return path end
        return (path:gsub("[?#].*$", ""))
    end
    if path:sub(1, 1) ~= "/" then
        return utils.join_path(mp.get_property("working-directory", ""):lower(), path)
    end
    return path
end

local function classify(track)
    local path = media_path()
    for _, preset in ipairs(order) do
        for entry in cfg[preset .. "_paths"]:gmatch("[^|]+") do
            local item = entry:match("^%s*(.-)%s*$"):lower()
            if item ~= "" and path:find(item, 1, true) then return preset, "path rule" end
        end
    end
    for _, preset in ipairs(order) do
        local tag = "[mpv-" .. preset .. "]"
        if path:find(tag, 1, true) then return preset, tag end
    end
    local words = " " .. path:gsub("[^a-z0-9]+", " ") .. " "
    for _, group in ipairs(labels) do
        for _, token in ipairs(group) do
            if words:find(" " .. token .. " ", 1, true) then return group.preset, group.reason end
        end
    end
    local codec = tostring(track.codec or mp.get_property("video-format", "")):lower()
    if codec == "h265" then codec = "hevc" end
    if codec == "avc" then codec = "h264" end
    if rules[codec] then return by_rate(codec, track) end
    if codecs[codec] then return codecs[codec], codec end
    return "web", "unknown source"
end

local function header(path)
    local full = mp.command_native({"expand-path", path})
    if not full or full:match("^%a[%w+.-]*://") then return nil end
    local f = io.open(full, "rb")
    if not f then return nil end
    local data = f:read(4096)
    f:close()
    return data
end

local state = {}
local function fail(message)
    state.status = message
    if state.error ~= message then
        mp.msg.warn(message)
        state.error = message
    end
end

-- Validate a snapshot before a single property write. Unknown shaders retain
-- their position. A profile can change the list without changing the track.
local function apply()
    if not state.loaded or not state.auto then return end
    local preset = presets[state.manual or state.auto]
    local list = mp.get_property_native("glsl-shaders")
    if type(list) ~= "table" then return fail("Shader list unavailable") end
    local slots = {}
    for i, path in ipairs(list) do
        local _, file = utils.split_path(path)
        local role = roles[file]
        if role then
            if slots[role] then return fail("Duplicate " .. role .. " shader. List unchanged.") end
            slots[role] = {index = i, dir = path:sub(1, #path - #file)}
        end
    end
    if slots.downscale or not slots.luma then
        state.status = slots.downscale and "RGB SSIM · downscale profile" or "No ArtCNN shader in the chain"
        return
    end

    -- A separately installed DS Guard file requires the matching Standard Guard.
    local source = header(slots.luma.dir .. files.luma.ds)
    if not source then return fail("DS file unavailable. List unchanged.") end
    local guarded = source:find("//!PARAM artcnn_peak_guard", 1, true) ~= nil
    local changed = false
    for _, role in ipairs({"luma", "deband", "chroma"}) do
        local slot = slots[role]
        if slot and (role == "luma" or cfg.tune_filters) then
            local key = preset[role]
            if role == "luma" and key == "standard" and guarded then key = "guard" end
            local path = slot.dir .. files[role][key]
            if list[slot.index] ~= path then
                if not header(path) then return fail("Missing " .. files[role][key] .. ". List unchanged.") end
                list[slot.index] = path
                changed = true
            end
        end
    end
    if changed then
        local ok, err = mp.set_property_native("glsl-shaders", list)
        if not ok then return fail("mpv error · " .. tostring(err)) end
    end
    state.error = nil
    state.status = preset.title .. (guarded and " + Guard" or "")
end

local function select_track()
    if not state.loaded then return end
    local track = mp.get_property_native("current-tracks/video")
    if not track or track.albumart or track.image then
        state = {loaded = true, status = "No active video track"}
        return
    end
    if state.id == track.id and state.auto then return end
    state = {loaded = true, id = track.id}
    state.auto, state.reason = classify(track)
    mp.msg.info(presets[state.auto].title .. " · " .. state.reason:gsub("\n", " · "))
    apply()
end

local function reset() state = {} end
mp.register_event("start-file", reset)
mp.register_event("end-file", reset)
mp.register_event("file-loaded", function()
    state.loaded = true
    select_track()
end)
mp.observe_property("current-tracks/video/id", "native", select_track)
mp.observe_property("glsl-shaders", "native", apply)

local function status()
    local text = state.status or "No video"
    if state.auto then
        text = (state.manual and "Manual · " or "Auto · ") .. text
            .. "\nDetected · " .. presets[state.auto].title .. " · " .. state.reason
    end
    mp.osd_message(text, 2.5)
end

local function choose(mode)
    if not state.auto then return end
    state.manual = mode
    apply()
    mp.osd_message((mode and "Manual · " or "Auto · ") .. (state.status or ""), 1.4)
end

mp.add_key_binding(nil, "toggle", function()
    if not state.auto then return end
    local active = state.manual or state.auto
    if active == "standard" then
        choose(state.auto == "legacy" and "legacy" or "web")
    else
        choose("standard")
    end
end)
mp.add_key_binding(nil, "auto", function() choose(nil) end)
mp.add_key_binding(nil, "info", status)
for _, preset in ipairs(order) do
    local fixed = preset
    mp.add_key_binding(nil, preset, function() choose(fixed) end)
end
