#include <metal_stdlib>
using namespace metal;

struct ARBackgroundOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex ARBackgroundOut arBackgroundVertex(uint vertexID [[vertex_id]],
                                          constant float3x3 &viewToImage [[buffer(0)]]) {
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    float2 view = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    ARBackgroundOut out;
    out.position = float4(corner, 0.0, 1.0);
    out.texCoord = (viewToImage * float3(view, 1.0)).xy;
    return out;
}

fragment float4 arBackgroundFragment(ARBackgroundOut in [[stage_in]],
                                     texture2d<float> luma [[texture(0)]],
                                     texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler linearSampler(address::clamp_to_edge, filter::linear);
    const float4x4 ycbcrToRGB = float4x4(float4(1.0, 1.0, 1.0, 0.0),
                                         float4(0.0, -0.3441, 1.772, 0.0),
                                         float4(1.402, -0.7141, 0.0, 0.0),
                                         float4(-0.701, 0.5291, -0.886, 1.0));
    float4 ycbcr = float4(luma.sample(linearSampler, in.texCoord).r,
                          chroma.sample(linearSampler, in.texCoord).rg, 1.0);
    return float4((ycbcrToRGB * ycbcr).rgb, 1.0);
}

struct ARUniforms {
    float4x4 viewProjection;
    float4 camera;
    float4 view;
    float4 range;
    float4 pulse;
    float4 pulseShape;
    float4 palette0;
    float4 palette1;
    float4 palette2;
    float4 palette3;
};

struct ARDustPoint {
    float4 a;
    float4 b;
};

float arHash(float n) {
    return fract(sin(n * 12.9898) * 43758.5453);
}

float3 arHash3(float n) {
    return float3(arHash(n), arHash(n + 17.13), arHash(n + 39.77));
}

float3 arGradient(float t, constant ARUniforms &u) {
    float s = saturate(t) * 3.0;
    if (s < 1.0) return mix(u.palette0.xyz, u.palette1.xyz, s);
    if (s < 2.0) return mix(u.palette1.xyz, u.palette2.xyz, s - 1.0);
    return mix(u.palette2.xyz, u.palette3.xyz, s - 2.0);
}

float arDistanceTone(float metres, constant ARUniforms &u) {
    float t = saturate((metres - u.range.x) / (u.range.y - u.range.x));
    return t * t * (3.0 - 2.0 * t);
}

float arPulse(float3 world, constant ARUniforms &u) {
    if (u.pulseShape.y <= 0.0) return 0.0;
    float travelled = length(world.xz - u.pulse.xz);
    float offset = (travelled - u.pulse.w) / u.pulseShape.x;
    return exp(-offset * offset) * u.pulseShape.y;
}

struct ARDotOut {
    float4 position [[position]];
    float2 corner;
    float3 colour;
    float alpha;
};

ARDotOut arHiddenDot() {
    ARDotOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    out.alpha = 0.0;
    return out;
}

vertex ARDotOut arDustVertex(uint vertexID [[vertex_id]],
                             uint instanceID [[instance_id]],
                             const device ARDustPoint *points [[buffer(0)]],
                             constant ARUniforms &u [[buffer(1)]]) {
    uint flags = uint(u.range.w + 0.5);
    if ((flags & 4u) != 0u && (instanceID & 1u) != 0u) return arHiddenDot();
    ARDustPoint point = points[instanceID];
    if (point.b.w < 0.5) return arHiddenDot();

    float time = u.camera.w;
    float birthAge = max(time - point.a.w, 0.0);
    float seen = time - point.b.x;
    float confidence = point.b.y;
    float seed = point.b.z;
    float fade = 1.0 - smoothstep(mix(2.5, 30.0, confidence), mix(7.0, 80.0, confidence), seen);
    float settle = 1.0 - pow(1.0 - saturate(birthAge / 0.9), 3.0);
    float3 world = point.a.xyz + (arHash3(seed * 91.0) * 2.0 - 1.0) * 0.14 * (1.0 - settle);
    float twinkle = birthAge < 1.1 ? 0.55 + 0.45 * sin(birthAge * (16.0 + seed * 14.0) + seed * 40.0) : 1.0;
    float arrive = smoothstep(0.0, 0.3, birthAge);

    float4 clip = u.viewProjection * float4(world, 1.0);
    if (clip.w < 0.05) return arHiddenDot();

    float metres = length(world - u.camera.xyz);
    float tone = arDistanceTone(metres, u);
    float wave = arPulse(world, u);
    float3 colour = min(mix(arGradient(tone, u) * 0.92, float3(1.0), saturate(wave * 0.6)), float3(1.0));
    float alpha = fade * arrive * twinkle * mix(1.0, 0.35, smoothstep(0.35, 1.0, tone));
    alpha = saturate(alpha * (1.0 + wave * 1.4)) * u.view.w;

    float size = clamp(u.range.z * pow(2.0 / max(metres, 0.6), 0.45), 1.2, 4.2) * (1.0 + wave * 0.7);
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    ARDotOut out;
    out.position = float4(clip.xy, 0.5 * clip.w, clip.w);
    out.position.xy += corner * size * u.view.z * 2.0 / u.view.xy * clip.w;
    out.corner = corner;
    out.colour = colour;
    out.alpha = alpha;
    return out;
}

fragment float4 arDotFragment(ARDotOut in [[stage_in]]) {
    float radius = length(in.corner);
    if (radius > 1.0) discard_fragment();
    float alpha = in.alpha * (1.0 - smoothstep(0.62, 1.0, radius));
    if (alpha < 0.02) discard_fragment();
    return float4(in.colour, alpha);
}

struct ARPlaneVertexIn {
    float2 local;
    float edge;
    float height;
};

struct ARPlaneUniforms {
    float4x4 model;
    float4 info;
};

struct ARPlaneOut {
    float4 position [[position]];
    float2 local;
    float edge;
    float height;
    float3 world;
};

vertex ARPlaneOut arPlaneVertex(uint vertexID [[vertex_id]],
                                const device ARPlaneVertexIn *vertices [[buffer(0)]],
                                constant ARPlaneUniforms &plane [[buffer(1)]],
                                constant ARUniforms &u [[buffer(2)]]) {
    ARPlaneVertexIn vertexIn = vertices[vertexID];
    float4 world = plane.model * float4(vertexIn.local.x, 0.0, vertexIn.local.y, 1.0);
    float4 clip = u.viewProjection * world;
    ARPlaneOut out;
    out.position = float4(clip.xy, 0.5 * clip.w, clip.w);
    out.local = vertexIn.local;
    out.edge = vertexIn.edge;
    out.height = vertexIn.height;
    out.world = world.xyz;
    return out;
}

fragment float4 arPlaneFragment(ARPlaneOut in [[stage_in]],
                                constant ARPlaneUniforms &plane [[buffer(0)]],
                                constant ARUniforms &u [[buffer(1)]]) {
    uint flags = uint(u.range.w + 0.5);
    float time = u.camera.w;
    float age = max(time - plane.info.z, 0.0);
    float fromCentre = length(in.local - plane.info.xy);
    float reveal = saturate((age * 2.4 - fromCentre) / 0.9);
    float metres = length(in.world - u.camera.xyz);
    float cameraFade = 1.0 - smoothstep(9.0, 22.0, metres);
    float wave = arPulse(in.world, u);
    float3 colour = mix(arGradient(arDistanceTone(metres, u), u) * 0.92, float3(1.0), saturate(wave * 0.6));

    float alpha = 0.0;
    if ((flags & 1u) != 0u) {
        float spacing = 0.14;
        float2 cell = in.local / spacing;
        float pixel = max(fwidth(cell.x), fwidth(cell.y));
        float dotMask = 1.0 - smoothstep(0.13 - pixel, 0.13 + pixel, length(fract(cell) - 0.5));
        dotMask *= saturate(1.0 - (pixel - 0.15) * 5.0);
        alpha += dotMask * (0.30 + wave * 0.6);
    }
    if ((flags & 2u) != 0u) {
        float2 fine = in.local / 0.5;
        float2 coarse = in.local / 2.0;
        float fineDensity = max(fwidth(fine.x), fwidth(fine.y));
        float coarseDensity = max(fwidth(coarse.x), fwidth(coarse.y));
        float2 fineDistance = abs(fract(fine - 0.5) - 0.5) / max(fwidth(fine), float2(1e-5));
        float2 coarseDistance = abs(fract(coarse - 0.5) - 0.5) / max(fwidth(coarse), float2(1e-5));
        float fineLine = (1.0 - saturate(min(fineDistance.x, fineDistance.y) - 0.1)) * saturate(1.0 - (fineDensity - 0.25) * 4.0);
        float coarseLine = (1.0 - saturate(min(coarseDistance.x, coarseDistance.y) * 0.8 - 0.1)) * saturate(1.0 - (coarseDensity - 0.25) * 4.0);
        float front = exp(-pow((age * 2.4 - fromCentre) / 0.4, 2.0));
        float scan = 1.0 + 2.6 * exp(-age * 1.1) + front * 2.0;
        float lines = fineLine * 0.10 + coarseLine * 0.20;
        alpha += lines * scan * (1.0 + wave * 3.0);

        float edgeDistance = (1.0 - in.edge) * in.height;
        alpha += exp(-edgeDistance * 9.0) * (0.22 + 0.5 * exp(-age * 1.1)) * (1.0 + wave * 1.5);
    }
    alpha *= reveal * cameraFade * u.view.w;
    if (alpha < 0.01) discard_fragment();
    return float4(colour, saturate(alpha));
}
