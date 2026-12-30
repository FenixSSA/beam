// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// A diagnostic observer. No admission callback or reference to the archive writer.
struct BeamCapturePolicy {
    struct Candidate {
        private static let columns = 12
        private static let rows = 9
        let geometry: BeamLiDARGeometry
        let tracking: Bool
        let sharpness: Float
        fileprivate let depths: [Float]

        /// Sample a small fixed lattice while buffers are locked. No pixels or pointers survive the call.
        static func make(geometry: BeamLiDARGeometry, luma: BeamPixelPlane, depth: BeamDepthPixels,
                         tracking: Bool) -> Candidate {
            var values = [Float]()
            values.reserveCapacity(columns * rows)
            var edges = 0
            for row in 0..<rows {
                let y = (2 * row + 1) * depth.height / (2 * rows)
                let depths = depth.samples.row(y)
                let confidence = depth.confidence?.row(y)
                for column in 0..<columns {
                    let x = (2 * column + 1) * depth.width / (2 * columns)
                    let meters = depths.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                    let level = confidence?.load(fromByteOffset: x, as: UInt8.self) ?? 0
                    values.append(meters.isFinite && meters > 0 && (1...2).contains(level) ? meters : 0)
                    guard luma.widthBytes > 2, luma.height > 2 else { continue }
                    let px = min(luma.widthBytes - 2, max(1, (2 * column + 1) * luma.widthBytes / (2 * columns)))
                    let py = min(luma.height - 2, max(1, (2 * row + 1) * luma.height / (2 * rows)))
                    func value(_ x: Int, _ y: Int) -> Int {
                        Int(luma.row(y).load(fromByteOffset: x, as: UInt8.self))
                    }
                    edges += abs(4 * value(px, py) - value(px - 1, py) - value(px + 1, py)
                                 - value(px, py - 1) - value(px, py + 1))
                }
            }
            return Candidate(geometry: geometry, tracking: tracking,
                             sharpness: Float(edges) / Float(values.count * 4 * 255), depths: values)
        }

        fileprivate func point(at index: Int) -> SIMD3<Float>? {
            let x = (2 * (index % Self.columns) + 1) * geometry.depthSize.x / (2 * Self.columns)
            let y = (2 * (index / Self.columns) + 1) * geometry.depthSize.y / (2 * Self.rows)
            return geometry.worldPoint(x: x, y: y, depth: depths[index])
        }

        fileprivate func depth(at uv: SIMD2<Float>) -> Float {
            depths[Int(uv.y * Float(Self.rows)) * Self.columns + Int(uv.x * Float(Self.columns))]
        }

        /// A close, untextured detail can still reveal useful geometry. Require
        /// several valid steps on the sparse grid rather than a single outlier.
        fileprivate var nearRelief: Bool {
            var count = 0
            for i in depths.indices where depths[i] > 0 {
                let z = depths[i]
                func step(_ other: Float) -> Bool {
                    other > 0 && min(z, other) <= 1.25 && abs(z - other) >= 0.08
                }
                if (i >= Self.columns && step(depths[i - Self.columns])) ||
                    (i % Self.columns != 0 && step(depths[i - 1])) {
                    count += 1
                    if count >= 4 { return true }
                }
            }
            return false
        }
    }

    struct CandidateScore {
        let overlap: Float?
        let novelty: Float?
        let sharpness: Float
        let confident: Float
        let reason: String
        let nearRelief: Bool
        let pose: simd_float4x4
    }

    static func score(_ frame: Candidate, against reference: Candidate?) -> CandidateScore {
        let valid = frame.depths.filter { $0 > 0 }.count
        let confident = Float(valid) / Float(frame.depths.count)
        func result(_ reason: String, overlap: Float? = nil, novelty: Float? = nil) -> CandidateScore {
            CandidateScore(overlap: overlap, novelty: novelty, sharpness: frame.sharpness, confident: confident,
                           reason: reason, nearRelief: frame.nearRelief, pose: frame.geometry.cameraToWorld)
        }
        guard frame.tracking else { return result("tracking") }
        guard valid > 0 else { return result("weak_depth") }
        guard let reference, reference.tracking, reference.depths.contains(where: { $0 > 0 }) else {
            return result("no_reference")
        }

        let previous = reference.geometry
        let inverse = previous.cameraToWorld.inverse
        let k = previous.intrinsics.columns
        let image = SIMD2(Float(previous.imageSize.x), Float(previous.imageSize.y))
        var matches = 0, novel = 0
        for i in frame.depths.indices where frame.depths[i] > 0 {
            guard let point = frame.point(at: i) else { continue }
            let p = inverse * SIMD4(point, 1)
            let z = -p.z
            guard z.isFinite else { continue }
            if z <= 0 { novel += 1; continue }
            let uv = SIMD2(k.0.x * p.x / z + k.2.x, k.2.y - k.1.y * p.y / z) / image
            guard uv.x.isFinite, uv.y.isFinite else { continue }
            if uv.x < 0 || uv.x >= 1 || uv.y < 0 || uv.y >= 1 { novel += 1; continue }
            let old = reference.depth(at: uv)
            guard old > 0 else { continue }
            // A sample behind the old surface was hidden from that point of view.
            // A closer return may be a moving object. Count it as neither confirmed nor new.
            let margin = max(0.03, 0.02 * z)
            if abs(z - old) <= margin { matches += 1 }
            else if z > old + margin { novel += 1 }
        }
        let overlap = Float(matches) / Float(valid)
        let novelty = Float(novel) / Float(valid)
        // A hypothesis for later evaluation. The recording cadence is unchanged.
        let reason = confident < 0.25 ? "weak_depth" : novelty >= 0.25 ? "new_area" : "limited_novelty"
        return result(reason, overlap: overlap, novelty: novelty)
    }

    #if os(macOS) || DEBUG || BEAM_DIAGNOSTICS
    struct Budget {
        let recording: UUID
        let revision: Int
        let timestamp: TimeInterval
        let status: String
        let queued: Int?
        let diskNormal: Bool
        let frameBytes: Int
        let thermal: ProcessInfo.ThermalState
    }

    enum CaptureDecision: Equatable {
        case baseline, additional
        case skip(String)

        var reason: String {
            switch self {
            case .baseline: return "baseline"
            case .additional: return "additional"
            case .skip(let why): return why
            }
        }
    }

    /// Shadow decisions only. A burst is a supplement to the writer's actual
    /// admissions and must never postpone a frame on the baseline timeline.
    struct Burst {
        private let recording: UUID
        private let revision: Int
        private let enabled: Bool
        private var lastFrame: (time: TimeInterval, pose: simd_float4x4)?
        private var window: [(time: TimeInterval, bytes: Int)] = []
        private(set) var additionalFrames = 0
        private(set) var additionalBytes: Int64 = 0

        init(recording: UUID, revision: Int, enabled: Bool) {
            self.recording = recording
            self.revision = revision
            self.enabled = enabled
        }

        mutating func decide(candidate: CandidateScore, budget: Budget) -> CaptureDecision {
            guard budget.recording == recording, budget.revision == revision else { return .skip("stale") }
            let t = budget.timestamp
            guard t.isFinite, t >= 0 else { return .skip("timestamp") }
            guard candidate.reason != "tracking" else { return .skip("tracking") }
            if budget.status == "accepted" {
                lastFrame = (t, candidate.pose)
                return .baseline
            }
            guard enabled else { return .skip("disabled") }
            guard budget.status == "skipped" else { return .skip(budget.status) }
            guard let queued = budget.queued, (0...1).contains(queued) else { return .skip("queue") }
            guard budget.diskNormal else { return .skip("disk") }
            guard budget.thermal == .nominal else { return .skip("thermal") }
            guard let lastFrame, t - lastFrame.time >= 0.2 else { return .skip("interval") }
            guard candidate.confident >= 0.5, let overlap = candidate.overlap, overlap <= 0.65,
                  let novelty = candidate.novelty, novelty >= 0.25 else { return .skip("overlap") }
            guard candidate.sharpness >= 0.02 || candidate.nearRelief else { return .skip("flat") }
            let change = BeamCameraMotion(from: lastFrame.pose, to: candidate.pose)
            guard change.isFinite, change.distanceSquared >= 0.04 * 0.04 ||
                    change.rotationCosine < cos(Float.pi / 60) else { return .skip("repeat") }
            // At most two extra frames in two seconds. Account for raw bytes
            // instead of assuming any compression ratio on unknown scenes.
            window.removeAll { t - $0.time >= 2 }
            guard window.count < 2 else { return .skip("burst_limit") }
            let remaining = 26 * 1024 * 1024 - window.reduce(0) { $0 + $1.bytes }
            guard budget.frameBytes > 0 && budget.frameBytes <= remaining else { return .skip("bytes") }
            window.append((t, budget.frameBytes))
            additionalFrames += 1
            additionalBytes += Int64(budget.frameBytes)
            self.lastFrame = (t, candidate.pose)
            return .additional
        }
    }

    /// Applied only to preview submissions, after the full-rate capture path.
    /// Keep fractional deadlines: 20 Hz on a 30 Hz source needs alternating 1/2-frame gaps.
    struct PreviewCadence {
        let enabled: Bool
        private var policy = PreviewThermal(experiment: .rate)
        private var previous: TimeInterval?
        private var deadline: TimeInterval?
        private var rate = 32

        init(enabled: Bool) { self.enabled = enabled }

        mutating func stop() { self = Self(enabled: enabled) }

        mutating func shouldDraw(at time: TimeInterval, thermal: @autoclosure () -> ProcessInfo.ThermalState) -> Bool {
            guard enabled else { return true }
            guard time.isFinite else { stop(); return true }
            let target = policy.observe(thermal(), at: time).framesPerSecond
            if target != rate || previous.map({ time <= $0 || time - $0 > 0.25 }) == true {
                deadline = nil
            }
            previous = time
            rate = target
            guard rate < 32 else { return true }
            let interval = 1 / Double(rate)
            let due = deadline ?? time
            // Allow sub-millisecond camera clock jitter. Never catch up with a burst after a stall.
            guard time + 0.0005 >= due else { return false }
            deadline = (time - due >= interval ? time : due) + interval
            return true
        }
    }

    enum PreviewExperiment: String { case off, rate, detail }

    /// Compare one preview change at a time. The recommendations have no
    /// connection to the depth filter, warning state or archive writer.
    struct PreviewThermal {
        let experiment: PreviewExperiment
        private var level = 0
        private var lastObservation: TimeInterval?
        private var cooling: (since: TimeInterval, target: Int)?

        init(experiment: PreviewExperiment) { self.experiment = experiment }

        mutating func stop() { self = Self(experiment: experiment) }

        mutating func observe(_ state: ProcessInfo.ThermalState,
                              at time: TimeInterval) -> (framesPerSecond: Int, mapStride: Int) {
            let target: Int
            switch state {
            case .nominal, .fair: target = 0
            case .serious: target = 1
            case .critical: target = 2
            @unknown default: target = 2
            }
            if let previous = lastObservation, time <= previous || time - previous > 1 { cooling = nil }
            lastObservation = time
            if target >= level {
                level = target
                cooling = nil
            } else if let start = cooling, start.target == target {
                if time - start.since >= 20 {
                    level = target
                    cooling = nil
                }
            } else {
                cooling = (time, target)
            }
            return (experiment == .rate ? [32, 20, 15][level] : 32,
                    experiment == .detail ? [1, 2, 4][level] : 1)
        }
    }
    #endif

    #if os(iOS) && (DEBUG || BEAM_DIAGNOSTICS)
    static let enabled = ProcessInfo.processInfo.environment["BEAM_CAPTURE_POLICY_DIAGNOSTICS"] == "1"
    private static let burstEnabled = ProcessInfo.processInfo.environment["BEAM_CAPTURE_BURST_DIAGNOSTICS"] == "1"
    private static let previewMode = PreviewExperiment(
        rawValue: ProcessInfo.processInfo.environment["BEAM_PREVIEW_THERMAL_DIAGNOSTICS"] ?? ""
    ) ?? .off
    private var recording: UUID?
    private var revision: Int?
    private var lastCheck: TimeInterval?
    private var recent: [(timestamp: TimeInterval, sample: Candidate)] = []
    private var burst: Burst?
    private var preview = PreviewThermal(experiment: Self.previewMode)

    mutating func observe(_ capture: BeamCaptureFrame, recording: UUID, revision: Int, tracking: Bool,
                          status: String, queued: Int? = nil, diskNormal: Bool = false, trace: BeamScanTelemetry) {
        guard Self.enabled else { return }
        if self.recording != recording || self.revision != revision {
            if self.recording != recording { preview.stop() }
            recent.removeAll(keepingCapacity: true)
            lastCheck = nil
            burst = Self.burstEnabled ? Burst(recording: recording, revision: revision, enabled: true) : nil
            self.recording = recording
            self.revision = revision
        }
        let timestamp = capture.timestamp
        guard status == "accepted" || lastCheck.map({ timestamp - $0 >= 0.25 }) ?? true else { return }
        lastCheck = timestamp
        let start = ProcessInfo.processInfo.systemUptime
        let previous = trace.lastPublishedCapture(recording: recording).flatMap { committed in
            recent.last { $0.timestamp <= committed && $0.timestamp < timestamp }
        }
        let candidate = capture.withPixels { camera, depth in
            depth.map { Candidate.make(geometry: capture.geometry(for: $0), luma: camera.luma,
                                       depth: $0, tracking: tracking) }
        } ?? nil
        var fields: [String: Any] = ["recording": recording.uuidString, "revision": revision,
                                     "capture_s": timestamp, "status": status, "tracking": tracking]
        if Self.previewMode != .off {
            let state = ProcessInfo.processInfo.thermalState
            let decision = preview.observe(state, at: timestamp)
            fields["thermal"] = state.rawValue
            fields["preview_experiment"] = Self.previewMode.rawValue
            fields["preview_target_fps"] = decision.framesPerSecond
            fields["preview_map_stride"] = decision.mapStride
        }
        if let candidate {
            let score = Self.score(candidate, against: previous?.sample)
            fields["reason"] = score.reason
            fields["sharpness"] = score.sharpness
            fields["confident"] = score.confident
            fields["overlap"] = score.overlap
            fields["novelty"] = score.novelty
            fields["reference_capture_s"] = previous?.timestamp
            if Self.burstEnabled {
                let bytes = BeamScanTelemetry.pixelBufferBytes(capture.capturedImage)
                    + (capture.depthMap.map(BeamScanTelemetry.pixelBufferBytes) ?? 0)
                    + (capture.confidenceMap.map(BeamScanTelemetry.pixelBufferBytes) ?? 0)
                let state = ProcessInfo.processInfo.thermalState
                let budget = Budget(recording: recording, revision: revision, timestamp: timestamp,
                                    status: status, queued: queued, diskNormal: diskNormal, frameBytes: bytes, thermal: state)
                fields["burst_decision"] = burst?.decide(candidate: score, budget: budget).reason
                fields["burst_estimated_raw_bytes"] = bytes
                fields["burst_extra_raw_bytes"] = burst?.additionalBytes
                fields["burst_extra_frames"] = burst?.additionalFrames
                fields["near_relief"] = score.nearRelief
                fields["disk_normal"] = diskNormal
                fields["queued"] = queued
                fields["thermal"] = state.rawValue
            }
            if status == "accepted" {
                // Three writer slots plus a two-frame unpublished block and the previous reference.
                recent.append((timestamp, candidate))
                if recent.count > 6 { recent.removeFirst() }
            }
        } else {
            fields["reason"] = "missing_depth"
        }
        fields["score_ms"] = (ProcessInfo.processInfo.systemUptime - start) * 1000
        trace.mark("candidate_score", fields)
    }
    #endif
}
