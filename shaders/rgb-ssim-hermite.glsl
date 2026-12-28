// RGB SSIM Hermite • v5.1 single-dispatch downscaler for mpv gpu-next
// Derived from rgb-ssim-hermite.glsl and SSimDownscaler by igv.
// https://gist.github.com/igv/36508af3ffc84410fe39761d6969be10
// Adapted parts retain their upstream licenses. See LICENSES/SOURCES.md.
// Replace the RGB downscaler only. Use one MAIN downscaler at a time.
// With positive strength each 16x16 tile has a two-pixel halo for moments.
// Source alpha is filtered alongside RGB. No intermediate fp16 images.
// A strength of zero retains the original single-pass plain Hermite path.
//!PARAM ssim_bt2020
//!DESC BT.2020 variance weights (set for BT.2020 primaries only)
//!TYPE int
//!MINIMUM 0
//!MAXIMUM 1
0

//!PARAM ssim_chroma
//!DESC Scale chromatic component of local contrast restoration
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
1.0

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

//!DESC [RGB SSIM Hermite] Tiled reconstruction
//!HOOK MAIN
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN HOOKED.w OUTPUT.w > HOOKED.h OUTPUT.h > + HOOKED.w OUTPUT.w < ! * HOOKED.h OUTPUT.h < ! * ssim_strength 0 > *
//!COMPUTE 16 16

// 16x16 output pixels use 18x18 corrections computed from 20x20 reduced pixels.
shared vec4 m[400];
shared float loss[400];
shared vec4 gainMap[324];
// These coefficients weight channel variances in the incoming signal space.
#define chan (ssim_bt2020!=0 ? vec3(0.2627,0.6780,0.0593) : vec3(0.2126,0.7152,0.0722))

void reduceAt(ivec2 pos, int i, vec2 pitch, vec2 invR) {
    ivec2 last=textureSize(HOOKED_raw,0)-1;
    vec2 center=vec2(pos)*pitch+(0.5*pitch-0.5);
    ivec2 lo=ivec2(floor(center-1.0/invR))+1;
    ivec2 hi=ivec2(ceil(center+1.0/invR));
    // Shift values before accumulating the second moment to reduce cancellation.
    vec4 anchor=texelFetch(HOOKED_raw,clamp(ivec2(floor(center+0.5)),ivec2(0),last),0)*HOOKED_mul;
    vec4 a=vec4(0.0);
    float z=0.0,b=0.0;
    for(int y=lo.y;y<hi.y;y++) {
        float t=max(1.0-abs(float(y)-center.y)*invR.y,0.0);
        float wy=t*t*(3.0-2.0*t);
        for(int x=lo.x;x<hi.x;x++) {
            float u=max(1.0-abs(float(x)-center.x)*invR.x,0.0);
            float w=wy*u*u*(3.0-2.0*u);
            vec4 v=texelFetch(HOOKED_raw,clamp(ivec2(x,y),ivec2(0),last),0)*HOOKED_mul-anchor;
            a+=w*v;
            b+=w*dot(chan,v.rgb*v.rgb);
            z+=w;
        }
    }
    z=1.0/max(z,1e-12);
    a*=z;
    m[i]=anchor+a;
    loss[i]=max(0.0,b*z-dot(chan,a.rgb*a.rgb));
}

void hook() {
    int lane=int(gl_LocalInvocationIndex);
    ivec2 org=ivec2(gl_WorkGroupID.xy)*16;
    ivec2 size=imageSize(out_image);
    vec2 pitch=max(HOOKED_size/vec2(size),vec2(1.0));
    vec2 invR=1.0/mix(pitch,pitch*ssim_radius,greaterThan(pitch,vec2(1.0)));
    for(int i=lane;i<400;i+=256) {
        ivec2 p=clamp(org+ivec2(i%20,i/20)-ivec2(2),ivec2(0),size-1);
        reduceAt(p,i,pitch,invR);
    }
    barrier();
    for(int i=lane;i<324;i+=256) {
        ivec2 p=org+ivec2(i%18,i/18)-1;
        ivec2 k=clamp(p,ivec2(0),size-1)-org+2;
        int j=k.x+20*k.y;
        vec3 r=m[j].rgb;
        vec3 mu=vec3(0.0),s2=vec3(0.0);
        float lost=0.0;
        for(int y=-1;y<=1;y++)for(int x=-1;x<=1;x++) {
            float w=(x==0?0.5:0.25)*(y==0?0.5:0.25);
            int o=j+x+20*y;
            vec3 v=m[o].rgb-r;
            mu+=w*v;
            s2+=w*v*v;
            lost+=w*loss[o];
        }
        float low=dot(chan,max(s2-mu*mu,vec3(0.0)));
        float g=min(2.0,sqrt(1.0+lost/(low+10.0/65025.0)))-1.0;
        gainMap[i]=vec4(g*(r+mu),g);
    }
    // All lanes must reach both barriers even in a partial tile.
    barrier();
    ivec2 dst=ivec2(gl_GlobalInvocationID.xy);
    if(any(greaterThanEqual(dst,size)))return;
    ivec2 p=dst-org;
    int a=p.x+2+20*(p.y+2),b=p.x+1+18*(p.y+1);
    vec4 ref=m[a],acc=vec4(0.0);
    vec3 lo=ref.rgb,hi=ref.rgb;
    for(int y=-1;y<=1;y++)for(int x=-1;x<=1;x++) {
        float w=(x==0?0.5:0.25)*(y==0?0.5:0.25);
        acc+=w*gainMap[b+x+18*y];
        vec3 v=m[a+x+20*y].rgb;
        lo=min(lo,v);
        hi=max(hi,v);
    }
    vec3 delta=ref.rgb*acc.w-acc.rgb;
    if(ssim_chroma<1.0)delta=mix(vec3(dot(delta,chan)),delta,ssim_chroma);
    vec3 v=ref.rgb+delta;
    v=mix(v,clamp(v,lo,hi),ssim_ar);
    imageStore(out_image,dst,vec4(mix(ref.rgb,v,ssim_strength),ref.a));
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
    // Rotation or a flip can reverse an axis. Use positive pixel counts for
    // both the filter spacing and the grid. The renderer handles orientation.
    vec2 gridSize = abs(target_size);
    vec2 pitch = max(HOOKED_size / gridSize, vec2(1.0));
    vec2 radius = mix(pitch, pitch * ssim_radius, greaterThan(pitch,vec2(1.0)));
    vec2 invR = 1.0 / radius;
    vec2 center = floor(HOOKED_pos * gridSize) * pitch + (0.5*pitch-0.5);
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
