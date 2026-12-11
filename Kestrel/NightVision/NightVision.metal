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
};

float hash11(float n) {
    return fract(sin(n * 12.9898) * 43758.5453);
}

float3 hash31(float n) {
    return float3(hash11(n), hash11(n + 17.13), hash11(n + 39.77));
}

kernel void updateParticles(device Particle *particles [[buffer(0)]],
                            constant SimUniforms &u [[buffer(1)]],
                            texture2d<float, access::read> depthTexture [[texture(0)]],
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
        uint2 size = u.depthSize.xy;
        uint2 texel = uint2((float(gx) + 0.5) / float(gw) * float(size.x), (float(gy) + 0.5) / float(gh) * float(size.y));
        texel = min(texel, size - uint2(1));
        sampled = depthTexture.read(texel).r;
        valid = isfinite(sampled) && sampled > minRange && sampled < maxRange;
        if (valid) {
            int spacing = max(1, int(float(size.x) / float(gw) + 0.5));
            int2 offsets[4] = { int2(spacing, 0), int2(-spacing, 0), int2(0, spacing), int2(0, -spacing) };
            float gap = 0.0;
            for (int k = 0; k < 4; k++) {
                int2 n = int2(texel) + offsets[k];
                if (n.x < 0 || n.y < 0 || n.x >= int(size.x) || n.y >= int(size.y)) continue;
                float nd = depthTexture.read(uint2(n)).r;
                if (isfinite(nd) && nd > minRange && nd < maxRange) gap = max(gap, nd - sampled);
            }
            float limit = 0.04 + 0.05 * sampled;
            newEdge = saturate((gap - limit) / limit);
            float px = float(texel.x) + 0.5;
            float py = float(texel.y) + 0.5;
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

float3 orbitPoint(float3 p, constant RenderUniforms &u) {
    float pivot = u.scene.x;
    float3 q = p - float3(0.0, 0.0, pivot);
    float cy = u.trig.x;
    float sy = u.trig.y;
    float cp = u.trig.z;
    float sp = u.trig.w;
    float3 r = float3(cy * q.x + sy * q.z, q.y, -sy * q.x + cy * q.z);
    r = float3(r.x, cp * r.y - sp * r.z, sp * r.y + cp * r.z);
    return r + float3(0.0, 0.0, pivot);
}

float3 depthColour(float sampled, constant RenderUniforms &u) {
    float t = saturate((sampled - u.params.x) / (u.params.y - u.params.x));
    float s = t * 3.0;
    if (s < 1.0) return mix(u.palette0.xyz, u.palette1.xyz, s);
    if (s < 2.0) return mix(u.palette1.xyz, u.palette2.xyz, s - 1.0);
    return mix(u.palette2.xyz, u.palette3.xyz, s - 2.0);
}

SpriteOut hiddenSprite() {
    SpriteOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    return out;
}

SpriteOut makeSprite(float3 world, float2 corner, float sizePoints, float3 colour, constant RenderUniforms &u) {
    float3 q = orbitPoint(world, u);
    if (q.z < 0.08) return hiddenSprite();
    float aspect = u.view.x / u.view.y;
    float sizePixels = clamp(sizePoints * u.view.w * pow(1.5 / q.z, 0.6), 1.2 * u.view.w, 14.0 * u.view.w);
    SpriteOut out;
    out.position = float4(q.x * u.view.z / aspect, -q.y * u.view.z, 0.5 * q.z, q.z);
    out.position.xy += corner * sizePixels * 2.0 / u.view.xy * q.z;
    out.corner = corner;
    out.colour = colour;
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
        alpha *= saturate((length(velocity) - 0.12) * 2.5) * 0.55;
    }
    if (alpha < 0.01) return hiddenSprite();

    position += 0.0012 * float3(sin(time * 1.7 + seed * 40.0), cos(time * 1.3 + seed * 23.0), sin(time * 2.1 + seed * 11.0));
    float twinkle = 0.78 + 0.22 * sin(time * (2.0 + seed * 3.0) + seed * 50.0);
    float spark = pow(max(0.0, sin(time * (0.7 + seed * 1.3) + seed * 91.0)), 40.0) * u.scene.z;
    float3 base = depthColour(p.state.z, u);
    float intensity = alpha * twinkle * (0.5 + 0.9 * edge);
    float3 colour = base * intensity + float3(1.0) * spark * alpha * 0.9;
    float size = u.scene.w * (1.0 + 0.7 * edge + 0.9 * spark);
    return makeSprite(position, corner, size, colour, u);
}

vertex SpriteOut outlineVertex(uint vertexID [[vertex_id]],
                               uint instanceID [[instance_id]],
                               const device float4 *points [[buffer(0)]],
                               constant RenderUniforms &u [[buffer(1)]]) {
    float4 point = points[instanceID];
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    float pulse = 0.75 + 0.25 * sin(u.scene.y * 2.4 + point.w * 25.0);
    float3 colour = mix(depthColour(point.z, u), float3(1.0), 0.55) * pulse * 1.15;
    return makeSprite(point.xyz, corner, u.scene.w * 1.9, colour, u);
}

fragment float4 spriteFragment(SpriteOut in [[stage_in]]) {
    float r2 = dot(in.corner, in.corner);
    if (r2 > 1.0) discard_fragment();
    float glow = exp(-r2 * 3.5);
    float core = exp(-r2 * 14.0);
    return float4(in.colour * (glow * 0.7 + core * 0.6), 1.0);
}
