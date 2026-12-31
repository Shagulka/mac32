// MetalFX Spatial Upscaler, Metal Optical-Flow Frame Generator,
// Borderless Native Fullscreen presenter, and precision FPS limiter for mac32.
//
// Pipeline per native game frame (direct Metal or IOSurface GL -> Metal):
//   1. Direct world/UI textures, or Y-flip the GL backbuffer into the IOSurface ring
//   2. MetalFX Spatial Scaler (MTLFXSpatialScaler) -> Retina output texture
//      (automatic crisp Metal Lanczos+CAS fallback when MetalFX cannot scale)
//   3. Metal GPU Optical-Flow Motion-Compensated Frame Generator (2x):
//      - Luma downsample -> 3-level hierarchical block-matching optical flow
//      - Edge-aware flow smoothing + automatic camera-cut detector
//      - Occlusion-aware bidirectional warp at t = 0.5
//      - Present midpoint (N - 0.5) immediately, schedule real frame N at +dt/2
//   4. Precision hybrid sleep+spin FPS limiter (MAC32_FPS_LIMIT)
//
// Environment variables:
//   MAC32_GL_METAL=1          Experimental Telltale GL command translation (implies Metal presenter)
//   MAC32_METAL=0|1           Master Metal presenter switch (default: 1 if MetalFX/FG/upscale set, else 0)
//   MAC32_METAL_UPSCALE=0|1   MetalFX Spatial Upscaling (default: 0; set 1 to enable)
//   MAC32_METAL_FG=0|1        Metal Optical-Flow 2x Frame Generation (default: 0; set 1 to enable)
//   MAC32_METAL_SCALE=<f>     Override output scale factor in windowed mode (default: display Retina scale)
//   MAC32_FPS_LIMIT=<N>       Native game FPS cap (0 = uncapped)
//   MAC32_HUD=0|1             Show live stats in window title (default: 1 when Metal/FPS cap active)
//
// Hotkeys (windowed & fullscreen):
//   F6 / Ctrl+Opt+U   Toggle MetalFX Spatial Upscaler
//   F7 / Ctrl+Opt+G   Toggle Metal Frame Generation (Off / 2x)
//   F8 / Ctrl+Opt+F   Cycle FPS Limit (Off -> 30 -> 40 -> 60 -> 90 -> 120)
//   F9 / Ctrl+Opt+H   Toggle HUD stats in title bar / stderr

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl.h>
#import <OpenGL/glext.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <sys/sysctl.h>
#include <time.h>
#include <math.h>
#include <string.h>
#include <pthread.h>
#include "mac32.h"
#include "metal_present.h"
#include "gl_metal.h"

extern void m32_gl_invalidate_state_cache(void);

// ---- Embedded Metal Shading Language (MSL) shaders --------------------------
static NSString *const kMetalShadersSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct PresentUniforms {\n"
"    float4 dstRect;   // xy = offset in NDC [-1,1], zw = scale in NDC\n"
"    float  sharpen;   // CAS sharpening strength (0 = off)\n"
"    uint   hasUI;     // 1 = composite crisp premultiplied UI overlay from uiTex\n"
"    uint   fgFast;    // 1 = single-direction fast optical flow (no flowBwd read)\n"
"    uint   _pad2;\n"
"};\n"
"\n"
"struct VSOut {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"vertex VSOut vs_present(uint vid [[vertex_id]], constant PresentUniforms &u [[buffer(0)]]) {\n"
"    float2 p = float2((vid == 1 || vid == 3) ? 1.0 : 0.0, (vid >= 2) ? 1.0 : 0.0);\n"
"    VSOut o;\n"
"    o.uv = float2(p.x, 1.0 - p.y);\n"
"    float2 ndc = u.dstRect.xy + p * u.dstRect.zw;\n"
"    o.pos = float4(ndc, 0.0, 1.0);\n"
"    return o;\n"
"}\n"
"\n"
"fragment float4 fs_present(VSOut in [[stage_in]],\n"
"                           texture2d<float> tex [[texture(0)]],\n"
"                           texture2d<float> uiTex [[texture(1)]],\n"
"                           constant PresentUniforms &u [[buffer(0)]]) {\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float3 c = tex.sample(s, in.uv).rgb;\n"
"    if (u.sharpen > 0.001) {\n"
"        float2 px = 1.0 / float2(tex.get_width(), tex.get_height());\n"
"        float3 n = tex.sample(s, in.uv + float2(0.0, -px.y)).rgb;\n"
"        float3 s2 = tex.sample(s, in.uv + float2(0.0,  px.y)).rgb;\n"
"        float3 e = tex.sample(s, in.uv + float2( px.x, 0.0)).rgb;\n"
"        float3 w = tex.sample(s, in.uv + float2(-px.x, 0.0)).rgb;\n"
"        float3 mn = min(c, min(min(n, s2), min(e, w)));\n"
"        float3 mx = max(c, max(max(n, s2), max(e, w)));\n"
"        float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-4)), 0.0, 1.0);\n"
"        float3 weight = sqrt(amp) * (-0.16 * u.sharpen);\n"
"        c = clamp((c + (n + s2 + e + w) * weight) / (1.0 + 4.0 * weight), 0.0, 1.0);\n"
"    }\n"
"    if (u.hasUI != 0u) {\n"
"        float4 ui = uiTex.sample(s, in.uv);\n"
"        c = clamp(ui.rgb + c * (1.0 - ui.a), 0.0, 1.0);\n"
"    }\n"
"    return float4(c, 1.0);\n"
"}\n"
"\n"
"// 0. High-speed Half-Precision Metal FXAA 3.11 (Apple Silicon FP16 ALU, Rec.709 luma)\n"
"static inline half fxaa_luma(half3 rgb) {\n"
"    return dot(rgb, half3(0.299h, 0.587h, 0.114h));\n"
"}\n"
"kernel void k_metal_aa(texture2d<half, access::sample> src [[texture(0)]],\n"
"                       texture2d<half, access::write>  dst [[texture(1)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = dst.get_width(), h = dst.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 rcp = 1.0 / float2(w, h);\n"
"    float2 uv = (float2(gid) + 0.5) * rcp;\n"
"\n"
"    half3 rgbM = src.sample(s, uv).rgb;\n"
"    half lM = fxaa_luma(rgbM);\n"
"    half lN = fxaa_luma(src.sample(s, uv + float2(0.0, -rcp.y)).rgb);\n"
"    half lS = fxaa_luma(src.sample(s, uv + float2(0.0,  rcp.y)).rgb);\n"
"    half lW = fxaa_luma(src.sample(s, uv + float2(-rcp.x, 0.0)).rgb);\n"
"    half lE = fxaa_luma(src.sample(s, uv + float2( rcp.x, 0.0)).rgb);\n"
"\n"
"    half lMin = min(lM, min(min(lN, lS), min(lW, lE)));\n"
"    half lMax = max(lM, max(max(lN, lS), max(lW, lE)));\n"
"    half range = lMax - lMin;\n"
"    if (range < max(0.0312h, lMax * 0.0833h)) {\n"
"        dst.write(half4(rgbM, 1.0h), gid);\n"
"        return;\n"
"    }\n"
"\n"
"    half lNW = fxaa_luma(src.sample(s, uv + float2(-rcp.x, -rcp.y)).rgb);\n"
"    half lNE = fxaa_luma(src.sample(s, uv + float2( rcp.x, -rcp.y)).rgb);\n"
"    half lSW = fxaa_luma(src.sample(s, uv + float2(-rcp.x,  rcp.y)).rgb);\n"
"    half lSE = fxaa_luma(src.sample(s, uv + float2( rcp.x,  rcp.y)).rgb);\n"
"\n"
"    half lNS = lN + lS;\n"
"    half lWE = lW + lE;\n"
"    half subpixRcp = 1.0h / range;\n"
"    half subpixNSWE = lNS + lWE;\n"
"    half edgeH = abs(-2.0h * lW + lNW + lSW) + abs(-2.0h * lM + lN + lS) * 2.0h + abs(-2.0h * lE + lNE + lSE);\n"
"    half edgeV = abs(-2.0h * lN + lNW + lNE) + abs(-2.0h * lM + lW + lE) * 2.0h + abs(-2.0h * lS + lSW + lSE);\n"
"    bool isHorz = (edgeH >= edgeV);\n"
"\n"
"    half l1 = isHorz ? lN : lW;\n"
"    half l2 = isHorz ? lS : lE;\n"
"    half grad1 = l1 - lM;\n"
"    half grad2 = l2 - lM;\n"
"    bool is1Steep = abs(grad1) >= abs(grad2);\n"
"    half gradScaled = 0.25h * max(abs(grad1), abs(grad2));\n"
"    float stepLen = isHorz ? rcp.y : rcp.x;\n"
"    half lAvg = 0.5h * ((is1Steep ? l1 : l2) + lM);\n"
"    if (is1Steep) stepLen = -stepLen;\n"
"\n"
"    float2 curUv = uv;\n"
"    if (isHorz) curUv.y += stepLen * 0.5;\n"
"    else        curUv.x += stepLen * 0.5;\n"
"    float2 off = isHorz ? float2(rcp.x, 0.0) : float2(0.0, rcp.y);\n"
"\n"
"    float2 uv1 = curUv - off;\n"
"    float2 uv2 = curUv + off;\n"
"    half lEnd1 = fxaa_luma(src.sample(s, uv1).rgb) - lAvg;\n"
"    half lEnd2 = fxaa_luma(src.sample(s, uv2).rgb) - lAvg;\n"
"    bool reached1 = abs(lEnd1) >= gradScaled;\n"
"    bool reached2 = abs(lEnd2) >= gradScaled;\n"
"    const float steps[6] = { 1.0, 1.0, 1.5, 2.0, 2.0, 4.0 };\n"
"    for (int i = 0; i < 6 && !(reached1 && reached2); i++) {\n"
"        if (!reached1) {\n"
"            uv1 -= off * steps[i];\n"
"            lEnd1 = fxaa_luma(src.sample(s, uv1).rgb) - lAvg;\n"
"            reached1 = abs(lEnd1) >= gradScaled;\n"
"        }\n"
"        if (!reached2) {\n"
"            uv2 += off * steps[i];\n"
"            lEnd2 = fxaa_luma(src.sample(s, uv2).rgb) - lAvg;\n"
"            reached2 = abs(lEnd2) >= gradScaled;\n"
"        }\n"
"    }\n"
"\n"
"    float dist1 = isHorz ? (uv.x - uv1.x) : (uv.y - uv1.y);\n"
"    float dist2 = isHorz ? (uv2.x - uv.x) : (uv2.y - uv.y);\n"
"    bool isDir1 = dist1 < dist2;\n"
"    float distFinal = min(dist1, dist2);\n"
"    float edgeLen = max(dist1 + dist2, 1e-5);\n"
"    half pixelOff = half(-distFinal / edgeLen + 0.5);\n"
"    bool isLM_LT_Avg = lM < lAvg;\n"
"    bool correctVar = ((isDir1 ? lEnd1 : lEnd2) < 0.0h) != isLM_LT_Avg;\n"
"    half finalOff = correctVar ? pixelOff : 0.0h;\n"
"\n"
"    // Subpixel anti-aliasing (gentle 0.45 cap preserves Telltale comic ink & highlight brightness)\n"
"    half subpixA = (1.0h / 12.0h) * (2.0h * subpixNSWE + (lNW + lNE + lSW + lSE));\n"
"    half subpixB = clamp(abs(subpixA - lM) * subpixRcp, 0.0h, 1.0h);\n"
"    half subpixC = (-2.0h * subpixB + 3.0h) * subpixB * subpixB;\n"
"    half subpixOff = subpixC * subpixC * 0.45h;\n"
"    finalOff = max(finalOff, subpixOff);\n"
"\n"
"    float2 finalUv = uv;\n"
"    if (isHorz) finalUv.y += float(finalOff) * stepLen;\n"
"    else        finalUv.x += float(finalOff) * stepLen;\n"
"    dst.write(half4(src.sample(s, finalUv).rgb, 1.0h), gid);\n"
"}\n"
"\n"
"// Fallback high-quality bicubic/CAS upscale compute kernel (when MetalFX is off/unavailable)\n"
"kernel void k_upscale_copy(texture2d<float, access::sample> src [[texture(0)]],\n"
"                           texture2d<float, access::write>  dst [[texture(1)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
"    uint dw = dst.get_width(), dh = dst.get_height();\n"
"    if (gid.x >= dw || gid.y >= dh) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 uv = (float2(gid) + 0.5) / float2(dw, dh);\n"
"    float4 c = src.sample(s, uv);\n"
"    dst.write(float4(c.rgb, 1.0), gid);\n"
"}\n"
"\n"
"// 1. Box-filtered Luma downsample for optical flow pyramid (L0)\n"
"kernel void k_luma_ds(texture2d<float, access::sample> src [[texture(0)]],\n"
"                      texture2d<half,  access::write>  dst [[texture(1)]],\n"
"                      uint2 gid [[thread_position_in_grid]]) {\n"
"    uint dw = dst.get_width(), dh = dst.get_height();\n"
"    if (gid.x >= dw || gid.y >= dh) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 inv = 1.0 / float2(dw, dh);\n"
"    float2 uv = (float2(gid) + 0.5) * inv;\n"
"    float2 q = inv * 0.25;\n"
"    float3 rgb = 0.25 * (src.sample(s, uv + float2(-q.x, -q.y)).rgb +\n"
"                         src.sample(s, uv + float2( q.x, -q.y)).rgb +\n"
"                         src.sample(s, uv + float2(-q.x,  q.y)).rgb +\n"
"                         src.sample(s, uv + float2( q.x,  q.y)).rgb);\n"
"    dst.write(half(dot(rgb, float3(0.299, 0.587, 0.114))), gid);\n"
"}\n"
"\n"
"// 1b. 2x2 Gaussian pyramid luma downsample (L0->L1, L1->L2)\n"
"kernel void k_luma_pyr(texture2d<half, access::sample> src [[texture(0)]],\n"
"                       texture2d<half, access::write>  dst [[texture(1)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint dw = dst.get_width(), dh = dst.get_height();\n"
"    if (gid.x >= dw || gid.y >= dh) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 inv = 1.0 / float2(dw, dh);\n"
"    float2 uv = (float2(gid) + 0.5) * inv;\n"
"    float2 q = inv * 0.25;\n"
"    float v = 0.25 * (float(src.sample(s, uv + float2(-q.x, -q.y)).r) +\n"
"                      float(src.sample(s, uv + float2( q.x, -q.y)).r) +\n"
"                      float(src.sample(s, uv + float2(-q.x,  q.y)).r) +\n"
"                      float(src.sample(s, uv + float2( q.x,  q.y)).r));\n"
"    dst.write(half(v), gid);\n"
"}\n"
"\n"
"// Fast 5-tap cross/diamond ZSAD with pre-fetched source patch (5 taps vs 9, zero array spill)\n"
"static inline float patch5_zsad(float s0, float sL, float sR, float sU, float sD, float srcM,\n"
"                                texture2d<half, access::sample> ref,\n"
"                                float2 uvRef, float2 px) {\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float r0 = float(ref.sample(s, uvRef).r);\n"
"    float rL = float(ref.sample(s, uvRef + float2(-px.x, 0.0)).r);\n"
"    float rR = float(ref.sample(s, uvRef + float2( px.x, 0.0)).r);\n"
"    float rU = float(ref.sample(s, uvRef + float2(0.0, -px.y)).r);\n"
"    float rD = float(ref.sample(s, uvRef + float2(0.0,  px.y)).r);\n"
"    float rm = (r0 + rL + rR + rU + rD) * 0.2;\n"
"    float dm = srcM - rm;\n"
"    float zsad = abs((s0 - r0) - dm) + abs((sL - rL) - dm) + abs((sR - rR) - dm) +\n"
"                 abs((sU - rU) - dm) + abs((sD - rD) - dm);\n"
"    float raw  = abs(s0 - r0) + abs(sL - rL) + abs(sR - rR) + abs(sU - rU) + abs(sD - rD);\n"
"    return (zsad * 0.70 + raw * 0.30) * 0.2;\n"
"}\n"
"\n"
"// 2a. Coarse optical flow at pyramid level L2 (3-stage hierarchical search +/- 15x9 L2 px = +/- 60x36 L0 px)\n"
"kernel void k_flow_coarse(texture2d<half, access::sample> refLuma [[texture(0)]],\n"
"                          texture2d<half, access::sample> srcLuma [[texture(1)]],\n"
"                          texture2d<half, access::write>  flowOut [[texture(2)]],\n"
"                          device atomic_uint *sadAccum [[buffer(0)]],\n"
"                          constant uint &accumSad [[buffer(1)]],\n"
"                          uint2 gid [[thread_position_in_grid]]) {\n"
"    uint fw = flowOut.get_width(), fh = flowOut.get_height();\n"
"    if (gid.x >= fw || gid.y >= fh) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 inv = 1.0 / float2(fw, fh);\n"
"    float2 uv = (float2(gid) + 0.5) * inv;\n"
"    float s0 = float(srcLuma.sample(s, uv).r);\n"
"    float sL = float(srcLuma.sample(s, uv + float2(-inv.x, 0.0)).r);\n"
"    float sR = float(srcLuma.sample(s, uv + float2( inv.x, 0.0)).r);\n"
"    float sU = float(srcLuma.sample(s, uv + float2(0.0, -inv.y)).r);\n"
"    float sD = float(srcLuma.sample(s, uv + float2(0.0,  inv.y)).r);\n"
"    float srcM = (s0 + sL + sR + sU + sD) * 0.2;\n"
"\n"
"    float zeroCost = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv, inv);\n"
"    float bestCost = zeroCost;\n"
"    float2 bestD = float2(0.0);\n"
"    // Stage 1: wide coarse grid (+/-12x6 L2 px = +/-21% screen width for fast flicks)\n"
"    for (int oy = -6; oy <= 6; oy += 3) {\n"
"        for (int ox = -12; ox <= 12; ox += 4) {\n"
"            if (ox == 0 && oy == 0) continue;\n"
"            float2 cand = float2(ox, oy);\n"
"            float c = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + cand * inv, inv) + 0.0010 * length(cand);\n"
"            if (c < bestCost) { bestCost = c; bestD = cand; }\n"
"        }\n"
"    }\n"
"    // Stage 2: +/-2 step-2 refinement around best coarse candidate\n"
"    float2 ctr = bestD;\n"
"    for (int oy = -2; oy <= 2; oy += 2) {\n"
"        for (int ox = -2; ox <= 2; ox += 2) {\n"
"            if (ox == 0 && oy == 0) continue;\n"
"            float2 cand = ctr + float2(ox, oy);\n"
"            float c = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + cand * inv, inv) + 0.0010 * length(cand);\n"
"            if (c < bestCost) { bestCost = c; bestD = cand; }\n"
"        }\n"
"    }\n"
"    // Stage 3: +/-1 refinement around best candidate\n"
"    ctr = bestD;\n"
"    for (int oy = -1; oy <= 1; oy++) {\n"
"        for (int ox = -1; ox <= 1; ox++) {\n"
"            if (ox == 0 && oy == 0) continue;\n"
"            float2 cand = ctr + float2(ox, oy);\n"
"            float c = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + cand * inv, inv) + 0.0010 * length(cand);\n"
"            if (c < bestCost) { bestCost = c; bestD = cand; }\n"
"        }\n"
"    }\n"
"    // Accumulate motion-compensated residual (bestCost, not zeroCost) so smooth camera\n"
"    // pans and fast flicks never false-trigger the scene-cut detector.\n"
"    if (accumSad != 0u) {\n"
"        atomic_fetch_add_explicit(sadAccum, uint(clamp(bestCost * 1024.0, 0.0, 1024.0)), memory_order_relaxed);\n"
"    }\n"
"    float gain = clamp((zeroCost - bestCost) / max(zeroCost, 0.015), 0.0, 1.0);\n"
"    float conf = smoothstep(0.05, 0.25, gain);\n"
"    bestD *= conf;\n"
"    flowOut.write(half4(half2(bestD * inv), half(bestCost), half(zeroCost)), gid);\n"
"}\n"
"\n"
"// 2b. Pyramid refinement (L1 and L0): diamond 2-stage (+/-2, +/-1) + subpixel (zero register spill!)\n"
"kernel void k_flow_refine(texture2d<half, access::sample> refLuma    [[texture(0)]],\n"
"                          texture2d<half, access::sample> srcLuma    [[texture(1)]],\n"
"                          texture2d<half, access::sample> coarseFlow [[texture(2)]],\n"
"                          texture2d<half, access::write>  flowOut    [[texture(3)]],\n"
"                          uint2 gid [[thread_position_in_grid]]) {\n"
"    uint fw = flowOut.get_width(), fh = flowOut.get_height();\n"
"    if (gid.x >= fw || gid.y >= fh) return;\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 inv = 1.0 / float2(fw, fh);\n"
"    float2 uv = (float2(gid) + 0.5) * inv;\n"
"    float s0 = float(srcLuma.sample(s, uv).r);\n"
"    float sL = float(srcLuma.sample(s, uv + float2(-inv.x, 0.0)).r);\n"
"    float sR = float(srcLuma.sample(s, uv + float2( inv.x, 0.0)).r);\n"
"    float sU = float(srcLuma.sample(s, uv + float2(0.0, -inv.y)).r);\n"
"    float sD = float(srcLuma.sample(s, uv + float2(0.0,  inv.y)).r);\n"
"    float srcM = (s0 + sL + sR + sU + sD) * 0.2;\n"
"\n"
"    float2 initD = float2(coarseFlow.sample(s, uv).xy) * float2(fw, fh);\n"
"    float zeroCost = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv, inv);\n"
"    float bestCost = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + initD * inv, inv) + 0.0008 * length(initD);\n"
"    float2 bestD = initD;\n"
"    if (zeroCost < bestCost) { bestCost = zeroCost; bestD = float2(0.0); }\n"
"\n"
"    float2 ctr = bestD;\n"
"    const float2 d2[4] = { float2(-2,0), float2(2,0), float2(0,-2), float2(0,2) };\n"
"    for (int i = 0; i < 4; i++) {\n"
"        float2 cand = ctr + d2[i];\n"
"        float c = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + cand * inv, inv) + 0.0008 * length(cand);\n"
"        if (c < bestCost) { bestCost = c; bestD = cand; }\n"
"    }\n"
"    ctr = bestD;\n"
"    const float2 d1[4] = { float2(-1,0), float2(1,0), float2(0,-1), float2(0,1) };\n"
"    for (int i = 0; i < 4; i++) {\n"
"        float2 cand = ctr + d1[i];\n"
"        float c = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + cand * inv, inv) + 0.0008 * length(cand);\n"
"        if (c < bestCost) { bestCost = c; bestD = cand; }\n"
"    }\n"
"    // Subpixel parabolic refinement\n"
"    ctr = bestD;\n"
"    float cL = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + (ctr + float2(-0.5, 0.0)) * inv, inv);\n"
"    float cR = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + (ctr + float2( 0.5, 0.0)) * inv, inv);\n"
"    float cU = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + (ctr + float2(0.0, -0.5)) * inv, inv);\n"
"    float cD = patch5_zsad(s0, sL, sR, sU, sD, srcM, refLuma, uv + (ctr + float2(0.0,  0.5)) * inv, inv);\n"
"    float denomX = max(cL + cR - 2.0 * bestCost, 1e-4);\n"
"    float denomY = max(cU + cD - 2.0 * bestCost, 1e-4);\n"
"    bestD.x += clamp(0.25 * (cL - cR) / denomX, -0.5, 0.5);\n"
"    bestD.y += clamp(0.25 * (cU - cD) / denomY, -0.5, 0.5);\n"
"\n"
"    float gain = clamp((zeroCost - bestCost) / max(zeroCost, 0.012), 0.0, 1.0);\n"
"    float conf = smoothstep(0.04, 0.22, gain);\n"
"    // Preserve coarse flow initD across flat comic-shaded regions instead of zeroing it\n"
"    // (on static scenes initD == 0 so this is still zero; on fast camera flicks it prevents\n"
"    // zero-motion holes inside characters/walls and false vGradPx spikes).\n"
"    bestD = mix(initD, bestD, conf);\n"
"    flowOut.write(half4(half2(bestD * inv), half(bestCost), half(zeroCost)), gid);\n"
"}\n"
"\n"
"// 3. Branchless 19-comparator 3x3 Vector Median + Edge-Aware Bilateral Flow Filter\n"
"static inline void cs2(thread float2 &a, thread float2 &b) {\n"
"    float2 mn = min(a, b); b = max(a, b); a = mn;\n"
"}\n"
"static inline float2 median9_v2(float2 p0, float2 p1, float2 p2, float2 p3, float2 p4,\n"
"                                float2 p5, float2 p6, float2 p7, float2 p8) {\n"
"    cs2(p1, p2); cs2(p4, p5); cs2(p7, p8);\n"
"    cs2(p0, p1); cs2(p3, p4); cs2(p6, p7);\n"
"    cs2(p1, p2); cs2(p4, p5); cs2(p7, p8);\n"
"    cs2(p0, p3); cs2(p5, p8); cs2(p4, p7);\n"
"    cs2(p3, p6); cs2(p1, p4); cs2(p2, p5);\n"
"    cs2(p4, p7); cs2(p4, p2); cs2(p6, p4);\n"
"    cs2(p4, p2);\n"
"    return p4;\n"
"}\n"
"kernel void k_flow_smooth(texture2d<half, access::read>  flowIn  [[texture(0)]],\n"
"                          texture2d<half, access::read>  luma    [[texture(1)]],\n"
"                          texture2d<half, access::write> flowOut [[texture(2)]],\n"
"                          uint2 gid [[thread_position_in_grid]]) {\n"
"    uint fw = flowOut.get_width(), fh = flowOut.get_height();\n"
"    if (gid.x >= fw || gid.y >= fh) return;\n"
"    int x = int(gid.x), y = int(gid.y), mx = int(fw) - 1, my = int(fh) - 1;\n"
"    int xm = max(x - 1, 0), xp = min(x + 1, mx);\n"
"    int ym = max(y - 1, 0), yp = min(y + 1, my);\n"
"    half cLuma = luma.read(gid).r;\n"
"    half4 f0 = flowIn.read(uint2(xm, ym)); half l0 = luma.read(uint2(xm, ym)).r;\n"
"    half4 f1 = flowIn.read(uint2(x,  ym)); half l1 = luma.read(uint2(x,  ym)).r;\n"
"    half4 f2 = flowIn.read(uint2(xp, ym)); half l2 = luma.read(uint2(xp, ym)).r;\n"
"    half4 f3 = flowIn.read(uint2(xm, y )); half l3 = luma.read(uint2(xm, y )).r;\n"
"    half4 f4 = flowIn.read(uint2(x,  y ));\n"
"    half4 f5 = flowIn.read(uint2(xp, y )); half l5 = luma.read(uint2(xp, y )).r;\n"
"    half4 f6 = flowIn.read(uint2(xm, yp)); half l6 = luma.read(uint2(xm, yp)).r;\n"
"    half4 f7 = flowIn.read(uint2(x,  yp)); half l7 = luma.read(uint2(x,  yp)).r;\n"
"    half4 f8 = flowIn.read(uint2(xp, yp)); half l8 = luma.read(uint2(xp, yp)).r;\n"
"    float2 med = median9_v2(float2(f0.xy), float2(f1.xy), float2(f2.xy), float2(f3.xy), float2(f4.xy), float2(f5.xy), float2(f6.xy), float2(f7.xy), float2(f8.xy));\n"
"    half w0 = 1.0h / ((1.0h + abs(l0 - cLuma) * 14.0h) * (0.015h + f0.z));\n"
"    half w1 = 1.0h / ((1.0h + abs(l1 - cLuma) * 14.0h) * (0.015h + f1.z));\n"
"    half w2 = 1.0h / ((1.0h + abs(l2 - cLuma) * 14.0h) * (0.015h + f2.z));\n"
"    half w3 = 1.0h / ((1.0h + abs(l3 - cLuma) * 14.0h) * (0.015h + f3.z));\n"
"    half w4 = 1.0h / (0.015h + f4.z);\n"
"    half w5 = 1.0h / ((1.0h + abs(l5 - cLuma) * 14.0h) * (0.015h + f5.z));\n"
"    half w6 = 1.0h / ((1.0h + abs(l6 - cLuma) * 14.0h) * (0.015h + f6.z));\n"
"    half w7 = 1.0h / ((1.0h + abs(l7 - cLuma) * 14.0h) * (0.015h + f7.z));\n"
"    half w8 = 1.0h / ((1.0h + abs(l8 - cLuma) * 14.0h) * (0.015h + f8.z));\n"
"    float2 accV = float2(f0.xy)*float(w0) + float2(f1.xy)*float(w1) + float2(f2.xy)*float(w2) + float2(f3.xy)*float(w3) + float2(f4.xy)*float(w4) + float2(f5.xy)*float(w5) + float2(f6.xy)*float(w6) + float2(f7.xy)*float(w7) + float2(f8.xy)*float(w8);\n"
"    float accW  = float(w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7 + w8);\n"
"    float2 bil = accW > 1e-5 ? (accV / accW) : med;\n"
"    float2 v = mix(med, bil, 0.35);\n"
"    // Precompute spatial flow gradient from neighbors already in registers -> avoids\n"
"    // 4 extra flowFwd.sample() calls per 3K output pixel in fs_present_fg!\n"
"    half vGrad = half(length(float2(f5.xy) - float2(f3.xy)) + length(float2(f7.xy) - float2(f1.xy)));\n"
"    flowOut.write(half4(half2(v), f4.z, vGrad), gid);\n"
"}\n"
"\n"
"struct FGParams {\n"
"    uint  sampleCount;\n"
"    float cutThreshold;\n"
"    float alpha;\n"
"    float flowW;\n"
"};\n"
"\n"
"// 4. Fused Forward-Backward Occlusion-Aware Frame Synthesis + UI Composite (FP16 + static early-out)\n"
"fragment half4 fs_present_fg(VSOut in [[stage_in]],\n"
"                             texture2d<half> prevTex [[texture(0)]],\n"
"                             texture2d<half> currTex [[texture(1)]],\n"
"                             texture2d<half> flowFwd [[texture(2)]],\n"
"                             texture2d<half> flowBwd [[texture(3)]],\n"
"                             texture2d<half> uiTex   [[texture(4)]],\n"
"                             constant PresentUniforms &u [[buffer(0)]],\n"
"                             device const uint *sadAccum [[buffer(1)]],\n"
"                             constant FGParams &p [[buffer(2)]]) {\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 uv = in.uv;\n"
"    half3 outColor;\n"
"    float avgSad = float(sadAccum[0]) / max(float(p.sampleCount) * 1024.0, 1.0);\n"
"    if (avgSad > p.cutThreshold) {\n"
"        outColor = currTex.sample(s, uv).rgb;\n"
"    } else {\n"
"        half4 fSample = flowFwd.sample(s, uv);\n"
"        float2 vF = float2(fSample.xy);\n"
"        if (u.fgFast != 0u && (abs(vF.x) + abs(vF.y)) < 0.00035) {\n"
"            half3 cOrigCurr = currTex.sample(s, uv).rgb;\n"
"            half3 cOrigPrev = prevTex.sample(s, uv).rgb;\n"
"            half staticErr = length(cOrigCurr - cOrigPrev);\n"
"            outColor = mix(mix(cOrigPrev, cOrigCurr, 0.5h), cOrigCurr, smoothstep(0.03h, 0.12h, staticErr));\n"
"        } else {\n"
"            float2 vMid;\n"
"            half fbConf = 1.0h;\n"
"            if (u.fgFast != 0u) {\n"
"                vMid = vF;\n"
"            } else {\n"
"                float2 vB = float2(flowBwd.sample(s, uv).xy);\n"
"                vMid = 0.5 * (vF - vB);\n"
"                float2 vBackAtPrev = float2(flowBwd.sample(s, uv + vF).xy);\n"
"                float fbErrPx = length(vF + vBackAtPrev) * p.flowW;\n"
"                fbConf = half(1.0 - smoothstep(0.55, 1.8, fbErrPx));\n"
"            }\n"
"            float vGradPx = float(fSample.w) * p.flowW;\n"
"            half3 cPrev = prevTex.sample(s, uv + vMid * p.alpha).rgb;\n"
"            half3 cCurr = currTex.sample(s, uv - vMid * (1.0 - p.alpha)).rgb;\n"
"            half photoErr = length(cPrev - cCurr);\n"
"            half edgeSharp = smoothstep(0.06h, 0.18h, photoErr);\n"
"            half3 cWarp = mix(mix(cPrev, cCurr, half(p.alpha)), cCurr, edgeSharp);\n"
"            half gradConf  = half(1.0 - smoothstep(2.2, 6.5, vGradPx));\n"
"            half photoConf = 1.0h - smoothstep(0.15h, 0.35h, photoErr);\n"
"            half rel = fbConf * gradConf * photoConf;\n"
"            // Avoid fetching unwarped cOrigCurr (~24MB/frame at 3K) on the ~95% of moving\n"
"            // pixels where rel == 1.0; only sample fallback on disoccluded edges!\n"
"            if (rel >= 0.99h) {\n"
"                outColor = cWarp;\n"
"            } else if (u.fgFast != 0u) {\n"
"                half3 cOrigCurr = currTex.sample(s, uv).rgb;\n"
"                outColor = mix(cOrigCurr, cWarp, rel);\n"
"            } else {\n"
"                half3 cOrigCurr = currTex.sample(s, uv).rgb;\n"
"                half3 cOrigPrev = prevTex.sample(s, uv).rgb;\n"
"                half staticErr = length(cOrigCurr - cOrigPrev);\n"
"                half3 fallback = mix(mix(cOrigPrev, cOrigCurr, 0.5h), cOrigCurr, smoothstep(0.03h, 0.12h, staticErr));\n"
"                outColor = mix(fallback, cWarp, rel);\n"
"            }\n"
"        }\n"
"    }\n"
"    if (u.hasUI != 0u) {\n"
"        half4 ui = uiTex.sample(s, uv);\n"
"        outColor = clamp(ui.rgb + outColor * (1.0h - ui.a), 0.0h, 1.0h);\n"
"    }\n"
"    return half4(outColor, 1.0h);\n"
"}\n"
"\n"
"// 5. Crisp On-Screen Metal Performance HUD (5x7 Retina font + live 128-frame frametime graph)\n"
"struct HudUniforms {\n"
"    float4 boxPx;      // x0, y0, x1, y1 in drawable pixels (top-left origin)\n"
"    float2 screenPx;\n"
"    float  pxScale;    // pixel size of 1 font dot (2.0 on Retina)\n"
"    uint   lineCount;\n"
"    uint   lineLen[4];\n"
"    uint   chars[64];  // 4 lines x 64 ASCII bytes packed 4 per uint\n"
"    float4 graphBox;   // x0, y0, x1, y1 in local HUD box pixels\n"
"    uint   graphCount; // 0..128 samples\n"
"    uint   graphFlags; // bit0: recent stutter flash\n"
"    float  cpuMsNorm;  // avg CPU ms / 50.0\n"
"    float  gpuMsNorm;  // avg GPU ms / 50.0\n"
"    uint   graphMs[32];// 128 bytes oldest->newest (bits 0..6: ms*2.5, bit 7: stutter)\n"
"};\n"
"struct HudVSOut {\n"
"    float4 pos [[position]];\n"
"    float2 px;\n"
"};\n"
"vertex HudVSOut vs_hud(uint vid [[vertex_id]], constant HudUniforms &h [[buffer(0)]]) {\n"
"    float2 c = float2((vid == 1 || vid == 3) ? 1.0 : 0.0, (vid >= 2) ? 1.0 : 0.0);\n"
"    float2 p = mix(h.boxPx.xy, h.boxPx.zw, c);\n"
"    HudVSOut o;\n"
"    o.px = p;\n"
"    o.pos = float4((p.x / h.screenPx.x) * 2.0 - 1.0, 1.0 - (p.y / h.screenPx.y) * 2.0, 0.0, 1.0);\n"
"    return o;\n"
"}\n"
"static uchar glyph_row(uint ch, int row) {\n"
"    // 5x7 uppercase bitmap font (bit 4 = leftmost pixel, bit 0 = rightmost)\n"
"    if (row < 0 || row >= 7) return 0;\n"
"    if (ch >= 97u && ch <= 122u) ch -= 32u;\n"
"    switch (ch) {\n"
"    case 48u: { const uchar g[7]={14,17,19,21,25,17,14}; return g[row]; } // 0\n"
"    case 49u: { const uchar g[7]={4,12,4,4,4,4,14}; return g[row]; } // 1\n"
"    case 50u: { const uchar g[7]={14,17,1,6,8,16,31}; return g[row]; } // 2\n"
"    case 51u: { const uchar g[7]={30,1,1,14,1,1,30}; return g[row]; } // 3\n"
"    case 52u: { const uchar g[7]={2,6,10,18,31,2,2}; return g[row]; } // 4\n"
"    case 53u: { const uchar g[7]={31,16,30,1,1,17,14}; return g[row]; } // 5\n"
"    case 54u: { const uchar g[7]={14,16,30,17,17,17,14}; return g[row]; } // 6\n"
"    case 55u: { const uchar g[7]={31,1,2,4,8,8,8}; return g[row]; } // 7\n"
"    case 56u: { const uchar g[7]={14,17,17,14,17,17,14}; return g[row]; } // 8\n"
"    case 57u: { const uchar g[7]={14,17,17,15,1,2,12}; return g[row]; } // 9\n"
"    case 65u: { const uchar g[7]={14,17,17,31,17,17,17}; return g[row]; } // A\n"
"    case 66u: { const uchar g[7]={30,17,17,30,17,17,30}; return g[row]; } // B\n"
"    case 67u: { const uchar g[7]={14,17,16,16,16,17,14}; return g[row]; } // C\n"
"    case 68u: { const uchar g[7]={30,17,17,17,17,17,30}; return g[row]; } // D\n"
"    case 69u: { const uchar g[7]={31,16,16,30,16,16,31}; return g[row]; } // E\n"
"    case 70u: { const uchar g[7]={31,16,16,30,16,16,16}; return g[row]; } // F\n"
"    case 71u: { const uchar g[7]={14,17,16,19,17,17,14}; return g[row]; } // G\n"
"    case 72u: { const uchar g[7]={17,17,17,31,17,17,17}; return g[row]; } // H\n"
"    case 73u: { const uchar g[7]={14,4,4,4,4,4,14}; return g[row]; } // I\n"
"    case 74u: { const uchar g[7]={7,2,2,2,2,18,12}; return g[row]; } // J\n"
"    case 75u: { const uchar g[7]={17,18,20,24,20,18,17}; return g[row]; } // K\n"
"    case 76u: { const uchar g[7]={16,16,16,16,16,16,31}; return g[row]; } // L\n"
"    case 77u: { const uchar g[7]={17,27,21,21,17,17,17}; return g[row]; } // M\n"
"    case 78u: { const uchar g[7]={17,25,21,19,17,17,17}; return g[row]; } // N\n"
"    case 79u: { const uchar g[7]={14,17,17,17,17,17,14}; return g[row]; } // O\n"
"    case 80u: { const uchar g[7]={30,17,17,30,16,16,16}; return g[row]; } // P\n"
"    case 81u: { const uchar g[7]={14,17,17,17,21,18,13}; return g[row]; } // Q\n"
"    case 82u: { const uchar g[7]={30,17,17,30,20,18,17}; return g[row]; } // R\n"
"    case 83u: { const uchar g[7]={15,16,16,14,1,1,30}; return g[row]; } // S\n"
"    case 84u: { const uchar g[7]={31,4,4,4,4,4,4}; return g[row]; } // T\n"
"    case 85u: { const uchar g[7]={17,17,17,17,17,17,14}; return g[row]; } // U\n"
"    case 86u: { const uchar g[7]={17,17,17,17,17,10,4}; return g[row]; } // V\n"
"    case 87u: { const uchar g[7]={17,17,17,21,21,27,17}; return g[row]; } // W\n"
"    case 88u: { const uchar g[7]={17,17,10,4,10,17,17}; return g[row]; } // X\n"
"    case 89u: { const uchar g[7]={17,17,10,4,4,4,4}; return g[row]; } // Y\n"
"    case 90u: { const uchar g[7]={31,1,2,4,8,16,31}; return g[row]; } // Z\n"
"    case 46u: { const uchar g[7]={0,0,0,0,0,12,12}; return g[row]; } // .\n"
"    case 58u: { const uchar g[7]={0,12,12,0,12,12,0}; return g[row]; } // :\n"
"    case 45u: { const uchar g[7]={0,0,0,31,0,0,0}; return g[row]; } // -\n"
"    case 43u: { const uchar g[7]={0,4,4,31,4,4,0}; return g[row]; } // +\n"
"    case 62u: { const uchar g[7]={8,4,2,1,2,4,8}; return g[row]; } // >\n"
"    case 40u: { const uchar g[7]={2,4,8,8,8,4,2}; return g[row]; } // (\n"
"    case 41u: { const uchar g[7]={8,4,2,2,2,4,8}; return g[row]; } // )\n"
"    case 37u: { const uchar g[7]={25,25,2,4,8,19,19}; return g[row]; } // %\n"
"    case 47u: { const uchar g[7]={1,2,2,4,8,8,16}; return g[row]; } // /\n"
"    case 124u:{ const uchar g[7]={4,4,4,4,4,4,4}; return g[row]; } // |\n"
"    default: return 0;\n"
"    }\n"
"}\n"
"fragment float4 fs_hud(HudVSOut in [[stage_in]], constant HudUniforms &h [[buffer(0)]]) {\n"
"    float2 sz = h.boxPx.zw - h.boxPx.xy;\n"
"    float2 lp = in.px - h.boxPx.xy;\n"
"    float rad = 6.0 * h.pxScale;\n"
"    float2 q = abs(lp - sz * 0.5) - (sz * 0.5 - float2(rad));\n"
"    float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - rad;\n"
"    if (dist > 0.5) discard_fragment();\n"
"    float4 col = float4(0.05, 0.06, 0.08, 0.82);\n"
"    if (dist > -1.2 * h.pxScale) {\n"
"        col = ((h.graphFlags & 1u) != 0u) ? float4(1.0, 0.28, 0.24, 0.72) : float4(1.0, 1.0, 1.0, 0.18);\n"
"    }\n"
"\n"
"    float padX = 8.0 * h.pxScale;\n"
"    float padY = 6.0 * h.pxScale;\n"
"    float cellW = 6.0 * h.pxScale;\n"
"    float lineH = 10.0 * h.pxScale;\n"
"    float2 tp = lp - float2(padX, padY);\n"
"    if (tp.x >= 0.0 && tp.y >= 0.0) {\n"
"        int line = int(tp.y / lineH);\n"
"        if (line >= 0 && uint(line) < h.lineCount && line < 4) {\n"
"            float ly = tp.y - float(line) * lineH;\n"
"            int gy = int(ly / h.pxScale);\n"
"            int ci = int(tp.x / cellW);\n"
"            uint maxLen = h.lineLen[line];\n"
"            if (gy >= 0 && gy < 7 && ci >= 0 && uint(ci) < maxLen && ci < 64) {\n"
"                int gx = int((tp.x - float(ci) * cellW) / h.pxScale);\n"
"                if (gx >= 0 && gx < 5) {\n"
"                    int idx = line * 64 + ci;\n"
"                    uint word = h.chars[idx >> 2];\n"
"                    uint ch = (word >> ((idx & 3) * 8)) & 0xffu;\n"
"                    uchar bits = glyph_row(ch, gy);\n"
"                    if ((bits & (1u << (4 - gx))) != 0u) {\n"
"                        if (line == 0)      col = ((h.graphFlags & 1u) != 0u) ? float4(1.0, 0.42, 0.34, 1.0) : float4(0.32, 0.94, 0.55, 1.0);\n"
"                        else if (line == 1) col = float4(0.88, 0.91, 0.95, 0.96);\n"
"                        else if (line == 2) col = float4(0.45, 0.86, 1.00, 1.0);\n"
"                        else                col = float4(1.00, 0.80, 0.36, 1.0);\n"
"                    }\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"\n"
"    // Live 128-frame frametime graph (0..50ms scale, 16.6ms & 33.3ms guides, stutter spikes in red)\n"
"    if (h.graphBox.z > h.graphBox.x + 2.0 && h.graphBox.w > h.graphBox.y + 2.0 &&\n"
"        lp.x >= h.graphBox.x && lp.x <= h.graphBox.z && lp.y >= h.graphBox.y && lp.y <= h.graphBox.w) {\n"
"        float gw = h.graphBox.z - h.graphBox.x;\n"
"        float gh = h.graphBox.w - h.graphBox.y;\n"
"        float2 gp = lp - h.graphBox.xy;\n"
"        col = float4(0.02, 0.025, 0.035, 0.90);\n"
"        float bdr = h.pxScale;\n"
"        if (gp.x < bdr || gp.x > gw - bdr || gp.y < bdr || gp.y > gh - bdr) {\n"
"            col = float4(1.0, 1.0, 1.0, 0.16);\n"
"        } else {\n"
"            float u = clamp((gp.x - bdr) / max(gw - 2.0 * bdr, 1.0), 0.0, 0.9999);\n"
"            float yNorm = 1.0 - clamp((gp.y - bdr) / max(gh - 2.0 * bdr, 1.0), 0.0, 1.0);\n"
"            float pxNorm = h.pxScale / max(gh - 2.0 * bdr, 1.0);\n"
"            // 16.67ms (60 FPS) & 33.33ms (30 FPS) horizontal guide lines\n"
"            if (abs(yNorm - 0.3333) < pxNorm * 0.65) col = float4(0.24, 0.78, 0.45, 0.32);\n"
"            if (abs(yNorm - 0.6667) < pxNorm * 0.65) col = float4(0.95, 0.72, 0.20, 0.32);\n"
"            // Subtle cyan CPU-ms reference line\n"
"            if (h.cpuMsNorm > 0.005 && abs(yNorm - clamp(h.cpuMsNorm, 0.0, 0.98)) < pxNorm * 0.65) {\n"
"                if ((int(gp.x / (3.0 * h.pxScale)) & 1) == 0) col = float4(0.35, 0.85, 1.0, 0.50);\n"
"            }\n"
"            uint si = uint(u * 128.0);\n"
"            uint startSlot = (h.graphCount < 128u) ? (128u - h.graphCount) : 0u;\n"
"            if (si >= startSlot && h.graphCount > 0u) {\n"
"                uint idx = si - startSlot;\n"
"                uint word = h.graphMs[idx >> 2];\n"
"                uint b = (word >> ((idx & 3u) * 8u)) & 0xffu;\n"
"                float ms = float(b & 0x7fu) * 0.4;\n"
"                bool stut = ((b & 0x80u) != 0u);\n"
"                float hNorm = clamp(ms / 50.0, 0.02, 1.0);\n"
"                float3 barRgb = (stut || ms >= 26.0) ? float3(1.00, 0.24, 0.24)\n"
"                              : (ms >= 17.8)         ? float3(1.00, 0.78, 0.22)\n"
"                                                     : float3(0.24, 0.92, 0.50);\n"
"                if (yNorm <= hNorm) {\n"
"                    float edge = (hNorm - yNorm < pxNorm * 1.6) ? 1.0 : (stut ? 0.52 : 0.30);\n"
"                    col = float4(mix(col.rgb, barRgb, edge), 0.94);\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    return col;\n"
"}\n";

// ---- Transparent-to-input Metal host NSView & borderless FS window ----------
@interface M32MetalOverlayView : NSView
@end
@implementation M32MetalOverlayView
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }
- (BOOL)isOpaque { return YES; }
@end

@interface M32FSWindow : NSWindow
@end
@implementation M32FSWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen { (void)screen; return frameRect; }
- (void)keyDown:(NSEvent *)ev { (void)ev; }
- (void)keyUp:(NSEvent *)ev { (void)ev; }
@end

// ---- Global presenter & fullscreen state ------------------------------------
#define RING_N 3

struct gl_slot {
	IOSurfaceRef surf;
	GLuint tex;
	GLuint fbo;
	id<MTLTexture> mtlTex;
};

struct fg_params {
	uint32_t sampleCount;
	float cutThreshold;
	float alpha;
	float flowW;
};

struct hud_uniforms {
	float boxPx[4];
	float screenPx[2];
	float pxScale;
	uint32_t lineCount;
	uint32_t lineLen[4];
	uint32_t chars[64];
	float graphBox[4];
	uint32_t graphCount;
	uint32_t graphFlags;
	float cpuMsNorm;
	float gpuMsNorm;
	uint32_t graphMs[32];
};

struct present_uniforms {
	float dstRect[4];
	float sharpen;
	uint32_t hasUI;
	uint32_t fgFast;
	uint32_t pad2;
};

int m32_telltale_mode = 0;

static int g_inited = 0;
static int g_metal_enabled = 0;
static int g_upscale_enabled = 0;
static int g_fg_enabled = 0;
static int g_aa_enabled = 0;
static int g_full_mac_screen = 0;
static int g_ui_split_enabled = 0;
static int g_render_scale = 100; // 3D internal resolution % (35, 50, 67, 75, 100)
static int g_hud_enabled = 0;
static int g_fps_limit = 0;
static float g_scale_override = 0.0f;

// 3D-world vs UI separation state
static int g_in_ui_pass = 0;
static int g_world_captured = 0;
static int g_world_slot = 0;
static int g_3d_w = 0, g_3d_h = 0;
static int g_last_gl_w = 0, g_last_gl_h = 0;
static CGLContextObj g_last_gl_cgl = NULL;

// Fullscreen state
static int g_fs_active = 0;
static int g_sdl_fs_active = 0;
static NSWindow *g_sdl_fs_win = nil;
static int g_fs_req_w = 0, g_fs_req_h = 0;
static NSOpenGLContext *g_fs_ctx = nil;
static NSWindow *g_fs_window = nil;
static NSWindow *g_prev_window = nil;
static NSView *g_fs_gl_view = nil;
static double g_fs_dst_x = 0, g_fs_dst_y = 0, g_fs_dst_w = 0, g_fs_dst_h = 0;

// Metal objects
static id<MTLDevice> g_dev = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLCommandQueue> g_present_queue = nil;
static id<MTLEvent> g_compute_ev = nil;
static uint64_t g_compute_seq = 0;
static id<MTLRenderPipelineState> g_pso_present = nil;
static id<MTLRenderPipelineState> g_pso_present_fg = nil;
static id<MTLRenderPipelineState> g_pso_hud = nil;
static id<MTLComputePipelineState> g_pso_aa = nil;
static id<MTLComputePipelineState> g_pso_copy = nil;
static id<MTLComputePipelineState> g_pso_luma = nil;
static id<MTLComputePipelineState> g_pso_luma_pyr = nil;
static id<MTLComputePipelineState> g_pso_flow_coarse = nil;
static id<MTLComputePipelineState> g_pso_flow_refine = nil;
static id<MTLComputePipelineState> g_pso_smooth = nil;
static id<MTLBuffer> g_sad_buf[2] = { nil, nil };

static M32MetalOverlayView *g_overlay_view = nil;
static CAMetalLayer *g_metal_layer = nil;
static NSView *g_attached_parent = nil;
static pthread_mutex_t g_layer_lk = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_hud_lk = PTHREAD_MUTEX_INITIALIZER;
static int g_monitor_installed = 0;
static int g_app_obs_installed = 0;
static int g_app_was_active = 0;

// Capture ring (GL -> IOSurface -> Metal): separate sizes for 3D world vs full-res UI
static CGLContextObj g_ring_cgl = NULL;
static int g_ring_w = 0, g_ring_h = 0;
static int g_ui_ring_w = 0, g_ui_ring_h = 0;
static struct gl_slot g_ring[RING_N];
static struct gl_slot g_ui_ring[RING_N];
static int g_ring_idx = 0;
static int g_ui_ring_idx = 0;

// Upscaler, AA & 3-level pyramid bidirectional FG working textures
static id<MTLFXSpatialScaler> g_mfx_scaler = nil;
static id<MTLTexture> g_aa_tex = nil;
static int g_up_in_w = 0, g_up_in_h = 0;
static int g_up_out_w = 0, g_up_out_h = 0;
static int g_using_mfx = 0;
#define HIST_N 3
static id<MTLTexture> g_hist_tex[HIST_N] = { nil, nil, nil };
static id<MTLTexture> g_luma_pyr[HIST_N][3]; // [histIdx][level 0=L0, 1=L1, 2=L2]
static id<MTLTexture> g_flow_tmp[3];    // [level] raw flow scratch
static id<MTLTexture> g_flow_fwd[3];    // [level] smoothed fwd (curr->prev)
static id<MTLTexture> g_flow_bwd[3];    // [level] smoothed bwd (prev->curr)
static id<MTLTexture> g_flow_fwd_out[2] = { nil, nil }; // ping-pong L0 fwd for async present
static id<MTLTexture> g_flow_bwd_out[2] = { nil, nil }; // ping-pong L0 bwd for async present
static int g_fg_idx = 0;
static int g_pyr_w[3] = { 0, 0, 0 }, g_pyr_h[3] = { 0, 0, 0 };
static int g_hist_idx = 0;
static int g_has_prev = 0;

// On-screen Metal HUD text, frametime graph & telemetry state (protected by g_hud_lk)
static char g_hud_line0[64] = "METAL READY";
static char g_hud_line1[64] = "";
static char g_hud_line2[64] = "";
static char g_hud_line3[64] = "";
static double g_hud_notch_px = 0.0;
static double g_hud_scale = 2.0;
static int g_tel_inflight = 0;
static uint64_t g_tel_last_ns = 0;

// System telemetry values updated off-thread (1 Hz) + per-frame CPU/GPU ms & stutter history
static int    g_tel_cpu_pct = -1;
static int    g_tel_gpu_pct = -1;
static double g_tel_used_gb = 0.0;
static double g_tel_tot_gb  = 0.0;
static double g_tel_app_gb  = 0.0;
static double g_hud_cpu_ms  = 0.0;
static double g_hud_gpu_scene_ms = 0.0;
static double g_hud_gpu_comp_ms = 0.0;
static double g_hud_gpu_pres_ms = 0.0;
static __thread uint64_t g_prev_thread_cpu_ns = 0;

#define FT_HIST_N 128
static float    g_ft_ring[FT_HIST_N];
static uint8_t  g_ft_packed[FT_HIST_N]; // bits 0..6: clamp(ms*2.5, 1, 127), bit 7: stutter
static uint32_t g_ft_head = 0;
static uint32_t g_ft_count = 0;
static uint64_t g_ft_total = 0;
static uint64_t g_ft_prev_ns = 0;
static double   g_ft_ema_ms = 16.67;
static uint32_t g_stutter_total = 0;
static uint64_t g_stutter_last_ns = 0;
static float    g_stutter_last_ms = 0.0f;

void m32_present_scene_time(double ms)
{
	if (ms <= 0.0 || ms > 200.0) return;
	pthread_mutex_lock(&g_hud_lk);
	g_hud_gpu_scene_ms = g_hud_gpu_scene_ms < 0.01 ? ms : g_hud_gpu_scene_ms * 0.85 + ms * 0.15;
	pthread_mutex_unlock(&g_hud_lk);
}

static void record_gpu_compute_ms(double ms)
{
	if (ms <= 0.0 || ms > 200.0) return;
	pthread_mutex_lock(&g_hud_lk);
	g_hud_gpu_comp_ms = (g_hud_gpu_comp_ms < 0.01) ? ms : (g_hud_gpu_comp_ms * 0.85 + ms * 0.15);
	pthread_mutex_unlock(&g_hud_lk);
}

static void record_gpu_present_ms(double ms)
{
	if (ms <= 0.0 || ms > 200.0) return;
	pthread_mutex_lock(&g_hud_lk);
	g_hud_gpu_pres_ms = (g_hud_gpu_pres_ms < 0.01) ? ms : (g_hud_gpu_pres_ms * 0.85 + ms * 0.15);
	pthread_mutex_unlock(&g_hud_lk);
}

static void record_frame_telemetry(uint64_t now)
{
	// Measure render-thread CPU time per frame (excludes sleep/idle time)
	// Under Rosetta CLOCK_THREAD_CPUTIME_ID can report native ticks as ns.
	// Mach thread accounting returns seconds and microseconds on both ISAs.
	thread_basic_info_data_t info;
	mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
	uint64_t cns = 0;
	if (thread_info(pthread_mach_thread_np(pthread_self()), THREAD_BASIC_INFO,
	                (thread_info_t)&info, &count) == KERN_SUCCESS) {
		cns = ((uint64_t)info.user_time.seconds + info.system_time.seconds) * 1000000000ull
		    + ((uint64_t)info.user_time.microseconds + info.system_time.microseconds) * 1000ull;
	}
	double cpuMs = -1.0;
	if (g_prev_thread_cpu_ns > 0 && cns >= g_prev_thread_cpu_ns) {
		double d = (double)(cns - g_prev_thread_cpu_ns) * 1e-6;
		if (d >= 0.0 && d < 200.0) cpuMs = d;
	}
	g_prev_thread_cpu_ns = cns;

	double fms = -1.0;
	if (g_ft_prev_ns > 0 && now > g_ft_prev_ns) {
		double d = (double)(now - g_ft_prev_ns) * 1e-6;
		if (d >= 0.5 && d < 500.0) fms = d; // ignore alt-tab/focus pauses >= 500ms
	}
	g_ft_prev_ns = now;
	if (fms < 0.0 && cpuMs < 0.0) return;

	pthread_mutex_lock(&g_hud_lk);
	if (cpuMs >= 0.0) {
		g_hud_cpu_ms = (g_hud_cpu_ms < 0.01) ? cpuMs : (g_hud_cpu_ms * 0.85 + cpuMs * 0.15);
	}
	if (fms >= 0.0) {
		g_ft_total++;
		int isStut = 0;
		if (g_ft_total > 30) {
			if ((fms > 25.0 && fms > g_ft_ema_ms * 1.55) || fms > 50.0) {
				isStut = 1;
				g_stutter_total++;
				g_stutter_last_ns = now;
				g_stutter_last_ms = (float)fms;
			}
			// Keep EMA anchored to steady frames so a spike doesn't hide the next spike
			double clamped = fms > g_ft_ema_ms * 2.0 ? g_ft_ema_ms * 2.0 : fms;
			g_ft_ema_ms = g_ft_ema_ms * 0.92 + clamped * 0.08;
		} else {
			g_ft_ema_ms = (g_ft_total == 1) ? fms : (g_ft_ema_ms * 0.8 + fms * 0.2);
		}
		int q = (int)llround(fms * 2.5);
		if (q < 1) q = 1;
		if (q > 127) q = 127;
		g_ft_ring[g_ft_head]   = (float)fms;
		g_ft_packed[g_ft_head] = (uint8_t)q | (isStut ? 0x80u : 0u);
		g_ft_head = (g_ft_head + 1u) & (FT_HIST_N - 1u);
		if (g_ft_count < FT_HIST_N) g_ft_count++;
	}
	pthread_mutex_unlock(&g_hud_lk);
}

// Live physical key state table (replaces TCC-blocked CGEventSourceKeyState on macOS 15+)
static uint8_t g_key_down[256];

int m32_is_key_down(uint32_t cg_keycode)
{
	if (cg_keycode >= 256) return 0;
	return __atomic_load_n(&g_key_down[cg_keycode], __ATOMIC_RELAXED) != 0;
}

static void clear_key_state(void)
{
	memset(g_key_down, 0, sizeof g_key_down);
}

static void track_key_event(NSEvent *ev)
{
	if (!ev) return;
	NSEventType t = ev.type;
	if (t == NSEventTypeKeyDown) {
		unsigned short kc = ev.keyCode;
		if (kc < 256) __atomic_store_n(&g_key_down[kc], 1, __ATOMIC_RELAXED);
	} else if (t == NSEventTypeKeyUp) {
		unsigned short kc = ev.keyCode;
		if (kc < 256) __atomic_store_n(&g_key_down[kc], 0, __ATOMIC_RELAXED);
	} else if (t == NSEventTypeFlagsChanged) {
		NSEventModifierFlags f = ev.modifierFlags;
		uint8_t sh = (f & NSEventModifierFlagShift)   ? 1 : 0;
		uint8_t ct = (f & NSEventModifierFlagControl) ? 1 : 0;
		uint8_t op = (f & NSEventModifierFlagOption)  ? 1 : 0;
		uint8_t cm = (f & NSEventModifierFlagCommand) ? 1 : 0;
		uint8_t cp = (f & NSEventModifierFlagCapsLock)? 1 : 0;
		__atomic_store_n(&g_key_down[56], sh, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[60], sh, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[59], ct, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[62], ct, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[58], op, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[61], op, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[55], cm, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[54], cm, __ATOMIC_RELAXED);
		__atomic_store_n(&g_key_down[57], cp, __ATOMIC_RELAXED);
	}
}

// Frame gen async second-frame presentation (overlaps VSync wait with next frame's CPU/GL!)
static dispatch_queue_t g_present_q = NULL;
static dispatch_semaphore_t g_fg_cb2_sem = NULL;
static uint64_t g_present_gen = 0;
static uint64_t g_last_frame_ns = 0;
static double g_smooth_dt_ns = 16666667.0;

// FPS limiter & stats
static uint64_t g_next_deadline_ns = 0;
static uint64_t g_stats_start_ns = 0;
static uint32_t g_stats_base_frames = 0;
static uint32_t g_stats_out_frames = 0;
static NSString *g_orig_title = nil;
static void (*g_frame_cb)(void) = NULL;
static int g_prof_enabled = 0;
static uint64_t g_prof_last_end_ns = 0;
static double g_prof_last_nd_ms = 0.0;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static double physical_display_scale(void)
{
	CGDisplayModeRef m = CGDisplayCopyDisplayMode(CGMainDisplayID());
	double s = 2.0;
	if (m) {
		size_t pw = CGDisplayModeGetPixelWidth(m);
		size_t lw = CGDisplayModeGetWidth(m);
		if (lw > 0 && pw >= lw) s = (double)pw / (double)lw;
		CGDisplayModeRelease(m);
	}
	if (s < 1.0) s = 1.0;
	if (s > 3.0) s = 3.0;
	return s;
}

static void init_config_once(void)
{
	if (g_inited) return;
	g_inited = 1;

	// Default Metal AA / 3D-UI split / HUD on only for Telltale Tool games;
	// non-Telltale apps stay completely untouched unless explicitly configured via env.
	if (m32_telltale_mode) {
		g_aa_enabled = 1;
		g_ui_split_enabled = 1;
		g_hud_enabled = 1;
	}

	const char *e_up = getenv("MAC32_METAL_UPSCALE");
	const char *e_fg = getenv("MAC32_METAL_FG");
	const char *e_aa = getenv("MAC32_METAL_AA");
	const char *e_fs = getenv("MAC32_FULL_SCREEN");
	const char *e_ui = getenv("MAC32_UI_SPLIT");
	const char *e_rs = getenv("MAC32_RENDER_SCALE");
	const char *e_m  = getenv("MAC32_METAL");
	const char *e_fps = getenv("MAC32_FPS_LIMIT");
	const char *e_hud = getenv("MAC32_HUD");
	const char *e_sc  = getenv("MAC32_METAL_SCALE");
	const char *e_pr  = getenv("MAC32_PROF");
	if (e_pr) g_prof_enabled = atoi(e_pr) != 0;

	if (e_up) { int v = atoi(e_up); g_upscale_enabled = (v >= 0 && v <= 3) ? v : (v ? 1 : 0); }
	if (e_fg) { int v = atoi(e_fg); g_fg_enabled = (v >= 0 && v <= 2) ? v : (v ? 1 : 0); }
	if (e_aa) g_aa_enabled = atoi(e_aa) != 0;
	if (e_fs) {
		int v = atoi(e_fs);
		g_full_mac_screen = (v == 1 || v == 2) ? v : 0;
	}
	if (e_ui) g_ui_split_enabled = atoi(e_ui) != 0;
	if (e_rs) {
		int rs = atoi(e_rs);
		if (rs >= 35 && rs <= 100) g_render_scale = rs;
	}
	if (e_fps) g_fps_limit = atoi(e_fps);
	if (e_hud) g_hud_enabled = atoi(e_hud) != 0;
	if (e_sc) g_scale_override = (float)atof(e_sc);

	if (e_m) g_metal_enabled = atoi(e_m) != 0;
	else g_metal_enabled = (g_upscale_enabled || g_fg_enabled || g_aa_enabled) ? 1 : 0;

	if (gl_metal_enabled) g_metal_enabled = 1;
	if (g_fps_limit < 0) g_fps_limit = 0;
	g_present_q = dispatch_queue_create("com.mac32.metal.present", DISPATCH_QUEUE_SERIAL);
	g_fg_cb2_sem = dispatch_semaphore_create(1);
}

int m32_metal_wants_present(void)
{
	init_config_once();
	return m32_telltale_mode || g_metal_enabled || g_fs_active ||
	       g_fps_limit > 0 || g_hud_enabled || g_frame_cb != NULL;
}

static void install_hotkey_monitor_once(void)
{
	if (g_monitor_installed || ![NSThread isMainThread]) return;
	if (!m32_telltale_mode && !g_metal_enabled && !g_fs_active) return;
	g_monitor_installed = 1;
	NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged;
	[NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *ev) {
		return m32_metal_handle_event(ev) ? nil : ev;
	}];
}

static int init_metal_once(void)
{
	if (g_dev) return 1;
	g_dev = MTLCreateSystemDefaultDevice();
	if (!g_dev) {
		fprintf(stderr, "[mac32] metal: no Metal device available; disabling Metal presenter\n");
		g_metal_enabled = 0;
		return 0;
	}
	g_queue = [g_dev newCommandQueue];
	g_present_queue = [g_dev newCommandQueue];
	g_compute_ev = [g_dev newEvent];
	NSError *err = nil;
	id<MTLLibrary> lib = [g_dev newLibraryWithSource:kMetalShadersSource options:nil error:&err];
	if (!lib) {
		fprintf(stderr, "[mac32] metal: shader compile failed: %s\n", err ? err.localizedDescription.UTF8String : "?");
		[g_queue release]; g_queue = nil;
		[g_present_queue release]; g_present_queue = nil;
		[g_compute_ev release]; g_compute_ev = nil;
		[g_dev release]; g_dev = nil;
		g_metal_enabled = 0;
		return 0;
	}

	MTLRenderPipelineDescriptor *rpd = [[MTLRenderPipelineDescriptor alloc] init];
	id<MTLFunction> vfn = [lib newFunctionWithName:@"vs_present"];
	id<MTLFunction> ffn = [lib newFunctionWithName:@"fs_present"];
	rpd.vertexFunction = vfn;
	rpd.fragmentFunction = ffn;
	rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	g_pso_present = [g_dev newRenderPipelineStateWithDescriptor:rpd error:&err];
	[ffn release];
	id<MTLFunction> fgfn = [lib newFunctionWithName:@"fs_present_fg"];
	rpd.fragmentFunction = fgfn;
	g_pso_present_fg = [g_dev newRenderPipelineStateWithDescriptor:rpd error:&err];
	[vfn release]; [fgfn release]; [rpd release];

	MTLRenderPipelineDescriptor *hpd = [[MTLRenderPipelineDescriptor alloc] init];
	id<MTLFunction> hvfn = [lib newFunctionWithName:@"vs_hud"];
	id<MTLFunction> hffn = [lib newFunctionWithName:@"fs_hud"];
	hpd.vertexFunction = hvfn;
	hpd.fragmentFunction = hffn;
	hpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	hpd.colorAttachments[0].blendingEnabled = YES;
	hpd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
	hpd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	hpd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	hpd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	g_pso_hud = [g_dev newRenderPipelineStateWithDescriptor:hpd error:&err];
	[hvfn release]; [hffn release]; [hpd release];

	id<MTLFunction> fn;
	fn = [lib newFunctionWithName:@"k_metal_aa"];     g_pso_aa          = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_upscale_copy"]; g_pso_copy        = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_luma_ds"];      g_pso_luma        = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_luma_pyr"];     g_pso_luma_pyr    = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_flow_coarse"];  g_pso_flow_coarse = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_flow_refine"];  g_pso_flow_refine = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	fn = [lib newFunctionWithName:@"k_flow_smooth"];  g_pso_smooth      = [g_dev newComputePipelineStateWithFunction:fn error:&err]; [fn release];
	[lib release];

	g_sad_buf[0] = [g_dev newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModePrivate];
	g_sad_buf[1] = [g_dev newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModePrivate];

	if (!g_pso_present || !g_pso_present_fg || !g_pso_hud || !g_pso_aa || !g_pso_copy || !g_pso_luma || !g_pso_luma_pyr ||
	    !g_pso_flow_coarse || !g_pso_flow_refine || !g_pso_smooth || !g_present_queue || !g_compute_ev) {
		fprintf(stderr, "[mac32] metal: pipeline creation failed: %s\n", err ? err.localizedDescription.UTF8String : "?");
		g_metal_enabled = 0;
		return 0;
	}
	fprintf(stderr, "[mac32] metal: initialized on %s (MetalFX Spatial=%s mode=%d, Optical-Flow FG=%s, FPS cap=%d)\n",
		g_dev.name.UTF8String,
		[MTLFXSpatialScalerDescriptor supportsDevice:g_dev] ? "ready" : "fallback",
		g_upscale_enabled,
		g_fg_enabled == 2 ? "2x-quality" : (g_fg_enabled == 1 ? "2x-fast" : "off"), g_fps_limit);
	return 1;
}

id<MTLCommandQueue> m32_present_queue(void)
{
	init_config_once();
	return init_metal_once() ? g_queue : nil;
}

static void destroy_ring(void)
{
	if (g_ring_cgl && CGLGetCurrentContext() == g_ring_cgl) {
		for (int i = 0; i < RING_N; i++) {
			if (g_ring[i].fbo) glDeleteFramebuffersEXT(1, &g_ring[i].fbo);
			if (g_ring[i].tex) glDeleteTextures(1, &g_ring[i].tex);
			if (g_ui_ring[i].fbo) glDeleteFramebuffersEXT(1, &g_ui_ring[i].fbo);
			if (g_ui_ring[i].tex) glDeleteTextures(1, &g_ui_ring[i].tex);
		}
	}
	for (int i = 0; i < RING_N; i++) {
		g_ring[i].fbo = 0; g_ring[i].tex = 0;
		if (g_ring[i].mtlTex) { [g_ring[i].mtlTex release]; g_ring[i].mtlTex = nil; }
		if (g_ring[i].surf) { CFRelease(g_ring[i].surf); g_ring[i].surf = NULL; }
		g_ui_ring[i].fbo = 0; g_ui_ring[i].tex = 0;
		if (g_ui_ring[i].mtlTex) { [g_ui_ring[i].mtlTex release]; g_ui_ring[i].mtlTex = nil; }
		if (g_ui_ring[i].surf) { CFRelease(g_ui_ring[i].surf); g_ui_ring[i].surf = NULL; }
	}
	g_ring_cgl = NULL;
	g_ring_w = g_ring_h = 0;
	g_ui_ring_w = g_ui_ring_h = 0;
	g_world_captured = 0;
	g_in_ui_pass = 0;
	m32_gl_invalidate_state_cache();
	g_has_prev = 0;
}

static int alloc_ring_slot(CGLContextObj cgl, int w, int h, NSDictionary *props,
			   MTLTextureDescriptor *td, struct gl_slot *dst)
{
	IOSurfaceRef surf = IOSurfaceCreate((CFDictionaryRef)props);
	if (!surf) return 0;
	GLuint tex = 0, fbo = 0;
	glGenTextures(1, &tex);
	glBindTexture(GL_TEXTURE_RECTANGLE_ARB, tex);
	CGLError ce = CGLTexImageIOSurface2D(cgl, GL_TEXTURE_RECTANGLE_ARB, GL_RGBA,
					     w, h, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, surf, 0);
	if (ce != kCGLNoError) {
		glDeleteTextures(1, &tex);
		CFRelease(surf);
		return 0;
	}
	glGenFramebuffersEXT(1, &fbo);
	glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, fbo);
	glFramebufferTexture2DEXT(GL_DRAW_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT,
				  GL_TEXTURE_RECTANGLE_ARB, tex, 0);
	if (glCheckFramebufferStatusEXT(GL_DRAW_FRAMEBUFFER_EXT) != GL_FRAMEBUFFER_COMPLETE_EXT) {
		glDeleteFramebuffersEXT(1, &fbo);
		glDeleteTextures(1, &tex);
		CFRelease(surf);
		return 0;
	}
	id<MTLTexture> mt = [g_dev newTextureWithDescriptor:td iosurface:surf plane:0];
	if (!mt) {
		glDeleteFramebuffersEXT(1, &fbo);
		glDeleteTextures(1, &tex);
		CFRelease(surf);
		return 0;
	}
	dst->surf = surf;
	dst->tex = tex;
	dst->fbo = fbo;
	dst->mtlTex = mt;
	return 1;
}

static int ensure_ring(CGLContextObj cgl, int w3d, int h3d, int uiW, int uiH)
{
	if (w3d <= 0 || h3d <= 0 || uiW <= 0 || uiH <= 0) return 0;
	if (g_ring_cgl == cgl && g_ring_w == w3d && g_ring_h == h3d &&
	    g_ui_ring_w == uiW && g_ui_ring_h == uiH &&
	    g_ring[0].surf && g_ui_ring[0].surf) return 1;
	destroy_ring();
	g_ring_cgl = cgl;
	g_ring_w = w3d; g_ring_h = h3d;
	g_ui_ring_w = uiW; g_ui_ring_h = uiH;

	GLint prevTex = 0, prevFbo = 0;
	glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE_ARB, &prevTex);
	glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING_EXT, &prevFbo);

	NSDictionary *props3d = @{
		(id)kIOSurfaceWidth: @(w3d),
		(id)kIOSurfaceHeight: @(h3d),
		(id)kIOSurfaceBytesPerElement: @4,
		(id)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
	};
	MTLTextureDescriptor *td3d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
											width:(NSUInteger)w3d
										       height:(NSUInteger)h3d
										    mipmapped:NO];
	td3d.storageMode = g_dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	td3d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

	NSDictionary *propsUi = @{
		(id)kIOSurfaceWidth: @(uiW),
		(id)kIOSurfaceHeight: @(uiH),
		(id)kIOSurfaceBytesPerElement: @4,
		(id)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
	};
	MTLTextureDescriptor *tdUi = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
											width:(NSUInteger)uiW
										       height:(NSUInteger)uiH
										    mipmapped:NO];
	tdUi.storageMode = g_dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	tdUi.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

	for (int i = 0; i < RING_N; i++) {
		if (!alloc_ring_slot(cgl, w3d, h3d, props3d, td3d, &g_ring[i]) ||
		    !alloc_ring_slot(cgl, uiW, uiH, propsUi, tdUi, &g_ui_ring[i])) {
			destroy_ring();
			break;
		}
	}

	glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, (GLuint)prevFbo);
	glBindTexture(GL_TEXTURE_RECTANGLE_ARB, (GLuint)prevTex);
	return g_ring[0].surf != NULL && g_ui_ring[0].surf != NULL;
}

static void ensure_work_textures(int inW, int inH, int outW, int outH)
{
	if (outW <= 0 || outH <= 0) return;
	if (g_up_in_w == inW && g_up_in_h == inH && g_up_out_w == outW && g_up_out_h == outH && g_hist_tex[0]) return;

	__atomic_add_fetch(&g_present_gen, 1, __ATOMIC_SEQ_CST);
	if (g_mfx_scaler) { [g_mfx_scaler release]; g_mfx_scaler = nil; }
	if (g_aa_tex)     { [g_aa_tex release];     g_aa_tex = nil; }
	for (int i = 0; i < HIST_N; i++) {
		if (g_hist_tex[i]) { [g_hist_tex[i] release]; g_hist_tex[i] = nil; }
		for (int lv = 0; lv < 3; lv++) {
			if (g_luma_pyr[i][lv]) { [g_luma_pyr[i][lv] release]; g_luma_pyr[i][lv] = nil; }
		}
	}
	for (int i = 0; i < 2; i++) {
		if (g_flow_fwd_out[i]) { [g_flow_fwd_out[i] release]; g_flow_fwd_out[i] = nil; }
		if (g_flow_bwd_out[i]) { [g_flow_bwd_out[i] release]; g_flow_bwd_out[i] = nil; }
	}
	for (int lv = 0; lv < 3; lv++) {
		if (g_flow_tmp[lv]) { [g_flow_tmp[lv] release]; g_flow_tmp[lv] = nil; }
		if (g_flow_fwd[lv]) { [g_flow_fwd[lv] release]; g_flow_fwd[lv] = nil; }
		if (g_flow_bwd[lv]) { [g_flow_bwd[lv] release]; g_flow_bwd[lv] = nil; }
	}

	g_up_in_w = inW; g_up_in_h = inH;
	g_up_out_w = outW; g_up_out_h = outH;
	g_using_mfx = 0;
	g_has_prev = 0;

	MTLTextureUsage outUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
	if (outW >= inW && outH >= inH && [MTLFXSpatialScalerDescriptor supportsDevice:g_dev]) {
		MTLFXSpatialScalerDescriptor *sd = [[MTLFXSpatialScalerDescriptor alloc] init];
		sd.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
		sd.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
		sd.inputWidth = (NSUInteger)inW;
		sd.inputHeight = (NSUInteger)inH;
		sd.outputWidth = (NSUInteger)outW;
		sd.outputHeight = (NSUInteger)outH;
		sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
		g_mfx_scaler = [sd newSpatialScalerWithDevice:g_dev];
		[sd release];
		if (g_mfx_scaler) {
			g_using_mfx = 1;
			outUsage |= g_mfx_scaler.outputTextureUsage;
		}
	}

	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
										      width:(NSUInteger)outW
										     height:(NSUInteger)outH
										  mipmapped:NO];
	MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
										      width:(NSUInteger)inW
										     height:(NSUInteger)inH
										  mipmapped:NO];
	ad.storageMode = MTLStorageModePrivate;
	ad.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	if (g_mfx_scaler) ad.usage |= g_mfx_scaler.colorTextureUsage;
	g_aa_tex = [g_dev newTextureWithDescriptor:ad];

	td.storageMode = MTLStorageModePrivate;
	td.usage = outUsage;
	for (int i = 0; i < HIST_N; i++) g_hist_tex[i] = [g_dev newTextureWithDescriptor:td];

	// 3-level Gaussian pyramid for bidirectional optical flow: L0 (~224px), L1 (~112px), L2 (~56px)
	int fw = 224;
	int fh = (int)llround((double)fw * (double)outH / (double)(outW > 0 ? outW : 1));
	fh = (fh + 3) & ~3;
	if (fh < 112) fh = 112;
	if (fh > 160) fh = 160;
	for (int lv = 0; lv < 3; lv++) {
		int lw = fw >> lv; if (lw < 32) lw = 32;
		int lh = fh >> lv; if (lh < 20) lh = 20;
		g_pyr_w[lv] = lw; g_pyr_h[lv] = lh;

		MTLTextureDescriptor *ld = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
											      width:(NSUInteger)lw
											     height:(NSUInteger)lh
											  mipmapped:NO];
		ld.storageMode = MTLStorageModePrivate;
		ld.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		for (int i = 0; i < HIST_N; i++) g_luma_pyr[i][lv] = [g_dev newTextureWithDescriptor:ld];

		MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
											      width:(NSUInteger)lw
											     height:(NSUInteger)lh
											  mipmapped:NO];
		fd.storageMode = MTLStorageModePrivate;
		fd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		g_flow_tmp[lv] = [g_dev newTextureWithDescriptor:fd];
		g_flow_fwd[lv] = [g_dev newTextureWithDescriptor:fd];
		g_flow_bwd[lv] = [g_dev newTextureWithDescriptor:fd];
		if (lv == 0) {
			g_flow_fwd_out[0] = [g_dev newTextureWithDescriptor:fd];
			g_flow_fwd_out[1] = [g_dev newTextureWithDescriptor:fd];
			g_flow_bwd_out[0] = [g_dev newTextureWithDescriptor:fd];
			g_flow_bwd_out[1] = [g_dev newTextureWithDescriptor:fd];
		}
	}

	LOG("metal: configured %dx%d -> %dx%d (MetalFX=%d, flowPyr=%dx%d -> %dx%d -> %dx%d)\n",
	    inW, inH, outW, outH, g_using_mfx, g_pyr_w[0], g_pyr_h[0], g_pyr_w[1], g_pyr_h[1], g_pyr_w[2], g_pyr_h[2]);
}

static void attach_overlay_to_view(NSView *parent, double scale, int *outDrawableW, int *outDrawableH)
{
	(void)scale;
	if (!parent) return;
	NSRect b = parent.bounds;
	if (b.size.width < 1 || b.size.height < 1) return;

	if (!g_overlay_view) {
		g_overlay_view = [[M32MetalOverlayView alloc] initWithFrame:b];
		g_overlay_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
		g_metal_layer = [[CAMetalLayer layer] retain];
		g_metal_layer.device = g_dev;
		g_metal_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
		g_metal_layer.framebufferOnly = YES;
		g_metal_layer.opaque = YES;
		g_metal_layer.displaySyncEnabled = YES;
		g_metal_layer.maximumDrawableCount = 3;
		g_metal_layer.allowsNextDrawableTimeout = YES;
		g_metal_layer.contentsGravity = kCAGravityResize;
		g_metal_layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
		g_overlay_view.layer = g_metal_layer;
		g_overlay_view.wantsLayer = YES;
	}
	if (g_attached_parent != parent) {
		[g_overlay_view removeFromSuperview];
		g_overlay_view.frame = b;
		[parent addSubview:g_overlay_view positioned:NSWindowAbove relativeTo:nil];
		g_attached_parent = parent;
		g_has_prev = 0;
		[CATransaction flush];
	} else if (!NSEqualRects(g_overlay_view.frame, b)) {
		g_overlay_view.frame = b;
		[CATransaction flush];
	}

	// Match CAMetalLayer colorspace to the display's native ColorSpace so toggling
	// MetalFX / Metal AA never darkens or shifts colors vs legacy macOS OpenGL.
	NSScreen *scr = (parent.window && parent.window.screen) ? parent.window.screen : [NSScreen mainScreen];
	CGColorSpaceRef wantCS = (scr && scr.colorSpace) ? scr.colorSpace.CGColorSpace : NULL;
	if (wantCS && g_metal_layer.colorspace != wantCS) {
		g_metal_layer.colorspace = wantCS;
	}

	// Match contentsScale to the window's backingScaleFactor so CoreAnimation never
	// shrinks the layer into a quarter of the view, while sizing drawableSize to
	// physical Retina pixels so MetalFX stays crisp even when Mac32.app Info.plist
	// keeps NSHighResolutionCapable=false for non-Telltale apps.
	double layerScale = parent.window ? parent.window.backingScaleFactor : physical_display_scale();
	if (layerScale < 1.0) layerScale = 1.0;
	double physScale = physical_display_scale();
	double drawScale = physScale > layerScale ? physScale : layerScale;

	// (in window points: the bounds are larger in a window m32_win_fit made)
	NSSize pts = [parent convertSize:b.size toView:nil];
	int dw = (int)llround(fabs(pts.width) * drawScale);
	int dh = (int)llround(fabs(pts.height) * drawScale);
	if (dw < 1) dw = 1;
	if (dh < 1) dh = 1;
	BOOL wantSync = g_fg_enabled ? YES : NO;
	static CAMetalLayer *s_lay_obj = nil;
	static BOOL s_lay_sync = NO;
	static double s_lay_scale = 0.0;
	static int s_lay_dw = 0, s_lay_dh = 0;
	if (s_lay_obj != g_metal_layer || s_lay_sync != wantSync ||
	    fabs(s_lay_scale - layerScale) > 0.01 || s_lay_dw != dw || s_lay_dh != dh ||
	    !CGRectEqualToRect(g_metal_layer.frame, NSRectToCGRect(g_overlay_view.bounds))) {
		pthread_mutex_lock(&g_layer_lk);
		g_metal_layer.frame = NSRectToCGRect(g_overlay_view.bounds);
		if (g_metal_layer.displaySyncEnabled != wantSync) {
			g_metal_layer.displaySyncEnabled = wantSync;
		}
		if (fabs(g_metal_layer.contentsScale - layerScale) > 0.01) {
			g_metal_layer.contentsScale = layerScale;
		}
		if ((int)g_metal_layer.drawableSize.width != dw || (int)g_metal_layer.drawableSize.height != dh) {
			g_metal_layer.drawableSize = CGSizeMake(dw, dh);
		}
		pthread_mutex_unlock(&g_layer_lk);
		s_lay_obj = g_metal_layer;
		s_lay_sync = wantSync;
		s_lay_scale = layerScale;
		s_lay_dw = dw;
		s_lay_dh = dh;
	}
	*outDrawableW = dw;
	*outDrawableH = dh;
}

static void detach_overlay(void)
{
	pthread_mutex_lock(&g_layer_lk);
	__atomic_add_fetch(&g_present_gen, 1, __ATOMIC_SEQ_CST);
	if (g_overlay_view && g_overlay_view.superview) {
		[g_overlay_view removeFromSuperview];
	}
	g_attached_parent = nil;
	g_has_prev = 0;
	pthread_mutex_unlock(&g_layer_lk);
	if (g_fs_active && g_fs_ctx && g_fs_window) {
		[g_fs_ctx setView:g_fs_window.contentView];
		[g_fs_ctx update];
	}
}

static int encode_present_tex(id<MTLCommandBuffer> cb, id<MTLTexture> tex, id<MTLTexture> uiTex,
			      float sharpen, float ndcX, float ndcY, float ndcW, float ndcH,
			      double afterMinDurSec, double *outNdMs,
			      id<MTLTexture> fgPrevTex, id<MTLTexture> fgFlowFwd, id<MTLTexture> fgFlowBwd,
			      id<MTLBuffer> fgSadBuf, const struct fg_params *fgParams, uint32_t fgFast)
{
	if (!tex) return 0;
	CAMetalLayer *layer = nil;
	pthread_mutex_lock(&g_layer_lk);
	if (g_metal_layer && g_attached_parent) layer = [g_metal_layer retain];
	pthread_mutex_unlock(&g_layer_lk);
	if (!layer) return 0;

	uint64_t tNd0 = now_ns();
	id<CAMetalDrawable> dr = [layer nextDrawable];
	double ndMs = (double)(now_ns() - tNd0) * 1e-6;
	if (outNdMs) *outNdMs = ndMs;
	if (g_prof_enabled && ndMs > g_prof_last_nd_ms) g_prof_last_nd_ms = ndMs;
	[layer release];
	if (!dr) return 0;

	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = dr.texture;
	rp.colorAttachments[0].loadAction = MTLLoadActionClear;
	rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;

	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
	struct present_uniforms u = { { ndcX, ndcY, ndcW, ndcH }, sharpen, uiTex ? 1u : 0u, fgFast, 0 };
	if (fgPrevTex && fgFlowFwd && fgSadBuf && fgParams) {
		[enc setRenderPipelineState:g_pso_present_fg];
		[enc setVertexBytes:&u length:sizeof u atIndex:0];
		[enc setFragmentBytes:&u length:sizeof u atIndex:0];
		[enc setFragmentBuffer:fgSadBuf offset:0 atIndex:1];
		[enc setFragmentBytes:fgParams length:sizeof *fgParams atIndex:2];
		[enc setFragmentTexture:fgPrevTex atIndex:0];
		[enc setFragmentTexture:tex       atIndex:1];
		[enc setFragmentTexture:fgFlowFwd atIndex:2];
		[enc setFragmentTexture:(fgFlowBwd ?: fgFlowFwd) atIndex:3];
		[enc setFragmentTexture:(uiTex ?: tex) atIndex:4];
	} else {
		[enc setRenderPipelineState:g_pso_present];
		[enc setVertexBytes:&u length:sizeof u atIndex:0];
		[enc setFragmentBytes:&u length:sizeof u atIndex:0];
		[enc setFragmentTexture:tex atIndex:0];
		[enc setFragmentTexture:(uiTex ?: tex) atIndex:1];
	}
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

	// Crisp on-screen Metal Performance HUD (4 lines + live 128-frame frametime graph)
	if (g_hud_enabled && g_pso_hud) {
		char hl[4][64];
		double hscale, hnotch, hCpuMs, hGpuMs;
		uint8_t ftCopy[FT_HIST_N];
		uint32_t ftHead, ftCnt;
		uint64_t stutLastNs;
		pthread_mutex_lock(&g_hud_lk);
		strlcpy(hl[0], g_hud_line0, sizeof hl[0]);
		strlcpy(hl[1], g_hud_line1, sizeof hl[1]);
		strlcpy(hl[2], g_hud_line2, sizeof hl[2]);
		strlcpy(hl[3], g_hud_line3, sizeof hl[3]);
		hscale = g_hud_scale;
		hnotch = g_hud_notch_px;
		hCpuMs = g_hud_cpu_ms;
		hGpuMs = g_hud_gpu_scene_ms + g_hud_gpu_comp_ms + g_hud_gpu_pres_ms;
		ftHead = g_ft_head;
		ftCnt  = g_ft_count;
		stutLastNs = g_stutter_last_ns;
		memcpy(ftCopy, g_ft_packed, sizeof ftCopy);
		pthread_mutex_unlock(&g_hud_lk);
		if (hl[0][0]) {
			struct hud_uniforms hu;
			memset(&hu, 0, sizeof hu);
			uint32_t nLines = 0;
			size_t maxCols = 38;
			for (int ln = 0; ln < 4; ln++) {
				if (!hl[ln][0]) continue;
				size_t len = strlen(hl[ln]);
				if (len > 63) len = 63;
				hu.lineLen[nLines] = (uint32_t)len;
				if (len > maxCols) maxCols = len;
				for (size_t i = 0; i < len; i++) {
					size_t idx = (size_t)nLines * 64u + i;
					hu.chars[idx >> 2] |= ((uint32_t)(uint8_t)hl[ln][i]) << ((idx & 3) * 8);
				}
				nLines++;
			}
			hu.lineCount = nLines;
			float sc = (float)(hscale >= 1.5 ? 2.0 : 1.0);
			float graphH = 38.0f * sc;
			float bw = (16.0f + (float)maxCols * 6.0f) * sc;
			float textH = (10.0f + (float)nLines * 10.0f) * sc;
			float bh = textH + graphH + 6.0f * sc;
			float bx = 14.0f * sc;
			float by = (float)hnotch + 12.0f * sc;
			hu.boxPx[0] = bx; hu.boxPx[1] = by;
			hu.boxPx[2] = bx + bw; hu.boxPx[3] = by + bh;
			hu.screenPx[0] = (float)dr.texture.width;
			hu.screenPx[1] = (float)dr.texture.height;
			hu.pxScale = sc;

			// Pack oldest->newest samples into graphMs[32]
			hu.graphBox[0] = 8.0f * sc;
			hu.graphBox[1] = textH;
			hu.graphBox[2] = bw - 8.0f * sc;
			hu.graphBox[3] = textH + graphH;
			hu.graphCount = ftCnt;
			uint64_t nowt = now_ns();
			hu.graphFlags = (stutLastNs > 0 && nowt > stutLastNs && (nowt - stutLastNs) < 1200000000ULL) ? 1u : 0u;
			hu.cpuMsNorm  = (float)(hCpuMs / 50.0);
			hu.gpuMsNorm  = (float)(hGpuMs / 50.0);
			uint32_t oldest = (ftCnt < FT_HIST_N) ? 0u : ftHead;
			for (uint32_t i = 0; i < ftCnt; i++) {
				uint8_t b = ftCopy[(oldest + i) & (FT_HIST_N - 1u)];
				hu.graphMs[i >> 2] |= ((uint32_t)b) << ((i & 3u) * 8u);
			}

			[enc setRenderPipelineState:g_pso_hud];
			[enc setVertexBytes:&hu length:sizeof hu atIndex:0];
			[enc setFragmentBytes:&hu length:sizeof hu atIndex:0];
			[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		}
	}

	[enc endEncoding];
	if (afterMinDurSec > 0.001) {
		[cb presentDrawable:dr afterMinimumDuration:afterMinDurSec];
	} else {
		[cb presentDrawable:dr];
	}
	return 1;
}

static double screen_notch_inset_top(NSScreen *scr)
{
	if (!scr) return 0.0;
	if (@available(macOS 12.0, *)) {
		double top = scr.safeAreaInsets.top;
		if (top > 0.0) return top;
	}
	return 0.0;
}

static void compute_aspect_ndc(int srcW, int srcH, int dstW, int dstH, double notchTopPt,
			       float *ndcX, float *ndcY, float *ndcW, float *ndcH,
			       double screenX, double screenY, double screenW, double screenH)
{
	double availScreenH = screenH;
	double availDstH = (double)dstH;
	if ((g_fs_active || g_sdl_fs_active) && g_full_mac_screen == 2 && notchTopPt > 0.5 && screenH > notchTopPt + 100.0) {
		availScreenH = screenH - notchTopPt;
		availDstH = (double)dstH * (availScreenH / screenH);
	}
	double availFracY = availDstH / (double)dstH;

	double rw = 1.0, rh = 1.0;
	if (g_full_mac_screen == 0) {
		double srcAspect = (double)srcW / (double)srcH;
		double dstAspect = (double)dstW / availDstH;
		if (dstAspect > srcAspect * 1.002) {
			rw = srcAspect / dstAspect;
		} else if (srcAspect > dstAspect * 1.002) {
			rh = dstAspect / srcAspect;
		}
	}
	// In NO NOTCH mode (2), bottom of screen is NDC y = -1.0, top is -1.0 + 2*availFracY
	// (leaving the top notch strip pure black).
	double nh = 2.0 * rh * availFracY;
	*ndcW = (float)(2.0 * rw);
	*ndcH = (float)nh;
	*ndcX = (float)(-rw);
	*ndcY = (float)(-1.0 + (availFracY - rh * availFracY));

	if (g_fs_active) {
		double pw = screenW * rw;
		double ph = availScreenH * rh;
		g_fs_dst_w = pw;
		g_fs_dst_h = ph;
		g_fs_dst_x = screenX + (screenW - pw) * 0.5;
		g_fs_dst_y = screenY + (availScreenH - ph) * 0.5;
	}
}

// ---- Precision FPS limiter --------------------------------------------------
static void fps_limit_wait(void)
{
	int cap = g_fps_limit;
	if (cap <= 0) { g_next_deadline_ns = 0; return; }
	uint64_t period = (uint64_t)(1000000000.0 / (double)cap);
	uint64_t t = now_ns();
	if (g_next_deadline_ns == 0 || t > g_next_deadline_ns + period * 2) {
		g_next_deadline_ns = t + period;
		return;
	}
	while (t < g_next_deadline_ns) {
		uint64_t rem = g_next_deadline_ns - t;
		if (rem > 2000000ULL) {
			struct timespec ts;
			uint64_t sl = rem - 1500000ULL;
			ts.tv_sec = (time_t)(sl / 1000000000ULL);
			ts.tv_nsec = (long)(sl % 1000000000ULL);
			nanosleep(&ts, NULL);
		} else {
			sched_yield();
		}
		t = now_ns();
	}
	g_next_deadline_ns += period;
}

static int cf_dict_i64(CFDictionaryRef d, CFStringRef k, int64_t *out)
{
	if (!d || !k) return 0;
	CFTypeRef v = CFDictionaryGetValue(d, k);
	if (!v || CFGetTypeID(v) != CFNumberGetTypeID()) return 0;
	return CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, out) ? 1 : 0;
}

static int cf_dict_bool(CFDictionaryRef d, CFStringRef k)
{
	if (!d || !k) return 0;
	CFTypeRef v = CFDictionaryGetValue(d, k);
	if (!v) return 0;
	if (CFGetTypeID(v) == CFBooleanGetTypeID()) return CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
	int64_t n = 0;
	if (CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &n)) return n != 0;
	return 0;
}

static void sample_sys_telemetry_bg(void)
{
	// 1. System CPU utilization (%) via Mach HOST_CPU_LOAD_INFO delta
	static uint64_t s_prev_tot = 0, s_prev_busy = 0;
	int cpuPct = -1;
	host_cpu_load_info_data_t ci;
	mach_msg_type_number_t ccnt = HOST_CPU_LOAD_INFO_COUNT;
	if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&ci, &ccnt) == KERN_SUCCESS) {
		uint64_t busy = (uint64_t)ci.cpu_ticks[CPU_STATE_USER] +
				(uint64_t)ci.cpu_ticks[CPU_STATE_SYSTEM] +
				(uint64_t)ci.cpu_ticks[CPU_STATE_NICE];
		uint64_t tot = busy + (uint64_t)ci.cpu_ticks[CPU_STATE_IDLE];
		if (s_prev_tot > 0 && tot > s_prev_tot) {
			uint64_t db = busy - s_prev_busy, dt = tot - s_prev_tot;
			cpuPct = (int)llround(100.0 * (double)db / (double)dt);
			if (cpuPct < 0) cpuPct = 0;
			if (cpuPct > 100) cpuPct = 100;
		}
		s_prev_tot = tot;
		s_prev_busy = busy;
	}

	// 2. Apple Silicon GPU utilization (%) via IOKit IOAccelerator PerformanceStatistics
	int gpuPct = -1;
	io_iterator_t it = 0;
	if (IOServiceGetMatchingServices(kIOMasterPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS && it) {
		io_object_t svc;
		while ((svc = IOIteratorNext(it)) != 0) {
			CFMutableDictionaryRef props = NULL;
			if (IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
				CFDictionaryRef perf = CFDictionaryGetValue(props, CFSTR("PerformanceStatistics"));
				if (perf && CFGetTypeID(perf) == CFDictionaryGetTypeID()) {
					int64_t u = -1;
					if (!cf_dict_i64(perf, CFSTR("Device Utilization %"), &u))
						cf_dict_i64(perf, CFSTR("Renderer Utilization %"), &u);
					if (u >= 0 && (int)u > gpuPct) gpuPct = (int)u;
				}
				CFRelease(props);
			}
			IOObjectRelease(svc);
		}
		IOObjectRelease(it);
	}
	if (gpuPct > 100) gpuPct = 100;

	// 3. RAM used / total GB + game resident footprint (GB)
	static uint64_t s_total_ram = 0;
	if (!s_total_ram) {
		size_t sz = sizeof s_total_ram;
		sysctlbyname("hw.memsize", &s_total_ram, &sz, NULL, 0);
	}
	double totGB = (double)s_total_ram / (1024.0 * 1024.0 * 1024.0);
	double usedGB = 0.0, appGB = 0.0;
	vm_statistics64_data_t vm;
	mach_msg_type_number_t vcnt = HOST_VM_INFO64_COUNT;
	if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &vcnt) == KERN_SUCCESS) {
		uint64_t used = ((uint64_t)vm.active_count + (uint64_t)vm.wire_count +
				 (uint64_t)vm.compressor_page_count) * (uint64_t)vm_page_size;
		usedGB = (double)used / (1024.0 * 1024.0 * 1024.0);
	}
	task_vm_info_data_t tvm;
	mach_msg_type_number_t tcnt = TASK_VM_INFO_COUNT;
	if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&tvm, &tcnt) == KERN_SUCCESS) {
		appGB = (double)tvm.phys_footprint / (1024.0 * 1024.0 * 1024.0);
	}

	char l3[64];

	// 4. Battery %, Discharge/Charge Watts, and Remaining Time via AppleSmartBattery
	l3[0] = '\0';
	io_service_t bsvc = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleSmartBattery"));
	if (bsvc) {
		CFMutableDictionaryRef bp = NULL;
		if (IORegistryEntryCreateCFProperties(bsvc, &bp, kCFAllocatorDefault, 0) == KERN_SUCCESS && bp) {
			int64_t curCap = -1, maxCap = 100, volt = 0, amps = 0, mins = -1, rawCur = 0;
			cf_dict_i64(bp, CFSTR("CurrentCapacity"), &curCap);
			cf_dict_i64(bp, CFSTR("MaxCapacity"), &maxCap);
			cf_dict_i64(bp, CFSTR("Voltage"), &volt);
			if (!cf_dict_i64(bp, CFSTR("InstantAmperage"), &amps) || amps == 0)
				cf_dict_i64(bp, CFSTR("Amperage"), &amps);
			cf_dict_i64(bp, CFSTR("TimeRemaining"), &mins);
			if (mins <= 0 || mins >= 60000) cf_dict_i64(bp, CFSTR("AvgTimeToEmpty"), &mins);
			cf_dict_i64(bp, CFSTR("AppleRawCurrentCapacity"), &rawCur);
			int isChg = cf_dict_bool(bp, CFSTR("IsCharging"));
			int ext   = cf_dict_bool(bp, CFSTR("ExternalConnected"));

			int pct = (curCap >= 0 && maxCap > 0) ? (int)((curCap * 100) / maxCap) : (int)curCap;
			if (pct < 0) pct = 0;
			if (pct > 100) pct = 100;
			double watts = (double)volt * (double)amps * 1e-6;

			if (!ext || watts < -0.15) {
				if ((mins <= 0 || mins >= 6000) && amps < -20 && rawCur > 0) {
					mins = (rawCur * 60) / (-amps);
				}
				if (mins > 0 && mins < 6000) {
					snprintf(l3, sizeof l3, "BAT %d%%  -%.1fW  %dH%02dM LEFT",
						 pct, fabs(watts), (int)(mins / 60), (int)(mins % 60));
				} else {
					snprintf(l3, sizeof l3, "BAT %d%%  -%.1fW  CALC", pct, fabs(watts));
				}
			} else if (isChg || watts > 0.15) {
				if (mins > 0 && mins < 6000) {
					snprintf(l3, sizeof l3, "BAT %d%%  +%.1fW  CHG %dH%02dM",
						 pct, fabs(watts), (int)(mins / 60), (int)(mins % 60));
				} else {
					snprintf(l3, sizeof l3, "BAT %d%%  +%.1fW  CHARGING", pct, fabs(watts));
				}
			} else {
				snprintf(l3, sizeof l3, "BAT %d%%  AC POWER", pct);
			}
			CFRelease(bp);
		}
		IOObjectRelease(bsvc);
	}

	pthread_mutex_lock(&g_hud_lk);
	g_tel_cpu_pct = cpuPct;
	g_tel_gpu_pct = gpuPct;
	g_tel_used_gb = usedGB;
	g_tel_tot_gb  = totGB;
	g_tel_app_gb  = appGB;
	strlcpy(g_hud_line3, l3, sizeof g_hud_line3);
	pthread_mutex_unlock(&g_hud_lk);
}

static void update_hud_title(NSWindow *win, int inW, int inH, int outW, int outH)
{
	uint64_t t = now_ns();
	if (!g_stats_start_ns) { g_stats_start_ns = t; return; }
	uint64_t dt = t - g_stats_start_ns;
	if (dt < 500000000ULL) return; // update every 0.5s for snappy live stats
	double sec = (double)dt / 1e9;
	double baseFps = (double)g_stats_base_frames / sec;
	double outFps = (double)g_stats_out_frames / sec;
	double ms = outFps > 0.1 ? (1000.0 / outFps) : 0.0;
	g_stats_start_ns = t;
	g_stats_base_frames = 0;
	g_stats_out_frames = 0;

	// Refresh CPU / GPU / RAM / Battery off Main Thread once per second (0.00ms frame cost!)
	if (g_hud_enabled && (t - g_tel_last_ns >= 1000000000ULL || g_tel_last_ns == 0)) {
		if (__atomic_exchange_n(&g_tel_inflight, 1, __ATOMIC_ACQ_REL) == 0) {
			g_tel_last_ns = t;
			dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
				sample_sys_telemetry_bg();
				__atomic_store_n(&g_tel_inflight, 0, __ATOMIC_RELEASE);
			});
		}
	}

	// Compute 1% Low FPS, Max ms, Stutters, CPU ms, GPU ms from rolling 128-frame window
	double maxMs = 0.0, low1Fps = 0.0, cpuMs = 0.0, gpuMs = 0.0;
	int cpuPct = -1, gpuPct = -1;
	double usedGB = 0.0, totGB = 0.0, appGB = 0.0;
	uint32_t stutTot = 0;
	pthread_mutex_lock(&g_hud_lk);
	cpuPct = g_tel_cpu_pct;
	gpuPct = g_tel_gpu_pct;
	usedGB = g_tel_used_gb;
	totGB  = g_tel_tot_gb;
	appGB  = g_tel_app_gb;
	cpuMs  = g_hud_cpu_ms;
	gpuMs  = g_hud_gpu_scene_ms + g_hud_gpu_comp_ms + g_hud_gpu_pres_ms;
	stutTot = g_stutter_total;
	if (g_ft_count >= 4) {
		float w1 = 0.0f, w2 = 0.0f;
		for (uint32_t i = 0; i < g_ft_count; i++) {
			float v = g_ft_ring[i];
			if (v > w1) { w2 = w1; w1 = v; }
			else if (v > w2) { w2 = v; }
		}
		maxMs = (double)w1;
		double p99 = (w2 > 0.1f) ? (0.5 * ((double)w1 + (double)w2)) : (double)w1;
		if (p99 > 0.1) low1Fps = 1000.0 / p99;
	}
	pthread_mutex_unlock(&g_hud_lk);

	// Update on-screen Metal HUD text (used in both fullscreen and windowed modes)
	char l0[64], l1[64], l2[64], tags[48];
	tags[0] = '\0';
	if (g_upscale_enabled) {
		const char *ut = g_using_mfx
			? (g_upscale_enabled == 2 ? " MFX-P" : (g_upscale_enabled == 3 ? " MFX-N" : " MFX-B"))
			: " UP";
		strlcat(tags, ut, sizeof tags);
	}
	if (g_aa_enabled)      strlcat(tags, " AA", sizeof tags);
	if (g_fg_enabled)      strlcat(tags, g_fg_enabled == 2 ? " FG2X-Q" : " FG2X-F", sizeof tags);
	if (g_ui_split_enabled)strlcat(tags, " 3D", sizeof tags);
	if (g_fps_limit > 0) {
		char cb[16];
		snprintf(cb, sizeof cb, " CAP%d", g_fps_limit);
		strlcat(tags, cb, sizeof tags);
	}
	if (g_metal_enabled && g_fg_enabled) {
		snprintf(l0, sizeof l0, "%s%.0f FPS (%.0fB) %.1fMS | 1%%L %.0f | STUT %u",
			 gl_metal_enabled ? "MTL " : "", outFps, baseFps, ms, low1Fps, stutTot);
	} else {
		double bms = baseFps > 0.1 ? (1000.0 / baseFps) : 0.0;
		snprintf(l0, sizeof l0, "%s%.0f FPS %.1fMS | 1%%L %.0f | MAX %.1f | STUT %u",
			 gl_metal_enabled ? "MTL " : "", baseFps, bms, low1Fps, maxMs, stutTot);
	}
	if (inW > 0 && outW > 0) {
		snprintf(l1, sizeof l1, "%dx%d -> %dx%d%s", inW, inH, outW, outH, tags);
	} else {
		snprintf(l1, sizeof l1, "OPENGL%s", tags);
	}
	char cbuf[24], gbuf[24];
	if (cpuPct >= 0) snprintf(cbuf, sizeof cbuf, "%d%% %.1fMS", cpuPct, cpuMs);
	else             snprintf(cbuf, sizeof cbuf, "%.1fMS", cpuMs);
	if (gpuPct >= 0) snprintf(gbuf, sizeof gbuf, "%d%% %.1fMS", gpuPct, gpuMs);
	else             snprintf(gbuf, sizeof gbuf, "%.1fMS", gpuMs);
	if (totGB > 0.5) {
		snprintf(l2, sizeof l2, "CPU %s | GPU %s | RAM %.1f/%.0fG", cbuf, gbuf, usedGB, totGB);
	} else {
		snprintf(l2, sizeof l2, "CPU %s | GPU %s | RAM %.1fG", cbuf, gbuf, appGB);
	}
	pthread_mutex_lock(&g_hud_lk);
	strlcpy(g_hud_line0, l0, sizeof g_hud_line0);
	strlcpy(g_hud_line1, l1, sizeof g_hud_line1);
	strlcpy(g_hud_line2, l2, sizeof g_hud_line2);
	pthread_mutex_unlock(&g_hud_lk);

	if (!g_hud_enabled || !win || g_fs_active) return;
	if (!g_orig_title) {
		NSString *t0 = win.title ?: @"mac32";
		g_orig_title = [t0 copy];
	}
	win.title = [NSString stringWithFormat:@"%@ [%s | %s]", g_orig_title, l0, l1];
}

// ---- Fullscreen bridge ------------------------------------------------------
static void apply_fs_backing_size(NSOpenGLContext *ctx, int w, int h)
{
	if (!ctx || w <= 0 || h <= 0) return;
	CGLContextObj cgl = (CGLContextObj)[ctx CGLContextObj];
	if (!cgl) return;
	GLint sz[2] = { w, h };
	// Must set kCGLCPSurfaceBackingSize BEFORE enabling kCGLCESurfaceBackingSize,
	// otherwise macOS's GL-over-Metal driver aborts validating a 0x0 texture.
	CGLSetParameter(cgl, kCGLCPSurfaceBackingSize, sz);
	CGLEnable(cgl, kCGLCESurfaceBackingSize);
}

void m32_fs_set_requested_size(int w, int h)
{
	if (w > 0 && h > 0) {
		g_fs_req_w = w;
		g_fs_req_h = h;
		LOG("fullscreen: requested game size %dx%d\n", w, h);
		if (g_fs_active && g_fs_ctx) {
			void (^resize)(void) = ^{
				if (g_metal_enabled) {
					apply_fs_backing_size(g_fs_ctx, w, h);
					[g_fs_ctx update];
				}
			};
			if ([NSThread isMainThread]) resize();
			else dispatch_sync(dispatch_get_main_queue(), resize);
		}
	}
}

static int g_sdl_mode_w = 0, g_sdl_mode_h = 0;
static int g_cmd_f_toggle_enabled = 0;
static volatile int g_want_fs_toggle = 0;

void m32_enable_cmd_f_toggle(int on) { g_cmd_f_toggle_enabled = on ? 1 : 0; }
int m32_consume_fs_toggle(void) { return __sync_lock_test_and_set(&g_want_fs_toggle, 0); }

void m32_fs_set_sdl_mode_size(int w, int h)
{
	g_sdl_mode_w = (w > 0 && h > 0) ? w : 0;
	g_sdl_mode_h = (w > 0 && h > 0) ? h : 0;
	LOG("fullscreen: SDL display mode size %dx%d\n", g_sdl_mode_w, g_sdl_mode_h);
}

int m32_fs_is_active(void) { return g_fs_active; }
int m32_fs_is_ctx(void *ns_opengl_context) { return g_fs_active && g_fs_ctx == (NSOpenGLContext *)ns_opengl_context; }

static void install_app_observers_once(void)
{
	if (g_app_obs_installed) return;
	g_app_obs_installed = 1;
	g_app_was_active = [NSApp isActive] ? 1 : 0;
	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	[nc addObserverForName:NSApplicationDidResignActiveNotification object:NSApp queue:nil usingBlock:^(NSNotification *n) {
		(void)n;
		clear_key_state();
		if (g_fs_active && g_fs_window && g_app_was_active) {
			g_fs_window.level = NSNormalWindowLevel;
			[NSApp setPresentationOptions:NSApplicationPresentationDefault];
		}
		if (g_sdl_fs_active && g_sdl_fs_win && g_app_was_active) {
			g_sdl_fs_win.level = NSNormalWindowLevel;
			[NSApp setPresentationOptions:NSApplicationPresentationDefault];
		}
	}];
	[nc addObserverForName:NSApplicationDidBecomeActiveNotification object:NSApp queue:nil usingBlock:^(NSNotification *n) {
		(void)n;
		g_app_was_active = 1;
		if (g_fs_active && g_fs_window) {
			g_fs_window.level = NSMainMenuWindowLevel + 1;
			[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
			[g_fs_window orderFrontRegardless];
			[g_fs_window makeKeyAndOrderFront:nil];
			[CATransaction flush];
		}
		if (g_sdl_fs_active && g_sdl_fs_win && g_sdl_fs_win.styleMask == NSWindowStyleMaskBorderless) {
			NSScreen *scr = g_sdl_fs_win.screen ?: [NSScreen mainScreen];
			NSView *cv = g_sdl_fs_win.contentView;
			if (scr) {
				[g_sdl_fs_win setFrame:scr.frame display:YES];
				if (cv) [cv setBoundsSize:scr.frame.size];
			}
			g_sdl_fs_win.level = NSMainMenuWindowLevel + 1;
			[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
			[g_sdl_fs_win orderFrontRegardless];
			[g_sdl_fs_win makeKeyAndOrderFront:nil];
			g_has_prev = 0;
			[CATransaction flush];
		}
	}];
}

void m32_fs_enter(void *ns_opengl_context)
{
	init_config_once();
	NSOpenGLContext *ctx = (NSOpenGLContext *)ns_opengl_context;
	void (^work)(void) = ^{
		install_hotkey_monitor_once();
		install_app_observers_once();
		NSWindow *kw = nil;
		if (!g_fs_active) {
			kw = [NSApp keyWindow] ?: [NSApp mainWindow];
			if (!kw || kw == g_fs_window) {
				for (NSWindow *w in [NSApp windows]) {
					if (w != g_fs_window && w.isVisible) { kw = w; break; }
				}
			}
			if (kw && kw != g_fs_window) {
				g_prev_window = kw;
			}
		}
		NSScreen *scr = (g_prev_window && g_prev_window.screen) ? g_prev_window.screen : [NSScreen mainScreen];
		NSRect sf = scr ? scr.frame : NSMakeRect(0, 0, 1440, 900);
		if (!g_fs_window) {
			g_fs_window = [[M32FSWindow alloc] initWithContentRect:sf
								     styleMask:NSWindowStyleMaskBorderless
								       backing:NSBackingStoreBuffered
									 defer:NO];
			g_fs_window.backgroundColor = [NSColor blackColor];
			g_fs_window.opaque = YES;
			g_fs_window.level = NSMainMenuWindowLevel + 1;
			g_fs_window.acceptsMouseMovedEvents = YES;
			g_fs_window.ignoresMouseEvents = NO;
			g_fs_window.hidesOnDeactivate = NO;
			g_fs_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
							 NSWindowCollectionBehaviorMoveToActiveSpace;
		} else {
			g_fs_window.level = NSMainMenuWindowLevel + 1;
			[g_fs_window setFrame:sf display:YES];
		}

		if (g_prev_window && g_prev_window != g_fs_window) {
			[g_prev_window orderOut:nil];
		}
		g_fs_ctx = ctx;
		g_fs_active = 1;

		int rw = g_fs_req_w > 0 ? g_fs_req_w : (int)sf.size.width;
		int rh = g_fs_req_h > 0 ? g_fs_req_h : (int)sf.size.height;

		// Use Metal presenter in fullscreen whenever Metal device is available so
		// any game resolution scales crisply to full Retina display without mode switches.
		int use_metal = (g_metal_enabled || g_upscale_enabled || g_fg_enabled) && init_metal_once();
		if (use_metal) {
			g_metal_enabled = 1;
			if (!g_fs_gl_view) {
				g_fs_gl_view = [[NSView alloc] initWithFrame:g_fs_window.contentView.bounds];
				g_fs_gl_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
				g_fs_gl_view.wantsBestResolutionOpenGLSurface = NO;
			} else {
				g_fs_gl_view.frame = g_fs_window.contentView.bounds;
			}
			if (g_fs_gl_view.superview != g_fs_window.contentView) {
				[g_fs_gl_view removeFromSuperview];
				[g_fs_window.contentView addSubview:g_fs_gl_view positioned:NSWindowBelow relativeTo:nil];
			}
			[ctx setView:g_fs_gl_view];
			CGLContextObj cgl = (CGLContextObj)[ctx CGLContextObj];
			if (cgl) {
				GLint order = -1;
				CGLSetParameter(cgl, kCGLCPSurfaceOrder, &order);
			}
			apply_fs_backing_size(ctx, rw, rh);
		} else {
			g_fs_window.contentView.wantsBestResolutionOpenGLSurface = NO;
			[ctx setView:g_fs_window.contentView];
		}
		double notchTop = screen_notch_inset_top(scr);
		double availH = (g_full_mac_screen == 2 && notchTop > 0.5 && sf.size.height > notchTop + 100.0)
			? (sf.size.height - notchTop) : sf.size.height;
		g_fs_dst_x = sf.origin.x; g_fs_dst_y = sf.origin.y;
		g_fs_dst_w = sf.size.width; g_fs_dst_h = availH;

		[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
		[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
		[g_fs_window setFrame:sf display:YES];
		[g_fs_window orderFrontRegardless];
		[g_fs_window makeKeyAndOrderFront:nil];
		if ([NSApp respondsToSelector:@selector(activate)]) [NSApp performSelector:@selector(activate)];
		[NSApp activateIgnoringOtherApps:YES];
		[g_fs_window displayIfNeeded];
		[CATransaction flush];
		// Pump one brief runloop cycle outside drawRect: so NSDisplayCycle commits
		// the fullscreen window and presentation options to WindowServer immediately.
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
		[ctx update];
		g_has_prev = 0;
		fprintf(stderr, "[mac32] fullscreen: entered borderless fullscreen (%dx%d -> %.0fx%.0f @ %.1fx, metal=%d, winNum=%ld, vis=%d, lvl=%ld)\n",
			rw, rh, sf.size.width, sf.size.height, g_fs_window.backingScaleFactor, use_metal,
			(long)g_fs_window.windowNumber, g_fs_window.isVisible, (long)g_fs_window.level);
	};
	if ([NSThread isMainThread]) work();
	else dispatch_sync(dispatch_get_main_queue(), work);
}

void m32_fs_exit(void)
{
	if (!g_fs_active) return;
	void (^work)(void) = ^{
		if (!g_fs_active) return;
		__atomic_add_fetch(&g_present_gen, 1, __ATOMIC_SEQ_CST);
		g_fs_active = 0;
		g_fs_ctx = nil;
		if (g_attached_parent == g_fs_window.contentView) detach_overlay();
		[NSApp setPresentationOptions:NSApplicationPresentationDefault];
		[g_fs_window orderOut:nil];
		if (g_prev_window) {
			[g_prev_window makeKeyAndOrderFront:nil];
			g_prev_window = nil;
		}
		[CATransaction flush];
		fprintf(stderr, "[mac32] fullscreen: exited\n");
	};
	if ([NSThread isMainThread]) work();
	else dispatch_sync(dispatch_get_main_queue(), work);
}

// The game asks for a window of its resolution, in points. At a Retina resolution
// (3024x1964 on a 1512x982 screen) that is four times the screen, mostly outside
// it. Fit the window to the screen, and give the content view bounds of the size
// asked for: the game's own mouse and size arithmetic is in these.
static void set_bounds(NSView *cv, NSSize size)
{
	NSRect old = cv.bounds;
	if (NSEqualSizes(old.size, size)) return;
	[cv setBoundsSize:size];
	for (NSView *v in cv.subviews)		// (the OpenGL view fills the content view)
		if (NSEqualRects(v.frame, old)) v.frame = cv.bounds;
}
int m32_win_fit(void *ns_window, double w, double h)
{
	NSWindow *win = (NSWindow *)ns_window;
	__block int fitted = 0;
	void (^work)(void) = ^{
		NSScreen *scr = win.screen ?: [NSScreen mainScreen];
		NSView *cv = win.contentView;
		if (!scr || !cv || w < 1 || h < 1) return;
		NSRect vis = scr.visibleFrame, room = [win contentRectForFrameRect:vis];
		if (win.styleMask == NSWindowStyleMaskBorderless &&
		    w >= scr.frame.size.width - 2.0 && h >= scr.frame.size.height - 2.0) {
			install_app_observers_once();
			NSRect sf = scr.frame;
			win.hasShadow = NO;
			win.backgroundColor = [NSColor blackColor];
			win.opaque = YES;
			win.level = NSMainMenuWindowLevel + 1;
			win.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
						 NSWindowCollectionBehaviorMoveToActiveSpace;
			[win setFrame:sf display:YES];
			set_bounds(cv, sf.size);
			g_sdl_fs_active = 1;
			g_sdl_fs_win = win;
			g_has_prev = 0;
			[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
			[win orderFrontRegardless];
			[win makeKeyAndOrderFront:nil];
			fitted = 1;
			return;
		}
		if (g_sdl_fs_win == win && win.styleMask != NSWindowStyleMaskBorderless) {
			g_sdl_fs_active = 0;
			g_sdl_fs_win = nil;
			g_sdl_mode_w = 0;
			g_sdl_mode_h = 0;
			g_has_prev = 0;
		}
		double k = MIN(room.size.width / w, room.size.height / h);
		if (k >= 1.0) {		// it fits; undo an earlier fit and ensure it is on screen
			[win setContentSize:NSMakeSize(w, h)];
			set_bounds(cv, cv.frame.size);
			if (win.styleMask != NSWindowStyleMaskBorderless) {
				win.hasShadow = YES;
				win.level = NSNormalWindowLevel;
				[NSApp setPresentationOptions:NSApplicationPresentationDefault];
			}
			NSRect f = win.frame;
			if (f.origin.y < vis.origin.y - 20.0 || NSMaxY(f) > NSMaxY(vis) + 20.0 ||
			    f.origin.x < vis.origin.x - 20.0 || NSMaxX(f) > NSMaxX(vis) + 20.0) {
				f.origin.x = vis.origin.x + floor((vis.size.width - f.size.width) / 2);
				f.origin.y = vis.origin.y + floor((vis.size.height - f.size.height) / 2);
				[win setFrameOrigin:f.origin];
			}
			fitted = 1;
			return;
		}
		[win setContentSize:NSMakeSize(floor(w * k), floor(h * k))];
		set_bounds(cv, NSMakeSize(w, h));
		NSRect f = win.frame;
		f.origin.x = vis.origin.x + floor((vis.size.width - f.size.width) / 2);
		f.origin.y = NSMaxY(vis) - f.size.height;
		[win setFrameOrigin:f.origin];
		LOG("window: %.0fx%.0f does not fit the screen, shown at %.0fx%.0f\n", w, h, floor(w * k), floor(h * k));
		fitted = 1;
	};
	if ([NSThread isMainThread]) work();
	else dispatch_sync(dispatch_get_main_queue(), work);
	return fitted;
}

int m32_fs_map_mouse_location(double *x, double *y)
{
	if (!g_fs_active || g_fs_dst_w < 1.0 || g_fs_dst_h < 1.0) return 0;
	int gw = g_fs_req_w > 0 ? g_fs_req_w : g_ring_w;
	int gh = g_fs_req_h > 0 ? g_fs_req_h : g_ring_h;
	if (gw <= 0 || gh <= 0) return 0;
	NSPoint p = [NSEvent mouseLocation];
	double nx = (p.x - g_fs_dst_x) * ((double)gw / g_fs_dst_w);
	double ny = (p.y - g_fs_dst_y) * ((double)gh / g_fs_dst_h);
	if (nx < 0.0) nx = 0.0; else if (nx > gw) nx = gw;
	if (ny < 0.0) ny = 0.0; else if (ny > gh) ny = gh;
	*x = nx;
	*y = ny;
	return 1;
}

int m32_fs_unmap_cg_point(double *x, double *y, uint32_t display_id)
{
	if (!g_fs_active || g_fs_dst_w < 1.0 || g_fs_dst_h < 1.0) return 0;
	int gw = g_fs_req_w > 0 ? g_fs_req_w : g_ring_w;
	int gh = g_fs_req_h > 0 ? g_fs_req_h : g_ring_h;
	if (gw <= 0 || gh <= 0) return 0;
	// Input (*x, *y) is in game fullscreen top-left space [0..gw, 0..gh].
	// Convert to Cocoa global coords (bottom-left origin), then CoreGraphics
	// global top-left coords (relative to primary screen height), and finally
	// display-local if display_id != 0.
	double cocoaX = g_fs_dst_x + (*x / (double)gw) * g_fs_dst_w;
	double cocoaY = g_fs_dst_y + (1.0 - (*y / (double)gh)) * g_fs_dst_h;
	NSArray<NSScreen *> *screens = [NSScreen screens];
	double primaryH = (screens.count > 0) ? screens[0].frame.size.height
			: (g_fs_window ? g_fs_window.frame.size.height : (double)gh);
	double cgX = cocoaX;
	double cgY = primaryH - cocoaY;
	if (display_id != 0) {
		CGRect db = CGDisplayBounds(display_id);
		cgX -= db.origin.x;
		cgY -= db.origin.y;
	}
	*x = cgX;
	*y = cgY;
	return 1;
}

// ---- Hotkey handling --------------------------------------------------------
int m32_metal_handle_event(void *ns_event)
{
	init_config_once();
	NSEvent *ev = (NSEvent *)ns_event;
	if (!ev) return 0;
	track_key_event(ev);

	// In fullscreen, WalkingDead101's FullScreenMessageLoop polls nextEventMatchingMask:
	// and never calls [NSApp sendEvent:], which drops AppKit window activation,
	// presentation-option (HideDock/HideMenuBar), and Cmd+Tab events. Forward them!
	if (g_fs_active) {
		NSEventType t = ev.type;
		if (t == NSEventTypeAppKitDefined || t == NSEventTypeSystemDefined ||
		    t == NSEventTypeApplicationDefined || t == NSEventTypeCursorUpdate) {
			[NSApp sendEvent:ev];
			return 1;
		}
	}
	if (ev.type != NSEventTypeKeyDown) return 0;
	if (!m32_telltale_mode && !g_metal_enabled && !g_fs_active) return 0;

	NSEventModifierFlags mods = ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
	unsigned short kc = ev.keyCode;
	int ctrlOpt = (mods & (NSEventModifierFlagControl | NSEventModifierFlagOption)) ==
		      (NSEventModifierFlagControl | NSEventModifierFlagOption);
	int noMods = (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
			      NSEventModifierFlagOption | NSEventModifierFlagShift)) == 0;
	// Never steal F6-F9 (Quick Save / Quick Load in Portal, HL2, etc.) outside Telltale games
	int allowFKeys = m32_telltale_mode;

	// Cmd+F (physical ANSI keyCode 3, works on both Latin and Russian layouts)
	// toggles fullscreen/windowed on SDL2 Telltale games (The Wolf Among Us, etc.)
	int cmdOnly = (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
			       NSEventModifierFlagOption | NSEventModifierFlagShift)) == NSEventModifierFlagCommand;
	if (g_cmd_f_toggle_enabled && cmdOnly && kc == 3) {
		g_want_fs_toggle = 1;
		fprintf(stderr, "[mac32] hotkey: Cmd+F toggle fullscreen\n");
		return 1;
	}
	// Cmd+Q (physical ANSI keyCode 12, works on both Latin and Russian layouts):
	// SDL2 Telltale games (The Wolf Among Us) override applicationShouldTerminate:
	// to return NSTerminateCancel and ignore SDL_QUIT, so Cmd+Q did nothing.
	if (m32_telltale_mode && cmdOnly && kc == 12) {
		static int s_quitting = 0;
		if (!s_quitting) {
			s_quitting = 1;
			fprintf(stderr, "[mac32] hotkey: Cmd+Q quit\n");
			if (g_fs_active) m32_fs_exit();
			if (g_sdl_fs_active) {
				g_sdl_fs_active = 0;
				[NSApp setPresentationOptions:NSApplicationPresentationDefault];
			}
			[NSApp terminate:nil];
			// Fallback if the game's AppDelegate returned NSTerminateCancel / NSTerminateLater
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
				fflush(NULL);
				exit(0);
			});
		}
		return 1;
	}

	// F6 (97, Telltale only) or Ctrl+Opt+U (32): cycle MetalFX Spatial Upscaler
	if ((allowFKeys && noMods && kc == 97) || (ctrlOpt && kc == 32)) {
		static const int order[4] = { 0, 2, 1, 3 };
		int next = 2;
		for (int i = 0; i < 4; i++) if (order[i] == g_upscale_enabled) { next = order[(i + 1) & 3]; break; }
		g_upscale_enabled = next;
		if (g_upscale_enabled) g_metal_enabled = 1;
		else if (!m32_telltale_mode && !gl_metal_enabled && !g_fg_enabled && !g_aa_enabled && !g_fs_active && !g_sdl_fs_active && !getenv("MAC32_METAL")) g_metal_enabled = 0;
		if (!g_metal_enabled) detach_overlay();
		g_up_in_w = 0;
		static const char *unames[4] = { "OFF", "1.5X BALANCED", "1.25X PERF", "2X NATIVE" };
		fprintf(stderr, "[mac32] hotkey: MetalFX Spatial Upscaler = %s\n", unames[g_upscale_enabled]);
		return 1;
	}
	// F7 (98, Telltale only) or Ctrl+Opt+G (5): cycle Metal Frame Generation
	if ((allowFKeys && noMods && kc == 98) || (ctrlOpt && kc == 5)) {
		g_fg_enabled = (g_fg_enabled + 1) % 3;
		if (g_fg_enabled) g_metal_enabled = 1;
		else if (!m32_telltale_mode && !gl_metal_enabled && !g_upscale_enabled && !g_aa_enabled && !g_fs_active && !g_sdl_fs_active && !getenv("MAC32_METAL")) g_metal_enabled = 0;
		if (!g_metal_enabled) detach_overlay();
		g_has_prev = 0;
		static const char *fnames[3] = { "OFF", "2X FAST", "2X QUALITY" };
		fprintf(stderr, "[mac32] hotkey: Metal Frame Generation = %s\n", fnames[g_fg_enabled]);
		return 1;
	}
	// F8 (100, Telltale only) or Ctrl+Opt+F (3): cycle FPS limit
	if ((allowFKeys && noMods && kc == 100) || (ctrlOpt && kc == 3)) {
		static const int caps[] = { 0, 30, 40, 60, 90, 120 };
		int next = caps[0];
		for (size_t i = 0; i < sizeof caps / sizeof caps[0]; i++) {
			if (g_fps_limit < caps[i]) { next = caps[i]; break; }
		}
		g_fps_limit = next;
		g_next_deadline_ns = 0;
		fprintf(stderr, "[mac32] hotkey: FPS Limit = %d%s\n", g_fps_limit, g_fps_limit ? "" : " (uncapped)");
		return 1;
	}
	// F9 (101, Telltale only) or Ctrl+Opt+H (4): toggle HUD
	if ((allowFKeys && noMods && kc == 101) || (ctrlOpt && kc == 4)) {
		g_hud_enabled = !g_hud_enabled;
		if (!g_hud_enabled && g_orig_title && [NSApp keyWindow] && !g_fs_active)
			[NSApp keyWindow].title = g_orig_title;
		fprintf(stderr, "[mac32] hotkey: HUD = %s\n", g_hud_enabled ? "ON" : "OFF");
		return 1;
	}
	return 0;
}

// ---- 3D-world vs UI pass separation ----------------------------------------
extern GLuint    m32_gl_bound_fbo;
extern GLenum    m32_gl_blend_srgb;
extern GLenum    m32_gl_blend_drgb;
extern GLboolean m32_gl_cmask[4];
extern int       m32_gl_batch_pending;
extern int       m32_gl_ui_draws;
extern void      m32_gl_flush_batch(void);
extern void      m32_gl_ring_flush(void);

int m32_metal_in_ui_pass(void) { return g_in_ui_pass; }

static void blit_backbuffer_to_slot(struct gl_slot *s, int srcW, int srcH, int dstW, int dstH)
{
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	// Zero glGet* calls here so kCGLCEMPEngine never stalls draining the GL worker thread!
	glPushAttrib(GL_COLOR_BUFFER_BIT | GL_ENABLE_BIT | GL_SCISSOR_BIT);
	glDisable(GL_SCISSOR_TEST);
	glDisable(0x8DB9); // GL_FRAMEBUFFER_SRGB: keep blit 100% bit-exact without accidental gamma shift
	glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
	glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, 0);
	glReadBuffer(GL_BACK);
	glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, s->fbo);
	GLenum filt = (srcW == dstW && srcH == dstH) ? GL_NEAREST : GL_LINEAR;
	glBlitFramebufferEXT(0, 0, srcW, srcH, 0, dstH, dstW, 0, GL_COLOR_BUFFER_BIT, filt);
	glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, m32_gl_bound_fbo);
	glPopAttrib();
}

static void effective_3d_size(int glW, int glH, int *outW, int *outH)
{
	int w = glW, h = glH;
	if (g_ui_split_enabled && g_render_scale < 100) {
		double glAsp = (double)glW / (double)(glH > 0 ? glH : 1);
		double g3dAsp = (g_3d_h > 0) ? ((double)g_3d_w / (double)g_3d_h) : 0.0;
		if (g_3d_w > 0 && g_3d_h > 0 && g_3d_w <= glW && g_3d_h <= glH &&
		    fabs(g3dAsp - glAsp) < glAsp * 0.02) {
			w = g_3d_w; h = g_3d_h;
		} else {
			w = ((glW * g_render_scale) / 100) & ~3;
			h = ((int)llround((double)w * (double)glH / (double)(glW > 0 ? glW : 1))) & ~1;
			if (w < 320) w = 320; if (w > glW) w = glW;
			if (h < 200) h = 200; if (h > glH) h = glH;
		}
	}
	*outW = w; *outH = h;
}

static void effective_ui_size(int glW, int glH, int *outW, int *outH)
{
	// On Retina (>1800px wide), capture UI overlay at 1x logical resolution (~1512x982)
	// -> 4x faster glBlitFramebufferEXT & 4x less GPU bandwidth (set MAC32_UI_FULLRES=1 to disable).
	int w = glW, h = glH;
	static int s_full_ui = -1;
	if (s_full_ui < 0) {
		const char *e = getenv("MAC32_UI_FULLRES");
		s_full_ui = (e && atoi(e) != 0) ? 1 : 0;
	}
	if (!s_full_ui && glW > 1800 && glH > 1000) {
		w = (glW / 2) & ~3;
		h = (glH / 2) & ~3;
		if (w < 640) w = glW;
		if (h < 400) h = glH;
	}
	*outW = w; *outH = h;
}

void m32_metal_capture_3d_world(void)
{
	init_config_once();
	if (!g_metal_enabled || !g_ui_split_enabled) return;
	m32_gl_ui_draws = 0;
	if (gl_metal_enabled) {
		gl_metal_split();
		g_in_ui_pass = 1;
		return;
	}
	CGLContextObj cgl = CGLGetCurrentContext();
	if (!cgl || cgl != g_last_gl_cgl || g_last_gl_w <= 0 || g_last_gl_h <= 0) return;
	int w3d = 0, h3d = 0, uiW = 0, uiH = 0;
	effective_3d_size(g_last_gl_w, g_last_gl_h, &w3d, &h3d);
	effective_ui_size(g_last_gl_w, g_last_gl_h, &uiW, &uiH);
	if (!g_dev || !ensure_ring(cgl, w3d, h3d, uiW, uiH)) return;

	int slot = g_ring_idx;
	g_ring_idx = (g_ring_idx + 1) % RING_N;
	blit_backbuffer_to_slot(&g_ring[slot], g_last_gl_w, g_last_gl_h, w3d, h3d);
	g_world_slot = slot;
	g_world_captured = 1;

	// Clear FBO 0 to transparent black (0,0,0,0) asynchronously (no glGet* stalls!)
	glPushAttrib(GL_COLOR_BUFFER_BIT | GL_ENABLE_BIT | GL_SCISSOR_BIT);
	glDisable(GL_SCISSOR_TEST);
	glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
	glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, 0);
	glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
	glClear(GL_COLOR_BUFFER_BIT);
	glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, m32_gl_bound_fbo);
	glPopAttrib();

	g_in_ui_pass = 1;
	if (m32_gl_cmask[0] || m32_gl_cmask[1] || m32_gl_cmask[2]) {
		glColorMask(m32_gl_cmask[0], m32_gl_cmask[1], m32_gl_cmask[2], GL_TRUE);
	}
	if (m32_gl_blend_srgb == GL_SRC_ALPHA && m32_gl_blend_drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
	} else if (m32_gl_blend_srgb == GL_ZERO && m32_gl_blend_drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_ZERO, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
	} else if ((m32_gl_blend_srgb == GL_SRC_ALPHA || m32_gl_blend_srgb == GL_ONE) && m32_gl_blend_drgb == GL_ONE) {
		glBlendFuncSeparate(m32_gl_blend_srgb, GL_ONE, GL_ZERO, GL_ONE);
	} else if (m32_gl_blend_srgb == GL_ONE && m32_gl_blend_drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_ONE, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
	}
	m32_gl_invalidate_state_cache();
}

static void encode_pyramid_flow(id<MTLCommandBuffer> cb,
				id<MTLTexture> const refPyr[3],
				id<MTLTexture> const srcPyr[3],
				id<MTLTexture> const outPyr[3],
				id<MTLTexture> finalL0,
				id<MTLBuffer> sadBuf,
				uint32_t accumSad)
{
	MTLSize tg = MTLSizeMake(16, 16, 1);
	// Level 2 (coarsest): search +/- 4 L2 px (= +/- 16 L0 px)
	{
		id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
		[ce setComputePipelineState:g_pso_flow_coarse];
		[ce setTexture:refPyr[2]     atIndex:0];
		[ce setTexture:srcPyr[2]     atIndex:1];
		[ce setTexture:g_flow_tmp[2] atIndex:2];
		[ce setBuffer:sadBuf offset:0 atIndex:0];
		[ce setBytes:&accumSad length:sizeof accumSad atIndex:1];
		MTLSize gr = MTLSizeMake((NSUInteger)((g_pyr_w[2] + 15) / 16), (NSUInteger)((g_pyr_h[2] + 15) / 16), 1);
		[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
		[ce endEncoding];
	}
	// Median + bilateral filter at L2
	{
		id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
		[ce setComputePipelineState:g_pso_smooth];
		[ce setTexture:g_flow_tmp[2] atIndex:0];
		[ce setTexture:srcPyr[2]     atIndex:1];
		[ce setTexture:outPyr[2]     atIndex:2];
		MTLSize gr = MTLSizeMake((NSUInteger)((g_pyr_w[2] + 15) / 16), (NSUInteger)((g_pyr_h[2] + 15) / 16), 1);
		[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
		[ce endEncoding];
	}
	// Levels 1 -> 0: refine + median/bilateral smooth
	for (int lv = 1; lv >= 0; lv--) {
		MTLSize gr = MTLSizeMake((NSUInteger)((g_pyr_w[lv] + 15) / 16), (NSUInteger)((g_pyr_h[lv] + 15) / 16), 1);
		{
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce setComputePipelineState:g_pso_flow_refine];
			[ce setTexture:refPyr[lv]     atIndex:0];
			[ce setTexture:srcPyr[lv]     atIndex:1];
			[ce setTexture:outPyr[lv + 1] atIndex:2];
			[ce setTexture:g_flow_tmp[lv] atIndex:3];
			[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
			[ce endEncoding];
		}
		{
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce setComputePipelineState:g_pso_smooth];
			[ce setTexture:g_flow_tmp[lv] atIndex:0];
			[ce setTexture:srcPyr[lv]     atIndex:1];
			[ce setTexture:(lv == 0 ? finalL0 : outPyr[lv]) atIndex:2];
			[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
			[ce endEncoding];
		}
	}
}

// ---- Core Metal AA + MetalFX + Frame Generation present step ----------------
static void run_metal_frame(CGLContextObj cgl, NSView *targetView, int glW, int glH, double scale, NSWindow *titleWin)
{
	g_last_gl_cgl = cgl;
	g_last_gl_w = glW;
	g_last_gl_h = glH;

	if (!init_metal_once()) { g_world_captured = 0; g_in_ui_pass = 0; return; }
	int w3d = 0, h3d = 0, uiW = 0, uiH = 0;
	effective_3d_size(glW, glH, &w3d, &h3d);
	effective_ui_size(glW, glH, &uiW, &uiH);
	id<MTLTexture> directWorld = nil, directUI = nil;
	if (gl_metal_enabled) {
		gl_metal_finish(glW, glH, w3d, h3d, uiW, uiH, &directWorld, &directUI);
		g_in_ui_pass = 0;
		if (!directWorld) return;
		w3d = (int)directWorld.width;
		h3d = (int)directWorld.height;
	} else if (!ensure_ring(cgl, w3d, h3d, uiW, uiH)) { g_world_captured = 0; g_in_ui_pass = 0; return; }

	int drawW = 0, drawH = 0;
	attach_overlay_to_view(targetView, scale, &drawW, &drawH);
	if (drawW <= 0 || drawH <= 0 || !g_metal_layer) { g_world_captured = 0; g_in_ui_pass = 0; return; }

	// Compute target upscaled size (aspect-fitted, no-notch full, or full Mac screen)
	int anyFs = g_fs_active || (g_sdl_fs_active && targetView.window == g_sdl_fs_win);
	NSWindow *fsWin = g_fs_active ? g_fs_window : (anyFs ? g_sdl_fs_win : nil);
	NSRect sf = (anyFs && fsWin) ? fsWin.frame : NSMakeRect(0, 0, drawW, drawH);
	NSScreen *fsScr = (anyFs && fsWin) ? (fsWin.screen ?: [NSScreen mainScreen]) : nil;
	double rawNotchPt = anyFs ? screen_notch_inset_top(fsScr) : 0.0;
	double notchTopPt = (anyFs && g_full_mac_screen == 2) ? rawNotchPt : 0.0;
	int availDrawH = drawH;
	if (notchTopPt > 0.5 && sf.size.height > notchTopPt + 100.0) {
		availDrawH = (int)llround((double)drawH * ((sf.size.height - notchTopPt) / sf.size.height));
		if (availDrawH < 1) availDrawH = 1;
	}
	// Keep on-screen HUD neatly below the notch in fullscreen
	double layerScale = (sf.size.height > 1.0 && anyFs) ? ((double)drawH / sf.size.height) : scale;
	pthread_mutex_lock(&g_hud_lk);
	g_hud_notch_px = rawNotchPt * layerScale;
	g_hud_scale = layerScale;
	pthread_mutex_unlock(&g_hud_lk);

	int upW = drawW, upH = availDrawH;
	if (g_full_mac_screen == 0) {
		double srcAspect = (double)glW / (double)glH;
		double dstAspect = (double)drawW / (double)availDrawH;
		if (dstAspect > srcAspect * 1.002) upW = (int)llround((double)availDrawH * srcAspect);
		else if (srcAspect > dstAspect * 1.002) upH = (int)llround((double)drawW / srcAspect);
	}
	if (upW < 1) upW = 1;
	if (upH < 1) upH = 1;
	int fullUpW = upW;
	if (!g_upscale_enabled) {
		upW = w3d; upH = h3d;
	} else if (g_upscale_enabled == 1 && upW > 1800) {
		// 1.5X Balanced (~75% of 2x Retina -> ~2268x1424): ~2x faster MetalFX, crisp on 14-16" displays
		upW = ((int)llround((double)upW * 0.75)) & ~3;
		upH = ((int)llround((double)upH * 0.75)) & ~3;
		if (upW < w3d) upW = w3d;
		if (upH < h3d) upH = h3d;
	} else if (g_upscale_enabled == 2 && upW > 1400) {
		// 1.25X Performance (~62.5% of 2x Retina -> ~1890x1188): ~2.6x faster MetalFX, lowest power
		upW = ((int)llround((double)upW * 0.625)) & ~3;
		upH = ((int)llround((double)upH * 0.625)) & ~3;
		if (upW < w3d) upW = w3d;
		if (upH < h3d) upH = h3d;
	}

	ensure_work_textures(w3d, h3d, upW, upH);

	uint64_t tP_start = g_prof_enabled ? now_ns() : 0;
	uint64_t tP_blit0 = 0, tP_blit1 = 0, tP_sem0 = 0, tP_sem1 = 0;

	// 1. Direct render targets already have the presenter's orientation.
	int slot = 0;
	id<MTLTexture> uiTex = nil;
	if (g_prof_enabled) tP_blit0 = now_ns();
	if (gl_metal_enabled) uiTex = directUI;
	else if (g_world_captured && g_ring_w == w3d && g_ring_h == h3d && g_ui_ring_w == uiW && g_ui_ring_h == uiH) {
		slot = g_world_slot;
		if (m32_gl_ui_draws > 0) {
			int uiSlot = g_ui_ring_idx;
			g_ui_ring_idx = (g_ui_ring_idx + 1) % RING_N;
			blit_backbuffer_to_slot(&g_ui_ring[uiSlot], glW, glH, uiW, uiH);
			uiTex = g_ui_ring[uiSlot].mtlTex;
		}
		glFlush();
	} else {
		slot = g_ring_idx;
		g_ring_idx = (g_ring_idx + 1) % RING_N;
		blit_backbuffer_to_slot(&g_ring[slot], glW, glH, w3d, h3d);
		glFlush();
	}
	m32_gl_ui_draws = 0;
	if (g_prof_enabled) tP_blit1 = now_ns();
	g_world_captured = 0;
	g_in_ui_pass = 0;
	m32_gl_invalidate_state_cache();

	// Aspect NDC rect for presentation: ALWAYS use actual framebuffer aspect (glW, glH)
	// so changing 3D Render Scale never shifts or squishes the UI or viewport!
	float ndcX, ndcY, ndcW, ndcH;
	compute_aspect_ndc(glW, glH, drawW, drawH, notchTopPt, &ndcX, &ndcY, &ndcW, &ndcH,
			   sf.origin.x, sf.origin.y, sf.size.width, sf.size.height);

	// 3-slot history ring (allows async cb2 presentation to overlap with next frame's CPU/GL!)
	int curIdx  = g_hist_idx;
	int prevIdx = (curIdx + HIST_N - 1) % HIST_N;
	g_hist_idx  = (curIdx + 1) % HIST_N;
	id<MTLTexture> srcTex  = directWorld ?: g_ring[slot].mtlTex;
	id<MTLTexture> currTex = g_hist_tex[curIdx];
	id<MTLTexture> prevTex = g_hist_tex[prevIdx];

	// Measure frame interval for midpoint FG scheduling
	uint64_t tNow = now_ns();
	if (g_last_frame_ns > 0) {
		double dt = (double)(tNow - g_last_frame_ns);
		if (dt >= 4000000.0 && dt <= 100000000.0) {
			g_smooth_dt_ns = g_smooth_dt_ns * 0.8 + dt * 0.2;
		}
	}
	g_last_frame_ns = tNow;

	// Encode all Metal compute (FXAA, MetalFX, Optical Flow) on g_queue and signal g_compute_ev,
	// then present on separate g_present_queue via g_present_q (with fused fs_present_fg for cb1!)
	// so Frame N's compute NEVER blocks Frame N-1's cb2 VSync presentation!
	int fgSlot = g_fg_idx;
	g_fg_idx = (g_fg_idx + 1) & 1;
	id<MTLTexture> flowFwdOut = g_flow_fwd_out[fgSlot];
	id<MTLTexture> flowBwdOut = g_flow_bwd_out[fgSlot];
	id<MTLBuffer>  sadBuf     = g_sad_buf[fgSlot];

	@autoreleasepool {
		id<MTLCommandBuffer> cb = [g_queue commandBuffer];
		int didCompute = 0;

		// 1.5. Metal Anti-Aliasing (FXAA 3.11 Preset 39 on 3D world only!)
		id<MTLTexture> upInTex = srcTex;
		int directNoScale = (!g_fg_enabled && (!g_upscale_enabled || (upW == w3d && upH == h3d)));
		if (g_aa_enabled && g_pso_aa && g_aa_tex) {
			id<MTLTexture> aaDst = (directNoScale && upW == w3d && upH == h3d) ? currTex : g_aa_tex;
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce setComputePipelineState:g_pso_aa];
			[ce setTexture:srcTex atIndex:0];
			[ce setTexture:aaDst atIndex:1];
			MTLSize tg = MTLSizeMake(16, 16, 1);
			MTLSize gr = MTLSizeMake((NSUInteger)((w3d + 15) / 16), (NSUInteger)((h3d + 15) / 16), 1);
			[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
			[ce endEncoding];
			upInTex = aaDst;
			didCompute = 1;
		}

		// 2. Upscale (MetalFX Spatial Scaler when actually upscaling; skip 1:1 no-op MetalFX!)
		id<MTLTexture> presentTex = currTex;
		int needScale = (g_upscale_enabled && g_using_mfx && g_mfx_scaler && (upW > w3d || upH > h3d));
		if (needScale) {
			g_mfx_scaler.colorTexture = upInTex;
			g_mfx_scaler.outputTexture = currTex;
			g_mfx_scaler.inputContentWidth = (NSUInteger)w3d;
			g_mfx_scaler.inputContentHeight = (NSUInteger)h3d;
			[g_mfx_scaler encodeToCommandBuffer:cb];
			didCompute = 1;
		} else if (directNoScale) {
			presentTex = upInTex;
		} else if (upInTex == currTex) {
			presentTex = currTex;
		} else {
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce setComputePipelineState:g_pso_copy];
			[ce setTexture:upInTex atIndex:0];
			[ce setTexture:currTex atIndex:1];
			MTLSize tg = MTLSizeMake(16, 16, 1);
			MTLSize gr = MTLSizeMake((NSUInteger)((upW + 15) / 16), (NSUInteger)((upH + 15) / 16), 1);
			[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
			[ce endEncoding];
			didCompute = 1;
		}

		// Subtle CAS sharpen when upscaling via fallback OR when MetalFX Balanced/Perf scales to Retina
		float sharpen = 0.0f;
		if (g_upscale_enabled && !g_using_mfx && (upW > w3d || upH > h3d)) sharpen = 0.55f;
		else if (g_upscale_enabled == 1 && upW < fullUpW) sharpen = 0.30f;
		else if (g_upscale_enabled == 2 && upW < fullUpW) sharpen = 0.40f;

		int doFg = 0;
		uint32_t fgFast = (g_fg_enabled == 1) ? 1u : 0u;
		double pace_sec = 0.0;
		struct fg_params fp = { 0, 0.14f, 0.5f, 1.0f };
		if (g_fg_enabled) {
			// Build 3-level Gaussian luma pyramid directly from pre-upscale 3D texture (upInTex)
			// -> 8x less bandwidth than reading MetalFX output & no MetalFX dependency!
			MTLSize tg = MTLSizeMake(16, 16, 1);
			{
				id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
				[ce setComputePipelineState:g_pso_luma];
				[ce setTexture:upInTex atIndex:0];
				[ce setTexture:g_luma_pyr[curIdx][0] atIndex:1];
				MTLSize gr = MTLSizeMake((NSUInteger)((g_pyr_w[0] + 15) / 16), (NSUInteger)((g_pyr_h[0] + 15) / 16), 1);
				[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
				[ce endEncoding];
			}
			for (int lv = 1; lv < 3; lv++) {
				id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
				[ce setComputePipelineState:g_pso_luma_pyr];
				[ce setTexture:g_luma_pyr[curIdx][lv - 1] atIndex:0];
				[ce setTexture:g_luma_pyr[curIdx][lv]     atIndex:1];
				MTLSize gr = MTLSizeMake((NSUInteger)((g_pyr_w[lv] + 15) / 16), (NSUInteger)((g_pyr_h[lv] + 15) / 16), 1);
				[ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
				[ce endEncoding];
			}
			didCompute = 1;

			if (g_has_prev && flowFwdOut && (fgFast || flowBwdOut) && sadBuf) {
				// Clear scene-cut SAD accumulator
				id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
				[be fillBuffer:sadBuf range:NSMakeRange(0, sizeof(uint32_t)) value:0];
				[be endEncoding];

				// 3-level pyramidal optical flow:
				//   FAST (1): single-direction fwd (curr->prev) -> ~2x faster GPU!
				//   QUALITY (2): bidirectional fwd + bwd with forward-backward disocclusion check
				encode_pyramid_flow(cb, g_luma_pyr[prevIdx], g_luma_pyr[curIdx], g_flow_fwd, flowFwdOut, sadBuf, 1u);
				if (!fgFast) {
					encode_pyramid_flow(cb, g_luma_pyr[curIdx], g_luma_pyr[prevIdx], g_flow_bwd, flowBwdOut, sadBuf, 0u);
				}

				fp.sampleCount  = (uint32_t)(g_pyr_w[2] * g_pyr_h[2]);
				fp.cutThreshold = 0.17f;
				fp.alpha        = 0.5f;
				fp.flowW        = (float)g_pyr_w[0];

				double half_sec = (g_smooth_dt_ns * 0.5) * 1e-9;
				if (g_fps_limit > 0) {
					double target_half = 0.5 / (double)g_fps_limit;
					if (half_sec > target_half * 1.15) half_sec = target_half;
				}
				NSInteger maxHz = 120;
				if (@available(macOS 12.0, *)) {
					NSScreen *sc = fsScr ?: [NSScreen mainScreen];
					if (sc && sc.maximumFramesPerSecond >= 30) maxHz = sc.maximumFramesPerSecond;
				}
				pace_sec = half_sec - 0.0020;
				// On 120Hz ProMotion (8.33ms ticks), keep afterMinimumDuration <= 28% of a tick
				// (~2.3ms) so cb2 reliably hits tick T+1 with ~6ms margin and never slips to T+2!
				double max_pace = (1.0 / (double)maxHz) * 0.28;
				if (maxHz >= 100 && pace_sec > max_pace && g_fps_limit >= 55) pace_sec = max_pace;
				if (maxHz <= 65) pace_sec = 0.0;
				if (pace_sec < 0.0) pace_sec = 0.0;
				if (pace_sec > 0.025) pace_sec = 0.025;
				doFg = 1;
			}
			g_has_prev = 1;
		} else {
			g_has_prev = 0;
		}

		// Commit GPU compute on g_queue immediately and signal g_compute_ev!
		uint64_t waitSeq = 0;
		if (didCompute || gl_metal_enabled) {
			waitSeq = ++g_compute_seq;
			[cb encodeSignalEvent:g_compute_ev value:waitSeq];
			if (g_hud_enabled) {
				[cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
					double d = (b.GPUEndTime - b.GPUStartTime) * 1000.0;
					if (d > 0.0) record_gpu_compute_ms(d);
				}];
			}
			[cb commit];
		} else {
			g_hud_gpu_comp_ms = 0.0;
		}

		// Hand off drawable presentation (cb1 + optional cb2) to serial g_present_q on g_present_queue.
		if (g_fg_cb2_sem && g_present_q) {
			tP_sem0 = now_ns();
			dispatch_semaphore_wait(g_fg_cb2_sem, DISPATCH_TIME_FOREVER);
			tP_sem1 = now_ns();
			double semWaitMs = (double)(tP_sem1 - tP_sem0) * 1e-6;
			// Backpressure guard: if swapchain was backed up (>12ms sem wait), skip the synthetic
			// midpoint frame for this single frame to drain the 3-drawable queue and avoid stutter cascades!
			int skipFgThisFrame = (doFg && semWaitMs > 12.0) ? 1 : 0;
			uint64_t myGen = __atomic_load_n(&g_present_gen, __ATOMIC_SEQ_CST);
			id<MTLTexture> tPrev = (doFg && !skipFgThisFrame) ? [prevTex retain] : nil;
			id<MTLTexture> tCurr = [presentTex retain];
			id<MTLTexture> tFwd  = (doFg && !skipFgThisFrame) ? [flowFwdOut retain] : nil;
			id<MTLTexture> tBwd  = (doFg && !skipFgThisFrame && !fgFast && flowBwdOut) ? [flowBwdOut retain] : nil;
			id<MTLBuffer>  bSad  = (doFg && !skipFgThisFrame) ? [sadBuf retain] : nil;
			id<MTLTexture> tUi   = uiTex ? [uiTex retain] : nil;
			int hudOn = g_hud_enabled;
			dispatch_async(g_present_q, ^{
				@autoreleasepool {
					if (__atomic_load_n(&g_present_gen, __ATOMIC_SEQ_CST) == myGen) {
						if (tPrev) {
							double nd1 = 0.0;
							id<MTLCommandBuffer> cb1 = [g_present_queue commandBuffer];
							if (waitSeq) [cb1 encodeWaitForEvent:g_compute_ev value:waitSeq];
							int ok1 = encode_present_tex(cb1, tCurr, tUi, sharpen, ndcX, ndcY, ndcW, ndcH, 0.0, &nd1,
										     tPrev, tFwd, tBwd, bSad, &fp, fgFast);
							[cb1 commit];
							if (ok1) __atomic_add_fetch(&g_stats_out_frames, 1, __ATOMIC_RELAXED);

							// If cb1 already waited >4ms for a drawable, 2 drawables are already in flight:
							// skip pacing delay on cb2 so it hits the next 120Hz tick instead of slipping!
							double effPace = (nd1 > 4.0) ? 0.0 : pace_sec;
							id<MTLCommandBuffer> cb2 = [g_present_queue commandBuffer];
							int ok2 = encode_present_tex(cb2, tCurr, tUi, sharpen, ndcX, ndcY, ndcW, ndcH, effPace, NULL,
										     nil, nil, nil, nil, NULL, 0u);
							if (hudOn && ok1 && ok2) {
								[cb2 addCompletedHandler:^(id<MTLCommandBuffer> b) {
									double d = (cb1.GPUEndTime - cb1.GPUStartTime)
									         + (b.GPUEndTime - b.GPUStartTime);
									record_gpu_present_ms(d * 1000.0);
								}];
							}
							[cb2 commit];
							if (ok2) __atomic_add_fetch(&g_stats_out_frames, 1, __ATOMIC_RELAXED);
						} else {
							id<MTLCommandBuffer> cb1 = [g_present_queue commandBuffer];
							if (waitSeq) [cb1 encodeWaitForEvent:g_compute_ev value:waitSeq];
							int ok1 = encode_present_tex(cb1, tCurr, tUi, sharpen, ndcX, ndcY, ndcW, ndcH, 0.0, NULL,
										     nil, nil, nil, nil, NULL, 0u);
							if (hudOn && ok1) {
								[cb1 addCompletedHandler:^(id<MTLCommandBuffer> b) {
									double d = (b.GPUEndTime - b.GPUStartTime) * 1000.0;
									if (d > 0.0) record_gpu_present_ms(d);
								}];
							}
							[cb1 commit];
							if (ok1) __atomic_add_fetch(&g_stats_out_frames, 1, __ATOMIC_RELAXED);
						}
					}
					if (tPrev) [tPrev release];
					if (tCurr) [tCurr release];
					if (tFwd)  [tFwd release];
					if (tBwd)  [tBwd release];
					if (bSad)  [bSad release];
					if (tUi)   [tUi release];
					dispatch_semaphore_signal(g_fg_cb2_sem);
				}
			});
			// When FG is active and display VSync paced us via semWait, keep fps_limit_wait
			// phase-aligned to VSync so the software limiter never beats against ProMotion!
			if (doFg && semWaitMs > 2.0 && g_fps_limit > 0) {
				uint64_t period = (uint64_t)(1000000000.0 / (double)g_fps_limit);
				if (tP_sem1 + period / 4 > g_next_deadline_ns)
					g_next_deadline_ns = tP_sem1 + period;
			}
		}
	}

	g_stats_base_frames++;
	uint64_t tP_end = now_ns();
	record_frame_telemetry(tP_end);
	if (g_prof_enabled) {
		static uint32_t s_pf = 0;
		static double s_sum_game = 0, s_sum_blit = 0, s_sum_sem = 0, s_sum_tot = 0, s_max_tot = 0;
		double game_ms = g_prof_last_end_ns ? (double)(tP_start - g_prof_last_end_ns) * 1e-6 : 0.0;
		double blit_ms = (double)(tP_blit1 - tP_blit0) * 1e-6;
		double sem_ms  = (double)(tP_sem1 - tP_sem0) * 1e-6;
		double tot_ms  = g_prof_last_end_ns ? (double)(tP_end - g_prof_last_end_ns) * 1e-6 : 0.0;
		if (tot_ms > 24.0 && s_pf > 30) {
			fprintf(stderr, "[mac32-prof] STUTTER f=%u tot=%.1fms (game=%.1f blit=%.1f sem=%.1f ndMax=%.1f gpuComp=%.1f gpuPres=%.1f)\n",
				s_pf, tot_ms, game_ms, blit_ms, sem_ms, g_prof_last_nd_ms, g_hud_gpu_comp_ms, g_hud_gpu_pres_ms);
		}
		if (tot_ms > 0.5 && tot_ms < 500.0) {
			s_sum_game += game_ms; s_sum_blit += blit_ms; s_sum_sem += sem_ms; s_sum_tot += tot_ms;
			if (tot_ms > s_max_tot) s_max_tot = tot_ms;
			s_pf++;
			if ((s_pf % 120) == 0) {
				fprintf(stderr, "[mac32-prof] AVG(120f) tot=%.1fms max=%.1fms | game=%.1f blit=%.1f sem=%.1f ndMax=%.1f | cpu=%.1f gpuComp=%.1f gpuPres=%.1f | %dx%d->%dx%d ui=%dx%d\n",
					s_sum_tot / 120.0, s_max_tot, s_sum_game / 120.0, s_sum_blit / 120.0, s_sum_sem / 120.0,
					g_prof_last_nd_ms, g_hud_cpu_ms, g_hud_gpu_comp_ms, g_hud_gpu_pres_ms,
					w3d, h3d, upW, upH, uiW, uiH);
				s_sum_game = s_sum_blit = s_sum_sem = s_sum_tot = s_max_tot = 0;
				g_prof_last_nd_ms = 0;
			}
		}
		g_prof_last_end_ns = tP_end;
	}
	{
		extern void m32_gl_end_frame(void);
		m32_gl_end_frame();
	}
	update_hud_title(titleWin, w3d, h3d, upW, upH);
}

void m32_metal_present_nsgl(void *ns_opengl_context)
{
	m32_gl_ring_flush();
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	init_config_once();
	NSOpenGLContext *ctx = (NSOpenGLContext *)ns_opengl_context;
	if (!m32_metal_wants_present()) {
		[ctx flushBuffer];
		return;
	}
	install_hotkey_monitor_once();
	if (m32_telltale_mode) install_app_observers_once();
	CGLContextObj cgl = (CGLContextObj)[ctx CGLContextObj];

	// Disable GL vsync when our precision FPS limiter or Metal FG manages pacing,
	// and order the legacy GL surface below the window when our CAMetalLayer presents.
	// IMPORTANT: Cache CGLSetParameter values! Calling CGLSetParameter every frame
	// forces gliSetInteger -> _dispatch_sync_f_slow on the OpenGLMT queue (~4-5ms stall!).
	if (cgl) {
		static CGLContextObj s_mt_cgl = NULL;
		static CGLContextObj s_swap_cgl = NULL;
		static int s_swap_zero = -1;
		static CGLContextObj s_order_cgl = NULL;
		static GLint s_order_val = 0;
		if (s_mt_cgl != cgl) {
			s_mt_cgl = cgl;
			const char *emt = getenv("MAC32_GL_MT");
			int want_mt = emt ? (atoi(emt) != 0) : m32_telltale_mode;
			if (want_mt && !gl_metal_enabled) {
				CGLError me = CGLEnable(cgl, kCGLCEMPEngine);
				fprintf(stderr, "[mac32] gl: kCGLCEMPEngine %s\n", me == kCGLNoError ? "enabled" : "unavailable");
			}
		}
		int wantSwapZero = (g_metal_enabled || g_fps_limit > 0) ? 1 : 0;
		if (wantSwapZero && (s_swap_cgl != cgl || s_swap_zero != 1)) {
			GLint zero = 0;
			CGLSetParameter(cgl, kCGLCPSwapInterval, &zero);
			s_swap_cgl = cgl;
			s_swap_zero = 1;
		} else if (!wantSwapZero) {
			s_swap_zero = 0;
		}
		GLint order = g_metal_enabled ? -1 : 1;
		if (s_order_cgl != cgl || s_order_val != order) {
			CGLSetParameter(cgl, kCGLCPSurfaceOrder, &order);
			s_order_cgl = cgl;
			s_order_val = order;
		}
	}

	int did_metal = 0;
	if (g_metal_enabled && cgl) {
		NSView *glView = ctx.view;
		NSView *targetView = g_fs_active && g_fs_window ? g_fs_window.contentView : glView;
		if (glView && targetView) {
			if (!g_fs_active && glView.wantsBestResolutionOpenGLSurface) {
				glView.wantsBestResolutionOpenGLSurface = NO;
				[ctx update];
			}
			if (!g_fs_active) {
				NSWindow *w = glView.window;
				NSScreen *scr = (w && w.screen) ? w.screen : [NSScreen mainScreen];
				if (w && w.styleMask != NSWindowStyleMaskBorderless) {
					if (g_sdl_fs_active || g_sdl_fs_win == w) {
						g_sdl_fs_active = 0;
						g_sdl_fs_win = nil;
						g_sdl_mode_w = 0;
						g_sdl_mode_h = 0;
						g_has_prev = 0;
					}
				} else if (w && scr && g_sdl_fs_active && w == g_sdl_fs_win && [NSApp isActive] && w.isVisible) {
					// Recover cleanly if Alt+Tab / SDL focus loss drifted the borderless window frame
					NSRect sf = scr.frame;
					if (fabs(w.frame.origin.x - sf.origin.x) > 1.0 || fabs(w.frame.origin.y - sf.origin.y) > 1.0 ||
					    fabs(w.frame.size.width - sf.size.width) > 1.0 || fabs(w.frame.size.height - sf.size.height) > 1.0) {
						[w setFrame:sf display:YES];
						if (w.contentView) set_bounds(w.contentView, sf.size);
						w.level = NSMainMenuWindowLevel + 1;
						[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
						g_has_prev = 0;
					}
				}
			}
			int glW = (int)llround(glView.bounds.size.width);
			int glH = (int)llround(glView.bounds.size.height);
			if (!g_fs_active && g_sdl_fs_active && g_sdl_mode_w > 0 && g_sdl_mode_h > 0) {
				glW = g_sdl_mode_w;
				glH = g_sdl_mode_h;
			}
			if (!g_fs_active && m32_telltale_mode) {
				extern void m32_gl_default_fb_vp(int *w, int *h);
				int vw = 0, vh = 0;
				m32_gl_default_fb_vp(&vw, &vh);
				if (vw >= 320 && vh >= 200 && vw <= 8192 && vh <= 8192) {
					glW = vw;
					glH = vh;
				}
			}
			if (!g_fs_active) {
				// OpenGL's surface has the size of the view on screen. In a window
				// fitted to the screen or SDL2 borderless fullscreen at a different
				// game resolution, match kCGLCPSurfaceBackingSize to the actual draw size.
				static CGLContextObj s_fit_cgl = NULL;
				static int s_fit_w = 0, s_fit_h = 0;
				static int s_fit_pw = 0, s_fit_ph = 0;
				NSSize pts = [glView convertSize:glView.bounds.size toView:nil];
				int pw = (int)llround(fabs(pts.width));
				int ph = (int)llround(fabs(pts.height));
				int fit = (abs(pw - glW) > 1) || (abs(ph - glH) > 1);
				int fw = fit ? glW : 0, fh = fit ? glH : 0;
				if (s_fit_cgl != cgl || s_fit_w != fw || s_fit_h != fh || s_fit_pw != pw || s_fit_ph != ph) {
					if (fit) apply_fs_backing_size(ctx, glW, glH);
					else if (s_fit_cgl == cgl) CGLDisable(cgl, kCGLCESurfaceBackingSize);
					[ctx update];
					s_fit_cgl = cgl; s_fit_w = fw; s_fit_h = fh;
					s_fit_pw = pw; s_fit_ph = ph;
				}
			}
			if (g_fs_active) {
				if (g_fs_req_w > 0 && g_fs_req_h > 0) {
					glW = g_fs_req_w;
					glH = g_fs_req_h;
				} else {
					GLint bsz[2] = { 0, 0 };
					if (CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, bsz) == kCGLNoError && bsz[0] > 0 && bsz[1] > 0) {
						glW = bsz[0];
						glH = bsz[1];
					}
				}
			}
			double scale = g_scale_override > 0.0f ? (double)g_scale_override : physical_display_scale();
			if (glW > 0 && glH > 0) {
				if (gl_metal_enabled) {
					@autoreleasepool { run_metal_frame(cgl, targetView, glW, glH, scale, targetView.window); }
				} else run_metal_frame(cgl, targetView, glW, glH, scale, targetView.window);
				did_metal = 1;
			}
		}
	}

	if (!did_metal) [ctx flushBuffer];
	if (!did_metal) {
		g_stats_base_frames++;
		g_stats_out_frames++;
		record_frame_telemetry(now_ns());
		{
			extern void m32_gl_end_frame(void);
			m32_gl_end_frame();
		}
		update_hud_title(ctx.view.window, 0, 0, 0, 0);
	}
	if (g_frame_cb) g_frame_cb();
	fps_limit_wait();
	if (g_prof_enabled) g_prof_last_end_ns = now_ns();
}

int m32_metal_present_cgl(void *cgl_context)
{
	m32_gl_ring_flush();
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	CGLContextObj cgl = (CGLContextObj)cgl_context;
	if (!m32_telltale_mode && !getenv("MAC32_FPS_LIMIT")) {
		return (int)CGLFlushDrawable(cgl);
	}
	init_config_once();
	if (cgl && g_fps_limit > 0) {
		GLint zero = 0;
		CGLSetParameter(cgl, kCGLCPSwapInterval, &zero);
	}
	CGLError e = CGLFlushDrawable(cgl);
	fps_limit_wait();
	return (int)e;
}

// ---- Live settings API for in-game menus ------------------------------------
int m32_metal_get_upscale(void) { init_config_once(); return g_upscale_enabled; }
void m32_metal_set_upscale(int mode)
{
	init_config_once();
	int v = (mode >= 0 && mode <= 3) ? mode : (mode ? 1 : 0);
	if (g_upscale_enabled == v) return;
	g_upscale_enabled = v;
	if (g_upscale_enabled) g_metal_enabled = 1;
	else if (!m32_telltale_mode && !gl_metal_enabled && !g_fg_enabled && !g_aa_enabled && !g_fs_active && !g_sdl_fs_active) { g_metal_enabled = 0; detach_overlay(); }
	g_up_in_w = 0;
	static const char *unames[4] = { "OFF", "1.5X BALANCED", "1.25X PERF", "2X NATIVE" };
	fprintf(stderr, "[mac32] menu: MetalFX Spatial Upscaler = %s\n", unames[g_upscale_enabled]);
}

int m32_metal_get_fg(void) { init_config_once(); return g_fg_enabled; }
void m32_metal_set_fg(int mode)
{
	init_config_once();
	int v = (mode >= 0 && mode <= 2) ? mode : (mode ? 1 : 0);
	if (g_fg_enabled == v) return;
	g_fg_enabled = v;
	if (g_fg_enabled) g_metal_enabled = 1;
	else if (!m32_telltale_mode && !gl_metal_enabled && !g_upscale_enabled && !g_aa_enabled && !g_fs_active && !g_sdl_fs_active) { g_metal_enabled = 0; detach_overlay(); }
	g_has_prev = 0;
	static const char *fnames[3] = { "OFF", "2X FAST", "2X QUALITY" };
	fprintf(stderr, "[mac32] menu: Metal Frame Generation = %s\n", fnames[g_fg_enabled]);
}

int m32_metal_get_aa(void) { init_config_once(); return g_aa_enabled; }
void m32_metal_set_aa(int on)
{
	init_config_once();
	int v = on ? 1 : 0;
	if (g_aa_enabled == v) return;
	g_aa_enabled = v;
	if (g_aa_enabled) g_metal_enabled = 1;
	else if (!m32_telltale_mode && !gl_metal_enabled && !g_upscale_enabled && !g_fg_enabled && !g_fs_active && !g_sdl_fs_active) { g_metal_enabled = 0; detach_overlay(); }
	fprintf(stderr, "[mac32] menu: Metal AA = %s\n", g_aa_enabled ? "ON" : "OFF");
}

int m32_metal_get_full_screen(void) { init_config_once(); return g_full_mac_screen; }
void m32_metal_set_full_screen(int mode)
{
	init_config_once();
	int v = (mode == 1 || mode == 2) ? mode : 0;
	if (g_full_mac_screen == v) return;
	g_full_mac_screen = v;
	g_up_in_w = 0;
	g_has_prev = 0;
	static const char *names[3] = { "OFF (16:9)", "FULL", "NO NOTCH" };
	fprintf(stderr, "[mac32] menu: Full Mac Screen = %s\n", names[g_full_mac_screen]);
}

int m32_metal_get_ui_split(void) { init_config_once(); return g_ui_split_enabled; }
void m32_metal_set_ui_split(int on)
{
	init_config_once();
	int v = on ? 1 : 0;
	if (g_ui_split_enabled == v) return;
	g_ui_split_enabled = v;
	g_world_captured = 0;
	g_in_ui_pass = 0;
	m32_gl_invalidate_state_cache();
	g_has_prev = 0;
	fprintf(stderr, "[mac32] menu: Metal 3D-Only (Skip UI) = %s\n", g_ui_split_enabled ? "ON" : "OFF");
}

int m32_metal_get_render_scale(void) { init_config_once(); return g_render_scale; }
void m32_metal_set_render_scale(int pct)
{
	init_config_once();
	if (pct < 35) pct = 35;
	if (pct > 100) pct = 100;
	if (g_render_scale == pct) return;
	g_render_scale = pct;
	g_3d_w = 0; g_3d_h = 0;
	g_up_in_w = 0;
	g_has_prev = 0;
	fprintf(stderr, "[mac32] menu: 3D Render Scale = %d%%\n", g_render_scale);
}
void m32_metal_set_3d_size(int w, int h)
{
	if (w > 0 && h > 0) {
		g_3d_w = w;
		g_3d_h = h;
	}
}

int m32_metal_get_fps_limit(void) { init_config_once(); return g_fps_limit; }
void m32_metal_set_fps_limit(int fps)
{
	init_config_once();
	if (fps < 0) fps = 0;
	if (g_fps_limit == fps) return;
	g_fps_limit = fps;
	g_next_deadline_ns = 0;
	fprintf(stderr, "[mac32] menu: FPS Limit = %d%s\n", g_fps_limit, g_fps_limit ? "" : " (uncapped)");
}

int m32_metal_get_hud(void) { init_config_once(); return g_hud_enabled; }
void m32_metal_set_hud(int on)
{
	init_config_once();
	int v = on ? 1 : 0;
	if (g_hud_enabled == v) return;
	g_hud_enabled = v;
	if (!g_hud_enabled && g_orig_title && !g_fs_active) {
		NSWindow *w = [NSApp keyWindow] ?: [NSApp mainWindow];
		if (w) w.title = g_orig_title;
	}
	fprintf(stderr, "[mac32] menu: HUD = %s\n", g_hud_enabled ? "ON" : "OFF");
}

void m32_metal_save_conf(void)
{
	init_config_once();
	const char *envConf = getenv("MAC32_APP_CONF");
	NSString *path = nil;
	NSString *dir = nil;
	if (envConf && envConf[0]) {
		path = [NSString stringWithUTF8String:envConf];
		dir = [path stringByDeletingLastPathComponent];
	} else {
		const char *home = getenv("HOME");
		if (!home) return;
		NSBundle *mb = [NSBundle mainBundle];
		NSString *bid = mb.bundleIdentifier;
		if (!bid || !bid.length || [bid isEqualToString:@"com.khesin.mac32"]) {
			const char *pn = g_progname ? (const char *)G2H(g_progname) : "mac32_app";
			const char *sl = strrchr(pn, '/');
			bid = [NSString stringWithUTF8String:(sl ? sl + 1 : pn)];
		}
		dir = [NSString stringWithFormat:@"%s/Library/Application Support/mac32/apps", home];
		path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.conf", bid]];
	}
	[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

	NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
	NSMutableArray<NSString *> *out = [NSMutableArray array];
	for (NSString *line in [old componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
		if (!line.length) continue;
		if ([line hasPrefix:@"env=MAC32_METAL_UPSCALE="] ||
		    [line hasPrefix:@"env=MAC32_METAL_FG="] ||
		    [line hasPrefix:@"env=MAC32_METAL_AA="] ||
		    [line hasPrefix:@"env=MAC32_FULL_SCREEN="] ||
		    [line hasPrefix:@"env=MAC32_UI_SPLIT="] ||
		    [line hasPrefix:@"env=MAC32_RENDER_SCALE="] ||
		    [line hasPrefix:@"env=MAC32_FPS_LIMIT="] ||
		    [line hasPrefix:@"env=MAC32_HUD="]) continue;
		[out addObject:line];
	}
	[out addObject:[NSString stringWithFormat:@"env=MAC32_METAL_UPSCALE=%d", g_upscale_enabled]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_METAL_FG=%d", g_fg_enabled]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_METAL_AA=%d", g_aa_enabled]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_FULL_SCREEN=%d", g_full_mac_screen]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_UI_SPLIT=%d", g_ui_split_enabled]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_RENDER_SCALE=%d", g_render_scale]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_FPS_LIMIT=%d", g_fps_limit]];
	[out addObject:[NSString stringWithFormat:@"env=MAC32_HUD=%d", g_hud_enabled]];
	NSString *txt = [[out componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
	[txt writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

void m32_register_frame_cb(void (*cb)(void)) { g_frame_cb = cb; }
