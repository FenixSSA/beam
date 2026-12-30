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

import Foundation
import simd

/// Accumulates colored samples in the current AR session's world coordinate system.
struct BeamPointMap {
    private let cellsPerMeter: Float
    private let pointLimit: Int
    private var occupied = Set<SIMD3<Int32>>()
    private var lastCaptureTime: TimeInterval?
    private(set) var points: [BeamMetalPoint] = []
    private(set) var revision: UInt64 = 0

    init(cellSize: Float = 0.025, pointLimit: Int = 180_000) {
        precondition(cellSize.isFinite && cellSize > 0 && pointLimit > 0)
        cellsPerMeter = 1 / cellSize
        self.pointLimit = pointLimit
    }

    var isFull: Bool { points.count >= pointLimit }

    mutating func recordFrame(at timestamp: TimeInterval, isRecording: Bool,
                              samples: () -> [BeamMetalPoint]) {
        guard isRecording, !isFull,
              lastCaptureTime.map({ timestamp - $0 >= 0.2 }) ?? true else { return }
        lastCaptureTime = timestamp
        insert(samples())
    }

    /// Keep the first sample of each cell so later views never move existing points.
    @discardableResult
    mutating func insert(_ samples: [BeamMetalPoint]) -> Int {
        let previousCount = points.count
        for sample in samples {
            if isFull { break }
            let position = sample.position
            insert(SIMD3(position.x, position.y, position.z)) { sample }
        }
        let added = points.count - previousCount
        if added > 0 { revision &+= 1 }
        return added
    }

    mutating func insert(depth: BeamDepthPixels, geometry: BeamLiDARGeometry, color: BeamCameraPixels,
                         filter: BeamDepthFilter) {
        guard !isFull else { return }
        let previousCount = points.count
        depth.visitUnfilteredPoints(geometry: geometry, filter: filter) { position, uv in
            insert(position) { BeamMetalPoint(position: position, color: color.color(uv: uv)) }
            return !isFull
        }
        if points.count > previousCount { revision &+= 1 }
    }

    private mutating func insert(_ position: SIMD3<Float>, sample: () -> BeamMetalPoint) {
        guard let x = Int32(exactly: (position.x * cellsPerMeter).rounded(.down)),
              let y = Int32(exactly: (position.y * cellsPerMeter).rounded(.down)),
              let z = Int32(exactly: (position.z * cellsPerMeter).rounded(.down)),
              occupied.insert(SIMD3(x, y, z)).inserted else { return }
        points.append(sample())
    }

    mutating func reset() {
        lastCaptureTime = nil
        revision &+= 1
        occupied.removeAll()
        points.removeAll()
    }
}
