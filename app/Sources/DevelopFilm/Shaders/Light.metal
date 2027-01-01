// 虚拟打光: 在场景线性域按法线与高度重新布光。只依赖原图坐标, 预览、裁剪、分块导出结果一致。
#include "Common.h"

constexpr sampler kRelief(coord::normalized, address::clamp_to_edge, filter::linear);
constant int kShadowSteps = 36;
constant float kMaxHeight = 0.5f;    // 高于此的射线不会再被遮挡

/// 三次 B 样条, 4 次双线性采样。立体纹理放大数倍时, 双线性的折痕会在光影里显出网格。
static inline float4 sampleSmooth(texture2d<float, access::sample> t, float2 uv, float2 size) {
    float2 p = uv * size - 0.5f;
    float2 i = floor(p), f = p - i;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0f - f) * (1.0f - f) * (1.0f - f) / 6.0f;
    float2 w1 = (4.0f - 6.0f * f2 + 3.0f * f3) / 6.0f;
    float2 w3 = f3 / 6.0f;
    float2 g0 = w0 + w1, g1 = 1.0f - g0;
    float2 w2 = g1 - w3;
    float2 a = (i - 0.5f + w1 / g0) / size, b = (i + 1.5f + w3 / max(w2 + w3, 1e-6f)) / size;
    return (t.sample(kRelief, a, level(0.0f)) * g0.x + t.sample(kRelief, float2(b.x, a.y), level(0.0f)) * g1.x) * g0.y
         + (t.sample(kRelief, float2(a.x, b.y), level(0.0f)) * g0.x + t.sample(kRelief, b, level(0.0f)) * g1.x) * g1.y;
}

/// 沿高度场走向灯, 返回被遮挡的程度 0...1。采样足够密, 没有条纹也不需要抖动。
static float occlusion(texture2d<float, access::sample> relief, constant DFLightingUniforms &u, constant DFLightUniforms &L,
                       float2 suv, float2 ruv, float h, float3 V) {
    float lat = length(V.xy);
    if (lat < 1e-4f) { return 0.0f; }
    float2 dir = V.xy / lat;
    // 轮廓光在背景平面之后, 射线不向下穿过背景
    float rise = L.directional > 0.5f ? max(V.z, 0.05f) / lat : (max(V.z + h, 0.15f) - h) / lat;
    // 射线升到最大高度之后不必再走
    float top = kMaxHeight * max(u.relief, 0.2f);
    float reach = L.directional > 0.5f ? 1.2f : min(lat, 1.2f);
    float T = min(reach, max(top - h, 0.02f) / max(rise, 1e-3f));

    float2x2 J = float2x2(u.reliefJ.xy, u.reliefJ.zw);
    float2 perUnit = dir / float2(u.aspect, 1.0f); // 每单位距离的原图 UV 位移
    float2 rstep = J * perUnit;
    float most = 0.0f;
    for (int i = 0; i < kShadowSteps; ++i) {
        float s = (float(i) + 0.5f) / float(kShadowSteps);
        float d = T * s * (0.25f + 0.75f * s);            // 近密远疏
        float hs = relief.sample(kRelief, ruv + rstep * d, level(0.0f)).z * u.relief;
        // 画面以外没有遮挡物, 边缘平滑过渡
        float2 q = suv + perUnit * d;
        float2 e = saturate(min(q, 1.0f - q) * 40.0f + 0.5f);
        hs *= e.x * e.y;
        float over = hs - (h + rise * d) - 0.004f;
        // 贴近灯的一端渐隐, 灯落在主体内部时不会突然全黑
        float fade = L.directional > 0.5f ? 1.0f : saturate((lat - d) / (0.1f + L.size));
        most = max(most, saturate(over / (0.015f + L.penumbra * d)) * fade);
    }
    return most * most * (3.0f - 2.0f * most);
}

static inline float3 toLight(constant DFLightUniforms &L, float2 p, float h) {
    return L.directional > 0.5f ? float3(L.position, L.z) : float3(L.position - p, L.z - h);
}

/// 投影图: 与立体纹理同尺寸同坐标, 每个通道一盏灯 (第 i 盏在 i/4 层的 i%4 通道), 1 = 全被遮挡。
/// 投影很柔, 在立体纹理的分辨率上算一次即可, 不随输出像素数增长。
kernel void lightShadow(texture2d<float, access::sample> relief [[texture(0)]],
                        texture2d_array<float, access::write> dst [[texture(1)]],
                        constant DFLightingUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 r = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float2 s = float2x2(u.sourceM.xy, u.sourceM.zw) * r + u.sourceT;
    float h = sampleSmooth(relief, r, float2(relief.get_width(), relief.get_height())).z * u.relief;
    uint count = min(u.count, uint(DF_MAX_LIGHTS));
    for (uint layer = 0; layer * 4 < count; ++layer) {
        float4 v = float4(0.0f);
        for (uint i = layer * 4; i < min(count, layer * 4 + 4); ++i) {
            constant DFLightUniforms &L = u.lights[i];
            if (L.color.w > 0.0f) { v[i % 4] = occlusion(relief, u, L, s, r, h, toLight(L, s * float2(u.aspect, 1.0f), h)); }
        }
        dst.write(v, gid, layer);
    }
}

/// shadow 可以不绑定: 此时逐像素步进, 结果相同但慢数倍。
kernel void relight(texture2d<float, access::read> src [[texture(0)]],
                    texture2d<float, access::sample> relief [[texture(1)]],
                    texture2d<float, access::write> dst [[texture(2)]],
                    texture2d_array<float, access::sample> shadow [[texture(3)]],
                    constant DFLightingUniforms &u [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    float4 px = src.read(gid);
    if (u.count == 0) {
        // 环境光为 1 时逐位等于输入
        dst.write(u.ambient == 1.0f ? px : float4(px.rgb * u.ambient, px.a), gid);
        return;
    }
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float2 s = float2x2(u.m.xy, u.m.zw) * uv + u.t;
    float2 r = float2x2(u.reliefM.xy, u.reliefM.zw) * uv + u.reliefT;
    float2 p = s * float2(u.aspect, 1.0f);

    float2 rsize = float2(relief.get_width(), relief.get_height());
    float4 g = sampleSmooth(relief, r, rsize);
    float h = g.z * u.relief, subject = saturate(g.w);
    float3 n = float3(g.xy * u.relief, sqrt(max(1.0f - dot(g.xy, g.xy), 0.0025f)));
    n = normalize(n);
    float2 edge = n.xy / max(length(n.xy), 1e-3f);
    float grazing = (1.0f - smoothstep(0.3f, 0.8f, n.z)) * subject;

    // 轮廓处的法线最不可靠, 正面光里略微扶正, 免得主体镶一圈暗边
    float3 nf = normalize(n + float3(0.0f, 0.0f, 0.2f));
    bool mapped = !is_null_texture(shadow);

    float3 gain = float3(u.ambient);
    for (uint i = 0; i < min(u.count, uint(DF_MAX_LIGHTS)); ++i) {
        constant DFLightUniforms &L = u.lights[i];
        bool sun = L.directional > 0.5f;
        float3 V = toLight(L, p, h);
        float3 l = V / sqrt(dot(V, V) + L.size * L.size * 0.25f + 1e-4f);

        // 正面光: 柔和过渡的漫反射
        float front = saturate((dot(nf, l) + L.wrap) / (1.0f + L.wrap));
        front *= mix(1.0f, front, L.wrap);
        // 轮廓光: 只有侧对镜头的边缘受光, 朝灯的一侧更亮
        float side = 0.5f + 0.5f * dot(edge, l.xy);
        float light = mix(front, 1.6f * side * sqrt(side) * grazing, L.rim);

        if (!sun) {
            light /= 1.0f + dot(V.xy, V.xy) * L.invReach2;
            // 离灯近的表面更亮, 限制在 ±50% 以内
            float near = 1.0f / L.invReach2;
            float q = (near + L.z * L.z) / (near + V.z * V.z) - 1.0f;
            light *= 1.0f + 0.5f * q / (1.0f + abs(q));
        }
        light *= saturate(L.targetBase + L.targetScale * subject);
        if (light < 1e-5f) { continue; }
        if (L.color.w > 0.0f) {
            float blocked = mapped ? shadow.sample(kRelief, r, i / 4, level(0.0f))[i % 4] : occlusion(relief, u, L, s, r, h, V);
            light *= 1.0f - L.color.w * blocked;
        }
        gain += L.color.rgb * light;
    }
    dst.write(float4(clamp(px.rgb * gain, float3(0.0f), float3(1000.0f)), px.a), gid);
}
