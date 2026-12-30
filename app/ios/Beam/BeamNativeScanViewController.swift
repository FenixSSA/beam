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

import MetalKit
import os
import SwiftUI
import CoreImage
import simd
import UIKit

/// Presents raw sensor samples and the reconstructed model in one metric coordinate system.
/// UIPanGestureRecognizer begins reporting translation after passing its recognition threshold.
private final class BeamViewerPanGesture: UIPanGestureRecognizer {
    private(set) var touchOrigin: CGPoint?
    var onTouchDown: ((CGPoint) -> Void)?
    var onTouchFinished: (() -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchOrigin == nil, touches.count == 1, let point = touches.first?.location(in: view) {
            touchOrigin = point
            onTouchDown?(point)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        onTouchFinished?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        onTouchFinished?()
    }

    override func reset() {
        super.reset()
        touchOrigin = nil
        onTouchFinished?()
    }
}

final class BeamNativeScanViewController: UIViewController, UIGestureRecognizerDelegate {
    private let scanURL: URL
    private var reader: BeamScanStore.Reader
    // Legacy previews retain their automatic model pipeline until the user chooses a shared trajectory.
    private var selectedTrajectory: BeamScanTrajectory?
    private var trajectory: BeamScanTrajectory { selectedTrajectory ?? .original }
    // An automatic or legacy OBJ can have its own registration. Its vertices
    // must not be recorded as samples of the original camera trajectory.
    private var measurementTrajectoryID: String {
        if showingModel && selectedTrajectory == nil { return "automatic-model" }
        return trajectory.identifier
    }
    private var geometryTitle: String {
        guard let selectedTrajectory else { return Self.text("Automatic") }
        return Self.text(selectedTrajectory.mode == .original ? "Original" : "Aligned with Model")
    }
    private let scanView: BeamMetalSavedScanView
    #if DEBUG || BEAM_DIAGNOSTICS
    var recordingToPresent: UUID? { didSet { if let recordingToPresent { scanView.recordingToPresent = recordingToPresent } } }
    #endif
    private let filter: BeamDepthFilter
    private let workQueue = DispatchQueue(label: "org.beam.native-view", qos: .userInitiated)
    private let status = UILabel()
    private let statusHint = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private var statusMessage: String? { didSet { refreshStatus() } }

    private func refreshStatus() {
        let pending = measurementStore?.hasPendingChanges == true
        var notice: String?
        if pending {
            notice = Self.text(measurementStore?.hasDraft == true
                               ? "Measurements saved in a local draft" : "Changes are only in memory")
        } else if let problem = measurementStore?.issue {
            notice = problem.localizedDescription
        }
        if notice == nil && supportMissing { notice = Self.text("Some source frames are unavailable. Measurements kept.") }
        status.accessibilityIdentifier = pending ? "beam.viewer.measurements.unsaved" : "beam.viewer.pipe.status"
        status.text = [notice, statusMessage].compactMap { $0 }.joined(separator: "\n")
        statusHint.isHidden = status.text?.isEmpty != false
    }
    private let operationCard = UIHostingController(rootView: AnyView(EmptyView()))
    private let viewMenu = UIButton(type: .system)
    private let photosButton = UIButton(type: .system)
    private let exportButton = UIButton(type: .system)
    private let instrumentControls = UIHostingController(rootView: AnyView(EmptyView()))
    private let sessionControls = UIHostingController(rootView: AnyView(EmptyView()))
    private let modelControl = UIHostingController(rootView: AnyView(EmptyView()))
    private var portraitConstraints: [NSLayoutConstraint] = []
    private var landscapeConstraints: [NSLayoutConstraint] = []
    private var usesLandscapeLayout = false
    private var instrumentHeight: CGFloat = 108
    private var sessionBottom: NSLayoutConstraint?
    private var needsInitialScene = true
    private var viewportSize = CGSize.zero
    private var showingModel = false
    private var hidesBackfaces = false
    private let onClose: (() -> Void)?
    private let onContinue: (() -> Void)?
    private var route: [SIMD4<Float>] = []
    private var showsRoute = true
    private var routeProgress = Progress(totalUnitCount: 1)
    private struct HistoryPreview: Equatable {
        let blocks: Range<Int>
        let title: String
    }
    private var historyPreview: HistoryPreview?
    private struct HistoryReturn {
        let page: Int
        let model: URL?
        let center: SIMD3<Float>
        let distance: Float
        let yaw: Float
        let pitch: Float
    }
    private var viewBeforeHistory: HistoryReturn?
    private var contours: BeamSavedContours?
    private var showsContours = false
    private var cleanModelPreview: BeamNativeModel.Preview?
    private var displayedCleanModel: URL?
    private var rejectedCleanModels: Set<URL> = []
    private var selectingPipe = false
    private var reviewingPipeAxes = false
    private var automaticPipeObjects = BeamLivePipeObservations.Snapshot()
    private var deletingPipeObjects = false
    private var pipeDeletionUndo: [BeamPipeNetwork] = []
    private enum PipeObject {
        case detectedAxis(Int), segment(UUID), detectedEquipment(String), equipment(UUID)
    }
    private var detectedProjectAxes: [Int: BeamLivePipeAlignment.Axis] = [:]
    private var pendingDetectedPipes: [BeamLivePipeTracker.Track] = []
    private var detectedAxisMarks: [SIMD4<Float>] = []
    private var detectedEquipment: [BeamPipeEquipment] = []
    private var pendingEquipment: [BeamPipeEquipment] = []
    private var reviewingEquipment = false
    private var equipmentCandidate: BeamPipeEquipment? {
        didSet { updateEquipmentMarks() }
    }
    private var equipmentMarks: [BeamMetalMark] = []
    private var pipeTopologyMarks: [BeamMetalMark] = []
    private var pipeCandidate: BeamPipeFitter.Fit? {
        didSet {
            if pipeCandidate == nil {
                pipeCandidateProjectAxis = nil
                pipeCandidateTrackID = nil
            }
        }
    }
    private var pipeCandidateProjectAxis: BeamLivePipeAlignment.Axis?
    private var pipeCandidateTrackID: Int?
    private var pipeNetwork = BeamPipeNetwork()
    private var pipeStore: BeamPipeAnnotationStore?
    private var pipeKey: BeamPipeGeometryKey?
    private var deletingMeasurement = false
    private var measurementDeletionUndo: [() -> Void] = []
    private typealias Measurement = BeamMeasurementStore.Measurement
    private typealias Origin = BeamMeasurementStore.PointOrigin
    private var draftStart: Origin?
    private var draftCorners: [Origin] = []
    private var supportMissing = false
    private var localDetail = false
    private var detailRequest: Progress?
    private var detailPose: simd_float4x4?
    private var eyeDomeLighting = false
    private var depthPicking = false
    private var pickProgress: Progress?
    private var supportCheck: Progress?
    // The index and all its patches are confined to workQueue.
    private var observationIndex: BeamObservationIndex?
    private var dragRollback: (() -> Void)?
    private struct MeasuredSection {
        let value: BeamPipeFitter.Section
        let origin: Origin
    }
    private var measurementStore: BeamMeasurementStore?
    private struct MeasuredArea {
        let points: [SIMD3<Float>]
        let result: BeamSurfaceArea.Measurement
        let origins: [Origin]
    }
    private var allMeasurements: [Measurement] = []
    private var allAreas: [MeasuredArea] = []
    private var allSections: [MeasuredSection] = []
    private static let sectionLabelOffset: Float = -28
    private var measurementMode: BeamMeasurementMode = .length
    private var areaDraft: [SIMD3<Float>] = []
    private enum DragTarget {
        case draftLength
        case length(Int, endpoint: Int?)
        case draftArea(Int)
        case area(Int, vertex: Int?)
        case section(Int)
    }
    private struct Drag {
        let id = UUID()
        let target: DragTarget
        let origins: [CGPoint]
        var desired = CGPoint.zero
        var submitted: CGPoint?
        var picking = false
        var ended = false
    }
    private var drag: Drag?
    private var armedDrag: Drag?
    private var loupe: (host: UIHostingController<BeamMeasurementLoupe>, surface: MTKView)?
    private var loupeAim: CGPoint?
    private var loupeRendering = false
    private var loupeNeedsRender = false
    private var loupeHasRendered = false

    private var progress: Progress?
    private static let wholeScan = -1
    private var pageNumber: Int?
    // One bounded point page can be uploaded again after an operation releases the Metal scene.
    private var pointPage: (number: Int, points: [BeamMetalPoint])?
    private var pageHasPoints = false
    private var measuring = false
    private var picking = false
    private var measurement: [SIMD3<Float>] = []
    private var center = SIMD3<Float>.zero
    private var distance: Float = 3
    private var yaw: Float = 0
    private var pitch: Float = 0.18

    init(url: URL, reader: BeamScanStore.Reader, filter: BeamDepthFilter,
         onClose: (() -> Void)? = nil,
         onContinue: (() -> Void)? = nil) throws {
        self.onClose = onClose
        self.onContinue = onContinue
        scanURL = url
        self.reader = reader
        self.filter = filter
        scanView = try BeamMetalSavedScanView(savedScanFrame: .zero)
        super.init(nibName: nil, bundle: nil)
        title = url.deletingPathExtension().lastPathComponent
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(url:reader:filter:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor { traits in
            let background = Self.background(for: traits.userInterfaceStyle)
            return UIColor(red: CGFloat(background.red), green: CGFloat(background.green),
                           blue: CGFloat(background.blue), alpha: 1)
        }
        if #available(iOS 17, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: BeamNativeScanViewController, _: UITraitCollection) in
                controller.drawScene()
            }
        }
        refreshCleanModelPreview()
        pipeStore = try? BeamPipeAnnotationStore(scan: scanURL)
        pipeKey = try? BeamNativeModel.geometryKey(for: scanURL)
        if let key = pipeKey {
            if let network = try? pipeStore?.loadNetwork(for: key) { pipeNetwork = network }
            refreshAutomaticPipeObjects()
            let store = BeamMeasurementStore(scan: scanURL, geometry: key)
            measurementStore = store
            if let saved = store.document {
                var table = (saved.origins ?? saved.anchors.map { Origin(position: $0) }).makeIterator()
                func readOrigin(_ point: SIMD3<Float>) -> Origin { table.next() ?? Origin(position: point) }
                allMeasurements = saved.lines.map { line in
                    var value = line
                    value.origins = [readOrigin(line.start), readOrigin(line.end)]
                    return value
                }
                allAreas = (saved.areas ?? []).compactMap { points in
                    let origins = points.map(readOrigin)
                    return BeamSurfaceArea.measure(points).map { MeasuredArea(points: points, result: $0, origins: origins) }
                }
                allSections = (saved.sections ?? []).map { MeasuredSection(value: $0, origin: readOrigin($0.center)) }
                checkMeasurementSupport()
            }
        }
        scanView.isUserInteractionEnabled = true
        scanView.accessibilityElementsHidden = false
        scanView.renderFailed = { [weak self] in
            self?.showStatus("Could Not Display Native Scan")
            #if DEBUG || BEAM_DIAGNOSTICS
            BeamScanTelemetry.shared?.markMemory("viewer_render_failed")
            #endif
        }

        let orbit = BeamViewerPanGesture(target: self, action: #selector(rotate(_:)))
        orbit.maximumNumberOfTouches = 1
        orbit.onTouchDown = { [weak self] point in self?.prepareMeasurementDrag(at: point) }
        orbit.onTouchFinished = { [weak self] in self?.hideMeasurementLoupe() }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panScan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.delegate = self
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(zoom(_:)))
        pinch.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(selectPoint(_:)))
        for gesture in [orbit, pan, pinch, tap] {
            scanView.addGestureRecognizer(gesture)
        }

        status.textColor = .label
        status.textAlignment = .center
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 0
        status.accessibilityIdentifier = "beam.viewer.pipe.status"
        statusHint.layer.cornerRadius = 16
        statusHint.clipsToBounds = true
        statusHint.isUserInteractionEnabled = false
        statusHint.isHidden = true
        statusHint.contentView.addSubview(status)
        status.translatesAutoresizingMaskIntoConstraints = false

        for child in [scanView, statusHint] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        installHeaderButton(viewMenu, symbol: "eye", label: NSLocalizedString("View", comment: ""), identifier: "beam.viewer.view")
        viewMenu.showsMenuAsPrimaryAction = true
        installHeaderButton(photosButton, symbol: "photo.on.rectangle", label: Self.text("Scan Photos"),
                            identifier: "beam.viewer.photos")
        photosButton.addTarget(self, action: #selector(openPhotos), for: .touchUpInside)
        installHeaderButton(exportButton, symbol: "square.and.arrow.up", label: NSLocalizedString("Export", comment: ""),
                            identifier: "beam.viewer.export")
        exportButton.showsMenuAsPrimaryAction = true
        let header = UINavigationBar()
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        header.standardAppearance = appearance
        header.compactAppearance = appearance
        header.scrollEdgeAppearance = appearance
        header.items = [UINavigationItem(title: title ?? "")]
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        let instruments = installControlHost(instrumentControls)
        let session = installControlHost(sessionControls)
        let model = installControlHost(modelControl)
        let operation = installControlHost(operationCard)
        operation.isHidden = true
        operation.isUserInteractionEnabled = false
        let safe = view.safeAreaLayoutGuide
        let hintContent = statusHint.contentView
        let sessionBottom = session.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -6)
        self.sessionBottom = sessionBottom

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safe.topAnchor),
            header.leadingAnchor.constraint(equalTo: photosButton.trailingAnchor, constant: 4),
            header.trailingAnchor.constraint(equalTo: exportButton.leadingAnchor, constant: -4),
            header.heightAnchor.constraint(equalToConstant: BeamActionButton.diameter + 12),
            viewMenu.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            viewMenu.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            photosButton.leadingAnchor.constraint(equalTo: viewMenu.trailingAnchor, constant: 6),
            photosButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            exportButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            exportButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            scanView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scanView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scanView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            operation.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            operation.centerYAnchor.constraint(equalTo: scanView.centerYAnchor),
            operation.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -32),
            instruments.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            instruments.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 9),
            sessionBottom,
            model.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            model.widthAnchor.constraint(lessThanOrEqualToConstant: 250),
            statusHint.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            statusHint.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 16),
            statusHint.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -16),
            statusHint.bottomAnchor.constraint(equalTo: model.topAnchor, constant: -12),
            status.leadingAnchor.constraint(equalTo: hintContent.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: hintContent.trailingAnchor, constant: -12),
            status.topAnchor.constraint(equalTo: hintContent.topAnchor, constant: 7),
            status.bottomAnchor.constraint(equalTo: hintContent.bottomAnchor, constant: -7)
        ])
        portraitConstraints = [
            scanView.topAnchor.constraint(equalTo: header.bottomAnchor),
            session.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            model.bottomAnchor.constraint(equalTo: session.topAnchor, constant: -14)
        ]
        landscapeConstraints = [
            scanView.topAnchor.constraint(equalTo: view.topAnchor),
            session.trailingAnchor.constraint(equalTo: exportButton.trailingAnchor),
            model.bottomAnchor.constraint(equalTo: session.bottomAnchor)
        ]
        NSLayoutConstraint.activate(portraitConstraints)
    }

    private func installHeaderButton(_ button: UIButton, symbol: String, label: String, identifier: String) {
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) { style = .glass() }
        else { style = .tinted() }
        style.cornerStyle = .capsule
        style.baseForegroundColor = .label
        style.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        style.contentInsets = .zero
        button.configuration = style
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: BeamActionButton.diameter),
            button.heightAnchor.constraint(equalTo: button.widthAnchor)
        ])
    }

    @objc private func openPhotos() {
        guard progress == nil, !picking, presentedViewController == nil else { return }
        let gallery = BeamScanPhotoGalleryController(reader: reader)
        let navigation = UINavigationController(rootViewController: gallery)
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
    }

    private func prepareControlHost(_ controller: UIHostingController<AnyView>) -> UIView {
        addChild(controller)
        let hostedView = controller.view!
        hostedView.backgroundColor = .clear
        if #available(iOS 16.0, *) { controller.sizingOptions = .intrinsicContentSize }
        return hostedView
    }

    private func installControlHost(_ controller: UIHostingController<AnyView>) -> UIView {
        let hostedView = prepareControlHost(controller)
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hostedView)
        controller.didMove(toParent: self)
        return hostedView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard needsInitialScene else { return }
        needsInitialScene = false
        loadRoute()
        loadPage(Self.wholeScan)
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        invalidateObservationIndex()
        pointPage = nil
    }

    override func viewWillDisappear(_ animated: Bool) {
        hideMeasurementLoupe()
        super.viewWillDisappear(animated)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let landscape = view.bounds.width > view.bounds.height
        if landscape != usesLandscapeLayout {
            NSLayoutConstraint.deactivate(usesLandscapeLayout ? landscapeConstraints : portraitConstraints)
            NSLayoutConstraint.activate(landscape ? landscapeConstraints : portraitConstraints)
            usesLandscapeLayout = landscape
            sessionBottom?.constant = landscape ? -14 : -6
        }
        let availableHeight = max(54, view.safeAreaLayoutGuide.layoutFrame.height - BeamActionButton.diameter - 26)
        if instrumentHeight != availableHeight {
            instrumentHeight = availableHeight
            updateControls()
        }
        let size = scanView.bounds.size
        guard size != viewportSize, size.width > 0, size.height > 0 else { return }
        viewportSize = size
        hideMeasurementLoupe()
        // Drawing can update UIKit subviews. Wait for the layout pass to finish.
        DispatchQueue.main.async { [weak self] in self?.drawScene() }
    }

    private static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
    }

    private func showStatus(_ key: String) {
        statusMessage = Self.text(key)
    }

    private func close() {
        if historyPreview != nil || viewBeforeHistory != nil {
            returnFromHistory()
        } else {
            close(completion: onClose)
        }
    }

    private func close(completion: (() -> Void)?) {
        if let store = measurementStore, store.hasPendingChanges {
            presentMeasurementRecovery(store, completion: completion)
            return
        }
        finishClosing(completion: completion)
    }

    private func finishClosing(completion: (() -> Void)?) {
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.markMemory("close_begin")
        #endif
        progress?.cancel()
        invalidateObservationIndex()
        supportCheck?.cancel()
        routeProgress.cancel()
        pointPage = nil
        scanView.scene = nil
        dismiss(animated: true) {
            #if DEBUG || BEAM_DIAGNOSTICS
            BeamScanTelemetry.shared?.markMemory("close_end", ["ok": true])
            #endif
            completion?()
        }
    }

    private func goToPage() {
        let picker = UIAlertController(title: Self.text("Open Capture Block"), message: nil, preferredStyle: .alert)
        if pageNumber != Self.wholeScan || showingModel {
            picker.addAction(UIAlertAction(title: Self.text("Whole Scan"), style: .default) { [weak self] _ in
                self?.loadPage(Self.wholeScan)
            })
        }
        picker.addTextField { field in
            field.keyboardType = .numberPad
            field.placeholder = "1 – \(self.reader.summary.blockCount)"
        }
        picker.addAction(UIAlertAction(title: Self.text("Cancel"), style: .cancel))
        picker.addAction(UIAlertAction(title: Self.text("Open Scan"), style: .default) { [weak self, weak picker] _ in
            guard let self, let value = picker?.textFields?.first?.text, let page = Int(value),
                  (1...self.reader.summary.blockCount).contains(page) else { return }
            self.loadPage(page - 1)
        })
        present(picker, animated: true)
    }

    private func updateControls() {
        if !measuring || deletingMeasurement || progress != nil || historyPreview != nil { hideMeasurementLoupe() }
        let activePage = pageNumber ?? Self.wholeScan
        let available = progress == nil && !picking
        if !available || !measuring || deletingMeasurement || historyPreview != nil { hideMeasurementLoupe() }
        let count = reader.summary.blockCount
        let isOverview = activePage == Self.wholeScan
        let inspectingHistory = historyPreview != nil
        var views: [BeamAction] = [
            .action(title: Self.text(inspectingHistory ? "Working Point Cloud" : "Point Cloud View"),
                    image: UIImage(systemName: "point.3.connected.trianglepath.dotted"),
                    state: showingModel || inspectingHistory ? .off : .on, identifier: "beam.viewer.view.cloud") { [weak self] in
                self?.loadPage(Self.wholeScan)
            },
            .action(title: Self.text("Capture History"), image: UIImage(systemName: "clock.arrow.circlepath"),
                    state: inspectingHistory ? .on : .off, identifier: "beam.viewer.view.captureHistory") { [weak self] in
                self?.presentCaptureHistory()
            },
            .action(title: NSLocalizedString("Reset Viewpoint", comment: ""), image: UIImage(systemName: "arrow.counterclockwise"),
                    identifier: "beam.viewer.view.reset") { [weak self] in
                self?.resetViewpoint()
            }
        ]
        #if DEBUG || BEAM_DIAGNOSTICS
        if !inspectingHistory {
            let modes: [BeamAction] = [
                .action(title: Self.text("Original"), image: UIImage(systemName: "point.3.connected.trianglepath.dotted"),
                        state: selectedTrajectory?.mode == .original ? .on : .off, identifier: "beam.viewer.geometry.original") {
                    [weak self] in self?.selectGeometry(.original)
                },
                .action(title: Self.text("Aligned with Model"), image: UIImage(systemName: "cube"),
                        state: selectedTrajectory?.mode == .refined ? .on : .off, identifier: "beam.viewer.geometry.aligned") {
                    [weak self] in self?.selectGeometry(.refined)
                }
            ]
            views.append(.menu(title: Self.text("Geometry"), image: UIImage(systemName: "move.3d"),
                               identifier: "beam.viewer.geometry", children: modes))
        }
        #endif
        if !inspectingHistory, onContinue != nil {
            views.append(.action(title: NSLocalizedString("Areas to revisit", comment: ""), image: UIImage(systemName: "viewfinder"),
                                 identifier: "beam.viewer.coverage") { [weak self] in self?.showCoverageRecap() })
        }
        if pageHasPoints {
            views.append(.action(title: Self.text("Show All"), image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
                                 identifier: "beam.viewer.frame.all") { [weak self] in self?.frameScene(.all) })
            #if DEBUG || BEAM_DIAGNOSTICS
            if !showingModel && !inspectingHistory {
                views.append(.action(title: Self.text("Edge shading · Experimental"), image: UIImage(systemName: "circle.lefthalf.filled"),
                                     state: eyeDomeLighting ? .on : .off, identifier: "beam.viewer.shading") { [weak self] in
                    guard let self else { return }
                    self.eyeDomeLighting.toggle()
                    self.updateControls()
                    self.drawScene()
                })
            }
            if !showingModel, pointPage != nil {
                views.append(.action(title: Self.text("Focus on Main Area"), image: UIImage(systemName: "viewfinder"),
                                     identifier: "beam.viewer.frame.focus") { [weak self] in self?.frameScene(.main) })
            }
            #endif
        }
        let label = cleanModelPreview == nil ? "Build Refined Model" : "Refined Model"
        if !inspectingHistory {
            views.insert(.action(title: NSLocalizedString(label, comment: ""), image: UIImage(systemName: "cube"),
                                 state: showingModel ? .on : .off, identifier: "beam.viewer.view.model") { [weak self] in self?.displayCleanModel() }, at: 1)
        }
        if !inspectingHistory, cleanModelPreview?.requiresUpgrade == true {
            views.insert(.action(title: NSLocalizedString("Rebuild Refined Model", comment: ""),
                                 image: UIImage(systemName: "arrow.clockwise"), identifier: "beam.viewer.view.rebuildModel") {
                [weak self] in self?.displayCleanModel(rebuilding: true)
            }, at: 2)
        }
        if showingModel {
            views.append(.action(title: Self.text("Hide Back Faces"), image: UIImage(systemName: "square.on.square"),
                                 state: hidesBackfaces ? .on : .off, identifier: "beam.viewer.view.backfaces") { [weak self] in
                guard let self else { return }
                self.hidesBackfaces.toggle()
                self.updateControls()
                self.drawScene()
            })
        }
        if !route.isEmpty {
            views.append(.action(title: Self.text("Camera Path"), image: UIImage(systemName: "point.bottomleft.forward.to.point.topright.scurvepath"),
                                 state: showsRoute ? .on : .off) { [weak self] in
                guard let self else { return }
                self.showsRoute.toggle()
                self.updateControls()
                self.drawScene()
            })
        }
        if showingModel, contours != nil {
            views.append(.action(title: Self.text("Surface Contours"), image: UIImage(systemName: "square.dashed"),
                                 state: showsContours ? .on : .off) { [weak self] in
                guard let self else { return }
                self.showsContours.toggle()
                self.updateControls()
                self.drawScene()
                if self.showsContours, self.contours?.isReduced == true { self.showStatus("Reduced Contour Preview") }
            })
        }
        #if DEBUG || BEAM_DIAGNOSTICS
        if !inspectingHistory && measuring && !deletingMeasurement {
            views.append(.action(title: Self.text("Check against depth · Experimental"), image: UIImage(systemName: "scope"),
                                 state: depthPicking ? .on : .off, identifier: "beam.viewer.depthPick") { [weak self] in
                guard let self, self.drag == nil else { return }
                self.depthPicking.toggle()
                self.invalidateObservationIndex()
                self.updateControls()
            })
        }
        #endif
        #if DEBUG || BEAM_DIAGNOSTICS
        if !inspectingHistory && !showingModel && !measuring && isOverview {
            views.append(.action(title: Self.text("Zoom detail · Experimental"), image: UIImage(systemName: "plus.magnifyingglass"),
                                 state: localDetail ? .on : .off, identifier: "beam.viewer.detail") { [weak self] in
                guard let self else { return }
                self.localDetail.toggle()
                self.updateControls()
                self.drawScene()
            })
        }
        #endif
        if !inspectingHistory && !allSections.isEmpty {
            let items: [BeamAction] = allSections.enumerated().map { index, item in
                .action(title: "\(index + 1) · " + sectionText(item.value), identifier: "beam.section.edit.\(index + 1)") {
                    [weak self] in self?.editSection(index)
                }
            }
            views.append(.menu(title: NSLocalizedString("Section details", comment: ""),
                               image: UIImage(systemName: "circle.dashed"), identifier: "beam.sections", children: items))
        }
        if BeamCapabilities.pipeEditor, !inspectingHistory {
            views.append(.menu(title: Self.text("Pipes"), image: UIImage(systemName: "pipe.and.drop"),
                               identifier: "beam.viewer.pipes", children: pipeItems))
        }
        if !inspectingHistory, !showingModel, count > 1 {
            var blocks: [BeamAction] = [
                .action(title: Self.text("Open Capture Block"), image: UIImage(systemName: "square.stack.3d.up"),
                        identifier: "beam.viewer.captureBlock") { [weak self] in self?.goToPage() }
            ]
            if !isOverview {
                blocks.append(.action(title: Self.text("Previous Capture Block"), image: UIImage(systemName: "chevron.left"),
                                      attributes: activePage > 0 ? [] : [.disabled]) { [weak self] in self?.loadPage(activePage - 1) })
                blocks.append(.action(title: Self.text("Next Capture Block"), image: UIImage(systemName: "chevron.right"),
                                      attributes: activePage + 1 < count ? [] : [.disabled]) { [weak self] in self?.loadPage(activePage + 1) })
            }
            views.append(.menu(title: NSLocalizedString("Diagnostics", comment: ""), image: UIImage(systemName: "waveform.path"),
                               identifier: "beam.viewer.view.diagnostics", children: blocks))
        }
        let export = [.action(title: NSLocalizedString("Textured OBJ Model", comment: ""), image: UIImage(systemName: "cube"),
                              identifier: "beam.viewer.export.obj") {
            [weak self] in self?.exportOBJ()
        }] + cloudActions
        let build: (() -> Void)? = showingModel || inspectingHistory ? nil : { [weak self] in self?.displayCleanModel() }
        let resume: (() -> Void)? = onContinue == nil || inspectingHistory ? nil : { [weak self] in self?.continueScan() }
        let pointCount = measurementMode == .area ? areaDraft.count : measurement.count
        let toolsView = BeamScanTools(
            isMeasuring: measuring, measurementMode: measurementMode, instrumentHeight: instrumentHeight,
            continueScan: resume, isPreviewingHistory: inspectingHistory,
            assembleCleanModel: build,
            modelActionTitle: cleanModelPreview == nil ? "Build Model" : "Refined Model",
            close: { [weak self] in self?.close() },
            measure: { [weak self] in self?.toggleMeasurement() },
            selectMeasurementMode: { [weak self] mode in self?.selectMeasurementMode(mode) },
            addMeasure: { [weak self] in self?.pickMeasure(at: nil) },
            undoAreaPoint: { [weak self] in self?.undoAreaPoint() },
            closeArea: { [weak self] in self?.closeArea() },
            toggleMeasureDeletion: { [weak self] in
                guard let self else { return }
                self.resetPipeTool()
                self.deletingMeasurement.toggle()
                self.drag = nil
                self.updateControls()
                self.drawScene()
            },
            canUndoMeasurementDeletion: !measurementDeletionUndo.isEmpty,
            undoMeasurementDeletion: { [weak self] in self?.undoMeasurementDeletion() },
            pointCount: pointCount, hasMeasurements: !measurement.isEmpty || !areaDraft.isEmpty
                || !allMeasurements.isEmpty || !allAreas.isEmpty || !allSections.isEmpty,
            deletingMeasurement: deletingMeasurement, isBusy: !available || inspectingHistory
        )
        instrumentControls.rootView = AnyView(toolsView)
        sessionControls.rootView = AnyView(toolsView.inRegion(.session))
        modelControl.rootView = AnyView(toolsView.inRegion(.model))
        viewMenu.menu = UIMenu(children: views.map { $0.menuElement })
        viewMenu.accessibilityValue = historyPreview?.title
            ?? (showingModel ? NSLocalizedString("Refined Model", comment: "") : Self.text("Point Cloud View"))
        viewMenu.isEnabled = available
        photosButton.isEnabled = available
        exportButton.accessibilityValue = geometryTitle
        exportButton.menu = UIMenu(title: geometryTitle, children: export.map { $0.menuElement })
        exportButton.isEnabled = available && !inspectingHistory
        for controls in [instrumentControls, sessionControls, modelControl] {
            controls.view.invalidateIntrinsicContentSize()
        }

        if let historyPreview {
            statusMessage = historyPreview.title
        } else if deletingPipeObjects {
            statusMessage = NSLocalizedString("Tap a Pipe Axis or Equipment Box to Remove It", comment: "")
        } else if reviewingEquipment {
            statusMessage = Self.text("Tap a Detected Equipment Box")
        } else if let box = equipmentCandidate {
            statusMessage = pipeEquipmentSize(box) + " • " + String(format: Self.text("Equipment Ports: %d"), box.ports.count)
        } else if reviewingPipeAxes {
            statusMessage = Self.text("Tap a Detected Axis")
        } else if selectingPipe {
            statusMessage = NSLocalizedString("Tap the Pipe Surface", comment: "")
        } else if let fit = pipeCandidate {
            statusMessage = String(format: NSLocalizedString("Outside diameter %@, length %@, fit RMS %@", comment: ""),
                                 pipeMillimeters(fit.outsideDiameter), distanceText(fit.length),
                                 pipeMillimeters(fit.radialRMSError))
        } else if deletingMeasurement {
            showStatus("Tap a measurement to delete it")
        } else if measuring {
            if measurementMode == .area {
                let prompt = areaDraft.count < 3 ? "Choose Area Corners on One Surface" : "Add Corners or Close the Contour"
                statusMessage = String(format: Self.text("Area · %d of 64"), areaDraft.count) + "\n" + Self.text(prompt)
            } else if measurementMode == .circumference {
                statusMessage = NSLocalizedString("Section", comment: "") + " · " + Self.text("Tap a pipe for a cross-section")
            } else {
                statusMessage = NSLocalizedString("Length", comment: "") + " · " + Self.text(measurement.isEmpty ? "Tap the First Point" : "Tap the Second Point")
            }
        } else {
            statusMessage = nil
        }
    }

    private var cloudActions: [BeamAction] {
        let formats = BeamNativePointCloudExporter.supportsLAZ ? ["ply", "las", "laz"] : ["ply", "las"]
        let recorded = formats.map { format in
            BeamAction.action(title: format.uppercased()) { [weak self] in self?.exportCloud(format) }
        }
        let verified = BeamAction.menu(title: Self.text("Verified Point Cloud"),
                                       image: UIImage(systemName: "checkmark.circle"),
                                       identifier: "beam.viewer.export.verifiedCloud", children: formats.map { format in
            .action(title: format.uppercased(), identifier: "beam.viewer.export.verifiedCloud.\(format)") { [weak self] in
                self?.exportCloud(format, processing: .verified)
            }
        })
        return [.menu(title: NSLocalizedString("Export Point Cloud", comment: ""),
                      image: UIImage(systemName: "point.3.connected.trianglepath.dotted"),
                      identifier: "beam.viewer.export.pointCloud", children: recorded + [verified])]
    }

    private func exportOBJ() {
        let source = scanURL, filter = filter, selection = selectedTrajectory
        let directory = Self.temporaryExportDirectory()
        let filename = source.deletingPathExtension().lastPathComponent
        let rejectedModel = rejectedCurrentModel()
        let previousDisplay = displayedCleanModel
        let needsBuild = cleanModelPreview?.requiresUpgrade != false
        perform(title: Self.text("Exporting Native OBJ"), detail: Self.text("Preparing OBJ and Textures"), event: "obj_export", unloadScene: needsBuild, work: { progress, phase in
            let archive = try BeamNativeModel.prepare(for: source, filter: filter, trajectory: selection, replacing: rejectedModel,
                                                      progress: phase, isCancelled: { progress.isCancelled })
            if progress.isCancelled { throw CancellationError() }
            let copy = try BeamNativeModel.shareableCopy(of: archive, named: filename, in: directory)
            return (archive, copy)
        }, completion: { [weak self] result in
            guard let self else { try? FileManager.default.removeItem(at: directory); return }
            switch result {
            case .success(let (archive, url)):
                self.rejectedCleanModels.remove(archive)
                self.refreshCleanModelPreview()
                #if DEBUG || BEAM_DIAGNOSTICS
                BeamScanTelemetry.shared?.markMemory("obj_ready", ["archive_bytes": BeamScanTelemetry.fileBytes(at: url) ?? 0])
                #endif
                self.updateControls()
                self.restoreMissingScene(model: previousDisplay == nil ? nil : archive)
                self.share(url, cleanup: directory)
            case .failure(let error):
                try? FileManager.default.removeItem(at: directory)
                self.refreshCleanModelPreview()
                self.updateControls()
                self.restoreMissingScene(model: previousDisplay)
                self.showOperationError(error, fallback: "Could Not Export Native OBJ")
            }
        })
    }

    private func exportCloud(_ format: String, processing: BeamNativePointCloudExporter.Processing = .recorded) {
        let source = scanURL, filter = filter, trajectory = trajectory
        let directory = Self.temporaryExportDirectory()
        let name = source.deletingPathExtension().lastPathComponent
        let url = directory.appendingPathComponent(processing == .recorded ? name : name + "-verified")
            .appendingPathExtension(format)
        let title = NSLocalizedString("Export Point Cloud", comment: "")
        let detail = Self.text("Writing Point Cloud")
        let state = BeamOperationState(title: title, detail: detail)
        perform(title: title, detail: detail, event: "cloud_export", unloadScene: false, suppliedState: state, work: { progress, _ in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var lastUpdate: TimeInterval = 0
            var lastPhase: BeamNativePointCloudExporter.ExportProgress.Phase?
            try BeamNativePointCloudExporter.export(from: source, to: url, filter: filter, processing: processing, trajectory: trajectory,
                                                     progress: { report in
                let now = ProcessInfo.processInfo.systemUptime
                guard lastPhase != report.phase || now - lastUpdate > 0.1 || report.completed == report.total else { return }
                lastUpdate = now
                lastPhase = report.phase
                let key: String
                switch report.phase {
                case .visibility: key = "Checking Visibility"
                case .writing: key = "Writing Point Cloud"
                case .compression: key = "Compressing LAZ"
                }
                DispatchQueue.main.async {
                    guard !progress.isCancelled else { return }
                    guard let total = report.total, total > 0 else { state.update(Self.text(key)); return }
                    let text = Self.text(key) + String(format: Self.text(" · %d of %d frames"), report.completed, total)
                    // Finishing a pass still leaves validation and publication.
                    state.update(text, fraction: report.completed < total ? Double(report.completed) / Double(total) : nil)
                }
            }, while: { !progress.isCancelled })
        }, completion: { [weak self] result in
            guard let self else { try? FileManager.default.removeItem(at: directory); return }
            switch result {
            case .success: self.share(url, cleanup: directory)
            case .failure(let error):
                try? FileManager.default.removeItem(at: directory)
                self.showOperationError(error, fallback: "Could Not Export Point Cloud")
            }
        })
    }

    private static func temporaryExportDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("BeamExport-\(UUID().uuidString)", isDirectory: true)
    }

    private func share(_ url: URL, cleanup: URL) {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else {
            try? FileManager.default.removeItem(at: cleanup)
            return
        }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = exportButton
        sheet.popoverPresentationController?.sourceRect = exportButton.bounds
        sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: cleanup) }
        present(sheet, animated: true)
    }

    private func selectGeometry(_ mode: BeamScanTrajectory.Mode) {
        guard historyPreview == nil, progress == nil, !picking, drag == nil,
              selectedTrajectory?.mode != mode, let device = scanView.device else { return }
        let reader = reader, filter = filter
        let unavailable = "No reliable pose correction is available"
        if mode == .refined && !BeamPoseRefinement.isAvailable { showStatus(unavailable); return }
        perform(title: Self.text("Geometry"), detail: Self.text(mode == .refined ? "Aligning Scan Views" : "Opening Scan"),
                event: "geometry", unloadScene: false, work: { progress, _ -> (BeamScanTrajectory, Page)? in
            let trajectory = mode == .original ? BeamScanTrajectory.original
                : try BeamScanTrajectory.refined(reader: reader, isCancelled: { progress.isCancelled })
            guard trajectory.mode == mode else { return nil }
            let page = try Page(reader: reader, number: Self.wholeScan, filter: filter, trajectory: trajectory,
                                device: device, progress: progress) { _ in }
            guard !progress.isCancelled else { throw CancellationError() }
            return (trajectory, page)
        }, completion: { [weak self] result in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            switch result {
            case .success(.some(let selected)):
                self.selectedTrajectory = selected.0
                self.invalidateObservationIndex()
                self.refreshCleanModelPreview()
                self.route = []
                self.loadRoute()
                self.install(selected.1, number: Self.wholeScan, reframe: false, historyReturn: nil)
                self.statusMessage = self.geometryTitle
            case .success(nil): self.showStatus(unavailable)
            case .failure(let error): self.showOperationError(error, fallback: unavailable)
            }
        })
    }

    private func refreshCleanModelPreview() {
        cleanModelPreview = BeamNativeModel.preview(for: reader, filter: filter, trajectory: selectedTrajectory, excluding: rejectedCleanModels)
    }

    private func rejectedCurrentModel() -> URL? {
        guard !rejectedCleanModels.isEmpty,
              let current = BeamNativeModel.cached(for: scanURL, filter: filter, trajectory: selectedTrajectory),
              rejectedCleanModels.contains(current) else { return nil }
        return current
    }

    private struct CorruptModel: Error {
        let archive: URL
    }

    private func displayCleanModel(rebuilding: Bool = false, restoring: URL? = nil, returningFromHistory: Bool = false) {
        let prepared = rebuilding ? nil : restoring ?? cleanModelPreview?.archive
        guard rebuilding || displayedCleanModel != prepared || !showingModel || scanView.scene == nil,
              let device = scanView.device else { return }
        let source = scanURL, filter = filter, selection = selectedTrajectory
        let rejectedModel = rejectedCurrentModel()
        let previousDisplay = displayedCleanModel
        let opening = prepared != nil
        let action = rebuilding ? "Rebuild Refined Model" : "Build Refined Model"
        let title = opening ? Self.text("Opening Refined Model…") : NSLocalizedString(action, comment: "")
        perform(title: title, detail: Self.text(opening ? "Reading Model Geometry and Textures" : "Preparing Scan Geometry"),
                event: opening ? "model_open" : "reconstruction", unloadScene: !returningFromHistory,
                inlineProgress: opening, work: { progress, phase in
            let artifact = try prepared ?? BeamNativeModel.prepare(for: source, filter: filter, trajectory: selection, replacing: rejectedModel,
                                                                  progress: phase, isCancelled: { progress.isCancelled })
            phase(.readingModel)
            let textureCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent(BeamStorageMaintenance.Cache.textures.rawValue, isDirectory: true)
            do {
                var headroom = os_proc_available_memory()
                #if targetEnvironment(simulator)
                // Simulator processes can report zero with no per-app jetsam limit.
                // The model reader still caps its texture and geometry allocations.
                if headroom == 0 { headroom = Int(clamping: ProcessInfo.processInfo.physicalMemory / 4) }
                #endif
                let model = try BeamNativeModel.read(artifact, device: device, availableBytes: headroom,
                                                     textureCacheDirectory: textureCache, isCancelled: { progress.isCancelled })
                return (artifact, model)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                throw CorruptModel(archive: artifact)
            }
        }, completion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let (archive, model)):
                if returningFromHistory {
                    if let previous = self.viewBeforeHistory { self.restoreHistoryViewpoint(previous) }
                    self.historyPreview = nil
                    self.viewBeforeHistory = nil
                    self.pointPage = nil
                    self.pageNumber = Self.wholeScan
                    self.route = []
                    self.loadRoute()
                }
                if self.pageNumber == nil && !self.showingModel {
                    self.center = model.center
                    self.distance = model.distance
                }
                self.showingModel = true
                self.contours = model.contours
                self.displayedCleanModel = archive
                self.rejectedCleanModels.remove(archive)
                self.refreshCleanModelPreview()
                self.pageHasPoints = !model.scene.surfaces.isEmpty
                self.scanView.scene = model.scene
                self.observeNextRender(kind: "refined_model")
                self.rememberViewpoint(center: model.center, distance: model.distance, extent: model.extent)
                self.updateControls()
                self.drawScene()
            case .failure(let error):
                if let readError = error as? BeamNativeModel.ReadError, case .geometryBudgetExceeded = readError {
                    self.loadPage(self.pageNumber ?? Self.wholeScan,
                                  completionStatus: "Showing points because the full model needs more memory.")
                    return
                }
                let corrupt = error as? CorruptModel
                if let corrupt { self.rejectedCleanModels.insert(corrupt.archive) }
                self.refreshCleanModelPreview()
                self.updateControls()
                let fallback = previousDisplay.flatMap { $0 == prepared ? nil : $0 }
                self.restoreMissingScene(model: fallback ?? (corrupt == nil ? nil : self.cleanModelPreview?.archive))
                if corrupt == nil { self.showOperationError(error, fallback: "Could Not Display Native Scan") }
            }
        })
    }

    private func restoreMissingScene(model: URL? = nil) {
        guard scanView.scene == nil, viewIfLoaded?.window != nil else { return }
        if let model, !rejectedCleanModels.contains(model) {
            displayCleanModel(restoring: model)
        } else {
            loadPage(pageNumber ?? Self.wholeScan)
        }
    }

    private func showOperationError(_ error: Error, fallback: String) {
        if error is CancellationError { return }
        switch error {
        case BeamNativePointCloudExporter.ExportError.emptyCloud:
            showStatus("No points match. Change the depth filter and retry.")
        case BeamNativePointCloudExporter.ExportError.invalidOutput:
            showStatus("File validation failed. Export again.")
        default: showStatus(fallback)
        }
        NSLog("Beam saved scan operation failed: %@", error.localizedDescription)
    }

    private func showOperation(_ state: BeamOperationState) {
        operationCard.rootView = AnyView(BeamProgressCard(state: state))
        operationCard.view.invalidateIntrinsicContentSize()
        operationCard.view.isHidden = false
    }

    private func hideOperation() {
        operationCard.view.isHidden = true
        operationCard.rootView = AnyView(EmptyView())
    }

    private func perform<T>(title: String, detail: String, event: String = "scan_operation",
                            unloadScene: Bool, suppliedState: BeamOperationState? = nil, inlineProgress: Bool = false,
                            work: @escaping (Progress, (BeamNativeOBJExporter.Progress) -> Void) throws -> T,
                            completion: @escaping (Result<T, Error>) -> Void) {
        guard progress == nil, !picking, presentedViewController == nil else { return }
        let progress = Progress(totalUnitCount: 1)
        self.progress = progress
        updateControls()
        let state = suppliedState ?? BeamOperationState(title: title, detail: detail)
        let dialog = inlineProgress ? nil : state.modal(for: progress)
        if inlineProgress { showOperation(state) }
        let queue = workQueue
        let run = { [weak self, weak dialog] in
            queue.async {
                #if DEBUG || BEAM_DIAGNOSTICS
                BeamScanTelemetry.shared?.markMemory(event + "_begin")
                #endif
                let result = Result {
                    if progress.isCancelled { throw CancellationError() }
                    return try work(progress) { phase in
                        let description: String
                        switch phase {
                        case .aligningFrames: description = "Aligning Scan Views"
                        case .measuringPlanes: description = "Finding Measured Planes"
                        case .writingSurface: description = "Building Surface and Textures"
                        case .packaging: description = "Packaging Model"
                        case .readingModel: description = "Reading Model Geometry and Textures"
                        }
                        DispatchQueue.main.async { state.update(Self.text(description)) }
                        #if DEBUG || BEAM_DIAGNOSTICS
                        BeamScanTelemetry.shared?.markMemory("model_phase", ["phase": description])
                        #endif
                    }
                }
                #if DEBUG || BEAM_DIAGNOSTICS
                let succeeded: Bool
                if case .success = result { succeeded = true } else { succeeded = false }
                BeamScanTelemetry.shared?.markMemory(event + "_end", ["ok": succeeded])
                #endif
                DispatchQueue.main.async {
                    let deliver = {
                        self?.progress = nil
                        if inlineProgress {
                            self?.hideOperation()
                            // Closing the viewer cancels the read and discards its late result.
                            if progress.isCancelled { return }
                        }
                        self?.updateControls()
                        completion(result)
                    }
                    if let dialog, self?.presentedViewController === dialog {
                        dialog.dismiss(animated: true, completion: deliver)
                    } else {
                        deliver()
                    }
                }
            }
        }
        let start = { [weak self] in
            guard let self else { return }
            if !unloadScene || self.scanView.scene == nil { run() }
            else if !self.scanView.discardPreview(afterSubmittedCommands: run) {
                self.scanView.scene = nil
                run()
            }
        }
        if let dialog { present(dialog, animated: true, completion: start) }
        else { start() }
    }

    private func presentCaptureHistory() {
        let reader = reader
        perform(title: Self.text("Capture History"), detail: Self.text("Reading Capture Passes"), event: "capture_history",
                unloadScene: false, inlineProgress: true, work: { progress, _ in
            try reader.capturePasses(while: { !progress.isCancelled })
        }, completion: { [weak self] result in
            guard let self, self.presentedViewController == nil, self.viewIfLoaded?.window != nil else { return }
            switch result {
            case .success(let passes):
                self.showHistorySheet(passes)
            case .failure(let error):
                self.showOperationError(error, fallback: "Could Not Open Capture History")
            }
        })
    }

    private func showHistorySheet(_ passes: [BeamScanStore.CapturePass]) {
        let view = BeamCaptureHistoryView(passes: passes, selected: historyPreview?.blocks,
            close: { [weak self] in self?.presentedViewController?.dismiss(animated: true) },
            workingScan: { [weak self] in
                self?.presentedViewController?.dismiss(animated: true) { [weak self] in
                    self?.returnFromHistory()
                }
            },
            allPasses: { [weak self] in
                guard let self else { return }
                let blocks = 0..<self.reader.originalSummary.blockCount
                self.presentedViewController?.dismiss(animated: true) { [weak self] in
                    self?.previewCapturePass(HistoryPreview(blocks: blocks, title: Self.text("Entire Recording")))
                }
            },
            inspect: { [weak self] pass, title in
                self?.presentedViewController?.dismiss(animated: true) { [weak self] in
                    self?.previewCapturePass(HistoryPreview(blocks: pass.blocks, title: title))
                }
            },
            changeInclusion: { [weak self] pass in
                self?.presentedViewController?.dismiss(animated: true) { [weak self] in
                    self?.changeCapturePass(pass)
                }
            })
        let sheet = UIHostingController(rootView: view)
        sheet.modalPresentationStyle = .pageSheet
        present(sheet, animated: true)
    }

    private func returnFromHistory() {
        guard historyPreview != nil, progress == nil else { return }
        if let model = viewBeforeHistory?.model {
            displayCleanModel(restoring: model, returningFromHistory: true)
        } else {
            loadPage(viewBeforeHistory?.page ?? Self.wholeScan, returningFromHistory: true)
        }
    }

    private func restoreHistoryViewpoint(_ previous: HistoryReturn) {
        center = previous.center
        distance = previous.distance
        yaw = previous.yaw
        pitch = previous.pitch
    }

    private func previewCapturePass(_ preview: HistoryPreview) {
        if historyPreview == nil {
            viewBeforeHistory = HistoryReturn(page: pageNumber ?? Self.wholeScan,
                                              model: showingModel ? displayedCleanModel : nil,
                                              center: center, distance: distance, yaw: yaw, pitch: pitch)
        }
        finishToolsForHistory()
        loadPage(Self.wholeScan, preview: preview)
    }

    private func changeCapturePass(_ pass: BeamScanStore.CapturePass) {
        let source = scanURL
        perform(title: Self.text("Capture History"), detail: Self.text("Updating Working Scan"), event: "capture_selection",
                unloadScene: false, inlineProgress: true, work: { _, _ in
            try BeamScanStore.Reader.setPass(pass.id, included: !pass.included, at: source)
        }, completion: { [weak self] result in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            switch result {
            case .success(let reader):
                self.finishToolsForHistory()
                self.reader = reader
                self.selectedTrajectory = nil
                self.invalidateObservationIndex()
                self.checkMeasurementSupport()
                self.routeProgress.cancel()
                self.route = []
                self.pointPage = nil
                self.pageHasPoints = false
                self.scanView.scene = nil
                self.displayedCleanModel = nil
                self.showingModel = false
                self.contours = nil
                self.refreshCleanModelPreview()
                self.refreshAutomaticPipeObjects()
                self.loadPage(Self.wholeScan, completionStatus: pass.included ? "Capture Pass Excluded" : "Capture Pass Restored",
                              force: true)
            case .failure(let error):
                self.showOperationError(error, fallback: "Could Not Change Capture Pass")
            }
        })
    }

    private func finishToolsForHistory() {
        endMeasurementForPipeSelection()
        resetPipeTool()
    }

    private func refreshAutomaticPipeObjects() {
        automaticPipeObjects = BeamLivePipeObservations.Snapshot()
        if reader.selectionKey == nil, let key = pipeKey,
           let snapshot = try? BeamLivePipeObservations.loadSnapshot(from: scanURL, fingerprint: key.fingerprint,
                                                                    frameCount: reader.summary.frameCount) {
            automaticPipeObjects = snapshot
        }
        updateDetectedAxes()
        updateEquipmentMarks()
    }

    private func loadPage(_ number: Int, completionStatus: String? = nil, preview: HistoryPreview? = nil,
                          force: Bool = false, returningFromHistory: Bool = false) {
        guard progress == nil, !picking, (Self.wholeScan..<reader.summary.blockCount).contains(number),
              force || number != pageNumber || preview != historyPreview || showingModel || scanView.scene == nil,
              let device = scanView.device else { return }
        let source: BeamScanStore.Reader
        do {
            if let preview { source = try reader.previewing(preview.blocks) }
            else { source = reader }
        } catch {
            if historyPreview == nil { viewBeforeHistory = nil }
            showOperationError(error, fallback: "Could Not Open Capture History")
            return
        }
        let progress = Progress(totalUnitCount: 1)
        self.progress = progress
        updateControls()
        let state = BeamOperationState(title: Self.text(number == Self.wholeScan ? "Opening Scan" : "Loading Capture Block"),
                                       detail: Self.text("Preparing Point Cloud"))
        showOperation(state)
        let reader = source
        let filter = filter
        let trajectory = preview == nil ? trajectory : BeamScanTrajectory.original
        let cachedPoints = pointPage.flatMap { !force && preview == historyPreview && $0.number == number ? $0.points : nil }
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.markMemory("open_begin", [
            "archive_bytes": reader.summary.byteCount, "archived_frames": reader.summary.frameCount, "block": number
        ])
        #endif
        workQueue.async { [weak self] in
            let result = Result {
                if let cachedPoints {
                    if progress.isCancelled { throw CancellationError() }
                    #if DEBUG || BEAM_DIAGNOSTICS
                    BeamScanTelemetry.shared?.mark("open_cached_points", [
                        "block": number, "points": cachedPoints.count,
                        "point_bytes": cachedPoints.count * MemoryLayout<BeamMetalPoint>.stride
                    ])
                    #endif
                    return try Page(points: cachedPoints, device: device)
                }
                return try Page(reader: reader, number: number, filter: filter, trajectory: trajectory, device: device, progress: progress) { frames in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.progress === progress, !progress.isCancelled else { return }
                        let total = reader.summary.frameCount
                        state.update(String(format: Self.text("Reading frames (%ld of %ld)"), frames, total),
                                     fraction: Double(frames) / Double(max(1, total)))
                    }
                }
            }
            #if DEBUG || BEAM_DIAGNOSTICS
            if case let .success(page) = result {
                BeamScanTelemetry.shared?.markMemory("open_prepared", [
                    "points": page.scene.surfaces.first?.vertexCount ?? 0, "block": number,
                    "extent_m": [page.extent.x, page.extent.y, page.extent.z]
                ])
            }
            #endif
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.progress = nil
                self.hideOperation()
                guard !progress.isCancelled else { self.updateControls(); return }
                switch result {
                case let .success(page):
                    let previous = returningFromHistory ? self.viewBeforeHistory : nil
                    let changedPreview = self.historyPreview != preview
                    if changedPreview || force {
                        self.route = []
                        self.historyPreview = preview
                        if preview == nil { self.viewBeforeHistory = nil }
                        self.loadRoute(reader: source)
                    }
                    self.install(page, number: number, reframe: changedPreview || force, historyReturn: previous)
                    #if DEBUG || BEAM_DIAGNOSTICS
                    if let id = self.recordingToPresent {
                        BeamScanTelemetry.shared?.mark("viewer_ready", ["recording": id.uuidString, "points": page.points.count])
                        self.recordingToPresent = nil
                    }
                    #endif
                    if let completionStatus, self.pageHasPoints { self.showStatus(completionStatus) }
                    #if DEBUG || BEAM_DIAGNOSTICS
                    BeamScanTelemetry.shared?.markMemory("open_end", ["ok": true, "block": number])
                    #endif
                case let .failure(error):
                    if self.historyPreview == nil { self.viewBeforeHistory = nil }
                    self.updateControls()
                    self.showStatus(preview == nil ? "Could Not Read Capture Block" : "Could Not Open Capture History")
                    #if DEBUG || BEAM_DIAGNOSTICS
                    let failure = error as NSError
                    BeamScanTelemetry.shared?.markMemory("open_end", [
                        "ok": false, "block": number, "error_domain": failure.domain, "error_code": failure.code
                    ])
                    #endif
                    NSLog("Beam capture block %d could not be read: %@", number, error.localizedDescription)
                }
            }
        }
    }

    private struct Page {
        let points: [BeamMetalPoint]
        let scene: BeamMetalScene
        let center: SIMD3<Float>
        let extent: SIMD3<Float>
        let distance: Float

        init(reader: BeamScanStore.Reader, number: Int, filter: BeamDepthFilter, trajectory: BeamScanTrajectory, device: MTLDevice,
             progress: Progress, report: (Int) -> Void) throws {
            let points: [BeamMetalPoint]
            if number == BeamNativeScanViewController.wholeScan {
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                    .appendingPathComponent(BeamStorageMaintenance.Cache.overviews.rawValue, isDirectory: true)
                var nextReport = ProcessInfo.processInfo.systemUptime + 0.5
                let loaded = try BeamGeometrySource.overview(reader: reader, filter: filter, trajectory: trajectory, cacheDirectory: directory,
                                                       while: { !progress.isCancelled }) { frames in
                    if frames == 0 {
                        #if DEBUG || BEAM_DIAGNOSTICS
                        BeamScanTelemetry.shared?.mark("open_read_begin", ["block": number])
                        #endif
                        return
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now >= nextReport {
                        report(frames)
                        nextReport = now + 0.5
                    }
                }
                points = loaded.points
                #if DEBUG || BEAM_DIAGNOSTICS
                if loaded.fromCache {
                    BeamScanTelemetry.shared?.mark("open_cached_overview", ["points": points.count])
                }
                #endif
            } else {
                #if DEBUG || BEAM_DIAGNOSTICS
                BeamScanTelemetry.shared?.mark("open_read_begin", ["block": number])
                #endif
                points = try BeamGeometrySource.block(reader: reader, number: number, filter: filter, trajectory: trajectory,
                                                      while: { !progress.isCancelled })
            }
            guard !progress.isCancelled else { throw CancellationError() }
            try self.init(points: points, device: device)
        }

        init(points: [BeamMetalPoint], device: MTLDevice) throws {
            self.points = points
            guard let first = points.first else {
                scene = BeamMetalScene()
                center = .zero
                extent = .zero
                distance = 3
                return
            }
            var minimum = first.position
            var maximum = minimum
            for point in points {
                minimum = simd_min(minimum, point.position)
                maximum = simd_max(maximum, point.position)
            }
            let middle = (minimum + maximum) * 0.5
            center = SIMD3(middle.x, middle.y, middle.z)
            extent = SIMD3(maximum.x - minimum.x, maximum.y - minimum.y, maximum.z - minimum.z)
            distance = max(0.35, simd_length(extent) * 1.3)
            guard let buffer = points.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }) else { throw BeamMetalRendererError.resourceCreation }
            scene = BeamMetalScene(surfaces: [
                BeamMetalSurface(vertices: buffer, vertexCount: points.count, triangles: nil, indexCount: 0,
                                 texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
            ])
        }
    }

    private func install(_ page: Page, number: Int, reframe: Bool, historyReturn: HistoryReturn?) {
        // The model and whole cloud share a world-space camera, including when the model opened first.
        let framePage = reframe || (showingModel ? number != Self.wholeScan : pageNumber != number)
        pageNumber = number
        pointPage = (number, page.points)
        showingModel = false
        displayedCleanModel = nil
        contours = nil
        pageHasPoints = !page.scene.surfaces.isEmpty
        scanView.scene = page.scene
        observeNextRender(kind: number == Self.wholeScan ? "overview" : "capture_block")
        rememberViewpoint(center: page.center, distance: page.distance, extent: page.extent)
        if let historyReturn {
            restoreHistoryViewpoint(historyReturn)
        } else if framePage {
            center = page.center
            distance = page.distance
        }
        updateControls()
        if !pageHasPoints { showStatus("No Points in Capture Block") }
        else if cleanModelPreview == nil, !rejectedCleanModels.isEmpty {
            showStatus("The refined model is damaged. Build it again.")
        }
        drawScene()
    }

    private func observeNextRender(kind: String) {
        #if DEBUG || BEAM_DIAGNOSTICS
        guard let telemetry = BeamScanTelemetry.shared else { return }
        telemetry.refreshBuffers(force: true) { scanView.diagnosticBuffers }
        scanView.nextSavedRender = { [weak telemetry] status in
            telemetry?.markMemory("viewer_first_render", ["kind": kind, "ok": status == .completed])
        }
        #endif
    }

    private var initialCenter = SIMD3<Float>.zero
    private var initialDistance: Float = 3

    private var sceneRevision = UUID()
    private var sceneExtent = SIMD3<Float>.zero

    private func frameScene(_ mode: BeamViewFraming.Mode) {
        guard progress == nil, drag == nil, !picking, scanView.scene != nil else { return }
        let revision = sceneRevision
        let bounds = scanView.bounds
        var free = bounds.intersection(scanView.convert(view.safeAreaLayoutGuide.layoutFrame, from: view))
        let left = scanView.convert(instrumentControls.view.bounds, from: instrumentControls.view).maxX
        let top = scanView.convert(viewMenu.bounds, from: viewMenu).maxY
        let bottom = scanView.convert(modelControl.view.bounds, from: modelControl.view).minY
        free = free.intersection(CGRect(x: left, y: top, width: max(0, free.maxX - left), height: max(0, bottom - top)))
        guard !free.isEmpty else { return }
        let viewport = BeamViewFraming.Viewport(size: bounds.size, safeArea: free)
        let orientation = BeamViewFraming.Orientation(yaw: yaw, pitch: pitch)
        let points = showingModel ? nil : pointPage?.points
        let center = initialCenter, extent = sceneExtent
        let previousCenter = self.center, previousDistance = distance
        workQueue.async { [weak self] in
            let fit: BeamViewFraming.CameraFit?
            if let points {
                fit = BeamViewFraming.fit(points: points, viewport: viewport, orientation: orientation, mode: mode)
            } else {
                fit = BeamViewFraming.fit(center: center, extent: extent, viewport: viewport, orientation: orientation)
            }
            DispatchQueue.main.async {
                guard let self, let fit, self.sceneRevision == revision, self.scanView.scene != nil, self.scanView.bounds == bounds,
                      self.yaw == orientation.yaw, self.pitch == orientation.pitch,
                      self.center == previousCenter, self.distance == previousDistance else { return }
                self.center = fit.center
                self.distance = fit.distance
                self.drawScene()
            }
        }
    }

    private func rememberViewpoint(center: SIMD3<Float>, distance: Float, extent: SIMD3<Float>) {
        invalidateDetail()
        sceneRevision = UUID()
        sceneExtent = extent
        initialCenter = center
        initialDistance = distance
    }

    private func resetViewpoint() {
        center = initialCenter
        distance = initialDistance
        pitch = 0.18
        yaw = 0
        drawScene()
    }

    private func loadRoute(reader: BeamScanStore.Reader? = nil) {
        routeProgress.cancel()
        let cancel = Progress(totalUnitCount: 1)
        routeProgress = cancel
        let reader = reader ?? self.reader
        let trajectory = historyPreview == nil ? trajectory : BeamScanTrajectory.original
        guard reader.summary.frameCount > 1 else { return }
        workQueue.async { [weak self] in
            // Sample to a fixed budget while preserving breaks after tracking gaps.
            let step = max(1, (reader.summary.frameCount + 2047) / 2048)
            var line: [SIMD4<Float>] = []
            var frame = 0
            var lastTime: TimeInterval?
            var previous: SIMD3<Float>?
            do {
                try reader.forEachPose(while: { !cancel.isCancelled }) { time, position in
                    let pose = trajectory.pose(at: frame)?.columns.3
                    let position = pose.map { SIMD3($0.x, $0.y, $0.z) } ?? position
                    if let lastTime, time - lastTime > 3 { previous = nil }
                    lastTime = time
                    defer { frame += 1 }
                    guard frame.isMultiple(of: step) || frame == reader.summary.frameCount - 1 else { return }
                    if let previous, simd_distance(previous, position) > 0.001 {
                        line.append(contentsOf: [SIMD4(previous, 1), SIMD4(position, 1)])
                    }
                    previous = position
                }
                let result = line
                DispatchQueue.main.async { [weak self] in
                    guard let self, !cancel.isCancelled else { return }
                    self.route = result
                    if self.progress == nil {
                        let previousStatus = self.statusMessage
                        self.updateControls()
                        if let previousStatus { self.statusMessage = previousStatus }
                    }
                    self.drawScene()
                }
            } catch {
                if !(error is CancellationError) {
                    NSLog("Beam camera path could not be loaded: %@", error.localizedDescription)
                }
            }
        }
    }

    private var cameraDirection: SIMD3<Float> {
        SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
    }

    private func distanceText(_ meters: Float) -> String {
        BeamMetalLabel.distanceText(meters, metric: UserDefaults.standard.integer(forKey: "MeasuringUnits") == 0)
    }

    private static func background(for style: UIUserInterfaceStyle) -> MTLClearColor {
        style == .light ? MTLClearColorMake(0.93, 0.92, 0.96, 1) : MTLClearColorMake(0.035, 0.045, 0.06, 1)
    }

    private func invalidateDetail() {
        detailRequest?.cancel()
        detailRequest = nil
        detailPose = nil
        scanView.zoomDetail = nil
    }

    private func refreshDetail(_ matrix: simd_float4x4) {
        guard localDetail, !measuring, !showingModel, historyPreview == nil, pageNumber == Self.wholeScan,
              distance < initialDistance * 0.8, let device = scanView.device else {
            if detailPose != nil { invalidateDetail() }
            return
        }
        if let detailPose, simd_equal(matrix, detailPose) { return }
        invalidateDetail()
        detailPose = matrix
        let token = Progress(totalUnitCount: 1)
        detailRequest = token
        let filter = filter, reader = reader, trajectory = trajectory
        // Never queue a depth read for every pinch or pan callback.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, self.detailRequest === token, !token.isCancelled else { return }
            let center = CGPoint(x: self.scanView.bounds.midX, y: self.scanView.bounds.midY)
            self.scanView.pick(at: center) { [weak self] hit in
                guard let self, let hit, self.detailRequest === token, !token.isCancelled else { return }
                self.workQueue.async { [weak self] in
                    guard let self, !token.isCancelled else { return }
                    do {
                        let index = try self.observationIndex ?? BeamObservationIndex(reader: reader, filter: filter,
                            trajectory: trajectory, while: { !token.isCancelled })
                        self.observationIndex = index
                        let points = try index.visibleDetail(near: hit, viewProjection: matrix, key: index.key, progress: token)
                        guard !points.isEmpty, !token.isCancelled, let buffer = points.withUnsafeBytes({
                            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
                        }) else { return }
                        let layer = BeamMetalSurface(vertices: buffer, vertexCount: points.count, triangles: nil, indexCount: 0,
                                                     texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
                        DispatchQueue.main.async {
                            guard self.detailRequest === token, !token.isCancelled else { return }
                            self.scanView.zoomDetail = layer
                            self.drawScene()
                        }
                    } catch {
                        // The overview remains available on cancellation, input change or memory pressure.
                    }
                }
            }
        }
    }

    private func drawScene() {
        guard scanView.scene != nil, scanView.bounds.width > 0, scanView.bounds.height > 0 else { return }
        let back = cameraDirection
        let eye = center + distance * back
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        let view = simd_float4x4(columns: (
            SIMD4(right.x, up.x, back.x, 0), SIMD4(right.y, up.y, back.y, 0), SIMD4(right.z, up.z, back.z, 0),
            SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), -simd_dot(back, eye), 1)
        ))
        let aspect = Float(scanView.bounds.width / scanView.bounds.height)
        let scale = BeamViewFraming.projectionScale
        let near = BeamViewFraming.near
        let far = max(100, distance * 4)
        let depth = far / (near - far)
        let projection = simd_float4x4(columns: (
            SIMD4(scale / max(aspect, 1), 0, 0, 0), SIMD4(0, scale * min(aspect, 1), 0, 0),
            SIMD4(0, 0, depth, -1), SIMD4(0, 0, depth * near, 0)
        ))
        let light = traitCollection.userInterfaceStyle == .light
        let background = Self.background(for: traitCollection.userInterfaceStyle)
        refreshDetail(projection * view)
        let frame = BeamMetalFrame(projection: projection * view, view: view, viewZ: back,
                                   background: background, pointSize: 5)
        var marks = BeamMetalMarks()
        if showingModel && showsContours, let contours { marks.shapes = contours.marks }
        if showsRoute, !route.isEmpty {
            let routeColor: SIMD4<Float> = light ? SIMD4(0.43, 0.23, 0.75, 0.9) : SIMD4(0.72, 0.52, 1, 0.82)
            marks.shapes.append(BeamMetalMark(vertices: route, color: routeColor, isLine: true))
        }
        if historyPreview != nil {
            scanView.draw(frame: frame, options: BeamMetalViewOptions(mode: 0, backfaces: true, blendVertexColor: true),
                          cameraImage: nil, scanning: false, marks: marks, showCrosshair: false)
            return
        }
        if measuring && measurementMode == .length {
            marks.points = measurement.map { SIMD4($0, 1) }
        }
        let color = SIMD4<Float>(0.76, 0.59, 1, 1)
        let size = UserDefaults.standard.float(forKey: "MeasuringTextSize")
        for (index, value) in allMeasurements.enumerated() {
            let start = SIMD4(value.start.x, value.start.y, value.start.z, 1)
            let end = SIMD4(value.end.x, value.end.y, value.end.z, 1)
            marks.shapes.append(BeamMetalMark(vertices: [start, end], color: color, isLine: true))
            marks.points.append(contentsOf: [start, end])
            marks.labels[-1 - Int32(index)] = BeamMetalLabel(position: (start + end) / 2, color: color,
                                                             text: distanceText(simd_distance(value.start, value.end)),
                                                             textHeightInMeters: size > 0 ? size : nil)
        }
        func drawOutline(_ points: [SIMD3<Float>], closed: Bool, showVertices: Bool = true) {
            let vertices = points.map { SIMD4($0, 1) }
            if showVertices { marks.points.append(contentsOf: vertices) }
            guard vertices.count >= 2 else { return }
            let edges = (0..<(closed ? vertices.count : vertices.count - 1)).flatMap {
                [vertices[$0], vertices[($0 + 1) % vertices.count]]
            }
            marks.shapes.append(BeamMetalMark(vertices: edges, color: color, isLine: true))
        }
        for (index, area) in allAreas.enumerated() {
            drawOutline(area.points, closed: true)
            marks.labels[Int32.min / 2 + Int32(index)] = BeamMetalLabel(
                position: SIMD4(area.result.center, 1), color: color, text: areaText(area.result.squareMeters),
                textHeightInMeters: size > 0 ? size : nil, accessibilityID: "beam.viewer.area.label.\(index + 1)")
        }
        if measuring && measurementMode == .area {
            drawOutline(areaDraft, closed: false)
        }
        for (index, item) in allSections.enumerated() {
            let section = item.value
            drawOutline(section.outline, closed: true, showVertices: false)
            marks.labels[Int32.min / 4 + Int32(index)] = BeamMetalLabel(
                position: SIMD4(section.center, 1), color: color, text: sectionText(section),
                textHeightInMeters: size > 0 ? size : nil, accessibilityID: "beam.viewer.section.label.\(index + 1)",
                offsetY: Self.sectionLabelOffset)
        }
        let pipeColor = SIMD4<Float>(0.55, 0.9, 0.87, 1)
        for pipe in pipeNetwork.axes {
            marks.shapes.append(BeamMetalMark(vertices: [
                SIMD4(pipe.start.x, pipe.start.y, pipe.start.z, 1),
                SIMD4(pipe.end.x, pipe.end.y, pipe.end.z, 1)
            ], color: pipeColor, isLine: true))
        }
        if !measuring {
            if !detectedAxisMarks.isEmpty {
                marks.shapes.append(BeamMetalMark(vertices: detectedAxisMarks, color: SIMD4(1, 0.76, 0.31, 0.68), isLine: true))
            }
            marks.shapes.append(contentsOf: equipmentMarks)
            marks.shapes.append(contentsOf: pipeTopologyMarks)
        }
        if let pipeCandidate {
            let axis = pipeCandidateProjectAxis ?? BeamLivePipeAlignment.Axis(measured: pipeCandidate)
            marks.shapes.append(BeamMetalMark(vertices: [SIMD4(axis.start, 1), SIMD4(axis.end, 1)],
                                               color: SIMD4(1, 0.76, 0.31, 1), isLine: true))
        }
        scanView.draw(frame: frame, options: BeamMetalViewOptions(mode: showingModel ? 2 : 0, backfaces: !hidesBackfaces,
                                                                blendVertexColor: true, eyeDomeLighting: !showingModel && eyeDomeLighting),
                      cameraImage: nil, scanning: false, marks: marks,
                      showCrosshair: measuring && !deletingMeasurement)
        drawMeasurementLoupe()
    }

    private func prepareMeasurementDrag(at finger: CGPoint) {
        guard measuring, progress == nil, !picking, !deletingMeasurement, historyPreview == nil,
              drag == nil, let request = grip(at: finger), let aim = request.origins.first else { return }
        armedDrag = request
        showMeasurementLoupe(near: finger, aimingAt: request.origins.count == 1 ? aim : finger)
    }

    private func showMeasurementLoupe(near finger: CGPoint, aimingAt aim: CGPoint) {
        let available = view.safeAreaLayoutGuide.layoutFrame.intersection(scanView.frame).insetBy(dx: 8, dy: 8)
        guard !available.isNull, min(available.width, available.height) >= 100 else { return }
        if loupe == nil {
            let surface = scanView.makeMeasurementLoupe()
            let host = UIHostingController(rootView: BeamMeasurementLoupe(renderView: surface))
            addChild(host)
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            host.view.accessibilityElementsHidden = true
            host.view.isHidden = true
            view.addSubview(host.view)
            host.didMove(toParent: self)
            loupe = (host, surface)
        }
        guard let loupe else { return }
        let wasHidden = loupe.host.view.isHidden
        let diameter = min(144, min(available.width, available.height) * 0.55)
        let position = BeamMeasurementLoupeLayout.frame(
            near: scanView.convert(finger, to: view), in: available, diameter: diameter
        )
        loupe.host.view.bounds.size = position.size
        loupe.host.view.center = CGPoint(x: position.midX, y: position.midY)
        loupe.host.view.isHidden = false
        loupeAim = aim
        loupe.host.view.layoutIfNeeded()
        if wasHidden {
            loupeHasRendered = false
            view.bringSubviewToFront(loupe.host.view)
            #if DEBUG || BEAM_DIAGNOSTICS
            BeamScanTelemetry.shared?.mark("measurement_loupe_shown")
            #endif
            if !UIAccessibility.isReduceMotionEnabled {
                loupe.host.view.transform = CGAffineTransform(scaleX: 0.93, y: 0.93)
                loupe.host.view.alpha = 0
                UIView.animate(withDuration: 0.17, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    loupe.host.view.alpha = 1
                    loupe.host.view.transform = .identity
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.drawMeasurementLoupe() else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    self?.drawMeasurementLoupe()
                }
            }
        } else {
            drawMeasurementLoupe()
        }
    }

    @discardableResult
    private func drawMeasurementLoupe() -> Bool {
        guard let aim = loupeAim, let loupe, !loupe.host.view.isHidden else { return false }
        if loupeRendering {
            loupeNeedsRender = true
            return true
        }
        loupeNeedsRender = false
        loupeRendering = scanView.drawMeasurementLoupe(at: aim, in: loupe.surface) { [weak self] completed in
            guard let self else { return }
            self.loupeRendering = false
            if completed, !self.loupeHasRendered, self.loupeAim != nil {
                self.loupeHasRendered = true
                #if DEBUG || BEAM_DIAGNOSTICS
                BeamScanTelemetry.shared?.mark("measurement_loupe_rendered")
                #endif
            }
            if self.loupeNeedsRender { self.drawMeasurementLoupe() }
        }
        return loupeRendering
    }

    private func hideMeasurementLoupe() {
        armedDrag = nil
        loupeAim = nil
        loupeNeedsRender = false
        guard let loupe, !loupe.host.view.isHidden else { return }
        loupe.host.view.layer.removeAllAnimations()
        loupe.host.view.isHidden = true
        loupe.host.view.alpha = 1
        loupe.host.view.transform = .identity
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.mark("measurement_loupe_hidden")
        #endif
    }

    @objc private func rotate(_ gesture: BeamViewerPanGesture) {
        let translation = gesture.translation(in: scanView)
        if gesture.state == .began {
            drag = armedDrag
            if drag != nil {
                let lines = allMeasurements, areas = allAreas, start = measurement, draft = areaDraft
                let first = draftStart, corners = draftCorners
                dragRollback = { [weak self] in
                    guard let self else { return }
                    self.allMeasurements = lines
                    self.allAreas = areas
                    self.measurement = start
                    self.areaDraft = draft
                    self.draftStart = first
                    self.draftCorners = corners
                    self.drawScene()
                }
            }
        }
        if drag != nil, let start = gesture.touchOrigin {
            if gesture.state == .cancelled || gesture.state == .failed {
                drag = nil
                pickProgress?.cancel()
                dragRollback?()
                dragRollback = nil
                hideMeasurementLoupe()
                return
            }
            let here = gesture.location(in: scanView)
            let shift = CGPoint(x: here.x - start.x, y: here.y - start.y)
            drag?.desired = shift
            drag?.ended = gesture.state == .ended
            if gesture.state == .ended {
                hideMeasurementLoupe()
            } else if let origins = drag?.origins, let origin = origins.first {
                let aim = origins.count == 1 ? CGPoint(x: origin.x + shift.x, y: origin.y + shift.y) : here
                showMeasurementLoupe(near: here, aimingAt: aim)
            }
            moveDrag()
            return
        }
        guard progress == nil else { return }
        gesture.setTranslation(.zero, in: scanView)
        yaw -= Float(translation.x) * 0.008
        pitch = min(1.52, max(-1.52, pitch + Float(translation.y) * 0.008))
        drawScene()
    }

    @objc private func panScan(_ gesture: UIPanGestureRecognizer) {
        guard scanView.bounds.height > 0 else { return }
        let translation = gesture.translation(in: scanView)
        gesture.setTranslation(.zero, in: scanView)
        let back = cameraDirection
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        center += (Float(-translation.x) * right + Float(translation.y) * up) * distance / Float(scanView.bounds.height)
        drawScene()
    }

    @objc private func zoom(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.scale.isFinite, gesture.scale > 0 else { return }
        distance = min(300, max(0.08, distance / Float(gesture.scale)))
        gesture.scale = 1
        drawScene()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIPinchGestureRecognizer || otherGestureRecognizer is UIPinchGestureRecognizer
    }

    @objc private func toggleMeasurement() {
        guard pageHasPoints, progress == nil else { return }
        guard measurementStore != nil else { showStatus("Cannot read measurements"); return }
        measuring.toggle()
        resetPipeTool()
        measurement.removeAll()
        areaDraft.removeAll()
        draftCorners.removeAll()
        drag = nil
        updateControls()
        drawScene()
    }

    private func grip(at location: CGPoint) -> Drag? {
        switch measurementMode {
        case .length:
            return lengthGrip(at: location)
        case .area:
            return areaGrip(at: location)
        case .circumference:
            guard let index = sectionIndex(at: location) else { return nil }
            return Drag(target: .section(index), origins: [location])
        }
    }

    private func lengthGrip(at location: CGPoint) -> Drag? {
        func distance(to point: CGPoint) -> CGFloat { hypot(point.x - location.x, point.y - location.y) }
        if let first = measurement.first.flatMap({ scanView.projectedLocation(of: $0) }), distance(to: first) <= 24 {
            return Drag(target: .draftLength, origins: [first])
        }
        for (index, value) in allMeasurements.enumerated().reversed() {
            guard let start = scanView.projectedLocation(of: value.start),
                  let end = scanView.projectedLocation(of: value.end) else { continue }
            let startDistance = distance(to: start), endDistance = distance(to: end)
            let nearestEnd = min(startDistance, endDistance)
            if let midpoint = scanView.projectedLocation(of: (value.start + value.end) / 2) {
                let middleDistance = distance(to: midpoint)
                if middleDistance <= 30 && (nearestEnd > 24 || middleDistance <= nearestEnd) {
                    return Drag(target: .length(index, endpoint: nil), origins: [start, end])
                }
            }
            if nearestEnd <= 24 {
                let nearerStart = startDistance <= endDistance
                return Drag(target: .length(index, endpoint: nearerStart ? 0 : 1), origins: [nearerStart ? start : end])
            }
        }
        return nil
    }

    private func areaGrip(at location: CGPoint) -> Drag? {
        func distance(_ point: CGPoint) -> CGFloat { hypot(point.x - location.x, point.y - location.y) }
        func vertex(in points: [SIMD3<Float>]) -> (index: Int, point: CGPoint, distance: CGFloat)? {
            points.enumerated().compactMap { index, value in
                scanView.projectedLocation(of: value).map { (index, $0, distance($0)) }
            }.filter { $0.2 <= 24 }.min { $0.2 < $1.2 }
        }
        if let corner = vertex(in: areaDraft) { return Drag(target: .draftArea(corner.index), origins: [corner.point]) }
        for (index, area) in allAreas.enumerated().reversed() {
            let corner = vertex(in: area.points)
            if let middle = scanView.projectedLocation(of: area.result.center),
               distance(middle) <= min(30, corner?.distance ?? 30) {
                return Drag(target: .area(index, vertex: nil), origins: [middle])
            }
            if let corner { return Drag(target: .area(index, vertex: corner.index), origins: [corner.point]) }
        }
        return nil
    }

    private func moveDrag() {
        guard var request = drag, !request.picking else { return }
        if case .section(let index) = request.target {
            guard request.ended, let first = request.origins.first else { return }
            drag = nil
            dragRollback = nil
            pickMeasure(at: CGPoint(x: first.x + request.desired.x, y: first.y + request.desired.y),
                        replacingSection: index)
            return
        }
        if request.desired == request.submitted {
            if request.ended { drag = nil; dragRollback = nil; saveMeasurements() }
            return
        }
        request.picking = true
        request.submitted = request.desired
        drag = request
        let points = request.origins.map { CGPoint(x: $0.x + request.desired.x, y: $0.y + request.desired.y) }
        resolve(points) { [weak self] values, message in
            guard let self, self.drag?.id == request.id else { return }
            self.drag?.picking = false
            guard self.drag?.desired == request.submitted else { self.moveDrag(); return }
            if let first = values?.first {
                self.applyDrag(request.target, first: first, second: values?.dropFirst().first)
                if let projected = self.scanView.projectedLocation(of: first.position), self.loupeAim != nil {
                    self.loupeAim = projected
                }
                self.drawScene()
            } else {
                self.dragRollback?()
                if let message { self.showStatus(message) }
                if self.drag?.ended == true {
                    self.drag = nil
                    self.dragRollback = nil
                } else {
                    // An invalid last location must not persist a previous successful sample.
                    self.drag?.submitted = .zero
                }
                return
            }
            self.moveDrag()
        }
    }

    private func applyDrag(_ target: DragTarget, first: Origin, second: Origin?) {
        func translated(_ old: Origin, to position: SIMD3<Float>) -> Origin {
            Origin(id: old.id, position: position, mode: .translated, trajectoryID: measurementTrajectoryID)
        }
        switch target {
        case .draftLength:
            if !measurement.isEmpty { measurement[0] = first.position; draftStart = first.replacing(draftStart) }
        case .length(let index, let endpoint):
            guard allMeasurements.indices.contains(index) else { return }
            var line = allMeasurements[index]
            if let endpoint {
                if endpoint == 0 { line.start = first.position } else { line.end = first.position }
                line.origins[endpoint] = first.replacing(line.origins[endpoint])
            } else if let second {
                let shift = ((first.position - line.start) + (second.position - line.end)) * 0.5
                line.start += shift
                line.end += shift
                line.origins = [translated(line.origins[0], to: line.start), translated(line.origins[1], to: line.end)]
            }
            allMeasurements[index] = line
        case .draftArea(let index):
            guard areaDraft.indices.contains(index) else { return }
            areaDraft[index] = first.position
            draftCorners[index] = first.replacing(draftCorners[index])
        case .area(let index, let vertex):
            guard allAreas.indices.contains(index) else { return }
            let previous = allAreas[index]
            var points = previous.points, origins = previous.origins
            if let vertex {
                points[vertex] = first.position
                origins[vertex] = first.replacing(origins[vertex])
            } else {
                points = points.map { $0 + (first.position - previous.result.center) }
                origins = zip(origins, points).map { translated($0, to: $1) }
            }
            if let result = BeamSurfaceArea.measure(points) {
                allAreas[index] = MeasuredArea(points: points, result: result, origins: origins)
            } else { dragRollback?() }
        case .section: break
        }
    }

    @objc private func selectPoint(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: scanView)
        if deletingPipeObjects { removePipeObject(at: location); return }
        if reviewingEquipment { pickDetectedEquipment(at: location); return }
        if reviewingPipeAxes { pickDetectedAxis(at: location); return }
        if selectingPipe { pickPipe(at: location); return }
        if deletingMeasurement {
            deleteMeasurement(at: location)
            return
        }
        pickMeasure(at: location)
    }

    private func showCoverageRecap() {
        let reader = reader, filter = filter
        perform(title: NSLocalizedString("Areas to revisit", comment: ""), detail: Self.text("Checking saved depth"),
                event: "coverage_review", unloadScene: false, work: { progress, _ -> [BeamCoverageRecap.Patch] in
            let regions = try BeamCoverageSummary.regions(reader: reader, filter: filter, while: { !progress.isCancelled })
            let context = CIContext(options: [.cacheIntermediates: false])
            return try regions.map { region in
                try autoreleasepool {
                    let frame = try reader.readFrame(inSelectedBlock: region.selectedBlock, at: region.frameInBlock,
                                                     while: { !progress.isCancelled })
                    let geometry = frame.metadata.geometry
                    let camera = geometry.cameraToWorld.inverse * SIMD4(region.position, 1)
                    guard camera.z < 0 else { throw BeamScanStore.StoreError.invalidFrame }
                    let k = geometry.intrinsics.columns
                    let x = CGFloat(k.2.x - camera.x * k.0.x / camera.z)
                    let y = CGFloat(k.2.y + camera.y * k.1.y / camera.z)
                    let source = try frame.cameraImage()
                    let extent = source.extent
                    let side = min(extent.width, extent.height) * 0.45
                    let crop = CGRect(x: extent.minX + x - side / 2, y: extent.maxY - y - side / 2, width: side, height: side)
                    // Transparent borders preserve the center of the observed patch at an image edge.
                    let image = source.cropped(to: crop)
                        .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                        .transformed(by: CGAffineTransform(scaleX: 256 / side, y: 256 / side))
                    guard let thumbnail = context.createCGImage(image, from: CGRect(x: 0, y: 0, width: 256, height: 256))
                    else { throw BeamScanStore.StoreError.invalidFrame }
                    let orientation = BeamScanPhotoOrientation.uiImage(for: frame.metadata.cameraToWorld)
                    return BeamCoverageRecap.Patch(image: UIImage(cgImage: thumbnail, scale: 1, orientation: orientation),
                                                   reason: region.reason)
                }
            }
        }, completion: { [weak self] result in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            switch result {
            case .success(let patches):
                let recap = BeamCoverageRecap(patches: patches) { [weak self] in
                    self?.dismiss(animated: true) { [weak self] in self?.continueScan() }
                }
                self.present(UIHostingController(rootView: recap), animated: true)
            case .failure(let error): self.showOperationError(error, fallback: "Could not check saved depth")
            }
        })
    }

    private func continueScan() {
        guard let onContinue, progress == nil, !picking else { return }
        close { onContinue() }
    }

    private func invalidateObservationIndex() {
        invalidateDetail()
        pickProgress?.cancel()
        workQueue.async { [weak self] in self?.observationIndex = nil }
    }

    /// Use the same depth check for a tap, the reticle and every movable handle.
    private func resolve(_ locations: [CGPoint], completion: @escaping ([Origin]?, String?) -> Void) {
        let eye = center + distance * cameraDirection, aim = center, size = scanView.bounds.size
        let trajectory = trajectory, reader = reader, filter = filter
        let token = Progress(totalUnitCount: 1)
        pickProgress?.cancel()
        pickProgress = token
        let mode: Origin.Mode = showingModel ? .model : .cloud
        let sourceID = measurementTrajectoryID
        let check = depthPicking
        if check && showingModel && selectedTrajectory == nil {
            pickProgress = nil
            completion(nil, "Choose a geometry mode to check model depth")
            return
        }
        func deliver(_ origins: [Origin]?, _ message: String?) {
            guard pickProgress === token else { return }
            pickProgress = nil
            guard !token.isCancelled, size == scanView.bounds.size, aim == center,
                  eye == center + distance * cameraDirection else { completion(nil, nil); return }
            completion(origins, message)
        }
        scanView.pick(at: locations, easierPointCloudPicking: !showingModel, nearbySurface: showingModel) { [weak self] hits in
            guard let self, self.pickProgress === token else { return }
            let seeds = hits.compactMap { $0 }
            guard seeds.count == locations.count else { deliver(nil, "Tap a Visible Scan Point"); return }
            guard check else {
                deliver(seeds.map { Origin(position: $0, mode: mode, trajectoryID: sourceID) }, nil)
                return
            }
            self.workQueue.async { [weak self] in
                guard let self else { return }
                do {
                    let index = try self.observationIndex ?? BeamObservationIndex(reader: reader, filter: filter,
                        trajectory: trajectory, while: { !token.isCancelled })
                    self.observationIndex = index
                    var results: [Origin] = []
                    for hit in seeds {
                        let ray = BeamSurfacePicker.Ray3D(origin: eye, direction: hit - eye, radius: 0.012)
                        switch try index.pick(ray: ray, near: hit, progress: token) {
                        case .confirmed(let sample):
                            let frame = sample.frame
                            let support = BeamMeasurementStore.Support(pass: frame.pass, block: frame.block, frame: frame.frame,
                                                                      timestamp: frame.timestamp, pixel: sample.pixel)
                            results.append(Origin(position: sample.position, mode: .depth,
                                                 trajectoryID: trajectory.identifier, support: support))
                        case .ambiguous:
                            DispatchQueue.main.async { deliver(nil, "Multiple surfaces. Move closer or change the angle.") }
                            return
                        case .missing:
                            DispatchQueue.main.async { deliver(nil, "Depth cannot confirm this point") }
                            return
                        }
                    }
                    let resolved = results
                    DispatchQueue.main.async { deliver(resolved, nil) }
                } catch {
                    DispatchQueue.main.async { deliver(nil, "Depth cannot confirm this point") }
                }
            }
        }
    }

    private func pickMeasure(at location: CGPoint?, replacingSection: Int? = nil) {
        guard measuring, !deletingMeasurement, pageHasPoints, !picking, progress == nil,
              measurementMode != .area || areaDraft.count < 64 else { return }
        picking = true
        updateControls()
        let location = location ?? CGPoint(x: scanView.bounds.midX, y: scanView.bounds.midY)
        let touchedAt = ProcessInfo.processInfo.systemUptime
        resolve([location]) { [weak self] origins, message in
            guard let self else { return }
            self.picking = false
            if let origin = origins?.first {
                let point = origin.position
                if self.measurementMode == .circumference {
                    self.measurePipeSection(at: origin, replacing: replacingSection, touchedAt: touchedAt)
                    return
                }
                if self.measurementMode == .area {
                    if self.areaDraft.allSatisfy({ simd_distance($0, point) >= 0.002 }) {
                        self.areaDraft.append(point)
                        self.draftCorners.append(origin)
                    } else {
                        self.updateControls()
                        self.showStatus("Choose a Different Area Corner")
                        return
                    }
                } else if let first = self.measurement.first {
                    self.allMeasurements.append(Measurement(origins: [self.draftStart ?? Origin(position: first), origin],
                                                             start: first, end: point))
                    self.draftStart = nil
                    self.measurement.removeAll()
                    self.saveMeasurements()
                } else {
                    self.draftStart = origin
                    self.measurement = [point]
                }
            }
            self.updateControls()
            if let message { self.showStatus(message) }
            self.drawScene()
        }
    }

    private func measurePipeSection(at origin: Origin, replacing index: Int?, touchedAt: TimeInterval) {
        #if DEBUG || BEAM_DIAGNOSTICS
        let timing = BeamScanTelemetry.shared.map { _ in BeamPipeFitter.SectionTiming(touchedAt: touchedAt, replacing: index != nil) }
        #else
        let timing: BeamPipeFitter.SectionTiming? = nil
        #endif
        let point = origin.position
        let task = Progress(totalUnitCount: 1)
        progress = task
        updateControls()
        showOperation(BeamOperationState(title: Self.text("Measuring pipe section"), detail: Self.text("Sampling Nearby Depth")))
        let reader = reader, filter = filter, trajectory = trajectory
        workQueue.async { [weak self] in
            let section = try? BeamNativePipeSample.section(reader: reader, at: point, filter: filter, trajectory: trajectory,
                                                           timing: timing, isCancelled: { task.isCancelled })
            DispatchQueue.main.async {
                #if DEBUG || BEAM_DIAGNOSTICS
                defer { if let timing { BeamScanTelemetry.shared?.mark("pipe_section", timing.fields) } }
                #endif
                guard let self, self.progress === task else { return }
                self.hideOperation()
                self.progress = nil
                self.updateControls()
                guard !task.isCancelled else { return }
                guard let section else { self.showStatus("Not enough depth for a pipe section"); return }
                var anchor = origin
                anchor.position = section.center
                if let index {
                    guard self.allSections.indices.contains(index) else { return }
                    self.allSections[index] = MeasuredSection(value: section, origin: anchor.replacing(self.allSections[index].origin))
                } else {
                    self.allSections.append(MeasuredSection(value: section, origin: anchor))
                }
                self.saveMeasurements()
                self.updateControls()
                if let evidence = section.evidence {
                    let advice: String
                    if evidence.nearFitting { advice = Self.text("Move the section away from the fitting") }
                    else if evidence.needsOppositeSide { advice = Self.text("Scan the opposite side of the pipe") }
                    else if let spread = evidence.diameterSpread { advice = Self.text("Diameter range") + " " + pipeMillimeters(spread) }
                    else { advice = Self.text("Stability not assessed") }
                    self.statusMessage = String(format: Self.text("Sector %.0f° · View groups %d"), evidence.angularCoverageDegrees,
                                                evidence.groupCount) + "\n" + advice
                }
                #if DEBUG || BEAM_DIAGNOSTICS
                self.scanView.sectionToPresent = timing?.presentation
                #endif
                self.drawScene()
            }
        }
    }

    private func editSection(_ index: Int) {
        guard allSections.indices.contains(index), presentedViewController == nil, !picking, progress == nil else { return }
        let item = allSections[index]
        let sheet = BeamSectionDetails(section: item.value) { [weak self] info in
            guard let self, self.allSections.indices.contains(index),
                  self.allSections[index].origin.id == item.origin.id else { return }
            var section = item.value
            section.diameterInfo = info
            self.allSections[index] = MeasuredSection(value: section, origin: item.origin)
            self.saveMeasurements()
            self.updateControls()
            self.drawScene()
        }
        present(UIHostingController(rootView: sheet), animated: true)
    }

    private func sectionText(_ section: BeamPipeFitter.Section) -> String {
        let metric = UserDefaults.standard.integer(forKey: "MeasuringUnits") == 0
        let diameter = metric ? pipeMillimeters(section.diameter) : distanceText(section.diameter)
        let circumference = metric ? pipeMillimeters(section.circumference) : distanceText(section.circumference)
        return String(format: Self.text("Ø %@ · circumference %@"), diameter, circumference)
    }

    private func selectMeasurementMode(_ mode: BeamMeasurementMode) {
        guard measuring, measurementMode != mode else { return }
        measurementMode = mode
        drag = nil
        updateControls()
        drawScene()
    }

    private func undoAreaPoint() {
        guard measuring, measurementMode == .area, !areaDraft.isEmpty else { return }
        areaDraft.removeLast()
        draftCorners.removeLast()
        updateControls()
        drawScene()
    }

    private func closeArea() {
        guard measuring, measurementMode == .area, areaDraft.count >= 3 else { return }
        guard let result = BeamSurfaceArea.measure(areaDraft) else {
            showStatus("Area Contour Must Be Simple and Flat")
            return
        }
        allAreas.append(MeasuredArea(points: areaDraft, result: result, origins: draftCorners))
        areaDraft.removeAll()
        draftCorners.removeAll()
        saveMeasurements()
        updateControls()
        drawScene()
    }

    private func outlineDistance(_ points: [SIMD3<Float>], closed: Bool, to location: CGPoint) -> CGFloat {
        let tap = SIMD2(Float(location.x), Float(location.y))
        let projected = points.map { point in
            scanView.projectedLocation(of: point).map { SIMD2(Float($0.x), Float($0.y)) }
        }
        var closest = projected.compactMap { $0.map { simd_distance_squared(tap, $0) } }.min() ?? .infinity
        guard projected.count >= 2 else { return CGFloat(closest.squareRoot()) }
        for index in 0..<(closed ? projected.count : projected.count - 1) {
            let next = (index + 1) % projected.count
            guard let a = projected[index], let b = projected[next] else { continue }
            closest = min(closest, beamDistanceSquaredToSegment(tap, from: a, to: b))
        }
        return CGFloat(closest.squareRoot())
    }

    private func labelDistance(to location: CGPoint, center: SIMD3<Float>, offsetY: Float = 0) -> CGFloat {
        guard let projected = scanView.projectedLocation(of: center) else { return .infinity }
        return hypot(projected.x - location.x, projected.y + CGFloat(offsetY) - location.y)
    }

    private func sectionDistance(_ section: BeamPipeFitter.Section, to location: CGPoint) -> CGFloat {
        min(labelDistance(to: location, center: section.center, offsetY: Self.sectionLabelOffset) / 30,
            outlineDistance(section.outline, closed: true, to: location) / 24)
    }

    private func sectionIndex(at location: CGPoint) -> Int? {
        allSections.indices.reversed().first { sectionDistance(allSections[$0].value, to: location) <= 1 }
    }

    private func deleteMeasurement(at location: CGPoint) {
        guard progress == nil, !picking else { return }
        var nearest: (distance: CGFloat, delete: () -> Void)?
        func consider(_ distance: CGFloat, delete: @escaping () -> Void) {
            guard distance <= 1, nearest.map({ distance < $0.distance }) ?? true else { return }
            nearest = (distance, delete)
        }
        func considerDraft(_ points: [SIMD3<Float>], at path: ReferenceWritableKeyPath<BeamNativeScanViewController, [SIMD3<Float>]>) {
            consider(outlineDistance(points, closed: false, to: location) / 24) { [weak self] in
                guard let self else { return }
                let corners = self.draftCorners, start = self.draftStart
                self[keyPath: path] = []
                if path == \.areaDraft { self.draftCorners = [] } else { self.draftStart = nil }
                self.rememberMeasurementDeletion { [weak self] in
                    self?[keyPath: path] = points
                    if path == \.areaDraft { self?.draftCorners = corners } else { self?.draftStart = start }
                }
            }
        }
        if measuring {
            if measurementMode == .area { considerDraft(areaDraft, at: \.areaDraft) }
            if measurementMode == .length { considerDraft(measurement, at: \.measurement) }
        }
        func considerSaved<Item>(_ items: [Item], at path: ReferenceWritableKeyPath<BeamNativeScanViewController, [Item]>,
                                 distance: (Item) -> CGFloat) {
            for index in items.indices.reversed() {
                consider(distance(items[index])) { [weak self] in
                    guard let self else { return }
                    let removed = self[keyPath: path].remove(at: index)
                    self.rememberMeasurementDeletion { [weak self] in self?[keyPath: path].insert(removed, at: index) }
                    self.saveMeasurements()
                }
            }
        }
        considerSaved(allMeasurements, at: \.allMeasurements) { line in
            min(labelDistance(to: location, center: (line.start + line.end) * 0.5) / 30,
                outlineDistance([line.start, line.end], closed: false, to: location) / 24)
        }
        considerSaved(allAreas, at: \.allAreas) { area in
            min(labelDistance(to: location, center: area.result.center) / 30,
                outlineDistance(area.points, closed: true, to: location) / 24)
        }
        considerSaved(allSections, at: \.allSections) { sectionDistance($0.value, to: location) }
        guard let nearest else { return }
        nearest.delete()
        updateControls()
        drawScene()
    }

    private func areaText(_ squareMeters: Float) -> String {
        let metric = UserDefaults.standard.integer(forKey: "MeasuringUnits") == 0
        let format = Self.text(metric ? "%.2f m²" : "%.2f ft²")
        return String(format: format, locale: .current, metric ? squareMeters : squareMeters * 10.76391)
    }

    private func checkMeasurementSupport() {
        supportCheck?.cancel()
        guard let saved = measurementStore?.document, saved.origins?.contains(where: { $0.support != nil }) == true else {
            supportMissing = false
            return
        }
        let token = Progress(totalUnitCount: 1), reader = reader
        supportCheck = token
        workQueue.async { [weak self] in
            let missing: Bool
            do {
                var remaining = Set((saved.origins ?? []).compactMap(\.support))
                let passes = try reader.capturePasses(while: { !token.isCancelled })
                let byBlock = Dictionary(grouping: remaining, by: \.block)
                try reader.forEachLocatedMetadata(while: { !token.isCancelled }) { _, physical, ordinal, metadata in
                    guard let expected = byBlock[physical] else { return }
                    for ref in expected where ref.frame == ordinal && ref.timestamp == metadata.timestamp {
                        if ref.pixel.x < metadata.depthWidth && ref.pixel.y < metadata.depthHeight,
                           passes.contains(where: { $0.id == ref.pass && $0.included && $0.blocks.contains(physical) }) {
                            remaining.remove(ref)
                        }
                    }
                }
                missing = !remaining.isEmpty
            } catch { missing = true }
            DispatchQueue.main.async {
                guard let self, self.supportCheck === token, !token.isCancelled else { return }
                self.supportMissing = missing
                self.refreshStatus()
            }
        }
    }

    private func saveMeasurements() {
        guard let geometry = pipeKey, let store = measurementStore else { return }
        var document = BeamMeasurementStore.SavedMeasurements(version: 4, geometry: geometry, lines: allMeasurements,
            areas: allAreas.map(\.points), sections: allSections.isEmpty ? nil : allSections.map(\.value))
        document.marker = BeamMeasurementStore.marker
        document.origins = allMeasurements.flatMap(\.origins) + allAreas.flatMap(\.origins) + allSections.map(\.origin)
        document.updateDiameterVersion()
        store.persist(document)
        checkMeasurementSupport()
        refreshStatus()
    }

    private func presentMeasurementRecovery(_ store: BeamMeasurementStore, completion: (() -> Void)?) {
        let explanation = store.hasDraft
            ? "The scan was not changed. Your draft will reopen on this device."
            : "Changes are only in memory"
        let alert = UIAlertController(title: store.issue?.localizedDescription ?? Self.text("Cannot save measurements"),
                                      message: Self.text(explanation), preferredStyle: .alert)
        let retry = UIAlertAction(title: Self.text("Retry"), style: .default) { [weak self] _ in
            store.retry()
            self?.refreshStatus()
            self?.close(completion: completion)
        }
        retry.accessibilityIdentifier = "beam.measurements.retry"
        alert.addAction(retry)
        if store.hasDraft {
            let keep = UIAlertAction(title: Self.text("Close and Keep Draft"), style: .default) { [weak self] _ in
                self?.finishClosing(completion: completion)
            }
            keep.accessibilityIdentifier = "beam.measurements.keepDraft"
            alert.addAction(keep)
        }
        alert.addAction(UIAlertAction(title: Self.text("Share Measurement Copy"), style: .default) { [weak self] _ in
            guard let self, let document = store.document else { return }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("measurements.json")
                try JSONEncoder().encode(document).write(to: url, options: .atomic)
                self.share(url, cleanup: folder)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                self.showStatus("Cannot save measurements")
            }
        })
        let stay = UIAlertAction(title: Self.text("Keep Editing"), style: .cancel)
        stay.accessibilityIdentifier = "beam.measurements.stay"
        alert.addAction(stay)
        present(alert, animated: true)
    }

    private var pipeItems: [BeamAction] {
        var items = [BeamAction.action(title: NSLocalizedString(selectingPipe ? "Cancel Pipe Selection" : "Find Pipe", comment: ""),
                                        image: UIImage(systemName: "scope"),
                                        state: selectingPipe ? .on : .off,
                                        identifier: selectingPipe ? "beam.viewer.pipes.cancel" : "beam.viewer.pipes.find") { [weak self] in
            guard let self, self.pageHasPoints else { return }
            self.selectingPipe.toggle()
            self.reviewingPipeAxes = false
            self.reviewingEquipment = false
            self.equipmentCandidate = nil
            self.pipeCandidate = nil
            if self.selectingPipe { self.endMeasurementForPipeSelection() }
            self.updateControls()
            self.drawScene()
        }]
        if !detectedAxisMarks.isEmpty {
            items.insert(.action(title: Self.text(reviewingPipeAxes ? "Finish Reviewing Axes" : "Review Detected Axes"),
                                 image: UIImage(systemName: "line.diagonal"),
                                 state: reviewingPipeAxes ? .on : .off, identifier: "beam.viewer.pipes.detected") { [weak self] in
                guard let self, self.pageHasPoints else { return }
                self.reviewingPipeAxes.toggle()
                self.selectingPipe = false
                self.reviewingEquipment = false
                self.equipmentCandidate = nil
                self.pipeCandidate = nil
                if self.reviewingPipeAxes { self.endMeasurementForPipeSelection() }
                self.updateControls()
                self.drawScene()
            }, at: 0)
        }
        if pipeCandidate != nil {
            items.append(.action(title: NSLocalizedString("Confirm Pipe Axis", comment: ""),
                                 image: UIImage(systemName: "checkmark"),
                                 identifier: "beam.viewer.pipes.confirm") { [weak self] in
                guard let self, let pipe = self.pipeCandidate else { return }
                var updated = self.pipeNetwork
                let axis = self.pipeCandidateProjectAxis.map { BeamPipeNetwork.AxisOverride(start: $0.start, end: $0.end) }
                updated.append(pipe, projectAxis: axis, detectionID: self.pipeCandidateTrackID)
                do { try self.saveNetwork(updated); self.pipeCandidate = nil; self.updateControls(); self.drawScene() }
                catch { self.showOperationError(error, fallback: "Could Not Save Pipe Axes") }
            })
            items.append(.action(title: NSLocalizedString("Discard Pipe Candidate", comment: ""), image: UIImage(systemName: "xmark")) { [weak self] in
                self?.pipeCandidate = nil
                self?.updateControls()
                self?.drawScene()
            })
        }
        if !pendingEquipment.isEmpty {
            items.append(.action(title: Self.text(reviewingEquipment ? "Finish Selecting Equipment" : "Select Detected Equipment"),
                                 image: UIImage(systemName: "shippingbox"), state: reviewingEquipment ? .on : .off,
                                 identifier: "beam.viewer.equipment.select") { [weak self] in
                guard let self, self.pageHasPoints else { return }
                self.reviewingEquipment.toggle()
                self.equipmentCandidate = nil
                self.selectingPipe = false
                self.reviewingPipeAxes = false
                self.pipeCandidate = nil
                if self.reviewingEquipment { self.endMeasurementForPipeSelection() }
                self.updateControls()
                self.drawScene()
            })
        }
        if equipmentCandidate != nil {
            items.append(.action(title: Self.text("Confirm Equipment"), image: UIImage(systemName: "checkmark"),
                                 identifier: "beam.viewer.equipment.confirm") { [weak self] in
                guard let self, let box = self.equipmentCandidate else { return }
                var updated = self.pipeNetwork
                guard updated.confirmEquipment(box) else { return }
                do {
                    try self.saveNetwork(updated)
                    self.equipmentCandidate = nil
                    self.updateControls()
                    self.drawScene()
                } catch {
                    self.showOperationError(error, fallback: "Could Not Save Equipment")
                }
            })
            items.append(.action(title: Self.text("Discard Equipment Selection"), image: UIImage(systemName: "xmark")) { [weak self] in
                self?.equipmentCandidate = nil
                self?.updateControls()
                self?.drawScene()
            })
        }
        if !pendingDetectedPipes.isEmpty || !pendingEquipment.isEmpty || pipeNetwork.hasGeometry {
            items.append(.action(title: NSLocalizedString("Remove Pipe Objects", comment: ""),
                                 image: UIImage(systemName: "trash"), identifier: "beam.viewer.pipes.remove") { [weak self] in
                guard let self else { return }
                self.endMeasurementForPipeSelection()
                self.resetPipeTool()
                self.deletingPipeObjects = true
                self.updateControls()
                self.drawScene()
            })
        }
        if pipeNetwork.hasGeometry {
            items.append(.action(title: NSLocalizedString("Edit Pipe Network", comment: ""),
                                 image: UIImage(systemName: "point.3.connected.trianglepath.dotted"),
                                 identifier: "beam.viewer.pipes.network") {
                [weak self] in self?.editNetwork()
            })
        }
        return items
    }

    private func rememberMeasurementDeletion(_ undo: @escaping () -> Void) {
        measurementDeletionUndo.append(undo)
    }

    private func undoMeasurementDeletion() {
        guard let undo = measurementDeletionUndo.popLast() else { return }
        undo()
        saveMeasurements()
        updateControls()
        drawScene()
    }

    private func resetPipeTool() {
        selectingPipe = false
        reviewingPipeAxes = false
        reviewingEquipment = false
        deletingPipeObjects = false
        pipeCandidate = nil
        equipmentCandidate = nil
        pipeDeletionUndo.removeAll()
    }

    private func leavePipeTool() {
        resetPipeTool()
        updateControls()
        drawScene()
    }

    private func endMeasurementForPipeSelection() {
        measuring = false
        measurementDeletionUndo.removeAll()
        deletingMeasurement = false
        measurement.removeAll()
        areaDraft.removeAll()
        draftCorners.removeAll()
        drag = nil
    }

    private func updateDetectedAxes() {
        let visible = automaticPipeObjects.showingEdits(pipeNetwork)
        detectedProjectAxes = visible.projectAxes
        detectedEquipment = visible.equipment
        pipeTopologyMarks = BeamMetalMarks.topologyShapes(visible)
        let approved = pipeNetwork.segments.map(\.measurement)
        pendingDetectedPipes = visible.tracks.filter { track in
            !approved.contains { BeamLivePipeTracker.overlappingAxes(track.fit, $0) }
        }
        detectedAxisMarks = pendingDetectedPipes.flatMap { track in
            let axis = detectedProjectAxes[track.id] ?? BeamLivePipeAlignment.Axis(measured: track.fit)
            return [SIMD4(axis.start, 1), SIMD4(axis.end, 1)]
        }
    }

    private func updateEquipmentMarks() {
        pendingEquipment = detectedEquipment.filter { !pipeNetwork.containsEquipment($0) }
        let unselected = pendingEquipment.filter { $0.key != equipmentCandidate?.key }
        equipmentMarks = BeamMetalMarks.equipmentShapes(unselected)
        equipmentMarks += BeamMetalMarks.equipmentShapes(pipeNetwork.equipment.map(\.measurement),
                                                         color: SIMD4(0.48, 0.98, 0.90, 1))
        if let equipmentCandidate {
            equipmentMarks += BeamMetalMarks.equipmentShapes([equipmentCandidate], color: SIMD4(0.76, 0.65, 1, 1))
        }
    }

    private func pickDetectedEquipment(at location: CGPoint) {
        guard pageHasPoints, progress == nil else { return }
        var nearest: (box: BeamPipeEquipment, distance: CGFloat)?
        for box in pendingEquipment {
            guard let center = scanView.projectedLocation(of: box.center) else { continue }
            let bounds = box.corners.compactMap { scanView.projectedLocation(of: $0) }.reduce(CGRect.null) {
                $0.union(CGRect(origin: $1, size: .zero))
            }
            guard bounds.insetBy(dx: -12, dy: -12).contains(location) else { continue }
            let distance = hypot(center.x - location.x, center.y - location.y)
            if distance < (nearest?.distance ?? .infinity) { nearest = (box, distance) }
        }
        guard let nearest else { return }
        equipmentCandidate = nearest.box
        reviewingEquipment = false
        updateControls()
        drawScene()
    }

    private func pickDetectedAxis(at location: CGPoint) {
        guard pageHasPoints, progress == nil else { return }
        let tap = SIMD2(Float(location.x), Float(location.y))
        var nearest: (distanceSquared: Float, index: Int)?
        for (index, track) in pendingDetectedPipes.enumerated() {
            let axis = detectedProjectAxes[track.id] ?? BeamLivePipeAlignment.Axis(measured: track.fit)
            guard let start = scanView.projectedLocation(of: axis.start),
                  let end = scanView.projectedLocation(of: axis.end) else { continue }
            let error = beamDistanceSquaredToSegment(tap, from: SIMD2(Float(start.x), Float(start.y)),
                                                      to: SIMD2(Float(end.x), Float(end.y)))
            if error <= 24 * 24, error < (nearest?.distanceSquared ?? .infinity) {
                nearest = (error, index)
            }
        }
        guard let nearest else { return }
        let track = pendingDetectedPipes[nearest.index]
        pipeCandidate = track.fit
        pipeCandidateTrackID = track.id
        pipeCandidateProjectAxis = detectedProjectAxes[track.id]
        reviewingPipeAxes = false
        updateControls()
        drawScene()
    }

    private func removePipeObject(at location: CGPoint) {
        guard pageHasPoints, progress == nil else { return }
        let tap = SIMD2(Float(location.x), Float(location.y))
        var nearest: (PipeObject, Float)?
        func consider(_ object: PipeObject, distance: Float) {
            guard distance <= 24 * 24, distance < (nearest?.1 ?? .infinity) else { return }
            nearest = (object, distance)
        }
        func lineDistance(_ start: SIMD3<Float>, _ end: SIMD3<Float>) -> Float {
            guard let a = scanView.projectedLocation(of: start), let b = scanView.projectedLocation(of: end) else {
                return .infinity
            }
            return beamDistanceSquaredToSegment(tap, from: SIMD2(Float(a.x), Float(a.y)), to: SIMD2(Float(b.x), Float(b.y)))
        }
        func boxDistance(_ box: BeamPipeEquipment) -> Float {
            let corners = box.corners
            var distance = Float.infinity
            for (index, corner) in corners.enumerated() {
                for bit in [1, 2, 4] where index & bit == 0 {
                    distance = min(distance, lineDistance(corner, corners[index | bit]))
                }
            }
            if let center = scanView.projectedLocation(of: box.center) {
                distance = min(distance, simd_distance_squared(tap, SIMD2(Float(center.x), Float(center.y))) + 64)
            }
            return distance
        }
        for segment in pipeNetwork.segments { consider(.segment(segment.id), distance: lineDistance(segment.start, segment.end)) }
        for element in pipeNetwork.equipment { consider(.equipment(element.id), distance: boxDistance(element.measurement)) }
        for track in pendingDetectedPipes {
            let axis = detectedProjectAxes[track.id] ?? BeamLivePipeAlignment.Axis(measured: track.fit)
            consider(.detectedAxis(track.id), distance: lineDistance(axis.start, axis.end))
        }
        for box in pendingEquipment { consider(.detectedEquipment(box.key), distance: boxDistance(box)) }
        guard let (selected, _) = nearest else { return }
        let previous = pipeNetwork
        var updated = previous
        switch selected {
        case .detectedAxis(let id): updated.hideDetection(id)
        case .detectedEquipment(let key): updated.hideEquipment(key)
        case .segment(let id):
            if let segment = previous.segments.first(where: { $0.id == id }), segment.detectionID == nil {
                let matched = automaticPipeObjects.tracks
                    .filter { BeamLivePipeTracker.overlappingAxes($0.fit, segment.measurement) }
                    .min { first, second in
                        let center = (segment.measurement.start + segment.measurement.end) * 0.5
                        return simd_distance_squared(center, (first.fit.start + first.fit.end) * 0.5)
                            < simd_distance_squared(center, (second.fit.start + second.fit.end) * 0.5)
                    }
                if let matched { updated.hideDetection(matched.id) }
            }
            updated.removeSegment(id)
        case .equipment(let id): updated.removeEquipment(id)
        }
        do {
            try saveNetwork(updated)
            pipeDeletionUndo.append(previous)
            updateControls()
        } catch { showOperationError(error, fallback: "Could Not Save Pipe Axes") }
    }

    private func undoPipeDeletion() {
        guard let previous = pipeDeletionUndo.last else { return }
        do {
            try saveNetwork(previous)
            pipeDeletionUndo.removeLast()
            updateControls()
        } catch { showOperationError(error, fallback: "Could Not Save Pipe Axes") }
    }

    private func pickPipe(at location: CGPoint) {
        guard selectingPipe, pageHasPoints, !picking, progress == nil else { return }
        picking = true
        updateControls()
        scanView.pick(at: location, easierPointCloudPicking: !showingModel) { [weak self] point in
            guard let self else { return }
            self.picking = false
            guard let point else { self.updateControls(); self.showStatus("Tap a Visible Scan Point"); return }
            let reader = self.reader, filter = self.filter, trajectory = self.trajectory
            self.perform(title: NSLocalizedString("Fitting Pipe", comment: ""), detail: Self.text("Sampling Nearby Depth"), unloadScene: false, work: { progress, _ in
                let fit = try BeamNativePipeSample.fit(reader: reader, at: point, filter: filter, trajectory: trajectory,
                                                      isCancelled: { progress.isCancelled })
                if progress.isCancelled { throw CancellationError() }
                return fit
            }, completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let fit?):
                    self.selectingPipe = false
                    self.pipeCandidate = fit
                    self.updateControls()
                    self.drawScene()
                case .success(nil):
                    self.showPipeRetry()
                case .failure(is CancellationError):
                    self.selectingPipe = false
                    self.updateControls()
                case .failure(let error):
                    self.showPipeRetry()
                    NSLog("Beam pipe fit failed: %@", error.localizedDescription)
                }
            })
        }
    }

    private func showPipeRetry() {
        statusMessage = NSLocalizedString("Could Not Find Pipe", tableName: "ScanLibrary",
                                        value: "Could not find a pipe. Tap another surface scanned from several sides.",
                                        comment: "")
    }

    private func saveNetwork(_ network: BeamPipeNetwork) throws {
        guard let key = pipeKey, let store = pipeStore else { throw CocoaError(.fileWriteUnknown) }
        try store.saveNetwork(network, for: key)
        pipeNetwork = network
        updateDetectedAxes()
        updateEquipmentMarks()
        updateControls()
        drawScene()
    }

    private func editNetwork() {
        guard let key = pipeKey, presentedViewController == nil else { return }
        let editor = BeamPipeNetworkEditor(network: pipeNetwork, onSave: { [weak self] network in
            try self?.saveNetwork(network)
        }, onShare: { [weak self] network in
            guard let self else { return }
            let directory = Self.temporaryExportDirectory()
            let url = directory.appendingPathComponent("Beam-Pipes.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            do { try BeamPipeExchange.json(network, geometry: key).write(to: url, options: .atomic) }
            catch { try? FileManager.default.removeItem(at: directory); throw error }
            self.dismiss(animated: true) { [weak self] in self?.share(url, cleanup: directory) }
        }, onClose: { [weak self] in self?.dismiss(animated: true) })
        present(UIHostingController(rootView: editor), animated: true)
    }

}

private struct BeamCaptureHistoryView: View {
    let passes: [BeamScanStore.CapturePass]
    let selected: Range<Int>?
    let close: () -> Void
    let workingScan: () -> Void
    let allPasses: () -> Void
    let inspect: (BeamScanStore.CapturePass, String) -> Void
    let changeInclusion: (BeamScanStore.CapturePass) -> Void

    private let includedSymbol = "checkmark.circle.fill"
    private let excludedSymbol = "circle.dashed"
    private var includedCount: Int { passes.filter(\.included).count }

    private func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button(action: workingScan) {
                        Label(text("Working Point Cloud"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("beam.viewer.history.working")
                    Button(action: allPasses) {
                        Label(text("Entire Recording"), systemImage: "square.stack")
                    }
                    .accessibilityIdentifier("beam.viewer.history.all")
                    .disabled(passes.isEmpty)
                } footer: {
                    Text(text("The working scan, model and exports use included passes. The entire recording also shows excluded passes."))
                }
                Section {
                    ForEach(Array(passes.enumerated()), id: \.element.id) { number, pass in
                        passRow(pass, number: number)
                    }
                } footer: {
                    if passes.contains(where: \.inferred) {
                        Text(text("Pass boundaries in older scans are estimated from recording pauses."))
                    }
                }
            }
            .navigationTitle(text("Capture History"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("Close"), action: close)
                        .accessibilityIdentifier("beam.viewer.history.close")
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func passRow(_ pass: BeamScanStore.CapturePass, number: Int) -> some View {
        let title = number == 0 ? text("Initial Pass") : String(format: text("Additional Pass %d"), number)
        let count = String(format: text("Frames: %d"), pass.frameCount)
        let status = text(pass.included ? "Included in Working Scan" : "Excluded from Working Scan")
        let time = pass.startDate?.formatted(date: .omitted, time: .standard)
        let detail = [time, count, status].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 10) {
            Button {
                inspect(pass, title)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: selected == pass.blocks ? "eye.fill" : "eye")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 25)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.body.weight(.medium))
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("beam.viewer.history.pass.\(number)")
            .accessibilityAddTraits(selected == pass.blocks ? .isSelected : [])
            Button {
                changeInclusion(pass)
            } label: {
                Image(systemName: pass.included ? includedSymbol : excludedSymbol)
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(pass.included && includedCount == 1)
            .accessibilityLabel(text(pass.included ? "Exclude Pass" : "Restore Pass"))
            .accessibilityIdentifier("beam.viewer.history.include.\(number)")
        }
    }
}

enum BeamScanLibraryImport {
    static func nativeDirectory(in documents: URL) -> URL {
        documents.appendingPathComponent("BeamCaptureChecks", isDirectory: true)
    }

    enum Phase {
        case copying(BeamScanStore.Reader.CopyProgress)
        case annotations
    }

    static func copy(from source: URL, to documents: URL, progress: Progress, report: (Phase) -> Void) throws {
        let obtainedAccess = source.startAccessingSecurityScopedResource()
        defer { if obtainedAccess { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { source in
            do {
                try copyCoordinated(source, to: documents, progress: progress, report: report)
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError { throw error }
    }

    private static func copyCoordinated(_ source: URL, to documents: URL, progress: Progress,
                                        report: (Phase) -> Void) throws {
        let ext = BeamScanStore.pathExtension
        let fileManager = FileManager.default
        guard source.pathExtension.lowercased() == ext else { throw CocoaError(.fileReadUnknown) }
        let attributes = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard attributes.isSymbolicLink == false, attributes.isDirectory == true else { throw CocoaError(.fileReadUnknown) }
        let destinationDirectory = nativeDirectory(in: documents)
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let stage = destinationDirectory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: stage) }
        let contents = stage.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        let reader = try BeamScanStore.Reader(url: source)
        guard reader.summary.frameCount > 0 else { throw BeamScanStore.StoreError.invalidIndex }
        try reader.copyCommittedScan(to: contents, while: { !progress.isCancelled }) { report(.copying($0)) }
        report(.annotations)
        try BeamScanCheckpoint.copy(from: source, to: contents)
        let notes = source.appendingPathComponent("measurements.json")
        try BeamMeasurementStore.copyIfPresent(from: notes, to: contents.appendingPathComponent("measurements.json"),
                                               isCancelled: { progress.isCancelled })
        let key = try BeamNativeModel.geometryKey(for: contents)
        try BeamPipeAnnotationStore.copyAnnotations(from: source, to: contents, geometry: key)
        if let detected = try? BeamLivePipeObservations.loadSnapshot(from: source, fingerprint: key.fingerprint,
                                                                   frameCount: reader.originalSummary.frameCount) {
            try BeamLivePipeObservations.save(detected.tracks, equipment: detected.equipment,
                                             joints: detected.joints, to: contents, fingerprint: key.fingerprint,
                                             nextTrackID: detected.nextTrackID)
        }
        guard !progress.isCancelled else { throw CancellationError() }
        let base = source.deletingPathExtension().lastPathComponent
        var destination = destinationDirectory.appendingPathComponent(base).appendingPathExtension(ext)
        var duplicate = 2
        while fileManager.fileExists(atPath: destination.path) {
            destination = destinationDirectory.appendingPathComponent("\(base) \(duplicate)").appendingPathExtension(ext)
            duplicate += 1
        }
        try fileManager.moveItem(at: contents, to: destination)
    }
}
