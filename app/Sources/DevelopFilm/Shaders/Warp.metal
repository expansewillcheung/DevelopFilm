// 几何: 裁剪/旋转 + 液化 + 五官重塑 + 祛瑕, 并输出对齐后的分割蒙版与五官区域。
#include "Common.h"

/// 液化笔刷: 位移场 D 存「输出点 → 采样点」的偏移 (原图 UV)。
kernel void liquifyStamp(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant DFStampUniforms &u [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float2 q = (uv - u.center) * float2(u.aspect, 1.0f);
    float d = length(q) / max(u.radius, 1e-5f);
    float2 cur = src.sample(kLinear, uv).xy;
    if (d < 1.0f) {
        float w = (1.0f - d * d);
        w = w * w * u.strength;
        if (u.tool == 3) {
            cur *= 1.0f - w * 0.5f;
        } else {
            float2 to = uv;
            if (u.tool == 0) { to = uv - u.delta * w; }
            if (u.tool == 1) { to = u.center + (uv - u.center) * (1.0f - 0.08f * w); }
            if (u.tool == 2) { to = u.center + (uv - u.center) * (1.0f + 0.08f * w); }
            cur = src.sample(kLinear, to).xy + (to - uv);
        }
    }
    dst.write(float4(cur, 0.0f, 0.0f), gid);
}

static inline float falloff(float2 d, float r) {
    float t = saturate(1.0f - dot(d, d) / max(r * r, 1e-10f));
    return t * t;
}

/// 返回采样点。所有量在 (x*aspect, y) 空间。
static float2 reshapeFaces(float2 p, constant DFWarpUniforms &u, constant DFFaceUniforms *faces) {
    for (uint i = 0; i < u.faceCount; ++i) {
        constant DFFaceUniforms &f = faces[i];
        float w = f.size.x;
        if (length(p - f.center) > w * 1.6f) { continue; }
        float2 down = float2(-f.axis.y, f.axis.x);
        // 瘦脸 / 下颌: 轮廓点沿脸部横轴向内收; 归一化权重避免相邻点叠加过冲
        float2 shift = float2(0.0f);
        float total = 0.0f;
        for (uint j = 0; j < 8; ++j) {
            float side = (float(j) - 3.5f) / 3.5f;
            float a = abs(side);
            float cheek = smoothstep(0.2f, 0.7f, a);
            float jawW = (1.0f - smoothstep(0.45f, 0.95f, a)) * smoothstep(0.05f, 0.3f, a);
            float k = falloff(p - f.jaw[j], w * 0.34f);
            float2 inward = f.axis * (-sign(side));
            shift += inward * k * (u.slim * cheek * 0.06f + u.jaw * jawW * 0.05f) * w;
            total += k;
        }
        p -= shift / max(total, 1.0f);
        if (u.chin != 0.0f) { p -= down * falloff(p - f.chin, w * 0.38f) * u.chin * 0.07f * w; }
        if (u.eyes > 0.0f) {
            float r = f.eyeRadius * 2.4f;
            p = f.eyeL + (p - f.eyeL) * (1.0f - 0.22f * u.eyes * falloff(p - f.eyeL, r));
            p = f.eyeR + (p - f.eyeR) * (1.0f - 0.22f * u.eyes * falloff(p - f.eyeR, r));
        }
        if (u.nose > 0.0f) {
            float2 q = p - f.nose;
            p += f.axis * dot(q, f.axis) * falloff(q, w * 0.24f) * 0.20f * u.nose;
        }
    }
    return p;
}

static float ellipse(float2 p, float2 c, float2 axis, float2 r) {
    float2 q = p - c;
    float2 v = float2(dot(q, axis), dot(q, float2(-axis.y, axis.x))) / max(r, float2(1e-5f));
    return 1.0f - smoothstep(0.65f, 1.0f, length(v));
}

kernel void warp(texture2d<float, access::sample> src [[texture(0)]],
                 texture2d<float, access::sample> field [[texture(1)]],
                 texture2d<float, access::sample> maskIn [[texture(2)]],
                 texture2d<float, access::write> color [[texture(3)]],
                 texture2d<float, access::write> maskOut [[texture(4)]],
                 texture2d<float, access::write> feat [[texture(5)]],
                 constant DFWarpUniforms &u [[buffer(0)]],
                 constant DFFaceUniforms *faces [[buffer(1)]],
                 constant DFSpotUniforms *spots [[buffer(2)]],
                 uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(color.get_width(), color.get_height());
    float2 uv = (float2(gid) + 0.5f) / size;
    float2x2 m = float2x2(u.m.xy, u.m.zw);
    float2 s = m * uv + u.t;
    float2 asp = float2(u.aspect, 1.0f);

    float2 p = reshapeFaces(s * asp, u, faces);
    s = p / asp;
    if (u.hasLiquify != 0) { s += field.sample(kLinear, s).xy; }
    p = s * asp;

    // 祛瑕: 取来源处纹理, 用两处边缘环带的均值比校正明暗与色温
    float2 offset = float2(0.0f);
    float3 gain = float3(1.0f);
    float heal = 0.0f;
    for (uint i = 0; i < u.spotCount; ++i) {
        constant DFSpotUniforms &sp = spots[i];
        float d = length((s - sp.center) * asp) / max(sp.radius, 1e-5f);
        if (d >= 1.0f) { continue; }
        float3 a = float3(1e-4f), b = float3(1e-4f);
        for (uint k = 0; k < 12; ++k) {
            float t = float(k) * (M_PI_F / 6.0f);
            float2 r = float2(cos(t), sin(t)) * sp.radius * 1.15f / asp;
            a += src.sample(kLinear, sp.center + r).rgb;
            b += src.sample(kLinear, sp.source + r).rgb;
        }
        offset = sp.source - sp.center;
        gain = clamp(a / b, float3(0.25f), float3(4.0f));
        heal = 1.0f - smoothstep(0.6f, 1.0f, d);
    }

    // 缩小显示时按足迹多点采样, 避免摩尔纹
    float3 acc = float3(0.0f);
    float cover = 0.0f;
    uint n = max(u.taps, 1u);
    for (uint y = 0; y < n; ++y) {
        for (uint x = 0; x < n; ++x) {
            float2 d = ((float2(x, y) + 0.5f) / float(n) - 0.5f) / size;
            float2 q = s + m * d;
            if (any(q < 0.0f) || any(q > 1.0f)) { continue; }
            float3 c = src.sample(kLinear, q).rgb;
            if (heal > 0.0f) { c = mix(c, src.sample(kLinear, q + offset).rgb * gain, heal); }
            acc += c;
            cover += 1.0f;
        }
    }
    float3 c = max(acc / max(cover, 1.0f), float3(0.0f));
    if (u.isRaw == 0) { c = toneUnmap(c); }
    color.write(float4(c, cover / float(n * n)), gid);

    maskOut.write(u.hasMasks != 0 ? maskIn.sample(kLinear, s) : float4(0.0f), gid);
    float4 f4 = float4(0.0f);
    for (uint i = 0; i < u.faceCount; ++i) {
        constant DFFaceUniforms &f = faces[i];
        float2 down = float2(-f.axis.y, f.axis.x);
        float e = f.eyeRadius;
        f4.x = max(f4.x, ellipse(p, f.center, f.axis, f.size * float2(0.60f, 0.72f)));
        f4.y = max(f4.y, max(ellipse(p, f.eyeL, f.axis, float2(1.25f, 0.65f) * e), ellipse(p, f.eyeR, f.axis, float2(1.25f, 0.65f) * e)));
        f4.z = max(f4.z, ellipse(p, f.mouth, f.axis, max(f.mouthSize * 0.62f, float2(e * 0.5f))));
        float2 r = float2(1.4f, 0.7f) * e;
        f4.w = max(f4.w, max(ellipse(p, f.eyeL + down * e * 1.35f, f.axis, r), ellipse(p, f.eyeR + down * e * 1.35f, f.axis, r)));
    }
    feat.write(f4, gid);
}

/// 任意倍率的面积平均缩小, 不做色彩处理。
kernel void resample(texture2d<float, access::sample> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant uint &taps [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float4 acc = float4(0.0f);
    for (uint y = 0; y < taps; ++y) {
        for (uint x = 0; x < taps; ++x) {
            acc += src.sample(kLinear, (float2(gid) + (float2(x, y) + 0.5f) / float(taps)) / size);
        }
    }
    dst.write(acc / float(taps * taps), gid);
}

/// 把原图坐标的立体信息 (法线 xy, 高度, 主体权重) 按 warp 的同一套映射重采样, 瘦脸和液化后光影仍贴合。
/// u.m / u.t 为单位变换时, 得到覆盖整张原图的版本, 与裁剪、缩放、分块无关。
kernel void warpRelief(texture2d<float, access::sample> src [[texture(0)]],
                       texture2d<float, access::sample> field [[texture(1)]],
                       texture2d<float, access::write> dst [[texture(2)]],
                       constant DFWarpUniforms &u [[buffer(0)]],
                       constant DFFaceUniforms *faces [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5f) / size;
    float2x2 m = float2x2(u.m.xy, u.m.zw);
    float2 asp = float2(u.aspect, 1.0f);
    float2 s = reshapeFaces((m * uv + u.t) * asp, u, faces) / asp;
    if (u.hasLiquify != 0) { s += field.sample(kLinear, s).xy; }

    // 输出比立体纹理小时按足迹平均
    float2 tex = float2(src.get_width(), src.get_height());
    float foot = max(length(m[0] * tex) / size.x, length(m[1] * tex) / size.y);
    uint n = uint(clamp(ceil(foot / 1.5f), 1.0f, 8.0f));
    float4 acc = float4(0.0f);
    for (uint y = 0; y < n; ++y) {
        for (uint x = 0; x < n; ++x) {
            float2 q = s + m * (((float2(x, y) + 0.5f) / float(n) - 0.5f) / size);
            // 画面以外: 法线朝向镜头, 高度 0, 非主体
            if (all(q >= 0.0f) && all(q <= 1.0f)) { acc += src.sample(kLinear, q); }
        }
    }
    dst.write(acc / float(n * n), gid);
}
