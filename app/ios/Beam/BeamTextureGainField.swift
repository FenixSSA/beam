// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import Foundation
import simd

/// Local luminance, red/green, and blue/green ratios in stops. Samples are at
/// cell centers, with rows starting at the top of the source camera image.
struct BeamTextureGainField {
    let columns: Int
    let rows: Int
    let stops: [SIMD3<Float>]

    /// The optional support image contains grayscale values in [0, 1]
    /// registered to the photograph's extent.
    func applying(to image: CIImage, support: CIImage? = nil) -> CIImage {
        let extent = image.extent
        guard columns > 0, rows > 0, stops.count / columns == rows, stops.count.isMultiple(of: columns),
              Self.isFinite(extent), stops.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
              stops.contains(where: { $0 != .zero }) else { return image }

        let limit = SIMD3<Float>(0.65, 0.24, 0.24)
        let values = stops.map { simd_clamp($0, -limit, limit) }
        let support = support?.samplingLinear()
        if let kernel = Self.kernel {
            let stopImage = field(values, in: extent)
            let trusted = support ?? CIImage(color: .white).cropped(to: extent)
            if let corrected = kernel.apply(extent: extent, arguments: [image, stopImage, trusted]) {
                return corrected
            }
        }
        return fallback(image, stops: values, support: support)
    }

    private func field(_ values: [SIMD3<Float>], in extent: CGRect) -> CIImage {
        let pixels = values.map { SIMD4($0, 1) }
        // The field is bitmap data rather than managed image color.
        let grid = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) },
                           bytesPerRow: columns * MemoryLayout<SIMD4<Float>>.stride,
                           size: CGSize(width: columns, height: rows), format: .RGBAf, colorSpace: nil)
        return Self.aligned(grid, to: extent)
    }

    // Core Image can still apply a bounded color correction on GPUs that do
    // not support stitchable Metal libraries. This path normalizes tint at a
    // neutral midtone and uses a conservative shared strength for highlights.
    private func fallback(_ image: CIImage, stops: [SIMD3<Float>], support: CIImage?) -> CIImage {
        let luminance = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let gains = stops.map { value in
            let color = SIMD3(exp2(value.y), 1, exp2(value.z))
            return exp2(value.x) * color / simd_dot(color, luminance)
        }
        let scaled = image.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: field(gains, in: image.extent)
        ])
        // All allowed RGB gains are below 2. Multiplying by coverage
        // of 1 - peak keeps the response monotonic up to display white.
        var blend = image.applyingFilter("CIMaximumComponent")
            .applyingFilter("CIColorInvert")
            .applyingFilter("CIColorClamp")
        if stops.contains(where: { $0.y != 0 || $0.z != 0 }) {
            let paint = image.applyingFilter("CIColorCube", parameters: [
                "inputCubeDimension": Self.paintCubeSize,
                "inputCubeData": Self.paintCube
            ])
            blend = blend.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: paint])
        }
        if let support {
            blend = blend.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: support])
        }
        return scaled.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: blend
        ])
    }

    private static let paintCubeSize = 16
    private static let paintCube: Data = {
        let size = paintCubeSize
        var pixels: [SIMD4<Float>] = []
        pixels.reserveCapacity(size * size * size)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let rgb = SIMD3(Float(r), Float(g), Float(b))
                    let peak = rgb.max()
                    let saturation = peak > 0 ? (peak - rgb.min()) / peak : 0
                    let amount = min(1, max(0, (0.75 - saturation) / 0.40))
                    pixels.append(SIMD4(amount, amount, amount, 1))
                }
            }
        }
        return pixels.withUnsafeBytes { Data($0) }
    }()

    private static func isFinite(_ bounds: CGRect) -> Bool {
        !bounds.isEmpty && bounds.origin.x.isFinite && bounds.origin.y.isFinite
            && bounds.width.isFinite && bounds.height.isFinite
    }

    private static func aligned(_ grid: CIImage, to extent: CGRect) -> CIImage {
        let bounds = grid.extent
        let scaleX = extent.width / bounds.width, scaleY = extent.height / bounds.height
        let placement = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
                                          tx: extent.minX - bounds.minX * scaleX,
                                          ty: extent.minY - bounds.minY * scaleY)
        return grid.clampedToExtent().transformed(by: placement).cropped(to: extent).samplingLinear()
    }

    // The stitchable kernel is compiled once. Core Image can evaluate the camera,
    // field, and mask together in its linear sRGB working space.
    private static let kernel: CIColorKernel? = {
        guard #available(iOS 15, macOS 12, *) else { return nil }
        let source = """
            #include <CoreImage/CoreImage.h>
            using namespace metal;

            [[stitchable]] float4 beamLocalExposure(coreimage::sample_t photo,
                                                    coreimage::sample_t field,
                                                    coreimage::sample_t trust) {
                float3 stops = field.rgb * clamp(trust.r, 0.0f, 1.0f);
                if (photo.a <= 0.0f || all(stops == float3(0.0f))) { return photo; }

                float3 rgb = photo.rgb / photo.a;
                float peak = max(rgb.r, max(rgb.g, rgb.b));
                if (stops.g != 0.0f || stops.b != 0.0f) {
                    // Taper chroma near black, white and saturated paint.
                    float minimum = min(rgb.r, min(rgb.g, rgb.b));
                    float saturation = (peak - minimum) / max(peak, 1e-6f);
                    float strength = clamp((peak - 0.035f) / 0.09f, 0.0f, 1.0f) *
                                     clamp((0.94f - peak) / 0.24f, 0.0f, 1.0f) *
                                     clamp((0.75f - saturation) / 0.40f, 0.0f, 1.0f);
                    float3 gains = mix(float3(1.0f), exp2(float3(stops.g, 0.0f, stops.b)), strength);
                    float3 balanced = rgb * gains;
                    const float3 luminance = float3(0.2126f, 0.7152f, 0.0722f);
                    float light = dot(max(rgb, float3(0.0f)), luminance);
                    float balancedLight = dot(max(balanced, float3(0.0f)), luminance);
                    if (balancedLight > 0.0f) {
                        rgb = balanced * (light / balancedLight);
                        peak = max(rgb.r, max(rgb.g, rgb.b));
                    }
                }

                float gain = exp2(stops.r);
                float scale = gain;
                if (gain > 1.0f && peak * gain > 0.5f) {
                    // Match the linear midtone slope and roll off smoothly to white.
                    scale = 1.0f;
                    if (peak < 1.0f) {
                        float knee = 0.5f / gain;
                        float t = (peak - knee) / (1.0f - knee);
                        float slope = gain * (1.0f - knee) / 0.5f;
                        scale = (0.5f + 0.5f * slope * t / (1.0f + (slope - 1.0f) * t)) / peak;
                    }
                }
                return float4(rgb * (photo.a * scale), photo.a);
            }
            """
        return (try? CIKernel.kernels(withMetalString: source))?.first as? CIColorKernel
    }()
}
