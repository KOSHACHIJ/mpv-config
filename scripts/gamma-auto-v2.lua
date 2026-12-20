-- gamma-auto v2.0
-- Ambient-light SDR gamma compensation for mpv.
local mp = require 'mp'

local LUX_MIN, LUX_MAX = 16, 256
local GAMMA_MIN, GAMMA_MAX = 1.0, 1.2
local INTERVAL = 0.1
local TAU = 0.8 -- ~95% convergence in 2.4 seconds
local EPSILON = 0.005
local LOG_MIN = math.log(LUX_MIN)
local LOG_RANGE = math.log(LUX_MAX) - LOG_MIN

local lux, transfer, current, last_time
local owned = false
local timer

local function valid_lux(v)
    return type(v) == 'number' and v >= 0 and v < math.huge
end

local function lux_to_gamma(v)
    v = math.max(LUX_MIN, math.min(LUX_MAX, v))
    return GAMMA_MIN + (GAMMA_MAX - GAMMA_MIN)
        * (math.log(v) - LOG_MIN) / LOG_RANGE
end

local function apply(v, force)
    local actual = mp.get_property_number('gamma-factor', 1.0)
    if force or math.abs(actual - v) >= EPSILON then
        mp.set_property_number('gamma-factor', v)
        owned = true
    end
end

local function reset()
    timer:stop()
    if owned then apply(1.0, true) end
    owned = false
    current, last_time = nil, nil
end

local function tick()
    if not valid_lux(lux) or not transfer then
        reset()
        return
    end
    if transfer == 'pq' or transfer == 'hlg' then
        reset()
        if mp.get_property_number('gamma-factor', 1.0) ~= 1.0 then
            apply(1.0, true)
        end
        return
    end
    local target = lux_to_gamma(lux)
    local now = mp.get_time()
    current = current or mp.get_property_number('gamma-factor', 1.0)
    local dt = last_time and math.max(0, now - last_time) or INTERVAL
    last_time = now
    current = current + (target - current) * (1 - math.exp(-dt / TAU))
    if math.abs(target - current) <= EPSILON then
        current = target
        if math.abs(mp.get_property_number('gamma-factor', 1.0) - target) > 0.0001 then
            apply(target, true)
        end
        timer:stop()
        last_time = nil
    else
        apply(current, false)
    end
end

timer = mp.add_periodic_timer(INTERVAL, tick)
timer:stop()

local function update()
    if not transfer or not valid_lux(lux) then
        reset()
        return
    end
    if transfer == 'pq' or transfer == 'hlg' then
        tick()
        return
    end
    if not timer:is_enabled() then
        current = mp.get_property_number('gamma-factor', 1.0)
        last_time = mp.get_time()
        timer:resume()
    end
end

mp.observe_property('ambient-light', 'number', function(_, value)
    lux = value
    update()
end)
mp.observe_property('video-params/gamma', 'string', function(_, value)
    transfer = value
    update()
end)
mp.register_event('end-file', function()
    transfer = nil
    reset()
end)
mp.register_event('shutdown', reset)
