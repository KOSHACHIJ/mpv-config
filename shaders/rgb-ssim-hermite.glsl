// RGB downscaling • SSIM Hermite
// Revised 2026-12-23. Use a separate MAIN pass for reduction and keep sample pitch independent of kernel width.
// SSimDownscaler by igv — https://gist.github.com/igv/36508af3ffc84410fe39761d6969be10
// This version inherits the respective licenses of its upstream components.

// The reduction is self-contained. ssim_strength=0 selects plain Hermite.
// Do not combine with the optional POSTKERNEL versions.

//!PARAM ssim_radius
//!DESC Hermite width multiplier on shrinking axes (source RGB only)
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 1.5
1.05

//!PARAM ssim_ar
//!DESC SSIM Hermite local limiter (source downscale)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.85

//!PARAM ssim_strength
//!DESC SSIM Hermite contrast recovery (source downscale)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
1.0

//!DESC [RGB SSIM Hermite] 1/4 - base
//!HOOK MAIN
//!BIND HOOKED
//!SAVE ACXRGBBase
//!COMPONENTS 4
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength 0 > *

// Consecutive positive Hermite weights can share a linear texture fetch.
// The support widens with the reduction ratio, including reductions past 2:1.
vec2 acx_pair(float delta, float invRadius) {
    vec2 t = max(1.0 - abs(vec2(delta, delta+1.0)) * invRadius, vec2(0.0));
    vec2 w = t*t*(3.0-2.0*t);
    float z = w.x + w.y;
    return vec2(z, w.y / max(z, 1e-12));
}

vec4 hook() {
    vec2 pitch = max(HOOKED_size / target_size, vec2(1.0));
    vec2 radius = mix(pitch, pitch * ssim_radius, greaterThan(pitch,vec2(1.0)));
    vec2 invR = 1.0 / radius;
    vec2 center = floor(HOOKED_pos * target_size) * pitch + (0.5*pitch-0.5);
    ivec2 start = ivec2(floor(center-radius))+1;
    ivec2 stop = ivec2(ceil(center+radius));
    vec4 sum = vec4(0.0);
    float norm = 0.0;
    for (int y=start.y; y<stop.y; y+=2) {
        vec2 wy = acx_pair(float(y)-center.y, invR.y);
        float v = (float(y)+0.5+wy.y)*HOOKED_pt.y;
        for (int x=start.x; x<stop.x; x+=2) {
            vec2 wx = acx_pair(float(x)-center.x, invR.x);
            float u = (float(x)+0.5+wx.y)*HOOKED_pt.x;
            float w = wx.x * wy.x;
            sum += w * HOOKED_tex(vec2(u,v));
            norm += w;
        }
    }
    return sum / max(norm, 1e-12);
}

//!DESC [RGB SSIM Hermite] 2/4 - lost variance
//!HOOK MAIN
//!BIND HOOKED
//!BIND ACXRGBBase
//!SAVE ACXRGBLoss
//!COMPONENTS 1
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength 0 > *

// Compute E[(X-mean)^2] around the filtered RGB value in float. This avoids
// subtracting two nearly equal fp16 moments on flat/bright highlights.
// Reduce to one scalar here because the SSIM gain is shared across RGB.
vec4 hook() {
    const vec3 channel = vec3(0.2126, 0.7152, 0.0722);
    ivec2 id = ivec2(ACXRGBBase_pos * ACXRGBBase_size);
    vec3 mu = texelFetch(ACXRGBBase_raw, id, 0).rgb * ACXRGBBase_mul;
    vec2 pitch = max(HOOKED_size / ACXRGBBase_size, vec2(1.0));
    vec2 radius = mix(pitch, pitch * ssim_radius, greaterThan(pitch,vec2(1.0)));
    vec2 invR = 1.0 / radius;
    vec2 center = vec2(id) * pitch + (0.5*pitch-0.5);
    ivec2 start = ivec2(floor(center-radius))+1;
    ivec2 stop = ivec2(ceil(center+radius));
    ivec2 last = textureSize(HOOKED_raw, 0)-1;
    float sum = 0.0, norm = 0.0;
    for (int y=start.y; y<stop.y; ++y) {
        float ty = max(1.0 - abs(float(y)-center.y)*invR.y, 0.0);
        float wy = ty*ty*(3.0-2.0*ty);
        for (int x=start.x; x<stop.x; ++x) {
            float tx = max(1.0 - abs(float(x)-center.x)*invR.x, 0.0);
            float w = wy*tx*tx*(3.0-2.0*tx);
            ivec2 p = clamp(ivec2(x,y), ivec2(0), last);
            vec3 d = texelFetch(HOOKED_raw, p, 0).rgb * HOOKED_mul - mu;
            sum += w * dot(channel, d*d);
            norm += w;
        }
    }
    return vec4(sum / max(norm, 1e-12), 0.0, 0.0, 1.0);
}

//!DESC [RGB SSIM Hermite] 3/4 - local contrast
//!HOOK MAIN
//!BIND ACXRGBBase
//!BIND ACXRGBLoss
//!SAVE ACXRGBCorr
//!COMPONENTS 4
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength 0 > *

#define HN_MAX_GAIN 2.0
#define HN_NOISE (10.0 / (255.0 * 255.0))

vec4 hook() {
    const vec3 weights = vec3(0.25, 0.50, 0.25);
    const vec3 channel = vec3(0.2126, 0.7152, 0.0722);
    vec3 ref = ACXRGBBase_tex(ACXRGBBase_pos).rgb;
    vec3 meanDiff = vec3(0.0);
    vec3 diffSq = vec3(0.0);
    float lost = 0.0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float w = weights[x+1] * weights[y+1];
            vec2 p = ACXRGBBase_pos + vec2(x, y) * ACXRGBBase_pt;
            vec3 v = ACXRGBBase_tex(p).rgb;
            vec3 d = v - ref;
            meanDiff += w * d;
            diffSq += w * d * d;
            lost += w * ACXRGBLoss_tex(p).r;
        }
    }
    float low = dot(channel, max(diffSq - meanDiff * meanDiff, vec3(0.0)));
    float extra = max(lost, 0.0);
    float gain = min(max(HN_MAX_GAIN, 1.0), sqrt(1.0 + extra / (low + HN_NOISE)));
    float g = gain - 1.0;
    // Packing the product allows bilinear interpolation in pass 4.
    return vec4(g * (ref + meanDiff), g);
}

//!DESC [RGB SSIM Hermite] 4/4 - reconstruction and anti-ringing
//!HOOK MAIN
//!BIND ACXRGBBase
//!BIND ACXRGBCorr
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength 0 > *

vec4 hook() {
    vec4 base = ACXRGBBase_tex(ACXRGBBase_pos);
    // Four bilinear samples integrate the separable [1 2 1] / 4 kernel.
    vec2 d = 0.5 * ACXRGBCorr_pt;
    vec2 p = ACXRGBCorr_pos;
    vec4 c = 0.25 * (ACXRGBCorr_tex(p + d) + ACXRGBCorr_tex(p - d)
                   + ACXRGBCorr_tex(p + vec2(d.x, -d.y))
                   + ACXRGBCorr_tex(p + vec2(-d.x, d.y)));
    vec3 result = base.rgb + (base.rgb * c.a - c.rgb);
    vec3 lo = base.rgb;
    vec3 hi = base.rgb;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) continue;
            vec3 v = ACXRGBBase_tex(ACXRGBBase_pos + vec2(x, y) * ACXRGBBase_pt).rgb;
            lo = min(lo, v);
            hi = max(hi, v);
        }
    }
    float ar = clamp(ssim_ar, 0.0, 1.0);
    vec3 limited = mix(result, clamp(result, lo, hi), ar);
    return vec4(mix(base.rgb, limited, ssim_strength), base.a);
}

//!DESC [RGB SSIM Hermite] base only (strength zero)
//!HOOK MAIN
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength ! *

// Consecutive positive Hermite weights can share a linear texture fetch.
// The support widens with the reduction ratio, including reductions past 2:1.
vec2 acx_pair(float delta, float invRadius) {
    vec2 t = max(1.0 - abs(vec2(delta, delta+1.0)) * invRadius, vec2(0.0));
    vec2 w = t*t*(3.0-2.0*t);
    float z = w.x + w.y;
    return vec2(z, w.y / max(z, 1e-12));
}

vec4 hook() {
    vec2 pitch = max(HOOKED_size / target_size, vec2(1.0));
    vec2 radius = mix(pitch, pitch * ssim_radius, greaterThan(pitch,vec2(1.0)));
    vec2 invR = 1.0 / radius;
    vec2 center = floor(HOOKED_pos * target_size) * pitch + (0.5*pitch-0.5);
    ivec2 start = ivec2(floor(center-radius))+1;
    ivec2 stop = ivec2(ceil(center+radius));
    vec4 sum = vec4(0.0);
    float norm = 0.0;
    for (int y=start.y; y<stop.y; y+=2) {
        vec2 wy = acx_pair(float(y)-center.y, invR.y);
        float v = (float(y)+0.5+wy.y)*HOOKED_pt.y;
        for (int x=start.x; x<stop.x; x+=2) {
            vec2 wx = acx_pair(float(x)-center.x, invR.x);
            float u = (float(x)+0.5+wx.y)*HOOKED_pt.x;
            float w = wx.x * wy.x;
            sum += w * HOOKED_tex(vec2(u,v));
            norm += w;
        }
    }
    return sum / max(norm, 1e-12);
}
