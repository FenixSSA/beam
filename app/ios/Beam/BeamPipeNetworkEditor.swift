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

import SwiftUI
import simd

struct BeamPipeNetworkEditor: View {
    private let onSave: (BeamPipeNetwork) throws -> Void
    private let onShare: (BeamPipeNetwork) throws -> Void
    private let onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BeamPipeNetwork
    @State private var errorMessage: String?

    init(network: BeamPipeNetwork, onSave: @escaping (BeamPipeNetwork) throws -> Void,
         onShare: @escaping (BeamPipeNetwork) throws -> Void, onClose: (() -> Void)? = nil) {
        _draft = State(initialValue: network)
        self.onSave = onSave
        self.onShare = onShare
        self.onClose = onClose
    }

    var body: some View {
        NavigationView {
            List {
                pipesSection
                equipmentSection
                jointsSection(title: pipeText("Suggested fittings", "Предлагаемые фитинги"),
                              joints: draft.proposedJoints, confirmed: false)
                jointsSection(title: pipeText("Confirmed fittings", "Подтверждённые фитинги"),
                              joints: draft.acceptedJoints, confirmed: true)
                projectSection
            }
            .navigationTitle(pipeText("Pipe network", "Сеть труб"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(pipeText("Cancel", "Отмена"), action: close)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pipeText("Save", "Сохранить")) { save(share: false) }
                        .accessibilityIdentifier("beam.pipes.save")
                }
            }
            .alert(pipeText("Pipe network", "Сеть труб"), isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button(pipeText("OK", "ОК"), role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }

    private var pipesSection: some View {
        Section {
            if !draft.hasGeometry {
                Text(pipeText("Select and confirm a pipe in the scan first.",
                              "Сначала выберите и подтвердите трубу на скане."))
                    .foregroundStyle(.secondary)
            }
            ForEach(draft.segments) { segment in
                let title = pipeName(segment.id)
                NavigationLink {
                    let references = draft.segments.filter { $0.id != segment.id }.map {
                        BeamPipeAxisReference(id: $0.id, title: pipeName($0.id), axis: $0.axis)
                    }
                    BeamPipeSegmentEditor(title: title, segment: segment, references: references) { nominal, axis in
                        if let axis { draft.setAxis(start: axis.start, end: axis.end, for: segment.id) }
                        draft.setNominalDiameter(nominal, for: segment.id)
                    } onRemove: {
                        draft.removeSegment(segment.id)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                        Text(segmentSummary(segment))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if draft.segments.count >= 2 {
                NavigationLink {
                    BeamPipeStraighteningEditor(network: draft) { draft.straightenRun($0) }
                } label: {
                    Label(pipeText("Straighten run", "Выпрямить прогон"), systemImage: "line.diagonal")
                }
                .accessibilityIdentifier("beam.pipes.straighten")
            }
        } header: {
            Text(pipeText("Confirmed pipes", "Подтверждённые трубы"))
        }
    }

    @ViewBuilder
    private var equipmentSection: some View {
        if !draft.equipment.isEmpty {
            Section(pipeText("Confirmed equipment", "Подтверждённое оборудование")) {
                ForEach(draft.equipment) { element in
                    let box = element.measurement
                    VStack(alignment: .leading, spacing: 4) {
                        Text(pipeEquipmentSize(box))
                        Text(pipeText("Ports: \(box.ports.count)", "Патрубков: \(box.ports.count)"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            draft.removeEquipment(element.id)
                        } label: {
                            Label(pipeText("Remove equipment", "Убрать корпус"), systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func jointsSection(title: String, joints: [BeamPipeNetwork.Joint], confirmed: Bool) -> some View {
        if !joints.isEmpty {
            Section {
                ForEach(joints) { joint in
                    BeamPipeJointRow(joint: joint, pipeNames: joint.ports.map { pipeName($0.segmentID) },
                                     confirmed: confirmed) {
                        if confirmed { draft.removeJoint(joint.id) }
                        else { draft.acceptJoint(joint.id) }
                    }
                }
            } header: { Text(title) }
        }
    }

    private var projectSection: some View {
        Section {
            NavigationLink(pipeText("Project coordinates", "Координаты проекта")) {
                BeamPipePlacementEditor(placement: draft.placement) { draft.placement = $0 }
            }
            Button {
                save(share: true)
            } label: {
                Label(pipeText("Export Revit JSON", "Экспорт JSON для Revit"), systemImage: "square.and.arrow.up")
            }
            .disabled(!draft.hasGeometry)
            .accessibilityIdentifier("beam.pipes.export")
        } footer: {
            if draft.segments.contains(where: { $0.nominalDiameterMeters == nil }) {
                Text(pipeText("Assign nominal sizes before importing into Revit.",
                              "Перед импортом в Revit назначьте номинальные диаметры."))
            }
        }
    }

    private func close() {
        if let onClose { onClose() }
        else { dismiss() }
    }

    private func save(share: Bool) {
        do {
            try onSave(draft)
            if share { try onShare(draft) }
            else { close() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pipeName(_ id: UUID) -> String {
        guard let index = draft.segments.firstIndex(where: { $0.id == id }) else { return id.uuidString }
        return "\(pipeText("Pipe", "Труба")) \(index + 1)"
    }

    private func segmentSummary(_ segment: BeamPipeNetwork.Segment) -> String {
        let outer = pipeMillimeters(segment.measurement.outsideDiameter)
        let measured = "\(pipeText("Outside", "Наружный")) Ø \(outer)"
        if let nominal = segment.nominalDiameterMeters {
            return "\(measured) · \(pipeText("Nominal", "Номинальный")) Ø \(pipeMillimeters(nominal))"
        }
        return measured
    }
}

private struct BeamPipeStraighteningEditor: View {
    let network: BeamPipeNetwork
    let onApply: (Set<UUID>) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []

    var body: some View {
        let preview = network.previewStraightening(selection)
        List {
            Section {
                ForEach(Array(network.segments.enumerated()), id: \.element.id) { index, segment in
                    let selected = selection.contains(segment.id)
                    Button {
                        if selected { selection.remove(segment.id) }
                        else { selection.insert(segment.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(pipeText("Pipe", "Труба")) \(index + 1)")
                                Text("\(pipeFormatted(Double(segment.length))) \(pipeText("m", "м")) · Ø \(pipeMillimeters(segment.measurement.outsideDiameter))")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("beam.pipes.straighten.pipe.\(index + 1)")
                }
            } header: {
                Text(pipeText("Fragments of one run", "Фрагменты одного прогона"))
            }
            Section {
                switch preview {
                case let .success(proposal):
                    BeamPipeStraighteningPreview(segments: network.segments.filter { selection.contains($0.id) },
                                                 proposal: proposal)
                    BeamPipeReadout(title: pipeText("Maximum endpoint shift", "Максимальное смещение конца"),
                                    value: pipeMillimeters(proposal.maximumShift))
                        .accessibilityIdentifier("beam.pipes.straighten.shift")
                case let .failure(issue):
                    Text(explanation(for: issue))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("beam.pipes.straighten.guidance")
                }
            } header: {
                Text(pipeText("Preview", "Предпросмотр"))
            }
        }
        .navigationTitle(pipeText("Straighten run", "Выпрямить прогон"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(pipeText("Apply", "Применить")) {
                    if onApply(selection) { dismiss() }
                }
                .disabled(((try? preview.get().maximumShift) ?? 0) <= 0.000_001)
                .accessibilityIdentifier("beam.pipes.straighten.apply")
            }
        }
    }

    private func explanation(for issue: BeamPipeNetwork.StraighteningIssue) -> String {
        switch issue {
        case .missingFragments:
            return pipeText("Choose at least two fragments of the same straight run.",
                            "Выберите хотя бы два фрагмента одной прямой трубы.")
        case .confirmedFitting:
            return pipeText("A confirmed fitting lies between the selected fragments.",
                            "Между выбранными фрагментами есть подтверждённый фитинг.")
        case .differentSizes:
            return pipeText("The fragments have different nominal diameters.",
                            "У фрагментов разные номинальные диаметры.")
        case .differentDirections:
            return pipeText("Select fragments with matching directions.",
                            "Выберите фрагменты с близкими направлениями.")
        case .overlap:
            return pipeText("The fragments overlap along the run. Check for a neighboring pipe.",
                            "Фрагменты перекрываются вдоль прогона. Проверьте, не выбрана ли соседняя труба.")
        case .longGap:
            return pipeText("A gap is longer than 200 mm. Scan the missing section.",
                            "Разрыв превышает 200 мм. Снимите пропущенный участок.")
        case .offset:
            return pipeText("The fragments are too far apart sideways to share one axis.",
                            "Поперечное смещение слишком велико для одной оси.")
        }
    }
}

private struct BeamPipeStraighteningPreview: View {
    let segments: [BeamPipeNetwork.Segment]
    let proposal: BeamPipeNetwork.Straightening

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Canvas { context, size in
                guard let guide = segments.first.flatMap({ proposal.axes[$0.id] }) else { return }
                let direction = simd_normalize(guide.end - guide.start)
                let pairs = segments.compactMap { segment in
                    proposal.axes[segment.id].map { (before: segment.axis, after: $0) }
                }
                let shifts = pairs.flatMap { [$0.before.start - $0.after.start, $0.before.end - $0.after.end] }
                let deviation = shifts.map { $0 - direction * simd_dot($0, direction) }
                let largestDeviation = deviation.max { simd_length_squared($0) < simd_length_squared($1) } ?? .zero
                let side = simd_length_squared(largestDeviation) > 0.000_000_000_001
                    ? simd_normalize(largestDeviation) : .zero
                func local(_ point: SIMD3<Float>) -> SIMD2<Float> {
                    let offset = point - guide.start
                    return SIMD2(simd_dot(offset, direction), simd_dot(offset, side))
                }
                let points = pairs.flatMap { [$0.before.start, $0.before.end, $0.after.start, $0.after.end] }.map(local)
                guard let minimum = points.map(\.x).min(), let maximum = points.map(\.x).max(), maximum > minimum else { return }
                let lateral = max(0.001, points.map { abs($0.y) }.max() ?? 0)
                func projected(_ point: SIMD3<Float>) -> CGPoint {
                    let p = local(point)
                    return CGPoint(x: 10 + CGFloat((p.x - minimum) / (maximum - minimum)) * max(0, size.width - 20),
                                   y: size.height * 0.5 - CGFloat(p.y / lateral) * max(0, size.height * 0.5 - 10))
                }
                var before = Path()
                var after = Path()
                for pair in pairs {
                    before.move(to: projected(pair.before.start))
                    before.addLine(to: projected(pair.before.end))
                    after.move(to: projected(pair.after.start))
                    after.addLine(to: projected(pair.after.end))
                }
                context.stroke(after, with: .color(.accentColor), lineWidth: 3)
                context.stroke(before, with: .color(.primary.opacity(0.75)),
                               style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            .frame(height: 96)
            .accessibilityHidden(true)
            HStack(spacing: 14) {
                legend(pipeText("Current axis", "Текущая ось"), color: .primary.opacity(0.75), dash: [4, 3])
                legend(pipeText("Proposed axis", "Предложенная ось"), color: .accentColor, dash: [])
            }
            .font(.caption)
            Text(pipeText("Sideways offsets are enlarged.", "Поперечные смещения показаны увеличенными."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func legend(_ title: String, color: Color, dash: [CGFloat]) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 3))
                path.addLine(to: CGPoint(x: 16, y: 3))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dash))
            .frame(width: 16, height: 6)
            .accessibilityHidden(true)
            Text(title)
        }
    }
}

private struct BeamPipeJointRow: View {
    let joint: BeamPipeNetwork.Joint
    let pipeNames: [String]
    let confirmed: Bool
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(portsLabel).foregroundStyle(.secondary)
            Text("\(pipeText("Axis offset", "Расхождение осей")) \(pipeMillimeters(joint.misalignmentMeters))")
                .foregroundStyle(.secondary)
            if confirmed {
                Button(pipeText("Remove confirmation", "Снять подтверждение"), role: .destructive, action: action)
            } else {
                Button(pipeText("Confirm fitting", "Подтвердить фитинг"), action: action)
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .padding(.vertical, 2)
    }

    private var portsLabel: String {
        guard joint.kind == .tee, pipeNames.count == 2 else { return pipeNames.joined(separator: " · ") }
        return "\(pipeText("Run", "Проход")): \(pipeNames[0]) · \(pipeText("Branch", "Ответвление")): \(pipeNames[1])"
    }

    private var title: String {
        switch joint.kind {
        case .elbow: return pipeText("Elbow", "Отвод")
        case .tee: return pipeText("Tee", "Тройник")
        case .reducer: return pipeText("Reducer", "Переход")
        }
    }
}

private struct BeamPipeAxisReference: Identifiable {
    let id: UUID
    let title: String
    let axis: BeamPipeNetwork.AxisOverride
}

private struct BeamPipeSegmentEditor: View {
    let title: String
    let segment: BeamPipeNetwork.Segment
    private let references: [BeamPipeAxisReference]
    private let onApply: (Float?, BeamPipeNetwork.AxisOverride?) -> Void
    private let onRemove: () -> Void
    private let originalNominal: String

    @Environment(\.dismiss) private var dismiss
    @State private var nominal: String
    @State private var start: BeamPipePointDraft
    @State private var end: BeamPipePointDraft
    @State private var confirmRemoval = false

    init(title: String, segment: BeamPipeNetwork.Segment, references: [BeamPipeAxisReference],
         onApply: @escaping (Float?, BeamPipeNetwork.AxisOverride?) -> Void, onRemove: @escaping () -> Void) {
        self.title = title
        self.segment = segment
        self.references = references
        self.onApply = onApply
        self.onRemove = onRemove
        originalNominal = segment.nominalDiameterMeters.map {
            String(format: "%.7g", locale: Locale(identifier: "en_US_POSIX"), Double($0) * 1_000)
        } ?? ""
        _start = State(initialValue: BeamPipePointDraft(segment.start))
        _end = State(initialValue: BeamPipePointDraft(segment.end))
        _nominal = State(initialValue: originalNominal)
    }

    var body: some View {
        Form {
            if !references.isEmpty {
                alignmentSection
            }
            Section {
                BeamPipeNumberField(title: pipeText("Nominal diameter, mm", "Номинальный диаметр, мм"), value: $nominal)
            } footer: {
                Text(pipeText("Use the size from the project pipe schedule.",
                              "Укажите типоразмер из сортамента проекта."))
            }
            BeamPipePointFields(title: pipeText("Start in scan, m", "Начало в скане, м"), draft: $start)
            BeamPipePointFields(title: pipeText("End in scan, m", "Конец в скане, м"), draft: $end)
            measuredSection
            Section {
                Button(pipeText("Restore measured axis", "Вернуть измеренную ось")) {
                    start = BeamPipePointDraft(segment.measurement.start)
                    end = BeamPipePointDraft(segment.measurement.end)
                }
                Button(pipeText("Remove pipe", "Удалить трубу"), role: .destructive) { confirmRemoval = true }
            } footer: {
                if adjustedStart != nil || adjustedEnd != nil {
                    Text(pipeText("Editing the axis resets confirmation of its fittings.",
                                  "При изменении оси подтверждение связанных фитингов сбрасывается."))
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(pipeText("Apply", "Применить"), action: apply)
                    .disabled(!valid)
                    .accessibilityIdentifier("beam.pipes.segment.apply")
            }
        }
        .confirmationDialog(pipeText("Remove pipe?", "Удалить трубу?"), isPresented: $confirmRemoval,
                            titleVisibility: .visible) {
            Button(pipeText("Remove pipe", "Удалить трубу"), role: .destructive) {
                dismiss()
                onRemove()
            }
        }
    }

    private var alignmentSection: some View {
        let choices: [(reference: BeamPipeAxisReference, axis: BeamPipeNetwork.AxisOverride)] = references.compactMap { reference in
            guard let a = start.point, let b = end.point else { return nil }
            let current = BeamPipeNetwork.AxisOverride(start: SIMD3(a), end: SIMD3(b))
            return current.aligned(parallelTo: reference.axis).map { (reference, $0) }
        }
        return Section {
            Menu {
                ForEach(choices, id: \.reference.id) { choice in
                    Button(choice.reference.title) {
                        start = BeamPipePointDraft(choice.axis.start)
                        end = BeamPipePointDraft(choice.axis.end)
                    }
                    .accessibilityIdentifier("beam.pipes.align.reference")
                }
            } label: {
                Label(pipeText("Align to another pipe", "Выровнять по трубе"), systemImage: "line.3.horizontal")
            }
            .disabled(choices.isEmpty)
            .accessibilityIdentifier("beam.pipes.align")
        } footer: {
            Text(pipeText("Match the direction and slope while keeping this pipe’s center and length.",
                          "Направление и уклон берутся с выбранной трубы. Центр и длина этой трубы сохраняются."))
        }
    }

    private var measuredSection: some View {
        let fit = segment.measurement
        return Section {
            BeamPipeReadout(title: pipeText("Outside diameter", "Наружный диаметр"),
                            value: pipeMillimeters(fit.outsideDiameter))
            BeamPipeReadout(title: pipeText("Length", "Длина"),
                            value: "\(pipeFormatted(Double(fit.length))) \(pipeText("m", "м"))")
            BeamPipeReadout(title: pipeText("Radial RMS", "Радиальная СКО"),
                            value: pipeMillimeters(fit.radialRMSError))
            BeamPipeReadout(title: pipeText("Angular coverage", "Угловое покрытие"),
                            value: "\(pipeFormatted(Double(fit.angularCoverageDegrees)))°")
        } header: { Text(pipeText("Scan measurements", "Измерения скана")) }
    }

    private var nominalMeters: Float? {
        nominal == originalNominal ? segment.nominalDiameterMeters : pipeParsed(nominal).map { Float($0 / 1_000) }
    }

    private var adjustedStart: SIMD3<Float>? {
        guard let point = start.point else { return nil }
        let adjusted = SIMD3<Float>(point)
        return adjusted == segment.start ? nil : adjusted
    }

    private var adjustedEnd: SIMD3<Float>? {
        guard let point = end.point else { return nil }
        let adjusted = SIMD3<Float>(point)
        return adjusted == segment.end ? nil : adjusted
    }

    private var valid: Bool {
        guard nominal.trimmingCharacters(in: .whitespaces).isEmpty
                || (nominalMeters.map { $0.isFinite && $0 > 0 } ?? false),
              start.point != nil, end.point != nil else { return false }
        let length = simd_distance(adjustedStart ?? segment.start, adjustedEnd ?? segment.end)
        return length.isFinite && length > 0
    }

    private func apply() {
        guard valid else { return }
        let axis: BeamPipeNetwork.AxisOverride?
        if adjustedStart != nil || adjustedEnd != nil {
            axis = BeamPipeNetwork.AxisOverride(start: adjustedStart ?? segment.start, end: adjustedEnd ?? segment.end)
        } else {
            axis = nil
        }
        onApply(nominalMeters, axis)
        dismiss()
    }
}

private struct BeamPipePlacementEditor: View {
    private let onApply: (BeamPipeProjectPlacement) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var translation: BeamPipePointDraft
    @State private var yaw: String

    init(placement: BeamPipeProjectPlacement, onApply: @escaping (BeamPipeProjectPlacement) -> Void) {
        self.onApply = onApply
        _translation = State(initialValue: BeamPipePointDraft(placement.translationMeters))
        _yaw = State(initialValue: String(placement.yawDegrees))
    }

    var body: some View {
        Form {
            BeamPipePointFields(title: pipeText("Project offset, m", "Смещение в проекте, м"), draft: $translation)
            Section {
                BeamPipeNumberField(title: pipeText("Rotation, degrees", "Поворот, градусы"), value: $yaw)
            } footer: {
                Text(pipeText("Z points up. Positive rotation moves X toward Y.",
                              "Ось Z направлена вверх. Положительный поворот направлен от X к Y."))
            }
        }
        .navigationTitle(pipeText("Project coordinates", "Координаты проекта"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(pipeText("Apply", "Применить")) {
                    if let placement {
                        onApply(placement)
                        dismiss()
                    }
                }
                .disabled(placement == nil)
            }
        }
    }

    private var placement: BeamPipeProjectPlacement? {
        guard let point = translation.point, let degrees = pipeParsed(yaw) else { return nil }
        return BeamPipeProjectPlacement(translationMeters: point, yawDegrees: degrees)
    }
}

private struct BeamPipePointDraft {
    var x: String
    var y: String
    var z: String

    init(_ point: SIMD3<Double>) {
        x = String(point.x)
        y = String(point.y)
        z = String(point.z)
    }

    init(_ point: SIMD3<Float>) {
        x = String(point.x)
        y = String(point.y)
        z = String(point.z)
    }

    var point: SIMD3<Double>? {
        guard let x = pipeParsed(x), let y = pipeParsed(y), let z = pipeParsed(z) else { return nil }
        return SIMD3(x, y, z)
    }
}

private struct BeamPipePointFields: View {
    let title: String
    @Binding var draft: BeamPipePointDraft

    var body: some View {
        Section {
            BeamPipeNumberField(title: "X", value: $draft.x)
            BeamPipeNumberField(title: "Y", value: $draft.y)
            BeamPipeNumberField(title: "Z", value: $draft.z)
        } header: { Text(title) }
    }
}

private struct BeamPipeNumberField: View {
    let title: String
    @Binding var value: String

    var body: some View {
        HStack {
            Text(title)
            TextField(title, text: $value)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct BeamPipeReadout: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
    }
}

private func pipeText(_ english: String, _ russian: String) -> String {
    let preferredLanguage = Bundle.main.preferredLocalizations.first
    return NSLocalizedString(english, value: preferredLanguage?.hasPrefix("ru") == true ? russian : english, comment: "")
}

private func pipeParsed(_ text: String) -> Double? {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
    guard let number = Double(normalized), number.isFinite else { return nil }
    return number
}

private func pipeFormatted(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...2)))
}

func pipeEquipmentSize(_ box: BeamPipeEquipment) -> String {
    [box.size.x, box.size.y, box.size.z].map { pipeFormatted(Double($0) * 1000) }.joined(separator: " × ")
        + " " + pipeText("mm", "мм")
}

func pipeMillimeters(_ meters: Float) -> String {
    "\(pipeFormatted(Double(meters) * 1_000)) \(pipeText("mm", "мм"))"
}
