#include <metal_stdlib>
using namespace metal;

struct ClipUniforms {
    uint4 grid;
    float4 intrinsics;
    float4 basis;
    float4 imageBasis;
    float4 view;
    float4 trig;
    float4 look;
    float4 range;
    float4 palette0;
    float4 palette1;
    float4 palette2;
    float4 palette3;
};

struct ClipDotOut {
    float4 position [[position]];
    float2 corner;
    float3 colour;
};

static inline ClipDotOut clipHiddenDot() {
    ClipDotOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    return out;
}

static inline float3 clipGradient(float t, constant ClipUniforms &u) {
    float s = saturate(t) * 3.0;
    if (s < 1.0) return mix(u.palette0.xyz, u.palette1.xyz, s);
    if (s < 2.0) return mix(u.palette1.xyz, u.palette2.xyz, s - 1.0);
    return mix(u.palette2.xyz, u.palette3.xyz, s - 2.0);
}

vertex ClipDotOut clipDotVertex(uint vertexID [[vertex_id]],
                                uint instanceID [[instance_id]],
                                texture2d<ushort, access::read> depth [[texture(0)]],
                                texture2d<float, access::sample> colour [[texture(1)]],
                                constant ClipUniforms &u [[buffer(0)]]) {
    uint stride = u.grid.z;
    uint columns = u.grid.w;
    uint x = min((instanceID % columns) * stride + stride / 2, u.grid.x - 1);
    uint y = min((instanceID / columns) * stride + stride / 2, u.grid.y - 1);
    float d = float(depth.read(uint2(x, y)).r) * 0.001;
    if (d <= 0.0) return clipHiddenDot();

    float left = float(depth.read(uint2(x >= stride ? x - stride : x, y)).r) * 0.001;
    float right = float(depth.read(uint2(min(x + stride, u.grid.x - 1), y)).r) * 0.001;
    float above = float(depth.read(uint2(x, y >= stride ? y - stride : y)).r) * 0.001;
    float below = float(depth.read(uint2(x, min(y + stride, u.grid.y - 1))).r) * 0.001;
    float tolerance = 0.03 + 0.04 * d;
    bool isolated = left <= 0.0 && right <= 0.0 && above <= 0.0 && below <= 0.0;
    bool flyingAcross = left > 0.0 && right > 0.0 && abs(d - left) > tolerance && abs(d - right) > tolerance;
    bool flyingDown = above > 0.0 && below > 0.0 && abs(d - above) > tolerance && abs(d - below) > tolerance;
    if (isolated || flyingAcross || flyingDown) return clipHiddenDot();

    float px = float(x) + 0.5;
    float py = float(y) + 0.5;
    float rx = (px - u.intrinsics.z) / u.intrinsics.x * d;
    float ry = (py - u.intrinsics.w) / u.intrinsics.y * d;
    float3 world = float3(u.basis.x * rx + u.basis.y * ry, u.basis.z * rx + u.basis.w * ry, d);
    if (u.look.y > 0.5) world.x = -world.x;

    float pivot = u.look.x;
    float3 q = world - float3(0.0, 0.0, pivot);
    float3 r = float3(u.trig.x * q.x + u.trig.y * q.z, q.y, -u.trig.y * q.x + u.trig.x * q.z);
    r = float3(r.x, u.trig.z * r.y - u.trig.w * r.z, u.trig.w * r.y + u.trig.z * r.z);
    q = r + float3(0.0, 0.0, pivot);
    if (q.z < 0.08) return clipHiddenDot();

    float t = saturate((d - u.range.x) / (u.range.y - u.range.x));
    float3 shaded = clipGradient(t * t * (3.0 - 2.0 * t), u) * 0.92;
    float3 result = shaded;
    if (u.look.z > 0.5) {
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float2 centred = float2(px, py) / float2(float(u.grid.x), float(u.grid.y)) - 0.5;
        float2 uv = float2(u.imageBasis.x * centred.x + u.imageBasis.y * centred.y,
                           u.imageBasis.z * centred.x + u.imageBasis.w * centred.y) + 0.5;
        result = colour.sample(linear, uv, level(0)).rgb;
    }

    float radius = u.look.w * u.view.w * 0.5;
    float aspect = u.view.x / u.view.y;
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    ClipDotOut out;
    out.position = float4(q.x * u.view.z / aspect, -q.y * u.view.z, q.z * q.z * 0.1, q.z);
    out.position.xy += corner * radius * 2.0 / u.view.xy * q.z;
    out.corner = corner;
    out.colour = result;
    return out;
}

fragment float4 clipDotFragment(ClipDotOut in [[stage_in]]) {
    float r = length(in.corner);
    if (r > 1.0) discard_fragment();
    return float4(in.colour, 1.0 - smoothstep(0.7, 1.0, r));
}
