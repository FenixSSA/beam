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

#if DEBUG || BEAM_DIAGNOSTICS
import CoreVideo
import Darwin
import Foundation
import os
import simd

/// Local, opt-in process measurements. Callers submit numbers only, so the
/// recorder never retains a capture, render target or scan resource.
final class BeamScanTelemetry {
    private static let optInKey = "Beam.Diagnostics.TelemetryUntil"
    private static let instanceLock = NSLock()
    private static var instance: BeamScanTelemetry?
    private static var attemptedExpiry: TimeInterval?
    private static let launchConfiguration: Void = {
        let environment = ProcessInfo.processInfo.environment
        if environment["BEAM_SCAN_TELEMETRY"] == "1" {
            UserDefaults.standard.set(Date().timeIntervalSince1970 + 2 * 3600, forKey: optInKey)
        } else if environment["BEAM_SCAN_TELEMETRY"] == "0" {
            UserDefaults.standard.removeObject(forKey: optInKey)
        }
    }()

    static var isEnabled: Bool {
        _ = launchConfiguration
        return UserDefaults.standard.double(forKey: optInKey) > Date().timeIntervalSince1970
    }

    static func setEnabled(_ enabled: Bool) {
        _ = launchConfiguration
        if enabled {
            UserDefaults.standard.set(Date().timeIntervalSince1970 + 2 * 3600, forKey: optInKey)
        } else {
            UserDefaults.standard.removeObject(forKey: optInKey)
        }
        _ = shared
    }

    static var shared: BeamScanTelemetry? {
        _ = launchConfiguration
        let expiry = UserDefaults.standard.double(forKey: optInKey)
        let remaining = expiry - Date().timeIntervalSince1970
        instanceLock.lock()
        defer { instanceLock.unlock() }
        guard remaining > 0, remaining <= 2 * 3600 else {
            instance = nil
            attemptedExpiry = nil
            return nil
        }
        if attemptedExpiry != expiry {
            attemptedExpiry = expiry
            do {
                instance = try BeamScanTelemetry()
            } catch {
                instance = nil
                print("Beam scan telemetry unavailable: \(error)")
            }
        }
        return instance
    }

    static func latestLog(in documents: URL) -> URL? {
        let directory = documents.appendingPathComponent("BeamDiagnostics", isDirectory: true)
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                 options: .skipsHiddenFiles)
        return files?.filter { $0.pathExtension == "ndjson" }.max { $0.lastPathComponent < $1.lastPathComponent }
    }

    struct Buffers {
        var previewCameraFrames = 0
        var previewCameraBytes = 0
        var pointMapBufferBytes = 0
        var spatialMapArchivedPoints = 0
        var spatialMapWorkingBlocks = 0
        var previewPointBufferBytes = 0
        var metalPointBufferBytes = 0
        var metalLiveMeshBytes = 0
        var metalSavedBufferBytes = 0
        var metalSavedTextureBytes = 0
    }

    private struct Timing {
        var count = 0
        var totalSeconds = 0.0
        var maxSeconds = 0.0

        mutating func add(_ seconds: Double) {
            count += 1
            totalSeconds += seconds
            maxSeconds = max(maxSeconds, seconds)
        }

        var meanMilliseconds: Double? {
            count == 0 ? nil : totalSeconds * 1_000 / Double(count)
        }
    }

    private struct Measurements {
        var capture = Timing()
        var map = Timing()
        var submittedFrames = 0
        var sharedDepthPasses = 0
        var gpuInFlightFrames = 0
        var gpuCameraReferences = 0
        var gpuCameraReferencedBytes = 0
        var buffers = Buffers()
        var lostMarkers = 0
    }

    struct Draw: Sendable {
        let recording: UUID
        let revision: Int
        let timestamp: TimeInterval
        let coverage: Int?
    }

    // Compact batches keep high-frequency rendering and tracking off the marker
    // queue. Only primitive values cross into the writer, never a pose or image.
    private final class Timeline {
        var admissions: [[Any]] = []
        var submissions: [[Any]] = []
        var presentations: [[Int64]] = []
    }

    private var timelines: [UUID: Timeline] = [:]
    private var queuedEvents = 0
    private var lostEvents = 0
    private var lastRecording: UUID?
    private var lastWritten: (String, TimeInterval)?
    private var lastPublished: (String, TimeInterval)?
    private var previous: (time: TimeInterval, revision: Int, position: SIMD3<Float>)?
    private var admissionID = 0
    private var submissionID: Int64 = 0

    private let epoch: TimeInterval
    private let uptime: () -> TimeInterval
    private let unixEpochMS = Date().timeIntervalSince1970 * 1_000
    private let queue = DispatchQueue(label: "org.beam.scan-telemetry", qos: .utility)
    private let lock = NSLock()
    private let timer: DispatchSourceTimer
    private let file: FileHandle

    private var measurements = Measurements()
    private var markers: [[String: Any]] = []
    private var lastBufferUpdate = 0.0
    private var lastSample: TimeInterval
    private var bytesWritten = 0
    #if BEAM_DIAGNOSTICS
    private let maxFileBytes = 48 * 1_024 * 1_024
    #else
    private let maxFileBytes = 8 * 1_024 * 1_024
    #endif

    private convenience init() throws {
        let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            .appendingPathComponent("BeamDiagnostics", isDirectory: true)
        try self.init(in: directory, uptime: { ProcessInfo.processInfo.systemUptime })
    }

    init(in folder: URL, uptime: @escaping () -> TimeInterval) throws {
        let manager = FileManager.default
        var directory = folder
        self.uptime = uptime
        epoch = uptime()
        lastSample = epoch
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
        let url = directory.appendingPathComponent("beam-telemetry-\(Int64(unixEpochMS))-\(getpid()).ndjson")
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        timer = DispatchSource.makeTimerSource(queue: queue)
        #if os(iOS)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.sample() }
        #endif
        let bundle = Bundle.main
        #if targetEnvironment(simulator)
        let presentationSupported = false
        #else
        let presentationSupported = true
        #endif
        mark("session", [
            "schema": 2,
            "presentation_supported": presentationSupported,
            "thermal_preview_rate_applied": ProcessInfo.processInfo.environment["BEAM_PREVIEW_THERMAL_APPLY"] == "rate",
            "epoch_uptime_s": epoch,
            "limit_bytes": maxFileBytes,
            "device": Self.deviceModel(),
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "pid": getpid(),
            "storage": "beamscan"
        ])
        print("Beam scan telemetry: \(url.lastPathComponent)")
        timer.resume()
    }

    deinit {
        timer.cancel()
        try? file.close()
    }

    #if os(macOS)
    // Host replay drives a simulated uptime instead of waiting on a live timer.
    func flushForReplay() { queue.sync { sample() } }
    #endif

    func mark(_ name: String, _ data: [String: Any] = [:]) {
        lock.lock()
        defer { lock.unlock() }
        if name == "frame_written", let id = data["recording"] as? String, let time = data["capture_s"] as? Double {
            lastWritten = (id, time)
        } else if name == "block_published", let id = data["recording"] as? String, lastWritten?.0 == id {
            lastPublished = lastWritten
        }
        guard markers.count < 64 else {
            measurements.lostMarkers += 1
            return
        }
        markers.append(row(event: name, data: data))
    }

    func lastPublishedCapture(recording: UUID) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return lastPublished?.0 == recording.uuidString ? lastPublished?.1 : nil
    }

    func markMemory(_ name: String, _ details: [String: Any] = [:]) {
        var data = details
        data["footprint_bytes"] = Self.footprint()
        #if os(iOS)
        data["available_bytes"] = os_proc_available_memory()
        #endif
        mark(name, data)
    }

    // Called only while holding lock. Leave room for several sample periods
    // if the utility queue stalls, then report every drop in the next sample.
    private func batch(_ recording: UUID) -> Timeline? {
        guard queuedEvents < 512 else { lostEvents += 1; return nil }
        queuedEvents += 1
        if let existing = timelines[recording] { return existing }
        let timeline = Timeline()
        timelines[recording] = timeline
        return timeline
    }

    private func microseconds(_ timestamp: TimeInterval) -> Int64 {
        let value = ((timestamp - epoch) * 1_000_000).rounded()
        return Int64(exactly: value) ?? 0
    }

    func admission(recording: UUID, revision: Int, timestamp: TimeInterval, position: SIMD3<Float>?,
                   status: String, queued: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if recording != lastRecording {
            lastRecording = recording
            previous = nil
            admissionID = 0
        }
        admissionID += 1
        guard let timeline = batch(recording) else { previous = nil; return }
        var step: Int64?
        if let position, position.x.isFinite, position.y.isFinite, position.z.isFinite, timestamp.isFinite {
            // Preserve path length around bends. Never bridge a tracking reset,
            // a long pause or an out-of-order camera timestamp with a chord.
            if let previous, previous.revision == revision, previous.time < timestamp,
               timestamp - previous.time <= 0.5 {
                step = Int64(exactly: (Double(simd_distance(position, previous.position)) * 1_000_000).rounded())
            }
            previous = (timestamp, revision, position)
        } else {
            previous = nil
        }
        timeline.admissions.append([admissionID, microseconds(timestamp), revision, status, queued as Any, step as Any])
    }

    func submit(_ draw: Draw, coverageVisible: Bool, pointRevision: UInt64) -> Int64? {
        let now = uptime()
        lock.lock()
        defer { lock.unlock() }
        guard let timeline = batch(draw.recording) else { return nil }
        submissionID += 1
        let blocks = coverageVisible ? draw.coverage : nil
        timeline.submissions.append([submissionID, microseconds(now), microseconds(draw.timestamp),
                                     draw.revision, blocks as Any, pointRevision])
        return submissionID
    }

    func presented(recording: UUID, submission: Int64, at time: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        // Metal reports zero when the drawable was skipped. The callback
        // itself may arrive long after presentation, even in a later pass.
        batch(recording)?.presentations.append([submission, time > 0 ? microseconds(time) : 0])
    }

    func viewerPresented(recording: UUID, at time: TimeInterval) {
        mark("viewer_presented", ["recording": recording.uuidString, "presented_us": time > 0 ? microseconds(time) : 0])
    }

    func sectionPresented(_ section: (id: UUID, touchedAt: TimeInterval, readyAt: TimeInterval), at time: TimeInterval) {
        var data: [String: Any] = ["section_id": section.id.uuidString, "presented_us": 0]
        if time.isFinite, time > 0, time >= section.readyAt, section.readyAt >= section.touchedAt {
            data["presented_us"] = microseconds(time)
            data["touch_to_present_ms"] = (time - section.touchedAt) * 1000
            data["draw_ms"] = (time - section.readyAt) * 1000
        }
        mark("pipe_section_presented", data)
    }

    func capture(seconds: Double) {
        lock.lock()
        measurements.capture.add(seconds)
        lock.unlock()
    }

    func mapUpdate(seconds: Double) {
        lock.lock()
        measurements.map.add(seconds)
        lock.unlock()
    }

    /// Called from the main thread. Avoid scanning the scene buffers on every draw.
    func refreshBuffers(force: Bool = false, _ read: () -> Buffers) {
        let now = uptime()
        guard force || now - lastBufferUpdate >= 0.5 else { return }
        lastBufferUpdate = now
        let buffers = read()
        lock.lock()
        measurements.buffers = buffers
        lock.unlock()
    }

    func sharedDepthPass() {
        lock.lock()
        measurements.sharedDepthPasses += 1
        lock.unlock()
    }

    func submittedRender(cameraBytes: Int?) {
        lock.lock()
        measurements.submittedFrames += 1
        measurements.gpuInFlightFrames += 1
        if let cameraBytes {
            measurements.gpuCameraReferences += 1
            measurements.gpuCameraReferencedBytes += cameraBytes
        }
        lock.unlock()
    }

    func completedRender(cameraBytes: Int?) {
        lock.lock()
        measurements.gpuInFlightFrames -= 1
        if let cameraBytes {
            measurements.gpuCameraReferences -= 1
            measurements.gpuCameraReferencedBytes -= cameraBytes
        }
        lock.unlock()
    }

    static func fileBytes(at url: URL) -> Int? {
        try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    static func pixelBufferBytes(_ image: CVPixelBuffer) -> Int {
        if CVPixelBufferIsPlanar(image) {
            return (0..<CVPixelBufferGetPlaneCount(image)).reduce(0) { bytes, plane in
                bytes + CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
            }
        }
        return CVPixelBufferGetBytesPerRow(image) * CVPixelBufferGetHeight(image)
    }

    private func row(event: String, data: [String: Any]) -> [String: Any] {
        let elapsed = uptime() - epoch
        return ["event": event, "elapsed_s": elapsed, "unix_ms": Int64(unixEpochMS + elapsed * 1_000), "data": data]
    }

    private func sample() {
        lock.lock()
        let state = measurements
        var rows = markers
        markers.removeAll(keepingCapacity: true)
        let batches = timelines
        let dropped = lostEvents
        timelines = [:]
        queuedEvents = 0
        lostEvents = 0
        measurements.capture = Timing()
        measurements.map = Timing()
        measurements.submittedFrames = 0
        measurements.sharedDepthPasses = 0
        measurements.lostMarkers = 0
        lock.unlock()

        let now = uptime()
        let period = now - lastSample
        lastSample = now
        let buffers = state.buffers
        let thermal = ProcessInfo.processInfo.thermalState
        var data: [String: Any] = [
            "thermal": Self.thermalName(thermal),
            "capture_frames": state.capture.count,
            "map_updates": state.map.count,
            "shared_depth_passes": state.sharedDepthPasses,
            "render_submissions": state.submittedFrames,
            "preview_camera_frames": buffers.previewCameraFrames,
            "preview_camera_bytes": buffers.previewCameraBytes,
            "point_map_buffer_bytes": buffers.pointMapBufferBytes,
            "spatial_map_archived_points": buffers.spatialMapArchivedPoints,
            "spatial_map_working_blocks": buffers.spatialMapWorkingBlocks,
            "preview_point_buffer_bytes": buffers.previewPointBufferBytes,
            "metal_point_buffer_bytes": buffers.metalPointBufferBytes,
            "metal_live_mesh_bytes": buffers.metalLiveMeshBytes,
            "metal_saved_buffer_bytes": buffers.metalSavedBufferBytes,
            "metal_saved_texture_bytes": buffers.metalSavedTextureBytes,
            "gpu_in_flight_frames": state.gpuInFlightFrames,
            "gpu_camera_references": state.gpuCameraReferences,
            "gpu_camera_referenced_bytes": state.gpuCameraReferencedBytes
        ]
        if period > 0 {
            data["capture_fps"] = Double(state.capture.count) / period
            data["render_submission_fps"] = Double(state.submittedFrames) / period
        }
        data["footprint_bytes"] = Self.footprint()
        #if os(iOS)
        data["available_bytes"] = os_proc_available_memory()
        #endif
        data["capture_mean_ms"] = state.capture.meanMilliseconds
        if state.capture.count > 0 { data["capture_max_ms"] = state.capture.maxSeconds * 1_000 }
        data["map_mean_ms"] = state.map.meanMilliseconds
        if state.map.count > 0 { data["map_max_ms"] = state.map.maxSeconds * 1_000 }
        if state.lostMarkers > 0 { data["lost_markers"] = state.lostMarkers }
        if dropped > 0 { data["lost_timeline_events"] = dropped }
        for (recording, batch) in batches {
            rows.append(row(event: "timeline", data: [
                "recording": recording.uuidString, "admissions": batch.admissions,
                "submissions": batch.submissions, "presentations": batch.presentations
            ]))
        }
        rows.append(row(event: "sample", data: data))

        do {
            for row in rows {
                var line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                line.append(0x0A)
                guard bytesWritten + line.count <= maxFileBytes else {
                    print("Beam scan telemetry reached its file size limit")
                    timer.cancel()
                    try file.close()
                    return
                }
                try file.write(contentsOf: line)
                bytesWritten += line.count
            }
        } catch {
            print("Beam scan telemetry write stopped: \(error)")
            timer.cancel()
            try? file.close()
        }
    }

    private static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : nil
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
#endif
