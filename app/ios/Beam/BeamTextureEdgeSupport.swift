// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import Foundation

extension BeamTextureGainField {
    /// Use the global photograph at depth discontinuities and extend the local
    /// correction smoothly into the measured surface. Inverse depth is affine
    /// on a plane, including a plane seen nearly edge-on.
    static func measuredSupport(depth: BeamDepthPixels, filter: BeamDepthFilter, extent: CGRect) -> CIImage? {
        let width = depth.width, height = depth.height
        guard width >= 5, height >= 5 else { return CIImage(color: .black).cropped(to: extent) }
        let step = max(1, (max(width, height) + 127) / 128)
        let columns = max(1, width / step), rows = max(1, height / step)
        let radius = step
        let feather = 3
        var distance = [UInt8](repeating: UInt8(feather), count: columns * rows)
        func value(_ x: Int, _ y: Int) -> Float? {
            guard x >= 0, x < width, y >= 0, y < height else { return nil }
            let z = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
            let confidence = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
            return filter.accepts(z, confidence: confidence) ? z : nil
        }
        for row in 0..<rows {
            let y = (2 * row + 1) * height / (2 * rows)
            for column in 0..<columns {
                let x = (2 * column + 1) * width / (2 * columns)
                let index = row * columns + column
                guard let z = value(x, y), let left = value(x - radius, y), let right = value(x + radius, y),
                      let top = value(x, y - radius), let bottom = value(x, y + radius) else {
                    distance[index] = 0
                    continue
                }
                let xx = abs(z / left + z / right - 2) * z
                let yy = abs(z / top + z / bottom - 2) * z
                if max(xx, yy) > 0.014 + 0.004 * z { distance[index] = 0 }
            }
        }
        // Distance to the nearest unsupported cell, truncated at the feather width.
        for index in distance.indices {
            if index % columns > 0 { distance[index] = min(distance[index], distance[index - 1] + 1) }
            if index >= columns { distance[index] = min(distance[index], distance[index - columns] + 1) }
        }
        for index in distance.indices.reversed() {
            if index % columns + 1 < columns { distance[index] = min(distance[index], distance[index + 1] + 1) }
            if index + columns < distance.count { distance[index] = min(distance[index], distance[index + columns] + 1) }
        }
        let levels: [UInt8] = [0, 90, 214, 255]
        let bytes = Data(distance.map { levels[Int($0)] })
        let mask = CIImage(bitmapData: bytes, bytesPerRow: columns, size: CGSize(width: columns, height: rows),
                           format: .L8, colorSpace: nil)
        let placement = CGAffineTransform(a: extent.width / CGFloat(columns), b: 0, c: 0,
                                          d: extent.height / CGFloat(rows), tx: extent.minX, ty: extent.minY)
        return mask.clampedToExtent().samplingLinear().transformed(by: placement).cropped(to: extent)
    }
}
