// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

/// Simulated uptime and camera admissions. No camera or Documents access.
@main
enum BeamScanTelemetryTests {
    static func main() throws {
        let arguments = CommandLine.arguments
        precondition(arguments.count == 2 || (arguments.count == 3 && arguments[2] == "--long"))
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
        precondition(!FileManager.default.fileExists(atPath: folder.path))
        let recording = UUID()
        let duration = arguments.count == 3 ? 45 * 60 : 2
        let epoch = 100_000.0
        var now = epoch
        let log = try BeamScanTelemetry(in: folder, uptime: { now })
        log.mark("record_begin", ["recording": recording.uuidString, "initial_frames": 0,
                                  "initial_blocks": 0, "initial_bytes": 0])
        var blocks = 0
        let total = duration * 60
        for index in 0..<total {
            let captured = epoch + Double(index) / 60
            now = captured + 0.003
            let status = index % 30 == 0 ? "accepted" : "skipped"
            let position = SIMD3<Float>(Float(index) * 0.005, 0, 0)
            log.admission(recording: recording, revision: 1, timestamp: captured, position: position,
                          status: status, queued: status == "accepted" ? 1 : nil)
            if index.isMultiple(of: 2) {
                let draw = BeamScanTelemetry.Draw(recording: recording, revision: 1, timestamp: captured,
                                                  coverage: blocks > 0 ? blocks : nil)
                let id = log.submit(draw, coverageVisible: true, pointRevision: UInt64(index / 4))!
                log.submittedRender(cameraBytes: 4_000_000)
                log.completedRender(cameraBytes: 4_000_000)
                log.presented(recording: recording, submission: id, at: captured + 0.025)
            }
            if status == "accepted" {
                blocks += 1
                log.mark("frame_written", ["recording": recording.uuidString, "capture_s": captured,
                    "block": blocks, "pack_ms": 1.5, "write_ms": 0.2, "codec_ms": 1.5, "copy_ms": 1.2])
                log.mark("block_published", ["recording": recording.uuidString, "blocks": blocks,
                    "frames": blocks, "bytes": blocks * 250_000, "sync_ms": 0.5, "index_ms": 0.1])
                log.mark("coverage_published", ["recording": recording.uuidString, "blocks": blocks,
                    "frames": blocks, "ok": true, "projection_ms": 1.3, "transaction_ms": 4.1, "wal_bytes": 12345])
            }
            log.capture(seconds: 0.001)
            if index % 30 == 29 { log.flushForReplay() }
        }
        now = epoch + Double(duration)
        log.mark("stop_begin", ["recording": recording.uuidString])
        now += 0.1
        log.mark("save_end", ["recording": recording.uuidString, "committed_frames": blocks,
                              "committed_blocks": blocks, "archive_bytes": blocks * 250_000])
        now += 0.1
        log.viewerPresented(recording: recording, at: now)
        let section = (id: UUID(), touchedAt: now - 0.12, readyAt: now - 0.02)
        log.sectionPresented(section, at: 0)
        log.sectionPresented(section, at: now)
        log.flushForReplay()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        precondition(files.count == 1)
        let data = try Data(contentsOf: files[0])
        var admitted = 0, submitted = 0, presented = 0
        var sectionMarkers = 0
        for line in data.split(separator: 0x0A) {
            try autoreleasepool {
                let row = try JSONSerialization.jsonObject(with: line) as! [String: Any]
                let fields = row["data"] as! [String: Any]
                precondition(fields["lost_timeline_events"] == nil && fields["lost_markers"] == nil)
                if row["event"] as? String == "pipe_section_presented" {
                    precondition(fields["section_id"] as? String == section.id.uuidString)
                    if sectionMarkers == 0 {
                        precondition(fields["touch_to_present_ms"] == nil && fields["draw_ms"] == nil)
                    } else {
                        precondition(abs((fields["touch_to_present_ms"] as! Double) - 120) < 0.001)
                        precondition(abs((fields["draw_ms"] as! Double) - 20) < 0.001)
                    }
                    sectionMarkers += 1
                }
                if row["event"] as? String == "timeline" {
                    let admissions = fields["admissions"] as! [[Any]]
                    if admitted == 0 {
                        precondition(admissions[0][5] is NSNull && admissions[1][4] is NSNull)
                        precondition(admissions[1][5] as? Int == 5_000)
                    }
                    admitted += admissions.count
                    submitted += (fields["submissions"] as! [[Any]]).count
                    presented += (fields["presentations"] as! [[Any]]).count
                }
            }
        }
        precondition(admitted == total && submitted == total / 2 && submitted == presented)
        precondition(sectionMarkers == 2)
        print("Synthetic seconds=\(duration), admissions=\(admitted), presentations=\(presented), bytes=\(data.count)")
    }
}
