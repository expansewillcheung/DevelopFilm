// 显示映射、曲线、用户 LUT、锐化、暗角, 以及直方图与清晰度统计。
#include "Common.h"

static inline float3 displayLinear(float3 c, bool film) { return film ? max(c, float3(0.0f)) : toneMap(c); }

kernel void finish(texture2d<float, access::read> src [[texture(0)]],
                   texture2d<float, access::sample> curves [[texture(1)]],
                   texture3d<float, access::sample> lut [[texture(2)]],
                   texture2d<float, access::write> dst [[texture(3)]],
                   constant DFFinishUniforms &u [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    int2 size = int2(dst.get_width(), dst.get_height());
    float4 px = src.read(gid);
    bool film = u.film != 0;
    float3 c = displayLinear(px.rgb, film);

    if (u.sharpen > 0.0f) {
        int2 g = int2(gid), lim = size - 1;
        float n = 0.0f, lo = 1e9f, hi = 0.0f;
        float l = sqrt(luma(c));
        for (int y = -1; y <= 1; ++y) {
            for (int x = -1; x <= 1; ++x) {
                float v = sqrt(max(luma(displayLinear(src.read(uint2(clamp(g + int2(x, y), int2(0), lim))).rgb, film)), 0.0f));
                n += v * (x == 0 && y == 0 ? 4.0f : (x == 0 || y == 0 ? 2.0f : 1.0f));
                lo = min(lo, v);
                hi = max(hi, v);
            }
        }
        float d = l - n / 16.0f;
        // 小于噪声幅度的起伏不锐化; 过冲限制在邻域极值附近, 不产生白边
        d *= smoothstep(0.002f, 0.012f, abs(d));
        float s = clamp(l + d * u.sharpen, lo - 0.03f, hi + 0.03f);
        c *= l > 1e-4f ? (s * s) / (l * l) : 1.0f;
    }

    if (u.vignette != 0.0f) {
        float2 uv = u.viewOrigin + (float2(gid) + 0.5f) / float2(size) * u.viewSize;
        float2 d = (uv - 0.5f) * 2.0f;
        float r = length(d * mix(float2(1.0f), float2(max(u.aspect, 1.0f), max(1.0f / u.aspect, 1.0f)), 0.35f));
        c *= exp2(u.vignette * 1.8f * smoothstep(0.35f, 1.7f, r));
    }

    c = k2020toP3 * c;
    // 色域外的颜色向同亮度的灰收拢, 不逐通道硬裁, 避免偏色
    float l = clamp(dot(c, float3(0.2290f, 0.6917f, 0.0793f)), 0.0f, 1.0f);
    float mn = min(c.x, min(c.y, c.z)), mx = max(c.x, max(c.y, c.z));
    if (mn < 0.0f) { c = l + (c - l) * (l / max(l - mn, 1e-5f)); }
    if (mx > 1.0f) { c = l + (c - l) * ((1.0f - l) / max(mx - l, 1e-5f)); }
    c = saturate(c);

    if (u.hasCurve != 0) {
        float3 e = (encodeSRGB(c) * 255.0f + 0.5f) / 256.0f;
        // 行 0..2 = 各通道曲线叠加总曲线后的结果
        e = float3(curves.sample(kLinear, float2(e.x, 0.5f)).x, curves.sample(kLinear, float2(e.y, 0.5f)).y, curves.sample(kLinear, float2(e.z, 0.5f)).z);
        c = decodeSRGB(e);
    }
    if (u.lutAmount > 0.0f) {
        // .cube 约定输入输出均为 Rec.709 / sRGB 编码
        float3 e = encodeSRGB(saturate(kP3to709 * c));
        e = saturate((e - u.lutMin.xyz) * u.lutScale.xyz);
        float3 o = lut.sample(kLinear, (e * (u.lutSize - 1.0f) + 0.5f) / u.lutSize).rgb;
        c = saturate(mix(c, k709toP3 * decodeSRGB(o), u.lutAmount));
    }
    dst.write(float4(c * px.a, px.a), gid);
}

kernel void histogram(texture2d<float, access::read> src [[texture(0)]],
                      device atomic_uint *bins [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    float4 px = src.read(gid * 2);
    if (px.a < 0.5f) { return; }
    float3 e = encodeSRGB(saturate(px.rgb));
    float l = dot(e, float3(0.2290f, 0.6917f, 0.0793f));
    uint4 b = uint4(float4(e, l) * 255.0f + 0.5f);
    for (uint c = 0; c < 4; ++c) { atomic_fetch_add_explicit(&bins[c * 256 + min(b[c], 255u)], 1u, memory_order_relaxed); }
}

/// 各区域的边缘能量: [梯度², 拉普拉斯², 边缘像素数]。
/// 两者之比只取决于边缘宽度, 与反差、曝光无关。
kernel void sharpnessStats(texture2d<float, access::read> src [[texture(0)]],
                           device atomic_uint *out [[buffer(0)]],
                           constant DFRegion *regions [[buffer(1)]],
                           constant uint &count [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(src.get_width(), src.get_height());
    if (gid.x == 0 || gid.y == 0 || gid.x + 1 >= size.x || gid.y + 1 >= size.y) { return; }
    float c = src.read(gid).x;
    float l = src.read(gid - uint2(1, 0)).x, r = src.read(gid + uint2(1, 0)).x;
    float t = src.read(gid - uint2(0, 1)).x, b = src.read(gid + uint2(0, 1)).x;
    float2 g = float2(r - l, b - t) * 0.5f;
    float g2 = dot(g, g);
    if (g2 < 0.0009f) { return; } // 平坦区只有噪声
    float lap = l + r + t + b - 4.0f * c;
    for (uint i = 0; i < count; ++i) {
        float4 q = regions[i].region;
        if (all(float2(gid) >= q.xy) && all(float2(gid) < q.zw)) {
            atomic_fetch_add_explicit(&out[i * 3], uint(g2 * 1024.0f + 0.5f), memory_order_relaxed);
            atomic_fetch_add_explicit(&out[i * 3 + 1], uint(min(lap * lap, 3.0f) * 1024.0f + 0.5f), memory_order_relaxed);
            atomic_fetch_add_explicit(&out[i * 3 + 2], 1u, memory_order_relaxed);
        }
    }
}
