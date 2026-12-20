// SSimDownscaler Hermite Nonlinear v2.1, derived from SSimDownscaler.glsl.
// mpv gpu-next / libplacebo, intended for SDR with the following settings
//   dscale=hermite
//   correct-downscaling=yes
//   linear-downscaling=no
// The main scaler supplies the first moment. Keep both moments in its
// working RGB space. No transfer conversion or global RGB clipping here.
// Use only one SSIM downscaler. Both axes must shrink after pre-scaling.
// Set in mpv.conf with glsl-shader-opts-append=ssim_ar=0.85
// 0.0 bypasses only the local limiter. 1.0 strictly limits each channel
// to the local 3x3 Hermite range. Gain and noise stay in pass 3.

//!PARAM ssim_ar
//!DESC SSIM downscaler local anti-ringing strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.85

//!HOOK POSTKERNEL
//!BIND HOOKED
//!BIND PREKERNEL
//!SAVE HNV2_Y
//!WIDTH PREKERNEL.w
//!HEIGHT HOOKED.h
//!WHEN PREKERNEL.w HOOKED.w > PREKERNEL.h HOOKED.h > *
//!COMPONENTS 3
//!DESC SSIM Hermite NL 1/4 - vertical second moment

float hn_weight_y(float d) {
    float a = min(abs(d), 1.0);
    return (1.0-a) * (1.0-a) * (1.0+2.0*a);
}

vec4 hook() {
    // The reference crop is fractional. A MAIN prescaler changes the
    // backing texture size relative to the rounded reference dimensions.
    float span = input_size.y * (PREKERNEL_size.y / max(floor(input_size.y + 0.5), 1.0));
    float radius = max(span / HOOKED_size.y, 1.0);
    float center = PREKERNEL_pos.y * span + PREKERNEL_off.y - 0.5;
    ivec2 last = textureSize(PREKERNEL_raw, 0) - ivec2(1);
    int x = clamp(int(PREKERNEL_pos.x * PREKERNEL_size.x), 0, last.x);
    int start = int(ceil(center - radius));
    int stop = int(floor(center + radius));
    vec3 sum = vec3(0.0);
    float norm = 0.0;
    for (int i = start; i <= stop; ++i) {
        float w = hn_weight_y((float(i) - center) / radius);
        // Square individual samples before filtering. No horizontal blend.
        ivec2 p = ivec2(x, clamp(i, 0, last.y));
        vec3 v = texelFetch(PREKERNEL_raw, p, 0).rgb * PREKERNEL_mul;
        sum += w * v * v;
        norm += w;
    }
    return vec4(sum / max(norm, 1e-8), 1.0);
}

//!HOOK POSTKERNEL
//!BIND HOOKED
//!BIND PREKERNEL
//!BIND HNV2_Y
//!SAVE HNV2_M2
//!WHEN PREKERNEL.w HOOKED.w > PREKERNEL.h HOOKED.h > *
//!COMPONENTS 3
//!DESC SSIM Hermite NL 2/4 - horizontal second moment

float hn_weight_x(float d) {
    float a = min(abs(d), 1.0);
    return (1.0-a) * (1.0-a) * (1.0+2.0*a);
}

vec4 hook() {
    float span = input_size.x * (PREKERNEL_size.x / max(floor(input_size.x + 0.5), 1.0));
    float radius = max(span / HOOKED_size.x, 1.0);
    float center = HNV2_Y_pos.x * span + PREKERNEL_off.x - 0.5;
    ivec2 last = textureSize(HNV2_Y_raw, 0) - ivec2(1);
    int y = clamp(int(HNV2_Y_pos.y * HNV2_Y_size.y), 0, last.y);
    int start = int(ceil(center - radius));
    int stop = int(floor(center + radius));
    vec3 sum = vec3(0.0);
    float norm = 0.0;
    for (int i = start; i <= stop; ++i) {
        float w = hn_weight_x((float(i) - center) / radius);
        ivec2 p = ivec2(clamp(i, 0, last.x), y);
        sum += w * texelFetch(HNV2_Y_raw, p, 0).rgb * HNV2_Y_mul;
        norm += w;
    }
    return vec4(sum / max(norm, 1e-8), 1.0);
}

//!HOOK POSTKERNEL
//!BIND HOOKED
//!BIND HNV2_M2
//!SAVE HNV2_CORR
//!WHEN PREKERNEL.w HOOKED.w > PREKERNEL.h HOOKED.h > *
//!COMPONENTS 4
//!DESC SSIM Hermite NL 3/4 - local contrast

#define HN_MAX_GAIN 2.0
#define HN_NOISE (10.0 / (255.0 * 255.0))

vec4 hook() {
    const vec3 weights = vec3(0.25, 0.50, 0.25);
    const vec3 channel = vec3(0.2126, 0.7152, 0.0722);
    vec3 ref = HOOKED_tex(HOOKED_pos).rgb;
    vec3 meanDiff = vec3(0.0);
    vec3 diffSq = vec3(0.0);
    vec3 lost = vec3(0.0);
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float w = weights[x+1] * weights[y+1];
            vec2 p = HOOKED_pos + vec2(x, y) * HOOKED_pt;
            vec3 v = HOOKED_tex(p).rgb;
            vec3 d = v - ref;
            meanDiff += w * d;
            diffSq += w * d * d;
            lost += w * (HNV2_M2_tex(p).rgb - v * v);
        }
    }
    // Hermite weights are nonnegative, so E[X^2] - E[X]^2 >= 0.
    // Ignore negative residuals from rounding instead of amplifying them.
    float low = dot(channel, max(diffSq - meanDiff * meanDiff, vec3(0.0)));
    float extra = dot(channel, max(lost, vec3(0.0)));
    float gain = min(max(HN_MAX_GAIN, 1.0), sqrt(1.0 + extra / (low + HN_NOISE)));
    float g = gain - 1.0;
    // Packing the product allows bilinear interpolation in pass 4.
    return vec4(g * (ref + meanDiff), g);
}

//!HOOK POSTKERNEL
//!BIND HOOKED
//!BIND HNV2_CORR
//!WHEN PREKERNEL.w HOOKED.w > PREKERNEL.h HOOKED.h > *
//!DESC SSIM Hermite NL 4/4 - reconstruction and local anti-ringing

vec4 hook() {
    vec4 base = HOOKED_tex(HOOKED_pos);
    // Four bilinear samples integrate the separable [1 2 1] / 4 kernel.
    vec2 d = 0.5 * HNV2_CORR_pt;
    vec2 p = HNV2_CORR_pos;
    vec4 c = 0.25 * (HNV2_CORR_tex(p + d) + HNV2_CORR_tex(p - d)
                   + HNV2_CORR_tex(p + vec2(d.x, -d.y))
                   + HNV2_CORR_tex(p + vec2(-d.x, d.y)));
    vec3 result = base.rgb + (base.rgb * c.a - c.rgb);
    vec3 lo = base.rgb;
    vec3 hi = base.rgb;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) continue;
            vec3 v = HOOKED_tex(HOOKED_pos + vec2(x, y) * HOOKED_pt).rgb;
            lo = min(lo, v);
            hi = max(hi, v);
        }
    }
    float ar = clamp(ssim_ar, 0.0, 1.0);
    return vec4(mix(result, clamp(result, lo, hi), ar), base.a);
}
