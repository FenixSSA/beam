// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import MetalKit
import SwiftUI
import UIKit

private func beamControlText(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

private struct BeamGlass<Outline: InsettableShape>: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    var outline: Outline
    var tint: Color?
    var interactive = true
    var selected = false

    @ViewBuilder
    func body(content: Content) -> some View {
        let face = content.contentShape(outline)
        if #available(iOS 26.0, *) {
            finish(face.glassEffect(.regular.tint(tint).interactive(interactive && enabled), in: outline))
        } else {
            finish(face.background {
                outline.fill(.regularMaterial)
                    .overlay { outline.fill(tint?.opacity(0.25) ?? .clear) }
            })
        }
    }

    private func finish<Face: View>(_ face: Face) -> some View {
        face.overlay {
            if selected {
                outline.strokeBorder(tint ?? .accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

private struct BeamPressFeedback: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            configuration.label
                .brightness(configuration.isPressed ? 0.10 : 0)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

struct BeamMeasurementLoupe: View {
    let renderView: MTKView

    var body: some View {
        ZStack {
            Surface(renderView: renderView)
                .clipShape(Circle())
            Image(systemName: "scope")
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Surface: UIViewRepresentable {
        let renderView: MTKView
        func makeUIView(context: Context) -> MTKView { renderView }
        func updateUIView(_ view: MTKView, context: Context) {}
    }
}

struct BeamActionButton: View {
    static let diameter: CGFloat = 48

    let title: String
    let symbol: String
    var tint: Color? = nil
    var enabled = true
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            BeamControlIcon(symbol: symbol, tint: tint, selected: selected)
        }
        .buttonStyle(BeamPressFeedback())
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct BeamControlIcon: View {
    let symbol: String
    var tint: Color? = nil
    var selected = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: BeamActionButton.diameter, height: BeamActionButton.diameter)
            .modifier(BeamGlass(outline: Circle(), tint: tint, selected: selected))
    }
}

indirect enum BeamAction {
    case item(String, String?, UIImage?, UIMenuElement.Attributes, UIMenuElement.State, String?, () -> Void)
    case group(String, UIImage?, UIMenu.Options, String?, [BeamAction])

    fileprivate var containsSelection: Bool {
        switch self {
        case let .item(_, _, _, attributes, state, _, _):
            return !attributes.contains(.hidden) && state != .off
        case let .group(_, _, _, _, children):
            return children.contains(where: \.containsSelection)
        }
    }

    @MainActor
    var menuElement: UIMenuElement {
        switch self {
        case let .item(title, subtitle, image, attributes, state, identifier, handler):
            let action = UIAction(title: title, image: image, identifier: identifier.map(UIAction.Identifier.init(rawValue:)),
                                  attributes: attributes, state: state) { _ in handler() }
            if #available(iOS 16.0, *) { action.subtitle = subtitle }
            action.accessibilityIdentifier = identifier
            return action
        case let .group(title, image, options, identifier, children):
            let menu = UIMenu(title: title, image: image, identifier: identifier.map(UIMenu.Identifier.init(rawValue:)),
                              options: options, children: children.map { $0.menuElement })
            menu.accessibilityIdentifier = identifier
            return menu
        }
    }

    static func action(title: String, subtitle: String? = nil, image: UIImage? = nil, attributes: UIMenuElement.Attributes = [],
                       state: UIMenuElement.State = .off, identifier: String? = nil,
                       handler: @escaping () -> Void) -> Self {
        .item(title, subtitle, image, attributes, state, identifier, handler)
    }

    static func menu(title: String, image: UIImage? = nil, options: UIMenu.Options = [],
                     identifier: String? = nil, children: [BeamAction]) -> Self {
        .group(title, image, options, identifier, children)
    }
}

private struct BeamMenuEntries: View {
    let actions: [BeamAction]

    var body: some View {
        ForEach(actions.indices, id: \.self) { index in
            row(actions[index])
        }
    }

    @ViewBuilder
    private func row(_ entry: BeamAction) -> some View {
        switch entry {
        case let .item(title, subtitle, image, attributes, state, identifier, handler):
            if !attributes.contains(.hidden) {
                let button = Button(role: attributes.contains(.destructive) ? .destructive : nil, action: handler) {
                    if let subtitle {
                        Text(title)
                        Text(subtitle)
                        if state != .off { Image(systemName: state == .on ? "checkmark" : "minus") }
                        else if let image { Image(uiImage: image) }
                    } else {
                        label(title: title, image: image, state: state)
                    }
                }
                .disabled(attributes.contains(.disabled))
                .accessibilityAddTraits(state == .on ? .isSelected : [])
                if let identifier { button.accessibilityIdentifier(identifier) }
                else { button }
            }
        case let .group(title, image, options, identifier, children):
            if options.contains(.displayInline) {
                Section {
                    BeamMenuEntries(actions: children)
                } header: {
                    if !title.isEmpty { Text(title) }
                }
            } else {
                let menu = Menu {
                    BeamMenuEntries(actions: children)
                } label: {
                    label(title: title, image: image, state: entry.containsSelection ? .on : .off)
                }
                if let identifier { menu.accessibilityIdentifier(identifier) }
                else { menu }
            }
        }
    }

    private func label(title: String, image: UIImage?, state: UIMenuElement.State = .off) -> some View {
        Label {
            Text(title)
        } icon: {
            if state != .off { Image(systemName: state == .on ? "checkmark" : "minus") }
            else if let image { Image(uiImage: image) }
        }
    }
}

struct BeamActionMenu: View {
    let title: String
    let symbol: String
    let items: [BeamAction]
    var selected = false

    var body: some View {
        Menu {
            BeamMenuEntries(actions: items)
        } label: {
            BeamControlIcon(symbol: symbol, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

enum BeamMeasurementMode {
    case length
    case area
    case circumference
}

struct BeamScanTools: View {
    enum Region { case instruments, session, model }

    var region = Region.instruments

    let isMeasuring: Bool
    let measurementMode: BeamMeasurementMode
    let instrumentHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let continueScan: (() -> Void)?
    let isPreviewingHistory: Bool
    let assembleCleanModel: (() -> Void)?
    let modelActionTitle: String
    let close: () -> Void
    let measure: () -> Void
    let selectMeasurementMode: (BeamMeasurementMode) -> Void
    let addMeasure: () -> Void
    let undoAreaPoint: () -> Void
    let closeArea: () -> Void
    let toggleMeasureDeletion: () -> Void
    let canUndoMeasurementDeletion: Bool
    let undoMeasurementDeletion: () -> Void
    let pointCount: Int
    let hasMeasurements: Bool
    let deletingMeasurement: Bool
    let isBusy: Bool

    @ViewBuilder
    var body: some View {
        switch region {
        case .instruments:
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    if isMeasuring {
                        Button(action: measure) {
                            VStack(spacing: 1) {
                                Image(systemName: "checkmark").font(.callout.bold())
                                Text(beamControlText("Done")).font(.caption2.bold())
                                    .lineLimit(1).minimumScaleFactor(0.7)
                            }
                            .frame(width: BeamActionButton.diameter, height: BeamActionButton.diameter)
                            .modifier(BeamGlass(outline: Circle(), tint: nil, selected: true))
                        }
                        .buttonStyle(BeamPressFeedback())
                        .accessibilityLabel(beamControlText("Done"))
                        .accessibilityAddTraits(.isSelected)
                        .accessibilityIdentifier("beam.viewer.measure")
                    } else {
                        pill("Start Measuring", symbol: "ruler", action: measure)
                            .accessibilityIdentifier("beam.viewer.measure")
                    }
                    deleteTool
                    if deletingMeasurement {
                        pill("Undo Deletion", symbol: "arrow.uturn.backward", action: undoMeasurementDeletion)
                            .accessibilityIdentifier("beam.viewer.measure.undoDelete")
                            .disabled(!canUndoMeasurementDeletion)
                            .transition(toolTransition)
                    } else if isMeasuring {
                        VStack(spacing: 6) {
                            lengthTool
                            areaTool
                            if BeamCapabilities.section { sectionTool }
                        }
                        .transition(toolTransition)
                    }
                }
                .padding(3)
                .disabled(isBusy)
            }
            .frame(width: BeamActionButton.diameter + 6, height: min(instrumentHeight, toolStackHeight))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isMeasuring)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: deletingMeasurement)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: measurementMode)
        case .session:
            HStack(spacing: 34) {
                if !isMeasuring, let continueScan {
                    ZStack(alignment: .top) {
                        pill("Continue", symbol: "record.circle", action: continueScan)
                            .disabled(isBusy)
                            .accessibilityIdentifier("beam.viewer.continue")
                        Text(beamControlText("Continue")).font(.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .fixedSize().offset(y: -22)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .frame(width: BeamActionButton.diameter, height: BeamActionButton.diameter)
                }
                pill(isPreviewingHistory ? "Back to Scan" : "Close Current Scan",
                     symbol: isPreviewingHistory ? "arrow.uturn.backward" : "xmark", action: close)
                    .accessibilityIdentifier("beam.viewer.close")
            }
            .fixedSize()
        case .model:
            if isMeasuring && !deletingMeasurement {
                measurementActions.disabled(isBusy)
            } else if !isMeasuring, let assembleCleanModel {
                Button(action: assembleCleanModel) {
                    Label(beamControlText(modelActionTitle), systemImage: "cube")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 48)
                        .modifier(BeamGlass(outline: Capsule(), tint: nil))
                }
                .buttonStyle(BeamPressFeedback())
                .fixedSize(horizontal: false, vertical: true)
                .disabled(isBusy)
                .accessibilityIdentifier("beam.viewer.build")
            }
        }
    }

    func inRegion(_ region: Region) -> Self {
        var tools = self
        tools.region = region
        return tools
    }

    private var toolStackHeight: CGFloat {
        let count = deletingMeasurement ? 3 : isMeasuring ? 5 : 2
        return CGFloat(count) * (BeamActionButton.diameter + 6)
    }

    private var toolTransition: AnyTransition {
        .offset(y: -8).combined(with: .opacity)
    }

    private var lengthTool: some View {
        pill("Length", symbol: "ruler", selected: measurementMode == .length) { selectMeasurementMode(.length) }
            .accessibilityIdentifier("beam.viewer.measure.mode.length")
    }

    private var areaTool: some View {
        pill("Area", symbol: "square.dashed", selected: measurementMode == .area) { selectMeasurementMode(.area) }
            .accessibilityIdentifier("beam.viewer.measure.mode.area")
    }

    private var sectionTool: some View {
        pill("Section", symbol: "circle.dashed", selected: measurementMode == .circumference) {
            selectMeasurementMode(.circumference)
        }
        .accessibilityLabel(beamControlText("Circumference"))
        .accessibilityIdentifier("beam.viewer.measure.mode.circumference")
    }

    private var deleteTool: some View {
        pill(deletingMeasurement ? "Deleting Measurements" : "Delete Measurement",
             symbol: deletingMeasurement ? "trash.fill" : "trash",
             selected: deletingMeasurement, action: toggleMeasureDeletion)
            .disabled(!hasMeasurements && !canUndoMeasurementDeletion && !deletingMeasurement)
            .accessibilityIdentifier("beam.viewer.measure.delete")
    }

    @ViewBuilder
    private var measurementActions: some View {
        if measurementMode == .length {
            pill(pointCount == 0 ? "First Point" : "Second Point", symbol: "plus", action: addMeasure)
                .accessibilityIdentifier(pointCount == 0 ? "beam.viewer.measure.firstPoint" : "beam.viewer.measure.secondPoint")
        } else if measurementMode == .circumference {
            pill("Measure Section", symbol: "scope", action: addMeasure)
                .accessibilityIdentifier("beam.viewer.measure.section")
        } else {
            HStack(spacing: 8) {
                pill("Add Point", symbol: "plus", action: addMeasure)
                    .accessibilityIdentifier("beam.viewer.area.add")
                    .disabled(pointCount >= 64)
                pill("Undo Point", symbol: "arrow.uturn.backward", action: undoAreaPoint)
                    .accessibilityIdentifier("beam.viewer.area.undo")
                    .disabled(pointCount == 0)
                Button(action: closeArea) {
                    Text(beamControlText("Close Contour"))
                        .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 48, minHeight: 48)
                        .modifier(BeamGlass(outline: Capsule(), tint: nil))
                }
                    .buttonStyle(BeamPressFeedback())
                    .accessibilityIdentifier("beam.viewer.area.close")
                    .disabled(pointCount < 3)
            }
        }
    }

    private func pill(_ title: String, symbol: String, selected: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            BeamControlIcon(symbol: symbol, selected: selected)
        }
        .buttonStyle(BeamPressFeedback())
        .accessibilityLabel(beamControlText(title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

final class BeamCaptureHintState: ObservableObject {
    @Published var message = ""
    @Published var center: BeamCoverageStatus = .unknown
    @Published var coverageProbeValue: String?
}

struct BeamCaptureHint: View {
    @ObservedObject var state: BeamCaptureHintState
    @ScaledMetric(relativeTo: .subheadline) private var hintHeight: CGFloat = 40

    private var cue: (String, String)? {
        switch state.center {
        case .unknown, .updating, .noDepth: return nil
        case .weakDepth: return ("Change the angle", "viewfinder")
        case .unrecorded: return ("Scan this area", "circle.dashed")
        case .oneSide: return ("Scan from the side", "circle.lefthalf.filled")
        case .recorded: return ("Area recorded", "checkmark.circle")
        }
    }

    var body: some View {
        if !state.message.isEmpty {
            VStack(spacing: 3) {
                if let cue {
                    Label(beamControlText(cue.0), systemImage: cue.1)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("beam.capture.center")
                }
                Text(state.message)
                    .font(.footnote)
                    .accessibilityIdentifier("beam.capture.hint")
                    .accessibilityValue(state.coverageProbeValue ?? "")
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340, minHeight: hintHeight)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct BeamCapturePaceWarning: View {
    let title: String

    var body: some View {
        Label(title, systemImage: "speedometer")
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(.black)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(red: 1, green: 0.77, blue: 0.30), in: RoundedRectangle(cornerRadius: 16))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("beam.capture.pace-warning")
    }
}

struct BeamLowMemoryDetails: View {
    let availableMB: Int
    let stopAndSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(beamControlText("Low Memory"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(String(format: beamControlText("Beam can allocate about %d MB more. If you keep scanning, iOS may close the app."),
                        availableMB))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(beamControlText("Stop and Save"), action: stopAndSave)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}

final class BeamHomePresentation: ObservableObject {
    enum Intro {
        case visible, revealed, dismissed
    }

    @Published private(set) var intro: Intro

    init(showsIntro: Bool) {
        intro = showsIntro ? .visible : .dismissed
    }

    func revealHome() {
        guard intro == .visible else { return }
        finishIntro(as: .revealed)
    }

    func dismissIntro() {
        guard intro != .dismissed else { return }
        finishIntro(as: .dismissed)
    }

    private func finishIntro(as state: Intro) {
        #if DEBUG || BEAM_DIAGNOSTICS
        if intro == .visible { BeamScanTelemetry.shared?.mark("launch_screen_finished") }
        #endif
        intro = state
    }
}

struct BeamWorkspaceHome: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ObservedObject var presentation: BeamHomePresentation
    let newScan: () -> Void
    let openLibrary: () -> Void
    let showSettings: () -> Void

    var body: some View {
        GeometryReader { safe in
            GeometryReader { full in
                let size = full.size
                let landscape = size.width > size.height
                let intro = CGPoint(x: size.width / 2, y: size.height / 2 - 20)
                let hero = CGPoint(x: size.width * (landscape ? 0.28 : 0.5),
                                   y: size.height * (landscape ? 0.40 : 0.365))
                let scale = landscape ? 1.08 : min(1.30, size.width / 305)
                let showHomeBrand = presentation.intro != .visible
                let scrolls = dynamicTypeSize.isAccessibilitySize

                ZStack(alignment: .topTrailing) {
                    Color.black
                        .onTapGesture(perform: presentation.dismissIntro)
                        .accessibilityHidden(true)

                    ZStack {
                        BeamWorkspaceFloor(center: hero)
                            .opacity(showHomeBrand ? 1 : 0)
                            .animation(.easeOut(duration: reduceMotion ? 0.2 : 0.48), value: showHomeBrand)

                        if !scrolls && reduceMotion {
                            BeamHomeBrand()
                                .position(intro)
                                .opacity(showHomeBrand ? 0 : 1)
                                .accessibilityHidden(showHomeBrand)
                                .animation(.easeInOut(duration: 0.2), value: showHomeBrand)
                        }

                        if !scrolls {
                            BeamHomeBrand()
                                .scaleEffect(showHomeBrand || reduceMotion ? scale : 1)
                                .position(showHomeBrand || reduceMotion ? hero : intro)
                                .opacity(reduceMotion && !showHomeBrand ? 0 : 1)
                                .accessibilityHidden(reduceMotion && !showHomeBrand)
                                .animation(.easeInOut(duration: reduceMotion ? 0.2 : 0.48), value: showHomeBrand)
                        }
                    }
                    // Replace the decorative views on touch to stop any in-flight animation.
                    .id(presentation.intro == .dismissed)
                    .allowsHitTesting(false)

                    Group {
                        if scrolls {
                            ScrollView {
                                VStack(spacing: 32) {
                                    BeamHomeBrand()
                                        .frame(width: 174, height: 200)
                                    actions
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 16)
                            }
                            .padding(.top, safe.safeAreaInsets.top + 62)
                            .padding(.bottom, safe.safeAreaInsets.bottom)
                            .padding(.leading, safe.safeAreaInsets.leading)
                            .padding(.trailing, safe.safeAreaInsets.trailing)
                        } else {
                            actions
                                .frame(width: min(360, landscape ? size.width * 0.43 : size.width - 44))
                                .position(x: size.width * (landscape ? 0.72 : 0.5),
                                          y: size.height * (landscape ? 0.55 : 0.685))
                        }

                        BeamActionButton(title: beamControlText("Settings"), symbol: "gearshape") {
                            presentation.dismissIntro()
                            showSettings()
                        }
                        .accessibilityIdentifier("beam.home.settings")
                        .padding(.top, safe.safeAreaInsets.top + 12)
                        .padding(.trailing, safe.safeAreaInsets.trailing + 16)
                    }
                }
                .frame(width: size.width, height: size.height)
            }
            .ignoresSafeArea()
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            launchButton("New Scan", symbol: "viewfinder", prominent: true, action: newScan)
                .accessibilityIdentifier("beam.home.newScan")
            launchButton("Scan Library", symbol: "folder", prominent: false, action: openLibrary)
                .accessibilityIdentifier("beam.home.library")
        }
        .frame(maxWidth: 360)
    }

    @ViewBuilder
    private func launchButton(_ title: LocalizedStringKey, symbol: String, prominent: Bool,
                              action: @escaping () -> Void) -> some View {
        let button = Button {
            presentation.dismissIntro()
            action()
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Text(title, tableName: "ScanLibrary")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: symbol)
                            .frame(minWidth: 24)
                            .accessibilityHidden(true)
                        Text(title, tableName: "ScanLibrary")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if !prominent {
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            .font(.headline)
            .foregroundStyle(prominent ? (colorScheme == .dark ? Color.black : .white) : .primary)
            .frame(minHeight: 46)
        }
        if #available(iOS 26.0, *) {
            if prominent { button.buttonStyle(.glassProminent).tint(.accentColor) }
            else { button.buttonStyle(.glass) }
        } else if prominent {
            button.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.accentColor)
        } else {
            button.buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}

private struct BeamHomeBrand: View {
    private static let wordmark = Bundle.main.path(forResource: "BeamWordmark", ofType: "png")
        .flatMap { UIImage(contentsOfFile: $0) }

    var body: some View {
        // Match LaunchScreen.storyboard so UIKit's launch snapshot and the first app frame align.
        Image("BeamLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 160, height: 160)
            .overlay {
                if let wordmark = Self.wordmark {
                    Image(uiImage: wordmark)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 174, height: 58)
                        .offset(y: 85)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Beam"))
            .accessibilityAddTraits(.isImage)
            .allowsHitTesting(false)
    }
}

private struct BeamWorkspaceFloor: View {
    @Environment(\.colorScheme) private var colorScheme
    let center: CGPoint

    var body: some View {
        Canvas { context, size in
            let bounds = Path(CGRect(origin: .zero, size: size))
            let light = colorScheme == .light
            if light {
                context.fill(bounds, with: .color(Color(red: 0.96, green: 0.95, blue: 0.99)))
            }
            let half = size.width * 0.5
            let horizon = max(center.y + 48, size.height * 0.48)
            let foot = size.height - horizon
            let origin = CGPoint(x: half, y: horizon)
            let glowColor = light ? Color(red: 0.84, green: 0.77, blue: 0.98) : Color(red: 0.13, green: 0.065, blue: 0.24)
            let glow = Gradient(colors: [glowColor, .clear])
            context.fill(bounds, with: .radialGradient(glow, center: center, startRadius: 0,
                                               endRadius: min(size.width * 0.85, size.height * 0.49)))
            var grid = Path()
            let step = max(48, size.width * 0.15)
            let columns = Int(ceil(size.width / step)) * 2
            for column in -columns...columns {
                grid.move(to: origin)
                grid.addLine(to: CGPoint(x: half + CGFloat(column) * step, y: size.height))
            }
            for row in 1...8 {
                let depth = CGFloat(row) / 8
                let level = horizon + foot * depth * depth
                grid.move(to: CGPoint(x: 0, y: level))
                grid.addLine(to: CGPoint(x: size.width, y: level))
            }
            let ink = Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: Color.accentColor.opacity(0.16), location: 0.38),
                .init(color: Color.accentColor.opacity(0.06), location: 1)
            ])
            context.stroke(grid, with: .linearGradient(ink, startPoint: origin,
                                                       endPoint: CGPoint(x: half, y: size.height)), lineWidth: 0.7)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}


final class BeamOperationState: ObservableObject {
    let title: String
    @Published private(set) var detail: String
    @Published private(set) var fraction: Double?
    @Published private(set) var cancelling = false

    init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    func update(_ detail: String, fraction: Double? = nil) {
        guard !cancelling else { return }
        self.detail = detail
        self.fraction = fraction.map { min(1, max(0, $0)) }
    }

    func cancel(_ progress: Progress) {
        guard !cancelling else { return }
        cancelling = true
        detail = NSLocalizedString("Cancelling Work", tableName: "ScanLibrary", comment: "")
        fraction = nil
        progress.cancel()
    }

    @MainActor
    func modal(for progress: Progress) -> UIViewController {
        let controller = UIHostingController(rootView:
            ZStack {
                Color.black.opacity(0.28).ignoresSafeArea()
                BeamProgressCard(state: self, cancel: { self.cancel(progress) })
                    .padding(20)
            }
        )
        controller.view.backgroundColor = .clear
        controller.view.accessibilityViewIsModal = true
        controller.modalPresentationStyle = .overFullScreen
        return controller
    }
}

struct BeamProgressCard: View {
    @ObservedObject var state: BeamOperationState
    var cancel: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.title)
                .font(.headline)
                .accessibilityIdentifier("beam.progress.title")
            Text(state.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityIdentifier("beam.progress.detail")
            Group {
                if let fraction = state.fraction {
                    HStack(spacing: 10) {
                        ProgressView(value: fraction)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: fraction)
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    movingBar
                }
            }
            .accessibilityIdentifier("beam.progress.bar")
            if let cancel {
                Button(action: cancel) {
                    Text("Cancel", tableName: "ScanLibrary")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(state.cancelling)
                .accessibilityIdentifier("beam.progress.cancel")
                .padding(.top, 2)
            }
        }
        .padding(18)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(.primary.opacity(0.12))
                .allowsHitTesting(false)
        }
    }

    private var movingBar: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            GeometryReader { geometry in
                let width = geometry.size.width
                let segment = width * 0.35
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.45) / 1.45
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.12))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: segment)
                        .offset(x: reduceMotion ? (width - segment) / 2 : (width + segment) * phase - segment)
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 5)
        .accessibilityLabel(Text("Work in Progress", tableName: "ScanLibrary"))
    }
}

/// Dimensions supplied by the operator never replace the fitted outside diameter.
struct BeamSectionDetails: View {
    let section: BeamPipeFitter.Section
    let save: (BeamPipeDiameterInfo?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var surface: BeamPipeDiameterInfo.Surface?
    @State private var metal: String
    @State private var nominal: String

    init(section: BeamPipeFitter.Section, save: @escaping (BeamPipeDiameterInfo?) -> Void) {
        self.section = section
        self.save = save
        _surface = State(initialValue: section.diameterInfo?.surface)
        _metal = State(initialValue: Self.millimeters(section.diameterInfo?.metalOutsideDiameterMeters))
        _nominal = State(initialValue: Self.millimeters(section.diameterInfo?.nominalDiameterMeters))
    }

    private static func millimeters(_ value: Float?) -> String {
        guard let value else { return "" }
        return (value * 1000).formatted(.number.precision(.fractionLength(0...4)).grouping(.never))
    }

    private func meters(_ input: String) -> Float? {
        guard !input.isEmpty else { return nil }
        let value = input.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let number = Float(value), number > 0, number.isFinite else { return .nan }
        return number / 1000
    }

    private var info: BeamPipeDiameterInfo {
        let old = section.diameterInfo
        let m = old?.metalOutsideDiameterMeters, dn = old?.nominalDiameterMeters
        return BeamPipeDiameterInfo(surface: surface,
            metalOutsideDiameterMeters: metal == Self.millimeters(m) ? m : meters(metal),
            nominalDiameterMeters: nominal == Self.millimeters(dn) ? dn : meters(nominal))
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        Text(beamControlText("Measured outside diameter"))
                        Spacer()
                        Text(pipeMillimeters(section.diameter))
                            .accessibilityIdentifier("beam.section.observed")
                    }
                    Picker(beamControlText("Visible surface"), selection: $surface) {
                        Text(beamControlText("Not specified")).tag(nil as BeamPipeDiameterInfo.Surface?)
                        Text(beamControlText("Unknown")).tag(BeamPipeDiameterInfo.Surface.unknown as BeamPipeDiameterInfo.Surface?)
                        Text(beamControlText("Insulation")).tag(BeamPipeDiameterInfo.Surface.insulation as BeamPipeDiameterInfo.Surface?)
                        Text(beamControlText("Bare metal")).tag(BeamPipeDiameterInfo.Surface.metal as BeamPipeDiameterInfo.Surface?)
                    }
                    .accessibilityIdentifier("beam.section.surface")
                }
                Section {
                    dimension("Metal Ø, mm", value: $metal, id: "metal")
                    dimension("DN", value: $nominal, id: "dn")
                    if !info.isValid {
                        Text(beamControlText("Enter positive numbers or leave blank")).foregroundStyle(.red)
                    }
                } footer: {
                    Text(beamControlText("Use project or nameplate values. Leave unknown dimensions blank."))
                }
            }
            .navigationTitle(beamControlText("Section details"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(beamControlText("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(beamControlText("Save")) {
                        save(info.isEmpty ? nil : info)
                        dismiss()
                    }
                    .disabled(!info.isValid)
                    .accessibilityIdentifier("beam.section.save")
                }
            }
        }
    }

    private func dimension(_ title: String, value: Binding<String>, id: String) -> some View {
        HStack {
            Text(beamControlText(title))
            TextField("—", text: value)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .accessibilityIdentifier("beam.section." + id)
        }
    }
}

struct BeamCoverageRecap: View {
    struct Patch {
        let image: UIImage
        let reason: BeamCoverageSummary.Reason
    }

    let patches: [Patch]
    let resume: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                if patches.isEmpty {
                    Text(beamControlText("No areas found to suggest in these frames."))
                        .accessibilityIdentifier("beam.recap.empty")
                }
                ForEach(patches.indices, id: \.self) { i in
                    HStack(spacing: 14) {
                        Image(uiImage: patches[i].image)
                            .resizable().scaledToFill().frame(width: 104, height: 104)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(Image(systemName: "scope").foregroundStyle(.white).shadow(radius: 2))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(format: beamControlText("Area %d"), i + 1)).font(.headline)
                            Text(beamControlText(patches[i].reason == .oneSide
                                ? "Only one angle. Scan from the side." : "Weak depth. Change your angle."))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("beam.recap.patch.\(i + 1)")
                }
                Section {
                    Button(action: resume) {
                        Label(beamControlText("Continue"), systemImage: "record.circle")
                            .frame(minHeight: 48)
                    }
                    .accessibilityIdentifier("beam.recap.continue")
                } footer: {
                    Text(beamControlText("Based on visible surfaces in saved frames. Hidden areas cannot be assessed."))
                }
            }
            .navigationTitle(beamControlText("Areas to revisit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(beamControlText("Done")) { dismiss() }
                        .accessibilityIdentifier("beam.recap.close")
                }
            }
        }
    }
}
