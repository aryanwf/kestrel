#include <metal_stdlib>
using namespace metal;

struct ScanFrameParams {
    float4 intrinsics;
    float4 basis;
    float4 imageBasis;
    uint4 size;
    float4 range;
};

struct ScanVolumeParams {
    float4 origin;
    float4 fusion;
    uint4 dims;
};

struct ScanIcpParams {
    float4 intrinsics;
    uint4 size;
    float4 thresholds;
};

struct ScanFinalizeParams {
    float4 limits;
    uint4 flags;
};

struct ScanPoseState {
    float4x4 camToWorld;
    float4x4 worldToCam;
    float4x4 candidate;
    float4x4 modelWorldToCam;
    float4 status;
    float4 last;
};

struct ScanMaskParams {
    float4x4 cameraToVolume;
    float4 centre;
    float4 radii;
    float4 limits;
};

struct ScanDrawParams {
    float4 view;
    float4 trig;
    float4 pivot;
    float4 look;
    float4 tint;
    float4 range;
    float4 palette0;
    float4 palette1;
    float4 palette2;
    float4 palette3;
};

static inline float3 scanPoint(float4x4 m, float3 p) {
    return (m * float4(p, 1.0)).xyz;
}

static inline float3 scanDirection(float4x4 m, float3 p) {
    return (m * float4(p, 0.0)).xyz;
}

static inline float4x4 scanRigidInverse(float4x4 m) {
    float3x3 rotation = float3x3(m[0].xyz, m[1].xyz, m[2].xyz);
    float3x3 transposed = transpose(rotation);
    float3 translation = -(transposed * m[3].xyz);
    return float4x4(float4(transposed[0], 0.0), float4(transposed[1], 0.0), float4(transposed[2], 0.0),
                    float4(translation, 1.0));
}

static inline bool scanValidDepth(float d, float lowest, float highest) {
    return isfinite(d) && d > lowest && d < highest;
}

static inline float scanMasked(float depth, uint2 gid, constant ScanFrameParams &p,
                               constant ScanMaskParams &mask, const device ScanPoseState &state) {
    if (depth <= 0.0 || mask.centre.w < 0.5) return depth;
    if (mask.limits.x > 0.0 && depth > mask.limits.x) return 0.0;
    float x = (float(gid.x) + 0.5 - p.intrinsics.z) / p.intrinsics.x * depth;
    float y = (float(gid.y) + 0.5 - p.intrinsics.w) / p.intrinsics.y * depth;
    float3 camera = float3(p.basis.x * x + p.basis.y * y, p.basis.z * x + p.basis.w * y, depth);
    float4x4 transform = mask.limits.y > 0.5 ? state.camToWorld : mask.cameraToVolume;
    float3 offset = scanPoint(transform, camera) - mask.centre.xyz;
    if (mask.centre.w < 1.5) {
        float down = offset.y >= 0.0 ? mask.radii.y : mask.radii.w;
        float3 scaled = float3(offset.x / mask.radii.x, offset.y / down, offset.z / mask.radii.z);
        return dot(scaled, scaled) <= 1.0 ? depth : 0.0;
    }
    bool inside = abs(offset.x) <= mask.radii.x && abs(offset.y) <= mask.radii.y && abs(offset.z) <= mask.radii.z;
    return inside ? depth : 0.0;
}

kernel void scanBilateral(texture2d<float, access::read> raw [[texture(0)]],
                          texture2d<float, access::write> filtered [[texture(1)]],
                          constant ScanFrameParams &p [[buffer(0)]],
                          constant ScanMaskParams &mask [[buffer(1)]],
                          const device ScanPoseState &state [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) return;
    int width = int(p.size.x);
    int height = int(p.size.y);
    int2 centre = int2(gid);
    float lowest = p.range.x;
    float highest = p.range.y;
    float depth = raw.read(gid).r;

    if (!scanValidDepth(depth, lowest, highest)) {
        float sum = 0.0;
        float smallest = 1e9;
        float largest = 0.0;
        int count = 0;
        if (p.size.w != 0) {
            for (int dy = -2; dy <= 2; dy++) {
                for (int dx = -2; dx <= 2; dx++) {
                    int2 q = centre + int2(dx, dy);
                    if ((dx == 0 && dy == 0) || q.x < 0 || q.y < 0 || q.x >= width || q.y >= height) continue;
                    float d = raw.read(uint2(q)).r;
                    if (!scanValidDepth(d, lowest, highest)) continue;
                    sum += d;
                    smallest = min(smallest, d);
                    largest = max(largest, d);
                    count++;
                }
            }
        }
        float mean = count > 0 ? sum / float(count) : 0.0;
        bool fill = count >= 12 && (largest - smallest) < 0.02 + 0.03 * mean;
        float filled = fill ? scanMasked(mean, gid, p, mask, state) : 0.0;
        filtered.write(float4(filled, 0.0, 0.0, 0.0), gid);
        return;
    }

    float tolerance = 0.03 + 0.04 * depth;
    float sigmaRange = 0.006 + 0.01 * depth;
    float sum = 0.0;
    float weightSum = 0.0;
    bool edge = false;
    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            int2 q = centre + int2(dx, dy);
            if (q.x < 0 || q.y < 0 || q.x >= width || q.y >= height) continue;
            float d = raw.read(uint2(q)).r;
            if (!scanValidDepth(d, lowest, highest)) continue;
            float difference = d - depth;
            if (abs(dx) + abs(dy) == 1 && abs(difference) > 2.5 * tolerance) edge = true;
            float spatial = exp(-float(dx * dx + dy * dy) * 0.25);
            float rangeWeight = exp(-(difference * difference) / (2.0 * sigmaRange * sigmaRange));
            sum += d * spatial * rangeWeight;
            weightSum += spatial * rangeWeight;
        }
    }
    float result = (!edge && weightSum > 0.0) ? sum / weightSum : 0.0;
    filtered.write(float4(scanMasked(result, gid, p, mask, state), 0.0, 0.0, 0.0), gid);
}

kernel void scanDownsampleDepth(texture2d<float, access::read> source [[texture(0)]],
                                texture2d<float, access::write> target [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= target.get_width() || gid.y >= target.get_height()) return;
    uint2 limit = uint2(source.get_width() - 1, source.get_height() - 1);
    float values[4];
    for (uint i = 0; i < 4; i++) {
        uint2 q = min(gid * 2 + uint2(i & 1, i >> 1), limit);
        values[i] = source.read(q).r;
    }
    float reference = 0.0;
    for (uint i = 0; i < 4; i++) {
        if (values[i] > 0.0) {
            reference = values[i];
            break;
        }
    }
    float sum = 0.0;
    float count = 0.0;
    float tolerance = 0.03 + 0.04 * reference;
    for (uint i = 0; i < 4; i++) {
        if (values[i] > 0.0 && abs(values[i] - reference) < tolerance) {
            sum += values[i];
            count += 1.0;
        }
    }
    target.write(float4(count > 0.0 ? sum / count : 0.0, 0.0, 0.0, 0.0), gid);
}

kernel void scanVertexMap(texture2d<float, access::read> depth [[texture(0)]],
                          texture2d<float, access::write> vertices [[texture(1)]],
                          constant ScanFrameParams &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) return;
    float d = depth.read(gid).r;
    if (d <= 0.0) {
        vertices.write(float4(0.0), gid);
        return;
    }
    float x = (float(gid.x) + 0.5 - p.intrinsics.z) / p.intrinsics.x * d;
    float y = (float(gid.y) + 0.5 - p.intrinsics.w) / p.intrinsics.y * d;
    vertices.write(float4(p.basis.x * x + p.basis.y * y, p.basis.z * x + p.basis.w * y, d, 1.0), gid);
}

kernel void scanNormalMap(texture2d<float, access::read> vertices [[texture(0)]],
                          texture2d<float, access::write> normals [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint width = vertices.get_width();
    uint height = vertices.get_height();
    if (gid.x >= width || gid.y >= height) return;
    float4 centre = vertices.read(gid);
    if (centre.w < 0.5 || gid.x == 0 || gid.y == 0 || gid.x + 1 >= width || gid.y + 1 >= height) {
        normals.write(float4(0.0), gid);
        return;
    }
    float4 left = vertices.read(uint2(gid.x - 1, gid.y));
    float4 right = vertices.read(uint2(gid.x + 1, gid.y));
    float4 above = vertices.read(uint2(gid.x, gid.y - 1));
    float4 below = vertices.read(uint2(gid.x, gid.y + 1));
    float limit = 0.03 + 0.05 * centre.z;
    if (left.w < 0.5 || right.w < 0.5 || above.w < 0.5 || below.w < 0.5
        || abs(right.z - left.z) > limit || abs(below.z - above.z) > limit) {
        normals.write(float4(0.0), gid);
        return;
    }
    float3 n = cross(right.xyz - left.xyz, below.xyz - above.xyz);
    float length2 = dot(n, n);
    if (length2 < 1e-14) {
        normals.write(float4(0.0), gid);
        return;
    }
    n *= rsqrt(length2);
    if (dot(n, centre.xyz) > 0.0) n = -n;
    normals.write(float4(n, 1.0), gid);
}

kernel void scanIcpInit(device ScanPoseState &state [[buffer(0)]],
                        constant float4x4 &guess [[buffer(1)]],
                        uint tid [[thread_position_in_grid]]) {
    if (tid != 0) return;
    state.candidate = state.camToWorld * guess;
}

kernel void scanPoseSeed(device ScanPoseState &state [[buffer(0)]],
                         constant float4x4 &seed [[buffer(1)]],
                         uint tid [[thread_position_in_grid]]) {
    if (tid != 0) return;
    state.candidate = seed;
    state.last.w = 0.0;
}

kernel void scanIcpReduce(texture2d<float, access::read> liveVertices [[texture(0)]],
                          texture2d<float, access::read> liveNormals [[texture(1)]],
                          texture2d<float, access::read> modelVertices [[texture(2)]],
                          texture2d<float, access::read> modelNormals [[texture(3)]],
                          const device ScanPoseState &state [[buffer(0)]],
                          constant ScanIcpParams &p [[buffer(1)]],
                          device float *partials [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]],
                          uint2 group [[threadgroup_position_in_grid]],
                          uint2 groups [[threadgroups_per_grid]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint simdIndex [[simdgroup_index_in_threadgroup]],
                          uint simdCount [[simdgroups_per_threadgroup]],
                          uint tindex [[thread_index_in_threadgroup]]) {
    float terms[32];
    for (uint k = 0; k < 32; k++) terms[k] = 0.0;

    if (gid.x < p.size.x && gid.y < p.size.y) {
        float4 live = liveVertices.read(gid);
        float4 normal = liveNormals.read(gid);
        if (live.w > 0.5 && normal.w > 0.5) {
            terms[29] = 1.0;
            float3 point = scanPoint(state.candidate, live.xyz);
            float3 liveNormal = scanDirection(state.candidate, normal.xyz);
            float3 local = scanPoint(state.modelWorldToCam, point);
            if (local.z > 0.05) {
                float u = local.x * p.intrinsics.x / local.z + p.intrinsics.z;
                float v = local.y * p.intrinsics.y / local.z + p.intrinsics.w;
                int ix = int(floor(u));
                int iy = int(floor(v));
                if (ix >= 0 && iy >= 0 && ix < int(p.size.x) && iy < int(p.size.y)) {
                    float4 target = modelVertices.read(uint2(ix, iy));
                    float4 targetNormal = modelNormals.read(uint2(ix, iy));
                    if (target.w > 0.5 && targetNormal.w > 0.0) {
                        float3 offset = point - target.xyz;
                        if (length(offset) < p.thresholds.x && dot(liveNormal, targetNormal.xyz) > p.thresholds.y) {
                            float residual = dot(targetNormal.xyz, offset);
                            float3 moment = cross(point, targetNormal.xyz);
                            float jacobian[6] = {moment.x, moment.y, moment.z,
                                                 targetNormal.x, targetNormal.y, targetNormal.z};
                            uint index = 0;
                            for (uint i = 0; i < 6; i++) {
                                for (uint j = i; j < 6; j++) {
                                    terms[index] = jacobian[i] * jacobian[j];
                                    index++;
                                }
                            }
                            for (uint i = 0; i < 6; i++) terms[21 + i] = jacobian[i] * residual;
                            terms[27] = residual * residual;
                            terms[28] = 1.0;
                        }
                    }
                }
            }
        }
    }

    threadgroup float reduction[32 * 32];
    for (uint k = 0; k < 30; k++) {
        float total = simd_sum(terms[k]);
        if (lane == 0) reduction[simdIndex * 32 + k] = total;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tindex < 30) {
        float total = 0.0;
        for (uint s = 0; s < simdCount; s++) total += reduction[s * 32 + tindex];
        partials[(group.y * groups.x + group.x) * 32 + tindex] = total;
    }
}

static inline float3 scanRotate(float3 v, float3 axis, float c, float s) {
    return v * c + cross(axis, v) * s + axis * dot(axis, v) * (1.0 - c);
}

kernel void scanIcpSolve(const device float *partials [[buffer(0)]],
                         device ScanPoseState &state [[buffer(1)]],
                         constant uint &groupCount [[buffer(2)]],
                         uint tid [[thread_index_in_threadgroup]]) {
    threadgroup float accumulated[32];
    float total = 0.0;
    if (tid < 30) {
        for (uint g = 0; g < groupCount; g++) total += partials[g * 32 + tid];
    }
    accumulated[tid] = total;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid != 0) return;

    float count = accumulated[28];
    state.last.x = count;
    state.last.y = count > 0.0 ? sqrt(accumulated[27] / count) : 1.0;
    state.last.w = accumulated[29] > 0.0 ? count / accumulated[29] : 0.0;
    if (count < 12.0) return;

    float a[6][6];
    float b[6];
    uint index = 0;
    for (uint i = 0; i < 6; i++) {
        for (uint j = i; j < 6; j++) {
            a[i][j] = accumulated[index];
            a[j][i] = accumulated[index];
            index++;
        }
        b[i] = -accumulated[21 + i];
    }
    for (uint i = 0; i < 6; i++) a[i][i] += 1e-7 + 1e-6 * a[i][i];

    float l[6][6];
    for (uint i = 0; i < 6; i++) {
        for (uint j = 0; j < 6; j++) l[i][j] = 0.0;
    }
    for (uint i = 0; i < 6; i++) {
        for (uint j = 0; j <= i; j++) {
            float sum = a[i][j];
            for (uint k = 0; k < j; k++) sum -= l[i][k] * l[j][k];
            if (i == j) {
                if (sum <= 1e-12) return;
                l[i][i] = sqrt(sum);
            } else {
                l[i][j] = sum / l[j][j];
            }
        }
    }
    float y[6];
    for (uint i = 0; i < 6; i++) {
        float sum = b[i];
        for (uint k = 0; k < i; k++) sum -= l[i][k] * y[k];
        y[i] = sum / l[i][i];
    }
    float x[6];
    for (int i = 5; i >= 0; i--) {
        float sum = y[i];
        for (int k = i + 1; k < 6; k++) sum -= l[k][i] * x[k];
        x[i] = sum / l[i][i];
    }

    float3 omega = float3(x[0], x[1], x[2]);
    float3 translation = float3(x[3], x[4], x[5]);
    float angle = length(omega);
    if (!isfinite(angle) || !isfinite(translation.x) || angle > 0.6 || length(translation) > 0.3) return;
    float3 axis = angle > 1e-9 ? omega / angle : float3(1.0, 0.0, 0.0);
    float c = cos(angle);
    float s = sin(angle);
    float3x3 delta = float3x3(scanRotate(float3(1.0, 0.0, 0.0), axis, c, s),
                              scanRotate(float3(0.0, 1.0, 0.0), axis, c, s),
                              scanRotate(float3(0.0, 0.0, 1.0), axis, c, s));
    float4x4 candidate = state.candidate;
    float3x3 rotation = float3x3(candidate[0].xyz, candidate[1].xyz, candidate[2].xyz);
    float3x3 combined = delta * rotation;
    float3 moved = delta * candidate[3].xyz + translation;
    state.candidate = float4x4(float4(combined[0], 0.0), float4(combined[1], 0.0), float4(combined[2], 0.0),
                               float4(moved, 1.0));
}

static inline float scanAngleBetween(float4x4 a, float4x4 b) {
    float trace = dot(a[0].xyz, b[0].xyz) + dot(a[1].xyz, b[1].xyz) + dot(a[2].xyz, b[2].xyz);
    return acos(clamp((trace - 1.0) * 0.5, -1.0, 1.0));
}

kernel void scanIcpFinalize(device ScanPoseState &state [[buffer(0)]],
                            constant ScanFinalizeParams &p [[buffer(1)]],
                            constant float4x4 &seed [[buffer(2)]],
                            uint tid [[thread_position_in_grid]]) {
    if (tid != 0) return;
    float4x4 candidate = state.candidate;
    float3 xAxis = normalize(candidate[0].xyz);
    float3 zAxis = normalize(cross(xAxis, candidate[1].xyz));
    float3 yAxis = cross(zAxis, xAxis);
    float4x4 next = float4x4(float4(xAxis, 0.0), float4(yAxis, 0.0), float4(zAxis, 0.0), float4(candidate[3].xyz, 1.0));
    float4x4 current = state.camToWorld;
    float travelled = length(next[3].xyz - current[3].xyz);
    float turned = scanAngleBetween(current, next);
    bool accepted = p.flags.x != 0
        || (state.last.x >= p.limits.x && state.last.y < p.limits.y && travelled < p.limits.z && turned < p.limits.w);
    if (p.flags.y != 0) {
        bool refined = p.flags.x == 0 && state.last.x >= p.limits.x && state.last.y < p.limits.y
            && length(next[3].xyz - seed[3].xyz) < 0.03 && scanAngleBetween(seed, next) < 0.12;
        if (!refined) next = seed;
        accepted = true;
    }
    state.last.z += 1.0;
    if (accepted) {
        state.camToWorld = next;
        state.worldToCam = scanRigidInverse(next);
        state.modelWorldToCam = state.worldToCam;
        state.status.x = 1.0;
        state.status.w = 0.0;
    } else {
        state.status.x = 0.0;
        state.status.w += 1.0;
    }
    state.status.y = state.last.y;
    state.status.z = state.last.x;
}

kernel void scanIntegrate(texture2d<float, access::read> depth [[texture(0)]],
                          texture2d<float, access::sample> colour [[texture(1)]],
                          device half2 *volume [[buffer(0)]],
                          device uchar4 *voxelColours [[buffer(1)]],
                          const device ScanPoseState &state [[buffer(2)]],
                          constant ScanFrameParams &f [[buffer(3)]],
                          constant ScanVolumeParams &v [[buffer(4)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint n = v.dims.x;
    if (gid.x >= n || gid.y >= n || state.status.x < 0.5) return;
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float voxel = v.origin.w;
    float truncation = v.fusion.x;
    float4x4 toCamera = state.worldToCam;
    float3 base = v.origin.xyz + (float3(float(gid.x), float(gid.y), 0.0) + 0.5) * voxel;
    float3 cameraBase = scanPoint(toCamera, base);
    float3 cameraStep = toCamera[2].xyz * voxel;
    float2 size = float2(float(f.size.x), float(f.size.y));

    for (uint z = 0; z < n; z++) {
        float3 camera = cameraBase + cameraStep * float(z);
        if (camera.z <= f.range.x) continue;
        float rx = f.basis.x * camera.x + f.basis.z * camera.y;
        float ry = f.basis.y * camera.x + f.basis.w * camera.y;
        float px = rx * f.intrinsics.x / camera.z + f.intrinsics.z;
        float py = ry * f.intrinsics.y / camera.z + f.intrinsics.w;
        int ix = int(floor(px));
        int iy = int(floor(py));
        if (ix < 0 || iy < 0 || ix >= int(f.size.x) || iy >= int(f.size.y)) continue;
        float measured = depth.read(uint2(ix, iy)).r;
        if (measured <= 0.0) continue;
        float signedDistance = (measured - camera.z) * length(float3(rx, ry, camera.z)) / camera.z;
        if (signedDistance < -truncation) continue;
        float t = min(1.0, signedDistance / truncation);
        uint index = (z * n + gid.y) * n + gid.x;
        half2 old = volume[index];
        float weight = float(old.y);
        float blended = (float(old.x) * weight + t) / (weight + 1.0);
        volume[index] = half2(half(blended), half(min(weight + 1.0, v.fusion.y)));
        if (f.size.z != 0 && abs(signedDistance) < truncation * 0.6) {
            float2 centred = float2(px, py) / size - 0.5;
            float2 uv = float2(f.imageBasis.x * centred.x + f.imageBasis.y * centred.y,
                               f.imageBasis.z * centred.x + f.imageBasis.w * centred.y) + 0.5;
            float3 sampled = colour.sample(linear, uv).rgb;
            float3 previous = float3(voxelColours[index].rgb) / 255.0;
            float colourWeight = min(weight, v.fusion.z);
            float3 mixed = (previous * colourWeight + sampled) / (colourWeight + 1.0);
            voxelColours[index] = uchar4(uchar3(clamp(mixed, 0.0, 1.0) * 255.0 + 0.5), 255);
        }
    }
}

struct ScanSample {
    float value;
    float weight;
};

static inline ScanSample scanSampleVolume(const device half2 *volume, float3 position, constant ScanVolumeParams &v) {
    float3 grid = (position - v.origin.xyz) / v.origin.w - 0.5;
    int n = int(v.dims.x);
    int3 base = int3(floor(grid));
    float3 fraction = grid - float3(base);
    float value = 0.0;
    float weight = 0.0;
    for (int k = 0; k < 8; k++) {
        int3 corner = base + int3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        float wx = (k & 1) != 0 ? fraction.x : 1.0 - fraction.x;
        float wy = ((k >> 1) & 1) != 0 ? fraction.y : 1.0 - fraction.y;
        float wz = ((k >> 2) & 1) != 0 ? fraction.z : 1.0 - fraction.z;
        float blend = wx * wy * wz;
        float t = 1.0;
        float w = 0.0;
        if (all(corner >= 0) && all(corner < n)) {
            half2 stored = volume[(uint(corner.z) * uint(n) + uint(corner.y)) * uint(n) + uint(corner.x)];
            w = float(stored.y);
            if (w > 0.0) t = float(stored.x);
        }
        value += blend * t;
        weight += blend * w;
    }
    ScanSample result;
    result.value = value;
    result.weight = weight;
    return result;
}

kernel void scanRaycast(texture2d<float, access::write> vertices [[texture(0)]],
                        texture2d<float, access::write> normals [[texture(1)]],
                        texture2d<float, access::write> colours [[texture(2)]],
                        const device half2 *volume [[buffer(0)]],
                        const device uchar4 *voxelColours [[buffer(1)]],
                        const device ScanPoseState &state [[buffer(2)]],
                        constant ScanFrameParams &f [[buffer(3)]],
                        constant ScanVolumeParams &v [[buffer(4)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= f.size.x || gid.y >= f.size.y) return;
    float4 none = float4(0.0);
    float x = (float(gid.x) + 0.5 - f.intrinsics.z) / f.intrinsics.x;
    float y = (float(gid.y) + 0.5 - f.intrinsics.w) / f.intrinsics.y;
    float3 local = float3(f.basis.x * x + f.basis.y * y, f.basis.z * x + f.basis.w * y, 1.0);
    float3 direction = normalize(scanDirection(state.camToWorld, local));
    float3 origin = state.camToWorld[3].xyz;
    float voxel = v.origin.w;
    float extent = voxel * float(v.dims.x);
    float3 low = v.origin.xyz;
    float3 high = low + extent;
    float3 safe = select(direction, float3(1e-6), abs(direction) < 1e-6);
    float3 t0 = (low - origin) / safe;
    float3 t1 = (high - origin) / safe;
    float tNear = max(max(min(t0.x, t1.x), min(t0.y, t1.y)), max(min(t0.z, t1.z), f.range.x));
    float tFar = min(min(max(t0.x, t1.x), max(t0.y, t1.y)), min(max(t0.z, t1.z), f.range.y));
    if (tNear >= tFar) {
        vertices.write(none, gid);
        normals.write(none, gid);
        colours.write(none, gid);
        return;
    }

    float truncation = v.fusion.x;
    float t = tNear;
    float previousValue = 1.0;
    float previousT = t;
    bool hit = false;
    float hitT = 0.0;
    for (int i = 0; i < 640 && t < tFar; i++) {
        ScanSample s = scanSampleVolume(volume, origin + direction * t, v);
        if (i > 0 && s.weight > 0.0 && s.value <= 0.0 && previousValue > 0.0) {
            hitT = previousT + (t - previousT) * (previousValue / (previousValue - s.value));
            hit = true;
            break;
        }
        previousValue = s.value;
        previousT = t;
        float openness = s.weight > 0.0 ? max(s.value, 0.0) : 1.0;
        t += max(voxel, truncation * 0.8 * openness);
    }
    if (!hit) {
        vertices.write(none, gid);
        normals.write(none, gid);
        colours.write(none, gid);
        return;
    }

    float3 position = origin + direction * hitT;
    float3 gradient = float3(
        scanSampleVolume(volume, position + float3(voxel, 0.0, 0.0), v).value - scanSampleVolume(volume, position - float3(voxel, 0.0, 0.0), v).value,
        scanSampleVolume(volume, position + float3(0.0, voxel, 0.0), v).value - scanSampleVolume(volume, position - float3(0.0, voxel, 0.0), v).value,
        scanSampleVolume(volume, position + float3(0.0, 0.0, voxel), v).value - scanSampleVolume(volume, position - float3(0.0, 0.0, voxel), v).value);
    float gradientLength = length(gradient);
    if (gradientLength < 1e-6) {
        vertices.write(none, gid);
        normals.write(none, gid);
        colours.write(none, gid);
        return;
    }
    float weight = scanSampleVolume(volume, position, v).weight;
    int3 cell = clamp(int3(floor((position - low) / voxel)), int3(0), int3(int(v.dims.x) - 1));
    uchar4 stored = voxelColours[(uint(cell.z) * v.dims.x + uint(cell.y)) * v.dims.x + uint(cell.x)];
    vertices.write(float4(position, 1.0), gid);
    normals.write(float4(gradient / gradientLength, min(1.0, weight / 24.0)), gid);
    colours.write(float4(float3(stored.rgb) / 255.0, 1.0), gid);
}

kernel void scanDownsampleModel(texture2d<float, access::read> sourceVertices [[texture(0)]],
                                texture2d<float, access::read> sourceNormals [[texture(1)]],
                                texture2d<float, access::write> targetVertices [[texture(2)]],
                                texture2d<float, access::write> targetNormals [[texture(3)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= targetVertices.get_width() || gid.y >= targetVertices.get_height()) return;
    uint2 source = min(gid * 2, uint2(sourceVertices.get_width() - 1, sourceVertices.get_height() - 1));
    targetVertices.write(sourceVertices.read(source), gid);
    targetNormals.write(sourceNormals.read(source), gid);
}

kernel void scanDownsampleVolume(const device half2 *source [[buffer(0)]],
                                 const device uchar4 *sourceColours [[buffer(1)]],
                                 device half2 *target [[buffer(2)]],
                                 device uchar4 *targetColours [[buffer(3)]],
                                 constant uint &sourceSize [[buffer(4)]],
                                 uint3 gid [[thread_position_in_grid]]) {
    uint n = sourceSize / 2;
    if (gid.x >= n || gid.y >= n || gid.z >= n) return;
    float total = 0.0;
    float value = 0.0;
    float colourTotal = 0.0;
    float3 colour = float3(0.0);
    for (uint k = 0; k < 8; k++) {
        uint3 child = gid * 2 + uint3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        uint index = (child.z * sourceSize + child.y) * sourceSize + child.x;
        half2 stored = source[index];
        float w = float(stored.y);
        total += w;
        value += float(stored.x) * w;
        uchar4 c = sourceColours[index];
        if (c.a != 0) {
            colour += float3(c.rgb) * w;
            colourTotal += w;
        }
    }
    uint index = (gid.z * n + gid.y) * n + gid.x;
    target[index] = total > 0.0 ? half2(half(value / total), half(total / 8.0)) : half2(0.0h, 0.0h);
    targetColours[index] = colourTotal > 0.0 ? uchar4(uchar3(colour / colourTotal + 0.5), 255) : uchar4(0, 0, 0, 0);
}

kernel void scanMeshVertices(const device half2 *volume [[buffer(0)]],
                             const device uchar4 *voxelColours [[buffer(1)]],
                             device uint *cellIndex [[buffer(2)]],
                             device float *positions [[buffer(3)]],
                             device float *normals [[buffer(4)]],
                             device uchar4 *colours [[buffer(5)]],
                             device atomic_uint *counters [[buffer(6)]],
                             constant ScanVolumeParams &v [[buffer(7)]],
                             constant uint &capacity [[buffer(8)]],
                             uint3 gid [[thread_position_in_grid]]) {
    uint n = v.dims.x;
    if (gid.x + 1 >= n || gid.y + 1 >= n || gid.z + 1 >= n) return;
    float values[8];
    float weights[8];
    uint indices[8];
    uint mask = 0;
    for (uint k = 0; k < 8; k++) {
        uint3 corner = gid + uint3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        uint index = (corner.z * n + corner.y) * n + corner.x;
        half2 stored = volume[index];
        if (stored.y <= 0.0h) return;
        indices[k] = index;
        values[k] = float(stored.x);
        weights[k] = float(stored.y);
        if (values[k] < 0.0) mask |= 1u << k;
    }
    if (mask == 0 || mask == 255) return;

    const uint edges[12][2] = {{0, 1}, {2, 3}, {4, 5}, {6, 7}, {0, 2}, {1, 3}, {4, 6}, {5, 7}, {0, 4}, {1, 5}, {2, 6}, {3, 7}};
    float3 sum = float3(0.0);
    float crossings = 0.0;
    for (uint e = 0; e < 12; e++) {
        uint a = edges[e][0];
        uint b = edges[e][1];
        if ((values[a] < 0.0) == (values[b] < 0.0)) continue;
        float t = values[a] / (values[a] - values[b]);
        float3 pa = float3(float(a & 1), float((a >> 1) & 1), float((a >> 2) & 1));
        float3 pb = float3(float(b & 1), float((b >> 1) & 1), float((b >> 2) & 1));
        sum += mix(pa, pb, t);
        crossings += 1.0;
    }
    float3 local = sum / crossings;
    float3 position = v.origin.xyz + (float3(gid) + local + 0.5) * v.origin.w;

    float3 gradient = float3(0.0);
    float3 colour = float3(0.0);
    float colourWeight = 0.0;
    for (uint k = 0; k < 8; k++) {
        float sx = (k & 1) != 0 ? 1.0 : -1.0;
        float sy = ((k >> 1) & 1) != 0 ? 1.0 : -1.0;
        float sz = ((k >> 2) & 1) != 0 ? 1.0 : -1.0;
        gradient += float3(sx, sy, sz) * values[k];
        uchar4 stored = voxelColours[indices[k]];
        float w = stored.a != 0 ? max(0.0, 1.0 - abs(values[k])) + 0.02 : 0.0;
        colour += float3(stored.rgb) * w;
        colourWeight += w;
    }
    float gradientLength = length(gradient);
    float3 normal = gradientLength > 1e-6 ? gradient / gradientLength : float3(0.0, 0.0, -1.0);
    uchar3 packed = colourWeight > 0.0 ? uchar3(colour / colourWeight + 0.5) : uchar3(160, 160, 160);

    uint slot = atomic_fetch_add_explicit(&counters[0], 1u, memory_order_relaxed);
    if (slot >= capacity) return;
    positions[slot * 3] = position.x;
    positions[slot * 3 + 1] = position.y;
    positions[slot * 3 + 2] = position.z;
    normals[slot * 3] = normal.x;
    normals[slot * 3 + 1] = normal.y;
    normals[slot * 3 + 2] = normal.z;
    colours[slot] = uchar4(packed, 255);
    cellIndex[(gid.z * n + gid.y) * n + gid.x] = slot + 1;
}

static inline float3 scanLoad(const device float *buffer, uint slot) {
    return float3(buffer[slot * 3], buffer[slot * 3 + 1], buffer[slot * 3 + 2]);
}

kernel void scanMeshQuads(const device half2 *volume [[buffer(0)]],
                          const device uint *cellIndex [[buffer(1)]],
                          const device float *positions [[buffer(2)]],
                          const device float *normals [[buffer(3)]],
                          device uint *triangles [[buffer(4)]],
                          device atomic_uint *counters [[buffer(5)]],
                          constant ScanVolumeParams &v [[buffer(6)]],
                          constant uint &capacity [[buffer(7)]],
                          uint3 gid [[thread_position_in_grid]]) {
    uint n = v.dims.x;
    if (gid.x >= n || gid.y >= n || gid.z >= n) return;
    uint index = (gid.z * n + gid.y) * n + gid.x;
    half2 here = volume[index];
    if (here.y <= 0.0h) return;
    for (uint axis = 0; axis < 3; axis++) {
        uint3 next = gid;
        next[axis] += 1;
        if (next[axis] >= n) continue;
        if (gid[(axis + 1) % 3] == 0 || gid[(axis + 2) % 3] == 0) continue;
        half2 there = volume[(next.z * n + next.y) * n + next.x];
        if (there.y <= 0.0h || (here.x < 0.0h) == (there.x < 0.0h)) continue;

        uint a1 = (axis + 1) % 3;
        uint a2 = (axis + 2) % 3;
        uint slots[4];
        bool complete = true;
        for (uint k = 0; k < 4; k++) {
            uint3 cell = gid;
            uint o1 = (k == 1 || k == 2) ? 0u : 1u;
            uint o2 = (k >= 2) ? 0u : 1u;
            cell[a1] -= o1;
            cell[a2] -= o2;
            uint stored = cellIndex[(cell.z * n + cell.y) * n + cell.x];
            if (stored == 0) {
                complete = false;
                break;
            }
            slots[k] = stored - 1;
        }
        if (!complete) continue;

        uint base = atomic_fetch_add_explicit(&counters[1], 2u, memory_order_relaxed);
        if (base + 2 > capacity) continue;
        uint order[6] = {0, 1, 2, 0, 2, 3};
        for (uint t = 0; t < 2; t++) {
            uint i0 = slots[order[t * 3]];
            uint i1 = slots[order[t * 3 + 1]];
            uint i2 = slots[order[t * 3 + 2]];
            float3 p0 = scanLoad(positions, i0);
            float3 p1 = scanLoad(positions, i1);
            float3 p2 = scanLoad(positions, i2);
            float3 averaged = scanLoad(normals, i0) + scanLoad(normals, i1) + scanLoad(normals, i2);
            if (dot(cross(p1 - p0, p2 - p0), averaged) < 0.0) {
                uint swap = i1;
                i1 = i2;
                i2 = swap;
            }
            triangles[(base + t) * 3] = i0;
            triangles[(base + t) * 3 + 1] = i1;
            triangles[(base + t) * 3 + 2] = i2;
        }
    }
}

struct ScanDotOut {
    float4 position [[position]];
    float2 corner;
    float3 colour;
    float alpha;
};

static inline ScanDotOut scanHiddenDot() {
    ScanDotOut out;
    out.position = float4(2.0, 2.0, 2.0, 1.0);
    out.corner = float2(2.0);
    out.colour = float3(0.0);
    out.alpha = 0.0;
    return out;
}

vertex ScanDotOut scanDotVertex(uint vertexID [[vertex_id]],
                                uint instanceID [[instance_id]],
                                texture2d<float, access::read> vertices [[texture(0)]],
                                texture2d<float, access::read> normals [[texture(1)]],
                                texture2d<float, access::read> colours [[texture(2)]],
                                const device ScanPoseState &state [[buffer(0)]],
                                constant ScanDrawParams &u [[buffer(1)]]) {
    uint width = vertices.get_width();
    uint2 pixel = uint2(instanceID % width, instanceID / width);
    float4 entry = vertices.read(pixel);
    if (entry.w < 0.5) return scanHiddenDot();
    float4 normal = normals.read(pixel);
    float3 camera = scanPoint(state.worldToCam, entry.xyz);
    float3 cameraNormal = scanDirection(state.worldToCam, normal.xyz);
    camera.x = u.look.x > 0.5 ? -camera.x : camera.x;
    cameraNormal.x = u.look.x > 0.5 ? -cameraNormal.x : cameraNormal.x;

    float3 q = camera - float3(0.0, 0.0, u.pivot.x);
    float cy = u.trig.x;
    float sy = u.trig.y;
    float cp = u.trig.z;
    float sp = u.trig.w;
    float3 r = float3(cy * q.x + sy * q.z, q.y, -sy * q.x + cy * q.z);
    r = float3(r.x, cp * r.y - sp * r.z, sp * r.y + cp * r.z);
    q = r + float3(0.0, 0.0, u.pivot.x);
    if (q.z < 0.08) return scanHiddenDot();

    float facing = max(0.0, dot(cameraNormal, -normalize(camera)));
    float light = 0.3 + 0.7 * facing;
    float confidence = mix(0.45, 1.0, normal.w);
    float3 real = colours.read(pixel).rgb;
    float3 base = mix(u.tint.rgb, real, u.look.y);
    if (u.tint.w > 0.5) {
        float t = saturate((camera.z - u.range.x) / (u.range.y - u.range.x));
        float s = t * t * (3.0 - 2.0 * t) * 3.0;
        float3 stop = s < 1.0 ? mix(u.palette0.xyz, u.palette1.xyz, s)
            : (s < 2.0 ? mix(u.palette1.xyz, u.palette2.xyz, s - 1.0) : mix(u.palette2.xyz, u.palette3.xyz, s - 2.0));
        base = stop * 0.92;
    }
    float3 colour = min(base * light * confidence + float3(0.12) * normal.w * normal.w, float3(1.0));

    float radius = u.look.z * u.view.w * 0.5;
    float aspect = u.view.x / u.view.y;
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    ScanDotOut out;
    out.position = float4(q.x * u.view.z / aspect, -q.y * u.view.z, q.z * q.z * 0.1 - 0.004, q.z);
    out.position.xy += corner * radius * 2.0 / u.view.xy * q.z;
    out.corner = corner;
    out.colour = colour;
    out.alpha = 1.0;
    return out;
}

fragment float4 scanDotFragment(ScanDotOut in [[stage_in]]) {
    float r = length(in.corner);
    if (r > 1.0) discard_fragment();
    return float4(in.colour, in.alpha * (1.0 - smoothstep(0.7, 1.0, r)));
}
