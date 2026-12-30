/*
 * Copyright (c) 2026, Beam contributors
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *  * Redistributions of source code must retain the above copyright notice,
 *    this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright notice,
 *    this list of conditions and the following disclaimer in the documentation
 *    and/or other materials provided with the distribution.
 *  * Neither the name of the copyright holder nor the names of its contributors
 *    may be used to endorse or promote products derived from this software without
 *    specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
 * LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */

#include <metal_stdlib>
using namespace metal;

struct BeamPoint {
    float4 position;
    float4 color;
};

struct BeamPointOutput {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
};

vertex BeamPointOutput beamPointVertex(const device BeamPoint *points [[buffer(0)]],
                                       constant float4x4 &viewProjection [[buffer(1)]],
                                       constant float &pointSize [[buffer(2)]],
                                       uint vertexID [[vertex_id]]) {
    BeamPointOutput output;
    output.position = viewProjection * points[vertexID].position;
    output.color = points[vertexID].color;
    output.pointSize = pointSize;
    return output;
}

static float beamDepthAt(uint2 pixel, texture2d<float> liveDepth, texture2d<float> liveConfidence, float3 filter) {
    float depth = liveDepth.read(pixel).r;
    float confidence = liveConfidence.read(pixel).r;
    // Check invalid Float32 values explicitly, including with Metal fast math enabled.
    if ((as_type<uint>(depth) & 0x7f800000) == 0x7f800000 || depth <= 0.0
         || depth < filter.x || (filter.y > 0.0 && depth > filter.y) || confidence < filter.z) {
        return 0.0;
    }
    return depth;
}

static bool beamAdjacentDepth(int2 pixel, int2 size, float depth,
                              texture2d<float> liveDepth, texture2d<float> liveConfidence, float3 filter) {
    if (any(pixel < 0) || any(pixel >= size)) { return false; }
    float nearby = beamDepthAt(uint2(pixel), liveDepth, liveConfidence, filter);
    return nearby > 0.0 && abs(nearby - depth) <= 0.025;
}

static float2 beamCameraUV(float2 display, constant float2 *cameraUVs) {
    return cameraUVs[2] + display.x * (cameraUVs[3] - cameraUVs[2])
                        + display.y * (cameraUVs[0] - cameraUVs[2]);
}

// At most one support test per sensor texel. Values remain in camera-space meters.
static float beamSupportedDepth(int2 pixel, int2 size, texture2d<float> liveDepth,
                                texture2d<float> liveConfidence, float3 filter) {
    float depth = beamDepthAt(uint2(pixel), liveDepth, liveConfidence, filter);
    if (depth <= 0.0) { return depth; }

    // Match the recorded point map's two-pixel sampling step and depth support on both axes.
    bool horizontal = beamAdjacentDepth(pixel - int2(2, 0), size, depth, liveDepth, liveConfidence, filter)
                   || beamAdjacentDepth(pixel + int2(2, 0), size, depth, liveDepth, liveConfidence, filter);
    if (!horizontal) { return 0.0; }
    bool vertical = beamAdjacentDepth(pixel - int2(0, 2), size, depth, liveDepth, liveConfidence, filter)
                 || beamAdjacentDepth(pixel + int2(0, 2), size, depth, liveDepth, liveConfidence, filter);
    return vertical ? depth : 0.0;
}

kernel void beamPrepareCoverageDepth(texture2d<float> depth [[texture(0)]],
                                     texture2d<float> confidence [[texture(1)]],
                                     texture2d<float, access::write> output [[texture(2)]],
                                     constant float3 &filter [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    int2 size(depth.get_width(), depth.get_height());
    if (any(gid >= uint2(size))) { return; }
    output.write(float4(beamSupportedDepth(int2(gid), size, depth, confidence, filter)), gid);
}

static float beamMeasuredDepth(float2 display, texture2d<float> liveDepth, texture2d<float> liveConfidence,
                               constant float2 *cameraUVs, float3 filter, bool requireSupport = false,
                               bool prepared = false) {
    // The RGB-D camera and the display quad share the same affine UV transform.
    float2 uv = beamCameraUV(display, cameraUVs);
    if (!all(uv >= 0.0) || !all(uv < 1.0)) { return 0.0; }

    int2 size(liveDepth.get_width(), liveDepth.get_height());
    int2 pixel = min(int2(uv * float2(size)), size - 1);
    if (prepared) { return liveDepth.read(uint2(pixel)).r; }
    return requireSupport ? beamSupportedDepth(pixel, size, liveDepth, liveConfidence, filter)
                          : beamDepthAt(uint2(pixel), liveDepth, liveConfidence, filter);
}

static float beamDepthTolerance(float depth) {
    return min(0.055, 0.025 + 0.006 * depth);
}

static float beamCoverageDepthTolerance(float depth) {
    // Small disparities at long range do not establish that a region needs more data.
    return min(0.12, beamDepthTolerance(depth) + max(0.0, depth - 2.5) * 0.021);
}

static bool beamMatchesLiveDepth(float2 display, float pointDepth,
                                 texture2d<float> liveDepth, texture2d<float> liveConfidence,
                                 constant float2 *cameraUVs, float3 filter) {
    float depth = beamMeasuredDepth(display, liveDepth, liveConfidence, cameraUVs, filter);
    return depth > 0.0 && abs(depth - pointDepth) <= beamDepthTolerance(depth);
}

vertex BeamPointOutput beamLivePointVertex(const device BeamPoint *points [[buffer(0)]],
                                           constant float4x4 &viewProjection [[buffer(1)]],
                                           constant float &pointSize [[buffer(2)]],
                                           constant float2 *cameraUVs [[buffer(3)]],
                                           constant float3 &filter [[buffer(4)]],
                                           texture2d<float> liveDepth [[texture(0)]],
                                           texture2d<float> liveConfidence [[texture(1)]],
                                           uint vertexID [[vertex_id]]) {
    float4 clip = viewProjection * points[vertexID].position;
    // Live points can persist across more than one displayed camera frame.
    float2 display = clip.xy / max(clip.w, 0.05) * float2(0.5, -0.5) + 0.5;
    if (clip.w <= 0.05 || !beamMatchesLiveDepth(display, clip.w, liveDepth, liveConfidence, cameraUVs, filter)) {
        clip = float4(2, 2, 1, 1);
    }
    return {clip, points[vertexID].color, pointSize};
}

fragment float4 beamPointFragment(BeamPointOutput input [[stage_in]]) {
    return input.color;
}

struct BeamSavedMapPointOutput {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
    float depth [[flat]];
};

vertex BeamSavedMapPointOutput beamSavedMapPointVertex(const device BeamPoint *points [[buffer(0)]],
                                                        constant float4x4 &viewProjection [[buffer(1)]],
                                                        constant float &pointSize [[buffer(2)]],
                                                        uint vertexID [[vertex_id]]) {
    float4 clip = viewProjection * points[vertexID].position;
    return {clip, points[vertexID].color, pointSize, clip.w};
}

fragment float4 beamSavedMapPointFragment(BeamSavedMapPointOutput input [[stage_in]],
                                          texture2d<float> liveDepth [[texture(0)]],
                                          texture2d<float> liveConfidence [[texture(1)]],
                                          constant float2 *cameraUVs [[buffer(0)]],
                                          constant float2 &inverseViewport [[buffer(1)]],
                                          constant float &confidenceThreshold [[buffer(2)]]) {
    // The recording range limits what enters coverage. Any reliably measured foreground can occlude the map.
    float depth = beamMeasuredDepth(input.position.xy * inverseViewport, liveDepth, liveConfidence, cameraUVs,
                                    float3(0, 0, confidenceThreshold));
    // A reliable nearer surface occludes recorded points, including the edges of each sprite.
    if (depth > 0.0 && input.depth > depth + beamDepthTolerance(depth)) { discard_fragment(); }
    return input.color;
}

struct BeamCoverageOutput {
    float4 position [[position]];
    float depth [[flat]];
    float pointSize [[point_size]];
};

vertex BeamCoverageOutput beamCoverageVertex(const device BeamPoint *points [[buffer(0)]],
                                             constant float4x4 &viewProjection [[buffer(1)]],
                                             constant float &footprint [[buffer(2)]],
                                             uint id [[vertex_id]]) {
    float4 clip = viewProjection * points[id].position;
    return {clip, clip.w, clamp(footprint / max(clip.w, 0.05), 4.0, 256.0)};
}

fragment float4 beamCoverageFragment(BeamCoverageOutput input [[stage_in]], float2 point [[point_coord]],
                                     texture2d<float> liveDepth [[texture(0)]],
                                     texture2d<float> liveConfidence [[texture(1)]],
                                     constant float2 *cameraUVs [[buffer(0)]],
                                     constant float2 &inverseViewport [[buffer(1)]],
                                     constant float3 &filter [[buffer(2)]]) {
    float radius = length(point - 0.5) * 2.0;
    if (radius >= 1.0) { discard_fragment(); }

    float measured = beamMeasuredDepth(input.position.xy * inverseViewport, liveDepth, liveConfidence, cameraUVs, filter);
    if (measured <= 0.0 || abs(measured - input.depth) > beamCoverageDepthTolerance(measured)) {
        discard_fragment();
    }

    // The R8 target keeps the strongest contribution at each screen pixel.
    return float4(1.0 - smoothstep(0.78, 1.0, radius), 0.0, 0.0, 1.0);
}

vertex float4 beamCoverageScreenVertex(uint id [[vertex_id]]) {
    // Oversized full-screen triangle, with no interpolation seam in the camera image.
    const float2 corners[3] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};
    return float4(corners[id], 0.0, 1.0);
}

static bool beamCoverageUnknown(float3 position, float tolerance, int4 bounds, constant uint *omitted) {
    float3 local = position - float3(bounds.xyz);
    float side = float(bounds.w);
    if (!all(local >= 0.0) || !all(local < side)) { return true; }

    // Depth and pose rounding can place a sample on either side of a block boundary.
    int3 lower = int3(floor(max(0.0, local - tolerance)));
    int3 upper = int3(floor(min(side - 0.0001, local + tolerance)));
    for (int z = lower.z; z <= upper.z; ++z) {
        for (int y = lower.y; y <= upper.y; ++y) {
            for (int x = lower.x; x <= upper.x; ++x) {
                uint index = uint((z * bounds.w + y) * bounds.w + x);
                if ((omitted[index >> 5] & (1u << (index & 31u))) != 0) { return true; }
            }
        }
    }
    return false;
}

fragment float4 beamCoverageTint(float4 position [[position]], texture2d<float, access::read> mask [[texture(0)]],
                                 texture2d<float> liveDepth [[texture(1)]],
                                 texture2d<float> liveConfidence [[texture(2)]],
                                 constant float2 *cameraUVs [[buffer(0)]],
                                 constant float2 &inverseViewport [[buffer(1)]],
                                 constant float4 &filterAndBlockScale [[buffer(2)]],
                                 constant int4 &bounds [[buffer(3)]],
                                 constant float4x4 &archiveFromImageDepth [[buffer(4)]],
                                 constant uint *omitted [[buffer(5)]],
                                 constant uint &prepared [[buffer(6)]]) {
    float recorded = mask.read(uint2(position.xy)).r;
    float unsaved = 1.0 - smoothstep(0.10, 0.80, recorded);
    if (unsaved <= 0.0) { discard_fragment(); }
    float2 display = position.xy * inverseViewport;
    float depth = beamMeasuredDepth(display, liveDepth, liveConfidence, cameraUVs, filterAndBlockScale.xyz, true, prepared != 0);
    if (depth <= 0.0) { discard_fragment(); }
    if (bounds.w > 0) {
        float2 uv = beamCameraUV(display, cameraUVs);
        float3 world = (archiveFromImageDepth * float4(uv * depth, depth, 1.0)).xyz;
        float scale = filterAndBlockScale.w;
        if (beamCoverageUnknown(world * scale, beamCoverageDepthTolerance(depth) * scale, bounds, omitted)) {
            discard_fragment();
        }
    }
    return float4(0.68, 0.34, 1.0, 0.32 * unsaved);
}

struct BeamSurfaceVertex {
    float4 position;
    float4 color;
    float4 normal;
    float4 uv;
};

// Match the six contiguous Float fields in Swift's BeamTexturedVertex.
struct BeamTexturedVertex {
    float x, y, z, w, u, v;
};

struct BeamSurfaceOutput {
    float4 position [[position]];
    float4 color;
    float2 uv;
    float lighting;
    float pointSize [[point_size]];
};

vertex BeamSurfaceOutput beamSurfaceVertex(const device uchar *vertices [[buffer(0)]],
                                          constant float4x4 &viewProjection [[buffer(1)]],
                                          constant float4 &viewZAndPointSize [[buffer(2)]],
                                          constant uint4 &options [[buffer(3)]],
                                          constant uint &vertexLayout [[buffer(4)]],
                                          uint id [[vertex_id]]) {
    BeamSurfaceVertex input;
    if (vertexLayout == 1) {
        BeamTexturedVertex compact = reinterpret_cast<const device BeamTexturedVertex *>(vertices)[id];
        input = {float4(compact.x, compact.y, compact.z, compact.w), float4(1.0), float4(0.0), float4(compact.u, compact.v, 0, 0)};
    } else if (vertexLayout == 2) {
        BeamPoint point = reinterpret_cast<const device BeamPoint *>(vertices)[id];
        input = {point.position, point.color, float4(0.0), float4(0.0)};
    } else {
        input = reinterpret_cast<const device BeamSurfaceVertex *>(vertices)[id];
    }
    BeamSurfaceOutput output;
    output.position = input.position.w == 0 ? float4(2, 2, 2, 1) : viewProjection * input.position;
    output.color = input.color;
    output.uv = input.uv.xy;
    output.pointSize = viewZAndPointSize.w;
    output.lighting = 1.0;
    if (options.y && input.normal.w > 0) {
        float brightness = dot(input.normal.xyz, viewZAndPointSize.xyz) * 0.5 + 0.5;
        output.lighting = max(isfinite(brightness) ? brightness : 1.0, options.x ? 0.5 : 0.0);
    }
    return output;
}

fragment float4 beamSurfaceFragment(BeamSurfaceOutput input [[stage_in]],
                                    constant uint4 &options [[buffer(0)]],
                                    constant float4 &gains [[buffer(1)]],
                                    texture2d<float> atlas [[texture(0)]]) {
    constexpr sampler atlasSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float3 color = input.color.rgb;
    if (options.x && !is_null_texture(atlas)) {
        if (options.z) {
            color *= atlas.sample(atlasSampler, input.uv).rgb;
        } else if (!(input.uv.x > 0.99 && input.uv.y > 0.99)) {
            color = atlas.sample(atlasSampler, input.uv).rgb;
        }
    }
    return float4(color * gains.rgb * input.lighting, 1);
}

// This screen-space pass is used only for the visible saved point cloud.
// Empty samples cast no shadow and cannot receive one.
fragment float4 beamSavedEyeDomeFragment(float4 position [[position]],
                                         depth2d<float, access::read> depths [[texture(0)]],
                                         constant float2 &inverseDepth [[buffer(0)]]) {
    int2 pixel = int2(position.xy);
    int2 extent = int2(depths.get_width(), depths.get_height());
    float center = depths.read(uint2(pixel));
    if (!(center < 1.0)) { discard_fragment(); }
    // For a perspective camera, the last row of the inverse view projection
    // maps a depth-buffer value back to reciprocal camera distance.
    float eye = inverseDepth.x * center + inverseDepth.y;
    if (!(eye > 0.0)) { discard_fragment(); }
    float shadow = 0.0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) { continue; }
            int2 adjacent = pixel + int2(x, y);
            if (any(adjacent < 0) || any(adjacent >= extent)) { continue; }
            float sample = depths.read(uint2(adjacent));
            if (!(sample < center)) { continue; }
            float nearer = inverseDepth.x * sample + inverseDepth.y;
            shadow += clamp(log2(nearer / eye) - 0.01, 0.0, 0.5);
        }
    }
    if (shadow <= 0.0) { discard_fragment(); }
    return float4(0.0, 0.0, 0.0, min(0.4, 1.0 - exp2(-0.45 * shadow)));
}

struct BeamPickOutput {
    float4 position [[position]];
    float4 measured [[flat]];
    float pointSize [[point_size]];
};

vertex BeamPickOutput beamPickVertex(const device uchar *vertices [[buffer(0)]],
                                    constant float4x4 &projection [[buffer(1)]],
                                    constant uint4 &options [[buffer(3)]],
                                    constant uint &vertexLayout [[buffer(4)]],
                                    constant float4x4 &model [[buffer(5)]],
                                    uint id [[vertex_id]]) {
    float4 point;
    if (vertexLayout == 1) {
        BeamTexturedVertex compact = reinterpret_cast<const device BeamTexturedVertex *>(vertices)[id];
        point = float4(compact.x, compact.y, compact.z, compact.w);
    } else if (vertexLayout == 2) {
        point = reinterpret_cast<const device BeamPoint *>(vertices)[id].position;
    } else {
        point = reinterpret_cast<const device BeamSurfaceVertex *>(vertices)[id].position;
    }
    const float4 hidden = float4(2, 2, 2, 1);
    if (point.w == 0) { return {hidden, float4(0), 1.0}; }
    float4 clip = projection * point;
    if (options.w == 0) { return {clip, float4(0), 1.0}; }
    if (clip.w <= 0 || clip.z < 0 || clip.z >= clip.w) { return {hidden, float4(0), 1.0}; }
    float2 offset = (clip.xy / clip.w) / float(options.w);
    if (any(abs(offset) > 1.0)) { return {hidden, float4(0), 1.0}; }

    // Easy picking uses a larger window, but a point closest to the reticle
    // wins within that window. Perspective depth breaks close ties.
    float z = clip.z / clip.w;
    if (options.z != 0) { z = 0.999 * dot(offset, offset) * 0.5 + 0.001 * z; }
    float4 world = model * point;
    return {float4(0, 0, z * clip.w, clip.w), float4(world.xyz / world.w, 1.0), 1.0};
}

fragment float4 beamPickFragment(BeamPickOutput input [[stage_in]]) {
    return input.measured.w > 0.5 ? input.measured : float4(0, 0, input.position.z, 0);
}

vertex float4 beamGridVertex(const device float4 *vertices [[buffer(0)]],
                            constant float4x4 &viewProjection [[buffer(1)]],
                            uint id [[vertex_id]]) {
    return viewProjection * vertices[id];
}

fragment float4 beamGridFragment(constant float4 &color [[buffer(0)]]) {
    return color;
}


// Extrude path segments to three pixels of screen width.
vertex float4 beamPathVertex(const device float4 *vertices [[buffer(0)]],
                            constant float4x4 &viewProjection [[buffer(1)]],
                            constant float2 &widthPerViewport [[buffer(2)]],
                            uint id [[vertex_id]]) {
    uint segment = id / 6;
    uint corner = id % 6;
    float4 a = viewProjection * vertices[segment * 2];
    float4 b = viewProjection * vertices[segment * 2 + 1];
    if (a.z <= 0 && b.z <= 0) {
        return float4(2, 2, 2, 1);
    }
    if (a.z < 0) {
        a = mix(a, b, -a.z / (b.z - a.z));
    } else if (b.z < 0) {
        b = mix(b, a, -b.z / (a.z - b.z));
    }
    if (a.w <= 0 || b.w <= 0) {
        return float4(2, 2, 2, 1);
    }
    float2 direction = (b.xy / b.w - a.xy / a.w) / widthPerViewport;
    if (dot(direction, direction) < 1e-8) {
        return float4(2, 2, 2, 1);
    }
    float2 offset = normalize(float2(-direction.y, direction.x)) * widthPerViewport;
    float4 position = corner == 0 || corner == 1 || corner == 3 ? a : b;
    bool positiveSide = corner == 0 || corner == 2 || corner == 4;
    position.xy += offset * (positiveSide ? position.w : -position.w);
    return position;
}

struct BeamCameraOutput {
    float4 position [[position]];
    float2 uv;
};

vertex BeamCameraOutput beamCameraVertex(constant float2 *uvs [[buffer(0)]],
                                         uint vertexID [[vertex_id]]) {
    float2 xy = float2(vertexID % 2, vertexID / 2) * 2.0 - 1.0;
    return {float4(xy, 1.0, 1.0), uvs[vertexID]};
}

fragment float4 beamCameraFragment(BeamCameraOutput input [[stage_in]],
                                    texture2d<float> luma [[texture(0)]],
                                    texture2d<float> chroma [[texture(1)]],
                                    constant uint &colorMode [[buffer(0)]]) {
    constexpr sampler sampleCamera(coord::normalized, address::clamp_to_edge, filter::linear);
    float y = luma.sample(sampleCamera, input.uv).r;
    if (colorMode >= 2) {
        float2 chromaOffset = chroma.sample(sampleCamera, input.uv).rg - 0.5;
        if (colorMode == 4) {
            y = (y * 255.0 - 16.0) / 219.0;
            chromaOffset *= 255.0 / 224.0;
        }
        float3 rgb = y + float3(1.402 * chromaOffset.y,
                               -0.344136 * chromaOffset.x - 0.714136 * chromaOffset.y,
                                1.772 * chromaOffset.x);
        return float4(saturate(rgb), colorMode == 2 ? 0.5 : 1.0);
    }
    float3 tint = colorMode == 1 ? float3(0.75, 0.45, 1.0) : float3(1.0);
    return float4(y * tint, 0.5);
}

vertex BeamPointOutput beamMarkPointVertex(const device float4 *vertices [[buffer(0)]],
                                           constant float4x4 &projection [[buffer(1)]],
                                           constant float &pointSize [[buffer(2)]],
                                           uint id [[vertex_id]]) {
    return {projection * vertices[id], float4(0.76, 0.59, 1.0, 1.0), pointSize};
}

fragment float4 beamMarkPointFragment(BeamPointOutput in [[stage_in]], float2 location [[point_coord]]) {
    float radius = length(location - 0.5) * 2.0;
    float3 color = mix(in.color.rgb, float3(1.0), smoothstep(0.58, 0.74, radius));
    return float4(color, 1.0 - smoothstep(0.85, 1.0, radius));
}

struct BeamLoupeOpticsVertex {
    float4 position [[position]];
    float2 uv;
};

vertex BeamLoupeOpticsVertex beamLoupeOpticsVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y, 0.0, 1.0), uv};
}

fragment float4 beamLoupeOpticsFragment(BeamLoupeOpticsVertex input [[stage_in]],
                                       texture2d<float> scene [[texture(0)]]) {
    constexpr sampler glassSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 radial = input.uv * 2.0 - 1.0;
    float radius = length(radial);
    constexpr float bevelStart = 0.79;
    if (radius <= bevelStart) {
        return scene.sample(glassSampler, input.uv);
    }

    float2 normal = radial / radius;
    float bevel = smoothstep(bevelStart, 1.0, radius);
    float2 refracted = input.uv - normal * (0.065 * bevel * bevel);
    float2 dispersion = normal * (0.014 * bevel * bevel);
    float3 color = float3(scene.sample(glassSampler, refracted - dispersion).r,
                          scene.sample(glassSampler, refracted).g,
                          scene.sample(glassSampler, refracted + dispersion).b);

    float lighting = dot(normal, normalize(float2(-0.7, -1.0)));
    float highlight = pow(max(0.0, lighting), 6.0);
    float reflection = pow(max(0.0, -lighting), 4.0);
    float band = smoothstep(0.87, 0.96, radius) * (1.0 - smoothstep(0.974, 1.012, radius));
    color *= 1.0 - 0.18 * band * reflection;
    color = mix(color, float3(0.90, 0.96, 1.0), band * (0.27 * highlight));
    return float4(color, 1.0);
}
