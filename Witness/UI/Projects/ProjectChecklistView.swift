import SwiftUI

// MARK: - Shared pieces

/// Drawn, so every state keeps the same circle and the same line.
struct ProjectStateMark: View {
    let state: ProjectChecklistState

    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 20
    private let line = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)

    private var color: Color {
        switch state {
        case .todo, .skipped: WT.inkTertiary
        case .partial: WT.ink
        case .done: WT.ok
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(color, style: line)
            Group {
                switch state {
                case .todo: EmptyView()
                case .partial: LeftHalf().fill(color)
                case .done: Tick().stroke(color, style: line)
                case .skipped: Dash().stroke(color, style: line)
                }
            }
            .transition(.opacity)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private struct LeftHalf: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.addArc(
                center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2 - 0.75,
                startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false
            )
            path.closeSubpath()
            return path
        }
    }

    private struct Tick: Shape {
        func path(in rect: CGRect) -> Path {
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
            }
            var path = Path()
            path.move(to: point(0.30, 0.52))
            path.addLine(to: point(0.44, 0.66))
            path.addLine(to: point(0.70, 0.36))
            return path
        }
    }

    private struct Dash: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.32, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.68, y: rect.midY))
            return path
        }
    }
}

struct ProjectSectionTitle: View {
    let title: String
    var note: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if let note {
                Text(note)
                    .font(.subheadline)
            }
        }
        .foregroundStyle(Color.projectQuiet)
        .padding(.horizontal, 16)
    }
}

/// The small action used on Library rows: grey capsule, full-size target.
struct ProjectActionLabel: View {
    let title: String
    var isQuiet = false
    var minWidth: CGFloat = 0

    var body: some View {
        Text(title)
            .font(.subheadline.weight(isQuiet ? .medium : .semibold))
            .foregroundStyle(isQuiet ? WT.inkSecondary : WT.ink)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minWidth: minWidth)
            .background { if !isQuiet { Capsule().fill(.quaternary) } }
            .frame(minHeight: WT.hitMin)
            .contentShape(.rect)
    }
}

extension Color {
    /// Secondary words outside the cards. Still reads over the camera through the half-height sheet's glass.
    static let projectQuiet = Color.white.opacity(0.7)
}

extension View {
    func projectSurface() -> some View {
        background(WT.row, in: .rect(cornerRadius: WT.radiusXL, style: .continuous))
    }
}

// MARK: - Starting a capture

/// Everything a project screen can start. The project becomes the active one first, so the new recording joins it.
@MainActor
struct ProjectCapture {
    let store: WitnessStore
    let router: WitnessRouter
    /// nil when the next take starts a new project.
    let projectID: String?

    func start(_ kind: ProjectChecklistKind) {
        switch kind {
        case .footage:
            open { if store.toolCapture != nil { $0.endToolCapture() } }
        case .lighting: begin(.hdri)
        case .scan: begin(store.gear.supports(.lidar) ? .spaceScan : .roomScan)
        case .cleanPlate: begin(.cleanPlate)
        case .markers: open { $0.setPreviz(true) }
        case .lensCalibration:
            WT.hapticLight()
            activate()
            router.openSheet(.calibration)
        }
    }

    func start(_ extra: ProjectExtra) {
        switch extra {
        case .objectScan: begin(.objectScan)
        case .faceScan: begin(.faceScan)
        case .colorChart: begin(.chart)
        }
    }

    private func begin(_ tool: ToolCapture) {
        open { $0.beginToolCapture(tool) }
    }

    private func activate() {
        if let projectID, projectID != store.activeProjectID { store.backend?.setActiveProject(id: projectID) }
    }

    private func open(_ work: @escaping @MainActor (any WitnessBackend) -> Void) {
        WT.hapticLight()
        activate()
        router.dismissAll()
        guard let backend = store.backend else { return }
        Task {
            // Lets the camera come back from the Library first.
            await Task.yield()
            work(backend)
        }
    }
}

// MARK: - Checklist

struct ProjectChecklist: View {
    let store: WitnessStore
    let router: WitnessRouter
    let rows: [ProjectChecklistRow]
    /// nil when the next take starts a new project, so there is nothing to skip yet.
    let projectID: String?
    var onOpen: (ProjectChecklistKind) -> Void = { _ in }

    @State private var open: ProjectChecklistKind?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var capture: ProjectCapture {
        ProjectCapture(store: store, router: router, projectID: projectID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProjectSectionTitle(title: "For this shot", note: "Optional")
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        WitnessDivider(leading: 48)
                            .padding(.trailing, 16)
                    }
                    let scanLoading = row.kind == .scan && !store.didDiscoverGear
                    ProjectChecklistRowView(
                        row: row,
                        isOpen: open == row.kind,
                        canSkip: projectID != nil,
                        onToggle: { toggle(row.kind) },
                        onStart: { capture.start(row.kind) },
                        onSkip: { skip(row.kind, $0) }
                    )
                    .opacity(scanLoading ? 0.4 : 1)
                    .disabled(scanLoading)
                    .id(row.kind)
                }
            }
            .projectSurface()
        }
        #if DEBUG || targetEnvironment(simulator)
        .task {
            guard store.launch.tab?.contains("explain") == true else { return }
            try? await Task.sleep(for: .seconds(1))
            toggle(.lighting)
        }
        #endif
    }

    private func toggle(_ kind: ProjectChecklistKind) {
        WT.hapticSelect()
        let next = open == kind ? nil : kind
        withAnimation(reduceMotion ? nil : WT.spring) { open = next }
        if let next { onOpen(next) }
    }

    private func skip(_ kind: ProjectChecklistKind, _ skipped: Bool) {
        guard let projectID else { return }
        WT.hapticSelect()
        if skipped { withAnimation(reduceMotion ? nil : WT.spring) { open = nil } }
        Task { await store.backend?.setChecklistRow(kind, skipped: skipped, inProject: projectID) }
    }
}

private struct ProjectChecklistRowView: View {
    let row: ProjectChecklistRow
    let isOpen: Bool
    let canSkip: Bool
    let onToggle: () -> Void
    let onStart: () -> Void
    let onSkip: (Bool) -> Void

    @ScaledMetric(relativeTo: .subheadline) private var actionWidth: CGFloat = 76
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isSkipped: Bool { row.state == .skipped }
    private var isDone: Bool { row.state == .done }
    /// A row with nothing left to decide is one line until it is opened.
    private var showsPurpose: Bool { isOpen || !(isDone || isSkipped) }
    private var title: String { ProjectText.title(row.kind) }
    private var verb: String { ProjectText.verb(row.kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isOpen {
                fold
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        // Lower rows slide away from under the drawing instead of crossing it.
        .clipped()
    }

    private var header: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))

        return layout {
            Button(action: onToggle) { words }
                .buttonStyle(WitnessPressStyle(pressedScale: 1))
            action
        }
        .contextMenu { if canSkip, !isDone { skipButton } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ProjectText.state(row.state))
        .accessibilityHint(ProjectText.purpose(row))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isSkipped ? onSkip(false) : onStart() }
        .accessibilityActions {
            Button(isOpen ? "Hide explanation" : "Explain", action: onToggle)
            if canSkip, !isDone { skipButton }
        }
        .accessibilityIdentifier("project.row.\(row.id)")
    }

    private var words: some View {
        HStack(alignment: .top, spacing: 12) {
            ProjectStateMark(state: row.state)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isSkipped ? WT.inkSecondary : WT.ink)
                    Image(systemName: isOpen ? "questionmark.circle.fill" : "questionmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(isOpen ? WT.inkSecondary : WT.inkTertiary)
                }
                if showsPurpose {
                    Text(ProjectText.purpose(row))
                        .font(.footnote)
                        .foregroundStyle(WT.inkSecondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .contentShape(.rect)
    }

    @ViewBuilder
    private var action: some View {
        if isSkipped {
            Button { onSkip(false) } label: {
                ProjectActionLabel(title: "Undo", isQuiet: true, minWidth: actionWidth)
            }
            .buttonStyle(WitnessPressStyle())
        } else {
            // Another take is as likely as the first one. The rest are rarely needed twice.
            let isRepeat = isDone && row.kind != .footage
            Button(action: onStart) {
                ProjectActionLabel(title: isRepeat ? "Again" : verb, isQuiet: isRepeat, minWidth: actionWidth)
            }
            .buttonStyle(WitnessPressStyle())
        }
    }

    private var fold: some View {
        VStack(alignment: .leading, spacing: 0) {
            ExplainerCard(ProjectText.explainer(row.kind), showsCaption: false)
                .padding(.top, 2)
            if canSkip, !isDone, !isSkipped {
                Button { onSkip(true) } label: {
                    Text("Skip for This Project")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(.rect)
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Skip \(title)")
                .accessibilityIdentifier("project.row.\(row.id).skip")
            } else {
                Color.clear.frame(height: 14)
            }
        }
        .modifier(ReducedFadeIn(isOn: reduceMotion))
    }

    private var skipButton: some View {
        Button(isSkipped ? "Undo Skip" : "Skip", systemImage: isSkipped ? "arrow.uturn.backward" : "minus.circle") {
            onSkip(!isSkipped)
        }
    }
}

/// Under Reduce Motion the row opens at once and only its content fades in.
private struct ReducedFadeIn: ViewModifier {
    let isOn: Bool
    @State private var isShown = false

    func body(content: Content) -> some View {
        content
            .opacity(isOn && !isShown ? 0 : 1)
            .onAppear { withAnimation(WT.reducedFade) { isShown = true } }
    }
}

// MARK: - More

struct ProjectExtras: View {
    let store: WitnessStore
    let router: WitnessRouter
    let extras: [ProjectExtra]
    let projectID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ProjectSectionTitle(title: "More")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 0) { buttons }
            }
        }
    }

    private var buttons: some View {
        ForEach(extras, id: \.self) { extra in
            Button {
                ProjectCapture(store: store, router: router, projectID: projectID).start(extra)
            } label: {
                ProjectActionLabel(title: ProjectText.title(extra))
                    .fixedSize()
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityIdentifier("project.extra.\(extra.rawValue)")
        }
    }
}