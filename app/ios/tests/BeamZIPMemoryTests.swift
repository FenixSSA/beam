// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Darwin
import Foundation

@main
enum BeamZIPMemoryTests {
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("ZIP memory regression: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }

        let geometry = root.appendingPathComponent("mesh.obj")
        let material = root.appendingPathComponent("mesh.mtl")
        let texture = root.appendingPathComponent("texture.jpg")
        let output = root.appendingPathComponent("model.zip")
        try Data("mtllib mesh.mtl\nv 0 0 0\n".utf8).write(to: geometry)
        try Data("newmtl scan\nmap_Kd texture.jpg\n".utf8).write(to: material)
        // The ZIP writer stores JPEG entries without compression. The bytes only need to
        // exercise file transport, so use a sparse file with markers at both ends.
        let marker = Data([0x42, 0x45, 0x41, 0x4d])
        let mebibyte: UInt64 = 1024 * 1024
        let textureBytes = 192 * mebibyte
        try marker.write(to: texture)
        let input = try FileHandle(forUpdating: texture)
        try input.seek(toOffset: textureBytes - UInt64(marker.count))
        try input.write(contentsOf: marker)
        try input.close()

        let before = peakFootprint()
        try autoreleasepool {
            try BeamZIP.write([geometry, material, texture], to: output, isCancelled: { false })
        }
        let additionalPeak = peakFootprint() - before
        print("ZIP write peak increase: \(additionalPeak) bytes for texture of \(textureBytes) bytes")
        guard additionalPeak < 64 * mebibyte else {
            throw NSError(domain: "BeamZIPMemoryTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "ZIP writing retained more than 64 MiB"])
        }

        let decoded = root.appendingPathComponent("decoded", isDirectory: true)
        try manager.createDirectory(at: decoded, withIntermediateDirectories: false)
        try BeamZIP.unpackModel(output, into: decoded, isCancelled: { false })
        let recovered = try FileHandle(forReadingFrom: decoded.appendingPathComponent(texture.lastPathComponent))
        defer { try? recovered.close() }
        let first = try recovered.read(upToCount: marker.count)
        let length = try recovered.seekToEnd()
        precondition(length == textureBytes)
        try recovered.seek(toOffset: length - UInt64(marker.count))
        let last = try recovered.read(upToCount: marker.count)
        precondition(first == marker && last == marker)
        print("ZIP CRC and recovered texture length and markers verified")
    }

    private static func peakFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS && info.ledger_phys_footprint_peak > 0)
        return UInt64(info.ledger_phys_footprint_peak)
    }
}
