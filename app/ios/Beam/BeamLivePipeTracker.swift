// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Associates short cylinder fits in the scan's world coordinate system.
struct BeamLivePipeTracker {
    struct Track: Codable {
        let id: Int
        let firstFrame: Int
        fileprivate(set) var lastFrame: Int
        fileprivate(set) var observations: Int
        fileprivate(set) var fit: BeamPipeFitter.Fit
        fileprivate var lastUpdate: Int

        var isConfirmed: Bool { observations >= 2 }
    }

    private(set) var tracks: [Track] = []
    private var previousFrame: Int?
    private var updateCount = 0
    private(set) var nextID = 1
    private var freeSpaceFrames: [Int: Int] = [:]

    init(restoring tracks: [Track] = [], nextID: Int = 1) {
        self.tracks = tracks
        previousFrame = tracks.map(\.lastFrame).max()
        self.nextID = max(nextID, (tracks.map(\.id).max() ?? 0) + 1)
    }

    @discardableResult
    mutating func update(_ fits: [BeamPipeFitter.Fit], frame: Int,
                         observesFreeSpace: (BeamPipeFitter.Fit) -> Bool = { _ in false }) -> Bool {
        guard previousFrame.map({ frame > $0 }) ?? true else { return false }
        previousFrame = frame
        updateCount += 1
        tracks.removeAll { !$0.isConfirmed && updateCount - $0.lastUpdate > 8 }

        var currentFreeSpace: [Int: Int] = [:]
        for track in tracks where track.isConfirmed && observesFreeSpace(track.fit) {
            currentFreeSpace[track.id] = freeSpaceFrames[track.id, default: 0] + 1
        }
        freeSpaceFrames = currentFreeSpace

        var updated: [Int] = []
        for fit in fits where Self.valid(fit) && !observesFreeSpace(fit) {
            guard !tracks.contains(where: { Self.isOversizedAlternative(fit, to: $0) }) else { continue }
            let match = tracks.indices.compactMap { index -> (Int, Float)? in
                Self.matchError(fit, with: tracks[index].fit).map { (index, $0) }
            }.min { $0.1 < $1.1 }
            if let (index, _) = match {
                let track = tracks[index]
                guard track.lastFrame != frame, freeSpaceFrames[track.id] == nil else { continue }
                tracks[index].fit = Self.combine(track.fit, fit, observations: track.observations)
                tracks[index].lastFrame = frame
                tracks[index].observations += 1
                tracks[index].lastUpdate = updateCount
                updated.append(track.id)
            } else {
                guard nextID <= Int(Int32.max) else { continue }
                tracks.append(Track(id: nextID, firstFrame: frame, lastFrame: frame,
                                    observations: 1, fit: fit, lastUpdate: updateCount))
                updated.append(nextID)
                nextID += 1
            }
        }
        let refuted = Set(freeSpaceFrames.compactMap { $0.value >= 3 ? $0.key : nil })
        if !refuted.isEmpty { tracks.removeAll { refuted.contains($0.id) } }
        if !updated.isEmpty {
            var changed = Set(updated)
            for id in updated {
                if let survivor = consolidate(id) { changed.insert(survivor) }
            }
            let supported = tracks.filter { $0.observations >= 3 }
            let changedSupports = supported.filter { changed.contains($0.id) }
            tracks.removeAll { candidate in
                let alternatives = changed.contains(candidate.id) ? supported : changedSupports
                return alternatives.contains {
                    Self.isOversizedAlternative(candidate.fit, to: $0, observations: candidate.observations)
                }
            }
        }
        let remaining = Set(tracks.map(\.id))
        freeSpaceFrames = freeSpaceFrames.filter { remaining.contains($0.key) }
        return !refuted.isEmpty
    }

    static func observesFreeSpace(for fit: BeamPipeFitter.Fit, depth: BeamDepthPixels,
                                  geometry: BeamLiDARGeometry) -> Bool {
        let span = fit.end - fit.start
        let position = geometry.cameraToWorld.columns.3
        let towardAxis = (fit.start + fit.end) * 0.5 - SIMD3(position.x, position.y, position.z)
        let cameraDistance = simd_length(towardAxis)
        // Looking along an open pipe can show the background through its bore.
        guard cameraDistance > 0.3, fit.length > 0,
              abs(simd_dot(span, towardAxis) / (fit.length * cameraDistance)) < 0.8 else { return false }
        return [Float(0.15), 0.325, 0.50, 0.675, 0.85].allSatisfy {
            BeamLivePipeTopology.observesFreeSpace(at: fit.start + span * $0, depth: depth, geometry: geometry)
        }
    }

    private static func isOversizedAlternative(_ wide: BeamPipeFitter.Fit, to supported: Track,
                                               observations: Int? = nil) -> Bool {
        let narrow = supported.fit
        guard supported.observations >= 3,
              wide.outsideDiameter >= narrow.outsideDiameter * 1.5,
              wide.radialRMSError >= narrow.radialRMSError + 0.0004 else { return false }
        let axis = (narrow.end - narrow.start) / narrow.length
        let other = (wide.end - wide.start) / wide.length
        let directionAgreement = abs(simd_dot(axis, other))
        let almostParallel = directionAgreement >= cos(Float.pi / 18)
        // Repeated estimates from overlapping depth windows can keep a weak fit alive.
        // Reassess it when the narrower track has at least twice as much support.
        let weakerTrack = observations.map { $0 >= 2 && $0 <= supported.observations / 2 } ?? false
        guard almostParallel || (weakerTrack && directionAgreement >= cos(Float.pi / 15)) else { return false }
        let start = simd_dot(wide.start - narrow.start, axis)
        let end = simd_dot(wide.end - narrow.start, axis)
        let low = max(0, min(start, end))
        let high = min(narrow.length, max(start, end))
        let overlap = high - low
        let sharedSpan = almostParallel && overlap >= max(0.20, min(narrow.length, wide.length) * 0.70,
                                                          max(narrow.length, wide.length) * 0.60)
        let checkContinuousOverlap = weakerTrack && overlap >= max(0.20, wide.length * 0.60)
        guard sharedSpan || checkContinuousOverlap else { return false }
        // Check the middle and at least one adjacent quarter of the shared
        // span. A tilted alternative can leave the barrel toward one end.
        let coreRadius = narrow.outsideDiameter * 0.5 + 0.007
        func isInsideBarrel(at fraction: Float) -> Bool {
            let point = narrow.start + axis * (low + overlap * fraction)
            return simd_length(simd_cross(point - wide.start, other)) <= coreRadius
        }
        if sharedSpan && isInsideBarrel(at: 0.5) && (isInsideBarrel(at: 0.25) || isInsideBarrel(at: 0.75)) {
            return true
        }
        guard checkContinuousOverlap else { return false }
        // Check for continuous core overlap instead of accepting a crossing at one sample.
        let offset = simd_cross(narrow.start + axis * low - wide.start, other)
        let slope = simd_cross(axis, other)
        let slopeSquared = simd_length_squared(slope)
        let radiusSquared = coreRadius * coreRadius
        if slopeSquared * overlap * overlap < 0.000_000_01 {
            return simd_length_squared(offset) <= radiusSquared
        }
        let closest = -simd_dot(offset, slope) / slopeSquared
        let margin = radiusSquared - simd_length_squared(offset + slope * closest)
        guard margin > 0 else { return false }
        let halfLength = sqrt(margin / slopeSquared)
        let inside = min(overlap, closest + halfLength) - max(0, closest - halfLength)
        return inside >= max(0.20, overlap * 0.40)
    }

    private mutating func consolidate(_ updated: Int) -> Int? {
        guard let index = tracks.firstIndex(where: { $0.id == updated && $0.isConfirmed }),
              let duplicate = tracks.indices.first(where: {
                  $0 != index && tracks[$0].isConfirmed && Self.overlappingAxes(tracks[index].fit, tracks[$0].fit)
              }) else { return nil }
        let earlier = min(index, duplicate), later = max(index, duplicate)
        let previous = tracks[earlier], newer = tracks[later]
        // Keep the earlier identifier when evidence is comparable. A short early fit
        // can otherwise replace an axis measured over a substantially longer span.
        let newerIsStronger = newer.observations / 2 >= previous.observations &&
            newer.fit.length > previous.fit.length * 1.5 &&
            newer.fit.radialRMSError <= previous.fit.radialRMSError
        let retained = newerIsStronger ? later : earlier
        let removed = newerIsStronger ? earlier : later
        let stable = tracks[retained], incoming = tracks[removed]
        guard !Self.isOversizedAlternative(incoming.fit, to: stable),
              !Self.isOversizedAlternative(stable.fit, to: incoming) else { return nil }
        tracks[retained].fit = newerIsStronger
            ? Self.extendAlongAxis(stable.fit, using: incoming.fit)
            : Self.combine(stable.fit, incoming.fit, observations: stable.observations, mergingTracks: true)
        tracks[retained].lastFrame = max(stable.lastFrame, incoming.lastFrame)
        tracks[retained].observations = max(stable.observations, incoming.observations)
        tracks[retained].lastUpdate = max(stable.lastUpdate, incoming.lastUpdate)
        tracks.remove(at: removed)
        return stable.id
    }

    static func overlappingAxes(_ a: BeamPipeFitter.Fit, _ b: BeamPipeFitter.Fit) -> Bool {
        let d = (a.end - a.start) / a.length
        let e = (b.end - b.start) / b.length
        guard abs(simd_dot(d, e)) >= cos(Float.pi / 15) else { return false }
        let bStart = simd_dot(b.start - a.start, d)
        let bEnd = simd_dot(b.end - a.start, d)
        let low = max(0, min(bStart, bEnd))
        let high = min(a.length, max(bStart, bEnd))
        let overlap = high - low
        guard overlap >= max(0.10, min(a.length, b.length) * 0.60) else { return false }
        let tolerance = axisOverlapTolerance(a, b)
        // Require shared coverage and a sub-radius center offset through that
        // coverage. Neighboring pipes whose barrels overlap stay independent.
        return [Float(0.40), 0.50, 0.60].allSatisfy { fraction in
            let p = a.start + d * (low + overlap * fraction)
            return simd_length(simd_cross(p - b.start, e)) <= tolerance
        }
    }

    private static func axisOverlapTolerance(_ a: BeamPipeFitter.Fit, _ b: BeamPipeFitter.Fit) -> Float {
        min(0.030, min(a.outsideDiameter, b.outsideDiameter) * 0.44)
    }

    private static func extendAlongAxis(_ stable: BeamPipeFitter.Fit, using shorter: BeamPipeFitter.Fit) -> BeamPipeFitter.Fit {
        let length = stable.length
        let axis = (stable.end - stable.start) / length
        let tolerance = axisOverlapTolerance(stable, shorter)
        func axialPosition(_ point: SIMD3<Float>) -> Float? {
            let relative = point - stable.start
            let along = simd_dot(relative, axis)
            return simd_length(relative - axis * along) <= tolerance ? along : nil
        }
        // A weak fit can extend the measured span only where its endpoints agree with the established axis.
        let positions = [axialPosition(shorter.start), axialPosition(shorter.end)].compactMap { $0 }
        let start = min(0, positions.min() ?? 0)
        let end = max(length, positions.max() ?? length)
        return BeamPipeFitter.Fit(start: stable.start + axis * start, end: stable.start + axis * end,
                                   outsideDiameter: stable.outsideDiameter, radialRMSError: stable.radialRMSError,
                                   angularCoverageDegrees: stable.angularCoverageDegrees)
    }

    fileprivate static func valid(_ fit: BeamPipeFitter.Fit) -> Bool {
        fit.length.isFinite && fit.length >= 0.12 && fit.outsideDiameter.isFinite
            && (0.024...0.60).contains(fit.outsideDiameter) && fit.radialRMSError.isFinite
            && fit.radialRMSError >= 0 && fit.angularCoverageDegrees.isFinite
            && (0...360).contains(fit.angularCoverageDegrees)
    }

    private static func matchError(_ observation: BeamPipeFitter.Fit, with track: BeamPipeFitter.Fit) -> Float? {
        let axis = (track.end - track.start) / track.length
        let otherAxis = (observation.end - observation.start) / observation.length
        let directionAgreement = abs(simd_dot(axis, otherAxis))
        guard directionAgreement > cos(Float.pi / 15) else { return nil }

        let a = simd_dot(observation.start - track.start, axis)
        let b = simd_dot(observation.end - track.start, axis)
        let low = max(0, min(a, b))
        let high = min(track.length, max(a, b))
        // A new observation must reach the old segment to extend it.
        guard high - low >= -0.025 else { return nil }
        let middle = track.start + axis * ((low + high) * 0.5)
        let offset = simd_length(simd_cross(middle - observation.start, otherAxis))
        let tolerance = max(0.016, min(0.038, min(observation.outsideDiameter, track.outsideDiameter) * 0.34))
        guard offset <= tolerance else { return nil }
        return offset + 0.10 * (1 - directionAgreement)
    }

    private static func combine(_ fixed: BeamPipeFitter.Fit, _ next: BeamPipeFitter.Fit,
                                observations: Int, mergingTracks: Bool = false) -> BeamPipeFitter.Fit {
        let previous = (fixed.end - fixed.start) / fixed.length
        var new = (next.end - next.start) / next.length
        if simd_dot(previous, new) < 0 { new = -new }
        let weight = 1 / Float(min(12, max(3, observations + 1)))
        var direction = simd_normalize(previous + (new - previous) * weight)
        let midpoint = (fixed.start + fixed.end) * 0.5
        let projection = next.start + new * simd_dot(midpoint - next.start, new)
        let translation = projection - midpoint
        var origin = midpoint + translation * weight
        let spanRatio = next.length / (fixed.length * 0.5)
        if !mergingTracks, spanRatio < 1 {
            // A short observation can update the supported span normally.
            // Limit updates that extrapolate a large shift at either old end.
            let halfRotation = (direction - previous) * (fixed.length * 0.5)
            let centerShift = origin - midpoint
            let endShift = max(simd_length(centerShift - halfRotation), simd_length(centerShift + halfRotation))
            if endShift > 0.025 {
                let axisWeight = weight * spanRatio * spanRatio
                direction = simd_normalize(previous + (new - previous) * axisWeight)
                origin = midpoint + translation * axisWeight
            }
        }
        let bounds = [fixed.start, fixed.end, next.start, next.end].map { simd_dot($0 - origin, direction) }
        return BeamPipeFitter.Fit(start: origin + direction * bounds.min()!,
                                   end: origin + direction * bounds.max()!,
                                   outsideDiameter: fixed.outsideDiameter + (next.outsideDiameter - fixed.outsideDiameter) * weight,
                                   radialRMSError: fixed.radialRMSError + (next.radialRMSError - fixed.radialRMSError) * weight,
                                   angularCoverageDegrees: max(fixed.angularCoverageDegrees, next.angularCoverageDegrees))
    }
}

/// Derives project axes from the current measurements. The tracker continues to use the measured fits.
enum BeamLivePipeAlignment {
    struct Axis {
        let start: SIMD3<Float>
        let end: SIMD3<Float>

        init(start: SIMD3<Float>, end: SIMD3<Float>) {
            self.start = start
            self.end = end
        }

        init(measured fit: BeamPipeFitter.Fit) {
            self.init(start: fit.start, end: fit.end)
        }
    }

    private struct Run {
        let id: Int
        let fit: BeamPipeFitter.Fit
        let center: SIMD3<Float>
        let direction: SIMD3<Float>
        let length: Float
        let weight: Float

        init(_ track: BeamLivePipeTracker.Track) {
            id = track.id
            fit = track.fit
            center = fit.start + (fit.end - fit.start) * 0.5
            length = fit.length
            direction = (fit.end - fit.start) / length
            weight = Float(min(8, track.observations)) * min(length, 2)
        }

        func axis(center: SIMD3<Float>, parallelTo guide: SIMD3<Float>) -> Axis {
            let halfLength = (simd_dot(direction, guide) >= 0 ? length : -length) * 0.5
            return Axis(start: center - guide * halfLength, end: center + guide * halfLength)
        }
    }

    private static let shiftLimit: Float = 0.025

    static func propose(from tracks: [BeamLivePipeTracker.Track], protecting anchored: Set<Int> = []) -> [Int: Axis] {
        let runs = tracks.filter { $0.observations >= 3 && !anchored.contains($0.id) }.map(Run.init)
        var groups: [[Run]] = []
        for run in runs {
            if let i = groups.firstIndex(where: { $0.allSatisfy { compatible($0, run) } }) {
                groups[i].append(run)
            } else {
                groups.append([run])
            }
        }

        var axes: [Int: Axis] = [:]
        for group in groups where group.count >= 2 {
            let reference = group[0].direction
            let direction = simd_normalize(group.reduce(.zero) { sum, run in
                sum + run.direction * (simd_dot(reference, run.direction) >= 0 ? run.weight : -run.weight)
            })
            let evenlySpaced = regularCenters(group, direction: direction)
            let regular = projects(group, direction: direction, centers: evenlySpaced)
            let proposed = regular ?? projects(group, direction: direction, centers: nil)
            for (id, axis) in proposed ?? [:] { axes[id] = axis }
        }
        return axes
    }

    private static func compatible(_ a: Run, _ b: Run) -> Bool {
        let dot = simd_dot(a.direction, b.direction)
        guard abs(dot) >= cos(Float.pi / 36) else { return false }
        let delta = b.center - a.center
        let middle = simd_dot(delta, a.direction)
        let half = b.length * abs(dot) * 0.5
        let low = max(-a.length * 0.5, middle - half)
        let high = min(a.length * 0.5, middle + half)
        guard high - low >= max(0.12, min(a.length, b.length) * 0.40) else { return false }
        let clearance = max(0.035, (a.fit.outsideDiameter + b.fit.outsideDiameter) * 0.5 - 0.008)
        return [low, high].allSatisfy { station in
            let offset = delta + b.direction * ((station - middle) / dot) - a.direction * station
            return (clearance...0.60).contains(simd_length(offset))
        }
    }

    private static func projects(_ runs: [Run], direction: SIMD3<Float>,
                                 centers: [Int: SIMD3<Float>]?) -> [Int: Axis]? {
        var projections: [Int: Axis] = [:]
        var lanes: [(center: SIMD3<Float>, diameter: Float)] = []
        for run in runs {
            let center = centers?[run.id] ?? run.center
            for lane in lanes {
                let delta = center - lane.center
                let lateral = delta - direction * simd_dot(delta, direction)
                let clearance = max(0.035, (run.fit.outsideDiameter + lane.diameter) * 0.5 - 0.008)
                guard simd_length(lateral) >= clearance else { return nil }
            }
            lanes.append((center, run.fit.outsideDiameter))
            let axis = run.axis(center: center, parallelTo: direction)
            let shift = max(simd_distance(axis.start, run.fit.start), simd_distance(axis.end, run.fit.end))
            guard shift <= shiftLimit else { return nil }
            if shift > 0.0005 { projections[run.id] = axis }
        }
        return projections
    }

    private static func regularCenters(_ runs: [Run], direction: SIMD3<Float>) -> [Int: SIMD3<Float>]? {
        guard runs.count >= 3 else { return nil }
        let origin = runs[0].center
        let offsets = runs.map { run -> SIMD3<Float> in
            let delta = run.center - origin
            return delta - direction * simd_dot(delta, direction)
        }
        let middle = offsets.reduce(.zero, +) / Float(runs.count)
        guard let far = offsets.max(by: {
            simd_distance_squared($0, middle) < simd_distance_squared($1, middle)
        }), simd_distance(far, middle) > 0.035 else { return nil }
        let row = simd_normalize(far - middle)
        let stations = offsets.enumerated().map {
            (index: $0.offset, offset: $0.element, distance: simd_dot($0.element - middle, row))
        }.sorted { $0.distance < $1.distance }
        guard stations.allSatisfy({ simd_distance($0.offset, middle + row * $0.distance) <= 0.012 }),
              let first = stations.first, let last = stations.last else { return nil }
        let pitch = (last.distance - first.distance) / Float(stations.count - 1)
        let deviation = min(0.015, pitch * 0.10)
        let gaps = zip(stations, stations.dropFirst()).map { $1.distance - $0.distance }
        guard gaps.allSatisfy({ abs($0 - pitch) <= deviation }) else { return nil }
        var centers: [Int: SIMD3<Float>] = [:]
        let midpoint = Float(stations.count - 1) * 0.5
        for (i, station) in stations.enumerated() {
            let run = runs[station.index]
            let target = middle + row * ((Float(i) - midpoint) * pitch)
            centers[run.id] = run.center + target - station.offset
        }
        return centers
    }
}

/// Capture suggestions stay separate from the project axes approved for export.
enum BeamLivePipeObservations {
    struct Snapshot {
        let tracks: [BeamLivePipeTracker.Track]
        let equipment: [BeamPipeEquipment]
        let joints: [BeamLivePipeTopology.Joint]
        let projectAxes: [Int: BeamLivePipeAlignment.Axis]
        let nextTrackID: Int

        init(tracks: [BeamLivePipeTracker.Track] = [], equipment: [BeamPipeEquipment] = [],
             joints: [BeamLivePipeTopology.Joint] = [], projectAxes: [Int: BeamLivePipeAlignment.Axis]? = nil,
             nextTrackID: Int = 1) {
            self.tracks = tracks
            self.nextTrackID = max(nextTrackID, (tracks.map(\.id).max() ?? 0) + 1)
            self.equipment = equipment
            self.joints = joints
            let anchored = Set(equipment.flatMap { $0.ports.map(\.axisID) } + joints.flatMap { $0.ports.map(\.trackID) })
            self.projectAxes = projectAxes ?? BeamLivePipeAlignment.propose(from: tracks, protecting: anchored)
        }

        func showingEdits(_ network: BeamPipeNetwork) -> Self {
            let hiddenTracks = Set(network.hiddenDetectionIDs ?? [])
            let hiddenEquipment = Set(network.hiddenEquipmentKeys ?? [])
            guard !hiddenTracks.isEmpty || !hiddenEquipment.isEmpty else { return self }
            return Self(tracks: tracks.filter { !hiddenTracks.contains($0.id) },
                        equipment: equipment.filter { !hiddenEquipment.contains($0.key) },
                        joints: joints.filter { $0.ports.allSatisfy { !hiddenTracks.contains($0.trackID) } },
                        projectAxes: projectAxes, nextTrackID: nextTrackID)
        }
    }

    private struct Archive: Codable {
        let version: Int
        let fingerprint: String
        let tracks: [BeamLivePipeTracker.Track]
        let equipment: [BeamPipeEquipment]?
        let joints: [BeamLivePipeTopology.Joint]?
        let nextTrackID: Int?
    }

    private static let fileName = "pipe-observations.json"
    private static let maximumBytes = 4 * 1024 * 1024

    static func load(from scan: URL, fingerprint: String, frameCount: Int) throws -> [BeamLivePipeTracker.Track] {
        try loadSnapshot(from: scan, fingerprint: fingerprint, frameCount: frameCount).tracks
    }

    static func loadSnapshot(from scan: URL, fingerprint: String, frameCount: Int) throws -> Snapshot {
        let url = scan.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot() }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? .max) <= maximumBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
        let equipment = archive.equipment ?? []
        let joints = archive.joints ?? []
        let ids = Set(archive.tracks.map(\.id))
        guard (1...4).contains(archive.version), archive.fingerprint == fingerprint,
              Set(joints.map(\.key)).count == joints.count,
              joints.allSatisfy({ joint in joint.isValid && joint.ports.allSatisfy { ids.contains($0.trackID) } }),
              ids.count == archive.tracks.count,
              Set(equipment.map(\.key)).count == equipment.count,
              equipment.allSatisfy({ box in box.isValid && box.ports.allSatisfy { ids.contains($0.axisID) } }),
              archive.tracks.allSatisfy({ track in
                  (1...Int(Int32.max)).contains(track.id) && track.firstFrame > 0 &&
                      track.lastFrame > track.firstFrame && track.lastFrame <= frameCount &&
                      track.isConfirmed && track.observations <= track.lastFrame - track.firstFrame + 1 &&
                      BeamLivePipeTracker.valid(track.fit)
              }) else { throw CocoaError(.fileReadCorruptFile) }
        let firstAvailableID = (ids.max() ?? 0) + 1
        let nextTrackID = archive.nextTrackID ?? firstAvailableID
        guard (firstAvailableID...(Int(Int32.max) + 1)).contains(nextTrackID) else { throw CocoaError(.fileReadCorruptFile) }
        return Snapshot(tracks: archive.tracks, equipment: equipment, joints: joints, nextTrackID: nextTrackID)
    }

    static func save(_ tracks: [BeamLivePipeTracker.Track], equipment: [BeamPipeEquipment] = [],
                     joints: [BeamLivePipeTopology.Joint] = [], to scan: URL, fingerprint: String,
                     nextTrackID: Int = 1) throws {
        let confirmed = tracks.filter(\.isConfirmed)
        let url = scan.appendingPathComponent(fileName)
        guard !confirmed.isEmpty || nextTrackID > 1 || FileManager.default.fileExists(atPath: url.path) else { return }
        let nextTrackID = max(nextTrackID, (tracks.map(\.id).max() ?? 0) + 1)
        let archive = Archive(version: 4, fingerprint: fingerprint, tracks: confirmed,
                              equipment: equipment, joints: joints, nextTrackID: nextTrackID)
        let data = try JSONEncoder().encode(archive)
        guard data.count <= maximumBytes else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }
}

/// Observes published RGB-D frames without adding a queue of RGB buffers or fits.
final class BeamLivePipeCapture {
    private let queue = DispatchQueue(label: "org.beam.capture-pipes", qos: .utility)
    private let available = DispatchSemaphore(value: 1)
    private let modeLock = NSLock()
    private let scan: URL
    private var lastCheckpointAttempt: TimeInterval?
    private var enabled: Bool
    private var pendingDepth: BeamScanStore.Frame.DepthSample?
    private var lastSubmitted: TimeInterval?
    private var detector = BeamLivePipeDetector()
    private var tracker: BeamLivePipeTracker
    private var topology: BeamLivePipeTopology
    private var confirmedEquipment: [String: BeamPipeEquipment]
    private var recentEquipment: [String: BeamPipeEquipment] = [:]
    private let onUpdate: (BeamLivePipeCapture, BeamLivePipeObservations.Snapshot) -> Void

    init(scan: URL, enabled: Bool, restoring: BeamLivePipeObservations.Snapshot,
         onUpdate: @escaping (BeamLivePipeCapture, BeamLivePipeObservations.Snapshot) -> Void) {
        self.scan = scan
        self.enabled = enabled
        tracker = BeamLivePipeTracker(restoring: restoring.tracks, nextID: restoring.nextTrackID)
        topology = BeamLivePipeTopology(restoring: restoring.joints)
        confirmedEquipment = Dictionary(uniqueKeysWithValues: restoring.equipment.map { ($0.key, $0) })
        self.onUpdate = onUpdate
    }

    func setEnabled(_ enabled: Bool) {
        modeLock.lock()
        self.enabled = enabled
        modeLock.unlock()
    }

    private var isEnabled: Bool {
        modeLock.lock()
        defer { modeLock.unlock() }
        return enabled
    }

    // The writer's serial event queue owns the staged depth and submission cadence.
    func stage(_ frame: BeamScanStore.Frame) {
        guard isEnabled, frame.metadata.hasConfidence,
              lastSubmitted.map({ frame.metadata.timestamp - $0 >= 0.8 }) ?? true else {
            pendingDepth = nil
            return
        }
        pendingDepth = frame.copyDepth()
    }

    func publish(_ summary: BeamScanStore.Summary) {
        let depth = pendingDepth
        pendingDepth = nil
        guard let depth, isEnabled, available.wait(timeout: .now()) == .success else { return }
        lastSubmitted = depth.metadata.timestamp
        queue.async {
            defer { self.available.signal() }
            let geometry = depth.metadata.geometry
            let removedAxis = depth.withPixels { pixels in
                let fits = self.detector.update(depth: pixels, geometry: geometry)
                return self.tracker.update(fits, frame: summary.frameCount) {
                    BeamLivePipeTracker.observesFreeSpace(for: $0, depth: pixels, geometry: geometry)
                }
            }
            let position = geometry.cameraToWorld.columns.3
            let camera = SIMD3(position.x, position.y, position.z)
            self.updateEquipment(near: camera)
            let equipment = self.equipment
            depth.withPixels { pixels in
                self.topology.update(tracks: self.tracker.tracks, equipment: equipment, near: camera, observesFreeSpace: {
                    BeamLivePipeTopology.observesFreeSpace(at: $0, depth: pixels, geometry: geometry)
                }) { visit in
                    self.detector.visitSurfaceSamples(visit)
                }
            }
            // This runs after index publication and stays off the raw writer's queue.
            let time = depth.metadata.timestamp
            let checkpointDue = self.lastCheckpointAttempt.map { time - $0 >= 5 } ?? true
            if let fingerprint = summary.coordinateFingerprint,
               removedAxis || (checkpointDue && self.tracker.tracks.contains(where: \.isConfirmed)) {
                self.lastCheckpointAttempt = time
                self.saveObservations(equipment: equipment, fingerprint: fingerprint)
            }
            let snapshot = BeamLivePipeObservations.Snapshot(tracks: self.tracker.tracks,
                equipment: equipment, joints: self.topology.joints, nextTrackID: self.tracker.nextID)
            DispatchQueue.main.async { self.onUpdate(self, snapshot) }
        }
    }

    private var equipment: [BeamPipeEquipment] {
        confirmedEquipment.values.sorted { $0.key < $1.key }
    }

    private func updateEquipment(near camera: SIMD3<Float>) {
        let axes = tracker.tracks.filter(\.isConfirmed).map { BeamPipeEquipmentDetector.Axis(id: $0.id, fit: $0.fit) }
        let ids = Set(axes.map(\.id))
        confirmedEquipment = confirmedEquipment.filter { _, box in
            box.ports.allSatisfy { ids.contains($0.axisID) }
        }
        let current = BeamPipeEquipmentDetector.detect(axes: axes, near: camera) { visit in
            self.detector.visitEquipmentPoints(visit)
        }
        var recent: [String: BeamPipeEquipment] = [:]
        for box in current where confirmedEquipment[box.key] == nil {
            let previousBody = confirmedEquipment.values.first { box.matchesBody($0) }
            if let previousBody {
                guard box.ports.count > previousBody.ports.count,
                      previousBody.ports.allSatisfy({ port in
                          box.ports.contains { $0.axisID == port.axisID && $0.atStart == port.atStart }
                      }) else { continue }
            }
            if let previous = recentEquipment[box.key], simd_distance(previous.center, box.center) <= 0.05,
               simd_reduce_max(abs(previous.size - box.size)) <= 0.05 {
                if let previousBody { confirmedEquipment.removeValue(forKey: previousBody.key) }
                confirmedEquipment[box.key] = box
            } else {
                recent[box.key] = box
            }
        }
        recentEquipment = recent
    }

    private func saveObservations(equipment: [BeamPipeEquipment], fingerprint: String) {
        do {
            try BeamLivePipeObservations.save(tracker.tracks, equipment: equipment, joints: topology.joints,
                                              to: scan, fingerprint: fingerprint, nextTrackID: tracker.nextID)
        } catch {
            NSLog("Beam could not save detected pipe axes: %@", error.localizedDescription)
        }
    }

    /// Called after the raw writer has finished publishing all committed frames.
    func finish(fingerprint: String?, completion: @escaping () -> Void) {
        queue.async {
            if let fingerprint { self.saveObservations(equipment: self.equipment, fingerprint: fingerprint) }
            completion()
        }
    }
}
