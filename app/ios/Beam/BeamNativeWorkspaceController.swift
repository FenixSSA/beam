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

import ARKit
import AVFoundation
import AVKit
import Darwin
import ImageIO
import os
import simd
import SwiftUI
import UIKit.UIGestureRecognizerSubclass
import UniformTypeIdentifiers

/// The application entry point for Beam's Swift capture, storage and Metal pipeline.
final class BeamNativeWorkspaceController: UIViewController, ARSessionDelegate, UIDocumentPickerDelegate {
    private enum Phase: Equatable { case home, preview, recording, saving }
    private enum FlashlightMode: String, CaseIterable {
        case auto, on, off

        var title: String {
            switch self {
            case .auto: return NSLocalizedString("Flashlight Auto", value: "Auto", comment: "")
            case .on: return NSLocalizedString("Flashlight On", value: "On", comment: "")
            case .off: return NSLocalizedString("Flashlight Off", value: "Off", comment: "")
            }
        }
        func symbol(isLit: Bool) -> String {
            switch self {
            case .auto: return isLit ? "bolt.badge.a.fill" : "bolt.badge.a"
            case .on: return isLit ? "bolt.fill" : "bolt"
            case .off: return "bolt.slash"
            }
        }
    }
    private enum Overlay: String {
        case frame, map, mesh
        var title: String {
            switch self {
            case .frame: return NSLocalizedString("LiDAR Points", comment: "")
            case .map: return NSLocalizedString("Saved Points", comment: "")
            case .mesh: return NSLocalizedString("Live Mesh", comment: "")
            }
        }

        var detail: String {
            switch self {
            case .frame: return NSLocalizedString("See what LiDAR measures right now", comment: "")
            case .map: return NSLocalizedString("Check alignment with earlier passes", comment: "")
            case .mesh: return NSLocalizedString("Inspect corners and openings", comment: "")
            }
        }

        var symbol: String {
            switch self {
            case .frame: return "point.3.connected.trianglepath.dotted"
            case .map: return "square.stack.3d.up"
            case .mesh: return "square.grid.3x3"
            }
        }
    }

    private struct Continuation {
        let url: URL
        var needsRelocalization = false
        var archiveFromSession = matrix_identity_float4x4
    }

    private var captureButtonInteraction: (any UIInteraction)?
    private var selfieCaptureGesture: BeamSelfieCaptureGesture?
    private var captureControlsVisible = false
    private var session: ARSession?
    private var continuation: Continuation?
    private var retainedWorld: (url: URL, archiveFromSession: simd_float4x4)?
    private var continuationClose: URL?
    private var searchingSavedFrames = false
    private var hasTrackingAlignmentHint = false
    private var frameRegistrationUnavailable = false
    private var registrationLoad: Operation?
    private var savedViews: BeamPoseRefinement.SavedViews?
    private var registrationInFlight = false
    private var lastRegistrationCheck: TimeInterval?
    private var registrationCandidate: (revision: Int, transform: simd_float4x4)?
    private var proposedRegistrationRevision: Int?
    private var proposedTransform: simd_float4x4?
    private var recordedTransform: simd_float4x4 { continuation?.archiveFromSession ?? matrix_identity_float4x4 }
    private var mapRepairInFlight = false
    private var repairAttempted = false
    private let registrationQueue = DispatchQueue(label: "org.beam.rescan-registration", qos: .userInitiated)
    private var committedCoverageBlocks = 0
    private var guidance = BeamCoverageStatus.Stability()
    private var guidanceRevision: Int?
    private var lastGuidanceTime: TimeInterval?
    #if DEBUG || BEAM_DIAGNOSTICS
    private var candidatePolicy = BeamCapturePolicy()
    private var previewCadence = BeamCapturePolicy.PreviewCadence(
        enabled: ProcessInfo.processInfo.environment["BEAM_PREVIEW_THERMAL_APPLY"] == "rate"
    )
    #endif
    private var captureTracking = BeamCaptureTracking()
    private var capturePace = BeamCapturePace()
    private var lastAlignmentCheck: TimeInterval?
    private var alignmentCheckInFlight = false
    private var stopToken: UUID?
    private var captureCoordinator = BeamCaptureCoordinator()
    private var lastDiskCheck: TimeInterval?
    private var diskCheckInFlight = false
    private var diskState = BeamStorageMaintenance.CaptureReserve.State.unknown

    private var canTakePhoto: Bool {
        captureCoordinator.canTakePhoto(recording: phase == .recording && store != nil,
                                        trackingReady: captureTracking.isReady,
                                        hasFrame: session?.currentFrame != nil)
    }
    private var hasDetailPhotos = false
    private let detailPhotoQueue = DispatchQueue(label: "org.beam.detail-photo", qos: .userInitiated)
    private var checkpointAttempt: UUID?
    private let fileQueue = DispatchQueue(label: "org.beam.library-files", qos: .userInitiated)
    private var phase = Phase.home
    private var overlay = Overlay.frame
    private var preview: BeamMetalSavedScanView?
    private var home: UIHostingController<AnyView>!
    private let homePresentation: BeamHomePresentation
    private var controls: UIHostingController<AnyView>!
    private var viewControl: UIHostingController<AnyView>!
    private var torchControl: UIHostingController<AnyView>!
    private var hintControl: UIHostingController<AnyView>!
    private var paceControl: UIHostingController<AnyView>!
    private var memoryControl: UIHostingController<AnyView>!
    private var savingControl: UIHostingController<AnyView>!
    private var savingState: BeamOperationState?
    private var portraitCaptureControls: NSLayoutConstraint!
    private var landscapeCaptureControls: NSLayoutConstraint!
    private var captureControlsOnSide: Bool?
    private var torchDevice: AVCaptureDevice?
    private var flashlightMode: FlashlightMode = .off
    private var automaticTorch = BeamAutomaticTorch()
    private var torchAvailabilityObservation: NSKeyValueObservation?
    private var torchActivityObservation: NSKeyValueObservation?
    private var memoryReserveMB: Int?
    private var memorySampleTime: TimeInterval?
    private var store: BeamScanStore?
    private let coverageQueue = DispatchQueue(label: "org.beam.recording-coverage", qos: .utility)
    private var livePointMap: BeamLivePointMap?
    private var pipeCapture: BeamLivePipeCapture?
    private var coverageRefreshBlock: SIMD3<Int32>?
    private var coverageRefreshInFlight = false
    private var savedCoverage = BeamSpatialPointMap.Snapshot()
    private var coverageUnavailable = false
    private var latestArchivePosition: SIMD3<Float> = .zero
    private var coveragePrepared = false
    private var filter = BeamDepthFilter()
    private var latestPoints: [BeamMetalPoint] = []
    private var pointRevision: UInt64 = 0
    private var previousPointTimestamp: TimeInterval?
    #if DEBUG || BEAM_DIAGNOSTICS
    private let measuresCoverageForTesting = ProcessInfo.processInfo.environment["BEAM_UI_TEST_COVERAGE"] == "1"
    private var coverageProbeTime: TimeInterval?
    #endif
    private var previousRenderTimestamp: TimeInterval?
    private var writerBackpressure = 0
    private var unavailableFrames = 0
    private var unavailableReasons: [String: Int] = [:]
    private let captureHint = BeamCaptureHintState()
    private var captureMessage: String {
        get { captureHint.message }
        set { captureHint.message = newValue }
    }
    private var captureSummary: (url: URL?, message: String?)?
    private var libraryProgress: Progress?
    private var onLibraryImport: (() -> Void)?
    private var recordingBackgroundTask = UIBackgroundTaskIdentifier.invalid

    private var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init(homePresentation: BeamHomePresentation) {
        self.homePresentation = homePresentation
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BeamNativeWorkspaceController is created by the scene delegate")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        home = host(sizesToContent: false)
        home.rootView = AnyView(BeamWorkspaceHome(
            presentation: homePresentation,
            newScan: { [weak self] in self?.openCamera() },
            openLibrary: { [weak self] in self?.showLibrary() },
            showSettings: { [weak self] in self?.showSettings() }
        ))
        controls = host()
        viewControl = host()
        torchControl = host()
        hintControl = host()
        hintControl.view.isUserInteractionEnabled = false
        hintControl.rootView = AnyView(BeamCaptureHint(state: captureHint).padding(.horizontal, 12))
        paceControl = host()
        paceControl.rootView = AnyView(BeamCapturePaceWarning(title: text("Move the phone more slowly")))
        paceControl.view.isHidden = true
        paceControl.view.isUserInteractionEnabled = false
        memoryControl = host()
        savingControl = host()
        savingControl.view.isUserInteractionEnabled = false
        let safe = view.safeAreaLayoutGuide
        let edge: CGFloat = 12
        portraitCaptureControls = controls.view.centerXAnchor.constraint(equalTo: safe.centerXAnchor)
        landscapeCaptureControls = controls.view.trailingAnchor.constraint(equalTo: torchControl.view.trailingAnchor)
        NSLayoutConstraint.activate([
            home.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            home.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            home.view.topAnchor.constraint(equalTo: view.topAnchor),
            home.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            viewControl.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: edge),
            viewControl.view.topAnchor.constraint(equalTo: safe.topAnchor, constant: edge),
            torchControl.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -edge),
            torchControl.view.topAnchor.constraint(equalTo: viewControl.view.topAnchor),
            torchControl.view.widthAnchor.constraint(equalToConstant: BeamActionButton.diameter),
            controls.view.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -edge),
            hintControl.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            hintControl.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            hintControl.view.bottomAnchor.constraint(equalTo: controls.view.topAnchor, constant: -8),
            paceControl.view.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            paceControl.view.topAnchor.constraint(equalTo: viewControl.view.bottomAnchor, constant: 8),
            paceControl.view.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -24),
            memoryControl.view.trailingAnchor.constraint(equalTo: torchControl.view.leadingAnchor, constant: -8),
            memoryControl.view.topAnchor.constraint(equalTo: viewControl.view.topAnchor),
            savingControl.view.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            savingControl.view.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            savingControl.view.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -32)
        ])
        layoutCaptureControls()
        installCaptureButtonInteraction()
        installSelfieCaptureGesture()
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(showCompletedCapture),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        captureControlsVisible = true
        updateCaptureInputs()
    }

    override func viewWillDisappear(_ animated: Bool) {
        captureControlsVisible = false
        updateCaptureInputs()
        super.viewWillDisappear(animated)
    }

    private func installCaptureButtonInteraction() {
        guard #available(iOS 17.2, *) else { return }
        let interaction = AVCaptureEventInteraction { [weak self] event in
            if event.phase == .ended { self?.handleCapturePhotoButton() }
        }
        interaction.isEnabled = false
        captureButtonInteraction = interaction
        view.addInteraction(interaction)
    }

    private var canUseCaptureButtons: Bool {
        captureControlsVisible && presentedViewController == nil && session != nil
            && (phase == .recording || (phase == .preview && continuationReady))
    }

    private func installSelfieCaptureGesture() {
        let gesture = BeamSelfieCaptureGesture(target: self, action: #selector(handleSelfieCaptureGesture))
        gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        gesture.cancelsTouchesInView = false
        gesture.isEnabled = false
        selfieCaptureGesture = gesture
        view.addGestureRecognizer(gesture)
    }

    private func updateCaptureInputs() {
        let enabled = canUseCaptureButtons
        if let gesture = selfieCaptureGesture, gesture.isEnabled != enabled {
            gesture.clearPendingTap()
            gesture.isEnabled = enabled
        }
        if #available(iOS 17.2, *), let interaction = captureButtonInteraction as? AVCaptureEventInteraction {
            interaction.isEnabled = enabled && canTakePhoto
        }
    }

    private func handleCapturePhotoButton() {
        guard canUseCaptureButtons, canTakePhoto else { return }
        telemetry("capture_button", fields: ["action": "photo", "recording": true])
        takeDetailPhoto()
    }

    @objc private func handleSelfieCaptureGesture(_ gesture: UIGestureRecognizer) {
        guard gesture.state == .recognized, canUseCaptureButtons else { return }
        let recording = phase == .recording
        telemetry("capture_button", fields: ["action": recording ? "stop" : "record", "source": "selfie", "recording": recording])
        if recording { stopCapture(openArchive: true) }
        else { record() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutCaptureControls()
    }

    private func host(sizesToContent: Bool = true) -> UIHostingController<AnyView> {
        let controller = UIHostingController(rootView: AnyView(EmptyView()))
        addChild(controller)
        controller.view.backgroundColor = .clear
        if sizesToContent, #available(iOS 16.0, *) { controller.sizingOptions = .intrinsicContentSize }
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        return controller
    }

    private func layoutCaptureControls() {
        let onSide = view.bounds.width > view.bounds.height
        guard captureControlsOnSide != onSide else { return }
        captureControlsOnSide = onSide
        if onSide {
            portraitCaptureControls.isActive = false
            landscapeCaptureControls.isActive = true
        } else {
            landscapeCaptureControls.isActive = false
            portraitCaptureControls.isActive = true
        }
        updateInterface()
    }

    private var continuationReady: Bool {
        guard captureTracking.isReady else { return false }
        guard let continuation else { return true }
        return !continuation.needsRelocalization && coveragePrepared && !coverageUnavailable
    }

    private func updateInterface() {
        updateCaptureInputs()
        let currentPhase = phase
        let canAdjustTools = currentPhase != .home && currentPhase != .saving
        let canAdjustView = canAdjustTools && continuation?.needsRelocalization != true
        home.view.isHidden = currentPhase != .home
        controls.view.isHidden = !canAdjustTools
        hintControl.view.isHidden = !canAdjustTools
        if currentPhase != .recording { paceControl.view.isHidden = true }
        savingControl.view.isHidden = currentPhase != .saving
        if currentPhase == .saving {
            if savingState == nil {
                let state = BeamOperationState(title: NSLocalizedString("Saving Scan", comment: ""),
                                               detail: text("Saving Recorded Frames"))
                savingState = state
                savingControl.rootView = AnyView(BeamProgressCard(state: state))
                savingControl.view.invalidateIntrinsicContentSize()
            }
        } else if savingState != nil {
            savingControl.rootView = AnyView(EmptyView())
            savingState = nil
        }
        viewControl.view.isHidden = !canAdjustView
        torchControl.view.isHidden = !canAdjustTools || torchDevice == nil
        memoryControl.view.isHidden = currentPhase != .recording || memoryReserveMB == nil
        if let memoryReserveMB, currentPhase == .recording {
            memoryControl.rootView = AnyView(
                BeamActionButton(title: NSLocalizedString("Low Memory", comment: ""),
                              symbol: "memorychip", tint: .orange) { [weak self] in self?.showMemoryDetails(memoryReserveMB) }
            )
        }
        guard currentPhase != .home else { return }
        let selectedOverlay = overlay
        func selectView(_ option: Overlay) -> BeamAction {
            .action(title: option.title, subtitle: option.detail, image: UIImage(systemName: option.symbol),
                    state: option == selectedOverlay ? .on : .off,
                    identifier: "beam.capture.view.\(option.rawValue)") { [weak self] in self?.selectOverlay(option) }
        }
        var viewChoices = [selectView(.frame)]
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { viewChoices.append(selectView(.mesh)) }
        viewChoices.append(.menu(title: NSLocalizedString("Diagnostics", comment: ""), image: UIImage(systemName: "waveform.path"),
                                 identifier: "beam.capture.view.diagnostics", children: [selectView(.map)]))
        if canAdjustView {
            viewControl.rootView = AnyView(
                BeamActionMenu(title: NSLocalizedString("View", comment: ""), symbol: "eye", items: viewChoices)
                    .accessibilityIdentifier("beam.capture.view")
                    .accessibilityValue(selectedOverlay.title)
            )
        }
        if canAdjustTools, let torch = torchDevice {
            let active = torch.isTorchActive
            let automatic = flashlightMode == .auto
            let choices = FlashlightMode.allCases.map { mode in
                BeamAction.action(title: mode.title, state: flashlightMode == mode ? .on : .off,
                                  identifier: "beam.capture.flashlight." + mode.rawValue) { [weak self] in
                    self?.selectFlashlightMode(mode)
                }
            }
            let actual = text(active ? "Torch On" : "Torch Off")
            let statusFormat = NSLocalizedString("Auto Flashlight Status", value: "Auto, %@", comment: "")
            let accessibilityStatus = automatic ? String(format: statusFormat, actual) : actual
            torchControl.rootView = AnyView(
                BeamActionMenu(title: text("Flashlight"), symbol: flashlightMode.symbol(isLit: active),
                               items: choices, selected: active)
                    .accessibilityIdentifier("beam.capture.flashlight")
                    .accessibilityValue(accessibilityStatus)
            )
        }
        controls.rootView = AnyView(HStack(spacing: 34) {
            if coverageUnavailable && !mapRepairInFlight && (currentPhase == .preview || captureTracking.requiresVerification) {
                BeamActionButton(title: text("Retry Coverage"), symbol: "arrow.clockwise") { [weak self] in
                    self?.repairCoverage()
                }.accessibilityIdentifier("beam.capture.retryCoverage")
            }
            if currentPhase == .preview {
                BeamActionButton(title: continuation == nil ? NSLocalizedString("Record", comment: "") : text("Continue Scanning"),
                                 symbol: "record.circle", tint: .red) { [weak self] in self?.record() }
                    .accessibilityIdentifier("beam.capture.record")
                    .disabled(!continuationReady)
                BeamActionButton(title: NSLocalizedString("Close", tableName: "ScanLibrary", comment: ""),
                              symbol: "xmark") { [weak self] in self?.stopCapture(openArchive: false, returnToScan: true) }
                    .accessibilityIdentifier("beam.capture.close")
            } else if currentPhase == .recording {
                if !coverageUnavailable || !captureTracking.requiresVerification {
                    BeamActionButton(title: text("Scan Photos"), symbol: "photo.on.rectangle") {
                        [weak self] in self?.openRecordingPhotos()
                    }
                    .accessibilityIdentifier("beam.capture.photos")
                    .disabled(!hasDetailPhotos || captureCoordinator.waitingForPhoto)
                }
                BeamActionButton(title: text("Detail Photo"), symbol: "camera") {
                    [weak self] in self?.takeDetailPhoto()
                }
                .accessibilityIdentifier("beam.capture.detailPhoto")
                .disabled(!canTakePhoto)
                BeamActionButton(title: NSLocalizedString("Stop and Save", comment: ""),
                              symbol: "stop.fill", tint: .red) { [weak self] in self?.stopCapture(openArchive: true) }
                    .accessibilityIdentifier("beam.capture.stop")
                    .disabled(captureCoordinator.waitingForPhoto)
            }
        }.fixedSize())
    }

    private func showMemoryDetails(_ available: Int) {
        guard phase == .recording, presentedViewController == nil else { return }
        let details = UIHostingController(rootView: BeamLowMemoryDetails(availableMB: available, stopAndSave: { [weak self] in
            self?.dismiss(animated: true) { self?.stopCapture(openArchive: true) }
        }))
        details.modalPresentationStyle = .popover
        details.preferredContentSize = CGSize(width: 310, height: 180)
        details.popoverPresentationController?.sourceView = memoryControl.view
        details.popoverPresentationController?.sourceRect = CGRect(x: memoryControl.view.bounds.midX,
                                                                  y: memoryControl.view.bounds.midY, width: 1, height: 1)
        present(details, animated: true)
    }

    private func showSettings() {
        guard phase == .home, presentedViewController == nil else { return }
        let settings = UIHostingController(rootView: BeamNativeSettings(close: { [weak self] in self?.dismiss(animated: true) },
            shareDiagnostics: { [weak self] in self?.shareDiagnostics() },
            storage: BeamStorageMaintenance(archiveRoot: BeamScanLibraryImport.nativeDirectory(in: documents)),
            applyAppearance: { [weak self] appearance in self?.view.window?.overrideUserInterfaceStyle = appearance.interfaceStyle }))
        present(settings, animated: true)
    }

    private func shareDiagnostics() {
        #if DEBUG || BEAM_DIAGNOSTICS
        if let file = BeamScanTelemetry.latestLog(in: documents) {
            afterDismiss { $0.share(file) }
        } else {
            afterDismiss { $0.notice(NSLocalizedString("No Diagnostic Logs", comment: "")) }
        }
        #endif
    }

    private func openCamera(continuing requested: Continuation? = nil) {
        guard phase == .home, presentedViewController == nil else { return }
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            notice(text("Native Scan Requires LiDAR"))
            return
        }
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        switch authorization {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                DispatchQueue.main.async {
                    if allowed { self?.openCamera(continuing: requested) }
                    else { self?.notice(NSLocalizedString("Camera access is required to scan.", comment: "")) }
                }
            }
            return
        default:
            notice(NSLocalizedString("Camera access is required to scan.", comment: ""))
            return
        }
        var next = requested
        // A checkpoint can include an excluded pass. In that case use the selected RGB-D frames.
        var includesLastPass = next.flatMap { try? BeamScanStore.Reader(url: $0.url) }?.includesLastPass == true
        #if DEBUG || BEAM_DIAGNOSTICS
        if ProcessInfo.processInfo.environment["BEAM_UI_TEST_RESUME_FROM_FRAMES"] == "1" {
            includesLastPass = false
        }
        #endif
        let reuseTracking = includesLastPass && session != nil && next?.url == retainedWorld?.url
        let checkpoint = next.flatMap {
            includesLastPass && !reuseTracking ? (try? BeamScanCheckpoint.load(from: $0.url)) : nil
        }
        if reuseTracking, let retainedWorld {
            next?.archiveFromSession = retainedWorld.archiveFromSession
        } else if let checkpoint {
            next?.archiveFromSession = checkpoint.archiveFromSession
        }
        next?.needsRelocalization = true
        do {
            let metal = try BeamMetalSavedScanView(savedScanFrame: view.bounds, liveCapture: true)
            let captureSession: ARSession
            if reuseTracking, let session {
                captureSession = session
            } else {
                releaseCaptureSession(reason: "new_capture")
                captureSession = ARSession()
                captureSession.delegateQueue = .main
                captureSession.delegate = self
                session = captureSession
            }
            retainedWorld = nil
            metal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.insertSubview(metal, at: 0)
            preview = metal
            guidance = .init()
            guidanceRevision = nil
            lastGuidanceTime = nil
            captureHint.center = .unknown
            #if DEBUG || BEAM_DIAGNOSTICS
            previewCadence.stop()
            if measuresCoverageForTesting {
                captureHint.coverageProbeValue = nil
                coverageProbeTime = nil
            }
            #endif
            let configuration = ARWorldTrackingConfiguration()
            configuration.worldAlignment = .gravity
            configuration.initialWorldMap = checkpoint?.map
            configuration.frameSemantics.insert(.sceneDepth)
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                configuration.sceneReconstruction = .mesh
                configuration.planeDetection = [.horizontal, .vertical]
            }
            var useHighResolution = UserDefaults.standard.bool(forKey: "HDMode")
            #if DEBUG || BEAM_DIAGNOSTICS
            // Change a single option per fresh diagnostic session. Never change a resumed session.
            if next == nil && !reuseTracking {
                switch ProcessInfo.processInfo.environment["BEAM_ARKIT_CONTROL"] {
                case "no_mesh": configuration.sceneReconstruction = []
                case "no_planes": configuration.planeDetection = []
                default: break
                }
            }
            // Diagnostic A/B runs leave the saved capture preferences intact.
            switch ProcessInfo.processInfo.environment["BEAM_CAPTURE_RESOLUTION_OVERRIDE"] {
            case "default": useHighResolution = false
            case "high": useHighResolution = true
            default: break
            }
            #endif
            let defaultFormat = configuration.videoFormat
            if useHighResolution,
               let format = ARWorldTrackingConfiguration.supportedVideoFormats
                .filter({ $0.framesPerSecond >= 30 })
                .max(by: { $0.imageResolution.width * $0.imageResolution.height < $1.imageResolution.width * $1.imageResolution.height }) {
                configuration.videoFormat = format
            }
            filter = Self.depthFilter()
            previousRenderTimestamp = nil
            previousPointTimestamp = nil
            memorySampleTime = nil
            memoryReserveMB = nil
            continuation = next
            hasTrackingAlignmentHint = reuseTracking || checkpoint != nil
            continuationClose = next?.url
            captureTracking = BeamCaptureTracking(requiresVerification: next?.needsRelocalization == true)
            captureMessage = previewMessage(tracking: false)
            phase = .preview

            updateInterface()
            captureSession.run(configuration, options: reuseTracking ? [] : [.resetTracking, .removeExistingAnchors])
            configureTorch()
            if let url = next?.url, BeamPoseRefinement.isAvailable {
                startFrameRegistration(for: url, preview: metal)
                if hasTrackingAlignmentHint {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self, weak metal] in
                        guard let self, let metal, self.preview === metal, self.phase == .preview,
                              self.continuation?.needsRelocalization == true,
                              captureSession.currentFrame?.camera.trackingState.isNormal != true,
                              !self.frameRegistrationUnavailable else { return }
                        self.hasTrackingAlignmentHint = false
                        self.captureTracking.restartVerification()
                        configuration.initialWorldMap = nil
                        captureSession.run(configuration, options: [.resetTracking, .removeExistingAnchors])
                        self.telemetry("continuation_tracking_restarted")
                    }
                }
            } else if next != nil, !hasTrackingAlignmentHint {
                frameRegistrationUnavailable = true
            }
            let video = captureSession.configuration?.videoFormat ?? configuration.videoFormat
            telemetry("preview_begin", fields: [
                "high_resolution": useHighResolution, "reused_session": reuseTracking,
                "mesh": configuration.sceneReconstruction.contains(.mesh),
                "planes": configuration.planeDetection.rawValue, "scene_depth": configuration.frameSemantics.contains(.sceneDepth),
                "camera_type": video.captureDeviceType.rawValue,
                "default_camera_type": defaultFormat.captureDeviceType.rawValue,
                "supported_camera_types": Set(ARWorldTrackingConfiguration.supportedVideoFormats
                    .map { $0.captureDeviceType.rawValue }).sorted(),
                "video_width": Int(video.imageResolution.width), "video_height": Int(video.imageResolution.height),
                "video_fps": video.framesPerSecond,
                "default_video_width": Int(defaultFormat.imageResolution.width),
                "default_video_height": Int(defaultFormat.imageResolution.height),
                "depth_confidence": filter.confidence, "max_depth_m": filter.maximum
            ])
        } catch {
            notice(NSLocalizedString("Metal Scan View Unavailable", comment: ""))
        }
    }

    static func depthFilter() -> BeamDepthFilter {
        let values = UserDefaults.standard
        return BeamDepthFilter(minimum: max(0, values.float(forKey: "MinDepth")),
                               maximum: max(0, values.float(forKey: "MaxDepth")),
                               confidence: UInt8(clamping: values.integer(forKey: "DepthConfidence")))
    }

    private func configureTorch() {
        let arDevice: AVCaptureDevice?
        if #available(iOS 16.0, *) {
            arDevice = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
        } else {
            arDevice = nil
        }
        guard let device = arDevice.flatMap({ $0.hasTorch ? $0 : nil }) ??
            AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            device.hasTorch, device.isTorchModeSupported(.on) else { return }
        torchDevice = device
        torchAvailabilityObservation = device.observe(\.isTorchAvailable, options: [.new]) { [weak self] device, _ in
            DispatchQueue.main.async {
                guard let self, self.torchDevice === device else { return }
                if self.flashlightMode == .on { self.setTorchEnabled(true) }
                self.updateInterface()
            }
        }
        torchActivityObservation = device.observe(\.isTorchActive, options: [.new]) { [weak self] device, change in
            let active = change.newValue ?? false
            DispatchQueue.main.async {
                guard let self, self.torchDevice === device else { return }
                self.telemetry("torch_activity", fields: ["active": active])
                self.updateInterface()
            }
        }
        updateInterface()
    }

    private func selectFlashlightMode(_ mode: FlashlightMode) {
        guard phase == .preview || phase == .recording, torchDevice != nil, mode != flashlightMode else { return }
        flashlightMode = mode
        automaticTorch = BeamAutomaticTorch()
        setTorchEnabled(mode == .on, reportsFailure: true)
        telemetry("torch_mode", fields: ["mode": mode.rawValue])
        updateInterface()
    }

    private func updateAutomaticTorch(from frame: ARFrame) {
        guard flashlightMode == .auto, let device = torchDevice, device.isTorchAvailable else { return }
        let intensity = frame.lightEstimate.map { Double($0.ambientIntensity) }
        if let enable = automaticTorch.update(intensity: intensity, time: frame.timestamp, isLit: device.isTorchActive) {
            setTorchEnabled(enable)
        }
    }

    private func setTorchEnabled(_ enabled: Bool, reportsFailure: Bool = false) {
        guard let device = torchDevice, device.torchMode != (enabled ? .on : .off),
              !enabled || device.isTorchAvailable else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if enabled { try device.setTorchModeOn(level: 0.35) }
            else { device.torchMode = .off }
        } catch {
            telemetry("torch_change_failed", fields: ["error_code": (error as NSError).code])
            if reportsFailure { notice(text("Capture Light Unavailable")) }
        }
    }

    private func releaseTorch() {
        torchAvailabilityObservation = nil
        torchActivityObservation = nil
        flashlightMode = .off
        automaticTorch = BeamAutomaticTorch()
        guard let device = torchDevice else { return }
        torchDevice = nil
        guard device.torchMode == .on else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = .off
            device.unlockForConfiguration()
            telemetry("torch_released", fields: ["mode": device.torchMode.rawValue, "active": device.isTorchActive])
        } catch {
            telemetry("torch_release_failed", fields: ["error_code": (error as NSError).code])
        }
    }

    private func selectOverlay(_ next: Overlay) {
        guard phase == .preview || phase == .recording, next != overlay else { return }
        overlay = next
        if next == .mesh {
            preview?.updateLiveMesh(anchors: session?.currentFrame?.anchors ?? [])
        } else {
            preview?.clearLiveMesh()
        }
        if next == .frame { previousPointTimestamp = nil }
        updateInterface()
        telemetry("view")
    }

    private func record() {
        guard phase == .preview, store == nil, continuationReady,
              session?.currentFrame?.camera.trackingState.isNormal == true else { return }
        do {
            let folder = BeamScanLibraryImport.nativeDirectory(in: documents)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyMMdd-HHmmss"
            let url = continuation?.url ?? folder.appendingPathComponent("\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8))")
                .appendingPathExtension(BeamScanStore.pathExtension)
            let resuming = continuation != nil
            let recordedFilter = filter
            let coordinator = BeamCaptureCoordinator()
            let recording = coordinator.session
            var diagnostics: BeamScanStore.Diagnostics?
            #if DEBUG || BEAM_DIAGNOSTICS
            if let trace = BeamScanTelemetry.shared {
                diagnostics = { [weak trace] name, fields in
                    var data = fields
                    data["recording"] = recording.uuidString
                    trace?.mark(name, data)
                }
            }
            #endif
            let coverage = livePointMap ?? Self.makeCoverage(for: url, filter: recordedFilter)
            let restoredPipes: BeamLivePipeObservations.Snapshot
            var starting: BeamScanStore.Summary?
            if resuming, let reader = try? BeamScanStore.Reader(url: url),
               let key = try? BeamNativeModel.geometryKey(for: url) {
                starting = reader.summary
                restoredPipes = reader.selectionKey == nil
                    ? (try? BeamLivePipeObservations.loadSnapshot(from: url, fingerprint: key.fingerprint,
                        frameCount: reader.summary.frameCount)) ?? BeamLivePipeObservations.Snapshot()
                    : BeamLivePipeObservations.Snapshot()
            } else {
                restoredPipes = BeamLivePipeObservations.Snapshot()
            }
            let pipeCapture = BeamLivePipeCapture(scan: url, enabled: BeamCapabilities.liveDetection, restoring: restoredPipes) { _, _ in }
            var pendingCoverage: [BeamGeometrySource.CoverageFrame] = []
            let compactColor = UserDefaults.standard.bool(forKey: BeamScanStore.compactColorPreference)
            #if DEBUG || BEAM_DIAGNOSTICS
            var pendingProjectionTime = 0.0
            #endif
            // Publish the first frame immediately and bound the wait for a partner on later blocks.
            store = try BeamScanStore(url: url, resuming: resuming, framesPerBlock: 2,
                                      compactColor: compactColor,
                                      publishFirstFrame: true, maximumBlockDelay: BeamScanStore.liveBlockPublicationDelay,
                                      writingOn: coverageQueue, diagnostics: diagnostics,
                                      beforeResuming: { try BeamPipeAnnotationStore(scan: url).prepareForIndexReplacement() },
                                      onWriteEvent: { [weak self] event in
                switch event {
                case .appended(let frame): pipeCapture.stage(frame)
                case .published(let summary): pipeCapture.publish(summary)
                }
                guard coverage.isActive else { return }
                switch event {
                case .appended(let frame):
                    guard coverage.error == nil else { return }
                    #if DEBUG || BEAM_DIAGNOSTICS
                    let start = ProcessInfo.processInfo.systemUptime
                    #endif
                    pendingCoverage.append(BeamGeometrySource.coverageFrame(frame, filter: recordedFilter, map: coverage))
                    #if DEBUG || BEAM_DIAGNOSTICS
                    pendingProjectionTime += ProcessInfo.processInfo.systemUptime - start
                    #endif
                case .published(let summary):
                    #if DEBUG || BEAM_DIAGNOSTICS
                    let start = ProcessInfo.processInfo.systemUptime
                    #endif
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.phase == .recording, self.captureCoordinator.session == recording else { return }
                        self.committedCoverageBlocks = summary.blockCount
                    }
                    // Commit raw frames first so a disk or cache error cannot delay their durability.
                    for frame in pendingCoverage {
                        coverage.stage(observations: frame.observations, around: frame.camera, visibility: frame.visibility)
                    }
                    pendingCoverage.removeAll(keepingCapacity: true)
                    coverage.publish(throughBlockCount: summary.blockCount)
                    #if DEBUG || BEAM_DIAGNOSTICS
                    if let trace = BeamScanTelemetry.shared {
                        let transaction = ProcessInfo.processInfo.systemUptime - start
                        trace.mapUpdate(seconds: pendingProjectionTime + transaction)
                        var data: [String: Any] = ["recording": recording.uuidString, "frames": summary.frameCount,
                            "blocks": summary.blockCount, "points": coverage.workingSnapshot.archivedPointCount,
                            "projection_ms": pendingProjectionTime * 1000, "transaction_ms": transaction * 1000,
                            "ok": coverage.error == nil && coverage.committedBlockCount == summary.blockCount]
                        if let wal = coverage.walBytes { data["wal_bytes"] = wal }
                        trace.mark("coverage_published", data)
                    }
                    pendingProjectionTime = 0
                    #endif
                    let snapshot = coverage.workingSnapshot
                    let unavailable = coverage.error != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.phase == .recording, self.captureCoordinator.session == recording,
                              self.livePointMap === coverage else { return }
                        self.savedCoverage = snapshot
                        self.coverageUnavailable = unavailable
                        if unavailable { self.updateInterface() }
                    }
                }
            }, onWriteFailure: { [weak self] error in
                DispatchQueue.main.async { [weak self] in
                    guard self?.store?.url == url, self?.captureCoordinator.session == recording else { return }
                    NSLog("Beam native capture write failed: %@", error.localizedDescription)
                    self?.stopCapture(openArchive: false)
                }
            })
            livePointMap = coverage
            self.pipeCapture = pipeCapture
            writerBackpressure = 0
            unavailableFrames = 0
            unavailableReasons.removeAll(keepingCapacity: true)
            capturePace = BeamCapturePace()
            hasDetailPhotos = !BeamScanStore.DetailPhoto.files(in: url).isEmpty
            committedCoverageBlocks = starting?.blockCount ?? 0
            captureCoordinator = coordinator
            lastDiskCheck = nil
            diskCheckInFlight = false
            diskState = .unknown
            phase = .recording
            if captureHint.center != .unknown { captureHint.center = .unknown }
            lastGuidanceTime = nil
            guidance = .init()
            updateInterface()
            telemetry("record_begin", fields: [
                "recording": recording.uuidString, "initial_blocks": starting?.blockCount ?? 0,
                "initial_frames": starting?.frameCount ?? 0, "initial_bytes": starting?.byteCount ?? 0,
                "compact_color": store?.usesCompactColor ?? compactColor,
                "continuing": resuming
            ])
        } catch {
            notice(text("Could Not Start Native Recording"))
        }
    }

    private nonisolated static func makeCoverage(for archive: URL, filter: BeamDepthFilter) -> BeamLivePointMap {
        BeamLivePointMap(resolveCacheURL: {
            let selection = (try? BeamScanStore.Reader(url: archive))?.selectionKey
            guard let cache = BeamSpatialPointMap.cacheURL(for: archive, filter: filter, selectionKey: selection) else { return nil }
            do {
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                return cache
            } catch {
                return nil
            }
        })
    }

    private func restoreCoverage(for url: URL, around origin: SIMD3<Float>) {
        guard livePointMap == nil else { return }
        let filter = filter
        let map = Self.makeCoverage(for: url, filter: filter)
        livePointMap = map
        coverageQueue.async { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            var reused = 0
            var total = 0
            var failure: Error?
            do {
                let reader = try BeamScanStore.Reader.recoveringLocalRecording(at: url) {
                    try BeamPipeAnnotationStore(scan: url).prepareForIndexReplacement()
                }
                total = reader.summary.blockCount
                reused = try BeamGeometrySource.restore(reader, filter: filter, into: map, around: origin)
            } catch {
                failure = error
                NSLog("Beam could not restore capture coverage: %@", error.localizedDescription)
            }
            let unavailable = failure != nil
            let snapshot = unavailable ? BeamSpatialPointMap.Snapshot() : map.workingSnapshot
            DispatchQueue.main.async { [weak self] in
                guard let self, self.livePointMap === map, self.phase == .preview else { return }
                self.coveragePrepared = true
                self.coverageUnavailable = unavailable
                self.savedCoverage = snapshot
                self.coverageRefreshBlock = BeamSpatialPointMap.blockID(origin)
                self.captureMessage = self.previewMessage(tracking: self.session?.currentFrame?.camera.trackingState.isNormal == true)
                self.updateInterface()
                self.telemetry("coverage_restored", fields: ["reused_blocks": reused, "archive_blocks": total,
                    "points": snapshot.archivedPointCount, "seconds": ProcessInfo.processInfo.systemUptime - start, "ok": !unavailable])
            }
        }
    }

    /// Runs on the same serial queue as the writer. Recovery reads the committed
    /// snapshot only and never changes the index of a recording in progress.
    private func repairCoverage() {
        guard !mapRepairInFlight, let map = livePointMap, let url = store?.url ?? continuation?.url,
              phase == .preview || (phase == .recording && captureTracking.requiresVerification) else { return }
        repairAttempted = true
        mapRepairInFlight = true
        let origin = latestArchivePosition
        let filter = filter
        let sessionID = captureCoordinator.session
        updateInterface()
        coverageQueue.async { [weak self] in
            guard map.isActive else { return }
            map.restartInTemporaryStorage()
            let result = Result {
                try BeamGeometrySource.restore(BeamScanStore.Reader(url: url), filter: filter, into: map, around: origin)
            }
            let snapshot = map.workingSnapshot
            DispatchQueue.main.async {
                guard let self, self.livePointMap === map, self.captureCoordinator.session == sessionID else { return }
                self.mapRepairInFlight = false
                switch result {
                case .failure:
                    self.coverageUnavailable = true
                case .success:
                    self.savedCoverage = snapshot
                    self.coverageUnavailable = false
                    self.coveragePrepared = true
                    self.coverageRefreshBlock = BeamSpatialPointMap.blockID(origin)
                    self.captureTracking.rejectAlignment()
                }
                self.updateInterface()
            }
        }
    }

    private func startFrameRegistration(for url: URL, preview: BeamMetalSavedScanView) {
        searchingSavedFrames = true
        guard BeamPoseRefinement.isAvailable else {
            frameRegistrationUnavailable = true
            return
        }
        let loading = BlockOperation()
        registrationLoad = loading
        loading.addExecutionBlock { [weak self, weak preview, weak loading] in
            guard let loading, !loading.isCancelled else { return }
            let references = try? BeamPoseRefinement.SavedViews(reader: BeamScanStore.Reader(url: url),
                                                               shouldContinue: { !loading.isCancelled })
            DispatchQueue.main.async { [weak self, weak preview] in
                guard let self, let preview, self.preview === preview, self.searchingSavedFrames,
                      !loading.isCancelled else { return }
                self.registrationLoad = nil
                self.savedViews = references
                self.frameRegistrationUnavailable = references?.isEmpty != false
                self.telemetry("continuation_frame_search", fields: ["available": !self.frameRegistrationUnavailable])
            }
        }
        registrationQueue.async { loading.start() }
    }

    private func checkSavedFrames(_ capture: BeamCaptureFrame, preview: BeamMetalSavedScanView) {
        #if !DEBUG && !BEAM_DIAGNOSTICS
        guard phase == .preview else { return }
        #endif
        guard let savedViews, !registrationInFlight,
              lastRegistrationCheck.map({ capture.timestamp - $0 >= 0.8 }) ?? true else { return }
        lastRegistrationCheck = capture.timestamp
        registrationInFlight = true
        let revision = captureTracking.revision
        registrationQueue.async { [weak self, weak preview] in
            let transform = savedViews.register(capture)
            DispatchQueue.main.async { [weak self, weak preview] in
                guard let self, let preview, self.preview === preview,
                      self.phase == .preview || self.phase == .recording else { return }
                self.registrationInFlight = false
                guard self.searchingSavedFrames, self.captureTracking.revision == revision,
                      self.captureTracking.requiresVerification, let transform else {
                    self.registrationCandidate = nil
                    return
                }
                let camera = capture.cameraToWorld.columns.3
                let previous = self.registrationCandidate
                self.registrationCandidate = (revision, transform)
                guard let previous, previous.revision == revision,
                      BeamScanAlignment.registrationsAgree(previous.transform, transform, at: camera) else { return }
                if self.proposedRegistrationRevision == revision,
                   let existing = self.proposedTransform,
                   BeamScanAlignment.registrationsAgree(existing, transform, at: camera) { return }

                // Verify depth in the proposed archive coordinates before enabling recording.
                self.captureTracking.restartVerification()
                self.proposedTransform = transform
                self.hasTrackingAlignmentHint = false
                self.proposedRegistrationRevision = self.captureTracking.revision
            }
        }
    }

    private var hasFrameAlignmentProposal: Bool {
        proposedRegistrationRevision == captureTracking.revision
    }

    private func checkCaptureAlignment(_ capture: BeamCaptureFrame, archiveFromSession: simd_float4x4,
                                       preview: BeamMetalSavedScanView) {
        guard captureTracking.requiresVerification, captureTracking.canVerify, !alignmentCheckInFlight,
              continuation?.needsRelocalization != true || hasTrackingAlignmentHint || hasFrameAlignmentProposal,
              !coverageRefreshInFlight, !coverageUnavailable, !savedCoverage.blocks.isEmpty,
              lastAlignmentCheck.map({ capture.timestamp - $0 >= 0.35 }) ?? true else { return }
        lastAlignmentCheck = capture.timestamp
        let evidence = capture.withDepth { depth -> BeamSurfaceVisibility.LiveView? in
            guard let depth else { return nil }
            let live = capture.geometry(for: depth)
            let geometry = BeamLiDARGeometry(intrinsics: live.intrinsics, imageSize: live.imageSize,
                                             depthSize: live.depthSize, cameraToWorld: archiveFromSession * live.cameraToWorld)
            return BeamSurfaceVisibility.LiveView(geometry, depth: depth, filter: filter)
        }
        guard let evidence else {
            captureTracking.rejectAlignment()
            return
        }
        alignmentCheckInFlight = true
        let blocks = savedCoverage.blocks
        let revision = captureTracking.revision
        let usingFrameProposal = hasFrameAlignmentProposal
        let captureTime = capture.timestamp
        let sessionID = captureCoordinator.session
        let cameraInSession = capture.cameraToWorld
        coverageQueue.async { [weak self, weak preview] in
            let refinement = evidence.refinedPose(against: blocks)
            let correction = refinement.flatMap {
                BeamScanAlignment.gravityAligned($0 * cameraInSession.inverse, at: cameraInSession.columns.3)
            }
            let matches = correction != nil || evidence.agreesWithRecordedCoverage(blocks,
                                                                                  requiresIndependentGeometry: !usingFrameProposal)
            let candidate = correction ?? archiveFromSession
            DispatchQueue.main.async { [weak self, weak preview] in
                guard let self, let preview, self.preview === preview,
                      self.phase == .preview || self.phase == .recording else { return }
                self.alignmentCheckInFlight = false
                guard self.captureTracking.revision == revision, self.captureCoordinator.session == sessionID,
                      !self.captureCoordinator.waitingForPhoto else { return }
                self.captureTracking.verifyAlignment(.init(timestamp: captureTime, revision: revision,
                                                          archiveFromSession: candidate, camera: cameraInSession.columns.3,
                                                          depthConfirmed: matches))
                guard self.captureTracking.isReady else { return }
                let wasCold = self.continuation?.needsRelocalization == true
                if self.continuation == nil, let url = self.store?.url {
                    self.continuation = Continuation(url: url)
                }
                self.continuation?.archiveFromSession = candidate
                self.continuation?.needsRelocalization = false
                self.coveragePrepared = true
                self.telemetry(wasCold ? "continuation_aligned" : "capture_alignment_restored", fields: [
                    "mode": usingFrameProposal ? "rgbd_depth" : "tracking_depth",
                    "depth_refined": correction != nil
                ])
                self.registrationLoad?.cancel()
                self.registrationLoad = nil
                self.searchingSavedFrames = false
                self.savedViews = nil
                self.registrationCandidate = nil
                self.proposedTransform = nil
                self.proposedRegistrationRevision = nil
                self.updateInterface()
            }
        }
    }

    private func refreshCoverage(around origin: SIMD3<Float>) {
        guard let map = livePointMap, !coverageRefreshInFlight, !coverageUnavailable,
              let block = BeamSpatialPointMap.blockID(origin), block != coverageRefreshBlock else { return }
        coverageRefreshBlock = block
        coverageRefreshInFlight = true
        coverageQueue.async { [weak self] in
            map.refresh(around: origin)
            let snapshot = map.workingSnapshot
            let unavailable = map.error != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.livePointMap === map, self.phase == .preview || self.phase == .recording else { return }
                self.coverageRefreshInFlight = false
                self.savedCoverage = snapshot
                self.coverageUnavailable = unavailable
                if unavailable { self.updateInterface() }
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if phase == .home { releaseCaptureSession(reason: "memory_pressure") }
    }

    @objc private func willResignActive() {
        retainedWorld = nil
        if phase == .home { releaseCaptureSession(reason: "inactive") }
        stopCapture(openArchive: false)
    }

    private func takeDetailPhoto() {
        guard let session, let current = session.currentFrame, let destination = store?.url else { return }
        let ready = canTakePhoto
        guard let request = captureCoordinator.beginPhoto(ready: ready, revision: captureTracking.revision) else { return }
        lastDiskCheck = nil
        animatePhotoShutter()
        updateInterface()

        let transform = continuation?.archiveFromSession ?? matrix_identity_float4x4
        let queue = detailPhotoQueue
        let received: (ARFrame?, Error?) -> Void = { [weak self] frame, _ in
            guard let frame, let pose = BeamScanStore.archivePose(transform * frame.camera.transform) else {
                DispatchQueue.main.async { self?.finishDetailPhoto(request, saved: false) }
                return
            }
            let pixels = frame.capturedImage
            let timestamp = frame.timestamp
            let referenceSize = frame.camera.imageResolution
            let sx = Float(CVPixelBufferGetWidth(pixels)) / Float(referenceSize.width)
            let sy = Float(CVPixelBufferGetHeight(pixels)) / Float(referenceSize.height)
            let k = frame.camera.intrinsics.columns
            let intrinsics = [k.0.x * sx, 0, 0, 0, k.1.y * sy, 0, k.2.x * sx, k.2.y * sy, 1]
            queue.async {
                let data = try? BeamHEIFColorCodec().encodeDetail(pixels)
                let preview = data.flatMap { Self.detailPhotoThumbnail($0, pose: pose) }
                DispatchQueue.main.async {
                    guard let self, self.captureCoordinator.pending == request, self.store?.url == destination else { return }
                    guard self.captureCoordinator.accepts(request, revision: self.captureTracking.revision), self.captureTracking.isReady else {
                        self.finishDetailPhoto(request, saved: false)
                        return
                    }
                    do {
                        guard let data else { throw BeamHEIFColorCodec.CodecError.encodeFailed }
                        let photo = BeamScanStore.DetailPhoto(timestamp: timestamp, cameraToWorld: pose,
                                                             intrinsics: intrinsics, heic: data)
                        try photo.save(in: destination)
                        self.finishDetailPhoto(request, saved: true, thumbnail: preview)
                    } catch {
                        self.finishDetailPhoto(request, saved: false)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finishDetailPhoto(request, saved: false)
        }
        #if DEBUG || BEAM_DIAGNOSTICS
        // Exercise the same deadline and token invalidation as a missing camera callback.
        if ProcessInfo.processInfo.environment["BEAM_TEST_PHOTO_TIMEOUT"] == "1" { return }
        #endif
        if #available(iOS 26.0, *), let format = session.configuration?.videoFormat, torchDevice?.hasFlash == true {
            let settings = format.defaultPhotoSettings
            // The existing torch already lights the subject in On mode and in low-light Auto.
            settings.flashMode = flashlightMode == .auto && torchDevice?.isTorchActive == false ? .auto : .off
            session.captureHighResolutionFrame(using: settings, completion: received)
        } else if #available(iOS 16.0, *) {
            session.captureHighResolutionFrame(completion: received)
        } else {
            received(current, nil)
        }
    }

    private func openRecordingPhotos() {
        guard phase == .recording, hasDetailPhotos, presentedViewController == nil,
              let url = store?.url, let reader = try? BeamScanStore.Reader(url: url) else { return }
        let gallery = BeamScanPhotoGalleryController(reader: reader) { [weak self] in
            self?.showCompletedCapture()
        }
        let navigation = UINavigationController(rootViewController: gallery)
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
    }

    private func photoControlCenters() -> (camera: CGPoint, gallery: CGPoint) {
        let bounds = controls.view.bounds
        let leftToRight = view.effectiveUserInterfaceLayoutDirection == .leftToRight
        let inset = BeamActionButton.diameter / 2
        let galleryX = leftToRight ? bounds.minX + inset : bounds.maxX - inset
        return (controls.view.convert(CGPoint(x: bounds.midX, y: bounds.midY), to: view),
                controls.view.convert(CGPoint(x: galleryX, y: bounds.midY), to: view))
    }

    private func animatePhotoShutter() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let pulse = UIView(frame: CGRect(x: 0, y: 0, width: BeamActionButton.diameter, height: BeamActionButton.diameter))
        pulse.center = photoControlCenters().camera
        pulse.layer.cornerRadius = BeamActionButton.diameter / 2
        pulse.backgroundColor = UIColor.white.withAlphaComponent(0.65)
        pulse.isUserInteractionEnabled = false
        pulse.accessibilityElementsHidden = true
        view.addSubview(pulse)
        UIView.animate(withDuration: 0.20, animations: { pulse.alpha = 0 }) { _ in pulse.removeFromSuperview() }
    }

    nonisolated private static func detailPhotoThumbnail(_ data: Data, pose: [Float]) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 192
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail, scale: 1, orientation: BeamScanPhotoOrientation.uiImage(for: pose))
    }

    private func animatePhotoToGallery(_ image: UIImage) {
        guard !UIAccessibility.isReduceMotionEnabled, viewIfLoaded?.window != nil else { return }
        let centers = photoControlCenters()
        let snapshot = UIImageView(image: image)
        snapshot.bounds = CGRect(x: 0, y: 0, width: 96, height: 72)
        snapshot.center = CGPoint(x: centers.camera.x, y: centers.camera.y - 58)
        snapshot.layer.cornerRadius = 9
        snapshot.contentMode = .scaleAspectFill
        snapshot.clipsToBounds = true
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        view.addSubview(snapshot)
        UIView.animate(withDuration: 0.42, delay: 0, options: .curveEaseInOut, animations: {
            snapshot.center = centers.gallery
            snapshot.transform = CGAffineTransform(scaleX: 0.25, y: 0.25)
            snapshot.alpha = 0
        }) { _ in snapshot.removeFromSuperview() }
    }

    private func finishDetailPhoto(_ request: BeamCaptureCoordinator.PhotoToken, saved: Bool, thumbnail: UIImage? = nil) {
        guard let action = captureCoordinator.finishPhoto(request, saved: saved) else { return }
        telemetry("detail_photo", fields: ["saved": saved])
        if saved {
            hasDetailPhotos = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            UIAccessibility.post(notification: .announcement, argument: text("Detail Photo Saved"))
        }
        updateInterface()
        if case .stop(let photoFailed) = action {
            stopCapture(openArchive: true, photoFailed: photoFailed)
        } else if saved, let thumbnail {
            animatePhotoToGallery(thumbnail)
        } else if !saved && phase == .recording {
            notice(text("Could Not Save Detail Photo"))
        }
    }

    private func stopCapture(openArchive: Bool, returnToScan: Bool = false, photoFailed: Bool = false) {
        guard phase == .recording || phase == .preview else { return }
        guard case .stop(let cancelledPhoto) = captureCoordinator.requestStop(wait: openArchive) else {
            if captureHint.center != .unknown { captureHint.center = .unknown }
            captureMessage = text("Saving Last Detail Photo")
            updateInterface()
            return
        }
        hasDetailPhotos = false
        releaseTorch()
        telemetry("stop_begin", fields: ["recording": captureCoordinator.session.uuidString])
        guard let current = store else {
            let previousURL = continuationClose
            if returnToScan, let continuation,
               continuationReady, session?.currentFrame?.camera.trackingState.isNormal == true {
                retainedWorld = (continuation.url, continuation.archiveFromSession)
            }
            tearDownCapture()
            phase = .home
            updateInterface()
            if returnToScan, let previousURL {
                openNative(previousURL)
            }
            return
        }

        phase = .saving
        if captureHint.center != .unknown { captureHint.center = .unknown }
        captureMessage = NSLocalizedString("Saving Scan", comment: "")
        updateInterface()
        let token = UUID()
        stopToken = token
        let transform = continuation?.archiveFromSession ?? matrix_identity_float4x4
        let canKeepTracking = openArchive && captureTracking.isReady && session?.currentFrame?.camera.trackingState.isNormal == true
        if canKeepTracking {
            retainedWorld = (current.url, transform)
        }
        finishCapture(current, token: token, openArchive: openArchive, photoFailed: cancelledPhoto || photoFailed)
        if canKeepTracking, let session {
            saveCheckpoint(for: current.url, archiveFromSession: transform, token: token, session: session)
        } else {
            tearDownCapture(leaveCoverageToWriter: true)
            showSavedCaptureIfReady()
        }
    }

    private func tearDownCapture(leaveCoverageToWriter: Bool = false) {
        if !leaveCoverageToWriter { livePointMap?.stop() }
        if retainedWorld == nil {
            releaseCaptureSession(reason: "capture_ended")
        } else {
            session?.pause()
            telemetry("capture_session_paused")
        }
        store = nil
        continuation = nil
        continuationClose = nil
        registrationLoad?.cancel()
        registrationLoad = nil
        savedViews = nil
        searchingSavedFrames = false
        hasTrackingAlignmentHint = false
        frameRegistrationUnavailable = false
        registrationInFlight = false
        lastRegistrationCheck = nil
        registrationCandidate = nil
        proposedRegistrationRevision = nil
        proposedTransform = nil
        repairAttempted = false
        mapRepairInFlight = false
        pipeCapture = nil
        livePointMap = nil
        coverageRefreshBlock = nil
        coverageRefreshInFlight = false
        savedCoverage = BeamSpatialPointMap.Snapshot()
        coverageUnavailable = false
        coveragePrepared = false
        captureTracking = BeamCaptureTracking()
        lastAlignmentCheck = nil
        alignmentCheckInFlight = false
        latestPoints.removeAll()
        preview?.removeFromSuperview()
        preview = nil
        telemetry("stop_end")
    }

    private func finishCapture(_ current: BeamScanStore, token: UUID, openArchive: Bool, photoFailed: Bool) {
        let lowDisk = diskState == .stop
        let filter = filter
        let recording = captureCoordinator.session
        telemetry("save_begin")
        let backpressure = writerBackpressure
        let unavailable = unavailableFrames
        let unavailableReasons = self.unavailableReasons
        let rejected = backpressure + unavailable
        recordingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish Beam scan") { [weak self] in
            self?.endRecordingBackgroundTask()
        }
        current.finish { [weak self, pipeCapture, livePointMap] result in
            let reader = try? BeamScanStore.Reader(url: current.url)
            if case .success = result, let reader, let livePointMap, livePointMap.error == nil,
               let key = try? BeamGeometryKey.make(reader: reader, filter: filter) {
                try? livePointMap.seal(key.identifier, blocks: reader.summary.blockCount)
            }
            livePointMap?.stop()
            let archive = reader?.summary
            let url = (archive?.frameCount ?? 0) > 0 ? current.url : nil
            if let url {
                Task(priority: .utility) { _ = await BeamScanThumbnails.shared.image(for: url) }
            }
            let complete = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stopToken == token else { return }
                    self.endRecordingBackgroundTask()
                    self.telemetry("save_end", fields: ["recording": recording.uuidString,
                                                       "auto_open": openArchive && url != nil && rejected == 0 && !photoFailed,
                                                       "committed_blocks": archive?.blockCount ?? 0,
                                                       "committed_frames": archive?.frameCount ?? 0,
                                                       "archive_bytes": archive?.byteCount ?? 0,
                                                       "rejected_capture_attempts": rejected,
                                                       "writer_backpressure": backpressure,
                                                       "unavailable_frames": unavailable,
                                                       "unavailable_reasons": unavailableReasons])
                    let message: String?
                    if case .failure = result {
                        message = self.text(url == nil ? "Native Scan Could Not Be Saved" : "Native Scan Partially Saved")
                    } else if url == nil {
                        message = self.text("Native Scan Has No Committed Frames")
                    } else if rejected > 0 {
                        message = self.text("Native Scan Has Skipped Frames")
                    } else {
                        message = openArchive ? nil : self.text("Interrupted Native Scan Saved")
                    }
                    var notices = [message].compactMap { $0 }
                    if lowDisk { notices.append(self.text("Recording stopped due to low storage")) }
                    if photoFailed {
                        notices.append(self.text(url != nil && message == nil
                            ? "Scan saved. Last detail photo could not be saved." : "Could Not Save Detail Photo"))
                    }
                    self.captureSummary = (url, notices.isEmpty ? nil : notices.joined(separator: "\n"))
                    self.showSavedCaptureIfReady()
                }
            }
            if let pipeCapture {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stopToken == token else { return }
                    self.savingState?.update(self.text("Saving Detected Pipe Axes"))
                }
                let key = reader?.selectionKey == nil
                    ? archive?.coordinateFingerprint ?? url.flatMap { try? BeamNativeModel.geometryKey(for: $0).fingerprint }
                    : nil
                pipeCapture.finish(fingerprint: key, completion: complete)
            } else {
                complete()
            }
        }
    }

    private func showSavedCaptureIfReady() {
        guard phase == .saving, preview == nil, captureSummary != nil else { return }
        stopToken = nil
        phase = .home
        updateInterface()
        showCompletedCapture()
    }

    private func releaseCaptureSession(reason: String) {
        releaseTorch()
        retainedWorld = nil
        guard session != nil else { return }
        session?.delegate = nil
        session?.pause()
        session = nil
        telemetry("capture_session_released", fields: ["reason": reason])
    }

    private func saveCheckpoint(for url: URL, archiveFromSession: simd_float4x4, token: UUID, session: ARSession) {
        checkpointAttempt = token
        telemetry("checkpoint_requested", fields: [
            "mapping_status": session.currentFrame?.worldMappingStatus.rawValue ?? -1
        ])
        let conclude = { [weak self] in
            guard let self, self.checkpointAttempt == token else { return }
            self.checkpointAttempt = nil
            self.tearDownCapture(leaveCoverageToWriter: true)
            self.showSavedCaptureIfReady()
        }
        // ARKit needs the running session for this snapshot. Keep Stop responsive even if it cannot supply one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: conclude)
        session.getCurrentWorldMap { [weak self] map, error in
            DispatchQueue.main.async {
                guard let self, self.checkpointAttempt == token else { return }
                if let map {
                    self.telemetry("checkpoint_available", fields: ["feature_points": map.rawFeaturePoints.points.count])
                    // Mesh and plane anchors are reconstructed on the next pass and are not needed for relocalization.
                    map.anchors.removeAll()
                    self.fileQueue.async {
                        do {
                            try BeamScanCheckpoint.save(map, archiveFromSession: archiveFromSession, in: url)
                        } catch {
                            NSLog("Beam could not save the scan checkpoint: %@", error.localizedDescription)
                        }
                        DispatchQueue.main.async(execute: conclude)
                    }
                } else {
                    if let error { NSLog("Beam could not acquire the scan checkpoint: %@", error.localizedDescription) }
                    conclude()
                }
            }
        }
    }

    private func endRecordingBackgroundTask() {
        guard recordingBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recordingBackgroundTask)
        recordingBackgroundTask = .invalid
    }

    @objc private func showCompletedCapture() {
        guard let result = captureSummary, presentedViewController == nil,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else { return }
        captureSummary = nil
        if let message = result.message {
            let dialog = UIAlertController(title: text("Native Recording Result"), message: message, preferredStyle: .alert)
            dialog.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .cancel) { [weak self] _ in
                self?.releaseCaptureSession(reason: "scan_not_opened")
            })
            if let url = result.url {
                dialog.addAction(UIAlertAction(title: text("Open Scan"), style: .default) { [weak self] _ in
                    self?.openNative(url)
                })
            }
            present(dialog, animated: true)
        } else if let url = result.url {
            openNative(url, recording: captureCoordinator.session)
        }
    }

    private func checkCaptureSpace(_ capture: BeamCaptureFrame) {
        guard !diskCheckInFlight, let url = store?.url,
              lastDiskCheck.map({ capture.timestamp - $0 >= 1 }) ?? true else { return }
        lastDiskCheck = capture.timestamp
        diskCheckInFlight = true
        let sessionID = captureCoordinator.session
        let bytes = CVPixelBufferGetDataSize(capture.capturedImage)
            + (capture.depthMap.map { CVPixelBufferGetDataSize($0) } ?? 0)
            + (capture.confidenceMap.map { CVPixelBufferGetDataSize($0) } ?? 0)
        let photoBytes = captureCoordinator.pending == nil ? 0 : BeamScanStore.DetailPhoto.maximumBytes
        fileQueue.async { [weak self] in
            let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            let index = url.appendingPathComponent("index.json")
            let size = try? index.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let reserve = BeamStorageMaintenance.CaptureReserve(frameBytes: Int64(bytes), indexBytes: Int64(size ?? 0),
                                                                photoBytes: Int64(photoBytes))
            var capacity = available.map(Int64.init)
            #if DEBUG || BEAM_DIAGNOSTICS
            if photoBytes != 0 && ProcessInfo.processInfo.environment["BEAM_TEST_LOW_DISK_ON_PHOTO"] == "1" {
                capacity = 0
            }
            #endif
            let state = reserve.state(available: capacity)
            DispatchQueue.main.async {
                guard let self, self.phase == .recording, self.captureCoordinator.session == sessionID else { return }
                self.diskCheckInFlight = false
                self.diskState = state
                if state == .stop { self.stopCapture(openArchive: false) }
            }
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard session === self.session, (phase == .preview || phase == .recording), let preview,
              let rotation = view.window?.windowScene?.interfaceOrientation, rotation != .unknown,
              view.bounds.width > 0, view.bounds.height > 0 else { return }
        updateAutomaticTorch(from: frame)
        #if DEBUG || BEAM_DIAGNOSTICS
        let started = ProcessInfo.processInfo.systemUptime
        #endif
        let capture = BeamCaptureFrame(frame: frame)
        let wasReady = captureTracking.isReady
        let wasVerifying = captureTracking.requiresVerification
        let relocalizing: Bool, excessiveMotion: Bool
        if case .limited(.relocalizing) = frame.camera.trackingState { relocalizing = true } else { relocalizing = false }
        if case .limited(.excessiveMotion) = frame.camera.trackingState { excessiveMotion = true } else { excessiveMotion = false }
        captureTracking.observe(at: capture.timestamp, pose: capture.cameraToWorld, normal: capture.isTrackingNormally,
                                anchored: continuation != nil,
                                relocalizing: relocalizing)
        if !wasVerifying && captureTracking.requiresVerification { telemetry("capture_alignment_lost") }
        if wasReady != captureTracking.isReady || wasVerifying != captureTracking.requiresVerification {
            updateInterface()
        }
        let poseReady = captureTracking.isReady
        let movingTooFast = phase == .recording && capturePace.observe(at: capture.timestamp,
            pose: capture.isTrackingNormally && !captureTracking.requiresVerification ? capture.cameraToWorld : nil,
            excessiveMotion: excessiveMotion)
        let hidesPaceWarning = !movingTooFast
        if paceControl.view.isHidden != hidesPaceWarning {
            paceControl.view.isHidden = hidesPaceWarning
            telemetry("capture_pace_warning", fields: ["visible": movingTooFast])
        }
        let archiveFromSession = hasFrameAlignmentProposal ? (proposedTransform ?? recordedTransform) : recordedTransform
        let position = archiveFromSession * capture.cameraToWorld.columns.3
        let origin = SIMD3(position.x, position.y, position.z)
        latestArchivePosition = origin
        if captureTracking.requiresVerification && coverageUnavailable && !repairAttempted { repairCoverage() }
        #if DEBUG || BEAM_DIAGNOSTICS
        if phase == .recording, captureTracking.requiresVerification, !captureCoordinator.waitingForPhoto,
           !searchingSavedFrames, let url = store?.url, BeamPoseRefinement.isAvailable {
            startFrameRegistration(for: url, preview: preview)
        }
        #endif
        if captureTracking.canVerify, captureTracking.requiresVerification, searchingSavedFrames {
            checkSavedFrames(capture, preview: preview)
        }
        if phase == .preview, let continuation, captureTracking.canVerify {
            if continuation.needsRelocalization == false || hasTrackingAlignmentHint || hasFrameAlignmentProposal {
                restoreCoverage(for: continuation.url, around: origin)
            }
        }
        let renderDue = previousRenderTimestamp.map { frame.timestamp - $0 >= 1.0 / 32 } ?? true
        if phase == .recording, !captureCoordinator.waitingForPhoto {
            checkCaptureSpace(capture)
        }
        var admission: BeamScanStore.Admission?
        if phase == .recording, !captureCoordinator.waitingForPhoto, poseReady, capture.depthMap != nil {
            admission = store?.offerStatus(capture, archiveFromSession: archiveFromSession) { reason in
                self.unavailableReasons[reason, default: 0] += 1
            }
            switch admission {
            case .accepted: captureTracking.acceptedRecordingFrame()
            case .backpressure: writerBackpressure += 1
            case .unavailable: unavailableFrames += 1
            default: break
            }
        }
        #if DEBUG || BEAM_DIAGNOSTICS
        if phase == .recording, let trace = BeamScanTelemetry.shared {
            let status = admission.map { String(describing: $0) } ??
                (captureCoordinator.waitingForPhoto ? "waiting" : poseReady ? "no_depth" : "tracking")
            trace.admission(recording: captureCoordinator.session, revision: captureTracking.revision,
                            timestamp: capture.timestamp, position: poseReady && capture.isTrackingNormally ? origin : nil,
                            status: status, queued: store?.queuedFrames)
            candidatePolicy.observe(capture, recording: captureCoordinator.session, revision: captureTracking.revision,
                                    tracking: poseReady && capture.isTrackingNormally, status: status,
                                    queued: store?.queuedFrames, diskNormal: diskState == .normal, trace: trace)
        }
        defer { BeamScanTelemetry.shared?.capture(seconds: ProcessInfo.processInfo.systemUptime - started) }
        #endif
        guard renderDue else { return }
        previousRenderTimestamp = frame.timestamp
        if (phase == .recording || coveragePrepared), captureTracking.canVerify {
            refreshCoverage(around: origin)
            checkCaptureAlignment(capture, archiveFromSession: archiveFromSession, preview: preview)
        }
        // Admission, recovery and coverage above always use the original cadence.
        // Only the optional diagnostic A/B arm may omit a display submission.
        #if DEBUG || BEAM_DIAGNOSTICS
        let drawPreview = previewCadence.shouldDraw(at: capture.timestamp, thermal: ProcessInfo.processInfo.thermalState)
        #else
        let drawPreview = true
        #endif
        if !poseReady {
            latestPoints.removeAll(keepingCapacity: true)
            previousPointTimestamp = nil
        } else if drawPreview, overlay == .frame,
                  previousPointTimestamp.map({ capture.timestamp - $0 >= 1.0 / 15 }) ?? true {
            previousPointTimestamp = capture.timestamp
            latestPoints = capture.makePointCloud(filter: filter, hidingIsolatedPoints: true)
            pointRevision &+= 1
        }
        if phase == .recording, memorySampleTime.map({ capture.timestamp - $0 >= 0.5 }) ?? true {
            memorySampleTime = capture.timestamp
            let room = os_proc_available_memory() / (1024 * 1024)
            let warning = room < 400 ? room : nil
            if warning != memoryReserveMB { memoryReserveMB = warning; updateInterface() }
        }
        let hasDepth = capture.depthMap != nil && capture.confidenceMap != nil
        let aligned = continuationReady
        let mapReady = aligned && !coverageUnavailable
        let canGuide = mapReady && hasDepth
        // Wait for the working set at the new location before labelling its surfaces as missing.
        let restoringBlocks = coverageRefreshInFlight && savedCoverage.archivedPointCount > 0
        let behind = phase == .recording && savedCoverage.publishedBlocks != committedCoverageBlocks
        let showsCoverage = canGuide && !restoringBlocks && !behind
        let priority: String?
        if phase == .recording, captureCoordinator.waitingForPhoto {
            priority = text("Saving Last Detail Photo")
        } else if mapRepairInFlight {
            priority = text("Restoring Saved Coverage")
        } else if coverageUnavailable && captureTracking.requiresVerification {
            priority = text("Cannot restore coverage. Retry or close the scan.")
        } else if phase == .recording, captureTracking.requiresVerification {
            priority = text("Recording Paused for Alignment")
        } else if phase == .recording, diskState == .warning {
            priority = text("Low storage. Finish recording soon.")
        } else if !aligned {
            priority = phase == .preview ? previewMessage(tracking: captureTracking.canVerify)
                                        : NSLocalizedString("Tracking not available", comment: "")
        } else if coverageUnavailable {
            priority = text("Saved Coverage Unavailable")
        } else {
            priority = nil
        }
        let viewProjection = frame.camera.projectionMatrix(for: rotation, viewportSize: view.bounds.size,
                                                            zNear: 0.05, zFar: 50) * frame.camera.viewMatrix(for: rotation)
        let inverse = frame.displayTransform(for: rotation, viewportSize: view.bounds.size).inverted()
        let uvs = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1), .zero, CGPoint(x: 1, y: 0)].map { uv in
            let image = uv.applying(inverse)
            return SIMD2(Float(image.x), Float(image.y))
        }
        // Session warnings bypass text stabilization. Map lag affects rendering immediately,
        // but should not make the guidance banner blink on every published block.
        if guidanceRevision != captureTracking.revision || priority != nil {
            guidanceRevision = captureTracking.revision
            lastGuidanceTime = nil
            guidance = .init()
            if captureHint.center != .unknown { captureHint.center = .unknown }
        }
        if let priority {
            if priority != captureMessage { captureMessage = priority }
        } else if lastGuidanceTime.map({ capture.timestamp < $0 || capture.timestamp - $0 >= 0.075 }) ?? true {
            lastGuidanceTime = capture.timestamp
            let current: BeamCoverageStatus
            if !hasDepth {
                current = .noDepth
            } else if !showsCoverage {
                current = .updating
            } else {
                current = BeamCoverageGuidance.sample(capture, uvs: uvs, filter: filter, archiveFromSession: archiveFromSession,
                    snapshot: savedCoverage, revision: captureTracking.revision, mapRevision: guidanceRevision,
                    committedBlocks: phase == .recording ? committedCoverageBlocks : savedCoverage.publishedBlocks,
                    refreshing: restoringBlocks, viewProjection: viewProjection, viewport: preview.drawableSize)
            }
            let cue = guidance.observe(current, recording: captureCoordinator.session, at: capture.timestamp)
            if captureHint.center != cue { captureHint.center = cue }
            let message: String
            switch cue {
            case .updating: message = text("Updating Coverage")
            case .noDepth: message = text("Depth guidance unavailable")
            default: message = text("Violet marks areas still to scan.")
            }
            if message != captureMessage { captureMessage = message }
            #if DEBUG || BEAM_DIAGNOSTICS
            if phase == .recording, BeamCapturePolicy.enabled {
                BeamScanTelemetry.shared?.mark("coverage_hint_sample", [
                    "camera_s": capture.timestamp, "input": String(describing: current),
                    "displayed": String(describing: cue), "recording": captureCoordinator.session.uuidString
                ])
            }
            #endif
        }
        // Text hints and storage warnings retain the same sampling opportunities.
        #if DEBUG || BEAM_DIAGNOSTICS
        guard drawPreview else { return }
        #endif
        let mapToSession = simd_inverse(archiveFromSession)
        let coverageWindow = showsCoverage ? savedCoverage.coverageWindow : nil
        let archiveFromImageDepth = archiveFromSession * capture.cameraToWorld
            * BeamLiDARGeometry.cameraFromImageDepth(intrinsics: capture.intrinsics, imageSize: capture.imageSize)
        #if DEBUG || BEAM_DIAGNOSTICS
        preview.diagnosticFrame = phase == .recording ? BeamScanTelemetry.Draw(recording: captureCoordinator.session,
            revision: captureTracking.revision, timestamp: capture.timestamp,
            coverage: showsCoverage ? savedCoverage.publishedBlocks : nil) : nil
        #endif
        preview.drawLiDAR(image: capture.capturedImage, uvs: uvs,
                          points: overlay == .frame ? latestPoints : [], revision: pointRevision,
                          mapBlocks: mapReady ? savedCoverage.blocks : nil,
                          mapToSession: mapToSession,
                          viewProjection: viewProjection,
                          showMesh: overlay == .mesh && poseReady,
                          showMap: overlay == .map,
                          liveDepth: mapReady ? capture.depthMap : nil,
                          liveConfidence: mapReady ? capture.confidenceMap : nil,
                          coverageFilter: filter, showsUnrecordedCoverage: showsCoverage,
                          coverageWindow: coverageWindow, archiveFromImageDepth: archiveFromImageDepth,
                          marks: BeamMetalMarks())
        #if DEBUG || BEAM_DIAGNOSTICS
        if measuresCoverageForTesting, coverageProbeTime.map({ capture.timestamp - $0 >= 0.5 }) ?? true {
            coverageProbeTime = capture.timestamp
            let reading: String? = showsCoverage ? capture.withDepth { depth in
                guard let depth else { return nil }
                return BeamCoverageProbe.sample(depth: depth, geometry: capture.geometry(for: depth), uvs: uvs,
                                                filter: filter, blocks: savedCoverage.blocks,
                                                archiveFromSession: archiveFromSession).reading
            } : nil
            if reading != captureHint.coverageProbeValue { captureHint.coverageProbeValue = reading }
        }
        BeamScanTelemetry.shared?.refreshBuffers {
            var buffers = preview.diagnosticBuffers
            buffers.spatialMapArchivedPoints = savedCoverage.archivedPointCount
            buffers.spatialMapWorkingBlocks = savedCoverage.blocks.count
            buffers.pointMapBufferBytes = savedCoverage.workingBytes
            buffers.previewPointBufferBytes = latestPoints.capacity * MemoryLayout<BeamMetalPoint>.stride
            return buffers
        }
        #endif
    }

    private func previewMessage(tracking: Bool) -> String {
        if let continuation {
            if coverageUnavailable { return text("Saved Coverage Unavailable") }
            if frameRegistrationUnavailable && !hasTrackingAlignmentHint {
                return text("Automatic Scan Alignment Unavailable")
            }
            if continuation.needsRelocalization || captureTracking.requiresVerification {
                return text("Return to a Previously Scanned Area")
            }
            if tracking {
                if !coveragePrepared { return text("Restoring Saved Coverage") }
                if coverageUnavailable { return text("Saved Coverage Unavailable") }
                return text("Scan Aligned and Ready")
            }
        }
        return tracking ? "" : NSLocalizedString("Tracking not available", comment: "")
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { updateAnchors(anchors, from: session) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { updateAnchors(anchors, from: session) }
    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        guard session === self.session else { return }
        preview?.removeLiveMesh(anchors: anchors)
    }
    private func updateAnchors(_ anchors: [ARAnchor], from session: ARSession) {
        guard session === self.session, overlay == .mesh else { return }
        preview?.updateLiveMesh(anchors: anchors)
    }
    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        guard session === self.session else { return }
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.mark("tracking", ["state": String(describing: camera.trackingState)])
        #endif
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guard session === self.session else { return }
        retainedWorld = nil
        if phase == .home { releaseCaptureSession(reason: "interrupted") }
        telemetry("capture_interrupted")
        stopCapture(openArchive: false)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard session === self.session else { return }
        if phase == .home { releaseCaptureSession(reason: "session_error") }
        let failure = error as NSError
        telemetry("capture_failed", fields: ["error_domain": failure.domain, "error_code": failure.code])
        let showingPreview = phase == .preview
        stopCapture(openArchive: false)
        if showingPreview { notice(error.localizedDescription) }
    }

    private func showLibrary() {
        guard phase == .home, presentedViewController == nil else { return }
        let directory = BeamScanLibraryImport.nativeDirectory(in: documents)
        let library = BeamLibraryView(files: BeamLibraryFiles(directory: directory),
                                      close: { [weak self] in self?.dismiss(animated: true) },
                                      importScan: { [weak self] onImport in self?.pickImport(onImport: onImport) },
                                      open: { [weak self] url in
                                          self?.telemetry("library_open_requested")
                                          self?.afterDismiss { $0.openNative(url) }
                                      },
                                      share: { [weak self] url in
                                          guard let self, let library = self.presentedViewController else { return }
                                          self.share(url, from: library)
                                      })
        present(UIHostingController(rootView: library), animated: true)
    }

    private func afterDismiss(_ action: @escaping (BeamNativeWorkspaceController) -> Void) {
        dismiss(animated: true) { [weak self] in
            if let self { action(self) }
        }
    }

    private func openNative(_ url: URL, recording: UUID? = nil) {
        guard phase == .home, presentedViewController == nil,
              url.pathExtension.lowercased() == BeamScanStore.pathExtension else { return }
        do {
            let reader = try BeamScanStore.Reader(url: url)
            guard reader.summary.frameCount > 0 else {
                throw BeamScanStore.StoreError.invalidIndex
            }
            let viewer = try BeamNativeScanViewController(url: url, reader: reader, filter: Self.depthFilter(),
                                                          onClose: { [weak self] in
                guard let self, self.retainedWorld?.url == url else { return }
                self.releaseCaptureSession(reason: "scan_closed")
            }) { [weak self] in
                self?.openCamera(continuing: Continuation(url: url))
            }
            #if DEBUG || BEAM_DIAGNOSTICS
            viewer.recordingToPresent = recording
            #endif
            viewer.modalPresentationStyle = .fullScreen
            present(viewer, animated: true)
        } catch {
            if retainedWorld?.url == url { releaseCaptureSession(reason: "scan_open_failed") }
            notice(text("Could Not Display Native Scan"))
        }
    }

    private func pickImport(onImport: @escaping () -> Void) {
        guard libraryProgress == nil,
              let library = presentedViewController as? UIHostingController<BeamLibraryView>,
              library.presentedViewController == nil else { return }
        let scanType = UTType(exportedAs: "ru.solovev.beam.scan", conformingTo: .package)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [scanType], asCopy: false)
        picker.delegate = self
        onLibraryImport = onImport
        library.present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onLibraryImport = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let onImport = onLibraryImport
        onLibraryImport = nil
        guard let source = urls.first, let onImport,
              let library = presentedViewController as? UIHostingController<BeamLibraryView> else { return }
        let start = { [weak self, weak library] in
            guard let self, let library else { return }
            self.importScan(from: source, into: library, onImport: onImport)
        }
        if library.presentedViewController === controller {
            controller.dismiss(animated: true, completion: start)
        } else {
            start()
        }
    }

    private func importScan(from source: URL, into library: UIViewController, onImport: @escaping () -> Void) {
        guard libraryProgress == nil, presentedViewController === library,
              library.presentedViewController == nil else { return }
        let progress = Progress(totalUnitCount: 1)
        libraryProgress = progress
        let state = BeamOperationState(title: text("Import Scan"), detail: text("Copying Scan"))
        let alert = state.modal(for: progress)
        let documents = documents
        library.present(alert, animated: true) { [weak self, weak library] in
            self?.fileQueue.async {
                let result = Result {
                    try BeamScanLibraryImport.copy(from: source, to: documents, progress: progress) { phase in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.libraryProgress === progress else { return }
                            switch phase {
                            case .copying(.copying(let blocks, let total)):
                                state.update(String(format: self.text("Copying blocks (%ld of %ld)"), blocks, total),
                                             fraction: Double(blocks) / Double(total))
                            case .copying(.validating): state.update(self.text("Validating Scan Archive"))
                            case .annotations: state.update(self.text("Importing Scan Annotations"))
                            }
                        }
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.libraryProgress = nil
                    guard let library, self.presentedViewController === library else { return }
                    let complete = {
                        switch result {
                        case .success: onImport()
                        case .failure(let error):
                            if !progress.isCancelled { self.notice(error.localizedDescription, from: library) }
                        }
                    }
                    if library.presentedViewController === alert { alert.dismiss(animated: true, completion: complete) }
                    else { complete() }
                }
            }
        }
    }

    private func share(_ url: URL, from owner: UIViewController? = nil) {
        let presenter = owner ?? self
        guard presenter.presentedViewController == nil else { return }
        if url.pathExtension.lowercased() == BeamScanStore.pathExtension {
            fileQueue.async { [weak self, weak presenter] in
                let result = Result { try BeamPipeAnnotationStore(scan: url).prepareForSharing() }
                DispatchQueue.main.async { [weak self, weak presenter] in
                    guard let self, let presenter, self.phase == .home,
                          presenter === self || self.presentedViewController === presenter,
                          presenter.presentedViewController == nil else { return }
                    switch result {
                    case .success: self.presentShareSheet(for: url, from: presenter)
                    case .failure(let error): self.notice(error.localizedDescription, from: presenter)
                    }
                }
            }
        } else {
            presentShareSheet(for: url, from: presenter)
        }
    }

    private func presentShareSheet(for url: URL, from presenter: UIViewController) {
        guard let anchor = presenter.viewIfLoaded else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = anchor
        sheet.popoverPresentationController?.sourceRect = CGRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 1, height: 1)
        presenter.present(sheet, animated: true)
    }

    private func notice(_ message: String, from owner: UIViewController? = nil) {
        let presenter = owner ?? self
        guard presenter.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Beam", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .cancel))
        presenter.present(alert, animated: true)
    }

    private func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
    }

    private func telemetry(_ name: String, fields: [String: Any] = [:]) {
        #if DEBUG || BEAM_DIAGNOSTICS
        var fields = fields
        fields["live_view"] = overlay.rawValue
        BeamScanTelemetry.shared?.markMemory(name, fields)
        #endif
    }
}

private struct BeamNativeSettings: View {
    let close: () -> Void
    let shareDiagnostics: () -> Void
    let storage: BeamStorageMaintenance
    let applyAppearance: (BeamAppearance) -> Void
    @State private var storageUsage: BeamStorageMaintenance.Usage?
    @State private var confirmingCache = false
    @State private var clearingCache = false
    @State private var cacheStatus: String?
    @AppStorage(BeamAppearance.preferenceKey) private var appearance = BeamAppearance.system
    @AppStorage("HDMode") private var hd = false
    @AppStorage(BeamScanStore.compactColorPreference) private var compactColor = false
    @AppStorage("MaxDepth") private var maximumRange = 0.0
    @AppStorage("DepthConfidence") private var confidence = 1
    @AppStorage("MeasuringUnits") private var units = 0
    #if DEBUG || BEAM_DIAGNOSTICS
    @State private var diagnostics = BeamScanTelemetry.isEnabled
    #endif

    var body: some View {
        NavigationView {
            Form {
                Section(NSLocalizedString("Appearance", comment: "")) {
                    Picker(NSLocalizedString("Color Theme", value: "Theme", comment: ""), selection: $appearance) {
                        ForEach(BeamAppearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("beam.settings.appearance")
                    .accessibilityValue(appearance.title)
                    .onChange(of: appearance, perform: applyAppearance)
                }
                Section(NSLocalizedString("Capture Settings", comment: "")) {
                    Toggle(NSLocalizedString("High Resolution", comment: ""), isOn: $hd)
                    Toggle(isOn: $compactColor) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Compact Recording")
                            Text("Compresses color in new scans. Depth is saved losslessly.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("beam.settings.compactColor")
                    Picker(NSLocalizedString("Depth Confidence", comment: ""), selection: $confidence) {
                        Text(NSLocalizedString("All", comment: "")).tag(0)
                        Text(NSLocalizedString("Medium", comment: "")).tag(1)
                        Text(NSLocalizedString("High", comment: "")).tag(2)
                    }
                    Picker(NSLocalizedString("Maximum Depth", comment: ""), selection: $maximumRange) {
                        Text(NSLocalizedString("No Limit", comment: "")).tag(0.0)
                        ForEach([2.0, 3.0, 4.0, 5.0], id: \.self) { distance in
                            Text(Measurement(value: distance, unit: UnitLength.meters),
                                 format: .measurement(width: .abbreviated, usage: .asProvided))
                                .tag(distance)
                        }
                    }
                }
                Section(NSLocalizedString("Measure", comment: "")) {
                    Picker(NSLocalizedString("Measuring Units", comment: ""), selection: $units) {
                        Text(NSLocalizedString("Metric", comment: "")).tag(0)
                        Text(NSLocalizedString("Imperial", comment: "")).tag(1)
                    }
                }
                storageSection
                #if DEBUG || BEAM_DIAGNOSTICS
                DisclosureGroup(NSLocalizedString("Diagnostics", comment: "")) {
                    Toggle(NSLocalizedString("Record Logs for Two Hours", comment: ""), isOn: $diagnostics)
                        .onChange(of: diagnostics) { BeamScanTelemetry.setEnabled($0) }
                    Button(NSLocalizedString("Share Diagnostic Log", comment: ""), action: shareDiagnostics)
                }
                #endif
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(verbatim: "Beam " + version)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("beam.settings.version")
                }
            }
            .navigationTitle(NSLocalizedString("Settings", comment: ""))
            .task {
                let usage = await storage.usage()
                if !Task.isCancelled { storageUsage = usage }
            }
            .disabled(clearingCache)
            .overlay {
                if clearingCache {
                    BeamProgressCard(state: BeamOperationState(title: storageText("Clear Cache"),
                                                               detail: storageText("Removing Temporary Data")))
                        .padding(20)
                }
            }
            .alert(Text("Clear Cache?", tableName: "ScanLibrary"), isPresented: $confirmingCache) {
                Button(role: .destructive, action: clearCache) {
                    Text("Clear Cache", tableName: "ScanLibrary")
                }
                .accessibilityIdentifier("beam.settings.cache.confirm")
                Button(role: .cancel) {} label: { Text("Cancel", tableName: "ScanLibrary") }
                    .accessibilityIdentifier("beam.settings.cache.cancel")
            } message: {
                Text("Scan archives and prepared models are kept. Previews and capture coverage are rebuilt as needed.",
                     tableName: "ScanLibrary")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("Close", tableName: "ScanLibrary", comment: ""), action: close)
                        .accessibilityIdentifier("beam.settings.close")
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(clearingCache)
    }

    private var storageSection: some View {
        Section {
            if let storageUsage {
                storageRow("Saved Scan Data", bytes: storageUsage.scans, id: "scans")
                storageRow("Prepared Model Data", bytes: storageUsage.models, id: "models")
                storageRow("Reclaimable Cache", bytes: storageUsage.cleanable, id: "reclaimable")
                Button(role: .destructive) { confirmingCache = true } label: {
                    Text("Clear Cache", tableName: "ScanLibrary")
                }
                .disabled(storageUsage.cleanable == 0 || clearingCache)
                .accessibilityIdentifier("beam.settings.cache.clear")
                if let cacheStatus {
                    Text(verbatim: cacheStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("beam.settings.cache.result")
                }
            } else {
                Text("Measuring Storage", tableName: "ScanLibrary").foregroundStyle(.secondary)
            }
        } header: {
            Text("Storage", tableName: "ScanLibrary")
        }
    }

    private func storageRow(_ title: LocalizedStringKey, bytes: Int64, id: String) -> some View {
        HStack {
            Text(title, tableName: "ScanLibrary")
            Spacer()
            Text(bytes, format: .byteCount(style: .file))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("beam.settings.storage." + id)
    }

    private func clearCache() {
        guard !clearingCache else { return }
        clearingCache = true
        cacheStatus = nil
        Task { @MainActor in
            let result = await storage.clearCaches()
            storageUsage = result.usage
            let freed = result.removedBytes.formatted(.byteCount(style: .file))
            cacheStatus = String(format: storageText(result.hadErrors ? "Freed %@. Some files could not be cleared." : "Freed %@."), freed)
            clearingCache = false
        }
    }

    private func storageText(_ key: String) -> String { NSLocalizedString(key, tableName: "ScanLibrary", comment: "") }
}

private extension ARCamera.TrackingState {
    var isNormal: Bool {
        if case .normal = self { return true }
        return false
    }
}

enum BeamScanCheckpoint {
    struct Restored {
        let map: ARWorldMap
        let archiveFromSession: simd_float4x4
    }

    private struct Payload: Codable {
        let version: Int
        let worldMap: Data
        let archiveFromSession: [Float]
    }

    private static let limit = 32 * 1024 * 1024

    private static func file(in scan: URL) -> URL {
        scan.appendingPathComponent("world-map.beam")
    }

    static func exists(in scan: URL) -> Bool {
        guard let values = try? file(in: scan).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= limit else { return false }
        return true
    }

    static func save(_ map: ARWorldMap, archiveFromSession: simd_float4x4, in scan: URL) throws {
        guard let pose = BeamScanStore.archivePose(archiveFromSession) else { throw CocoaError(.fileWriteUnknown) }
        let bytes = try NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(Payload(version: 1, worldMap: bytes, archiveFromSession: pose))
        guard payload.count <= limit else { throw CocoaError(.fileWriteUnknown) }
        try payload.write(to: file(in: scan), options: .atomic)
    }

    static func load(from scan: URL) throws -> Restored {
        guard exists(in: scan) else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: file(in: scan), options: .mappedIfSafe)
        let payload = try PropertyListDecoder().decode(Payload.self, from: data)
        let p = payload.archiveFromSession
        guard payload.version == 1, p.count == 16, p.allSatisfy({ $0.isFinite }),
              abs(p[0] - p[10]) < 0.001, abs(p[2] + p[8]) < 0.001,
              abs(p[0] * p[0] + p[2] * p[2] - 1) < 0.001,
              abs(p[5] - 1) < 0.001, abs(p[15] - 1) < 0.001,
              [1, 3, 4, 6, 7, 9, 11].allSatisfy({ abs(p[$0]) < 0.001 }),
              let map = try NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: payload.worldMap) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Restored(map: map, archiveFromSession: simd_float4x4(columns: (
            SIMD4(p[0], p[1], p[2], p[3]), SIMD4(p[4], p[5], p[6], p[7]),
            SIMD4(p[8], p[9], p[10], p[11]), SIMD4(p[12], p[13], p[14], p[15])
        )))
    }

    static func copy(from source: URL, to destination: URL) throws {
        guard exists(in: source) else { return }
        try FileManager.default.copyItem(at: file(in: source), to: file(in: destination))
    }
}


/// iOS delivers the Selfie arrows as two short indirect taps near a screen corner.
/// The center button is a single long tap, and the rocker reports multiple touches.
private final class BeamSelfieCaptureGesture: UIGestureRecognizer {
    private let maximumTapDuration: TimeInterval = 0.12
    private let maximumGap: TimeInterval = 0.14
    private var tapBegan: TimeInterval?
    private var previousTapEnded: TimeInterval?

    func clearPendingTap() {
        tapBegan = nil
        previousTapEnded = nil
    }

    private func isNearCorner(_ touch: UITouch) -> Bool {
        guard let view else { return false }
        let point = touch.location(in: view)
        let bounds = view.bounds
        let tolerance: CGFloat = 5
        let x = min(abs(point.x - bounds.minX), abs(point.x - bounds.maxX))
        let y = min(abs(point.y - bounds.minY), abs(point.y - bounds.maxY))
        return x <= tolerance && y <= tolerance
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touches.count == 1, event.allTouches?.count == 1, let touch = touches.first,
              isNearCorner(touch) else {
            clearPendingTap()
            state = .failed
            return
        }
        tapBegan = touch.timestamp
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.contains(where: { !isNearCorner($0) }) {
            clearPendingTap()
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start = tapBegan, touches.count == 1, let touch = touches.first, isNearCorner(touch),
              touch.timestamp >= start, touch.timestamp - start <= maximumTapDuration else {
            clearPendingTap()
            state = .failed
            return
        }
        if let end = previousTapEnded, start > end, start - end <= maximumGap {
            clearPendingTap()
            state = .recognized
        } else {
            previousTapEnded = touch.timestamp
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        clearPendingTap()
        state = .failed
    }

    override func reset() {
        super.reset()
        tapBegan = nil
    }
}
