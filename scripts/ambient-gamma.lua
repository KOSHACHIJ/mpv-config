-- Ambient gamma for SDR on Apple Silicon
-- Revised 2026-12-23. Use a single update per measurement and neutral gamma for PQ and HLG.
-- Original mpv transfer curve — https://github.com/mpv-player/mpv/blob/master/TOOLS/lua/gamma-auto.lua
-- DisplayServices API reference — https://github.com/Hammerspoon/hammerspoon/blob/master/extensions/brightness/libbrightness.m
-- ALS API reference — https://github.com/alin23/mac-utils/blob/main/ALS.swift
-- This version inherits the respective licenses of its upstream components.
-- See LICENSES/SOURCES.md in the mpv configuration folder.

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local opts = {mode='quiet', source='auto', interval=15, threshold=0.01,
              lux_min=16, lux_max=256, gamma_min=1.0, gamma_max=1.2}
require('mp.options').read_options(opts,'ambient-gamma')

-- Quiet reads once at SDR start and on a sustained pause. Live polls explicitly.
-- The gamma-auto-* messages are stable so existing input bindings keep working.
local modes = {quiet=true,paused=true,live=true}
if not modes[opts.mode] then
    msg.warn('Unknown mode. Using quiet.')
    opts.mode = 'quiet'
end
local function limit(x,lo,hi,default)
    if type(x) ~= 'number' or x ~= x or math.abs(x) == math.huge then return default end
    return math.max(lo,math.min(hi,x))
end
opts.interval = limit(opts.interval,5,300,15)
opts.threshold = limit(opts.threshold,0.001,0.10,0.01)
opts.lux_min = limit(opts.lux_min,0.01,100000,16)
opts.lux_max = limit(opts.lux_max,0.1,200000,256)
opts.gamma_min = limit(opts.gamma_min,0.1,2,1.0)
opts.gamma_max = limit(opts.gamma_max,0.1,2,1.2)
if opts.lux_max <= opts.lux_min then opts.lux_min, opts.lux_max = 16,256 end
if not ({auto=true,mpv=true,macos=true,diag=true,jxa=true})[opts.source] then
    msg.warn('Unknown source. Using auto.')
    opts.source = 'auto'
end

local DIAG, OSA = '/usr/libexec/corebrightnessdiag','/usr/bin/osascript'
local platform = mp.get_property('platform','')
local mac = platform == 'darwin' or platform == 'macos' or platform == 'macosx'
    or utils.file_info(DIAG) ~= nil or utils.file_info(OSA) ~= nil
local prefer_mpv = opts.source == 'auto' or opts.source == 'mpv'
local logspan = math.log(opts.lux_max/opts.lux_min)
local function target_for(v)
    local f = math.log(math.max(opts.lux_min, math.min(opts.lux_max,v))/opts.lux_min)/logspan
    return opts.gamma_min + f*(opts.gamma_max-opts.gamma_min)
end
local function lux_number(x)
    local n = tonumber(x)
    if n and n >= 0 and n <= 300000 then return n end
end

-- Read only AggregatedLux, never panel brightness, nits, or an arbitrary
-- first number. Different releases emit XML property lists or text.
local function parse_diag(s)
    if not s:find('AggregatedLux',1,true) then return end
    for tag,n in s:gmatch('<key>%s*AggregatedLux%s*</key>%s*<(%a+)>%s*([^<]+)<') do
        if tag=='real' or tag=='integer' or tag=='string' then
            local v = lux_number(n)
            if v then return v end
        end
    end
    for n in s:gmatch([=[%f[%w_]AggregatedLux%f[^%w_]["']?%s*[:=]%s*["']?([%+%-%.%deE]+)%f[^%w_%.]]=]) do
        local v = lux_number(n)
        if v then return v end
    end
end

-- A separate, short-lived macOS process reads the sensor if the diagnostic
-- utility is unavailable. No Apple Events or permissions to control apps.
-- Private Apple APIs may be absent. Reject nulls rather than treating them as 0.
local JXA = [=[
function run() {
    ObjC.import('Foundation');
    function framework(name) {
        try { ObjC.import('/System/Library/PrivateFrameworks/' + name + '.framework'); }
        catch (_) {
            try { $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/' + name + '.framework').load; }
            catch (e) {}
        }
    }
    function valid(n) {
        return typeof n === 'number' && isFinite(n) && n >= 0 && n <= 300000;
    }
    try {
        framework('DisplayServices');
        framework('CoreBrightness');
        var client = $.NSClassFromString('DisplayServicesClient').alloc.init;
        var raw = client.copyPropertyForKey($('AggregatedLux'));
        var lux = ObjC.unwrap(raw);
        if (typeof lux === 'string' && lux.trim() !== '') lux = Number(lux);
        if (valid(lux)) return 'DisplayServices ' + lux;
    } catch (e) {}
    // Apple Silicon ALS HID event (type 12, field 12 << 16).
    // Bridge these retained CF objects as id so JXA can check for nil.
    try {
        ObjC.import('IOKit');
        framework('BezelServices');
        ObjC.bindFunction('ALCALSCopyALSServiceClient', ['id', []]);
        ObjC.bindFunction('IOHIDServiceClientCopyEvent', ['id', ['id','long long','int','long long']]);
        ObjC.bindFunction('IOHIDEventGetFloatValue', ['double', ['id','int']]);
        var als = $.ALCALSCopyALSServiceClient();
        if (als && !als.isNil()) {
            var ev = $.IOHIDServiceClientCopyEvent(als,12,0,0);
            if (ev && !ev.isNil()) {
                var value = $.IOHIDEventGetFloatValue(ev,12 << 16);
                if (valid(value)) return 'ALS ' + value;
            }
        }
    } catch (e) {}
    return 'unavailable';
}
]=]

local function parse_jxa(s)
    local origin,n = s:match('^%s*(%a+)%s+([%+%-%.%deE]+)%s*$')
    if origin=='DisplayServices' or origin=='ALS' then return lux_number(n),origin end
end
local function classify(t)
    t = (t or ''):lower()
    if t=='pq' or t=='hlg' or t=='smpte2084' or t=='arib-std-b67' then return 'hdr' end
    if t=='bt.1886' or t=='bt.709' or t=='srgb' or t=='prophoto'
       or t:match('^gamma%d+%.?%d*$') then return 'sdr' end
    return 'unknown'
end

local loaded,manual = false,false
local transfer,mode,origin = '', 'idle', 'N/A'
local lux,baseline,last_written,detail,initial_gamma
local poll,job,reason
local preferred,failed = 'diag',0
local launches,writes,reads = 0,0,0
local probe_left = 0
local paused = mp.get_property_native('pause',false)
local EPS = 0.0001

local function gamma() return mp.get_property_number('gamma-factor') end
local function same(a,b) return a and b and math.abs(a-b) < EPS end
local function active() return loaded and mode=='sdr' and not manual end
local function permitted()
    return reason~='pause' or mp.get_property_native('pause',false)
end
local function cancel()
    if poll then poll:kill(); poll=nil end
    local old = job
    job,reason,probe_left = nil,nil,0
    if old then
        if old.timeout then old.timeout:kill() end
        if old.handle then mp.abort_async_command(old.handle) end
    end
end
local function restore()
    if baseline then
        local actual = gamma()
        if same(actual,last_written) and not same(actual,baseline) then
            local ok,err = mp.set_property_number('gamma-factor',baseline)
            if ok then writes=writes+1
            else msg.warn('Could not restore gamma-factor: '..tostring(err)) end
        end
    end
    baseline,last_written,initial_gamma = nil,nil,nil
end
local function hold(why)
    cancel()
    manual,detail = true,why
    baseline,last_written,initial_gamma = nil,nil,nil
end
local function check_external(actual)
    local expected = last_written or initial_gamma
    if expected and actual and not same(actual,expected) then
        hold('Manual gamma until next file')
        return true
    end
    return false
end
local function apply(v,actual)
    if not actual then hold('gamma-factor unavailable'); return end
    if same(actual,v) then return end
    local ok,err = mp.set_property_number('gamma-factor',v)
    if ok then
        writes = writes+1
        baseline = baseline or actual
        last_written = v
    else
        msg.warn('Could not set gamma-factor: '..tostring(err))
        hold('gamma-factor write failed')
    end
end
local function native_lux()
    if prefer_mpv then return lux_number(mp.get_property_number('ambient-light')) end
end
local function accept(v,via)
    local actual = gamma()
    if check_external(actual) then return end
    if not actual then hold('gamma-factor unavailable'); return end
    local initial = not last_written
    last_written = last_written or actual
    lux,origin,detail,failed = v,via,nil,0
    local goal = target_for(v)
    -- Take the exact first measurement. Ignore later changes below the
    -- threshold relative to the APPLIED gamma, so slow changes accumulate.
    if initial or reason=='refresh' or math.abs(goal-actual)+EPS >= opts.threshold then
        apply(goal,actual)
    end
end

local function request(kind,done)
    local ticket = {}
    job = ticket
    launches = launches + 1
    local diag = kind=='diag'
    local args = diag and {DIAG,'status-info'} or {OSA,'-l','JavaScript','-e',JXA}
    local function finish(value,via,why)
        if job ~= ticket then return end
        job = nil
        if ticket.timeout then ticket.timeout:kill() end
        if active() and permitted() then done(value,via,why) end
    end
    ticket.handle = mp.command_native_async({
        name='subprocess', args=args, playback_only=true,
        capture_stdout=true, capture_stderr=true, capture_size=diag and 2097152 or 8192
    },function(ok,r,err)
        if job ~= ticket then return end
        if not ok or not r or r.status~=0 then
            local reason = r and (r.error_string ~= '' and r.error_string or r.status) or err
            finish(nil,nil,kind..' failed ('..tostring(reason or '?')..')')
            return
        end
        local v,via
        if diag then
            v,via = parse_diag(r.stdout or '') or parse_diag(r.stderr or ''),'CoreBrightness'
        else
            v,via = parse_jxa(r.stdout or '')
        end
        finish(v,via,kind..' no lux')
    end)
    ticket.timeout = mp.add_timeout(3,function()
        if job ~= ticket then return end
        if ticket.handle then mp.abort_async_command(ticket.handle) end
        finish(nil,nil,kind..' timed out')
    end)
end

local sample
local function schedule(delay,why)
    if not active() then return end
    if poll then poll:kill() end
    reason = why
    poll = mp.add_timeout(delay,function()
        poll=nil
        if active() and permitted() then sample(why) end
    end)
end

local function complete(v,via,why)
    if not active() or not permitted() then return end
    reads = reads+1
    if probe_left>0 then
        -- Diagnostic reads never adjust gamma, including on errors.
        probe_left = probe_left-1
        if v then lux,origin = v,via else lux,origin = nil,'N/A' end
        if probe_left>0 then
            detail='Probe: gamma held'
            schedule(2,'probe')
            return
        end
        detail = 'Probe done: gamma held'
    elseif v then
        accept(v,via)
    else
        failed = failed+1
        if failed==1 then msg.warn('No lux reading: '..why) end
        if lux and failed==1 then
            detail='Last reading: '..why
        else
            lux,origin,detail = nil,'N/A',why
            restore()
            initial_gamma=gamma()
        end
    end
    reason = nil
    if active() and opts.mode=='live' then
        local delay = math.min(300,opts.interval*2^math.min(failed,4))
        schedule(delay,'live')
    end
end

sample = function(why)
    if not active() or job then return end
    reason = why
    if not permitted() then reason=nil; return end
    local native = native_lux()
    if native then complete(native,'mpv'); return end
    if opts.source=='mpv' then complete(nil,nil,'mpv ambient-light unavailable'); return end
    if not mac then complete(nil,nil,'macOS sensor unavailable'); return end
    local first = preferred
    local second = first=='diag' and 'jxa' or 'diag'
    if opts.source=='diag' or opts.source=='jxa' then first,second = opts.source,nil end
    local function attempt(kind,other,previous)
        request(kind,function(v,via,err)
            if v then
                preferred = kind
                complete(v,via)
            elseif other then
                attempt(other,nil,err)
            else
                complete(nil,nil,previous and (previous..', '..err) or err)
            end
        end)
    end
    attempt(first,second)
end

local function start_sdr()
    -- An edit made while the first asynchronous read is pending wins.
    initial_gamma=gamma()
    paused=mp.get_property_native('pause',false)
    if opts.mode=='paused' then
        detail='Waiting for pause or Shift+F8'
        if paused then schedule(0.5,'pause') end
    else
        sample('start')
    end
end
local function refresh_mode()
    if not loaded then return end
    transfer = mp.get_property('video-params/gamma','')
    local new = classify(transfer)
    if new==mode then return end
    cancel()
    lux,origin,detail,failed = nil,'N/A',nil,0
    mode = new
    if mode=='hdr' then
        manual = false
        local actual = gamma()
        if last_written and not same(actual,last_written) then baseline,last_written=nil,nil end
        origin = 'HDR'
        apply(1.0,actual)
    elseif mode=='sdr' then
        restore()
        if not manual then start_sdr() end
    else
        restore()
        detail = 'Waiting for SDR or HDR'
    end
end
mp.observe_property('video-params/gamma','string',refresh_mode)
mp.observe_property('pause','bool',function()
    local now = mp.get_property_native('pause',false)
    if now==paused then return end
    paused=now
    if not active() or opts.mode=='live' or probe_left>0 then return end
    if not paused then
        -- Even a late answer from this pause must not update a playing frame.
        if reason=='pause' then cancel() end
    elseif not job and not poll then
        schedule(0.5,'pause')
    end
end)
mp.observe_property('gamma-factor','number',function()
    if active() and (last_written or initial_gamma) then check_external(gamma()) end
end)

local function finish_file()
    loaded = false
    cancel()
    restore()
    transfer,mode,origin = '','idle','N/A'
    lux,manual,detail,failed = nil,false,nil,0
end
mp.register_event('file-loaded',function()
    launches,writes,reads = 0,0,0
    loaded,manual,mode = true,false,'loading'
    refresh_mode()
end)
mp.register_event('playback-restart',refresh_mode)
mp.add_hook('on_unload',50,finish_file)
mp.register_event('end-file',finish_file)
mp.register_event('shutdown',finish_file)

local function status()
    local level = lux and ('%.1f lx'):format(lux) or (mode=='hdr' and 'off' or 'N/A')
    local actual = gamma()
    local state = probe_left>0 and 'probe' or opts.mode
    local info = ('Ambient Gamma | %s | %s | %s\n%s | Gamma %s\nReads %d | Processes %d | Writes %d'):format(
        state,origin,level,transfer~='' and transfer or mode,
        actual and ('%.3f'):format(actual) or 'N/A',reads,launches,writes)
    if job and not lux then info=info..'\nReading macOS sensor...'
    elseif detail then info=info..'\n'..detail end
    mp.osd_message(info,5)
    msg.info(info:gsub('\n',' | '):sub(1,300))
end
local function refresh()
    if not loaded or mode~='sdr' then return end
    cancel()
    if last_written and not same(last_written,gamma()) then baseline,last_written=nil,nil end
    if not last_written then initial_gamma=gamma() end
    manual,detail = false,nil
    sample('refresh')
end
mp.register_script_message('gamma-auto-status',status)
mp.register_script_message('gamma-auto-retry',refresh)
mp.register_script_message('gamma-auto-mode',function(name)
    if not modes[name] then msg.warn('Use quiet, paused or live'); return end
    cancel()
    opts.mode=name
    if active() then
        detail=nil
        if name=='live' then sample('live')
        elseif mp.get_property_native('pause',false) then schedule(0.5,'pause') end
    end
    msg.info('Mode: '..name)
end)
mp.register_script_message('gamma-auto-probe',function()
    if not active() then return end
    cancel()
    probe_left=6
    detail='Probe: gamma held'
    sample('probe')
end)
