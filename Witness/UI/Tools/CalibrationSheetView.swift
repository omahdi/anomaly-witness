import SwiftUI

/// One button, then one row per lens. Tap a lens for its numbers.
struct CalibrationSheetView: View {
    let store: WitnessStore
    let onShowGrid: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var calibrationTask: Task<Void, Never>?

    private var note: String? {
        let trimmed = store.calibrationNote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Measuring needs the cameras, so it waits for anything that is recording or scanning.
    private var isCameraBusy: Bool {
        if store.phase.isBusy || store.isRecordingWildTrack { return true }
        if [.armed, .capturing, .analyzing].contains(store.irSnapshot.phase) { return true }
        if [.detecting, .capturing, .passDone, .reconstructing].contains(store.objectCapture.stage) { return true }
        return [.scanning, .processing].contains(store.roomPlan.stage)
    }

    private var peakDistortion: Double {
        store.calibrations.map { abs(Double($0.maxDistortion)) }.filter(\.isFinite).max() ?? 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        if store.isCalibrating {
                            ProgressView()
                                .controlSize(.large)
                                .padding(.vertical, 8)
                            Button {
                                WT.hapticLight()
                                cancelCalibration()
                            } label: {
                                Text("Cancel").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .accessibilityIdentifier("cal.cancel")
                        } else {
                            Button(action: run) {
                                Text(store.calibrations.isEmpty ? "Measure Lenses" : "Measure Again")
                                    .frame(maxWidth: .infinity)
                            }
                            .witnessProminent()
                            .disabled(isCameraBusy)
                            .accessibilityIdentifier("cal.run")
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    Text(note ?? "Measures the distortion of each iPhone lens.")
                        .monospacedDigit()
                        .accessibilityIdentifier("cal.note")
                }

                if !store.calibrations.isEmpty {
                    Section("Lenses") {
                        ForEach(store.calibrations) { lensRow($0) }
                    }
                }

                Section {
                    Button("Show Test Grid", systemImage: "checkerboard.rectangle", action: onShowGrid)
                        .foregroundStyle(.primary)
                        .disabled(store.isCalibrating)
                        .accessibilityIdentifier("cal.show_grid")
                } footer: {
                    Text("Film this grid with your main camera to measure its lens too.")
                }
            }
            .witnessSheetForm()
            .navigationTitle("Lens Calibration")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") {
                        cancelCalibration()
                        onClose()
                    }
                    .accessibilityIdentifier("cal.close")
                }
            }
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.isCalibrating)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.calibrations.count)
        .onDisappear(perform: cancelCalibration)
    }

    private func run() {
        guard !store.isCalibrating, !isCameraBusy else { return }
        WT.hapticLight()
        calibrationTask?.cancel()
        calibrationTask = Task { @MainActor in
            defer { calibrationTask = nil }
            await store.backend?.runLensCalibration()
        }
    }

    @MainActor
    private func cancelCalibration() {
        let hadTask = calibrationTask != nil
        calibrationTask?.cancel()
        calibrationTask = nil
        guard store.isCalibrating || hadTask else { return }
        Task { await LensCalibrationEngine.cancelAndWait() }
    }

    // MARK: - Lens

    private func lensRow(_ lens: LensCalibrationSummary) -> some View {
        DisclosureGroup {
            Group {
                LabeledContent("Focal length", value: formattedPixelPair(Double(lens.fx), Double(lens.fy)))
                LabeledContent("Picture center", value: formattedPixelPair(Double(lens.cx), Double(lens.cy)))
                LabeledContent("Measured at", value: "\(lens.refWidth) × \(lens.refHeight)")
                LabeledContent("Pixel size", value: formattedPixelPitch(Double(lens.pixelSizeMM)))
                LabeledContent("Closest focus", value: closestFocus(lens))
                DistortionEnvelopePlot(maxDistortion: Double(lens.maxDistortion), scaleMax: peakDistortion)
                LabeledContent("Position (mm)", value: formattedTranslation(lens.translationMM))
                LabeledContent {
                    Text(formattedReadoutMs(lens.readoutMs))
                } label: {
                    Text("Rolling shutter")
                    Text("\(readoutAxisLabel(lens.readoutAxis, sign: lens.readoutSign)), \(WT.readoutSourceLabel(lens.readoutSource).lowercased())")
                }
            }
            .font(.subheadline)
        } label: {
            LabeledContent(lens.displayName, value: formattedFocal35mm(lens.focalLength35mm))
        }
        .monospacedDigit()
        .accessibilityIdentifier("cal.lens.\(lens.id)")
    }

    private func closestFocus(_ lens: LensCalibrationSummary) -> String {
        guard lens.minFocusDistanceMM > 0 else { return "—" }
        return String(format: "%.0f cm", Double(lens.minFocusDistanceMM) / 10)
    }

    private func formattedPixelPair(_ first: Double, _ second: Double) -> String {
        guard first.isFinite, second.isFinite else { return "—" }
        return String(format: "%.1f / %.1f px", first, second)
    }

    private func formattedPixelPitch(_ pixelSizeMM: Double) -> String {
        guard pixelSizeMM.isFinite, pixelSizeMM > 0 else { return "—" }
        return String(format: "%.2f µm", pixelSizeMM * 1000)
    }

    private func formattedFocal35mm(_ focalLength35mm: Double) -> String {
        guard focalLength35mm.isFinite, focalLength35mm > 0, focalLength35mm < 1_000_000 else {
            return "—"
        }
        return "\(Int(focalLength35mm.rounded())) mm"
    }

    private func formattedTranslation<C: Collection>(_ values: C) -> String where C.Element: BinaryFloatingPoint {
        guard values.count >= 3 else { return "—" }
        let coords = values.prefix(3).map { Double($0) }
        guard coords.count == 3, coords.allSatisfy(\.isFinite) else { return "—" }
        return String(
            format: "%.2f / %.2f / %.2f",
            abs(coords[0]) < 0.005 ? 0.0 : coords[0],
            abs(coords[1]) < 0.005 ? 0.0 : coords[1],
            abs(coords[2]) < 0.005 ? 0.0 : coords[2]
        )
    }

    private func formattedReadoutMs(_ readoutMs: Double?) -> String {
        guard let readoutMs, readoutMs.isFinite else { return "—" }
        let clean = abs(readoutMs) < 0.005 ? 0.0 : readoutMs
        return String(format: "%.2f ms", clean)
    }

    private func readoutAxisLabel<S: SignedNumeric & Comparable>(_ axis: String?, sign: S?) -> String {
        let normalized = (axis ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let isReversed = sign.map { $0 < .zero } ?? false
        let isPositive = sign.map { $0 > .zero } ?? false

        switch normalized {
        case "top_to_bottom", "toptobottom":
            return isReversed ? "Bottom → Top" : "Top → Bottom"
        case "bottom_to_top", "bottomtotop":
            return isReversed ? "Top → Bottom" : "Bottom → Top"
        case "left_to_right", "lefttoright":
            return isReversed ? "Right → Left" : "Left → Right"
        case "right_to_left", "righttoleft":
            return isReversed ? "Left → Right" : "Right → Left"
        case "vertical", "y", "row", "rows":
            if isReversed { return "Bottom → Top" }
            if isPositive { return "Top → Bottom" }
            return "Vertical"
        case "horizontal", "x", "column", "columns":
            if isReversed { return "Right → Left" }
            if isPositive { return "Left → Right" }
            return "Horizontal"
        case "", "unknown", "none", "unavailable", "unspecified":
            return "Axis unknown"
        default:
            let readable = normalized
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
            return isReversed ? "\(readable) (inverted)" : readable
        }
    }
}

private struct DistortionEnvelopePlot: View {
    let maxDistortion: Double
    let scaleMax: Double

    @Environment(\.displayScale) private var displayScale

    private var isFiniteMax: Bool {
        maxDistortion.isFinite
    }

    private var formattedMax: String {
        guard isFiniteMax else { return "—" }
        let displayValue = abs(maxDistortion) < 0.00005 ? 0.0 : maxDistortion
        return String(format: "%.4f at the edge", displayValue)
    }

    var body: some View {
        let safeMax = isFiniteMax ? maxDistortion : 0.0
        let magnitude = abs(safeMax)
        let isNegative = safeMax < 0
        let safeScale = (scaleMax.isFinite && scaleMax > 0) ? scaleMax : 0.0
        let normalizedAmplitude = safeScale > 0 ? min(max(magnitude / safeScale, 0.0), 1.0) : 0.0
        let pixel = 1.0 / max(displayScale, 1.0)

        let ink = WT.ink
        let tertiary = WT.inkTertiary
        let hairline = WT.hairline
        let hairlineSoft = WT.hairlineSoft

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Distortion")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(formattedMax)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }

            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                let leftPad: CGFloat = 2
                let rightPad: CGFloat = 3
                let topPad: CGFloat = 5
                let labelBand: CGFloat = 17
                let plotWidth = max(size.width - leftPad - rightPad, 1)
                let bottomY = max(size.height - labelBand, topPad + 1)
                let plotHeight = max(bottomY - topPad, 1)
                let baselineY = isNegative ? topPad : bottomY
                let direction: CGFloat = isNegative ? 1.0 : -1.0

                let ticks: [(r: CGFloat, label: String, anchor: UnitPoint)] = [
                    (0.0, "r=0", .topLeading),
                    (0.5, "0.5", .top),
                    (1.0, "1.0", .topTrailing)
                ]

                for tick in ticks {
                    let x = leftPad + tick.r * plotWidth

                    var guide = Path()
                    guide.move(to: CGPoint(x: x, y: topPad))
                    guide.addLine(to: CGPoint(x: x, y: bottomY))
                    context.stroke(guide, with: .color(hairlineSoft), lineWidth: pixel)

                    var mark = Path()
                    mark.move(to: CGPoint(x: x, y: bottomY))
                    mark.addLine(to: CGPoint(x: x, y: bottomY + 3))
                    context.stroke(mark, with: .color(hairline), lineWidth: max(pixel, 0.75))

                    let labelText = Text(tick.label)
                        .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(tertiary)
                    context.draw(labelText, at: CGPoint(x: x, y: bottomY + 4), anchor: tick.anchor)
                }

                var baseline = Path()
                baseline.move(to: CGPoint(x: leftPad, y: baselineY))
                baseline.addLine(to: CGPoint(x: leftPad + plotWidth, y: baselineY))
                context.stroke(
                    baseline,
                    with: .color(tertiary.opacity(0.75)),
                    style: StrokeStyle(lineWidth: max(pixel, 0.75), dash: [3, 3])
                )

                let endX = leftPad + plotWidth
                if normalizedAmplitude > 0 {
                    let steps = 80
                    var curve = Path()
                    var endY = baselineY

                    for step in 0...steps {
                        let r = Double(step) / Double(steps)
                        let x = leftPad + CGFloat(r) * plotWidth
                        let y = baselineY + direction * CGFloat(r * r * r * normalizedAmplitude) * plotHeight
                        if step == 0 {
                            curve.move(to: CGPoint(x: x, y: y))
                        } else {
                            curve.addLine(to: CGPoint(x: x, y: y))
                        }
                        if step == steps {
                            endY = y
                        }
                    }

                    var area = curve
                    area.addLine(to: CGPoint(x: endX, y: baselineY))
                    area.closeSubpath()
                    context.fill(area, with: .color(ink.opacity(0.06)))

                    context.stroke(
                        curve,
                        with: .color(ink),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )

                    let dotRadius: CGFloat = 2.0
                    let dotRect = CGRect(
                        x: endX - dotRadius,
                        y: endY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: dotRect), with: .color(ink))
                } else {
                    let dotRadius: CGFloat = 1.5
                    let dotRect = CGRect(
                        x: endX - dotRadius,
                        y: baselineY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: dotRect), with: .color(tertiary))
                }
            }
            .frame(height: 56)
            .accessibilityHidden(true)

            Text("From the center of the picture to its corner")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
