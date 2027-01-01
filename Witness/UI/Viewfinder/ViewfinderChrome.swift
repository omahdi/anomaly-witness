import SwiftUI

// MARK: - Viewfinder State

@MainActor
extension WitnessStore {
    var vfIsAudioCaptureActive: Bool {
        isRecordingWildTrack
            || irSnapshot.phase == .armed
            || irSnapshot.phase == .capturing
            || irSnapshot.phase == .analyzing
    }

    /// Room and Object scans run outside the shared capture phase.
    var vfIsNativeScanActive: Bool {
        switch objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing: return true
        case .unsupported, .idle, .ready, .completed, .failed: break
        }
        switch roomPlan.stage {
        case .scanning, .processing: return true
        case .unsupported, .idle, .completed, .failed: return false
        }
    }

    var vfIsSessionBusy: Bool {
        phase.isBusy || vfIsAudioCaptureActive || vfIsNativeScanActive
    }

    /// The guided 360° light capture, on its own or as a step of Guided Set Capture.
    var vfIsLightProbe: Bool {
        if mode == .hdri { return hdriSubmode == .probe }
        return mode == .doItAll && doItAll.active && doItAll.current == .hdri
    }

    /// From the first shot until Done or Cancel, so other controls stay out of the way between shots.
    var vfIsLightSessionOpen: Bool { vfIsLightProbe && hdriProgress.capturedCount > 0 }

    /// Something is being captured or saved: every control that could interrupt it is hidden.
    var vfIsCapturing: Bool { vfIsSessionBusy || vfIsLightSessionOpen }

    /// The camera films a take in this mode, so lens and camera choices apply.
    var vfIsFilmMode: Bool {
        mode == .take || mode == .dual
            || (mode == .doItAll && (!doItAll.active || doItAll.current == .take))
    }

    /// The camera that leads the picture, after the engine's own adjustments.
    var vfLeadCamera: Setup.Camera {
        let s = effectiveSetup()
        return s[keyPath: s.lead(front: effectiveIsFront(for: s))]
    }

    /// The best guess at it before the lenses are known, so a hidden label already has its final width.
    var vfExpectedCamera: Setup.Camera {
        let s = effectiveSetup(), front = effectiveIsFront(for: s)
        return gear.fittingTwoCameras(s, front: front)[keyPath: s.lead(front: front)]
    }

    // What the camera screen may show during a launch. Each turns true once, when the real value is in.
    var vfKnowsLenses: Bool { didDiscoverGear && !vfIsLaunchStaged }
    var vfKnowsTimeLeft: Bool { telemetry.isRemainingTimeKnown && !vfIsLaunchStaged }
    var vfKnowsLibrary: Bool { didLoadLibrary && !vfIsLaunchStaged }
    var vfKnowsProject: Bool { didRestoreProject && !vfIsLaunchStaged }

    /// Only ever true while a launch is staged.
    var vfIsLaunchStaged: Bool {
        #if DEBUG || targetEnvironment(simulator)
        debugLaunchHold != nil
        #else
        false
        #endif
    }
}

extension View {
    /// Keeps the view's place but hides it until its value is known, then fades it in. Nothing else animates.
    func appears(when isKnown: Bool) -> some View {
        animation(.easeOut(duration: 0.15)) { $0.opacity(isKnown ? 1 : 0) }
            .allowsHitTesting(isKnown)
            .accessibilityHidden(!isKnown)
    }

    /// The same for glass, which ignores opacity inside a `GlassEffectContainer`.
    func glass(_ glass: Glass, in shape: some Shape, when isKnown: Bool) -> some View {
        animation(.easeOut(duration: 0.15)) { $0.glassEffect(isKnown ? glass : .identity, in: shape) }
    }
}

extension ScanSubmode {
    var viewfinderLine: String {
        switch self {
        case .room: "Floor plan with walls and doors"
        case .lidar: "Detailed surface of a space"
        case .object: "3D model of one object"
        case .face: "Expressions and head movement"
        }
    }
}

// MARK: - Glass Buttons

/// Round floating control. The glass sits on the button itself, so callers can add glassEffectID.
struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let id: String
    var size: CGFloat = WT.hitMin
    var badge: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.39, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Circle()
                            .fill(badge)
                            .frame(width: 8, height: 8)
                            .padding(size * 0.2)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .circle)
        .accessibilityLabel(label)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
        .accessibilityIdentifier(id)
    }
}

struct GlassTextButton: View {
    let title: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 16)
                .frame(minHeight: WT.hitMin)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Segmented Glass Pill

struct GlassSegmentedPill<Item: Hashable & Identifiable>: View where Item.ID == String {
    let items: [Item]
    let selected: Item
    let label: (Item) -> String
    let idPrefix: String
    let accessibilityName: String
    /// Hides the pill in place until its items are known, then fades it in.
    var isKnown = true
    let onSelect: (Item) -> Void

    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                segment(item)
            }
        }
        .fixedSize()
        .appears(when: isKnown)
        .glass(WT.chromeGlass, in: .rect(cornerRadius: WT.hitMin / 2), when: isKnown)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityName)
        .accessibilityIdentifier("\(idPrefix)_strip")
        .accessibilityHidden(!isKnown)
    }

    private func segment(_ item: Item) -> some View {
        let isOn = item == selected
        return Button {
            guard !isOn else { return }
            WT.hapticSelect()
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { onSelect(item) }
        } label: {
            Text(label(item))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.white.opacity(0.85)))
                .lineLimit(1)
                .padding(.horizontal, 16)
                .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                .background {
                    if isOn {
                        Capsule()
                            .fill(Color.white.opacity(0.22))
                            .padding(4)
                            // Without movement each item keeps its own shape, so the change fades.
                            .matchedGeometryEffect(id: reduceMotion ? item.id : "selection", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("\(idPrefix).\(item.id.replacingOccurrences(of: " ", with: "_"))")
    }
}

// MARK: - Lens Zoom

struct LensSwitcherPill: View {
    /// False until the lenses were looked up. Until then the pill is invisible.
    let isKnown: Bool
    let gear: Gear
    let activeLens: String
    let onSelect: (String) -> Void

    private struct Lens: Hashable, Identifiable {
        let id: String
        let title: String
    }

    private var lenses: [Lens] {
        // Never seen. Three lenses take the room most iPhones need, so the Previz pill beside it keeps its size.
        guard isKnown else {
            return [("ultra wide", "0.5×"), ("wide", "1×"), ("telephoto", "4×")].map { Lens(id: $0.0, title: $0.1) }
        }
        let order = ["ultra wide", "wide", "telephoto"]
        return gear.names(front: false)
            .sorted { (order.firstIndex(of: $0) ?? 99) < (order.firstIndex(of: $1) ?? 99) }
            .map { Lens(id: $0, title: gear.zoom($0) ?? WT.lensDisplayName($0)) }
    }

    var body: some View {
        let list = lenses
        if list.count > 1, let active = list.first(where: { $0.id == activeLens }) ?? list.first {
            GlassSegmentedPill(
                items: list,
                selected: active,
                label: \.title,
                idPrefix: "vf.lens",
                accessibilityName: "Zoom",
                isKnown: isKnown,
                onSelect: { onSelect($0.id) }
            )
            .monospacedDigit()
        }
    }
}

// MARK: - Top Bar

/// The project the next take goes into. Opens the Project sheet.
struct ProjectPill: View {
    /// False until this launch's project was looked up. Until then the pill only holds its place.
    let isKnown: Bool
    /// nil until the first take starts one.
    let name: String?
    let action: () -> Void

    var body: some View {
        Button {
            WT.hapticLight()
            action()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "folder")
                    .font(.footnote.weight(.semibold))
                Text(name ?? "New Project")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            // The primary style on glass would skip the fade.
            .foregroundStyle(.white)
            .padding(.leading, 14)
            .padding(.trailing, 16)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
            .appears(when: isKnown)
        }
        .buttonStyle(.plain)
        .glass(WT.interactiveGlass, in: .capsule, when: isKnown)
        .accessibilityLabel("Project")
        .accessibilityValue(name ?? "New Project")
        .accessibilityHint("Chooses where your next take goes")
        .accessibilityIdentifier("vf.project")
        .allowsHitTesting(isKnown)
        .accessibilityHidden(!isKnown)
    }
}

/// The job that borrowed the viewfinder.
struct JobTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(minHeight: WT.hitMin)
            .glassEffect(WT.chromeGlass, in: .capsule)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("vf.tool_title")
    }
}

/// "4K 30 · Log" over the time left. Shows and hides the Pro strip. A yellow dot flags a settings clash or
/// missing depth.
struct FormatPill: View {
    let store: WitnessStore
    let isOn: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var remaining: (short: String, spoken: String)? {
        // Holds the line's place. It is hidden and never spoken.
        guard store.vfKnowsTimeLeft else { return ("00m left", "") }
        let seconds = store.telemetry.remainingSeconds
        guard seconds.isFinite, seconds > 0, seconds < 36_000 else { return nil }
        if seconds < 60 { return ("Under 1m left", "less than a minute left") }
        if seconds < 5_400 {
            let minutes = Int(seconds / 60)
            return ("\(minutes)m left", "\(minutes) minutes left")
        }
        let hours = Int(seconds / 3_600)
        return ("\(hours)h left", "\(hours) hours left")
    }

    var body: some View {
        let isFormatKnown = store.vfKnowsLenses
        let camera = isFormatKnown ? store.vfLeadCamera : store.vfExpectedCamera
        let needsAttention = store.controlsNeedAttention
        Button {
            WT.hapticSelect()
            action()
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    if needsAttention {
                        Circle()
                            .fill(WT.warn)
                            .frame(width: 6, height: 6)
                    }
                    Text("\(camera.picture) · \(camera.colour.name)")
                        .font(.footnote.weight(.semibold))
                        // The primary style on glass would skip the fade.
                        .foregroundStyle(.white)
                        .appears(when: isFormatKnown)
                }
                if let remaining {
                    Text(remaining.short)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .appears(when: store.vfKnowsTimeLeft)
                }
            }
            .lineLimit(1)
            .fixedSize()
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .background {
                if isOn {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .padding(4)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        // With hours of room the second line goes, and the first one settles in the middle.
        .animation(reduceMotion ? nil : WT.quick, value: remaining == nil)
        .accessibilityLabel(isFormatKnown ? "Video format \(camera.picture), \(camera.colour.name)" : "Video format")
        .accessibilityValue(
            [store.vfKnowsTimeLeft ? remaining?.spoken : nil, needsAttention ? "Settings need attention" : nil]
                .compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityHint(isOn ? "Hides the pro controls" : "Shows the pro controls")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("vf.status_pill")
    }
}

// MARK: - Recording Timer & Progress

struct RecordingTimer: View {
    let store: WitnessStore

    private var text: String {
        if store.setup.screen.showTimecode, store.telemetry.timecode != "00:00:00:00" {
            return store.telemetry.timecode
        }
        let total = store.elapsedSeconds.isFinite ? max(0, Int(store.elapsedSeconds)) : 0
        let hours = total / 3_600, minutes = (total % 3_600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.headline)
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 15)
        .frame(minHeight: 38)
        .background(WT.tally, in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording")
        .accessibilityValue(text)
        .accessibilityIdentifier("vf.tally")
    }
}

struct WorkingPill: View {
    let label: String

    var body: some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 15)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vf.working")
    }
}

// MARK: - Message Slot

/// The single line under the top bar. The viewfinder picks the most important one.
struct ViewfinderMessage: Equatable {
    enum Tone { case plain, warning, error }

    var id: String
    var text: String
    var tone: Tone = .plain
    var actionLabel: String? = nil
    var actionID: String? = nil
    /// Goes away by itself, or with a tap.
    var isTemporary = false
    /// How long it stays when nobody taps it.
    var seconds: Double = 4
}

struct MessagePill: View {
    let message: ViewfinderMessage
    let onAction: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch message.tone {
            case .plain:
                EmptyView()
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(WT.warn)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(WT.tally)
            }

            Text(message.text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .padding(.vertical, 10)

            if let label = message.actionLabel, let id = message.actionID {
                Button { onAction(id) } label: {
                    Text(label)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .padding(.leading, 11)
                        .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(WT.hairlineStrong)
                                .frame(width: 1, height: 18)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vf.message_action")
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .frame(minHeight: WT.hitMin)
        .contentShape(Rectangle())
        .onTapGesture { if message.isTemporary { onDismiss() } }
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: WT.hitMin / 2))
        .frame(maxWidth: 440)
        .accessibilityElement(children: message.actionLabel == nil ? .combine : .contain)
        .accessibilityIdentifier(message.isTemporary ? "toast.banner" : "vf.coach_hint")
        .task(id: message.id) {
            guard message.isTemporary else { return }
            AccessibilityNotification.Announcement(message.text).post()
            try? await Task.sleep(for: .seconds(message.seconds))
            if !Task.isCancelled { onDismiss() }
        }
    }
}

struct AppendTargetChip: View {
    let title: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text("Adding to \(title)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop adding to this recording")
            .accessibilityIdentifier("vf.append_cancel")
        }
        .padding(.leading, 16)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.append_chip")
    }
}

/// Plain text on the picture. The scrim behind it keeps it readable.
struct QuietLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(false)
            .accessibilityIdentifier("vf.quiet_line")
    }
}

// MARK: - Guided Set Capture Steps

struct GuidedStepsView: View {
    let state: DoItAllState
    let onSkip: () -> Void
    let onFinish: () -> Void

    private var isLast: Bool { state.currentIndex >= state.steps.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                ForEach(Array(state.steps.enumerated()), id: \.element.id) { index, step in
                    Capsule()
                        .fill(fill(index: index, step: step))
                        .frame(height: 4)
                }
            }
            .padding(.top, 14)
            .accessibilityHidden(true)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let line {
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)

                if state.active {
                    Button(action: isLast ? onFinish : onSkip) {
                        Text(isLast ? "Finish" : "Skip")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(isLast ? "doitall.finish" : "doitall.skip")
                }
            }
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 440)
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("doitall.stepper")
    }

    private func fill(index: Int, step: DoItAllStep) -> Color {
        if state.completed.contains(step) { return WT.ok }
        if state.active && index == state.currentIndex { return .white }
        return .white.opacity(0.25)
    }

    private var title: String {
        guard state.active, let step = state.current else { return "\(state.steps.count) steps" }
        let name = switch step {
        case .scan: "Scan the room"
        case .hdri: "Capture the light"
        case .take: "Film the take"
        case .cleanPlate: "Clean plate"
        }
        return "\(state.currentIndex + 1) of \(state.steps.count) · \(name)"
    }

    private var line: String? {
        guard state.active, let step = state.current else { return "Press the shutter to begin." }
        return switch step {
        case .scan: "Turn slowly, then tilt up and down once."
        case .hdri: "Stand where your subject will be."
        case .take: nil
        case .cleanPlate: "Clear the frame and hold steady."
        }
    }
}

// MARK: - After a Take

struct PostTakeToast: View {
    let banner: PostTakeBanner
    let title: String
    var isKept: Bool = false
    let onView: () -> Void
    let onAddScan: () -> Void
    var onToggleKeep: (() -> Void)? = nil
    var onNextTake: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var dragX: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Only something the person may need to act on. A good take says nothing more.
    private var problem: String? {
        if banner.health.grade != .clean, !banner.health.summary.isEmpty { return banner.health.summary }
        if banner.verdict?.grade == .hard { return banner.verdict?.why ?? "This take may be hard to use" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if banner.scriptID != nil {
                scriptTakeContent
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        titleText.fixedSize()
                        Spacer(minLength: 4)
                        if banner.offerScanAfter { addScanButton }
                        viewButton
                        closeButton
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 14) {
                            titleText
                            Spacer(minLength: 4)
                            viewButton
                            closeButton
                        }
                        if banner.offerScanAfter { addScanButton }
                    }
                }
            }
            if let problem {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(WT.warn)
                    Text(problem)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .font(.footnote)
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.leading, 18)
        .padding(.vertical, 3)
        .frame(maxWidth: 420)
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 25))
        .offset(x: dragX)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { dragX = $0.translation.width }
                .onEnded { value in
                    if abs(value.predictedEndTranslation.width) > 140 || value.predictedEndTranslation.height > 90 {
                        onDismiss()
                    } else {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { dragX = 0 }
                    }
                }
        )
        .task(id: banner.id) {
            dragX = 0
            // Someone using VoiceOver needs time to reach it, so it waits for them.
            guard !UIAccessibility.isVoiceOverRunning else { return }
            // The floor is for one that waited behind a card.
            try? await Task.sleep(for: .seconds(max(4, banner.expiresAt.timeIntervalSinceNow)))
            if !Task.isCancelled { onDismiss() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onDismiss)
        .accessibilityIdentifier("posttake.card")
    }

    // MARK: Script Takes

    private var scriptTakeLabel: String {
        guard let number = banner.scriptTakeNumber ?? banner.recording.scriptTakeNumber else { return "Take saved" }
        return "Take \(number) saved"
    }

    /// One row on most iPhones. The close button goes first when space is short, because a swipe also closes it.
    private var scriptTakeContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                scriptTakeTitle
                Spacer(minLength: 2)
                scriptTakeActions
                closeButton
                    .padding(.leading, 6)
            }
            HStack(spacing: 6) {
                scriptTakeTitle
                Spacer(minLength: 2)
                scriptTakeActions
            }
            .padding(.trailing, 9)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    scriptTakeTitle
                    Spacer(minLength: 2)
                    scriptPill("View", id: "posttake.inspect", action: onView)
                    closeButton
                        .padding(.leading, 6)
                }
                HStack(spacing: 6) {
                    keepButton
                    if let onNextTake {
                        scriptPill("Next Take", id: "posttake.next_take", action: onNextTake)
                    }
                }
                .padding(.trailing, 9)
                .padding(.bottom, 3)
            }
        }
    }

    private var scriptTakeTitle: some View {
        Text(scriptTakeLabel)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var scriptTakeActions: some View {
        keepButton
        if let onNextTake {
            scriptPill("Next Take", id: "posttake.next_take", action: onNextTake)
        }
        scriptPill("View", id: "posttake.inspect", action: onView)
    }

    @ViewBuilder
    private var keepButton: some View {
        if let onToggleKeep {
            scriptPill(
                isKept ? "Kept" : "Keep",
                symbol: isKept ? "star.fill" : "star",
                isOn: isKept,
                id: "posttake.keep",
                action: onToggleKeep
            )
            .accessibilityLabel("Keep take")
            .accessibilityAddTraits(isKept ? .isSelected : [])
        }
    }

    private func scriptPill(
        _ title: String,
        symbol: String? = nil,
        isOn: Bool = false,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isOn ? Color.black : Color.primary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(isOn ? Color.white : Color.white.opacity(0.18), in: .capsule)
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var titleText: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    private var addScanButton: some View {
        textButton("Add 3D Scan", id: "posttake.scan", action: onAddScan)
    }

    private var viewButton: some View {
        textButton("View", id: "posttake.inspect", action: onView)
    }

    private func textButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(Color.white.opacity(0.18), in: .capsule)
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, -14)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("posttake.dismiss")
    }
}

// MARK: - Scan Progress

/// One instruction while a scan runs, with coverage or room size when there is something to show.
struct ScanProgressCard: View {
    let store: WitnessStore

    private struct Content {
        var title: String
        var detail: String? = nil
        var showsCoverage = false
        var isWorking = false
        var action: (title: String, id: String, run: @MainActor () -> Void)? = nil
    }

    var body: some View {
        if let content {
            HStack(spacing: 12) {
                if content.showsCoverage {
                    ScanCoverageRing(progress: store.scanProgress)
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("Coverage")
                        .accessibilityValue(WT.percentString(store.scanProgress.coverageFraction))
                } else if content.isWorking {
                    ProgressView()
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(content.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let detail = content.detail {
                        Text(detail)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)

                if let action = content.action {
                    Spacer(minLength: 4)
                    Button(action: action.run) {
                        Text(action.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(action.id)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 28))
            .frame(maxWidth: 420)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vf.scan_progress")
        }
    }

    private var content: Content? {
        if store.phase == .scanning {
            return store.mode == .scan && store.scanSubmode == .face ? faceContent : meshContent
        }
        guard store.mode == .scan else { return nil }
        switch store.scanSubmode {
        case .room: return roomContent
        case .object: return objectContent
        case .lidar, .face: return nil
        }
    }

    private var meshContent: Content {
        let p = store.scanProgress
        let title: String
        if store.telemetry.trackingState < 2 {
            title = "Move slowly"
        } else if p.coverageFraction >= 0.999 {
            title = "All covered"
        } else if !p.azimuthBins.allSatisfy({ $0 }) {
            title = "Turn slowly, all the way around"
        } else if !p.lookedUp {
            title = "Tilt up to the ceiling"
        } else if !p.lookedDown {
            title = "Tilt down to the floor"
        } else {
            title = "Walk closer to add detail"
        }
        return Content(title: title, showsCoverage: true)
    }

    private var faceContent: Content {
        Content(title: store.scanProgress.seesFace ? "Turn slowly and make expressions" : "Center your face")
    }

    private var roomContent: Content? {
        let snap = store.roomPlan
        switch snap.stage {
        case .scanning:
            let size = Self.roomSize(areaM2: snap.floorAreaM2, heightM: snap.ceilingHeightM)
            return Content(title: "Point at walls, corners, and doors", detail: size)
        case .processing:
            return Content(title: "Building the room model", isWorking: true)
        case .unsupported, .idle, .completed, .failed:
            return nil
        }
    }

    private var objectContent: Content? {
        let snap = store.objectCapture
        let photos = "\(snap.shotsTaken) \(snap.shotsTaken == 1 ? "photo" : "photos")"
        switch snap.stage {
        case .detecting:
            return Content(
                title: "Fit the box around the object",
                action: ("Reset", "obj.reset", { store.backend?.objectCaptureResetDetection() })
            )
        case .capturing:
            let feedback = snap.feedback.first ?? ""
            return Content(
                title: feedback.isEmpty ? "Walk slowly around the object" : feedback,
                detail: photos,
                action: ("Flip", "obj.flip", { store.backend?.objectCaptureBeginNewPass(flipped: true) })
            )
        case .passDone:
            return Content(
                title: "Turn the object over to scan the bottom",
                detail: photos,
                action: ("Flip", "obj.flip", { store.backend?.objectCaptureBeginNewPass(flipped: true) })
            )
        case .reconstructing:
            return Content(
                title: "Building the 3D model",
                detail: WT.percentString(snap.reconstructionProgress),
                isWorking: true
            )
        case .unsupported, .idle, .ready, .completed, .failed:
            return nil
        }
    }

    /// "18 m² · 2.4 m high", or feet where people use them.
    static func roomSize(areaM2: Double, heightM: Double, locale: Locale = .current) -> String? {
        let usesFeet = locale.measurementSystem == .us
        var parts: [String] = []
        if areaM2.isFinite, areaM2 > 0 {
            let area = (usesFeet ? areaM2 * 10.7639 : areaM2).formatted(.number.precision(.fractionLength(0)))
            parts.append(usesFeet ? "\(area) ft²" : "\(area) m²")
        }
        if heightM.isFinite, heightM > 0 {
            if usesFeet {
                let inches = Int((heightM * 39.3701).rounded())
                parts.append("\(inches / 12)′ \(inches % 12)″ high")
            } else {
                parts.append("\(heightM.formatted(.number.precision(.fractionLength(1)))) m high")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Light Progress

struct LightProgressPill: View {
    let progress: HDRIProgress
    let isShooting: Bool

    var body: some View {
        let total = progress.sectors.count
        HStack(spacing: 8) {
            Text("\(progress.capturedCount) of \(total)")
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(.primary)
            Text(line(total: total))
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .lineLimit(1)
        .padding(.horizontal, 18)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vf.light_progress")
    }

    private func line(total: Int) -> String {
        if progress.capturedCount >= total { return "Ready to finish" }
        return isShooting || progress.alignedToTarget ? "Hold still" : "Aim at the next dot"
    }
}

// MARK: - Shutter

struct RecordButton: View {
    enum Look: Equatable {
        /// Red core: starts a recording or a scan.
        case record
        /// White core: takes a photo.
        case photo
        /// White core with progress around it.
        case photoProgress(Double)
        case stop
        /// Everything is captured; the next press finishes.
        case finish
        /// Disabled. Without a spinner when nothing is on its way.
        case wait(label: String, isWorking: Bool = true)
    }

    let look: Look
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progress: Double? {
        switch look {
        case .photoProgress(let p): min(max(p.isFinite ? p : 0, 0), 1)
        case .finish: 1
        case .record, .photo, .stop, .wait: nil
        }
    }

    private var isStop: Bool {
        switch look {
        case .stop: true
        case .record, .photo, .photoProgress, .finish, .wait: false
        }
    }

    private var isWaiting: Bool {
        if case .wait = look { return true }
        return false
    }

    private var isSpinning: Bool {
        if case .wait(_, let isWorking) = look { return isWorking }
        return false
    }

    private var coreColor: Color {
        switch look {
        case .record, .stop: WT.tally
        case .photo, .photoProgress, .finish: .white
        case .wait: .white.opacity(0.14)
        }
    }

    private var label: String {
        switch look {
        case .record: "Record"
        case .photo, .photoProgress: "Take photo"
        case .stop: "Stop"
        case .finish: "Finish"
        case .wait(let label, _): label
        }
    }

    var body: some View {
        Button {
            WT.hapticMedium()
            action()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(isWaiting || progress != nil ? 0.32 : 1), lineWidth: 4)

                Circle()
                    .inset(by: 2)
                    .trim(from: 0, to: progress ?? 0)
                    .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .opacity(progress == nil ? 0 : 1)

                RoundedRectangle(cornerRadius: isStop ? 8 : 30, style: .continuous)
                    .fill(coreColor)
                    .frame(width: isStop ? 30 : 60, height: isStop ? 30 : 60)

                if look == .finish {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                }
                if isSpinning {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: WT.shutterSize, height: WT.shutterSize)
            .contentShape(Circle())
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: look)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.93))
        .frame(width: WT.shutterSize, height: WT.shutterSize)
        .contentShape(.accessibility, Circle())
        .disabled(isWaiting)
        .accessibilityLabel(label)
        .accessibilityValue(progress.map { WT.percentString($0) } ?? "")
        .accessibilityIdentifier("vf.record")
    }
}

// MARK: - Library Thumbnail

struct LibraryThumbButton: View {
    /// False until the recordings were read once. Until then the tile stays plain.
    let isKnown: Bool
    let thumbnail: UIImage?
    let count: Int
    let autoSaveProgress: Double?
    let hasRecovery: Bool
    /// Another device is copying takes off this one.
    let isSharing: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: action) {
            ZStack {
                Color(white: 0.16)
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .appears(when: isKnown)
                if let autoSaveProgress {
                    Color.black.opacity(0.55)
                    Circle()
                        .stroke(.white.opacity(0.25), lineWidth: 2.5)
                        .padding(13)
                    Circle()
                        .trim(from: 0, to: min(max(autoSaveProgress, 0), 1))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(13)
                }
            }
            .frame(width: 50, height: 50)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.15), lineWidth: 1) }
            .overlay(alignment: .topTrailing) {
                if hasRecovery || isSharing {
                    Circle()
                        .fill(hasRecovery ? WT.warn : WT.ok)
                        .frame(width: 10, height: 10)
                        .offset(x: 3, y: -3)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Library")
        .accessibilityValue([spokenCount, isSharing ? "sharing takes" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("vf.library")
    }

    private var spokenCount: String? {
        guard isKnown else { return nil }
        return count == 0 ? "Empty" : "\(count) \(count == 1 ? "recording" : "recordings")"
    }
}

// MARK: - Camera Flip

/// Switches the camera in focus. With Record Both Cameras on, the other one keeps recording.
struct CameraControl: View {
    let store: WitnessStore

    var body: some View {
        let isFront = store.setup.beside ? store.setup.screen.me : store.isFront
        GlassCircleButton(
            symbol: "arrow.triangle.2.circlepath",
            label: isFront ? "Switch to back camera" : "Switch to front camera",
            id: "vf.flip",
            size: 50
        ) {
            WT.hapticSelect()
            if store.setup.beside {
                store.updateSetup { $0.screen.me.toggle() }
            } else {
                store.backend?.setFrontCamera(!store.isFront)
            }
        }
        .accessibilityValue(isFront ? "Front" : "Back")
    }
}

// MARK: - Shutter Dock

/// Library, shutter and camera control. In landscape the same controls stack beside the picture.
struct ShutterDockView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let isVertical: Bool
    /// A card over the picture says what is wrong.
    let isCameraDown: Bool
    /// The start the picture waits for, so the spinner here keeps the same time as the one there.
    let pictureWait: MainViewfinderView.PictureWait
    let onToggleRide: () -> Void

    private struct Wait: Equatable {
        var isPreparing: Bool
        var picture: MainViewfinderView.PictureWait
    }

    @State private var showPreparingSpinner = false

    private var isAudioStep: Bool {
        store.mode == .audio
    }

    private var isPhotoMode: Bool {
        store.mode == .hdri || store.vfIsLightProbe
            || (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .cleanPlate)
    }

    private var isSessionPreparing: Bool {
        guard store.phase == .idle, !isShutterOff, !isAudioStep else { return false }
        if store.isTrackedPreviewStarting || store.isObjectScanStarting || store.vfIsLaunchStaged { return true }
        return !store.isSessionReady && !store.isSimulated
    }

    /// A scan that is already running can still be stopped and saved.
    private var isShutterOff: Bool {
        guard isCameraDown, !isAudioStep, !store.vfIsNativeScanActive else { return false }
        switch store.phase {
        case .idle, .between: return true
        default: return false
        }
    }

    private var isLightComplete: Bool {
        store.vfIsLightProbe && store.hdriProgress.coverageFraction >= 1
    }

    // MARK: Shutter

    private var look: RecordButton.Look {
        switch store.phase {
        case .preparing:
            return .wait(label: "Getting ready")
        case .saving:
            return .wait(label: "Saving")
        case .processing:
            return .wait(label: "Working")
        case .countdown, .recording, .scanning:
            return .stop
        case .capturingPhoto(let fraction, _):
            return .photoProgress(store.vfIsLightProbe ? store.hdriProgress.coverageFraction : fraction)
        case .between:
            return isShutterOff ? .wait(label: "Camera not ready", isWorking: false) : .record
        case .idle:
            return idleLook
        }
    }

    private var idleLook: RecordButton.Look {
        if isAudioStep { return audioLook }
        if isPhotoMode && store.hdriProgress.isStitching { return .wait(label: "Working") }
        if isShutterOff { return .wait(label: "Camera not ready", isWorking: false) }
        if store.mode == .scan, store.scanSubmode == .room, store.isRoomScanStarting {
            return .wait(label: "Starting the room scan")
        }
        if isSessionPreparing && showPreparingSpinner { return .wait(label: "Getting ready") }
        if isPhotoMode {
            if isLightComplete { return .finish }
            return store.vfIsLightSessionOpen ? .photoProgress(store.hdriProgress.coverageFraction) : .photo
        }
        if store.mode == .scan, store.scanSubmode == .object {
            switch store.objectCapture.stage {
            case .capturing:
                let shots = Double(store.objectCapture.shotsTaken) / Double(max(1, store.objectCapture.maxShots))
                return .photoProgress(shots)
            case .passDone: return .finish
            case .reconstructing: return .wait(label: "Building the 3D model")
            case .unsupported, .idle, .ready, .detecting, .completed, .failed: return .record
            }
        }
        if store.mode == .scan, store.scanSubmode == .room {
            if store.roomPlan.stage == .scanning { return .stop }
            if store.roomPlan.stage == .processing { return .wait(label: "Building the room model") }
        }
        return .record
    }

    private var audioLook: RecordButton.Look {
        if store.isRecordingWildTrack || store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing {
            return .stop
        }
        return store.irSnapshot.phase == .analyzing ? .wait(label: "Working") : .record
    }

    private var isShutterDisabled: Bool {
        if isSessionPreparing || isShutterOff { return true }
        guard store.phase == .idle, store.mode == .scan else { return false }
        if !store.gear.supports(store.scanSubmode) { return true }
        return store.scanSubmode == .object
            && store.objectCapture.stage == .capturing
            && !store.objectCapture.canCaptureShot
    }

    private var shutter: some View {
        RecordButton(look: look) {
            guard !isShutterDisabled else { return }
            if store.mode == .hdri, store.hdriSubmode == .chart, store.phase == .idle {
                // Numbered, so a second chart never replaces the first.
                store.backend?.captureReferenceChart(label: "chart_\(store.hdriProgress.chartCount + 1)")
            } else {
                // Also finishes a light capture once every direction is covered.
                store.backend?.triggerPrimaryAction()
            }
        }
        .disabled(isShutterDisabled)
        .animation(.easeOut(duration: 0.15)) { $0.opacity(isShutterDisabled ? 0.45 : 1) }
    }

    // MARK: Layout

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            if isVertical {
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        trailingActions
                    }
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)

                    shutter

                    VStack(spacing: 8) {
                        if showsCameraControl { CameraControl(store: store) }
                        leadingActions
                    }
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        leadingActions
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    shutter
                    HStack(spacing: 8) {
                        trailingActions
                        if showsCameraControl { CameraControl(store: store) }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 24)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .task(id: Wait(isPreparing: isSessionPreparing, picture: pictureWait)) {
            guard isSessionPreparing, !pictureWait.isAway else {
                showPreparingSpinner = false
                return
            }
            // A new start after a long wait keeps the spinner.
            guard !showPreparingSpinner else { return }
            #if DEBUG || targetEnvironment(simulator)
            // A launch staged for good stays at its first moment.
            if store.debugLaunchHold == .infinity { return }
            #endif
            // Longer than a normal launch or switch, which go straight from dim to ready.
            try? await Task.sleep(for: .seconds(1.25))
            if !Task.isCancelled { showPreparingSpinner = true }
        }
    }

    private var showsCameraControl: Bool {
        store.vfIsFilmMode && store.toolCapture == nil && !store.vfIsCapturing
            && (!store.setup.beside || store.captureCameras == .both)
    }

    private var isRoomScanOpen: Bool {
        store.roomPlan.stage == .scanning || store.roomPlan.stage == .processing
    }

    /// Library when idle. While something runs, the way out of it.
    @ViewBuilder
    private var leadingActions: some View {
        switch store.phase {
        case .countdown, .between, .scanning:
            GlassTextButton(title: "Cancel", id: "vf.cancel") { store.backend?.cancelPendingAction() }
        case .recording:
            if store.setupMode == .companion || store.setup.beside { markButton }
        case .capturingPhoto:
            if store.vfIsLightSessionOpen { lightCancelButton.disabled(true) }
        case .idle, .preparing, .saving, .processing:
            if store.vfIsNativeScanActive {
                GlassTextButton(title: "Cancel", id: isRoomScanOpen ? "roomplan.cancel" : "obj.cancel") {
                    if isRoomScanOpen {
                        store.backend?.roomPlanCancel()
                        // Room has no picture of its own between scans, so staying would leave a black screen.
                        if store.toolCapture == .roomScan { store.backend?.endToolCapture() }
                    } else {
                        store.backend?.objectCaptureCancel()
                    }
                }
            } else if store.vfIsLightSessionOpen {
                lightCancelButton.disabled(store.phase != .idle)
            } else if !store.vfIsAudioCaptureActive {
                LibraryThumbButton(
                    isKnown: store.vfKnowsLibrary,
                    thumbnail: store.latestThumbnail,
                    count: store.recordings.count,
                    autoSaveProgress: store.autoSaveProgress,
                    hasRecovery: !store.recoveries.isEmpty,
                    isSharing: store.offload.isRunning
                ) { router.openLibrary() }
            }
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        if store.vfIsLightSessionOpen {
            GlassTextButton(title: "Done", id: "vf.stitch") { store.backend?.finishHDRIStitch() }
                .disabled(store.phase != .idle || store.hdriProgress.isStitching)
        } else if store.mode == .scan, store.scanSubmode == .object,
                  store.objectCapture.stage == .capturing || store.objectCapture.stage == .passDone {
            GlassTextButton(title: "Done", id: "obj.finish") {
                store.backend?.objectCaptureFinish(reconstructOnDevice: true)
            }
        } else if store.phase == .scanning, store.mode == .scan, store.scanSubmode == .face {
            GlassTextButton(title: "Neutral", id: "vf.neutral_face") {
                WT.hapticLight()
                store.backend?.captureNeutralFace()
            }
            .accessibilityHint("Saves your neutral face as the reference pose")
        } else if store.phase == .scanning, store.vfIsFilmMode, store.setup.what == .both {
            GlassTextButton(title: "Skip", id: "vf.skip") { store.backend?.skipCurrentStep() }
        } else if store.phase == .recording, store.setup.elevator.on {
            GlassCircleButton(
                symbol: store.isRideActive ? "arrow.left.and.right" : "lightbulb.max",
                label: store.isRideActive ? "Open doors" : "Practical light",
                id: "vf.ride",
                action: onToggleRide
            )
        }
    }

    private var lightCancelButton: some View {
        GlassTextButton(title: "Cancel", id: "vf.cancel") { store.backend?.resetHDRISession() }
    }

    private var markButton: some View {
        Button {
            WT.hapticLight()
            store.backend?.addVFXMarker(label: "M\(store.liveMarkers.count + 1)")
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "flag.fill")
                Text(store.liveMarkers.isEmpty ? "Mark" : "\(store.liveMarkers.count)")
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityLabel("Mark this moment")
        .accessibilityValue(store.liveMarkers.isEmpty ? "" : "\(store.liveMarkers.count) marked")
        .accessibilityIdentifier("vf.mark")
    }
}
