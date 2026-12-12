#include <metal_stdlib>
using namespace metal;

struct ScanTextureView {
    float4x4 worldToCam;
    float4 intrinsics;
    float4 basis;
    float4 imageBasis;
    float4 sizes;
    float4 position;
    float4 raster;
};

struct ScanTextureChart {
    float4 rect;
    float4 photo;
    float4 fill;
};

static inline bool scanTextureProject(constant ScanTextureView &view, float3 point, thread float2 &uv, thread float &depth) {
    float3 camera = (view.worldToCam * float4(point, 1.0)).xyz;
    if (camera.z < 0.05) return false;
    float rx = view.basis.x * camera.x + view.basis.z * camera.y;
    float ry = view.basis.y * camera.x + view.basis.w * camera.y;
    float px = rx * view.intrinsics.x / camera.z + view.intrinsics.z;
    float py = ry * view.intrinsics.y / camera.z + view.intrinsics.w;
    float2 centred = float2(px / view.sizes.x, py / view.sizes.y) - 0.5;
    uv = float2(view.imageBasis.x * centred.x + view.imageBasis.y * centred.y,
                view.imageBasis.z * centred.x + view.imageBasis.w * centred.y) + 0.5;
    depth = camera.z;
    return true;
}

kernel void scanTextureRaster(const device packed_float3 *positions [[buffer(0)]],
                              const device uint *indices [[buffer(1)]],
                              device atomic_uint *depthMap [[buffer(2)]],
                              constant ScanTextureView &view [[buffer(3)]],
                              constant uint &triangleCount [[buffer(4)]],
                              uint tid [[thread_position_in_grid]]) {
    if (tid >= triangleCount) return;
    float2 size = view.raster.xy;
    float2 corners[3];
    float depths[3];
    for (uint k = 0; k < 3; k++) {
        float2 uv;
        float depth;
        if (!scanTextureProject(view, float3(positions[indices[tid * 3 + k]]), uv, depth)) return;
        corners[k] = uv * size;
        depths[k] = depth;
    }
    float2 low = min(min(corners[0], corners[1]), corners[2]);
    float2 high = max(max(corners[0], corners[1]), corners[2]);
    int2 start = int2(max(floor(low), float2(0.0)));
    int2 end = int2(min(ceil(high), size - float2(1.0)));
    if (end.x < start.x || end.y < start.y) return;
    if ((end.x - start.x + 1) * (end.y - start.y + 1) > 40000) return;
    float2 e1 = corners[1] - corners[0];
    float2 e2 = corners[2] - corners[0];
    float area = e1.x * e2.y - e1.y * e2.x;
    if (abs(area) < 1e-8) return;
    uint width = uint(size.x);
    for (int y = start.y; y <= end.y; y++) {
        for (int x = start.x; x <= end.x; x++) {
            float2 q = float2(float(x) + 0.5, float(y) + 0.5) - corners[0];
            float b1 = (q.x * e2.y - q.y * e2.x) / area;
            float b2 = (e1.x * q.y - e1.y * q.x) / area;
            float b0 = 1.0 - b1 - b2;
            if (b0 < -0.0001 || b1 < -0.0001 || b2 < -0.0001) continue;
            float depth = b0 * depths[0] + b1 * depths[1] + b2 * depths[2];
            atomic_fetch_min_explicit(&depthMap[uint(y) * width + uint(x)], as_type<uint>(depth), memory_order_relaxed);
        }
    }
}

kernel void scanTextureScore(const device packed_float3 *positions [[buffer(0)]],
                             const device packed_float3 *normals [[buffer(1)]],
                             const device uint *indices [[buffer(2)]],
                             const device uint *depthMap [[buffer(3)]],
                             device float *scores [[buffer(4)]],
                             constant ScanTextureView &view [[buffer(5)]],
                             constant uint3 &layout [[buffer(6)]],
                             uint tid [[thread_position_in_grid]]) {
    if (tid >= layout.x) return;
    uint i0 = indices[tid * 3];
    uint i1 = indices[tid * 3 + 1];
    uint i2 = indices[tid * 3 + 2];
    float3 a = float3(positions[i0]);
    float3 b = float3(positions[i1]);
    float3 c = float3(positions[i2]);
    float3 centroid = (a + b + c) / 3.0;
    float3 summed = float3(normals[i0]) + float3(normals[i1]) + float3(normals[i2]);
    float summedLength = length(summed);
    float score = 0.0;
    float3 toCamera = view.position.xyz - centroid;
    float cameraDistance = length(toCamera);
    if (summedLength > 1e-6 && cameraDistance > 1e-4) {
        float facing = dot(summed / summedLength, toCamera / cameraDistance);
        if (facing > 0.17) {
            float3 samples[4] = {centroid, centroid + (a - centroid) * 0.6, centroid + (b - centroid) * 0.6,
                                 centroid + (c - centroid) * 0.6};
            float2 raster = view.raster.xy;
            float visible = 0.0;
            float edge = 1.0;
            for (uint k = 0; k < 4; k++) {
                float2 uv;
                float depth;
                if (!scanTextureProject(view, samples[k], uv, depth)) continue;
                edge = min(edge, min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y)));
                if (uv.x < 0.0 || uv.y < 0.0 || uv.x >= 1.0 || uv.y >= 1.0) continue;
                uint2 pixel = uint2(uv * raster);
                float nearest = as_type<float>(depthMap[pixel.y * uint(raster.x) + pixel.x]);
                if (depth <= nearest + 0.005 + 0.006 * depth) visible += 1.0;
            }
            if (visible >= 3.0 && edge > 0.0) {
                score = facing * facing * view.position.w * smoothstep(0.02, 0.12, edge)
                    * clamp(0.45 / cameraDistance, 0.4, 1.5) * (visible * 0.25);
            }
        }
    }
    scores[tid * layout.y + layout.z] = score;
}

kernel void scanTextureSeams(const device float4 *positions [[buffer(0)]],
                             const device int2 *labels [[buffer(1)]],
                             constant ScanTextureView *views [[buffer(2)]],
                             device float4 *colours [[buffer(3)]],
                             constant uint &count [[buffer(4)]],
                             texture2d_array<float, access::sample> photos [[texture(0)]],
                             uint tid [[thread_position_in_grid]]) {
    if (tid >= count) return;
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float3 point = positions[tid].xyz;
    for (uint side = 0; side < 2; side++) {
        int label = side == 0 ? labels[tid].x : labels[tid].y;
        float2 uv;
        float depth;
        float4 result = float4(0.0);
        if (scanTextureProject(views[label], point, uv, depth) && uv.x > 0.01 && uv.y > 0.01 && uv.x < 0.99 && uv.y < 0.99) {
            result = float4(photos.sample(linear, uv, uint(label)).rgb, 1.0);
        }
        colours[tid * 2 + side] = result;
    }
}

kernel void scanTextureBake(const device uint *chartMap [[buffer(0)]],
                            const device uint *triangleMap [[buffer(1)]],
                            const device ScanTextureChart *charts [[buffer(2)]],
                            const device packed_float3 *positions [[buffer(3)]],
                            const device uint *indices [[buffer(4)]],
                            const device float2 *cornerUV [[buffer(5)]],
                            const device int4 *cornerLabels [[buffer(6)]],
                            const device uchar4 *cornerColours [[buffer(7)]],
                            const device float4 *gains [[buffer(8)]],
                            constant ScanTextureView *views [[buffer(9)]],
                            device uchar4 *output [[buffer(10)]],
                            constant uint2 &atlas [[buffer(11)]],
                            texture2d_array<float, access::sample> photos [[texture(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= atlas.x || gid.y >= atlas.y) return;
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    uint index = gid.y * atlas.x + gid.x;
    uint chartId = chartMap[index];
    if (chartId == 0) {
        output[index] = uchar4(96, 96, 96, 255);
        return;
    }
    ScanTextureChart chart = charts[chartId - 1];
    float2 texel = float2(gid) + 0.5;
    uint triangle = triangleMap[index];
    int label = int(chart.photo.w);
    float3 colour = chart.fill.rgb;

    float3 bary = float3(1.0, 0.0, 0.0);
    bool inside = false;
    uint t = triangle - 1;
    if (triangle != 0) {
        float2 u0 = cornerUV[t * 3];
        float2 e1 = cornerUV[t * 3 + 1] - u0;
        float2 e2 = cornerUV[t * 3 + 2] - u0;
        float area = e1.x * e2.y - e1.y * e2.x;
        if (abs(area) > 1e-6) {
            float2 q = texel - u0;
            float b1 = (q.x * e2.y - q.y * e2.x) / area;
            float b2 = (e1.x * q.y - e1.y * q.x) / area;
            bary = max(float3(1.0 - b1 - b2, b1, b2), float3(0.0));
            bary /= max(bary.x + bary.y + bary.z, 1e-6);
            inside = true;
        }
    }

    if (label >= 0) {
        float2 photoPixel = chart.photo.xy + (texel - chart.rect.xy) / chart.photo.z;
        float2 uv = photoPixel / views[label].sizes.zw;
        colour = photos.sample(linear, uv, uint(label)).rgb * gains[label].rgb;
        if (inside) {
            float3 position = bary.x * float3(positions[indices[t * 3]]) + bary.y * float3(positions[indices[t * 3 + 1]])
                + bary.z * float3(positions[indices[t * 3 + 2]]);
            int4 sets[3] = {cornerLabels[t * 3], cornerLabels[t * 3 + 1], cornerLabels[t * 3 + 2]};
            int candidates[4];
            int candidateCount = 0;
            for (uint k = 0; k < 3; k++) {
                for (uint j = 0; j < 4; j++) {
                    int other = sets[k][j];
                    if (other < 0 || other == label) continue;
                    bool known = false;
                    for (int c = 0; c < candidateCount; c++) {
                        if (candidates[c] == other) known = true;
                    }
                    if (!known && candidateCount < 4) {
                        candidates[candidateCount] = other;
                        candidateCount++;
                    }
                }
            }
            float3 sum = colour;
            float total = 1.0;
            for (int c = 0; c < candidateCount; c++) {
                int other = candidates[c];
                float weight = 0.0;
                for (uint k = 0; k < 3; k++) {
                    if (any(sets[k] == other)) weight += bary[k];
                }
                if (weight <= 0.001) continue;
                float2 otherUV;
                float depth;
                if (!scanTextureProject(views[other], position, otherUV, depth)) continue;
                if (otherUV.x < 0.01 || otherUV.y < 0.01 || otherUV.x > 0.99 || otherUV.y > 0.99) continue;
                sum += weight * photos.sample(linear, otherUV, uint(other)).rgb * gains[other].rgb;
                total += weight;
            }
            colour = sum / total;
        }
    } else if (inside) {
        float3 first = float3(cornerColours[t * 3].rgb) / 255.0;
        float3 second = float3(cornerColours[t * 3 + 1].rgb) / 255.0;
        float3 third = float3(cornerColours[t * 3 + 2].rgb) / 255.0;
        colour = bary.x * first + bary.y * second + bary.z * third;
    }
    output[index] = uchar4(uchar3(clamp(colour, 0.0, 1.0) * 255.0 + 0.5), 255);
}

kernel void scanTextureRasterUV(const device float2 *cornerUV [[buffer(0)]],
                                device uint *triangleMap [[buffer(1)]],
                                constant uint3 &layout [[buffer(2)]],
                                uint tid [[thread_position_in_grid]]) {
    if (tid >= layout.x) return;
    float2 a = cornerUV[tid * 3];
    float2 b = cornerUV[tid * 3 + 1];
    float2 c = cornerUV[tid * 3 + 2];
    float2 e1 = b - a;
    float2 e2 = c - a;
    float area = e1.x * e2.y - e1.y * e2.x;
    if (abs(area) < 1e-6) return;
    float2 low = min(min(a, b), c);
    float2 high = max(max(a, b), c);
    int2 start = int2(max(floor(low - 0.5), float2(0.0)));
    int2 end = int2(min(ceil(high + 0.5), float2(float(layout.y - 1), float(layout.z - 1))));
    float margin = 0.04;
    for (int y = start.y; y <= end.y; y++) {
        for (int x = start.x; x <= end.x; x++) {
            float2 q = float2(float(x) + 0.5, float(y) + 0.5) - a;
            float b1 = (q.x * e2.y - q.y * e2.x) / area;
            float b2 = (e1.x * q.y - e1.y * q.x) / area;
            float b0 = 1.0 - b1 - b2;
            if (b0 < -margin || b1 < -margin || b2 < -margin) continue;
            triangleMap[uint(y) * layout.y + uint(x)] = tid + 1;
        }
    }
}
