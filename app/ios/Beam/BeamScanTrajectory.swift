// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CryptoKit
import Foundation
import simd

/// Sparse, derived poses. Ordinals count every frame of the reader's selected
/// passes in capture order, before any sampling, quality or visibility filter.
struct BeamScanTrajectory {
    enum Mode: String, Codable { case original, refined }
    enum Evidence: String, Codable { case original, registered, interpolated }
    enum Failure: Error { case invalidDocument, staleInput }

    private struct Entry: Codable {
        let ordinal: Int
        let pose: [Float]
        let evidence: Evidence
    }

    private struct Document: Codable {
        let version: Int
        let inputKey: String
        let frameCount: Int
        let mode: Mode
        let entries: [Entry]
        let identifier: String
    }

    static let original = BeamScanTrajectory()
    private static let version = 1

    let mode: Mode
    let identifier: String
    let inputKey: String
    private let frameCount: Int
    private let poses: [Int: simd_float4x4]
    private let interpolated: Set<Int>

    private init() {
        mode = .original
        identifier = "original"
        inputKey = ""
        frameCount = 0
        poses = [:]
        interpolated = []
    }

    init(reader: BeamScanStore.Reader, poses: [Int: simd_float4x4], interpolated: Set<Int> = [],
         while shouldContinue: () -> Bool = { true }) throws {
        guard shouldContinue() else { throw CancellationError() }
        guard interpolated.isSubset(of: poses.keys) else { throw Failure.invalidDocument }
        if poses.isEmpty {
            self = .original
            return
        }
        let input = try Self.inputKey(reader: reader, while: shouldContinue)
        try self.init(input: input, count: reader.summary.frameCount, poses: poses, interpolated: interpolated)
    }

    private init(input: String, count: Int, poses: [Int: simd_float4x4], interpolated: Set<Int>) throws {
        mode = .refined
        frameCount = count
        inputKey = input
        self.interpolated = interpolated
        var digest = SHA256()
        digest.update(data: Data("BeamTrajectory/\(Self.version)/\(input)/\(count)/".utf8))
        var validated: [Int: simd_float4x4] = [:]
        for ordinal in poses.keys.sorted() {
            guard (0..<count).contains(ordinal), let pose = poses[ordinal],
                  let values = BeamScanStore.archivePose(pose), values.allSatisfy(\.isFinite),
                  Self.isRigid(pose) else { throw Failure.invalidDocument }
            validated[ordinal] = Self.matrix(values)
            let kind: Evidence = interpolated.contains(ordinal) ? .interpolated : .registered
            digest.update(data: Data("\(ordinal)/\(kind.rawValue)/".utf8))
            values.map { $0.bitPattern.littleEndian }.withUnsafeBytes { digest.update(bufferPointer: $0) }
        }
        self.poses = validated
        identifier = digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func inputKey(reader: BeamScanStore.Reader, while shouldContinue: () -> Bool = { true }) throws -> String {
        guard shouldContinue() else { throw CancellationError() }
        guard let digest = reader.overviewFingerprint(while: shouldContinue) else {
            if !shouldContinue() { throw CancellationError() }
            throw Failure.staleInput
        }
        // No result ID or display filter belongs in the input to registration.
        return "rgbd-pass-bounded-v1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    func pose(at ordinal: Int) -> simd_float4x4? { poses[ordinal] }

    func evidence(at ordinal: Int) -> Evidence {
        if interpolated.contains(ordinal) { return .interpolated }
        return poses[ordinal] == nil ? .original : .registered
    }

    func validate(reader: BeamScanStore.Reader, while shouldContinue: () -> Bool = { true }) throws {
        guard shouldContinue() else { throw CancellationError() }
        if mode == .original { return }
        guard frameCount == reader.summary.frameCount,
              try Self.inputKey(reader: reader, while: shouldContinue) == inputKey else { throw Failure.staleInput }
    }

    /// The caller owns the cache location. No derived data is written to the RGB-D blocks.
    func write(to url: URL, while shouldContinue: () -> Bool = { true }) throws {
        guard shouldContinue() else { throw CancellationError() }
        let entries = try poses.keys.sorted().map { ordinal in
            guard shouldContinue() else { throw CancellationError() }
            return Entry(ordinal: ordinal, pose: BeamScanStore.archivePose(poses[ordinal]!)!, evidence: evidence(at: ordinal))
        }
        let value = Document(version: Self.version, inputKey: inputKey, frameCount: frameCount, mode: mode,
                             entries: entries, identifier: identifier)
        let encoded = try JSONEncoder().encode(value)
        guard encoded.count <= 32 * 1024 * 1024 else { throw Failure.invalidDocument }
        guard shouldContinue() else { throw CancellationError() }
        try encoded.write(to: url, options: .atomic)
    }

    static func load(from url: URL, reader: BeamScanStore.Reader,
                     while shouldContinue: () -> Bool = { true }) throws -> Self {
        guard shouldContinue() else { throw CancellationError() }
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true, let size = metadata.fileSize,
              size > 0, size <= 32 * 1024 * 1024 else { throw Failure.invalidDocument }
        let data = try Data(contentsOf: url)
        guard data.count == size, let value = try? JSONDecoder().decode(Document.self, from: data),
              value.version == version else { throw Failure.invalidDocument }
        if value.mode == .original {
            guard value.inputKey.isEmpty, value.frameCount == 0, value.entries.isEmpty,
                  value.identifier == original.identifier else { throw Failure.invalidDocument }
            return .original
        }
        guard value.frameCount == reader.summary.frameCount,
              try inputKey(reader: reader, while: shouldContinue) == value.inputKey else { throw Failure.staleInput }
        guard !value.entries.isEmpty, value.entries.count <= value.frameCount else { throw Failure.invalidDocument }
        var poses: [Int: simd_float4x4] = [:]
        var interpolated = Set<Int>()
        var previous = -1
        for entry in value.entries {
            guard shouldContinue() else { throw CancellationError() }
            guard entry.ordinal > previous, entry.pose.count == 16, entry.evidence != .original else {
                throw Failure.invalidDocument
            }
            previous = entry.ordinal
            poses[entry.ordinal] = matrix(entry.pose)
            if entry.evidence == .interpolated { interpolated.insert(entry.ordinal) }
        }
        let decoded = try Self(input: value.inputKey, count: value.frameCount, poses: poses, interpolated: interpolated)
        guard shouldContinue() else { throw CancellationError() }
        guard decoded.identifier == value.identifier else { throw Failure.invalidDocument }
        return decoded
    }

    private static func matrix(_ values: [Float]) -> simd_float4x4 {
        func column(_ i: Int) -> SIMD4<Float> { SIMD4(values[i], values[i + 1], values[i + 2], values[i + 3]) }
        return simd_float4x4(columns: (column(0), column(4), column(8), column(12)))
    }

    private static func isRigid(_ pose: simd_float4x4) -> Bool {
        let (x, y, z, _) = pose.columns
        return abs(simd_length_squared(x) - 1) < 0.001 && abs(simd_length_squared(y) - 1) < 0.001 &&
            abs(simd_length_squared(z) - 1) < 0.001 && abs(simd_dot(x, y)) < 0.001 &&
            abs(simd_dot(x, z)) < 0.001 && abs(simd_dot(y, z)) < 0.001 &&
            abs(simd_determinant(pose) - 1) < 0.001
    }
}
