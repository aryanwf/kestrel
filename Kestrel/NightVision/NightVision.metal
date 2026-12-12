#include <metal_stdlib>
using namespace metal;

struct Particle {
    float4 position;
    float4 velocity;
    float4 state;
};

struct SimUniforms {
    uint4 grid;
    float4 timing;
    float4 intrinsics;
    float4 basis;
    uint4 depthSize;
};

struct RenderUniforms {
    float4 view;
    float4 scene;
    float4 trig;
    uint4 counts;
    float4 params;
    float4 palette0;
    float4 palette1;
    float4 palette2;
    float4 palette3;
};

struct SpriteOut {
    float4 position [[position]];
    float2 corner;
    float3 colour;
    float alpha;
};

float hash11(float n) {
    return fract(sin(n * 12.9898) * 43758.5453);
}

float3 hash31(float n) {
    return float3(hash11(n), hash11(n + 17.13), hash11(n + 39.77));
}

float neighbourGap(float other, float sampled) {
    return other > 0.0 ? other - sampled : 0.0;
}

kernel void updateParticles(device Particle *particles [[buffer(0)]],
                            constant SimUniforms &u [[buffer(1)]],
                            const device float *filtered [[buffer(2)]],
                            uint id [[thread_position_in_grid]]) {
    if (id >= u.grid.z) return;
    Particle p = particles[id];
    float dt = u.timing.x;
    float time = u.timing.y;
    float minRange = u.timing.z;
    float maxRange = u.timing.w;

    float3 position = p.position.xyz;
    float3 velocity = p.velocity.xyz;
    float alpha = p.position.w;
    float seed = p.velocity.w;
    float missing = p.state.x;
    float edge = p.state.y;
    float depthValue = p.state.z;
    float settle = p.state.w;
    if (seed == 0.0) seed = hash11(float(id) * 0.7312 + 1.0) + 0.001;

    uint gw = u.grid.x;
    uint gh = u.grid.y;
    uint gx = id % gw;
    uint gy = id / gw;

    bool valid = false;
    float3 target = float3(0.0);
    float newEdge = 0.0;
    float sampled = 0.0;
    if (u.grid.w != 0) {
        uint fw = u.depthSize.z;
        uint fh = u.depthSize.w;
        uint fx = min(fw - 1, uint((float(gx) + 0.5) / float(gw) * float(fw)));
        uint fy = min(fh - 1, uint((float(gy) + 0.5) / float(gh) * float(fh)));
        sampled = filtered[fy * fw + fx];
        valid = sampled > minRange && sampled < maxRange;
        if (valid) {
            float gap = 0.0;
            if (fx + 1 < fw) gap = max(gap, neighbourGap(filtered[fy * fw + fx + 1], sampled));
            if (fx > 0) gap = max(gap, neighbourGap(filtered[fy * fw + fx - 1], sampled));
            if (fy + 1 < fh) gap = max(gap, neighbourGap(filtered[(fy + 1) * fw + fx], sampled));
            if (fy > 0) gap = max(gap, neighbourGap(filtered[(fy - 1) * fw + fx], sampled));
            float limit = 0.1 + 0.08 * sampled;
            newEdge = saturate((gap - limit) / limit);
            float px = (float(fx) + 0.5) / float(fw) * float(u.depthSize.x);
            float py = (float(fy) + 0.5) / float(fh) * float(u.depthSize.y);
            float x = (px - u.intrinsics.z) / u.intrinsics.x * sampled;
            float y = (py - u.intrinsics.w) / u.intrinsics.y * sampled;
            target = float3(u.basis.x * x + u.basis.y * y, u.basis.z * x + u.basis.w * y, sampled);
        }
    }

    if (valid) {
        missing = 0.0;
        edge += (newEdge - edge) * min(1.0, dt * 10.0);
        depthValue = sampled;
        if (settle < 0.0) {
            settle += dt;
            if (settle >= 0.0) {
                settle = 0.0;
                alpha = 0.04;
            } else {
                particles[id].state = float4(missing, edge, depthValue, settle);
                particles[id].velocity.w = seed;
                return;
            }
        } else if (alpha < 0.02) {
            float3 direction = normalize(hash31(seed * 977.0 + time) * 2.0 - 1.0 + 0.001);
            position = target + direction * (0.35 + 0.9 * hash11(seed * 31.0 + time));
            velocity = float3(0.0);
            settle = -0.8 * hash11(seed * 53.0 + time);
            alpha = 0.0;
            particles[id].position = float4(position, alpha);
            particles[id].velocity = float4(velocity, seed);
            particles[id].state = float4(missing, edge, depthValue, settle);
            return;
        }
        settle = min(1.0, settle + dt * 0.9);
        float k = mix(10.0, 85.0, settle * settle);
        float damping = 2.0 * sqrt(k) * mix(0.55, 0.9, settle);
        float3 toTarget = target - position;
        float3 acceleration = toTarget * k - velocity * damping;
        acceleration += (1.0 - settle) * 2.0 * cross(float3(0.0, 1.0, 0.0), toTarget);
        velocity += acceleration * dt;
        position += velocity * dt;
        alpha += (1.0 - alpha) * min(1.0, dt * 3.5);
    } else {
        if (alpha < 0.002) {
            particles[id].position.w = 0.0;
            particles[id].velocity.w = seed;
            particles[id].state = float4(missing, 0.0, depthValue, 0.0);
            return;
        }
        missing += dt;
        float3 acceleration;
        if (missing > 0.3) {
            float3 swirl = float3(sin(time * 0.9 + seed * 50.0 + position.y * 3.0),
                                  cos(time * 0.7 + seed * 30.0 + position.z * 3.0),
                                  sin(time * 1.1 + seed * 70.0 + position.x * 3.0));
            acceleration = swirl * 0.35 + float3(0.0, -0.06, 0.0) - velocity * 0.9;
            alpha *= exp(-dt * 1.5);
        } else {
            acceleration = -velocity * 6.0;
        }
        velocity += acceleration * dt;
        position += velocity * dt;
    }

    particles[id].position = float4(position, alpha);
    particles[id].velocity = float4(velocity, seed);
    particles[id].state = float4(missing, edge, depthValue, settle);
}

float3 orbitPoint(float3 p, float pivot, float4 trig) {
    float3 q = p - float3(0.0, 0.0, pivot);
    float cy = trig.x;
    float sy = trig.y;
    float cp = trig.z;
    float sp = trig.w;
    float3 r = float3(cy * q.x + sy * q.z, q.y, -sy * q.x + cy * q.z);
    r = float3(r.x, cp * r.y - sp * r.z, sp * r.y + cp * r.z);
    return r + float3(0.0, 0.0, pivot);
}

float3 gradient(float t, float3 a, float3 b, float3 c, float3 d) {
    float s = saturate(t) * 3.0;
    if (s < 1.0) return mix(a, b, s);
    if (s < 2.0) return mix(b, c, s - 1.0);
    return mix(c, d, s - 2.0);
}

float3 depthColour(float sampled, constant RenderUniforms &u) {
    float t = saturate((sampled - u.params.x) / (u.params.y - u.params.x));
    return gradient(t, u.palette0.xyz, u.palette1.xyz, u.palette2.xyz, u.palette3.xyz);
}

SpriteOut hiddenSprite() {
    SpriteOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    out.alpha = 0.0;
    return out;
}

SpriteOut makeSprite(float3 world, float2 corner, float sizePoints, float3 colour, float alpha, constant RenderUniforms &u) {
    float3 q = orbitPoint(world, u.scene.x, u.trig);
    if (q.z < 0.08) return hiddenSprite();
    float aspect = u.view.x / u.view.y;
    float sizePixels = clamp(sizePoints * u.view.w * pow(1.5 / q.z, 0.5), 1.0 * u.view.w, 5.0 * u.view.w);
    SpriteOut out;
    out.position = float4(q.x * u.view.z / aspect, -q.y * u.view.z, 0.5 * q.z, q.z);
    out.position.xy += corner * sizePixels * 2.0 / u.view.xy * q.z;
    out.corner = corner;
    out.colour = colour;
    out.alpha = alpha;
    return out;
}

vertex SpriteOut particleVertex(uint vertexID [[vertex_id]],
                                uint instanceID [[instance_id]],
                                const device Particle *particles [[buffer(0)]],
                                constant RenderUniforms &u [[buffer(1)]]) {
    bool trail = instanceID >= u.counts.x;
    uint index = trail ? instanceID - u.counts.x : instanceID;
    Particle p = particles[index];
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    float alpha = p.position.w;
    float3 position = p.position.xyz;
    float3 velocity = p.velocity.xyz;
    float seed = p.velocity.w;
    float edge = p.state.y;
    float time = u.scene.y;
    if (trail) {
        position -= velocity * 0.06;
        alpha *= saturate((length(velocity) - 0.12) * 2.5) * 0.4;
    }
    if (alpha < 0.01) return hiddenSprite();

    position += 0.0012 * float3(sin(time * 1.7 + seed * 40.0), cos(time * 1.3 + seed * 23.0), sin(time * 2.1 + seed * 11.0));
    float twinkle = 0.85 + 0.15 * sin(time * (2.0 + seed * 3.0) + seed * 50.0);
    float spark = pow(max(0.0, sin(time * (0.7 + seed * 1.3) + seed * 91.0)), 40.0) * u.scene.z;
    float3 base = depthColour(p.state.z, u);
    float3 colour = min(mix(base, float3(1.0), saturate(spark * 0.35 + edge * 0.15)) * twinkle, float3(0.9));
    float size = u.scene.w * (1.0 + 0.3 * edge + 0.3 * spark);
    return makeSprite(position, corner, size, colour, alpha * (0.55 + 0.3 * edge), u);
}

fragment float4 spriteFragment(SpriteOut in [[stage_in]]) {
    float r2 = dot(in.corner, in.corner);
    if (r2 > 1.0) discard_fragment();
    float coverage = (exp(-r2 * 3.5) * 0.45 + exp(-r2 * 14.0) * 0.45) * in.alpha;
    return float4(in.colour * coverage, coverage);
}

struct DotUniforms {
    uint4 grid;
    float4 depthSize;
    float4 intrinsics;
    float4 basis;
    float4 range;
    float4 view;
    float4 trig;
    float4 pivot;
    float4 palette0;
    float4 palette1;
    float4 palette2;
    float4 palette3;
};

struct DotOut {
    float4 position [[position]];
    float2 corner;
    float3 colour;
    float alpha;
};

DotOut hiddenDot() {
    DotOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    out.alpha = 0.0;
    return out;
}

vertex DotOut dotVertex(uint vertexID [[vertex_id]],
                        uint instanceID [[instance_id]],
                        const device float *current [[buffer(0)]],
                        const device float *previous [[buffer(1)]],
                        constant DotUniforms &u [[buffer(2)]]) {
    uint stride = u.grid.z;
    uint columns = u.grid.w;
    uint gx = min((instanceID % columns) * stride + stride / 2, u.grid.x - 1);
    uint gy = min((instanceID / columns) * stride + stride / 2, u.grid.y - 1);
    uint index = gy * u.grid.x + gx;
    float depth = current[index];
    if (depth <= 0.0 || depth < u.pivot.z) return hiddenDot();
    float before = previous[index];
    if (before > 0.0 && abs(before - depth) < 0.04 + 0.05 * depth) depth = mix(before, depth, u.depthSize.z);

    float gap = 0.0;
    if (gx + stride < u.grid.x) gap = max(gap, neighbourGap(current[index + stride], depth));
    if (gx >= stride) gap = max(gap, neighbourGap(current[index - stride], depth));
    if (gy + stride < u.grid.y) gap = max(gap, neighbourGap(current[index + stride * u.grid.x], depth));
    if (gy >= stride) gap = max(gap, neighbourGap(current[index - stride * u.grid.x], depth));
    float limit = 0.12 + 0.08 * depth;
    float edge = saturate((gap - limit) / limit);

    float px = (float(gx) + 0.5) / float(u.grid.x) * u.depthSize.x;
    float py = (float(gy) + 0.5) / float(u.grid.y) * u.depthSize.y;
    float x = (px - u.intrinsics.z) / u.intrinsics.x * depth;
    float y = (py - u.intrinsics.w) / u.intrinsics.y * depth;
    float3 world = float3(u.basis.x * x + u.basis.y * y, u.basis.z * x + u.basis.w * y, depth);
    float3 q = orbitPoint(world, u.pivot.x, u.trig);
    if (q.z < 0.08) return hiddenDot();

    float t = saturate((depth - u.range.x) / (u.range.y - u.range.x));
    float eased = t * t * (3.0 - 2.0 * t);
    float3 colour = gradient(eased, u.palette0.xyz, u.palette1.xyz, u.palette2.xyz, u.palette3.xyz) * 0.92 * u.pivot.y;
    colour = mix(colour, float3(1.0), 0.22 * edge);
    float alpha = mix(1.0, 0.3, smoothstep(0.35, 1.0, t));

    float points = max(1.5, min(mix(3.6, 1.6, eased), u.depthSize.w * 1.3)) * (1.0 + 0.15 * edge);
    float radius = points * u.view.w * 0.5;
    float aspect = u.view.x / u.view.y;
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    DotOut out;
    out.position = float4(q.x * u.view.z / aspect, -q.y * u.view.z, q.z * q.z * 0.1, q.z);
    out.position.xy += corner * radius * 2.0 / u.view.xy * q.z;
    out.corner = corner;
    out.colour = colour;
    out.alpha = alpha;
    return out;
}

fragment float4 dotFragment(DotOut in [[stage_in]]) {
    float r = length(in.corner);
    if (r > 1.0) discard_fragment();
    float alpha = in.alpha * (1.0 - smoothstep(0.6, 1.0, r));
    if (alpha < 0.2) discard_fragment();
    return float4(in.colour, alpha);
}
