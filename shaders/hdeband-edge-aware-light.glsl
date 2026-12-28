// Lighter preset for ArtCNN Quality. Only the default hdb_strength is changed.
// Edge-aware hdeband
// Matched v5 pipeline. Protect thin lines using opposite rays and monotonicity checks before scaling.
// Place before either luma or chroma reconstruction. Use deband=no in mpv.
// Only a direction compatible with its outer endpoints can contribute.
// Original hdeband by an3223 — https://github.com/AN3223/dotfiles/blob/master/.config/mpv/shaders/hdeband.glsl
// Adapted parts retain their upstream licenses. See LICENSES/SOURCES.md.

//!PARAM hdb_strength
//!DESC Overall debanding strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.45

//!PARAM hdb_chroma
//!DESC Chroma strength multiplier
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.65

//!PARAM hdb_range
//!DESC Soft difference scale in 8-bit signal units
//!TYPE float
//!MINIMUM 0.25
//!MAXIMUM 10.0
3.5

//!PARAM hdb_steps
//!DESC Number of distances per ray (4..10, chroma capped at 8)
//!TYPE int
//!MINIMUM 4
//!MAXIMUM 10
10

//!HOOK LUMA
//!HOOK CHROMA
//!HOOK RGB
//!BIND HOOKED
//!DESC Edge-aware hdeband
//!WHEN hdb_strength 0 >

#if defined(CHROMA_raw)
#define HDV vec2
#define HDC xy
#define HD_ALL(x) all(greaterThan(x, HDV(0.0)))
#define HD_DIFFER(x,y) any(notEqual(x, y))
#define HD_CAP 8
#elif defined(LUMA_raw)
#define HDV float
#define HDC x
#define HD_ALL(x) ((x)>0.0)
#define HD_DIFFER(x,y) ((x)!=(y))
#define HD_CAP 10
#else
#define HDV vec3
#define HDC xyz
#define HD_ALL(x) all(greaterThan(x, HDV(0.0)))
#define HD_DIFFER(x,y) any(notEqual(x, y))
#define HD_CAP 10
#endif

vec4 hook() {
    ivec2 last = textureSize(HOOKED_raw, 0) - 1;
    ivec2 q = clamp(ivec2(HOOKED_pos * HOOKED_size), ivec2(0), last);
    vec4 src = texelFetch(HOOKED_raw, q, 0) * HOOKED_mul;
    float amount = clamp(hdb_strength, 0.0, 1.0);
#ifdef CHROMA_raw
    amount *= clamp(hdb_chroma, 0.0, 1.0);
    if (amount <= 0.0) return src;
#endif
    HDV center = src.HDC;
    const ivec2 axes[4] = ivec2[4](ivec2(1,0), ivec2(0,1), ivec2(1,1), ivec2(1,-1));
    // Dense close samples reduce aliasing. Wider bins get more weight,
    // tapering at the far end. Offsets are measured in plane texels.
    const int off[10] = int[10](1,2,3,4,6,8,11,15,20,26);
    const float weights[10] = float[10](1.0,1.0,1.0,1.4,1.8,2.1,2.6,2.9,2.5,1.7);
    HDV sum = HDV(0.0);
    HDV norm = HDV(0.0);
    float k = 255.0 / max(hdb_range, 0.25);
    int n = clamp(hdb_steps,4,HD_CAP);
    for (int d=0; d<4; ++d) {
        // Fetch the outermost pair first. Two level ends mean that the line is
        // either flat or not monotonic, and two ends on the same side of the
        // center mean that there is an extremum between them. Such an axis
        // contributes nothing, so its remaining fetches can be skipped.
        ivec2 outer = axes[d] * off[n-1];
        HDV fa = texelFetch(HOOKED_raw, clamp(q-outer,ivec2(0),last), 0).HDC * HOOKED_mul - center;
        HDV fb = texelFetch(HOOKED_raw, clamp(q+outer,ivec2(0),last), 0).HDC * HOOKED_mul - center;
        if (!HD_DIFFER(sign(fa), sign(fb))) continue;
        // If the two ends coincide or both depart from the centre on the
        // same side, this component cannot contribute on this axis.
        HDV blocked = step(HDV(0.0),-abs(sign(fa)-sign(fb)));
        HDV a0 = HDV(0.0), b0 = HDV(0.0);
        HDV rise = HDV(0.0), fall = HDV(0.0);
        HDV total = HDV(0.0), samples = HDV(0.0);
        for (int i=0; i<n; ++i) {
            HDV a = fa, b = fb;
            if (i<n-1) {
                ivec2 delta = axes[d] * off[i];
                a = texelFetch(HOOKED_raw, clamp(q-delta,ivec2(0),last), 0).HDC * HOOKED_mul - center;
                b = texelFetch(HOOKED_raw, clamp(q+delta,ivec2(0),last), 0).HDC * HOOKED_mul - center;
            }
            // Signed increments from the negative end towards the positive.
            // If both signs have occurred, later samples cannot restore
            // monotonicity. Stop when every channel has been disqualified.
            HDV da = a0-a, db = b-b0;
            rise = max(rise,max(da,db));
            fall = max(fall,-min(da,db));
            if (HD_ALL(max(blocked,min(rise,fall)))) break;
            // The outermost pair needs plateau support. A new level
            // may otherwise bleed in from a single distant pixel.
            HDV activeRun = step(max(abs(da),abs(db)), HDV(0.0));
            if (i<n-1) activeRun = mix(HDV(0.5),HDV(1.0),activeRun);
            HDV r = max(abs(a),abs(b)) * k;
            HDV gate = exp(-r*r);
            HDV w = weights[i] * activeRun * gate;
            total += (a+b) * w * sqrt(gate);
            samples += w;
            a0 = a;
            b0 = b;
        }
        // Unchanged axes do not dilute the correction across a band.
        HDV good = step(min(rise,fall),HDV(0.0)) * step(HDV(1e-6),max(rise,fall));
        good *= HDV(1.0)-blocked;
        sum += good * total;
        norm += good * samples;
    }
    // Bound the influence of isolated weak evidence. Adding a weighted
    // difference preserves a constant input before framebuffer rounding.
    src.HDC = center + 0.5 * amount * sum / max(norm, HDV(5.0));
    return src;
}
