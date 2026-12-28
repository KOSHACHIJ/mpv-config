-- Ambient gamma for SDR on Apple Silicon
-- Keep the current correction between SDR files. Apply neutral gamma on PQ/HLG.
-- Quiet mode reuses fresh measurements, then samples on file start or pause.
-- A manual change takes precedence until the next file or an explicit refresh.
-- Original mpv transfer curve — https://github.com/mpv-player/mpv/blob/master/TOOLS/lua/gamma-auto.lua
-- DisplayServices API reference — https://github.com/Hammerspoon/hammerspoon/blob/master/extensions/brightness/libbrightness.m
-- ALS API reference — https://github.com/alin23/mac-utils/blob/main/ALS.swift
-- Adapted parts retain their upstream licenses.
-- See LICENSES/SOURCES.md in the mpv configuration folder.

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local opts = {mode='quiet', source='auto', interval=15, threshold=0.01, cache_ttl=120,
              lux_min=16, lux_max=256, gamma_min=1.0, gamma_max=1.2}
require('mp.options').read_options(opts,'ambient-gamma')

-- cache_ttl is in seconds. Zero disables reuse on file start. Pause and refresh bypass it.
-- The gamma-auto-* messages are stable so existing input bindings keep working.
local modes = {quiet=true, paused=true, live=true}
local sources = {auto=true, mpv=true, macos=true, diag=true, jxa=true}
local PAUSE_DELAY, START_DELAY, TRANSFER_TIMEOUT = 0.5, 0.25, 0.5
local READER_TIMEOUT, PROBE_COUNT, PROBE_DELAY = 3, 6, 2
local MAX_CACHE_AGE, MAX_INTERVAL = 1800, 300
if not modes[opts.mode] then
    msg.warn('Unknown mode. Using quiet.')
    opts.mode = 'quiet'
end
local function limit(x,lo,hi,default)
    if type(x) ~= 'number' or x ~= x or math.abs(x) == math.huge then return default end
    return math.max(lo,math.min(hi,x))
end
opts.cache_ttl = limit(opts.cache_ttl,0,MAX_CACHE_AGE,120)
opts.interval = limit(opts.interval,5,MAX_INTERVAL,15)
opts.threshold = limit(opts.threshold,0.001,0.10,0.01)
opts.lux_min = limit(opts.lux_min,0.01,100000,16)
opts.lux_max = limit(opts.lux_max,0.1,200000,256)
opts.gamma_min = limit(opts.gamma_min,0.1,2,1.0)
opts.gamma_max = limit(opts.gamma_max,0.1,2,1.2)
if opts.lux_max <= opts.lux_min then opts.lux_min, opts.lux_max = 16,256 end
if not sources[opts.source] then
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

local loaded, manual = false, false
local transfer, mode, origin = '', 'idle', 'N/A'
local lux, recent, detail
local baseline, written, expected
local poll, job, reason, wait_transfer
local preferred, failed, probe_left = 'diag', 0, 0
local launches, writes, reads = 0, 0, 0
local paused = mp.get_property_native('pause', false)
local EPS = 0.0001

local function gamma() return mp.get_property_number('gamma-factor') end
local function same(a,b) return a and b and math.abs(a-b) < EPS end
local function active() return loaded and mode=='sdr' and not manual end
local function permitted()
    return reason~='pause' or mp.get_property_native('pause',false)
end
local function cancel()
    if poll then poll:kill(); poll=nil end
    if wait_transfer then wait_transfer:kill(); wait_transfer=nil end
    local old=job
    job,reason,probe_left=nil,nil,0
    if old then
        if old.timeout then old.timeout:kill() end
        if old.handle then mp.abort_async_command(old.handle) end
    end
end

-- Only restore a value that the script still owns. A profile or user
-- changing gamma-factor invalidates ownership, even while a file loads.
local function release()
    baseline,written,expected=nil,nil,nil
end
local function restore()
    if baseline then
        local actual=gamma()
        if same(actual,written) and not same(actual,baseline) then
            local ok,err=mp.set_property_number('gamma-factor',baseline)
            if ok then writes=writes+1
            else msg.warn('Could not restore gamma-factor: '..tostring(err)) end
        end
    end
    release()
end
local function hold(why)
    cancel()
    release()
    manual,detail,recent=true,why,nil
end
local function check_external(actual)
    if actual and expected and not same(actual,expected) then
        hold('Manual gamma until next file')
        return true
    end
    return false
end
local function apply(value,actual)
    if not actual then hold('gamma-factor unavailable'); return end
    if same(actual,value) then return end
    local ok,err=mp.set_property_number('gamma-factor',value)
    if ok then
        baseline=baseline or actual
        written,expected=value,value
        writes=writes+1
    else
        msg.warn('Could not set gamma-factor: '..tostring(err))
        hold('gamma-factor write failed')
    end
end
local function native_lux()
    if prefer_mpv then return lux_number(mp.get_property_number('ambient-light')) end
end
local function age()
    if recent then return math.max(0,mp.get_time()-recent.time) end
    return math.huge
end
local function accept(v,via)
    local actual=gamma()
    if check_external(actual) then return end
    if not actual then hold('gamma-factor unavailable'); return end
    local goal=target_for(v)
    -- Keep the last APPLIED value as well as the last sensor reading.
    -- Reopening a file must not turn a sub-threshold change into a write.
    if not lux or reason=='refresh' or math.abs(goal-actual)+EPS >= opts.threshold then
        apply(goal,actual)
    end
    if manual then return end
    lux,origin,detail,failed=v,via,nil,0
    recent={lux=v,origin=via,time=mp.get_time(),applied=expected or actual}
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
            local err_text = r and (r.error_string ~= '' and r.error_string or r.status) or err
            finish(nil,nil,kind..' failed ('..tostring(err_text or '?')..')')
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
    ticket.timeout = mp.add_timeout(READER_TIMEOUT,function()
        if job ~= ticket then return end
        if ticket.handle then mp.abort_async_command(ticket.handle) end
        finish(nil,nil,kind..' timed out')
    end)
end

local sample
local function schedule(delay,why)
    if not active() then return end
    if poll then poll:kill() end
    reason=why
    local timer
    timer=mp.add_timeout(delay,function()
        if poll~=timer then return end
        poll=nil
        if active() and permitted() then sample(why) end
    end)
    poll=timer
end
local function complete(v,via,why)
    if not active() or not permitted() then return end
    reads=reads+1
    if probe_left>0 then
        probe_left=probe_left-1
        if v then lux,origin=v,via else lux,origin=nil,'N/A' end
        if probe_left>0 then
            detail='Probe: gamma held'
            schedule(PROBE_DELAY,'probe')
            return
        end
        detail='Probe done: gamma held'
    elseif v then
        accept(v,via)
    else
        failed=failed+1
        if failed==1 then msg.warn('No lux reading: '..why) end
        if recent and age()<MAX_CACHE_AGE and failed==1 and same(gamma(),recent.applied) then
            lux,origin,detail=recent.lux,recent.origin,'Last reading: '..why
        else
            lux,origin,detail,recent=nil,'N/A',why,nil
            restore()
            expected=gamma()
        end
    end
    reason=nil
    if active() and opts.mode=='live' then
        schedule(math.min(MAX_INTERVAL,opts.interval*2^math.min(failed,4)),'live')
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
    local actual=gamma()
    local elapsed=age()
    local continuous=recent and same(actual,recent.applied)
    expected=actual
    paused=mp.get_property_native('pause',false)
    if continuous then
        lux,origin=recent.lux,recent.origin
    end
    if opts.mode=='paused' then
        if not continuous then restore(); expected=gamma() end
        detail='Waiting for pause or manual refresh'
        if paused then schedule(PAUSE_DELAY,'pause') end
        return
    end
    local ttl=opts.mode=='live' and math.min(opts.cache_ttl,opts.interval) or opts.cache_ttl
    if recent and failed==0 and elapsed<ttl then
        lux,origin=recent.lux,recent.origin
        if not continuous then apply(recent.applied,actual) end
        if not active() then return end
        detail='Cached measurement'
        if opts.mode=='live' then schedule(opts.interval-elapsed,'live') end
        return
    end
    -- Retain the current value while a fresh sample is pending. Never
    -- write an expired reading back after HDR or idle.
    if continuous and mac and not native_lux() then
        detail='Updating previous measurement'
        schedule(START_DELAY,'start')
    else
        sample('start')
    end
end

local function refresh_mode()
    if not loaded then return end
    transfer=mp.get_property('video-params/gamma','')
    local new=classify(transfer)
    local waiting=transfer=='' and mp.get_property('vid','auto')~='no'
    if waiting then new='waiting' end
    if new==mode then return end
    cancel()
    lux,origin,detail=nil,'N/A',nil
    mode=new
    if written and not same(gamma(),written) then release(); recent=nil end
    if mode=='waiting' then
        -- file-loaded can precede the first decoded frame. Do not pulse
        -- back to the original gamma while the new transfer is unknown.
        detail='Waiting for video parameters'
        local timer
        timer=mp.add_timeout(TRANSFER_TIMEOUT,function()
            if timer~=wait_transfer or not loaded then return end
            wait_transfer=nil
            if mp.get_property('video-params/gamma','')~='' then refresh_mode()
            else restore() end
        end)
        wait_transfer=timer
    elseif mode=='hdr' then
        manual=false
        origin='HDR'
        apply(1.0,gamma())
    elseif mode=='sdr' then
        if not manual then start_sdr() end
    else
        restore()
        detail='No supported video transfer'
    end
end
mp.observe_property('video-params/gamma','string',refresh_mode)
mp.observe_property('pause','bool',function()
    local now=mp.get_property_native('pause',false)
    if now==paused then return end
    paused=now
    if not active() or opts.mode=='live' or probe_left>0 then return end
    if not paused then
        if reason=='pause' then cancel() end
    elseif not job and not poll then
        schedule(PAUSE_DELAY,'pause')
    end
end)
mp.observe_property('gamma-factor','number',function()
    local actual=gamma()
    if active() then
        check_external(actual)
    elseif written and actual and not same(actual,written) then
        release()
        recent=nil
    end
end)

-- on_unload and end-file can both fire for the same item. Neither is
-- evidence that the playlist stopped. Only idle and shutdown end ownership.
local function finish_file()
    loaded=false
    cancel()
    transfer,mode,origin='','idle','N/A'
    lux,manual,detail=nil,false,nil
end
local function end_session()
    finish_file()
    restore()
    recent,failed=nil,0
end
mp.register_event('file-loaded',function()
    cancel()
    launches,writes,reads=0,0,0
    loaded,manual,mode=true,false,'loading'
    refresh_mode()
end)
mp.register_event('playback-restart',refresh_mode)
mp.add_hook('on_unload',50,finish_file)
mp.register_event('end-file',finish_file)
mp.observe_property('idle-active','bool',function(_,idle)
    if idle and mp.get_property_native('idle-active',false) then end_session() end
end)
mp.register_event('shutdown',end_session)

local function status()
    local level=lux and ('%.1f lx'):format(lux) or (mode=='hdr' and 'off' or 'N/A')
    local actual=gamma()
    local state=probe_left>0 and 'probe' or opts.mode
    local info=('Ambient Gamma | %s | %s | %s\n%s | Gamma %s\nReads %d | Processes %d | Writes %d'):format(
        state,origin,level,transfer~='' and transfer or mode,
        actual and ('%.3f'):format(actual) or 'N/A',reads,launches,writes)
    if job then info=info..'\nReading macOS sensor...'
    elseif detail then info=info..'\n'..detail end
    if active() and recent and probe_left==0 then
        info=info..('\nLast applied measurement: %d s ago'):format(math.floor(age()))
    end
    mp.osd_message(info,5)
    msg.info(info:gsub('\n',' | '):sub(1,300))
end
local function refresh()
    if not loaded or mode~='sdr' then return end
    cancel()
    local actual=gamma()
    if written and not same(written,actual) then release(); recent=nil end
    expected=actual
    manual,detail=false,nil
    sample('refresh')
end
mp.register_script_message('gamma-auto-status',status)
mp.register_script_message('gamma-auto-retry',refresh)
mp.register_script_message('gamma-auto-mode',function(name)
    if not modes[name] then msg.warn('Use quiet, paused or live'); return end
    opts.mode=name
    if active() then
        cancel()
        detail=nil
        if name=='live' then sample('live')
        elseif mp.get_property_native('pause',false) then schedule(PAUSE_DELAY,'pause')
        elseif name=='paused' then detail='Waiting for pause or manual refresh'
        elseif not lux then sample('start') end
    end
    msg.info('Mode: '..name)
end)
mp.register_script_message('gamma-auto-probe',function()
    if not active() then return end
    cancel()
    probe_left=PROBE_COUNT
    detail='Probe: gamma held'
    sample('probe')
end)
