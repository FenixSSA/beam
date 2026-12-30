// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

/// Share the original sensor images and their calibration as one selection.
/// The recipient owns the temporary directory only after all files are ready.
enum BeamDetailPhotoExport {
    static func write(attachment: URL, in parent: URL = FileManager.default.temporaryDirectory,
                      while shouldContinue: () -> Bool = { true }) throws -> [URL] {
        guard shouldContinue() else { throw CancellationError() }
        let detail = try BeamScanStore.DetailPhoto.read(attachment)
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var ready = false
        defer {
            if !ready { try? FileManager.default.removeItem(at: directory) }
        }

        func write(_ data: Data, named name: String) throws -> URL {
            guard shouldContinue() else { throw CancellationError() }
            let url = directory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            return url
        }

        let main = try write(detail.heic, named: "detail-1x.heic")
        var items = [main]
        var metadata: [String: Any] = [
            "version": detail.version,
            "detail": [
                "file": main.lastPathComponent, "arkitTimestampSeconds": detail.timestamp,
                "cameraToWorldColumnMajor": detail.cameraToWorld, "intrinsicsColumnMajor": detail.intrinsics
            ] as [String: Any]
        ]
        if let pair = detail.pair {
            func export(_ image: BeamScanStore.DetailPhoto.Pair.Image, named name: String) throws -> [String: Any] {
                items.append(try write(image.heic, named: name))
                var fields: [String: Any] = [
                    "file": name, "presentationTimestampSeconds": image.timestamp,
                    "width": image.width, "height": image.height
                ]
                if let intrinsics = image.intrinsics { fields["intrinsicsColumnMajor"] = intrinsics }
                return fields
            }
            metadata["synchronizedPair"] = [
                "wide": try export(pair.wide, named: "pair-1x.heic"),
                "ultraWide": try export(pair.ultraWide, named: "pair-0.5x.heic")
            ]
        }
        let json = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        items.append(try write(json, named: "photo-metadata.json"))
        guard shouldContinue() else { throw CancellationError() }
        ready = true
        return items
    }
}
