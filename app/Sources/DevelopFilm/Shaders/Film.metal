// 光谱胶片: core/src/film.rs 中 FilmTables::eval 的 GPU 版, 加上光晕、偶联剂扩散与颗粒。
#include "Common.h"

constant float kFilmMin = -0.03f; // 与 film.rs 的 GRAIN_DMIN 对应
constant float kLUTSize = 33.0f;

/// 256×4 表: 行 0 成片曲线, 1 去偶联剂曲线, 2 颗粒标准差, 3 相纸曲线
static inline float3 curveRow(texture2d<float, access::sample> t, float3 x, float row) {
    float3 u = (saturate(x) * 255.0f + 0.5f) / 256.0f;
    float y = (row + 0.5f) / 4.0f;
    return float3(t.sample(kLinear, float2(u.x, y)).x, t.sample(kLinear, float2(u.y, y)).y, t.sample(kLinear, float2(u.z, y)).z);
}
static inline float3 lut3(texture3d<float, access::sample> t, float3 p) {
    return t.sample(kLinear, (saturate(p) * (kLUTSize - 1.0f) + 0.5f) / kLUTSize).rgb;
}
static inline float3 logRaw(float3 raw) { return log10(max(raw, float3(0.0f)) + 1e-7f); }

kernel void filmExpose(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::sample> map [[texture(1)]],
                       texture2d<float, access::write> dst [[texture(2)]],
                       constant DFFilmUniforms &u [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    float4 px = src.read(gid);
    float3 xyz = u.rgbToXYZ * px.rgb;
    float b = xyz.x + xyz.y + xyz.z;
    float2 xy = xyz.xy / max(b, 1e-10f);
    float2 tc = saturate(float2((1.0f - xy.x) * (1.0f - xy.x), xy.y / max(1.0f - xy.x, 1e-10f)));
    // 表按 [tc.x][tc.y] 存放: 纹理的行是 tc.x
    float3 e = map.sample(kLinear, (tc.yx * 191.0f + 0.5f) / 192.0f).rgb;
    dst.write(float4(clamp(e * b * u.exposure, float3(0.0f), float3(60000.0f)), px.a), gid);
}

static inline float3 blurRow(texture2d<float, access::read> src, texture2d<float, access::read> weights, int radius, uint2 gid, int2 step) {
    int2 last = int2(src.get_width(), src.get_height()) - 1;
    float3 acc = float3(0.0f);
    for (int i = -radius; i <= radius; ++i) {
        int2 p = clamp(int2(gid) + i * step, int2(0), last);
        acc += src.read(uint2(p)).rgb * weights.read(uint2(int(weights.get_width()) / 2 + i, 0)).x;
    }
    return acc;
}
/// 散射模糊的横向一遍; 纵向与混合在 filmScatterColumn 里一次做完
kernel void filmScatterRow(texture2d<float, access::read> raw [[texture(0)]],
                           texture2d<float, access::read> weights [[texture(1)]],
                           texture2d<float, access::write> dst [[texture(2)]],
                           constant int &radius [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    dst.write(float4(blurRow(raw, weights, radius, gid, int2(1, 0)), 1.0f), gid);
}
kernel void filmScatterColumn(texture2d<float, access::read> raw [[texture(0)]],
                        texture2d<float, access::read> row [[texture(1)]],
                        texture2d<float, access::read> weights [[texture(2)]],
                        texture2d<float, access::write> dst [[texture(3)]],
                        constant DFFilmUniforms &u [[buffer(0)]],
                        constant int &radius [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float4 r = raw.read(gid);
    dst.write(float4(mix(r.rgb, blurRow(row, weights, radius, gid, int2(0, 1)), u.scatter), r.a), gid);
}
/// 按厂商 MTF 标定的散射: 每层两个高斯, 逐通道权重不同, 一次横向、一次纵向做完
kernel void filmSpreadRow(texture2d<float, access::read> raw [[texture(0)]],
                          texture2d<float, access::write> coreOut [[texture(1)]],
                          texture2d<float, access::write> wideOut [[texture(2)]],
                          constant int &radius [[buffer(0)]],
                          constant float4 *core [[buffer(1)]],
                          constant float4 *wide [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    int last = int(raw.get_width()) - 1, x = int(gid.x);
    float3 c = raw.read(gid).rgb, a = c * core[0].rgb, b = c * wide[0].rgb;
    for (int i = 1; i <= radius; ++i) {
        float3 s = raw.read(uint2(max(x - i, 0), gid.y)).rgb + raw.read(uint2(min(x + i, last), gid.y)).rgb;
        a += s * core[i].rgb;
        b += s * wide[i].rgb;
    }
    coreOut.write(float4(a, 1.0f), gid);
    wideOut.write(float4(b, 1.0f), gid);
}
kernel void filmSpreadColumn(texture2d<float, access::read> raw [[texture(0)]],
                             texture2d<float, access::read> coreRow [[texture(1)]],
                             texture2d<float, access::read> wideRow [[texture(2)]],
                             texture2d<float, access::write> dst [[texture(3)]],
                             constant DFFilmUniforms &u [[buffer(0)]],
                             constant int &radius [[buffer(1)]],
                             constant float4 *core [[buffer(2)]],
                             constant float4 *wide [[buffer(3)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int last = int(raw.get_height()) - 1, y = int(gid.y);
    float3 a = coreRow.read(gid).rgb * core[0].rgb, b = wideRow.read(gid).rgb * wide[0].rgb;
    for (int i = 1; i <= radius; ++i) {
        uint2 p = uint2(gid.x, max(y - i, 0)), q = uint2(gid.x, min(y + i, last));
        a += (coreRow.read(p).rgb + coreRow.read(q).rgb) * core[i].rgb;
        b += (wideRow.read(p).rgb + wideRow.read(q).rgb) * wide[i].rgb;
    }
    dst.write(float4(mix(a, b, u.scatter), raw.read(gid).a), gid);
}
/// 半径大时用缩小后模糊的结果
kernel void filmScatter(texture2d<float, access::read> raw [[texture(0)]],
                        texture2d<float, access::sample> blur [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant DFFilmUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float4 r = raw.read(gid);
    dst.write(float4(mix(r.rgb, blur.sample(kLinear, uv).rgb, u.scatter), r.a), gid);
}

/// 片基反射光晕: 三次反弹, 宽度按 √k 增长, 能量按 1/2 衰减。
kernel void filmHalation(texture2d<float, access::read> raw [[texture(0)]],
                         texture2d<float, access::sample> b1 [[texture(1)]],
                         texture2d<float, access::sample> b2 [[texture(2)]],
                         texture2d<float, access::sample> b3 [[texture(3)]],
                         texture2d<float, access::write> dst [[texture(4)]],
                         constant DFFilmUniforms &u [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float4 r = raw.read(gid);
    float3 h = (b1.sample(kLinear, uv).rgb * 4.0f + b2.sample(kLinear, uv).rgb * 2.0f + b3.sample(kLinear, uv).rgb) / 7.0f;
    dst.write(float4((r.rgb + u.halation * h) / (1.0f + u.halation), r.a), gid);
}

/// 显影释放的抑制剂 (log10 曝光修正量)。
kernel void filmInhibit(texture2d<float, access::read> raw [[texture(0)]],
                        texture2d<float, access::sample> curves [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant DFFilmUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float3 e = logRaw(raw.read(gid).rgb);
    float3 d = curveRow(curves, (e - u.logE.x) / (u.logE.y - u.logE.x), 0.0f);
    float3 silver = u.positive != 0 ? u.densityMax - d : d;
    dst.write(float4(u.couplers * silver, 1.0f), gid);
}

static inline float3 cbrt3(float3 c) { return pow(max(c, float3(0.0f)), float3(1.0f / 3.0f)); }

kernel void filmDevelop(texture2d<float, access::read> raw [[texture(0)]],
                        texture2d<float, access::sample> inhibit [[texture(1)]],
                        texture2d<float, access::sample> inhibitTail [[texture(2)]],
                        texture2d<float, access::sample> curves [[texture(3)]],
                        texture3d<float, access::sample> lut1 [[texture(4)]],
                        texture3d<float, access::sample> lut2 [[texture(5)]],
                        texture2d<float, access::read> noise [[texture(6)]],
                        texture2d<float, access::write> dst [[texture(7)]],
                        texture2d<float, access::read> scene [[texture(8)]],
                        constant DFFilmUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float4 r = raw.read(gid);
    float3 corr = mix(inhibit.sample(kLinear, uv).rgb, inhibitTail.sample(kLinear, uv).rgb, u.tailWeight);
    float3 e = logRaw(r.rgb) - corr;
    float3 d = curveRow(curves, (e - u.logE.x) / (u.logE.y - u.logE.x), 1.0f);

    if (u.grain > 0.0f) {
        float3 sigma = curveRow(curves, d / u.densityMax, 2.0f) * u.grain * u.grainScale;
        float3 n = noise.read(uint2((gid.x + u.noiseX) % noise.get_width(), (gid.y + u.noiseY) % noise.get_height())).rgb;
        d = clamp(d + n * sigma, float3(kFilmMin), u.densityMax);
    }

    float3 lo = float3(kFilmMin), hi = u.densityMax;
    if (u.hasPaper != 0) {
        float3 p = lut3(lut1, (d - lo) / (hi - lo)) + u.printOffset;
        d = curveRow(curves, (p - u.paperLogE.x) / (u.paperLogE.y - u.paperLogE.x), 3.0f);
        lo = float3(0.0f);
        hi = u.paperMax;
    }
    float3 xyz = exp2(lut3(lut2, (d - lo) / (hi - lo)) * 3.32192809f);
    float3 rgb = u.xyzToRGB * xyz;
    if (u.amount < 1.0f) {
        // 在感知均匀的立方根域混合, 中间值不会发灰
        float3 plain = toneMap(scene.read(gid).rgb);
        rgb = pow(mix(cbrt3(plain), cbrt3(rgb), u.amount), 3.0f);
    }
    dst.write(float4(rgb, r.a), gid);
}

static inline uint pcg(thread uint &s) {
    s = s * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
/// 三通道独立高斯噪声, 只在启动时生成一次。
kernel void noiseFill(texture2d<float, access::write> dst [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
    uint s = gid.x * 1973u + gid.y * 9277u + 26699u;
    pcg(s);
    float3 v = float3(0.0f);
    for (int i = 0; i < 3; ++i) {
        float a = (float(pcg(s) >> 8) + 1.0f) / 16777217.0f, b = float(pcg(s) >> 8) / 16777216.0f;
        v[i] = sqrt(-2.0f * log(a)) * cos(2.0f * M_PI_F * b);
    }
    dst.write(float4(v, 1.0f), gid);
}
