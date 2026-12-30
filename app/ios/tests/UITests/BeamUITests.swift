// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import ARKit
import XCTest

final class BeamUITests: XCTestCase {
    private enum ID {
        static let newScan = "beam.home.newScan"
        static let library = "beam.home.library"
        static let libraryClose = "beam.library.close"
        static let libraryImport = "beam.library.import"
        static let scanPrefix = "beam.library.scan."
        static let record = "beam.capture.record"
        static let stop = "beam.capture.stop"
        static let captureView = "beam.capture.view"
        static let captureHint = "beam.capture.hint"
        static let viewerClose = "beam.viewer.close"
        static let viewerView = "beam.viewer.view"
        static let resetViewpoint = "beam.viewer.view.reset"
        static let measure = "beam.viewer.measure"
        static let firstPoint = "beam.viewer.measure.firstPoint"
        static let export = "beam.viewer.export"
        static let exportPointCloud = "beam.viewer.export.pointCloud"
        static let exportOBJ = "beam.viewer.export.obj"
    }

    private static let coverageLegend = [
        "Violet marks areas still to scan.", "Фиолетовые участки нужно доснять."
    ]

    private enum CaptureView: String {
        case frame, map, mesh

        var titles: [String] {
            switch self {
            case .frame: return ["LiDAR Points", "Точки LiDAR"]
            case .map: return ["Saved Points", "Записанные точки"]
            case .mesh: return ["Live Mesh", "Живая сетка"]
            }
        }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testFirstTapDuringIntro() {
        let app = XCUIApplication()
        app.launch()
        let library = app.buttons[ID.library]
        XCTAssertTrue(library.isHittable)
        XCTAssertTrue(app.buttons[ID.newScan].isHittable)
        library.tap()
        XCTAssertTrue(app.buttons[ID.libraryImport].waitForExistence(timeout: 5))
        app.buttons[ID.libraryClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 5))
    }

    @MainActor
    func testHomeOpensAndClosesLibrary() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 15))
        openLibrary(in: app)
        XCTAssertTrue(app.buttons[ID.libraryImport].exists)

        app.buttons[ID.libraryClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testHomeActionsFitAfterRotation() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original == .unknown ? .portrait : original }
        XCUIDevice.shared.orientation = .portrait

        let app = XCUIApplication()
        app.launch()

        let newScan = app.buttons[ID.newScan]
        let library = app.buttons[ID.library]
        let settings = app.buttons["beam.home.settings"]
        XCTAssertTrue(newScan.waitForExistence(timeout: 15))

        for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let window = app.windows.firstMatch
            let didRotate = NSPredicate { _, _ in
                let frame = window.frame
                return orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: didRotate, object: nil)], timeout: 5),
                           .completed)
            for action in [newScan, library, settings] {
                XCTAssertTrue(action.isHittable)
                XCTAssertTrue(window.frame.contains(action.frame))
            }
            XCTAssertFalse(newScan.frame.intersects(library.frame))
            XCTAssertFalse(settings.frame.intersects(newScan.frame))
            XCTAssertFalse(settings.frame.intersects(library.frame))

            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = orientation.isLandscape ? "Beam home landscape" : "Beam home portrait"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    @MainActor
    func testLibraryShowsEachScansOwnThumbnail() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["BEAM_UI_TEST_RED_SCAN"] != nil && env["BEAM_UI_TEST_GREEN_SCAN"] != nil,
                          "Supply two test scans with solid red and green color frames.")
        let expected = [(try XCTUnwrap(env["BEAM_UI_TEST_RED_SCAN"]), 0),
                        (try XCTUnwrap(env["BEAM_UI_TEST_GREEN_SCAN"]), 1)]
        let originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if originalOrientation != .unknown { XCUIDevice.shared.orientation = originalOrientation } }
        let app = XCUIApplication()
        app.launch()
        func checkPreviews() {
            let list = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
            for (name, channel) in expected {
                let row = app.buttons[ID.scanPrefix + name]
                for _ in 0..<20 {
                    let visibleTop = max(list.frame.minY, app.navigationBars.firstMatch.frame.maxY)
                    if row.exists {
                        let bounds = row.frame
                        if bounds.minY >= visibleTop && bounds.maxY <= list.frame.maxY && row.isHittable { break }
                        if bounds.minY < visibleTop {
                            list.swipeDown(velocity: .slow)
                            continue
                        }
                    }
                    list.swipeUp(velocity: .slow)
                }
                XCTAssertTrue(row.exists && row.isHittable, "The library must show " + name)
                let hasPreview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    self.thumbnailColor(of: row, isDominantIn: channel)
                }, object: nil)
                let result = XCTWaiter.wait(for: [hasPreview], timeout: 8)
                if result != .completed { add(XCTAttachment(screenshot: row.screenshot())) }
                XCTAssertEqual(result, .completed, "The library must display the recorded color for " + name)
            }
        }
        openLibrary(in: app)
        checkPreviews()
        let list = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        list.swipeUp()
        list.swipeDown()
        checkPreviews()
        app.buttons[ID.libraryClose].tap()
        app.terminate()
        app.launch()
        openLibrary(in: app)
        checkPreviews()
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "Library with scan previews"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    @MainActor
    private func thumbnailColor(of row: XCUIElement, isDominantIn channel: Int) -> Bool {
        guard let image = row.screenshot().image.cgImage else { return false }
        // Element screenshots can carry a landscape rotation. The colored area must
        // belong to this row regardless of which way its raw pixels are oriented.
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        return pixels.withUnsafeMutableBytes { raw in
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: info) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var matching = 0
            for i in stride(from: 0, to: raw.count, by: 4) {
                if raw[i + channel] > 150 && raw[i + (channel + 1) % 3] < 100 && raw[i + (channel + 2) % 3] < 100 {
                    matching += 1
                }
            }
            return matching > side * side / 40
        }
    }

    @MainActor
    func testWarmReturnPreservesLibrary() {
        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()
        openLibrary(in: app)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons[ID.libraryClose].waitForExistence(timeout: 5))
        app.buttons[ID.libraryClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 5))
    }

    @MainActor
    func testStationaryARKitOptions() async throws {
        var env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["BEAM_UI_TEST_TRIPOD"] == "1" && env["BEAM_UI_TEST_ARKIT_CONTROLS"] == "1",
                          "Use a diagnostic build on the tripod.")
        for configuration in ["default", "no_mesh", "no_planes"] {
            env["BEAM_ARKIT_CONTROL"] = configuration
            let (app, _) = try beginLiDARRecording(environment: env)
            try await Task.sleep(nanoseconds: 10_000_000_000)
            let name = await stopAndOpenTripodRecording(in: app)
            print("BEAM_TRIPOD_VARIANT " + configuration + " " + name)
            app.buttons[ID.viewerClose].tap()
            XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 12))
        }
    }

    @MainActor
    func testStationaryLiDARCaptureSavesAndReopensScan() async throws {
        let (app, duration, _) = try startTripodRecording()
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        let scanName = await stopAndOpenTripodRecording(in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Stationary LiDAR scan after save"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let measureMemory = ProcessInfo.processInfo.environment["BEAM_UI_TEST_CLOSE_RESIDUAL"] == "1"
        if measureMemory { try await Task.sleep(for: .seconds(8)) }
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        if measureMemory { try await Task.sleep(for: .seconds(21)) }
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: scanName, in: app)
        requireViewer(in: app, scanName: scanName)
    }

    @MainActor
    func testPhotoDeadlineAndLowReserve() async throws {
        var env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["BEAM_UI_TEST_FAILURES"] == "1" && env["BEAM_UI_TEST_TRIPOD"] == "1",
                          "Use a diagnostic build and a tripod.")
        for lowDisk in [false, true] {
            env["BEAM_TEST_PHOTO_TIMEOUT"] = "1"
            env["BEAM_TEST_LOW_DISK_ON_PHOTO"] = lowDisk ? "1" : "0"
            let (app, _) = try beginLiDARRecording(environment: env)
            try await Task.sleep(nanoseconds: 4_000_000_000)
            let photo = app.buttons["beam.capture.detailPhoto"]
            XCTAssertTrue(photo.isEnabled)
            photo.tap()
            if !lowDisk { app.buttons[ID.stop].tap() }
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 25))
            let texts = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            XCTAssertTrue(texts.contains("фото") || texts.lowercased().contains("photo"), texts)
            if lowDisk {
                XCTAssertTrue(texts.contains("нехватки места") || texts.contains("low storage"), texts)
            } else {
                XCTAssertTrue(texts.contains("Скан сохранён") || texts.contains("Scan saved"), texts)
            }
            let open = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Open Scan", "Открыть скан"])).firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 5))
            open.tap()
            let name = requireViewer(in: app)
            app.terminate()
            app.launch()
            openLibrary(in: app)
            openScan(named: name, in: app)
            requireViewer(in: app, scanName: name)
            app.buttons["beam.viewer.photos"].tap()
            let grid = app.collectionViews["beam.viewer.photos.grid"]
            XCTAssertTrue(grid.waitForExistence(timeout: 6))
            XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 6))
            XCTAssertFalse(grid.cells.matching(NSPredicate(format: "label IN %@", ["Detail Photo", "Детальное фото", "Фото детали"])).firstMatch.exists)
        }
    }

    @MainActor
    func testStopDuringDetailPhoto() async throws {
        let (app, _, _) = try startTripodRecording()
        let camera = app.buttons["beam.capture.detailPhoto"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in camera.isEnabled }, object: nil)
        let readyResult = await XCTWaiter.fulfillment(of: [ready], timeout: 12)
        XCTAssertEqual(readyResult, .completed)
        camera.tap()
        _ = await stopAndOpenTripodRecording(in: app)
        app.buttons["beam.viewer.photos"].tap()
        let grid = app.collectionViews["beam.viewer.photos.grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        XCTAssertTrue(grid.cells["beam.viewer.photos.thumbnail.1"].exists)
        let details = grid.cells.matching(NSPredicate(format: "label IN %@", ["Detail Photo", "Детальное фото"]))
        XCTAssertEqual(details.count, 1, "One shutter press must produce exactly one detail photo")
        app.buttons["beam.viewer.photos.close"].tap()
    }

    @MainActor
    func testDetailPhotoOpensGalleryWithoutStoppingThePass() async throws {
        let (app, _, _) = try startTripodRecording()
        let camera = app.buttons["beam.capture.detailPhoto"]
        let gallery = app.buttons["beam.capture.photos"]
        let stop = app.buttons[ID.stop]
        XCTAssertTrue(camera.isHittable)
        XCTAssertFalse(app.buttons["beam.capture.detailPhotoPair"].exists)
        camera.tap()
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in gallery.isEnabled && camera.isEnabled },
                                               object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 12), .completed)
        XCTAssertTrue(stop.isHittable)

        gallery.tap()
        let grid = app.collectionViews["beam.viewer.photos.grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        XCTAssertTrue(grid.cells["beam.viewer.photos.thumbnail.1"].exists)
        app.buttons["beam.viewer.photos.close"].tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        XCTAssertTrue(camera.isHittable)
        _ = await stopAndOpenTripodRecording(in: app)
    }

    @MainActor
    func testLiveCaptureWarnsDuringFastSweep() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BEAM_UI_TEST_CAPTURE_PACE"] == "1",
                          "Coordinate a quick sweep during recording and then hold the LiDAR device still.")
        let (app, _) = try beginLiDARRecording(environment: environment)
        let warning = app.descendants(matching: .any)["beam.capture.pace-warning"].firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 30), "A quick sweep did not show the capture warning.")
        let frame = warning.frame
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(frame))
        let screenshot = XCTAttachment(screenshot: warning.screenshot())
        screenshot.name = "Visible capture pace warning"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        requireDisappearance(of: warning, timeout: 12)
        _ = await stopAndOpenTripodRecording(in: app)
    }

    @MainActor
    func testContinueTripodRecordingKeepsSameScan() async throws {
        let (app, duration, _) = try startTripodRecording()
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        let name = await stopAndOpenTripodRecording(in: app)

        let record = await openContinuationPreview(in: app)
        try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        let continuedName = await stopAndOpenTripodRecording(in: app)
        XCTAssertEqual(continuedName, name)
        print("BEAM_CONTINUED_ARCHIVE=" + name)

        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
    }

    @MainActor
    func testColdContinuationOfFreshTripodScan() async throws {
        try await checkColdContinuationOfFreshTripodScan(fromSavedFrames: false)
    }

    @MainActor
    func testColdContinuationFindsSavedFramesWithoutWorldMap() async throws {
        try await checkColdContinuationOfFreshTripodScan(fromSavedFrames: true)
    }

    @MainActor
    private func checkColdContinuationOfFreshTripodScan(fromSavedFrames: Bool) async throws {
        let (app, duration, _) = try startTripodRecording(defaultDuration: 15)
        try await Task.sleep(for: .seconds(duration))
        let scanName = await stopAndOpenTripodRecording(in: app)
        app.terminate()
        if fromSavedFrames { app.launchEnvironment["BEAM_UI_TEST_RESUME_FROM_FRAMES"] = "1" }
        app.launch()
        openLibrary(in: app)
        openScan(named: scanName, in: app)
        requireViewer(in: app, scanName: scanName)
        let record = await openContinuationPreview(in: app)
        XCTAssertTrue(coverageLegend(in: app).waitForExistence(timeout: 5))
        try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        try await Task.sleep(for: .seconds(8))
        let continued = await stopAndOpenTripodRecording(in: app)
        XCTAssertEqual(continued, scanName)
        print("BEAM_FRESH_COLD_CONTINUED_ARCHIVE=" + scanName)
    }

    @MainActor
    func testColdContinuationOfNamedTripodScan() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BEAM_UI_TEST_TRIPOD"] == "1",
                          "Use the same physical scene as the disposable saved scan.")
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "Continuation requires a physical LiDAR device.")
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        let record = await openContinuationPreview(in: app)
        let restored = coverageLegend(in: app)
        XCTAssertTrue(restored.waitForExistence(timeout: 5), "The scan guidance must return in a cold process.")
        attachCoverageScreenshot(app.screenshot(), named: "Existing coverage before recording")
        try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        try await Task.sleep(nanoseconds: 8_000_000_000)
        let continued = await stopAndOpenTripodRecording(in: app)
        XCTAssertEqual(continued, name)
        print("BEAM_COLD_CONTINUED_ARCHIVE=" + name)
    }

    @MainActor
    func testCoverageRecapAndResume() async throws {
        let (app, _, _) = try startTripodRecording()
        try await Task.sleep(nanoseconds: 5_000_000_000)
        let name = await stopAndOpenTripodRecording(in: app)
        app.buttons[ID.viewerView].tap()
        let recap = app.buttons["beam.viewer.coverage"]
        XCTAssertTrue(recap.waitForExistence(timeout: 5))
        recap.tap()
        let resume = app.buttons["beam.recap.continue"]
        XCTAssertTrue(resume.waitForExistence(timeout: 25))
        let patches = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'beam.recap.patch.'"))
        XCTAssertLessThanOrEqual(patches.count, 3)
        XCTAssertTrue(patches.count > 0 || app.staticTexts["beam.recap.empty"].exists)
        attachCoverageScreenshot(app.screenshot(), named: "Coverage review")
        resume.tap()
        let record = app.buttons[ID.record]
        XCTAssertTrue(record.waitForExistence(timeout: 20))
        try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let same = await stopAndOpenTripodRecording(in: app)
        XCTAssertEqual(same, name)
    }

    @MainActor
    func testSavedCoverageInEveryLiveViewAndReopen() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BEAM_UI_TEST_TRIPOD"] == "1",
                          "Mount the LiDAR iPhone on a tripod facing a broad, stationary subject in range.")
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "Coverage requires a physical LiDAR device.")
        let previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if previousOrientation != .unknown { XCUIDevice.shared.orientation = previousOrientation } }

        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launchEnvironment["BEAM_UI_TEST_COVERAGE"] = "1"
        app.launch()
        let newScan = app.buttons[ID.newScan]
        XCTAssertTrue(newScan.waitForExistence(timeout: 15))
        newScan.tap()
        let record = app.buttons[ID.record]
        XCTAssertTrue(record.waitForExistence(timeout: 20), "Grant Beam camera access before the tripod test.")
        let legend = coverageLegend(in: app)

        let modes: [CaptureView] = [.frame, .map, .mesh]
        var preview: [CaptureView: CoverageRaster] = [:]
        var metrics: [String] = []

        func capture(_ mode: CaptureView, stage: String, beforeRecording: Bool = false) throws -> CoverageRaster {
            selectCaptureView(mode, in: app, attachChoices: beforeRecording && (mode == .frame || mode == .map))
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard legend.exists, let rays = CoverageRays(legend.value as? String) else { return false }
                return beforeRecording ? rays.allMeasuredAreNew : rays.hasSavedSubject
            }, object: nil)
            let outcome = XCTWaiter.wait(for: [ready], timeout: 12)
            let screenshot = app.screenshot()
            let label = stage + " – " + mode.rawValue
            attachCoverageScreenshot(screenshot, named: label)
            let hint = app.staticTexts[ID.captureHint]
            let reading = hint.exists ? (hint.value as? String ?? "none") : "none"
            XCTAssertEqual(outcome, .completed,
                           "\(label) has no usable coverage. Hint: \(hint.exists ? hint.label : "none"). Rays: \(reading).")
            checkHintClearsButtons(legend, in: app, buttonIDs: [ID.record, ID.stop, ID.captureView, "beam.capture.close"])
            metrics.append("\(label): \(reading)")
            return try XCTUnwrap(CoverageRaster(screenshot))
        }

        func verifySavedColors(stage: String) throws {
            for mode in modes {
                let saved = try capture(mode, stage: stage)
                let unsaved = try XCTUnwrap(preview[mode])
                let forward = unsaved.tint(comparedTo: saved)
                let reverse = saved.tint(comparedTo: unsaved)
                let minimum = saved.width * saved.height / 70
                let summary = "\(stage) \(mode.rawValue): preview>saved \(forward.pixels) px (\(forward.regions) regions), " +
                    "saved>preview \(reverse.pixels) px, required net difference \(minimum)"
                metrics.append(summary)
                print("BEAM_SAVED_COVERAGE_UI " + summary)
                XCTAssertGreaterThanOrEqual(forward.pixels - reverse.pixels, minimum,
                                            "Saved surfaces must lose violet tint. " + summary)
                XCTAssertGreaterThanOrEqual(forward.regions, 3, "Expected a visible change across the subject. " + summary)
            }
        }

        for mode in modes {
            preview[mode] = try capture(mode, stage: "Fresh preview", beforeRecording: true)
        }

        selectCaptureView(.frame, in: app)
        try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        // A failed visual comparison must not abort XCTest before the recording is saved.
        // Keep every assertion and restore fail-fast behavior for the viewer and continuation.
        continueAfterFailure = true
        do {
            try verifySavedColors(stage: "Recording")
        } catch {
            continueAfterFailure = false
            if app.buttons[ID.stop].exists { _ = await stopAndOpenTripodRecording(in: app) }
            throw error
        }
        continueAfterFailure = false
        let scanName = await stopAndOpenTripodRecording(in: app)
        if let run = testRun, run.failureCount > 0 { return }
        let close = app.buttons[ID.viewerClose]
        XCTAssertFalse(legend.exists, "The archived scan viewer must not show live coverage guidance.")
        attachCoverageScreenshot(app.screenshot(), named: "Saved – " + scanName)

        func checkRestoredCoverage(stage: String) async throws {
            _ = await openContinuationPreview(in: app)
            XCTAssertFalse(app.buttons[ID.stop].exists, "The saved surface must retain its color before recording resumes.")
            try verifySavedColors(stage: stage)
            app.buttons["beam.capture.close"].tap()
            requireViewer(in: app, scanName: scanName)
            XCTAssertFalse(legend.exists, "Live guidance must disappear when returning to the saved scan.")
        }

        try await checkRestoredCoverage(stage: "After Stop and Continue")
        close.tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: scanName, in: app)
        requireViewer(in: app, scanName: scanName)
        XCTAssertFalse(legend.exists)
        attachCoverageScreenshot(app.screenshot(), named: "Reopened – " + scanName)
        switch environment["BEAM_UI_TEST_COLD_RESUME"] {
        case "1":
            try await checkRestoredCoverage(stage: "After relaunch and Continue")
        default:
            break
        }

        let summary = (["scan=\(scanName)"] + metrics).joined(separator: "\n")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "Live coverage rays and screenshot comparison"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("BEAM_SAVED_COVERAGE_UI\n" + summary)
    }

    private func coverageLegend(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label IN %@",
                                             ID.captureHint, Self.coverageLegend)).firstMatch
    }

    private struct CoverageRays {
        let saved: Int
        let supported: Int
        let savedSupported: Int
        let total: Int

        init?(_ value: String?) {
            guard let value else { return nil }
            var counts: [Substring: Int] = [:]
            for entry in value.split(separator: ";") {
                let pair = entry.split(separator: "=")
                guard pair.count == 2, let count = Int(pair[1]), count >= 0 else { return nil }
                counts[pair[0]] = count
            }
            guard let saved = counts["saved"], let new = counts["new"],
                  let valid = counts["valid"], let total = counts["total"],
                  let supported = counts["supported"], let savedSupported = counts["savedSupported"],
                  total == 144, valid <= total, saved <= valid, new == valid - saved,
                  supported <= valid, savedSupported <= min(supported, saved),
                  saved - savedSupported <= valid - supported else { return nil }
            self.saved = saved
            self.supported = supported
            self.savedSupported = savedSupported
            self.total = total
        }

        var allMeasuredAreNew: Bool {
            supported * 4 >= total && saved == 0
        }

        var hasSavedSubject: Bool {
            // Enforce the original area floors on supported rays. A point close
            // to an unsupported depth cannot count as either a hit or a hole.
            supported * 4 >= total && savedSupported * 20 >= total * 3 && savedSupported * 2 >= supported
        }
    }

    func testCoverageProbeRequiresSupportedArea() {
        let slope = CoverageRays("saved=53;new=62;valid=115;total=144;supported=45;savedSupported=45")
        XCTAssertEqual(slope?.hasSavedSubject, true)
        let gap = CoverageRays("saved=70;new=45;valid=115;total=144;supported=45;savedSupported=22")
        XCTAssertEqual(gap?.hasSavedSubject, false)
        let sparse = CoverageRays("saved=35;new=0;valid=35;total=144;supported=35;savedSupported=35")
        XCTAssertEqual(sparse?.hasSavedSubject, false)
        let weak = CoverageRays("saved=0;new=120;valid=120;total=144;supported=0;savedSupported=0")
        XCTAssertEqual(weak?.allMeasuredAreNew, false)
        XCTAssertNil(CoverageRays("saved=90;new=25;valid=115;total=144;supported=45;savedSupported=0"))
    }

    @MainActor
    private func openContinuationPreview(in app: XCUIApplication) async -> XCUIElement {
        let command = app.buttons["beam.viewer.continue"]
        XCTAssertTrue(command.waitForExistence(timeout: 10))
        command.tap()
        let record = app.buttons[ID.record]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            record.exists && record.isEnabled
        }, object: nil)
        let aligned = await XCTWaiter.fulfillment(of: [ready], timeout: 30)
        if aligned != .completed {
            attachCoverageScreenshot(app.screenshot(), named: "Continuation waiting for alignment")
        }
        XCTAssertEqual(aligned, .completed, "Beam must align the scan and restore coverage before admitting new frames.")
        return record
    }

    private func attachCoverageScreenshot(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct CoverageRaster {
        let width = 320
        let height = 480
        let pixels: [UInt8]

        init?(_ screenshot: XCUIScreenshot) {
            guard let image = screenshot.image.cgImage,
                  let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            // Keep the inner viewport, clear of top/bottom HUD, status and legend capsules.
            let rect = CGRect(x: Double(image.width) * 0.18, y: Double(image.height) * 0.23,
                              width: Double(image.width) * 0.64, height: Double(image.height) * 0.49).integral
            guard let crop = image.cropping(to: rect) else { return nil }
            let width = self.width
            let height = self.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let succeeded = bytes.withUnsafeMutableBytes { data in
                let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
                guard let context = CGContext(data: data.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: srgb, bitmapInfo: info) else { return false }
                context.interpolationQuality = .none
                context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard succeeded else { return nil }
            pixels = bytes
        }

        func tint(comparedTo reference: CoverageRaster) -> (pixels: Int, regions: Int) {
            // Compare chroma so a common brightness change does not count as violet.
            // Allow a small global white balance shift while retaining a real violet cast.
            var shifts: [SIMD2<Double>] = []
            for point in stride(from: 0, to: width * height, by: 19) {
                shifts.append(colorDifference(at: point * 4) - reference.colorDifference(at: point * 4))
            }
            let red = shifts.map(\.x).sorted()[shifts.count / 2]
            let blue = shifts.map(\.y).sorted()[shifts.count / 2]
            let whiteBalance = SIMD2(min(8, max(-8, red)), min(8, max(-8, blue)))
            let violet = SIMD2(0.34 * 255, 0.66 * 255)
            var projected = [Bool](repeating: false, count: width * height)
            for point in projected.indices {
                let i = point * 4
                let previous = reference.colorDifference(at: i)
                let direction = violet - previous
                let scale = direction.x * direction.x + direction.y * direction.y
                guard scale >= 2_500 else { continue }
                let observed = colorDifference(at: i) - previous - whiteBalance
                let opacity = (observed.x * direction.x + observed.y * direction.y) / scale
                guard opacity >= 0.13, opacity <= 1.12 else { continue }
                let residual = observed - direction * opacity
                projected[point] = max(abs(residual.x), abs(residual.y)) <= 16
            }

            // The shared tint covers the measured surface in every mode. Thin mesh and point edges
            // can change from one frame to the next and do not establish a coherent color change.
            var buckets = [Int](repeating: 0, count: 25)
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let center = y * width + x
                    guard projected[center] else { continue }
                    if (-1...1).allSatisfy({ dy in
                        (-1...1).allSatisfy { dx in projected[center + dy * width + dx] }
                    }) {
                        buckets[(y * 5 / height) * 5 + x * 5 / width] += 1
                    }
                }
            }
            return (buckets.reduce(0, +), buckets.filter { $0 >= 25 }.count)
        }

        private func colorDifference(at offset: Int) -> SIMD2<Double> {
            let green = Double(pixels[offset + 1])
            return SIMD2(Double(pixels[offset]) - green, Double(pixels[offset + 2]) - green)
        }
    }

    @MainActor
    func testRecordingInterruptedByHome() async throws {
        let (app, duration, _) = try startTripodRecording(defaultDuration: 12)
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        app.activate()

        let open = app.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Open Scan", "Открыть скан"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 30), "The interrupted recording must be available after returning.")
        open.tap()
        let name = requireViewer(in: app)
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        exportTexturedOBJ(named: name, in: app)
    }

    @MainActor
    func testRecordingTerminatedBeforeStop() async throws {
        let (app, duration, start) = try startTripodRecording(defaultDuration: 13)
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        app.terminate()
        app.launch()
        openLibrary(in: app)

        // The app and the runner share the device clock. Match the recording created by
        // this test, even when the library already contains older scans or renamed items.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd-HHmmss"
        let end = Date()
        let scans = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", ID.scanPrefix))
        let names = scans.allElementsBoundByIndex.compactMap { element -> String? in
            let name = String(element.identifier.dropFirst(ID.scanPrefix.count))
            guard let created = formatter.date(from: String(name.prefix(13))),
                  created >= start.addingTimeInterval(-1), created <= end else { return nil }
            return name
        }
        XCTAssertEqual(names.count, 1, "Expected exactly one new, readable recording after termination.")
        let name = try XCTUnwrap(names.first)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        exportTexturedOBJ(named: name, in: app)
    }

    @MainActor
    func testRepeatedLibraryOpen() throws {
        let env = ProcessInfo.processInfo.environment
        let small = env["BEAM_UI_TEST_SMALL_SCAN"] ?? ""
        let large = env["BEAM_UI_TEST_LARGE_SCAN"] ?? ""
        try XCTSkipUnless(!small.isEmpty && !large.isEmpty && small != large,
                          "Supply two separate scans for the library timing comparison.")
        let count = try XCTUnwrap(Int(env["BEAM_UI_TEST_OPEN_REPETITIONS"] ?? "5"))
        guard (1...30).contains(count) else { return XCTFail("Use 1 to 30 repetitions.") }
        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()
        for cycle in 0..<count {
            for name in (cycle.isMultiple(of: 2) ? [small, large] : [large, small]) {
                openLibrary(in: app)
                let folderKey = name == small ? "BEAM_UI_TEST_SMALL_FOLDER" : "BEAM_UI_TEST_LARGE_FOLDER"
                if let folder = env[folderKey], !folder.isEmpty {
                    let item = app.descendants(matching: .any)["beam.library.folder." + folder].firstMatch
                    XCTAssertTrue(item.waitForExistence(timeout: 8))
                    item.tap()
                }
                openScan(named: name, in: app)
                requireViewer(in: app, scanName: name)
                app.buttons[ID.viewerClose].tap()
                XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
            }
        }
    }

    @MainActor
    func testOpensNamedSavedScan() throws {
        let scanName = try configuredScanName()
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)
        let row = scanRow(named: scanName, in: app)
        let environment = ProcessInfo.processInfo.environment
        if let captureTime = environment["BEAM_UI_TEST_SCAN_CAPTURE_TIME"],
           let recordedBytes = environment["BEAM_UI_TEST_SCAN_RECORDED_BYTES"] {
            let date = Date(timeIntervalSince1970: try XCTUnwrap(TimeInterval(captureTime)))
            let bytes = try XCTUnwrap(Int64(recordedBytes))
            let expectedDate = date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
            let expectedSize = bytes.formatted(.byteCount(style: .file))
            let details = try XCTUnwrap(row.value as? String)
            XCTAssertTrue(details.contains(expectedDate), "Expected \(expectedDate) in \(details)")
            XCTAssertTrue(details.contains(expectedSize), "Expected \(expectedSize) in \(details)")
            let evidence = XCTAttachment(screenshot: app.screenshot())
            evidence.name = "Scan library capture date and size"
            evidence.lifetime = .keepAlways
            add(evidence)
        }
        row.tap()
        requireViewer(in: app, scanName: scanName)
        let opened = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        opened.name = "Saved scan in portrait"
        opened.lifetime = .keepAlways
        add(opened)
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testSavedScanPhotosNavigateShareAndReturn() throws {
        let environment = ProcessInfo.processInfo.environment
        let fixture = environment["BEAM_UI_TEST_GALLERY_SCAN"]
        let name: String
        let count: Int
        if let fixture {
            try XCTSkipUnless(fixture.hasPrefix("Beam-Photo-Gallery-"),
                              "Supply four photo frames: red, excluded green, unreadable, then blue.")
            name = fixture
            count = 4
        } else {
            let configuredCount = environment["BEAM_UI_TEST_SCAN_FRAME_COUNT"].flatMap(Int.init)
            try XCTSkipUnless(configuredCount.map { $0 >= 2 } == true, "Supply a scan name and its original frame count.")
            count = try XCTUnwrap(configuredCount)
            name = try configuredScanName()
        }
        let orientation = XCUIDevice.shared.orientation
        if fixture != nil { XCUIDevice.shared.orientation = .portrait }
        defer {
            if fixture != nil { XCUIDevice.shared.orientation = orientation == .unknown ? .portrait : orientation }
        }
        let app = launchOpeningSavedScan(named: name)
        let view = app.buttons[ID.viewerView]
        let photos = app.buttons["beam.viewer.photos"]
        let viewerMode = view.value as? String

        func checkControls(landscape: Bool? = nil) {
            if let landscape {
                let didRotate = NSPredicate { _, _ in
                    let frame = app.windows.firstMatch.frame
                    return landscape ? frame.width > frame.height : frame.height > frame.width
                }
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: didRotate, object: nil)], timeout: 5),
                               .completed)
            }
            XCTAssertTrue(view.isHittable && photos.isHittable)
            XCTAssertLessThanOrEqual(view.frame.maxX, photos.frame.minX)
            XCTAssertEqual(view.frame.midY, photos.frame.midY, accuracy: 1)
        }

        if fixture != nil {
            checkControls(landscape: false)
            XCUIDevice.shared.orientation = .landscapeLeft
            checkControls(landscape: true)
            XCUIDevice.shared.orientation = .portrait
            checkControls(landscape: false)
        } else {
            checkControls()
        }
        photos.tap()

        let grid = app.collectionViews["beam.viewer.photos.grid"]
        guard grid.waitForExistence(timeout: 5) else {
            XCTFail("Opening scan photos must show the thumbnail grid.")
            return
        }
        func thumbnail(_ position: Int) -> XCUIElement {
            grid.descendants(matching: .any)["beam.viewer.photos.thumbnail.\(position)"]
        }
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@",
                                                                    ["Thumbnails", "Миниатюры"])).firstMatch
        let gallery = app.otherElements["beam.viewer.photos.stage"]
        let current = app.staticTexts["beam.viewer.photos.position"]
        let share = app.buttons["beam.viewer.photos.share"]
        let photo = app.images["beam.viewer.photos.image"]
        XCTAssertFalse(gallery.exists)
        if fixture != nil {
            func checkGrid(landscape: Bool) {
                let window = app.windows.firstMatch
                let hasThumbnails = NSPredicate { _, _ in
                    let frame = window.frame
                    guard landscape == (frame.width > frame.height) else { return false }
                    return [(1, 0), (2, 1), (4, 2)].allSatisfy { position, channel in
                        let cell = thumbnail(position)
                        return cell.isHittable && self.thumbnailColor(of: cell, isDominantIn: channel)
                    }
                }
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hasThumbnails, object: nil)],
                                              timeout: 10), .completed)
                let first = thumbnail(1).frame
                let second = thumbnail(2).frame
                let fourth = thumbnail(4).frame
                XCTAssertLessThanOrEqual(first.maxX, second.minX)
                XCTAssertEqual(first.midY, second.midY, accuracy: 1)
                if landscape {
                    XCTAssertEqual(first.midY, fourth.midY, accuracy: 1)
                } else {
                    XCTAssertLessThanOrEqual(first.maxY, fourth.minY)
                }
                XCTAssertTrue(thumbnail(3).isHittable)
                let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                screenshot.name = landscape ? "Scan photo grid in landscape" : "Scan photo grid in portrait"
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }

            checkGrid(landscape: false)
            XCUIDevice.shared.orientation = .landscapeLeft
            checkGrid(landscape: true)
            XCUIDevice.shared.orientation = .portrait
            checkGrid(landscape: false)
        }
        var counterBaseline: CGFloat?
        func check(_ position: Int, color: Int) {
            let labels = ["Photo %ld of %ld", "Фото %ld из %ld"].map {
                String(format: $0, locale: .current, position, count)
            }
            let displayed = NSPredicate { _, _ in
                current.exists && labels.contains(current.label) && share.isEnabled && photo.exists
            }
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: displayed, object: nil)], timeout: 10)
            if result != .completed {
                let actual = current.exists ? current.label : "<missing>"
                XCTFail("Expected \(labels), found \(actual). Share enabled: \(share.exists && share.isEnabled), image visible: \(photo.exists).")
                return
            }
            if let counterBaseline {
                XCTAssertEqual(current.frame.midY, counterBaseline, accuracy: 1, "The photo counter moved on swipe.")
            } else {
                counterBaseline = current.frame.midY
            }
            if fixture != nil { XCTAssertTrue(thumbnailColor(of: photo, isDominantIn: color)) }
        }

        func checkZoomed(_ expected: Bool) {
            let zoomMatches = NSPredicate { _, _ in
                photo.exists && ((photo.value as? String)?.isEmpty == false) == expected
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: zoomMatches, object: nil)],
                                          timeout: 5), .completed)
        }

        func checkPinch(at position: Int, color: Int) {
            gallery.pinch(withScale: 2.5, velocity: 2)
            checkZoomed(true)
            gallery.swipeLeft()
            check(position, color: color)
            gallery.pinch(withScale: 0.25, velocity: -2)
            checkZoomed(false)
        }

        var sharedPosition = 2
        if fixture != nil {
            thumbnail(2).tap()
            check(2, color: 1)
            checkPinch(at: 2, color: 1)
            gallery.pinch(withScale: 2.5, velocity: 2)
            checkZoomed(true)
            app.buttons.matching(NSPredicate(format: "label IN %@", ["Previous Photo", "Предыдущее фото"])).firstMatch.tap()
            check(1, color: 0)
            checkZoomed(false)
            app.buttons.matching(NSPredicate(format: "label IN %@", ["Next Photo", "Следующее фото"])).firstMatch.tap()
            check(2, color: 1)
            gallery.swipeLeft()
            let unavailable = app.staticTexts["beam.viewer.photos.status"]
            XCTAssertTrue(unavailable.waitForExistence(timeout: 10))
            XCTAssertFalse(share.isEnabled)
            gallery.swipeLeft()
            sharedPosition = 4
            check(sharedPosition, color: 2)
        } else {
            thumbnail(1).tap()
            check(1, color: 0)
            checkPinch(at: 1, color: 0)
            gallery.swipeLeft()
            check(2, color: 1)
        }
        let filename = (current.label.hasPrefix("Photo") ? "Scan Photo " : "Фото скана ") + "\(sharedPosition)"
        share.tap()
        dismissShareSheet(for: filename, in: app)
        check(sharedPosition, color: fixture != nil ? 2 : 1)
        back.tap()
        XCTAssertTrue(thumbnail(sharedPosition).isHittable)
        app.buttons["beam.viewer.photos.close"].tap()
        requireViewer(in: app, scanName: name)
        XCTAssertEqual(view.value as? String, viewerMode)
    }

    @MainActor
    func testSavedScanPhotoIgnoresPendingThumbnailWhenChangingAspectRatio() throws {
        #if targetEnvironment(simulator)
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_GALLERY_ASPECT_SCAN"] ?? ""
        try XCTSkipIf(name.isEmpty, "Set BEAM_UI_TEST_GALLERY_ASPECT_SCAN to the scan from make_gallery_aspect_scan.py.")
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = orientation == .unknown ? .portrait : orientation }
        let app = launchOpeningSavedScan(named: name, environment: ["BEAM_UI_TEST_DELAY_FIRST_PHOTO": "1"])
        app.buttons["beam.viewer.photos"].tap()
        let grid = app.collectionViews["beam.viewer.photos.grid"]
        let thumbnail = grid.descendants(matching: .any)["beam.viewer.photos.thumbnail.1"]
        let thumbnailReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            thumbnail.isHittable && self.thumbnailColor(of: thumbnail, isDominantIn: 0)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [thumbnailReady], timeout: 10), .completed)

        let stage = app.otherElements["beam.viewer.photos.stage"]
        let photo = app.images["beam.viewer.photos.image"]
        let share = app.buttons["beam.viewer.photos.share"]
        let next = app.buttons.matching(NSPredicate(format: "label IN %@", ["Next Photo", "Следующее фото"])).firstMatch
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@", ["Thumbnails", "Миниатюры"])).firstMatch
        let loaded = NSPredicate { _, _ in photo.exists && share.isEnabled }

        thumbnail.tap()
        XCTAssertTrue(stage.waitForExistence(timeout: 5))
        XCTAssertFalse(share.isEnabled, "Navigate before decoding the selected thumbnail's full preview.")
        next.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: loaded, object: nil)], timeout: 5), .completed)
        XCTAssertTrue(thumbnailColor(of: photo, isDominantIn: 1))
        XCTAssertEqual(photo.frame.width, stage.frame.width, accuracy: 2)
        XCTAssertEqual(photo.frame.height, photo.frame.width * 4 / 3, accuracy: 2,
                       "The second photo must fit at its portrait aspect ratio.")

        let oldPhotoResurfaced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            photo.exists && self.thumbnailColor(of: photo, isDominantIn: 0)
        }, object: nil)
        oldPhotoResurfaced.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [oldPhotoResurfaced], timeout: 9), .completed)

        back.tap()
        XCTAssertTrue(thumbnail.isHittable)
        thumbnail.tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        XCTAssertTrue(thumbnailColor(of: photo, isDominantIn: 0))
        XCTAssertFalse(share.isEnabled)
        photo.pinch(withScale: 2.5, velocity: 2)
        let zoom = try XCTUnwrap(photo.value as? String, "The thumbnail must support zoom before full preview.")
        XCTAssertFalse(share.isEnabled, "Zoom the thumbnail while the preview is pending.")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: loaded, object: nil)], timeout: 12), .completed)
        XCTAssertEqual(photo.value as? String, zoom, "Replacing the same thumbnail with its full preview must preserve zoom.")
        #else
        throw XCTSkip("The pending preview is controlled by the simulator.")
        #endif
    }

    @MainActor
    func testSavedScanPhotoGridKeepsItsScrollPosition() throws {
        let scan = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LONG_GALLERY_SCAN"]
        try XCTSkipUnless(scan?.hasPrefix("Beam-Photo-Gallery-") == true,
                          "Supply 121 gallery frames with a green frame followed by a blue frame at the end.")
        let originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if originalOrientation != .unknown { XCUIDevice.shared.orientation = originalOrientation } }
        let app = launchOpeningSavedScan(named: try XCTUnwrap(scan))
        app.buttons["beam.viewer.photos"].tap()
        let grid = app.collectionViews["beam.viewer.photos.grid"]
        guard grid.waitForExistence(timeout: 5) else {
            XCTFail("Opening scan photos must show the thumbnail grid.")
            return
        }

        let thumbnails = grid.descendants(matching: .any)
        let first = thumbnails["beam.viewer.photos.thumbnail.1"]
        let penultimate = thumbnails["beam.viewer.photos.thumbnail.120"]
        let last = thumbnails["beam.viewer.photos.thumbnail.121"]
        XCTAssertTrue(first.isHittable)
        XCTAssertFalse(last.isHittable)
        for _ in 0..<8 where !last.isHittable {
            grid.swipeUp(velocity: .fast)
        }
        let hasThumbnails = NSPredicate { _, _ in
            penultimate.isHittable && last.isHittable
                && self.thumbnailColor(of: penultimate, isDominantIn: 1)
                && self.thumbnailColor(of: last, isDominantIn: 2)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hasThumbnails, object: nil)],
                                      timeout: 10), .completed)
        XCTAssertFalse(first.isHittable)
        let originalY = last.frame.midY
        penultimate.tap()
        let photo = app.images["beam.viewer.photos.image"]
        XCTAssertTrue(photo.waitForExistence(timeout: 10))
        XCTAssertTrue(thumbnailColor(of: photo, isDominantIn: 1))
        app.otherElements["beam.viewer.photos.stage"].swipeLeft()
        let showsBlue = NSPredicate { _, _ in photo.exists && self.thumbnailColor(of: photo, isDominantIn: 2) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: showsBlue, object: nil)], timeout: 10),
                       .completed)
        app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@",
                                                        ["Thumbnails", "Миниатюры"])).firstMatch.tap()
        XCTAssertTrue(last.isHittable)
        XCTAssertEqual(last.frame.midY, originalY, accuracy: 1)
        XCTAssertFalse(first.isHittable)
        app.buttons["beam.viewer.photos.close"].tap()
        requireViewer(in: app, scanName: try XCTUnwrap(scan))
    }

    @MainActor
    func testCloudDisplayOptionsKeepRuler() throws {
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        let ruler = app.staticTexts["beam.viewer.measurement.1"]
        XCTAssertTrue(ruler.waitForExistence(timeout: 5))
        let length = ruler.label
        func toggle(_ id: String) {
            app.buttons[ID.viewerView].tap()
            let item = app.buttons["beam.viewer." + id]
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.tap()
            requireDisappearance(of: item)
        }
        toggle("shading")
        toggle("detail")
        app.pinch(withScale: 2, velocity: 2)
        let fitted = ruler.frame
        XCTAssertEqual(ruler.label, length)
        attachCoverageScreenshot(app.screenshot(), named: "Detail and shading enabled")
        toggle("detail")
        toggle("shading")
        XCTAssertEqual(ruler.frame.midX, fitted.midX, accuracy: 1)
        XCTAssertEqual(ruler.frame.midY, fitted.midY, accuracy: 1)
        XCTAssertEqual(ruler.label, length)
    }

    @MainActor
    func testFramingKeepsAllMeasurements() throws {
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        for item in ["focus", "all"] {
            app.buttons[ID.viewerView].tap()
            let option = app.buttons["beam.viewer.frame." + item]
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
            requireDisappearance(of: option)
            requireViewer(in: app, scanName: name)
            attachCoverageScreenshot(app.screenshot(), named: "Viewer framing " + item)
        }
    }

    @MainActor
    func testGeometryModeRoundTrip() throws {
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        for mode in ["original", "aligned", "original"] {
            app.buttons[ID.viewerView].tap()
            let geometry = menuButton("beam.viewer.geometry", titles: ["Geometry", "Геометрия"], in: app)
            XCTAssertTrue(geometry.waitForExistence(timeout: 4))
            geometry.tap()
            let option = menuButton("beam.viewer.geometry." + mode, titles: mode == "original"
                ? ["Original", "Исходная"] : ["Aligned with Model", "Согласовано с моделью"], in: app)
            XCTAssertTrue(option.waitForExistence(timeout: 4))
            option.tap()
            requireDisappearance(of: option)
            let export = app.buttons[ID.export]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in export.isEnabled }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed)
            let value = export.value as? String ?? ""
            if mode == "aligned", !["Aligned with Model", "Согласовано с моделью"].contains(value) {
                let hint = app.staticTexts["beam.viewer.pipe.status"]
                XCTAssertTrue(hint.waitForExistence(timeout: 5))
                XCTAssertTrue(hint.label.contains("коррекц") || hint.label.contains("correction"))
            } else if mode == "original" {
                XCTAssertTrue(["Original", "Исходная"].contains(value))
            }
            attachCoverageScreenshot(app.screenshot(), named: "Selected geometry " + mode)
        }
    }

    @MainActor
    func testAvailableToolsMatchMenu() throws {
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        let build = app.buttons["beam.viewer.build"]
        let finish = app.buttons[ID.measure]
        XCTAssertTrue(build.waitForExistence(timeout: 5))
        finish.tap()
        XCTAssertTrue(app.buttons["beam.viewer.measure.mode.circumference"].waitForExistence(timeout: 3))
        XCTAssertFalse(build.exists)
        XCTAssertFalse(app.buttons["beam.viewer.continue"].exists)
        XCTAssertTrue(["Done", "Готово"].contains(finish.label))
        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_EXPECT_NO_DIAGNOSTICS"] == "1" {
            app.buttons[ID.viewerView].tap()
            let reset = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Вернуть вид"], in: app)
            XCTAssertTrue(reset.waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["beam.viewer.depthPick"].exists)
            reset.tap()
            requireDisappearance(of: reset)
        }
        app.buttons["beam.viewer.measure.mode.area"].tap()
        XCTAssertTrue(app.buttons["beam.viewer.area.close"].isHittable)
        XCTAssertFalse(app.buttons["beam.viewer.area.close"].isEnabled)
        XCTAssertTrue(app.staticTexts["beam.viewer.pipe.status"].firstMatch.label.contains("0"))
        finish.tap()
        XCTAssertTrue(build.waitForExistence(timeout: 4))
        let view = app.buttons[ID.viewerView]
        view.tap()
        let reset = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Вернуть вид"], in: app)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["beam.viewer.pipes"].exists)
        XCTAssertFalse(app.buttons["beam.viewer.pipes.detected"].exists)
        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_EXPECT_NO_DIAGNOSTICS"] == "1" {
            for item in ["geometry", "shading", "detail", "frame.focus"] {
                XCTAssertFalse(app.buttons["beam.viewer." + item].exists, item)
            }
        }
        reset.tap()
        app.buttons[ID.export].tap()
        XCTAssertTrue(menuButton(ID.exportOBJ, titles: ["Textured OBJ Model", "Модель OBJ с текстурами"], in: app)
            .waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Revit'")).firstMatch.exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.68)).tap()
    }

    @MainActor
    func testViewerControlsForNamedSavedScan() throws {
        let scanName = try configuredScanName()
        let app = launchOpeningSavedScan(named: scanName)

        let view = app.buttons[ID.viewerView]
        XCTAssertTrue(view.waitForExistence(timeout: 10))
        view.tap()
        let reset = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Вернуть вид"], in: app)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.tap()
        requireDisappearance(of: reset)

        let measure = app.buttons[ID.measure]
        let firstPoint = app.buttons[ID.firstPoint]
        measure.tap()
        XCTAssertTrue(firstPoint.waitForExistence(timeout: 5))
        XCTAssertTrue(firstPoint.isEnabled)
        XCTAssertTrue(measure.isSelected)
        let length = app.buttons["beam.viewer.measure.mode.length"]
        let area = app.buttons["beam.viewer.measure.mode.area"]
        XCTAssertTrue(length.isSelected)
        XCTAssertFalse(area.isSelected)
        area.tap()
        XCTAssertTrue(area.isSelected)
        XCTAssertFalse(length.isSelected)
        XCTAssertFalse(app.buttons["beam.viewer.area.close"].isEnabled)
        attachCoverageScreenshot(app.screenshot(), named: "Area selected in viewer")
        measure.tap()
        requireDisappearance(of: area)
        XCTAssertFalse(measure.isSelected)

        app.buttons[ID.export].tap()
        let obj = menuButton(ID.exportOBJ, titles: ["Textured OBJ Model", "Модель OBJ с текстурами"], in: app)
        XCTAssertTrue(obj.waitForExistence(timeout: 5))
        let pointCloud = menuButton(ID.exportPointCloud, titles: ["Export Point Cloud", "Экспорт облака"], in: app)
        XCTAssertTrue(pointCloud.waitForExistence(timeout: 5))
        pointCloud.tap()
        let ply = app.buttons["PLY"]
        XCTAssertTrue(ply.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["LAS"].exists)
        #if !targetEnvironment(simulator)
        XCTAssertTrue(app.buttons["LAZ"].exists)
        #endif
        let outsideExportMenu = app.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.65))
        outsideExportMenu.tap()
        requireDisappearance(of: ply)
        if obj.exists { outsideExportMenu.tap() }
        requireDisappearance(of: obj)

        requireViewer(in: app, scanName: scanName)
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testCaptureUsesLiDARPointsWithoutCameraMode() throws {
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "Capture requires an iPhone with LiDAR.")
        let app = XCUIApplication()
        app.launch()
        let newScan = app.buttons[ID.newScan]
        XCTAssertTrue(newScan.waitForExistence(timeout: 15))
        newScan.tap()
        let captureView = app.buttons[ID.captureView]
        XCTAssertTrue(captureView.waitForExistence(timeout: 15))
        XCTAssertTrue(CaptureView.frame.titles.contains(captureView.value as? String ?? ""))
        selectCaptureView(.frame, in: app, attachChoices: true)
        app.buttons["beam.capture.close"].tap()
        XCTAssertTrue(newScan.waitForExistence(timeout: 10))
    }

    @MainActor
    func testLandscapeCaptureControlsAreCompact() throws {
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "Capture requires an iPhone with LiDAR.")
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original == .unknown ? .portrait : original }
        XCUIDevice.shared.orientation = .landscapeLeft

        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()
        let newScan = app.buttons[ID.newScan]
        XCTAssertTrue(newScan.waitForExistence(timeout: 15))
        newScan.tap()
        let record = app.buttons[ID.record]
        let close = app.buttons["beam.capture.close"]
        XCTAssertTrue(record.waitForExistence(timeout: 15))
        let light = app.buttons["beam.capture.flashlight"]
        XCTAssertTrue(light.waitForExistence(timeout: 8))
        let pipes = app.buttons["beam.capture.pipes"]
        let views = app.buttons[ID.captureView]
        for orientation: UIDeviceOrientation in [.landscapeLeft, .portrait, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let size = app.windows.firstMatch.frame.size
                guard (size.width > size.height) == orientation.isLandscape else { return false }
                return orientation.isLandscape ? abs(close.frame.midX - light.frame.midX) < 2
                    : abs((close.frame.midX + record.frame.midX) / 2 - size.width / 2) < 2
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 6), .completed)
            let screen = app.windows.firstMatch.frame
            XCTAssertEqual(screen.width > screen.height, orientation.isLandscape)
            for button in [close, record, light, views] {
                XCTAssertTrue(button.isHittable, button.identifier)
                XCTAssertTrue(screen.contains(button.frame), button.identifier)
                XCTAssertGreaterThanOrEqual(button.frame.height.rounded(), 44)
            }
            XCTAssertLessThan(views.frame.midX, screen.width * 0.25)
            XCTAssertGreaterThan(light.frame.midX, screen.width * 0.75)
            XCTAssertEqual(views.frame.midY, light.frame.midY, accuracy: 2)
            XCTAssertFalse(pipes.exists)
            XCTAssertLessThan(light.frame.maxY, close.frame.minY)
            XCTAssertLessThan(record.frame.maxX, close.frame.minX)
            XCTAssertEqual(record.frame.midY, close.frame.midY, accuracy: 2)
            if orientation.isLandscape {
                XCTAssertEqual(close.frame.midX, light.frame.midX, accuracy: 2)
            } else {
                XCTAssertEqual((close.frame.midX + record.frame.midX) / 2, screen.midX, accuracy: 2)
            }
            let suffix = orientation.isLandscape ? "landscape" : "portrait"
            attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Capture layout " + suffix)
        }
        func selectFlashlightMode(_ id: String, titles: [String]) {
            light.tap()
            let mode = menuButton("beam.capture.flashlight." + id, titles: titles, in: app)
            XCTAssertTrue(mode.waitForExistence(timeout: 5))
            mode.tap()
        }
        selectFlashlightMode("auto", titles: ["Auto", "Авто"])
        let automatic = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let value = light.value as? String ?? ""
            return value.localizedCaseInsensitiveContains("Auto") || value.contains("Авто")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [automatic], timeout: 6), .completed)
        attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Landscape capture light auto")
        selectFlashlightMode("off", titles: ["Off", "Выкл."])
        XCTAssertFalse(light.isSelected)
        selectFlashlightMode("on", titles: ["On", "Вкл."])
        let active = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: light)
        XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 8), .completed)
        attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Landscape capture light on")
        close.tap()
        XCTAssertTrue(newScan.waitForExistence(timeout: 10))
        newScan.tap()
        XCTAssertTrue(light.waitForExistence(timeout: 8))
        XCTAssertFalse(light.isSelected)
        close.tap()
    }

    @MainActor
    func testCaptureHistoryBackRestoresRefinedModel() throws {
        let name = try configuredScanName()
        let app = launchOpeningSavedScan(named: name)
        let build = app.buttons["beam.viewer.build"]
        XCTAssertTrue(build.waitForExistence(timeout: 10))
        build.tap()
        let view = app.buttons[ID.viewerView]
        let onModel = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            ["Refined Model", "Чистовая модель"].contains(view.value as? String ?? "")
        }, object: nil)
        guard XCTWaiter.wait(for: [onModel], timeout: 40) == .completed else {
            XCTFail("The fixture did not open a refined model.")
            return
        }
        view.tap()
        let history = menuButton("beam.viewer.view.captureHistory", titles: ["Capture History", "История съёмки"], in: app)
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.tap()
        let all = app.buttons["beam.viewer.history.all"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        all.tap()
        let back = app.buttons[ID.viewerClose]
        let preview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            back.exists && ["Back to Scan", "Назад к скану"].contains(back.label)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [preview], timeout: 15), .completed)
        back.tap()
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            ["Refined Model", "Чистовая модель"].contains(view.value as? String ?? "")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 20), .completed)
        requireViewer(in: app, scanName: name)
    }

    @MainActor
    func testViewerPlacesToolsByOrientation() throws {
        let scanName = try configuredScanName()
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original == .unknown ? .portrait : original }
        XCUIDevice.shared.orientation = .portrait

        let app = launchOpeningSavedScan(named: scanName)
        let window = app.windows.firstMatch
        let view = app.buttons[ID.viewerView]
        let export = app.buttons[ID.export]
        let measure = app.buttons[ID.measure]
        let trash = app.buttons["beam.viewer.measure.delete"]
        let resume = app.buttons["beam.viewer.continue"]
        let close = app.buttons[ID.viewerClose]
        let build = app.buttons["beam.viewer.build"]

        for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let frame = window.frame
                return orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 8), .completed)

            let screen = window.frame
            for button in [view, export, measure, resume, close, build] {
                XCTAssertTrue(button.isHittable, button.identifier)
                XCTAssertTrue(screen.contains(button.frame), button.identifier)
            }
            XCTAssertLessThan(view.frame.midX, screen.width * 0.25)
            XCTAssertGreaterThan(export.frame.midX, screen.width * 0.75)
            XCTAssertEqual(view.frame.midY, export.frame.midY, accuracy: 3)
            XCTAssertLessThan(export.frame.midY, measure.frame.midY)
            XCTAssertLessThan(measure.frame.midX, screen.width * 0.25)
            XCTAssertEqual(export.frame.height, measure.frame.height, accuracy: 2)
            XCTAssertEqual(export.frame.width, measure.frame.width, accuracy: 2)
            XCTAssertEqual(measure.frame.midX, view.frame.midX, accuracy: 2)
            XCTAssertEqual(trash.frame.midX, measure.frame.midX, accuracy: 2)
            XCTAssertLessThan(measure.frame.maxY, trash.frame.minY)
            XCTAssertFalse(app.buttons["beam.viewer.pipes"].exists)
            XCTAssertLessThan(resume.frame.maxX, close.frame.minX)
            XCTAssertEqual(resume.frame.midY, close.frame.midY, accuracy: 3)
            XCTAssertEqual(build.frame.midX, screen.midX, accuracy: 8)
            XCTAssertFalse(app.buttons["beam.viewer.captureBlock"].exists)
            if orientation.isLandscape {
                XCTAssertGreaterThan(resume.frame.midX, screen.midX)
                XCTAssertEqual(close.frame.midX, export.frame.midX, accuracy: 2)
                XCTAssertEqual(build.frame.midY, close.frame.midY, accuracy: 4)
            } else {
                XCTAssertEqual((resume.frame.midX + close.frame.midX) / 2, screen.midX, accuracy: 8)
                XCTAssertLessThan(build.frame.maxY, close.frame.minY)
            }

            let suffix = orientation.isLandscape ? "landscape" : "portrait"
            attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Viewer layout " + suffix)
            measure.tap()
            let area = app.buttons["beam.viewer.measure.mode.area"]
            XCTAssertTrue(area.waitForExistence(timeout: 5))
            area.tap()
            XCTAssertTrue(area.isSelected)
            XCTAssertEqual(area.frame.midX, measure.frame.midX, accuracy: 2)
            XCTAssertEqual(area.frame.width, area.frame.height, accuracy: 2)
            XCTAssertLessThan(trash.frame.maxY, area.frame.minY)
            let hint = app.staticTexts["beam.viewer.pipe.status"]
            XCTAssertTrue(hint.exists)
            XCTAssertEqual(hint.frame.midX, screen.midX, accuracy: 8)
            XCTAssertFalse(build.exists)
            XCTAssertFalse(resume.exists)
            let contour = app.buttons["beam.viewer.area.close"]
            XCTAssertTrue(contour.isHittable)
            XCTAssertLessThan(hint.frame.maxY, contour.frame.minY)
            XCTAssertFalse(contour.frame.intersects(close.frame))
            attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Viewer area " + suffix)
            measure.tap()
            requireDisappearance(of: area)
        }

        view.tap()
        let diagnostics = app.buttons["beam.viewer.view.diagnostics"]
        let menu = app.collectionViews.containing(.button, identifier: ID.resetViewpoint).firstMatch
        if !diagnostics.waitForExistence(timeout: 1), menu.exists { menu.swipeUp() }
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5))
        diagnostics.tap()
        XCTAssertTrue(app.buttons["beam.viewer.captureBlock"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testAppearanceChoiceSurvivesRelaunch() throws {
        let app = XCUIApplication()
        let light = ["Light", "Светлая"]
        let dark = ["Dark", "Тёмная"]
        let system = ["System", "Системная"]

        func settingsPicker() -> XCUIElement {
            let settings = app.buttons["beam.home.settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            settings.tap()
            let picker = menuButton("beam.settings.appearance", titles: ["Theme", "Тема"], in: app)
            XCTAssertTrue(picker.waitForExistence(timeout: 10))
            return picker
        }
        func choose(_ titles: [String], in picker: XCUIElement) {
            picker.tap()
            let option = app.buttons.matching(NSPredicate(format: "label IN %@", titles)).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
            XCTAssertTrue(hasValue(titles, in: picker))
        }
        func hasValue(_ titles: [String], in picker: XCUIElement) -> Bool {
            let value = (picker.value as? String ?? "") + " " + picker.label
            return titles.contains { value.localizedCaseInsensitiveContains($0) }
        }
        func closeSettings() {
            app.buttons["beam.settings.close"].tap()
        }

        app.launch()
        let firstPicker = settingsPicker()
        let initial = try XCTUnwrap([light, dark, system].first { hasValue($0, in: firstPicker) }, firstPicker.debugDescription)
        choose(light, in: firstPicker)
        closeSettings()
        attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Light home")
        choose(dark, in: settingsPicker())
        closeSettings()
        attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "Dark home")
        app.terminate()
        app.launch()
        let restored = settingsPicker()
        XCTAssertTrue(hasValue(dark, in: restored))
        choose(system, in: restored)
        attachCoverageScreenshot(XCUIScreen.main.screenshot(), named: "System theme settings")
        if initial != system { choose(initial, in: restored) }
        closeSettings()
    }

    @MainActor
    func testSettingsStorageCacheControls() throws {
        let action = ProcessInfo.processInfo.environment["BEAM_UI_TEST_STORAGE_CACHE_ACTION"]
        try XCTSkipUnless(action == "clear" || action == "cancel", "Supply a cache fixture and an explicit test action.")
        continueAfterFailure = false
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        try checkStorage(action: try XCTUnwrap(action))
    }

    @MainActor
    private func checkStorage(action: String) throws {
        let app = XCUIApplication()
        app.launch()
        openSettings(in: app)
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        let clear = app.buttons["beam.settings.cache.clear"]
        for _ in 0..<6 {
            if clear.exists && clear.isHittable { break }
            form.swipeUp()
        }
        XCTAssertTrue(clear.exists && clear.isHittable && clear.isEnabled)
        let scans = app.descendants(matching: .any)["beam.settings.storage.scans"].firstMatch
        let models = app.descendants(matching: .any)["beam.settings.storage.models"].firstMatch
        XCTAssertTrue(scans.exists && models.exists)
        let scanText = scans.label, modelText = models.label
        attachCoverageScreenshot(app.screenshot(), named: "Beam storage breakdown")
        clear.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let button = alert.buttons[action == "clear" ? "beam.settings.cache.confirm" : "beam.settings.cache.cancel"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        requireDisappearance(of: alert)
        if action == "clear" {
            let receipt = app.staticTexts["beam.settings.cache.result"]
            XCTAssertTrue(receipt.waitForExistence(timeout: 15))
            XCTAssertFalse(clear.isEnabled)
        } else {
            XCTAssertTrue(clear.isEnabled)
        }
        XCTAssertEqual(scans.label, scanText)
        XCTAssertEqual(models.label, modelText)
    }

    @MainActor
    func testSettingsShowPublicVersion() {
        let app = XCUIApplication()
        app.launch()
        openSettings(in: app)
        let version = app.staticTexts["beam.settings.version"]
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        for _ in 0..<3 {
            if version.exists && version.isHittable { break }
            form.swipeUp()
        }
        XCTAssertTrue(version.exists && version.isHittable)
        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_EXPECT_NO_DIAGNOSTICS"] == "1" {
            let diagnostics = NSPredicate(format: "label IN %@", ["Diagnostics", "Диагностика"])
            XCTAssertFalse(app.descendants(matching: .any).matching(diagnostics).firstMatch.exists)
        }
        XCTAssertNotNil(version.label.range(of: #"^Beam [0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression))
        if let expected = ProcessInfo.processInfo.environment["BEAM_UI_TEST_PUBLIC_VERSION"] {
            XCTAssertEqual(version.label, "Beam " + expected)
        }
    }

    @MainActor
    private func showsPointCloud(in app: XCUIApplication) -> Bool {
        let view = app.buttons[ID.viewerView]
        XCTAssertTrue(view.exists)
        return ["Point Cloud View", "Облако точек"].contains(view.value as? String ?? "")
    }

    @MainActor
    private func selectSavedRepresentation(model: Bool, named name: String, in app: XCUIApplication) {
        app.buttons[ID.viewerView].tap()
        let action = app.buttons[model ? "beam.viewer.view.model" : "beam.viewer.view.cloud"]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
        requireDisappearance(of: action)
        requireViewer(in: app, scanName: name)
        XCTAssertEqual(showsPointCloud(in: app), !model)
    }

    @MainActor
    private func openExportFixture(named name: String) -> XCUIApplication {
        let app = launchOpeningSavedScan(named: name)
        if let mode = ProcessInfo.processInfo.environment["BEAM_UI_TEST_EXPORT_VIEW"] {
            XCTAssertTrue(["cloud", "model"].contains(mode))
            selectSavedRepresentation(model: mode == "model", named: name, in: app)
        }
        return app
    }

    @MainActor
    func testTexturedOBJExportFromNamedScan() throws {
        let name = try configuredScanName()
        let app = openExportFixture(named: name)
        exportTexturedOBJ(named: name, in: app)
    }

    @MainActor
    private func exportTexturedOBJ(named name: String, in app: XCUIApplication) {
        app.buttons[ID.export].tap()
        let obj = menuButton(ID.exportOBJ, titles: ["Textured OBJ Model", "Модель OBJ с текстурами"], in: app)
        XCTAssertTrue(obj.waitForExistence(timeout: 5))
        obj.tap()
        dismissShareSheet(for: name, in: app)
        requireViewer(in: app, scanName: name)
    }

    @MainActor
    func testSavedScanStartsWithCloudEvenWithPreparedModel() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_PREPARED_MODEL_SCAN"] ?? ""
        try XCTSkipIf(name.isEmpty, "Supply a disposable scan that can be built and reopened.")
        continueAfterFailure = false
        let app = launchOpeningSavedScan(named: name)
        let model = app.buttons["beam.viewer.build"]
        let close = app.buttons[ID.viewerClose]

        XCTAssertTrue(showsPointCloud(in: app))
        XCTAssertTrue(model.exists)
        model.tap()
        let progress = app.staticTexts["beam.progress.detail"]
        XCTAssertTrue(progress.waitForExistence(timeout: 8))
        attachCoverageScreenshot(app.screenshot(), named: "Beam operation progress")
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(showsPointCloud(in: app))
        close.tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))

        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        XCTAssertTrue(model.isHittable, "The cached model remains available as an explicit action")
        model.tap()
        XCTAssertTrue(close.isHittable && close.isEnabled)
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(showsPointCloud(in: app))
        close.tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testCorruptPreparedModelCanBeRebuiltThroughExport() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_CORRUPT_MODEL_SCAN"] ?? ""
        try XCTSkipIf(name.isEmpty, "Supply a copied scan with a damaged model ZIP.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-DepthConfidence", "2"]
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        XCTAssertTrue(app.buttons["beam.viewer.build"].exists, "The damaged model must be replaceable.")
        exportTexturedOBJ(named: name, in: app)

        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        selectSavedRepresentation(model: true, named: name, in: app)
        app.buttons[ID.viewerClose].tap()
    }

    @MainActor
    func testLegacyRefinedModelCanBeCancelledUpgradedAndExported() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LEGACY_MODEL_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Model-Upgrade-Test-"), "Supply a copied scan with a valid previous-generation ZIP.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-MinDepth", "0", "-MaxDepth", "0", "-DepthConfidence", "2"]
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()

        let rebuild = menuButton("beam.viewer.view.rebuildModel",
                                 titles: ["Rebuild Refined Model", "Пересобрать чистовую модель"], in: app)
        let view = app.buttons[ID.viewerView]
        let close = app.buttons[ID.viewerClose]
        let cancel = app.buttons["beam.progress.cancel"]

        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        selectSavedRepresentation(model: true, named: name, in: app)
        view.tap()
        XCTAssertTrue(rebuild.waitForExistence(timeout: 5))
        rebuild.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        requireDisappearance(of: cancel)
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(showsPointCloud(in: app), "Cancellation should restore the prior model.")
        view.tap()
        XCTAssertTrue(rebuild.waitForExistence(timeout: 5), "The legacy model should still offer a rebuild.")
        rebuild.tap()
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(showsPointCloud(in: app))
        view.tap()
        let model = app.buttons["beam.viewer.view.model"]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        XCTAssertFalse(rebuild.exists, "The new model should be current after reconstruction.")
        model.tap()
        requireDisappearance(of: model)

        close.tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        exportTexturedOBJ(named: name, in: app)
        close.tap()

        if let direct = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LEGACY_EXPORT_SCAN"] {
            openLibrary(in: app)
            openScan(named: direct, in: app)
            requireViewer(in: app, scanName: direct)
            XCTAssertTrue(showsPointCloud(in: app), "Export is available directly from the point cloud.")
            exportTexturedOBJ(named: direct, in: app)
            XCTAssertTrue(showsPointCloud(in: app), "Export should retain the active view.")
            view.tap()
            XCTAssertTrue(model.waitForExistence(timeout: 5))
            XCTAssertFalse(rebuild.exists, "Export should build and cache the current model.")
            model.tap()
            requireDisappearance(of: model)
            close.tap()
        }
    }

    @MainActor
    func testRebuildsNamedLegacyModelAtSameViewpoint() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_TEXTURE_COMPARISON_SCAN"] ?? ""
        try XCTSkipIf(name.isEmpty, "Supply a saved scan with a previous-generation refined model.")
        continueAfterFailure = false
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launchArguments += ["-MinDepth", "0", "-MaxDepth", "0", "-DepthConfidence", "2"]
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        let rebuild = menuButton("beam.viewer.view.rebuildModel",
                                 titles: ["Rebuild Refined Model", "Пересобрать чистовую модель"], in: app)
        let view = app.buttons[ID.viewerView]
        func capture(_ label: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = label
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        selectSavedRepresentation(model: true, named: name, in: app)
        capture("Refined model before rebuild")
        view.tap()
        XCTAssertTrue(rebuild.waitForExistence(timeout: 5))
        rebuild.tap()
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(showsPointCloud(in: app))
        view.tap()
        let model = app.buttons["beam.viewer.view.model"]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        XCTAssertFalse(rebuild.exists)
        model.tap()
        requireDisappearance(of: model)
        capture("Refined model after rebuild")
        exportTexturedOBJ(named: name, in: app)
    }

    @MainActor
    func testCancelRefinementRestoresCloudAndAllowsRetry() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_CANCEL_MODEL_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Cancel-Test-"), "Supply a scan copy without a cached model, large enough to cancel.")
        let app = launchOpeningSavedScan(named: name)
        let build = app.buttons["beam.viewer.build"]
        XCTAssertTrue(build.waitForExistence(timeout: 5), "Start with the original scan.")
        build.tap()
        let cancel = app.buttons["beam.progress.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        cancel.tap()
        requireDisappearance(of: cancel)
        requireViewer(in: app, scanName: name)
        let recovery = ProcessInfo.processInfo.systemUptime - cancelledAt
        print("BEAM_MODEL_CANCEL_RECOVERY_SECONDS=\(recovery)")
        if let value = ProcessInfo.processInfo.environment["BEAM_UI_TEST_MAX_CANCEL_RECOVERY_SECONDS"],
           let limit = Double(value) {
            XCTAssertLessThan(recovery, limit, "The sampled cloud should be ready without decoding the archive again.")
        }
        XCTAssertTrue(build.exists)
        XCTAssertTrue(showsPointCloud(in: app))
        app.buttons[ID.measure].tap()
        XCTAssertTrue(app.buttons[ID.firstPoint].waitForExistence(timeout: 5))
        app.buttons[ID.measure].tap()
        build.tap()
        let modelReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value IN %@", ["Refined Model", "Чистовая модель"]),
                                                    object: app.buttons[ID.viewerView])
        XCTAssertEqual(XCTWaiter.wait(for: [modelReady], timeout: 120), .completed)
        requireViewer(in: app, scanName: name)
        XCTAssertFalse(build.exists)
        XCTAssertFalse(showsPointCloud(in: app))
        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        selectSavedRepresentation(model: true, named: name, in: app)
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testPointCloudExportsFromNamedScan() throws {
        let name = try configuredScanName()
        let app = openExportFixture(named: name)
        #if targetEnvironment(simulator)
        let formats = ["PLY", "LAS"]
        #else
        let formats = ["PLY", "LAS", "LAZ"]
        #endif
        for format in formats {
            XCTContext.runActivity(named: "Export " + format) { _ in
                app.buttons[ID.export].tap()
                let cloud = menuButton(ID.exportPointCloud, titles: ["Export Point Cloud", "Экспорт облака"], in: app)
                XCTAssertTrue(cloud.waitForExistence(timeout: 5))
                cloud.tap()
                app.buttons[format].tap()
                dismissShareSheet(for: name, in: app)
                requireViewer(in: app, scanName: name)
            }
        }
        XCTContext.runActivity(named: "Export verified PLY") { _ in
            app.buttons[ID.export].tap()
            let cloud = menuButton(ID.exportPointCloud, titles: ["Export Point Cloud", "Экспорт облака"], in: app)
            XCTAssertTrue(cloud.waitForExistence(timeout: 5))
            cloud.tap()
            let verified = menuButton("beam.viewer.export.verifiedCloud",
                                      titles: ["Verified Point Cloud", "Обработанное облако"], in: app)
            XCTAssertTrue(verified.waitForExistence(timeout: 5))
            verified.tap()
            let ply = menuButton("beam.viewer.export.verifiedCloud.ply", titles: ["PLY"], in: app)
            XCTAssertTrue(ply.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["LAS"].exists)
            ply.tap()
            dismissShareSheet(for: name + "-verified", in: app)
            requireViewer(in: app, scanName: name)
        }
    }

    @MainActor
    private func dismissShareSheet(for name: String, in app: XCUIApplication) {
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 120), "The exported file did not reach the system share sheet.")
        let filename = sheet.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(filename.waitForExistence(timeout: 10), "The share sheet did not identify the selected scan.")
        let close = sheet.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Закрыть"])).firstMatch
        if close.exists {
            close.tap()
        } else {
            // iOS can present ActivityListView as a popover with an outside dismissal region.
            let outside = app.otherElements["PopoverDismissRegion"].firstMatch
            XCTAssertTrue(outside.waitForExistence(timeout: 5))
            let frame = outside.frame
            let popover = sheet.frame
            let above = popover.minY - frame.minY
            let below = frame.maxY - popover.maxY
            XCTAssertGreaterThan(max(above, below), 0)
            let y = above >= below ? above / 2 : frame.height - below / 2
            outside.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.width / 2, dy: y)).tap()
        }
        requireDisappearance(of: sheet)
    }

    // The caller supplies calibrated tap positions for an expendable copy of a reference scan.
    // Coordinates are offsets from the viewport center in units of its shorter side.
    @MainActor
    func testSameAimAfterCacheClear() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_REAIM"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Import-Test-"), "Use an imported copy with a one metre annotation.")
        let initial = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if initial.isPortrait || initial.isLandscape { XCUIDevice.shared.orientation = initial } }
        let twoPass = ProcessInfo.processInfo.environment["BEAM_UI_TEST_REAIM_HISTORY"] == "1"
        if twoPass {
            let app = XCUIApplication()
            app.launch()
            openLibrary(in: app)
            XCTAssertFalse(app.buttons[ID.scanPrefix + name].exists)
            try selectImportFixture(name, in: app)
            XCTAssertTrue(app.buttons[ID.scanPrefix + name].waitForExistence(timeout: 25))
            app.terminate()
        }
        var previousLabel: String?
        for run in 0..<(twoPass ? 4 : 2) {
            if run == 1 { try checkStorage(action: "clear") }
            let app = launchOpeningSavedScan(named: name)
            let meter = app.staticTexts["beam.viewer.measurement.1"]
            XCTAssertTrue(meter.waitForExistence(timeout: 8))
            XCTAssertEqual(try meters(in: meter.label), 1, accuracy: 0.01)
            if let previousLabel { XCTAssertEqual(app.staticTexts["beam.viewer.measurement.2"].label, previousLabel) }
            if run >= 2 {
                app.buttons[ID.viewerView].tap()
                let history = app.buttons["beam.viewer.view.captureHistory"]
                XCTAssertTrue(history.waitForExistence(timeout: 5))
                history.tap()
                let inclusion = app.buttons["beam.viewer.history.include.1"]
                XCTAssertTrue(inclusion.waitForExistence(timeout: 8))
                XCTAssertTrue((run == 2 ? ["Restore Pass", "Вернуть проход", "Восстановить проход"]
                                        : ["Exclude Pass", "Исключить проход"]).contains(inclusion.label), inclusion.label)
                inclusion.tap()
                requireDisappearance(of: inclusion)
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    app.buttons[ID.measure].isEnabled && meter.exists
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
                XCTAssertEqual(try meters(in: meter.label), 1, accuracy: 0.01)
                attachCoverageScreenshot(app.screenshot(), named: "Pass selection " + String(run))
            }
            app.buttons[ID.measure].tap()
            let screen = app.frame
            let centerY = (screen.maxY + app.navigationBars[name].frame.maxY) / 2 - screen.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            for (i, step) in [CGFloat(-75), 75].enumerated() {
                origin.withOffset(CGVector(dx: screen.width / 2 + step, dy: centerY + 50)).tap()
                XCTAssertTrue(app.buttons[i == 0 ? "beam.viewer.measure.secondPoint" : ID.firstPoint].waitForExistence(timeout: 8))
            }
            let label = app.staticTexts["beam.viewer.measurement." + String(2 + run)]
            XCTAssertTrue(label.waitForExistence(timeout: 6))
            if let previousLabel { XCTAssertEqual(label.label, previousLabel) }
            previousLabel = label.label
            attachCoverageScreenshot(app.screenshot(), named: "Repeat aim " + String(run))
            app.buttons[ID.viewerClose].tap()
            XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        }
    }

    @MainActor
    func testKnownWidthInCloudAndModel() throws {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["BEAM_UI_TEST_RULER_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-") || name.hasPrefix("Beam-Import-Test-"), "Use a synthetic ruler copy.")
        let modes = [
            ("BEAM_UI_TEST_RULER_CLOUD", "beam.viewer.view.cloud"),
            ("BEAM_UI_TEST_RULER_MODEL", "beam.viewer.view.model")
        ]
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if original.isPortrait || original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = launchOpeningSavedScan(named: name)
        for (key, identifier) in modes {
            let values = try XCTUnwrap(environment[key]).components(separatedBy: ",").compactMap(Double.init)
            XCTAssertEqual(values.count, 4)
            app.buttons[ID.viewerView].tap()
            let mode = app.buttons[identifier]
            XCTAssertTrue(mode.waitForExistence(timeout: 5))
            mode.tap()
            let resetAction = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Вернуть вид"], in: app)
            requireDisappearance(of: resetAction)
            requireViewer(in: app, scanName: name)
            XCTAssertEqual(showsPointCloud(in: app), identifier == "beam.viewer.view.cloud")
            app.buttons[ID.viewerView].tap()
            let reset = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Вернуть вид"], in: app)
            reset.tap()
            requireDisappearance(of: reset)
            app.buttons[ID.measure].tap()
            XCTAssertTrue(app.buttons[ID.firstPoint].waitForExistence(timeout: 10))

            let labels = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "beam.viewer.measurement."))
            let nextLine = app.staticTexts["beam.viewer.measurement." + String(labels.count + 1)]
            let screen = app.frame
            let viewportTop = app.navigationBars[name].frame.maxY
            let height = screen.maxY - viewportTop
            let side = min(screen.width, height)
            let center = CGPoint(x: screen.width / 2, y: viewportTop - screen.minY + height / 2)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            for (i, next) in ["beam.viewer.measure.secondPoint", ID.firstPoint].enumerated() {
                origin.withOffset(CGVector(dx: center.x + side * CGFloat(values[i * 2]),
                                           dy: center.y + side * CGFloat(values[i * 2 + 1]))).tap()
                XCTAssertTrue(app.buttons[next].waitForExistence(timeout: 8), "No surface at reference endpoint in " + key)
            }
            XCTAssertTrue(nextLine.waitForExistence(timeout: 5))
            if let expectedText = environment["BEAM_UI_TEST_RULER_EXPECTED_METERS"] {
                let expected = try XCTUnwrap(Double(expectedText))
                let tolerance = try XCTUnwrap(Double(environment["BEAM_UI_TEST_RULER_TOLERANCE_METERS"] ?? "0.02"))
                XCTAssertEqual(try meters(in: nextLine.label), expected, accuracy: tolerance, key)
            }
            let evidence = XCTAttachment(screenshot: app.screenshot())
            evidence.name = "Reference width " + key
            evidence.lifetime = .keepAlways
            add(evidence)
            app.buttons[ID.measure].tap()
            requireViewer(in: app, scanName: name)
        }
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testZoomAndRulerSurviveSwitchingFromReopenedModel() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_VIEWPOINT_PLANE"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-Plane-"), "Supply a fresh scan from make_ruler_scan.py.")
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if original.isPortrait || original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = launchOpeningSavedScan(named: name)
        let view = app.buttons[ID.viewerView]
        if showsPointCloud(in: app) { selectSavedRepresentation(model: true, named: name, in: app) }
        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(showsPointCloud(in: app))
        selectSavedRepresentation(model: true, named: name, in: app)

        let measure = app.buttons[ID.measure]
        let line = app.staticTexts["beam.viewer.measurement.1"]
        XCTAssertFalse(line.exists, "Use a fresh reference plane for this test.")
        measure.tap()
        let screen = app.frame
        let top = app.navigationBars[name].frame.maxY
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let y = (screen.maxY + top) / 2 - screen.minY
        for x in [-48.0, -16.0] {
            origin.withOffset(CGVector(dx: screen.width / 2 + x, dy: y)).tap()
        }
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        let fitted = line.frame
        let length = line.label
        app.pinch(withScale: 2, velocity: 2)
        let zoomed = line.frame
        XCTAssertGreaterThan(abs(fitted.midX - zoomed.midX), 10, "The pinch must actually move the reference marker.")

        for model in [false, true] {
            selectSavedRepresentation(model: model, named: name, in: app)
            XCTAssertTrue(app.buttons[ID.firstPoint].exists, "Measurement mode must stay active.")
            XCTAssertEqual(line.label, length)
            XCTAssertEqual(line.frame.midX, zoomed.midX, accuracy: 1, "Switching surfaces must preserve the zoom.")
            XCTAssertEqual(line.frame.midY, zoomed.midY, accuracy: 1)
        }
        view.tap()
        let reset = app.buttons[ID.resetViewpoint]
        reset.tap()
        requireDisappearance(of: reset)
        XCTAssertEqual(line.frame.midX, fitted.midX, accuracy: 1)
        XCTAssertEqual(line.frame.midY, fitted.midY, accuracy: 1)
        measure.tap()
        requireDisappearance(of: app.buttons[ID.firstPoint])
        measure.tap()
        XCTAssertTrue(app.buttons[ID.firstPoint].waitForExistence(timeout: 5))
        XCTAssertEqual(line.label, length)
    }

    private func meters(in text: String) throws -> Double {
        let label = text.replacingOccurrences(of: ",", with: ".")
        let numbers = label.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
            .compactMap(Double.init)
        let last = try XCTUnwrap(numbers.last)
        if label.contains("′") { return (try XCTUnwrap(numbers.first) * 12 + last) * 0.0254 }
        if label.contains(" mm") || label.contains(" мм") { return last / 1_000 }
        return label.contains("″") ? last * 0.0254 : last
    }

    @MainActor
    func testAreaContourOnReferencePlaneCanBeSavedAndReopened() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_AREA_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-Plane-"), "Use a fresh synthetic ruler plane.")
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = launchOpeningSavedScan(named: name)
        XCTAssertTrue(app.buttons["beam.viewer.continue"].exists)
        XCTAssertFalse(app.buttons["beam.viewer.pipes"].exists)
        let measurement = app.buttons[ID.measure]
        measurement.tap()
        let area = app.buttons["beam.viewer.measure.mode.area"]
        XCTAssertTrue(area.waitForExistence(timeout: 5))
        area.tap()

        let finish = app.buttons["beam.viewer.area.close"]
        let undo = app.buttons["beam.viewer.area.undo"]
        XCTAssertTrue(finish.exists)
        XCTAssertFalse(finish.isEnabled)
        XCTAssertFalse(undo.isEnabled)
        let hint = app.staticTexts["beam.viewer.pipe.status"].firstMatch
        let areaButtons = ["beam.viewer.measure.mode.length", "beam.viewer.measure.mode.area", "beam.viewer.area.close"]
        checkHintClearsButtons(hint, in: app, buttonIDs: areaButtons)
        let rect = app.frame
        let navigation = app.navigationBars[name]
        let vertical = (rect.maxY + navigation.frame.maxY) / 2 - rect.minY
        let base = app.coordinate(withNormalizedOffset: .zero)
        let corners = [CGVector(dx: -42, dy: -38), CGVector(dx: 42, dy: -38),
                       CGVector(dx: 42, dy: 38), CGVector(dx: -42, dy: 38)]
        func tapCorner(_ index: Int) {
            let point = corners[index]
            base.withOffset(CGVector(dx: rect.width / 2 + point.dx, dy: vertical + point.dy)).tap()
        }
        for (offset, index) in [0, 2, 1, 3].enumerated() {
            tapCorner(index)
            XCTAssertTrue(hint.label.contains(String(offset + 1)))
            XCTAssertEqual(finish.isEnabled, offset >= 2)
        }
        finish.tap()
        XCTAssertTrue(hint.label.contains("пересекаются") || hint.label == "Area Contour Must Be Simple and Flat")
        checkHintClearsButtons(hint, in: app, buttonIDs: areaButtons)
        for _ in 0..<4 { undo.tap() }
        for index in corners.indices {
            tapCorner(index)
            if index.isMultiple(of: 2) {
                base.withOffset(CGVector(dx: rect.width / 2, dy: vertical + corners[index].dy)).tap()
            }
        }
        XCTAssertTrue(finish.isEnabled)
        finish.tap()

        let label = app.staticTexts["beam.viewer.area.label.1"]
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        let initial = label.label
        XCTAssertTrue(initial.contains("м²") || initial.contains("m²") || initial.contains("ft²") ||
                      initial.contains("фут²"))
        let corner = base.withOffset(CGVector(dx: rect.width / 2 + corners[2].dx, dy: vertical + corners[2].dy))
        corner.press(forDuration: 0.12, thenDragTo: corner.withOffset(CGVector(dx: 28, dy: 12)))
        XCTAssertNotEqual(label.label, initial, "Moving a vertex must recalculate area.")
        let published = label.label
        let position = label.frame
        let middle = label.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.12, thenDragTo: middle.withOffset(CGVector(dx: -30, dy: 12)))
        XCTAssertEqual(label.label, published, "Translation on a flat surface must keep area.")
        XCTAssertEqual(label.frame.midX, position.midX - 30, accuracy: 3)
        attachCoverageScreenshot(app.screenshot(), named: "Area tool and saved contour")

        measurement.tap()
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, published)
        attachCoverageScreenshot(app.screenshot(), named: "Reopened viewer shortcuts")

        XCTAssertFalse(measurement.isSelected)
        let erase = app.buttons["beam.viewer.measure.delete"]
        XCTAssertTrue(erase.isEnabled)
        erase.tap()
        checkHintClearsButtons(hint, in: app, buttonIDs: ["beam.viewer.measure.mode.area", "beam.viewer.measure.delete"])
        label.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        requireDisappearance(of: label)
        let undoDelete = app.buttons["beam.viewer.measure.undoDelete"]
        XCTAssertTrue(undoDelete.isEnabled, "The final deletion must remain undoable.")
        undoDelete.tap()
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, published)
        XCTAssertFalse(undoDelete.isEnabled)
        label.tap()
        requireDisappearance(of: label)


    }

    private func checkHintClearsButtons(_ hint: XCUIElement, in app: XCUIApplication, buttonIDs: [String],
                                       file: StaticString = #filePath, line: UInt = #line) {
        guard hint.waitForExistence(timeout: 5) else {
            XCTFail("Expected a visible hint", file: file, line: line)
            return
        }
        let visible = buttonIDs.map { app.buttons[$0] }.filter(\.exists)
        XCTAssertFalse(visible.isEmpty, "Expected visible controls", file: file, line: line)
        let clearance = hint.frame.insetBy(dx: -2, dy: -2)
        XCTAssertGreaterThan(hint.frame.height, 0, file: file, line: line)
        for button in visible {
            XCTAssertFalse(clearance.intersects(button.frame), "Hint overlaps \(button.identifier)", file: file, line: line)
        }
    }

    @MainActor
    func testUnsavedMeasurementExit() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_PROTECTED_PLANE"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-Plane-"), "Use a synthetic plane with unsupported measurements.")
        let app = launchOpeningSavedScan(named: name)
        let measure = app.buttons[ID.measure]
        let first = app.staticTexts["beam.viewer.measurement.1"]
        XCTAssertFalse(first.exists)
        measure.tap()
        let screen = app.frame
        let top = app.navigationBars[name].frame.maxY
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for x in [-18.0, 18.0] {
            origin.withOffset(CGVector(dx: screen.width / 2 + x, dy: (screen.maxY + top) / 2 - screen.minY)).tap()
        }
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let before = first.label
        let center = CGPoint(x: screen.width / 2, y: (screen.maxY + top) / 2 - screen.minY)
        let nearEnd = origin.withOffset(CGVector(dx: center.x + 18, dy: center.y))
        nearEnd.press(forDuration: 2, thenDragTo: nearEnd.withOffset(CGVector(dx: 8, dy: -18)))
        let length = first.label
        XCTAssertNotEqual(before, length)
        measure.tap()
        let unsaved = app.staticTexts["beam.viewer.measurements.unsaved"]
        XCTAssertTrue(unsaved.waitForExistence(timeout: 3))
        let deletion = app.buttons["beam.viewer.measure.delete"]
        deletion.tap()
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        requireDisappearance(of: first)
        XCTAssertTrue(unsaved.exists)
        app.buttons["beam.viewer.measure.undoDelete"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 3))
        XCTAssertEqual(first.label, length)
        deletion.tap()
        app.buttons[ID.viewerView].tap()
        menuButton("beam.viewer.view.captureHistory", titles: ["Capture History", "История съёмки"], in: app).tap()
        let entireRecording = app.buttons["beam.viewer.history.all"]
        XCTAssertTrue(entireRecording.waitForExistence(timeout: 5))
        entireRecording.tap()
        let back = app.buttons[ID.viewerClose]
        let preview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            back.exists && ["Back to Scan", "Назад к скану"].contains(back.label)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [preview], timeout: 15), .completed)
        back.tap()
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(unsaved.waitForExistence(timeout: 5))
        XCTAssertEqual(first.label, length)
        app.buttons[ID.viewerClose].tap()
        let alert = app.alerts.firstMatch
        guard alert.waitForExistence(timeout: 3) else { return XCTFail("Unsaved edits closed silently") }
        alert.buttons["beam.measurements.retry"].firstMatch.tap()
        let stay = alert.buttons["beam.measurements.stay"].firstMatch
        XCTAssertTrue(stay.waitForExistence(timeout: 4))
        stay.tap()
        XCTAssertTrue(first.exists)
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(first.label, length)
        XCTAssertTrue(app.staticTexts["beam.viewer.measurements.unsaved"].exists)
        app.buttons["beam.viewer.continue"].tap()
        XCTAssertTrue(stay.waitForExistence(timeout: 4))
        stay.tap()
        XCTAssertTrue(first.exists)
        app.buttons[ID.viewerClose].tap()
        alert.buttons["beam.measurements.keepDraft"].firstMatch.tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
    }

    @MainActor
    func testDepthPickAndReopen() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_DEPTH_PLANE"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-Plane-"), "Use a fresh synthetic reference wall.")
        let app = launchOpeningSavedScan(named: name)
        app.buttons[ID.measure].tap()
        app.buttons[ID.viewerView].tap()
        let option = app.buttons["beam.viewer.depthPick"]
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        requireDisappearance(of: option)
        let window = app.frame
        let center = (window.maxY + app.navigationBars[name].frame.maxY) / 2
        let base = app.coordinate(withNormalizedOffset: .zero)
        let start = base.withOffset(CGVector(dx: window.width / 2 - 50, dy: center))
        start.tap()
        XCTAssertTrue(app.buttons["beam.viewer.measure.secondPoint"].waitForExistence(timeout: 10))
        app.buttons["beam.viewer.measure.secondPoint"].tap()
        let label = app.staticTexts["beam.viewer.measurement.1"]
        XCTAssertTrue(label.waitForExistence(timeout: 10))
        let initial = label.label
        start.press(forDuration: 0.14, thenDragTo: start.withOffset(CGVector(dx: -25, dy: 0)))
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in label.exists && label.label != initial }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 10), .completed)
        let final = label.label
        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, final)
    }

    @MainActor
    func testMeasurementEditReopenAndDeleteOnReferencePlane() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_RULER_PLANE"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Ruler-Test-Plane-"), "Use a fresh synthetic ruler plane.")
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if original.isPortrait || original.isLandscape { XCUIDevice.shared.orientation = original } }
        let app = launchOpeningSavedScan(named: name)
        let measure = app.buttons[ID.measure]
        let line = app.staticTexts["beam.viewer.measurement.1"]
        let other = app.staticTexts["beam.viewer.measurement.2"]
        XCTAssertFalse(line.exists, "Reference plane already has annotations.")
        measure.tap()
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let screen = app.frame
        let top = app.navigationBars[name].frame.maxY
        let center = CGPoint(x: screen.width / 2, y: (screen.maxY + top) / 2 - screen.minY)
        func coordinate(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: center.x + x, dy: center.y + y))
        }
        func addLine(at y: CGFloat) {
            coordinate(-18, y).tap()
            XCTAssertTrue(app.buttons["beam.viewer.measure.secondPoint"].waitForExistence(timeout: 5))
            coordinate(18, y).tap()
            XCTAssertTrue(app.buttons[ID.firstPoint].waitForExistence(timeout: 5))
        }
        addLine(at: 0)
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        let initial = line.label
        coordinate(18, 0).press(forDuration: 2.0, thenDragTo: coordinate(26, -18))
        XCTAssertNotEqual(line.label, initial, "Moving an endpoint must update the measured length.")
        let edited = line.label
        let midpoint = line.frame
        let handle = line.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.12, thenDragTo: handle.withOffset(CGVector(dx: -18, dy: 0)))
        XCTAssertEqual(line.label, edited, "Moving the entire line across a flat surface must preserve its length.")
        XCTAssertEqual(line.frame.midX, midpoint.midX - 18, accuracy: 3,
                       "Allow for rounding to a point in the synthetic depth grid.")
        addLine(at: -48)
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        let retained = other.label
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertEqual(line.label, edited)
        XCTAssertEqual(other.label, retained)
        measure.tap()
        let deletion = app.buttons["beam.viewer.measure.delete"]
        deletion.tap()
        line.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        requireDisappearance(of: other)
        XCTAssertEqual(line.label, retained, "Only the selected measurement should be deleted.")
    }

    private func configuredScanName() throws -> String {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_SCAN_NAME"] ?? ""
        try XCTSkipIf(name.isEmpty, "Set BEAM_UI_TEST_SCAN_NAME to the name of a saved Beam scan.")
        return name.hasSuffix(".beamscan") ? String(name.dropLast(".beamscan".count)) : name
    }

    @MainActor
    private func launchOpeningSavedScan(named scanName: String, environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launchEnvironment.merge(environment) { _, current in current }
        app.launch()
        openLibrary(in: app)
        openScan(named: scanName, in: app)
        requireViewer(in: app, scanName: scanName)
        return app
    }

    @MainActor
    private func startTripodRecording(defaultDuration: Int = 10) throws -> (app: XCUIApplication, duration: Double, start: Date) {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BEAM_UI_TEST_TRIPOD"] == "1",
                          "Set BEAM_UI_TEST_TRIPOD=1 with the LiDAR device on a tripod.")
        let duration = try XCTUnwrap(Double(environment["BEAM_UI_TEST_CAPTURE_SECONDS"] ?? String(defaultDuration)),
                                     "Capture duration must be a number of seconds.")
        XCTAssertTrue((1...120).contains(duration), "Capture duration must be 1 to 120 seconds.")
        let (app, start) = try beginLiDARRecording(environment: environment)
        return (app, duration, start)
    }

    @MainActor
    private func beginLiDARRecording(environment: [String: String]) throws -> (app: XCUIApplication, start: Date) {
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "This capture test requires a physical device with LiDAR.")

        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        for flag in ["BEAM_CAPTURE_POLICY_DIAGNOSTICS", "BEAM_TEST_PHOTO_TIMEOUT", "BEAM_TEST_LOW_DISK_ON_PHOTO",
                     "BEAM_CAPTURE_BURST_DIAGNOSTICS", "BEAM_PREVIEW_THERMAL_DIAGNOSTICS",
                     "BEAM_PREVIEW_THERMAL_APPLY", "BEAM_COVERAGE_GPU_COMPARE", "BEAM_ARKIT_CONTROL"] {
            app.launchEnvironment[flag] = environment[flag]
        }
        if let resolution = environment["BEAM_UI_TEST_CAPTURE_RESOLUTION"] {
            XCTAssertTrue(["default", "high"].contains(resolution), "Capture resolution must be default or high.")
            app.launchEnvironment["BEAM_CAPTURE_RESOLUTION_OVERRIDE"] = resolution
        }
        app.launch()
        let newScan = app.buttons[ID.newScan]
        XCTAssertTrue(newScan.waitForExistence(timeout: 15))
        newScan.tap()

        let record = app.buttons[ID.record]
        XCTAssertTrue(record.waitForExistence(timeout: 20), "Grant Beam camera access before the capture test.")
        if let name = environment["BEAM_UI_TEST_CAPTURE_VIEW"] {
            let mode = try XCTUnwrap(CaptureView(rawValue: name),
                                     "Capture view must be frame, map or mesh.")
            selectCaptureView(mode, in: app)
        }
        let start = try tapRecordWhenEnabled(record)
        XCTAssertTrue(app.buttons[ID.stop].waitForExistence(timeout: 10))
        return (app, start)
    }

    @MainActor
    @discardableResult
    private func tapRecordWhenEnabled(_ record: XCUIElement) throws -> Date {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            record.exists && record.isEnabled && record.isHittable
        }, object: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: 20)
        let button = try XCTUnwrap(result == .completed ? record : nil,
                                   "Beam must finish preparing the camera before recording can start.")
        let start = Date()
        button.tap()
        return start
    }

    @MainActor
    private func selectCaptureView(_ mode: CaptureView, in app: XCUIApplication, attachChoices: Bool = false) {
        let view = app.buttons[ID.captureView]
        XCTAssertTrue(view.waitForExistence(timeout: 10))
        // A notification banner overlaps this top-left control. Never tap a banner or dismiss it.
        let banner = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .descendants(matching: .any)["NotificationShortLookView"].firstMatch
        if banner.exists {
            guard banner.waitForNonExistence(timeout: 20) else { XCTFail("The view button is covered"); return }
        }
        view.tap()
        XCTAssertFalse(menuButton(ID.captureView + ".camera", titles: ["Camera", "Камера"], in: app).exists)
        if mode == .map {
            let diagnostics = menuButton(ID.captureView + ".diagnostics", titles: ["Diagnostics", "Диагностика"], in: app)
            XCTAssertTrue(diagnostics.waitForExistence(timeout: 5), "Saved points must be under capture diagnostics.")
            diagnostics.tap()
        }
        let option = menuButton(ID.captureView + "." + mode.rawValue, titles: mode.titles, in: app)
        XCTAssertTrue(option.waitForExistence(timeout: 5), "The capture view is unavailable: \(mode.rawValue)")
        if attachChoices {
            attachCoverageScreenshot(app.screenshot(),
                                     named: mode == .map ? "Capture diagnostics choices" : "Capture view choices")
        }
        option.tap()
        requireDisappearance(of: option)
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value IN %@", mode.titles),
                                                  object: view)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed,
                       "The capture control kept \(view.value ?? "no caption") instead of \(mode.rawValue).")
    }

    @MainActor
    private func menuButton(_ identifier: String, titles: [String], in app: XCUIApplication) -> XCUIElement {
        // iOS may expose a menu item's subtitle in the same accessibility label.
        let labels = [NSPredicate(format: "identifier == %@ OR label IN %@", identifier, titles)]
            + titles.map { NSPredicate(format: "label BEGINSWITH %@", $0 + ", ") }
        return app.buttons.matching(NSCompoundPredicate(orPredicateWithSubpredicates: labels)).firstMatch
    }

    @MainActor
    private func requireDisappearance(of element: XCUIElement, timeout: TimeInterval = 10) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: timeout), .completed)
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        let settings = menuButton("beam.home.settings", titles: ["Settings", "Настройки"], in: app)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"),
                                              object: settings)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        settings.tap()
        XCTAssertTrue(app.buttons["beam.settings.close"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func openLibrary(in app: XCUIApplication) {
        let library = app.buttons[ID.library]
        XCTAssertTrue(library.waitForExistence(timeout: 15))
        library.tap()
        XCTAssertTrue(app.buttons[ID.libraryClose].waitForExistence(timeout: 15))
    }

    @MainActor
    private func openScan(named scanName: String, in app: XCUIApplication) {
        scanRow(named: scanName, in: app).tap()
    }

    @MainActor
    private func scanRow(named scanName: String, in app: XCUIApplication) -> XCUIElement {
        revealLibraryRow(app.buttons[ID.scanPrefix + scanName], named: scanName, in: app)
    }

    @MainActor
    private func revealLibraryRow(_ scan: XCUIElement, named scanName: String, in app: XCUIApplication,
                                  bottomInset: CGFloat = 12) -> XCUIElement {
        let list = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        guard list.exists else {
            XCTFail("The scan library list is missing")
            return scan
        }
        let bar = app.navigationBars.firstMatch
        let viewport = list.frame.intersection(app.frame)
        let top = max(viewport.minY, bar.exists ? bar.frame.maxY : viewport.minY) + 6
        let editToolbarButton = app.buttons["beam.library.selection.move"]
        let toolbarTop = bottomInset > 12 && editToolbarButton.exists ? editToolbarButton.frame.minY : viewport.maxY
        let bottom = min(viewport.maxY - bottomInset, toolbarTop - 12)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func dragPoint(_ fraction: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: viewport.midX - app.frame.minX,
                                       dy: top + (bottom - top) * fraction - app.frame.minY))
        }
        let upper = dragPoint(0.22), lower = dragPoint(0.78)
        for _ in 0..<40 {
            // A SwiftUI List can expose a hittable row underneath the pinned navigation bar.
            let rect = scan.exists ? scan.frame : .null
            if !rect.isNull, rect.midY >= top, rect.midY <= bottom, scan.isHittable { return scan }
            let moveDown = !rect.isNull && !rect.isEmpty && rect.midY < top
            let from = moveDown ? upper : lower, to = moveDown ? lower : upper
            from.press(forDuration: 0.08, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTFail("The library does not show the specified scan: \(scanName)")
        return scan
    }

    @discardableResult
    @MainActor
    private func requireViewer(in app: XCUIApplication, scanName: String? = nil) -> String {
        XCTAssertTrue(app.buttons[ID.viewerClose].waitForExistence(timeout: 30))
        let navigationBar = scanName.map { app.navigationBars[$0] } ?? app.navigationBars.firstMatch
        XCTAssertTrue(navigationBar.waitForExistence(timeout: 15))
        let measures = app.buttons[ID.measure]
        let exports = app.buttons[ID.export]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            measures.exists && measures.isEnabled && exports.exists && exports.isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 120), .completed)
        let loadErrors = ["Could Not Display Native Scan", "Не удалось отобразить скан Beam",
                          "No Points in Capture Block", "В этом блоке нет точек",
                          "Could Not Read Capture Block", "Не удалось прочитать блок записи"]
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label IN %@", loadErrors)).firstMatch.exists,
                       "The viewer reported that the saved scan did not load.")
        if let scanName { return scanName }
        let title = navigationBar.staticTexts.firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        return title.label
    }

    @MainActor
    func testCancellingLibraryImportKeepsList() throws {
        let name = try configuredScanName()
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)
        let scan = app.buttons[ID.scanPrefix + name]
        XCTAssertTrue(scan.waitForExistence(timeout: 10))
        app.buttons["beam.library.import"].tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Отмена", "Отменить"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        requireDisappearance(of: cancel)
        XCTAssertTrue(app.buttons[ID.libraryClose].waitForExistence(timeout: 5),
                      "Cancelling the Files picker must return to the scan library.")
        XCTAssertTrue(scan.isHittable)
    }

    @MainActor
    func testDismissingLibraryShareKeepsSelectedScanAvailable() throws {
        let name = try configuredScanName()
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)
        let actions = app.buttons["beam.library.actions." + name]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        actions.tap()
        let share = app.buttons.matching(NSPredicate(format: "label IN %@", ["Share", "Поделиться"])).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        dismissShareSheet(for: name, in: app)
        XCTAssertTrue(app.buttons[ID.libraryClose].waitForExistence(timeout: 5),
                      "Dismissing the share sheet must return to the scan library.")
        let scan = app.buttons[ID.scanPrefix + name]
        XCTAssertTrue(scan.isHittable)
        scan.tap()
        requireViewer(in: app, scanName: name)
    }

    @MainActor
    func testImportStagedReferencePackages() throws {
        let env = ProcessInfo.processInfo.environment
        let pipe = env["BEAM_UI_TEST_SECTION_SCAN"] ?? ""
        let plane = env["BEAM_UI_TEST_VIEWPOINT_PLANE"] ?? ""
        try XCTSkipUnless(pipe.hasPrefix("Beam-Pipe-Quality-") && plane.hasPrefix("Beam-Ruler-Test-Plane-"),
                          "Use synthetic copies in Files.")
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)
        for name in [pipe, plane] {
            let scan = app.buttons[ID.scanPrefix + name]
            if !scan.exists { try selectImportFixture(name, in: app) }
            XCTAssertTrue(scan.waitForExistence(timeout: 25))
        }
    }

    @MainActor
    func testImportFromFilesPreservesOneMeterMeasurement() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_IMPORT_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Import-Test-"), "Supply a synthetic Beam-Import-Test- archive in Documents.")
        let app = XCUIApplication()
        app.launchEnvironment["BEAM_SCAN_TELEMETRY"] = "1"
        app.launch()
        openLibrary(in: app)
        let scan = app.buttons["beam.library.scan." + name]
        XCTAssertFalse(scan.exists, "The fixture must start outside the library.")
        try selectImportFixture(name, in: app)
        XCTAssertTrue(scan.waitForExistence(timeout: 25))
        try selectImportFixture(name, in: app)
        let duplicate = app.buttons["beam.library.scan." + name + " 2"]
        XCTAssertTrue(duplicate.waitForExistence(timeout: 25))
        duplicate.tap()
        requireViewer(in: app, scanName: name + " 2")
        let copy = app.staticTexts["beam.viewer.measurement.1"]
        XCTAssertTrue(copy.waitForExistence(timeout: 8))
        XCTAssertEqual(try meters(in: copy.label), 1, accuracy: 0.01)
        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        try verifyImportedLine(named: name, in: app)
    }

    @MainActor
    private func selectImportFixture(_ name: String, in app: XCUIApplication) throws {
        app.buttons["beam.library.import"].tap()

        func pickerElement(_ labels: [String]) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        }
        func folder(_ name: String) -> XCUIElement {
            app.collectionViews["File View"].cells
                .matching(NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", name, name + ","))
                .firstMatch
        }
        func enter(_ item: XCUIElement) {
            item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }

        let fixture = app.collectionViews["File View"].cells
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name))
            .firstMatch
        let local = pickerElement(["On My iPhone", "На iPhone", "На iPhone"])
        let browse = app.buttons.matching(NSPredicate(format: "label IN %@", ["Browse", "Обзор"])).firstMatch
        let beam = folder("Beam")
        if !fixture.waitForExistence(timeout: 3) {
            if !beam.exists && !local.exists && browse.exists { browse.tap() }
            if !beam.exists && local.waitForExistence(timeout: 4) { local.tap() }
            if beam.waitForExistence(timeout: 5) { enter(beam) }
        }
        if !fixture.waitForExistence(timeout: 3) {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 4))
            search.tap()
            search.typeText(name)
        }
        XCTAssertTrue(fixture.waitForExistence(timeout: 8), app.debugDescription)
        let pickerEvidence = XCTAttachment(screenshot: app.screenshot())
        pickerEvidence.name = "Files picker shows typed archive " + name
        pickerEvidence.lifetime = .keepAlways
        add(pickerEvidence)
        enter(fixture)
        let open = app.buttons["DOCPicker.actionButton"]
        if open.waitForExistence(timeout: 2) && open.isEnabled && open.isHittable { open.tap() }

    }

    @MainActor
    private func verifyImportedLine(named name: String, in app: XCUIApplication) throws {
        let scan = app.buttons["beam.library.scan." + name]
        XCTAssertTrue(scan.waitForExistence(timeout: 25), "The system picker did not import the folder.")
        scan.tap()
        requireViewer(in: app, scanName: name)
        let line = app.staticTexts["beam.viewer.measurement.1"]
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "Imported scan " + name
        evidence.lifetime = .keepAlways
        add(evidence)
        XCTAssertTrue(line.waitForExistence(timeout: 6), "The imported scan opened without its saved measurement.")
        XCTAssertTrue(["1.00 m", "1,00 м", "1.00 м", "1,00 m", "3′ 3.4″", "3′ 3,4″"].contains(line.label), line.label)
        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_IMPORT_PIPE"] == "1" {
            app.buttons["beam.viewer.view"].tap()
            let pipes = app.buttons.matching(NSPredicate(format: "label IN %@", ["Pipes", "Трубы"])).firstMatch
            XCTAssertTrue(pipes.waitForExistence(timeout: 5))
            pipes.tap()
            let edit = app.buttons.matching(NSPredicate(format: "label IN %@",
                                                       ["Edit Pipe Network", "Редактировать сеть труб"])).firstMatch
            XCTAssertTrue(edit.waitForExistence(timeout: 5), "The imported pipe network was not available.")
            edit.tap()
            let pipe = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@",
                                                                           "Pipe 1", "Труба 1")).firstMatch
            XCTAssertTrue(pipe.waitForExistence(timeout: 5), "The imported pipe network did not contain its segment.")
            let pipeEvidence = XCTAttachment(screenshot: app.screenshot())
            pipeEvidence.name = "Imported pipe network " + name
            pipeEvidence.lifetime = .keepAlways
            add(pipeEvidence)
            app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Отмена"])).firstMatch.tap()
        }
        app.buttons["beam.viewer.close"].tap()
    }

    @MainActor
    func testLibraryMovesThreeScansIntoNewFolderAndRestoresMembership() throws {
        let suffix = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_FOLDER_FIXTURE"] ?? ""
        try XCTSkipUnless(suffix.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil,
                          "Use three disposable Beam-Library-Folder fixtures.")
        continueAfterFailure = false
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let names = ["A", "B", "C"].map { "Beam-Library-Folder-" + suffix + "-" + $0 }
        let folderName = "Project " + suffix
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)

        func item(_ identifier: String) -> XCUIElement {
            app.descendants(matching: .any)[identifier].firstMatch
        }
        func tap(_ identifier: String) {
            let target = item(identifier)
            XCTAssertTrue(target.waitForExistence(timeout: 8), identifier)
            target.tap()
        }
        func chooseScans(_ selected: [String]) {
            tap("beam.library.select")
            for (index, name) in selected.enumerated() {
                let row = item("beam.library.selection.row." + name)
                revealLibraryRow(row, named: name, in: app, bottomInset: 56).tap()
                let count = index + 1
                let title = app.navigationBars.matching(NSPredicate(format: "identifier IN %@ OR label IN %@",
                    ["Selected scans: \(count)", "Выбрано: \(count)"], ["Selected scans: \(count)", "Выбрано: \(count)"])).firstMatch
                XCTAssertTrue(title.waitForExistence(timeout: 5), name)
            }
            XCTAssertTrue(item("beam.library.selection.move").isEnabled)
        }

        chooseScans(names)
        tap("beam.library.selection.move")
        tap("beam.library.destination.new")
        let field = app.textFields["beam.library.folder.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText(folderName)
        tap("beam.library.folder.save")
        let moveButton = app.buttons["beam.library.move.confirm"]
        XCTAssertTrue(moveButton.waitForExistence(timeout: 8))
        XCTAssertTrue(moveButton.isEnabled)
        attachCoverageScreenshot(app.screenshot(), named: "Choose scan folder")
        moveButton.tap()
        let folderID = "beam.library.folder." + folderName
        XCTAssertTrue(item(folderID).waitForExistence(timeout: 8))
        for name in names { XCTAssertFalse(app.buttons[ID.scanPrefix + name].exists) }

        app.terminate()
        app.launch()
        openLibrary(in: app)
        tap(folderID)
        for name in names { XCTAssertTrue(app.buttons[ID.scanPrefix + name].waitForExistence(timeout: 8), name) }
        attachCoverageScreenshot(app.screenshot(), named: "Three scans in one folder")

        chooseScans([names[0]])
        tap("beam.library.selection.move")
        tap("beam.library.destination.unfiled")
        tap("beam.library.move.confirm")
        requireDisappearance(of: app.buttons[ID.scanPrefix + names[0]])
        XCTAssertTrue(app.buttons[ID.scanPrefix + names[1]].exists)
        let back = app.navigationBars.firstMatch.buttons.matching(NSPredicate(format: "label IN %@",
            ["Scan Library", "Библиотека сканов", "Библиотека", "Back", "Назад"])).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.buttons[ID.scanPrefix + names[0]].waitForExistence(timeout: 8))
        XCTAssertTrue(item(folderID).exists)
        tap(folderID)
        openScan(named: names[1], in: app)
        requireViewer(in: app, scanName: names[1])

        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_FOLDER_CLEANUP"] == "1" {
            app.buttons[ID.viewerClose].tap()
            openLibrary(in: app)
            let folder = item(folderID)
            XCTAssertTrue(folder.waitForExistence(timeout: 8))
            folder.press(forDuration: 1)
            let removeFolder = app.buttons.matching(NSPredicate(format: "label IN %@",
                ["Remove Folder", "Удалить папку"])).firstMatch
            XCTAssertTrue(removeFolder.waitForExistence(timeout: 8))
            removeFolder.tap()
            tap("beam.library.folder.remove.confirm")
            requireDisappearance(of: folder)
            for name in names { XCTAssertTrue(app.buttons[ID.scanPrefix + name].waitForExistence(timeout: 8), name) }
            chooseScans(names)
            tap("beam.library.selection.delete")
            tap("beam.library.delete.confirm")
            for name in names { requireDisappearance(of: app.buttons[ID.scanPrefix + name]) }
        }
    }

    @MainActor
    func testLibraryDeletesOnlySelectedFixtures() throws {
        let suffix = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_BATCH"] ?? ""
        try XCTSkipUnless(suffix.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil,
                          "Use three disposable Beam-Library-Batch fixtures.")
        let prefix = "Beam-Library-Batch-" + suffix
        let names = ["A", "B", "C"].map { prefix + "-" + $0 }
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = XCUIApplication()
        app.launch()
        openLibrary(in: app)

        let select = app.buttons["beam.library.select"]
        let cancelMode = app.buttons["beam.library.selection.cancel"]
        let delete = app.buttons["beam.library.selection.delete"]
        let selectedCount = app.navigationBars.matching(NSPredicate(format: "identifier IN %@ OR label IN %@",
            ["Selected scans: 2", "Выбрано: 2"], ["Selected scans: 2", "Выбрано: 2"])).firstMatch
        func row(_ name: String) -> XCUIElement {
            app.descendants(matching: .any)["beam.library.selection.row." + name].firstMatch
        }
        func choosePair() {
            XCTAssertTrue(select.waitForExistence(timeout: 5))
            select.tap()
            XCTAssertTrue(delete.exists)
            XCTAssertFalse(delete.isEnabled)
            for name in names.prefix(2) {
                XCTAssertTrue(row(name).waitForExistence(timeout: 5))
                row(name).tap()
            }
            attachCoverageScreenshot(app.screenshot(), named: "Selection after two row taps")
            XCTAssertTrue(delete.isEnabled)
            XCTAssertTrue(selectedCount.waitForExistence(timeout: 5), app.navigationBars.debugDescription)
        }

        choosePair()
        attachCoverageScreenshot(app.screenshot(), named: "Two selected scans in the library")
        delete.tap()
        let cancel = app.alerts.firstMatch.buttons["beam.library.delete.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(delete.isEnabled)
        XCTAssertTrue(row(names[0]).exists && row(names[1]).exists)
        cancelMode.tap()
        XCTAssertTrue(app.buttons[ID.scanPrefix + names[0]].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons[ID.scanPrefix + names[1]].exists)

        choosePair()
        delete.tap()
        let confirm = app.alerts.firstMatch.buttons["beam.library.delete.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let survivor = app.buttons[ID.scanPrefix + names[2]]
        XCTAssertTrue(survivor.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons[ID.scanPrefix + names[0]].exists)
        XCTAssertFalse(app.buttons[ID.scanPrefix + names[1]].exists)
        survivor.tap()
        requireViewer(in: app, scanName: names[2])
    }

    @MainActor
    func testLibraryRenameDeleteAndCollisionPreserveAdjacentScan() throws {
        let suffix = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_FIXTURE"] ?? ""
        try XCTSkipUnless(suffix.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil,
                          "Supply the unique eight-character suffix shared by two disposable Beam-Library-Test fixtures.")
        let prefix = "Beam-Library-Test-" + suffix
        let first = prefix + "-A"
        let neighbor = prefix + "-B"
        let renamed = prefix + "-R"
        let app = XCUIApplication()
        app.launch()

        func row(_ name: String) -> XCUIElement { app.buttons[ID.scanPrefix + name] }
        func action(_ id: String, _ titles: [String]) -> XCUIElement {
            menuButton(id, titles: titles, in: app)
        }
        func requireRows(_ names: [String], after operation: String) {
            XCTAssertTrue(app.buttons[ID.libraryClose].waitForExistence(timeout: 5),
                          "The scan library closed after " + operation)
            for name in names {
                XCTAssertTrue(row(name).waitForExistence(timeout: 10), "Missing scan after \(operation): \(name)")
                XCTAssertTrue(row(name).isHittable, "The scan row is unavailable after \(operation): \(name)")
            }
        }
        func chooseAction(for name: String, titles: [String]) {
            let actions = action("beam.library.actions." + name, ["Actions for " + name, "Действия со сканом " + name])
            XCTAssertTrue(actions.waitForExistence(timeout: 10))
            actions.tap()
            let item = app.buttons.matching(NSPredicate(format: "label IN %@", titles)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.tap()
        }
        func showRename(for name: String, replacement: String) {
            chooseAction(for: name, titles: ["Rename", "Переименовать"])
            let namedField = app.textFields["beam.library.rename.name"]
            let field = namedField.exists ? namedField : app.alerts.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            let prefilled = field.value as? String
            XCTAssertEqual(prefilled, name)
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count) + replacement)
            XCTAssertEqual(field.value as? String, replacement)
        }
        func pressCancel(_ id: String = "beam.library.rename.cancel") {
            let cancel = action(id, ["Cancel", "Отмена"])
            XCTAssertTrue(cancel.waitForExistence(timeout: 5))
            cancel.tap()
        }
        func pressRenameSave() {
            let save = action("beam.library.rename.save", ["Save", "Сохранить"])
            XCTAssertTrue(save.waitForExistence(timeout: 5))
            save.tap()
        }
        func showDeletion(of name: String) {
            chooseAction(for: name, titles: ["Delete", "Удалить"])
            let title = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Delete Scan?", "Удалить скан?"])).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts[name + ".beamscan"].exists, "Delete confirmation must name the disposable scan.")
        }

        openLibrary(in: app)
        requireRows([first, neighbor], after: "opening")
        let metadata = try XCTUnwrap(row(first).value as? String)
        XCTAssertFalse(metadata.isEmpty, "A library row must include the capture date and the recorded size.")
        if let expectedYear = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_CAPTURE_YEAR"] {
            XCTAssertTrue(metadata.contains(expectedYear), metadata)
        }
        if let expectedSize = ProcessInfo.processInfo.environment["BEAM_UI_TEST_LIBRARY_CAPTURE_SIZE"] {
            XCTAssertTrue(metadata.contains(expectedSize), metadata)
        }
        XCTAssertFalse(row(renamed).exists, "The rename target must be unused.")

        showRename(for: first, replacement: renamed)
        pressCancel()
        requireRows([first, neighbor], after: "cancelling rename")
        XCTAssertFalse(row(renamed).exists)

        showRename(for: first, replacement: neighbor)
        pressRenameSave()
        let collision = app.staticTexts["beam.library.rename.error"]
        XCTAssertTrue(collision.waitForExistence(timeout: 8), "Renaming to an existing name must show an error.")
        XCTAssertEqual(app.textFields["beam.library.rename.name"].value as? String, neighbor,
                       "The entered name must stay editable after a collision.")
        pressCancel()
        requireRows([first, neighbor], after: "rejecting the duplicate name")
        XCTAssertFalse(row(renamed).exists)

        showRename(for: first, replacement: renamed)
        pressRenameSave()
        requireRows([renamed, neighbor], after: "saving the rename")
        XCTAssertFalse(row(first).exists)

        app.terminate()
        app.launch()
        openLibrary(in: app)
        requireRows([renamed, neighbor], after: "relaunching with the renamed scan")
        XCTAssertEqual(row(renamed).value as? String, metadata, "Renaming must preserve the capture date and size.")
        XCTAssertFalse(row(first).exists)

        showDeletion(of: renamed)
        pressCancel("beam.library.delete.cancel")
        requireRows([renamed, neighbor], after: "cancelling delete")

        showDeletion(of: renamed)
        let delete = action("beam.library.delete.confirm", ["Delete", "Удалить"])
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        requireDisappearance(of: row(renamed))
        requireRows([neighbor], after: "deleting the renamed scan")

        app.terminate()
        app.launch()
        openLibrary(in: app)
        requireRows([neighbor], after: "relaunching after delete")
        XCTAssertFalse(row(first).exists)
        XCTAssertFalse(row(renamed).exists)
        row(neighbor).tap()
        requireViewer(in: app, scanName: neighbor)
        app.buttons[ID.viewerClose].tap()
    }

    @MainActor
    func testCompactColorCaptureReopensAndExportsTexturedOBJ() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BEAM_UI_TEST_COMPACT_COLOR"] == "1" &&
                          environment["BEAM_UI_TEST_TRIPOD"] == "1",
                          "Opt in to recording a compact-color scan on a tripod.")
        try XCTSkipUnless(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                          "Compact-color capture requires a physical LiDAR device.")

        let settingsApp = XCUIApplication()
        settingsApp.launch()
        let wasEnabled = setCompactColor(true, in: settingsApp)

        // Exercise the persisted setting by starting the recording in a new process.
        let (app, duration, _) = try startTripodRecording(defaultDuration: 10)
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        let savedName = await stopAndOpenTripodRecording(in: app)
        print("BEAM_COMPACT_ARCHIVE=" + savedName)

        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: savedName, in: app)
        requireViewer(in: app, scanName: savedName)
        exportTexturedOBJ(named: savedName, in: app)
        app.buttons[ID.viewerClose].tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        if !wasEnabled { _ = setCompactColor(false, in: app) }
    }

    @MainActor
    private func setCompactColor(_ enabled: Bool, in app: XCUIApplication) -> Bool {
        let settings = menuButton("beam.home.settings", titles: ["Settings", "Настройки"], in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let control = app.switches["beam.settings.compactColor"]
        XCTAssertTrue(control.waitForExistence(timeout: 10))
        let current = control.value as? String
        XCTAssertTrue(current == "0" || current == "1")
        let wasEnabled = current == "1"
        if wasEnabled != enabled {
            // A multiline SwiftUI switch may expose the entire row as a container.
            let nativeSwitch = control.switches.firstMatch
            (nativeSwitch.exists ? nativeSwitch : control).tap()
            let value = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", enabled ? "1" : "0"),
                                                  object: control)
            XCTAssertEqual(XCTWaiter.wait(for: [value], timeout: 5), .completed)
        }
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Закрыть"])).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(app.buttons[ID.newScan].waitForExistence(timeout: 10))
        return wasEnabled
    }

    @MainActor
    private func stopAndOpenTripodRecording(in app: XCUIApplication) async -> String {
        app.buttons[ID.stop].tap()
        let close = app.buttons[ID.viewerClose]
        let open = app.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Open Scan", "Открыть скан"])).firstMatch
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in close.exists || open.exists }, object: nil)
        let outcome = await XCTWaiter.fulfillment(of: [saved], timeout: 60)
        XCTAssertEqual(outcome, .completed, "The recording did not offer to open a saved scan.")
        if open.exists { open.tap() }
        return requireViewer(in: app)
    }

    @MainActor
    func testPipeSectionMovesAndRecalculates() throws {
        let env = ProcessInfo.processInfo.environment
        let name = env["BEAM_UI_TEST_SECTION_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Pipe-Quality-"), "Use a fresh two-pipe scan.")
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = launchOpeningSavedScan(named: name)
        let frame = app.frame
        let top = app.navigationBars[name].frame.maxY
        let unit = min(frame.width, frame.maxY - top)
        func location(_ key: String) throws -> XCUICoordinate {
            let values = try XCTUnwrap(env[key]).split(separator: ",").compactMap { Double($0) }
            XCTAssertEqual(values.count, 2)
            return app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: frame.width / 2 + values[0] * unit,
                         dy: (frame.maxY + top) / 2 - frame.minY + values[1] * unit))
        }
        let first = try location("BEAM_UI_TEST_PIPE_POINT")
        let neighbor = try location("BEAM_UI_TEST_PIPE_NEIGHBOR")
        app.buttons[ID.measure].tap()
        let mode = app.buttons["beam.viewer.measure.mode.circumference"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
        first.tap()
        let label = app.staticTexts["beam.viewer.section.label.1"]
        XCTAssertTrue(label.waitForExistence(timeout: 35), "Expected a measured cross-section on the first pipe.")
        let firstLabel = label.label
        let firstPart = try XCTUnwrap(firstLabel.split(separator: "·").first)
        XCTAssertEqual(try meters(in: String(firstPart).trimmingCharacters(in: .whitespaces)), 0.110, accuracy: 0.004)
        func details() {
            app.buttons[ID.viewerView].tap()
            let entries = app.buttons["beam.sections"]
            XCTAssertTrue(entries.waitForExistence(timeout: 5))
            entries.tap()
            let section = app.buttons["beam.section.edit.1"]
            XCTAssertTrue(section.waitForExistence(timeout: 5))
            section.tap()
            XCTAssertTrue(app.buttons["beam.section.save"].waitForExistence(timeout: 5))
        }
        details()
        let metal = app.textFields["beam.section.metal"], dn = app.textFields["beam.section.dn"]
        metal.tap()
        metal.typeText("89")
        dn.tap()
        dn.typeText("80")
        app.buttons["beam.section.save"].tap()
        requireDisappearance(of: app.buttons["beam.section.save"])
        XCTAssertEqual(label.label, firstLabel)
        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        app.buttons[ID.measure].tap()
        mode.tap()
        details()
        XCTAssertEqual(metal.value as? String, "89")
        XCTAssertEqual(dn.value as? String, "80")
        app.buttons["beam.section.save"].tap()
        requireDisappearance(of: app.buttons["beam.section.save"])
        XCTAssertEqual(label.label, firstLabel)
        let handle = label.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.12, thenDragTo: neighbor)
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in label.exists && label.label != firstLabel },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 35), .completed)
        let second = label.label
        let secondPart = try XCTUnwrap(second.split(separator: "·").first)
        XCTAssertEqual(try meters(in: String(secondPart).trimmingCharacters(in: .whitespaces)), 0.085, accuracy: 0.004)
        XCTAssertFalse(app.staticTexts["beam.viewer.section.label.2"].exists)
        attachCoverageScreenshot(app.screenshot(), named: "Ring refitted to the neighboring pipe")

        app.buttons[ID.viewerClose].tap()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, second)
        details()
        XCTAssertNotEqual(metal.value as? String, "89")
        XCTAssertNotEqual(dn.value as? String, "80")
        app.buttons["beam.section.save"].tap()
        requireDisappearance(of: app.buttons["beam.section.save"])
        app.buttons[ID.measure].tap()
        mode.tap()
        app.buttons["beam.viewer.measure.delete"].tap()
        label.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        requireDisappearance(of: label)
    }

    @MainActor
    func testPreviewAndSaveStraightenedRun() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_STRAIGHT_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Straight-"), "Use a disposable network with a sagging run.")
        continueAfterFailure = false
        let app = launchOpeningSavedScan(named: name)
        try XCTSkipUnless(app.buttons["beam.viewer.pipes"].exists, "Pipe tools are temporarily hidden.")
        let pipes = menuButton("beam.viewer.pipes", titles: ["Pipes", "Трубы"], in: app)
        let network = menuButton("beam.viewer.pipes.network",
                                 titles: ["Edit Pipe Network", "Редактировать сеть труб"], in: app)
        let straighten = menuButton("beam.pipes.straighten", titles: ["Straighten run", "Выпрямить прогон"], in: app)
        let apply = app.buttons["beam.pipes.straighten.apply"]
        let first = app.buttons["beam.pipes.straighten.pipe.1"]
        let second = app.buttons["beam.pipes.straighten.pipe.2"]
        let neighbor = app.buttons["beam.pipes.straighten.pipe.3"]

        func openEditor() {
            XCTAssertTrue(pipes.waitForExistence(timeout: 5))
            pipes.tap()
            XCTAssertTrue(network.waitForExistence(timeout: 5))
            network.tap()
            XCTAssertTrue(straighten.waitForExistence(timeout: 5))
            straighten.tap()
            XCTAssertTrue(first.waitForExistence(timeout: 5))
        }

        openEditor()
        XCTAssertFalse(apply.isEnabled)
        first.tap()
        neighbor.tap()
        XCTAssertFalse(apply.isEnabled, "The adjacent parallel pipe must not be straightened with the run.")
        neighbor.tap()
        second.tap()
        XCTAssertTrue(apply.isEnabled)
        let shift = app.descendants(matching: .any)["beam.pipes.straighten.shift"].firstMatch
        XCTAssertTrue(shift.waitForExistence(timeout: 5))
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.name = "Straightening preview"
        preview.lifetime = .keepAlways
        add(preview)
        apply.tap()
        let save = menuButton("beam.pipes.save", titles: ["Save", "Сохранить"], in: app)
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(pipes.waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        openEditor()
        first.tap()
        second.tap()
        XCTAssertTrue(shift.waitForExistence(timeout: 5), "The saved run still has a coherent common axis.")
        XCTAssertFalse(apply.isEnabled, "A saved straight run needs no further adjustment.")
    }

    @MainActor
    func testSavedPipeTopologyAppearsInScanViewer() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_TOPOLOGY_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Topology-"), "Use a disposable scan with stored fitting suggestions.")
        let app = launchOpeningSavedScan(named: name)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Open pipe ends and suggested fitting"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testPipeAndEquipmentDeletionCanBeUndone() throws {
        let name = try configuredScanName()
        try XCTSkipUnless(name.hasPrefix("Beam-Tool-Delete-"), "Use the disposable plane with two axes and one equipment box.")
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = launchOpeningSavedScan(named: name)
        try XCTSkipUnless(app.buttons["beam.viewer.pipes"].exists, "Pipe tools are temporarily hidden.")
        let pipes = app.buttons["beam.viewer.pipes"]
        let remove = app.buttons["beam.viewer.pipes.remove"]
        let undo = app.buttons["beam.viewer.pipes.undo"]
        let finish = app.buttons["beam.viewer.pipes.finish"]
        let selectBox = app.buttons["beam.viewer.equipment.select"]

        func enterRemoval() {
            pipes.tap()
            XCTAssertTrue(selectBox.waitForExistence(timeout: 5))
            remove.tap()
            XCTAssertTrue(undo.waitForExistence(timeout: 5))
            XCTAssertFalse(undo.isEnabled)
        }
        let frame = app.frame
        // The fixture spans 2.56 m in width. These taps target the left axis and the right box.
        let pipe = app.coordinate(withNormalizedOffset: CGVector(dx: 0.344, dy: 0.50))
        let box = app.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.539))
        XCTAssertGreaterThan(frame.height, frame.width)
        enterRemoval()
        pipe.tap()
        XCTAssertTrue(undo.isEnabled, "Tapping the axis should register one deletion.")
        box.tap()
        undo.tap()
        XCTAssertTrue(undo.isEnabled, "Undoing the box must leave the pipe deletion on the stack.")
        undo.tap()
        XCTAssertFalse(undo.isEnabled)
        attachCoverageScreenshot(app.screenshot(), named: "Pipe and equipment restored by Undo")
        finish.tap()

        enterRemoval()
        pipe.tap()
        box.tap()
        attachCoverageScreenshot(app.screenshot(), named: "Selected pipe and box removed")
        finish.tap()
        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        pipes.tap()
        XCTAssertTrue(app.buttons["beam.viewer.pipes.detected"].waitForExistence(timeout: 5),
                      "The second pipe must survive.")
        XCTAssertFalse(selectBox.exists, "The deleted box must stay removed after relaunch.")
    }

    @MainActor
    func testUnmatchedContinuationStaysInAutomaticPreview() async throws {
        let name = try configuredScanName()
        try XCTSkipUnless(name.hasPrefix("261121-02"), "Use the archived scan while pointing at a different scene.")
        let app = launchOpeningSavedScan(named: name)
        app.buttons["beam.viewer.continue"].tap()
        let record = app.buttons[ID.record]
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        let unexpected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.buttons["beam.capture.alignManually"].exists || app.buttons["beam.capture.landmark"].exists
                || !record.exists || record.isEnabled
        }, object: nil)
        unexpected.isInverted = true
        let outcome = await XCTWaiter.fulfillment(of: [unexpected], timeout: 20)
        XCTAssertEqual(outcome, .completed, "An unmatched view must wait in the automatic preview.")
    }

    @MainActor
    func testSavedEquipmentAppearsInScanViewer() throws {
        let name = ProcessInfo.processInfo.environment["BEAM_UI_TEST_EQUIPMENT_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Equipment-"), "Use a disposable scan with measured equipment.")
        let app = launchOpeningSavedScan(named: name)
        try XCTSkipUnless(app.buttons["beam.viewer.pipes"].exists, "Pipe tools are temporarily hidden.")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Beam equipment and pipe connections"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let pipes = menuButton("beam.viewer.pipes", titles: ["Pipes", "Трубы"], in: app)
        let choose = menuButton("beam.viewer.equipment.select",
                                titles: ["Select Detected Equipment", "Выбрать найденный корпус"], in: app)
        let confirm = menuButton("beam.viewer.equipment.confirm",
                                 titles: ["Confirm Equipment", "Подтвердить корпус"], in: app)
        continueAfterFailure = false
        XCTAssertTrue(pipes.waitForExistence(timeout: 5))
        pipes.tap()
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.575)).tap()
        pipes.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        app.terminate()

        let reopened = launchOpeningSavedScan(named: name)
        let reopenedPipes = menuButton("beam.viewer.pipes", titles: ["Pipes", "Трубы"], in: reopened)
        let network = menuButton("beam.viewer.pipes.network",
                                 titles: ["Edit Pipe Network", "Редактировать сеть труб"], in: reopened)
        XCTAssertTrue(reopenedPipes.waitForExistence(timeout: 5))
        reopenedPipes.tap()
        XCTAssertTrue(network.waitForExistence(timeout: 5))
        network.tap()
        let equipment = reopened.staticTexts.matching(NSPredicate(format: "label IN %@",
            ["Confirmed equipment", "Подтверждённое оборудование"])).firstMatch
        XCTAssertTrue(equipment.waitForExistence(timeout: 5))
        let export = reopened.buttons["beam.pipes.export"]
        XCTAssertTrue(export.isHittable)
        export.tap()
        let sheet = reopened.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        let filename = sheet.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Beam-Pipes")).firstMatch
        XCTAssertTrue(filename.waitForExistence(timeout: 5))
    }

    @MainActor
    func testReviewRecordedPipeWithoutAutoAddingItToNetwork() throws {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["BEAM_UI_TEST_PIPE_SCAN"] ?? ""
        let additionalAxes = environment["BEAM_UI_TEST_PIPE_MULTIPLE"] == "1"
        try XCTSkipUnless(name.hasPrefix("Beam-Live-Pipes-"), "Use a disposable fixture with pipe observations.")
        continueAfterFailure = false
        let app = launchOpeningSavedScan(named: name)
        try XCTSkipUnless(app.buttons["beam.viewer.pipes"].exists, "Pipe tools are temporarily hidden.")
        let navigation = app.navigationBars[name]
        let status = app.staticTexts["beam.viewer.pipe.status"].firstMatch
        let pipes = menuButton("beam.viewer.pipes", titles: ["Pipes", "Трубы"], in: app)
        let detected = menuButton("beam.viewer.pipes.detected",
                                  titles: ["Select a Detected Axis", "Выбрать обнаруженную ось"], in: app)
        let network = menuButton("beam.viewer.pipes.network",
                                 titles: ["Edit Pipe Network", "Редактировать сеть труб"], in: app)
        let confirm = menuButton("beam.viewer.pipes.confirm",
                                 titles: ["Confirm Pipe Axis", "Подтвердить ось трубы"], in: app)
        XCTAssertTrue(pipes.waitForExistence(timeout: 5))
        pipes.tap()
        XCTAssertTrue(detected.waitForExistence(timeout: 5))
        XCTAssertFalse(network.exists)
        detected.tap()
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        checkHintClearsButtons(status, in: app, buttonIDs: ["beam.viewer.pipes", ID.viewerView])

        let viewportCenter = CGVector(dx: app.frame.width / 2,
                                      dy: (navigation.frame.maxY + app.frame.maxY) / 2 - app.frame.minY)
        app.coordinate(withNormalizedOffset: .zero).withOffset(viewportCenter).tap()
        XCTAssertTrue(status.label.contains("110"))
        pipes.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()

        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        pipes.tap()
        XCTAssertTrue(network.waitForExistence(timeout: 5))
        XCTAssertEqual(detected.exists, additionalAxes, "Only untouched axes should be available for confirmation.")
    }

    @MainActor
    func testPipeRejectRetryConfirmReopenAndExport() throws {
        let env = ProcessInfo.processInfo.environment
        let name = env["BEAM_UI_TEST_PIPE_SCAN"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Beam-Pipe-Quality-"), "Use a fresh disposable fixture.")
        continueAfterFailure = false
        func offset(_ key: String) throws -> CGVector {
            let input = try XCTUnwrap(env[key], "Supply the projected x,y offsets for " + key)
            let values = input.split(separator: ",").compactMap { Double($0) }
            XCTAssertEqual(values.count, 2)
            XCTAssertTrue(values.allSatisfy { $0.isFinite && abs($0) <= 0.48 })
            return CGVector(dx: values[0], dy: values[1])
        }
        let pipe = try offset("BEAM_UI_TEST_PIPE_POINT")
        let wall = try offset("BEAM_UI_TEST_PIPE_WALL")
        let neighbor = try env["BEAM_UI_TEST_PIPE_NEIGHBOR"].map { _ in try offset("BEAM_UI_TEST_PIPE_NEIGHBOR") }
        let diameter = try XCTUnwrap(Double(env["BEAM_UI_TEST_PIPE_DIAMETER_M"] ?? "0.110"))
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation } }
        let app = launchOpeningSavedScan(named: name)
        try XCTSkipUnless(app.buttons["beam.viewer.pipes"].exists, "Pipe tools are temporarily hidden.")
        let navigation = app.navigationBars[name]
        let view = app.buttons[ID.viewerView]
        let status = app.staticTexts["beam.viewer.pipe.status"].firstMatch

        func pipeMenu() {
            let pipes = menuButton("beam.viewer.pipes", titles: ["Pipes", "Трубы"], in: app)
            XCTAssertTrue(pipes.waitForExistence(timeout: 5))
            pipes.tap()
        }

        func pipeAction(_ id: String, _ titles: [String]) -> XCUIElement {
            menuButton("beam.viewer.pipes." + id, titles: titles, in: app)
        }

        func checkStatus(_ label: String, or translation: String, timeout: TimeInterval = 12) {
            let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                status.exists && (status.label.hasPrefix(label) || status.label.hasPrefix(translation))
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: timeout), .completed,
                           "Expected \(label); actual: \(status.exists ? status.label : "<missing>")")
            checkHintClearsButtons(status, in: app, buttonIDs: ["beam.viewer.pipes", ID.viewerView])
        }

        func tapPoint(_ point: CGVector, attachment: String) {
            let bounds = app.frame
            let top = navigation.frame.maxY
            let height = bounds.maxY - top
            let unit = min(bounds.width, height)
            let evidence = XCTAttachment(screenshot: app.screenshot())
            evidence.name = attachment
            evidence.lifetime = .keepAlways
            add(evidence)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: bounds.width / 2 + point.dx * unit,
                                     dy: (bounds.maxY + top) / 2 - bounds.minY + point.dy * unit)).tap()
        }

        func startSelection() {
            pipeMenu()
            let find = pipeAction("find", ["Find Pipe", "Найти трубу"])
            XCTAssertTrue(find.waitForExistence(timeout: 5))
            find.tap()
            checkStatus("Tap the Pipe Surface", or: "Коснитесь поверхности трубы")
        }

        func checkCandidate(diameter: Double) throws {
            checkStatus("Outside diameter ", or: "Наружный диаметр ", timeout: 40)
            let parts = status.label.components(separatedBy: ", ")
            XCTAssertEqual(parts.count, 3)
            let diameterLabel = try XCTUnwrap(parts.first)
            let errorLabel = try XCTUnwrap(parts.last)
            XCTAssertTrue(diameterLabel.hasSuffix(" mm") || diameterLabel.hasSuffix(" мм"))
            XCTAssertTrue(errorLabel.hasSuffix(" mm") || errorLabel.hasSuffix(" мм"))
            XCTAssertEqual(try meters(in: diameterLabel), diameter, accuracy: 0.002)
        }

        XCTAssertTrue(showsPointCloud(in: app), "Start with the original whole-scan point cloud.")
        view.tap()
        let reset = menuButton(ID.resetViewpoint, titles: ["Reset Viewpoint", "Сбросить вид"], in: app)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.tap()

        startSelection()
        tapPoint(pipe, attachment: "01-reference-cylinder")
        try checkCandidate(diameter: diameter)

        startSelection()
        tapPoint(wall, attachment: "02-adjacent-wall")
        checkStatus("Could not find a pipe. Tap another surface", or: "Не удалось подобрать трубу. Выберите участок", timeout: 40)
        pipeMenu()
        let cancel = pipeAction("cancel", ["Cancel Pipe Selection", "Отменить выбор трубы"])
        let confirm = pipeAction("confirm", ["Confirm Pipe Axis", "Подтвердить ось трубы"])
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "A rejected fit must remain in selection mode.")
        XCTAssertFalse(confirm.exists, "A rejected replacement must not leave the old axis confirmable.")

        // Tapping outside dismisses the menu without taking the user out of pipe selection.
        navigation.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).tap()
        requireDisappearance(of: cancel)
        tapPoint(pipe, attachment: "03-retry-without-starting-selection")
        try checkCandidate(diameter: diameter)
        pipeMenu()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertFalse(cancel.exists, "A successful fit must leave selection mode.")
        confirm.tap()

        if let neighbor {
            startSelection()
            tapPoint(neighbor, attachment: "04-neighbor-cylinder")
            try checkCandidate(diameter: 0.085)
            pipeMenu()
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            confirm.tap()
        }

        startSelection()
        pipeMenu()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertFalse(status.exists && ["Tap the Pipe Surface", "Коснитесь поверхности трубы"].contains(status.label))

        app.terminate()
        app.launch()
        openLibrary(in: app)
        openScan(named: name, in: app)
        requireViewer(in: app, scanName: name)
        pipeMenu()
        let network = pipeAction("network", ["Edit Pipe Network", "Редактировать сеть труб"])
        XCTAssertTrue(network.waitForExistence(timeout: 5))
        network.tap()
        let editor = app.navigationBars.matching(NSPredicate(format: "identifier IN %@ OR label IN %@",
            ["Pipe network", "Сеть труб"], ["Pipe network", "Сеть труб"])).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let firstPipe = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Pipe 1", "Труба 1"])).firstMatch
        XCTAssertTrue(firstPipe.waitForExistence(timeout: 10))
        if neighbor != nil {
            let secondPipe = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Pipe 2", "Труба 2"])).firstMatch
            XCTAssertTrue(secondPipe.exists)
            secondPipe.tap()
            let align = menuButton("beam.pipes.align", titles: ["Align to another pipe", "Выровнять по трубе"], in: app)
            XCTAssertTrue(align.waitForExistence(timeout: 5))
            XCTAssertTrue(align.isEnabled)
            align.tap()
            let reference = menuButton("beam.pipes.align.reference", titles: ["Pipe 1", "Труба 1"], in: app)
            XCTAssertTrue(reference.waitForExistence(timeout: 5))
            reference.tap()
            let apply = menuButton("beam.pipes.segment.apply", titles: ["Apply", "Применить"], in: app)
            XCTAssertTrue(apply.waitForExistence(timeout: 5))
            apply.tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
        }
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "04-reopened-confirmed-network"
        evidence.lifetime = .keepAlways
        add(evidence)
        let export = menuButton("beam.pipes.export", titles: ["Export Revit JSON", "Экспорт JSON для Revit"], in: app)
        if !export.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        export.tap()

        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 30))
        let filename = sheet.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Beam-Pipes")).firstMatch
        XCTAssertTrue(filename.waitForExistence(timeout: 10))
        NSLog("BEAM_PIPE_EXPORT_READY %@", name)
        if let hold = env["BEAM_UI_TEST_PIPE_EXPORT_HOLD_SECONDS"].flatMap(Double.init), hold.isFinite && hold > 0 {
            // The share controller removes its temporary file after dismissal.
            RunLoop.current.run(until: Date().addingTimeInterval(min(hold, 40)))
        }
        dismissShareSheet(for: "Beam-Pipes", in: app)
    }
}
