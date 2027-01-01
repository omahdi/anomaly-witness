import SwiftUI
import UIKit
import simd

// MARK: - 1. Frame Guide, Safe Areas, Grid & Crosshair

struct FrameGuideOverlay: View {
    let frame: Setup.Screen.Frame
    let matteOpacity: Double
    let safeAreas: Bool
    let grid: Bool
    let crosshair: Bool

    var body: some View {
        let guideFrame = self.frame
        let hasContent = guideFrame != .none || safeAreas || grid || crosshair

        Group {
            if hasContent {
                Canvas { ctx, size in
                    guard size.width > 1, size.height > 1 else { return }
                    let fullRect = CGRect(origin: .zero, size: size)
                    let guideRect: CGRect
                    if guideFrame != .none, let ar = guideFrame.aspectRatio {
                        guideRect = ViewfinderGeometry.fittedRect(in: size, aspect: CGFloat(ar))
                    } else {
                        guideRect = fullRect
                    }
                    guard guideRect.width > 1, guideRect.height > 1 else { return }

                    // Outside aspect matte
                    if guideFrame != .none {
                        let matte = min(max(matteOpacity.isFinite ? matteOpacity : 0, 0), 1)
                        if matte > 0.001 {
                            var mattePath = Path()
                            mattePath.addRect(fullRect)
                            mattePath.addRect(guideRect)
                            ctx.fill(
                                mattePath,
                                with: .color(Color.black.opacity(matte)),
                                style: FillStyle(eoFill: true)
                            )
                        }
                    }

                    // Rule-of-thirds grid inside guideRect
                    if grid {
                        var gridPath = Path()
                        for i in 1...2 {
                            let f = CGFloat(i) / 3.0
                            let x = guideRect.minX + guideRect.width * f
                            let y = guideRect.minY + guideRect.height * f
                            gridPath.move(to: CGPoint(x: x, y: guideRect.minY))
                            gridPath.addLine(to: CGPoint(x: x, y: guideRect.maxY))
                            gridPath.move(to: CGPoint(x: guideRect.minX, y: y))
                            gridPath.addLine(to: CGPoint(x: guideRect.maxX, y: y))
                        }
                        ctx.stroke(gridPath, with: .color(Color.black.opacity(0.18)), lineWidth: 1.0)
                        ctx.stroke(gridPath, with: .color(WT.ink.opacity(0.38)), lineWidth: 0.5)
                    }

                    // 90% action-safe & 80% title-safe centered inside guideRect
                    if safeAreas {
                        let actionRect = guideRect.insetBy(
                            dx: guideRect.width * 0.05,
                            dy: guideRect.height * 0.05
                        )
                        let titleRect = guideRect.insetBy(
                            dx: guideRect.width * 0.10,
                            dy: guideRect.height * 0.10
                        )
                        if actionRect.width > 2, actionRect.height > 2 {
                            ctx.stroke(
                                Path(actionRect),
                                with: .color(WT.ink.opacity(0.42)),
                                style: StrokeStyle(lineWidth: 0.6, dash: [5, 4])
                            )
                        }
                        if titleRect.width > 2, titleRect.height > 2 {
                            ctx.stroke(
                                Path(titleRect),
                                with: .color(WT.ink.opacity(0.32)),
                                style: StrokeStyle(lineWidth: 0.6, dash: [2, 3])
                            )
                        }
                    }

                    // Precision center crosshair (14 pt arms, 4 pt center gap, 1.5 pt dot)
                    if crosshair {
                        let c = CGPoint(x: guideRect.midX, y: guideRect.midY)
                        let gap: CGFloat = 4
                        let outer: CGFloat = gap + 14
                        var cross = Path()
                        cross.move(to: CGPoint(x: c.x - outer, y: c.y))
                        cross.addLine(to: CGPoint(x: c.x - gap, y: c.y))
                        cross.move(to: CGPoint(x: c.x + gap, y: c.y))
                        cross.addLine(to: CGPoint(x: c.x + outer, y: c.y))
                        cross.move(to: CGPoint(x: c.x, y: c.y - outer))
                        cross.addLine(to: CGPoint(x: c.x, y: c.y - gap))
                        cross.move(to: CGPoint(x: c.x, y: c.y + gap))
                        cross.addLine(to: CGPoint(x: c.x, y: c.y + outer))

                        OverlayDraw.strokeOutlined(
                            &ctx,
                            cross,
                            color: WT.ink.opacity(0.72),
                            width: 0.75,
                            outlineOpacity: 0.30,
                            cap: .butt
                        )

                        let dotRect = CGRect(x: c.x - 0.75, y: c.y - 0.75, width: 1.5, height: 1.5)
                        ctx.fill(
                            Path(ellipseIn: dotRect.insetBy(dx: -0.5, dy: -0.5)),
                            with: .color(Color.black.opacity(0.32))
                        )
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(WT.ink.opacity(0.72)))
                    }

                    // Aspect guide border & subtle top-left label
                    if guideFrame != .none {
                        let strokeRect = guideRect.insetBy(dx: 0.375, dy: 0.375)
                        if strokeRect.width > 1, strokeRect.height > 1 {
                            let border = Path(strokeRect)
                            ctx.stroke(border, with: .color(Color.black.opacity(0.24)), lineWidth: 1.35)
                            ctx.stroke(border, with: .color(WT.ink.opacity(0.68)), lineWidth: 0.75)
                        }

                        if guideRect.width > 56, guideRect.height > 28 {
                            OverlayDraw.drawBadge(
                                &ctx,
                                text: guideFrame.rawValue,
                                font: WT.label(9.5, weight: .medium),
                                color: WT.ink.opacity(0.75),
                                at: CGPoint(x: guideRect.minX + 6, y: guideRect.minY + 6),
                                anchor: .topLeading,
                                background: Color.black.opacity(0.34),
                                padX: 4,
                                padY: 1.5,
                                cornerRadius: 3
                            )
                        }
                    }
                }
            } else {
                Color.clear
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 2. Precision Cinema Horizon Level

struct HorizonLevelOverlay: View {
    let meterHub: MeterHub
    let fallbackPitch: Double
    let fallbackRoll: Double
    var isPaused: Bool = false
    var suppressHaptics: Bool = false
    var interfaceOrientation: UIInterfaceOrientation = .unknown

    @State private var wasLevel: Bool = false
    @State private var lastHapticAt: CFTimeInterval = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { _ in
            let sample = meterHub.latestMotion()
            let resolvedOrientation = interfaceOrientation == .unknown
                ? (WT.activeWindowScene?.effectiveGeometry.interfaceOrientation ?? .portrait)
                : interfaceOrientation
            let angles = Self.resolveAngles(
                sample: sample,
                orientation: resolvedOrientation,
                fallbackRoll: fallbackRoll,
                fallbackPitch: fallbackPitch
            )
            let rollDeg = angles.roll
            let pitchDeg = angles.pitch
            let isLevel = abs(rollDeg) <= 0.5
            let isPitchLevel = abs(pitchDeg) <= 0.5
            let readout = formattedReadout(roll: rollDeg, pitch: pitchDeg)

            ZStack {
                Canvas { ctx, size in
                    let cx = size.width * 0.5
                    let cy = size.height * 0.5
                    let displayRoll = isLevel ? 0.0 : rollDeg
                    let pitchOffset = isPitchLevel ? 0.0 : CGFloat(min(max(pitchDeg, -28.0), 28.0))

                    let wingColor = isLevel ? WT.warn : WT.ink.opacity(0.74)
                    let barColor = isLevel ? WT.warn : WT.ink.opacity(0.90)
                    let pitchColor = isPitchLevel ? WT.warn.opacity(isLevel ? 1.0 : 0.85) : WT.ink.opacity(0.72)

                    // Fixed outer left/right wing ticks (22 pt wide, 1.25 pt stroke)
                    let wingInner: CGFloat = 62
                    let wingOuter: CGFloat = 84
                    var wings = Path()
                    wings.move(to: CGPoint(x: cx - wingOuter, y: cy))
                    wings.addLine(to: CGPoint(x: cx - wingInner, y: cy))
                    wings.move(to: CGPoint(x: cx + wingInner, y: cy))
                    wings.addLine(to: CGPoint(x: cx + wingOuter, y: cy))
                    OverlayDraw.strokeOutlined(&ctx, wings, color: wingColor, width: 1.25, outlineOpacity: 0.45)

                    // Subtle vertical pitch rails & sliding ticks (clamped ±28 pt, clear of readout pill)
                    let railX: CGFloat = 92
                    var rails = Path()
                    rails.move(to: CGPoint(x: cx - railX, y: cy - 28))
                    rails.addLine(to: CGPoint(x: cx - railX, y: cy + 28))
                    rails.move(to: CGPoint(x: cx + railX, y: cy - 28))
                    rails.addLine(to: CGPoint(x: cx + railX, y: cy + 28))
                    ctx.stroke(rails, with: .color(Color.black.opacity(0.28)), lineWidth: 1.4)
                    ctx.stroke(rails, with: .color(WT.ink.opacity(0.22)), lineWidth: 0.6)

                    var pitchTicks = Path()
                    let py = cy + pitchOffset
                    pitchTicks.move(to: CGPoint(x: cx - railX - 3.5, y: py))
                    pitchTicks.addLine(to: CGPoint(x: cx - railX + 3.5, y: py))
                    pitchTicks.move(to: CGPoint(x: cx + railX - 3.5, y: py))
                    pitchTicks.addLine(to: CGPoint(x: cx + railX + 3.5, y: py))
                    OverlayDraw.strokeOutlined(&ctx, pitchTicks, color: pitchColor, width: 1.25, outlineOpacity: 0.45)

                    // Rotating inner horizon bar (112 pt span with small center gap)
                    ctx.drawLayer { layer in
                        layer.translateBy(x: cx, y: cy)
                        layer.rotate(by: .degrees(-displayRoll))

                        let halfSpan: CGFloat = 56
                        let halfGap: CGFloat = 6
                        var bar = Path()
                        bar.move(to: CGPoint(x: -halfSpan, y: 0))
                        bar.addLine(to: CGPoint(x: -halfGap, y: 0))
                        bar.move(to: CGPoint(x: halfGap, y: 0))
                        bar.addLine(to: CGPoint(x: halfSpan, y: 0))
                        OverlayDraw.strokeOutlined(
                            &layer,
                            bar,
                            color: barColor,
                            width: isLevel ? 1.6 : 1.25,
                            outlineOpacity: 0.46
                        )
                    }
                }
                .frame(width: 216, height: 128)

                if !isLevel {
                    Text("\(abs(rollDeg).formatted(.number.precision(.fractionLength(0))))°")
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.42), in: .capsule)
                        .offset(y: 24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                wasLevel = isLevel
            }
            .onChange(of: isLevel) { oldValue, newValue in
                if !oldValue && newValue && !wasLevel && !suppressHaptics && !isPaused {
                    let now = CACurrentMediaTime()
                    if now - lastHapticAt > 0.35 {
                        lastHapticAt = now
                        WT.hapticLight()
                    }
                }
                wasLevel = newValue
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Horizon level")
            .accessibilityValue(isLevel ? "Level, \(readout)" : readout)
            .accessibilityIdentifier("vf.horizon_level")
        }
        .allowsHitTesting(false)
    }

    /// Computes screen-relative horizon roll and camera tilt pitch from CoreMotion device-space gravity.
    private static func resolveAngles(
        sample: MeterHub.MotionSample,
        orientation: UIInterfaceOrientation,
        fallbackRoll: Double,
        fallbackPitch: Double
    ) -> (roll: Double, pitch: Double) {
        let g = sample.gravity
        let magSq = g.x * g.x + g.y * g.y + g.z * g.z
        guard sample.tHost != 0,
              g.x.isFinite, g.y.isFinite, g.z.isFinite,
              magSq > 1e-6 else {
            return (
                roll: fallbackRoll.isFinite ? fallbackRoll : 0,
                pitch: fallbackPitch.isFinite ? fallbackPitch : 0
            )
        }

        let gRight: Double
        let gDown: Double
        switch orientation {
        case .landscapeRight:
            // Dynamic Island on left (+Y left, -Y right, -X down).
            gRight = -g.y
            gDown = -g.x
        case .landscapeLeft:
            // Dynamic Island on right (+Y right, +X down).
            gRight = g.y
            gDown = g.x
        case .portraitUpsideDown:
            gRight = -g.x
            gDown = g.y
        default:
            gRight = g.x
            gDown = -g.y
        }

        let horiz = hypot(gRight, gDown)
        let radToDeg = 180.0 / Double.pi
        let roll = horiz >= 0.05 ? atan2(gRight, gDown) * radToDeg : 0
        // +Z points out of the screen; tilting the rear camera (-Z) upward gives g.z > 0.
        let pitch = atan2(g.z, horiz) * radToDeg
        return (
            roll: roll.isFinite ? roll : 0,
            pitch: pitch.isFinite ? pitch : 0
        )
    }

    private func formattedReadout(roll: Double, pitch: Double) -> String {
        let r = abs(roll) < 0.05 ? 0.0 : roll
        let p = abs(pitch) < 0.05 ? 0.0 : pitch
        return String(format: "%.1f degrees roll, %.1f degrees tilt", r, p)
    }
}

// MARK: - 3. Tap-to-Focus, AE/AF Lock & Vertical EV Bias Overlay

struct FocusReticleOverlay: View {
    let normalizedPoint: CGPoint?
    let isLocked: Bool
    let lockLabel: (text: String, accessibilityLabel: String)
    let evBias: Double
    let onTap: (CGPoint) -> Void
    let onLongPress: (CGPoint) -> Void
    let onEVChange: (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reticleScale: CGFloat = 1.0
    @State private var reticleOpacity: Double = 1.0
    @State private var isDimmed: Bool = false
    @State private var pulseToken: Int = 0
    @State private var lastTriggeredPoint: CGPoint? = nil
    @GestureState private var isDraggingEV: Bool = false
    @State private var dragStartEV: Double? = nil
    @State private var lastStepEV: Double = 0

    private struct DimKey: Equatable {
        let active: Bool
        let locked: Bool
        let dragging: Bool
        let token: Int
    }

    private let reticleSize: CGFloat = 68
    private let sliderWidth: CGFloat = 44
    private let sliderHeight: CGFloat = 104
    private let sliderTrackPadding: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let layout = normalizedPoint.flatMap { computeLayout(for: $0, in: size) }
            let effectiveOpacity = (isDimmed && !isLocked && !isDraggingEV ? 0.45 : 1.0) * reticleOpacity

            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .overlay {
                        FocusGestureSurface(
                            excludedRect: layout?.sliderRect,
                            isEnabled: !isDraggingEV || normalizedPoint == nil,
                            onTap: { np in
                                WT.hapticLight()
                                lastTriggeredPoint = np
                                triggerSettle()
                                onTap(np)
                            },
                            onLongPress: { np in
                                WT.hapticMedium()
                                lastTriggeredPoint = np
                                triggerSettle()
                                onLongPress(np)
                            }
                        )
                    }

                if let layout {
                    reticleBox
                        .scaleEffect(reticleScale)
                        .opacity(effectiveOpacity)
                        .position(layout.center)
                        .allowsHitTesting(false)

                    if isLocked {
                        lockBadge
                            .opacity(reticleOpacity)
                            .position(layout.badgeCenter)
                            .allowsHitTesting(false)
                    }

                    evSlider(readoutBelow: layout.evReadoutBelow)
                        .opacity(isDraggingEV ? 1.0 : effectiveOpacity)
                        .position(layout.sliderCenter)
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.focus_overlay")
        .onChange(of: isDraggingEV) { _, dragging in
            if !dragging {
                dragStartEV = nil
                pulseToken &+= 1
            }
        }
        .onChange(of: normalizedPoint) { _, newValue in
            guard let newValue else {
                lastTriggeredPoint = nil
                dragStartEV = nil
                isDimmed = false
                return
            }
            if let last = lastTriggeredPoint,
               hypot(last.x - newValue.x, last.y - newValue.y) < 0.0005 {
                return
            }
            lastTriggeredPoint = newValue
            triggerSettle()
        }
        .onChange(of: isLocked) { oldValue, newValue in
            if !oldValue && newValue {
                triggerSettle()
            } else if oldValue && !newValue {
                pulseToken &+= 1
            }
        }
        .task(id: DimKey(active: normalizedPoint != nil, locked: isLocked, dragging: isDraggingEV, token: pulseToken)) {
            guard normalizedPoint != nil, !isLocked, !isDraggingEV else {
                if isDimmed {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        isDimmed = false
                    }
                }
                return
            }
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !isLocked, !isDraggingEV else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                isDimmed = true
            }
        }
    }

    private struct ReticleLayout {
        let center: CGPoint
        let badgeCenter: CGPoint
        let sliderCenter: CGPoint
        let sliderRect: CGRect
        let evReadoutBelow: Bool
    }

    private func computeLayout(for np: CGPoint, in size: CGSize) -> ReticleLayout? {
        guard size.width > 1, size.height > 1 else { return nil }
        let half = reticleSize * 0.5
        let rawX = min(max(np.x.isFinite ? np.x : 0.5, 0), 1) * size.width
        let rawY = min(max(np.y.isFinite ? np.y : 0.5, 0), 1) * size.height

        let cx = size.width > reticleSize + 4
            ? min(max(rawX, half + 2), size.width - half - 2)
            : size.width * 0.5
        let cy = size.height > reticleSize + 4
            ? min(max(rawY, half + 2), size.height - half - 2)
            : size.height * 0.5

        let badgeBelow = (cy - half - 24) < 6
        let badgeY = badgeBelow ? (cy + half + 14) : (cy - half - 14)
        let badgeX = size.width > 92 ? min(max(cx, 46), size.width - 46) : size.width * 0.5

        let sliderOnLeft = cx > size.width - 78
        let rawSliderX = sliderOnLeft ? (cx - half - 22) : (cx + half + 22)
        let sliderX = size.width > sliderWidth
            ? min(max(rawSliderX, sliderWidth * 0.5), size.width - sliderWidth * 0.5)
            : size.width * 0.5
        let sliderY = size.height > sliderHeight + 8
            ? min(max(cy, sliderHeight * 0.5 + 4), size.height - sliderHeight * 0.5 - 4)
            : size.height * 0.5
        let sliderRect = CGRect(
            x: sliderX - sliderWidth * 0.5,
            y: sliderY - sliderHeight * 0.5,
            width: sliderWidth,
            height: sliderHeight
        )

        return ReticleLayout(
            center: CGPoint(x: cx, y: cy),
            badgeCenter: CGPoint(x: badgeX, y: badgeY),
            sliderCenter: CGPoint(x: sliderX, y: sliderY),
            sliderRect: sliderRect,
            evReadoutBelow: sliderRect.minY < 20
        )
    }

    private var reticleBox: some View {
        Canvas { ctx, size in
            let rect = CGRect(
                x: (size.width - reticleSize) * 0.5,
                y: (size.height - reticleSize) * 0.5,
                width: reticleSize,
                height: reticleSize
            )

            // Whisper-thin perimeter connecting the corner brackets
            ctx.stroke(Path(rect), with: .color(WT.warn.opacity(isLocked ? 0.38 : 0.24)), lineWidth: 0.6)

            // Corner brackets
            let corners = OverlayDraw.cornerBrackets(in: rect, arm: 16)
            OverlayDraw.strokeOutlined(
                &ctx,
                corners,
                color: WT.warn,
                width: isLocked ? 1.75 : 1.4,
                outlineOpacity: 0.38,
                cap: .square,
                join: .miter
            )

            // 4-side inward ticks
            let tick: CGFloat = 5
            var ticks = Path()
            ticks.move(to: CGPoint(x: rect.midX, y: rect.minY))
            ticks.addLine(to: CGPoint(x: rect.midX, y: rect.minY + tick))
            ticks.move(to: CGPoint(x: rect.midX, y: rect.maxY))
            ticks.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - tick))
            ticks.move(to: CGPoint(x: rect.minX, y: rect.midY))
            ticks.addLine(to: CGPoint(x: rect.minX + tick, y: rect.midY))
            ticks.move(to: CGPoint(x: rect.maxX, y: rect.midY))
            ticks.addLine(to: CGPoint(x: rect.maxX - tick, y: rect.midY))
            OverlayDraw.strokeOutlined(
                &ctx,
                ticks,
                color: WT.warn,
                width: 1.2,
                outlineOpacity: 0.35,
                cap: .butt
            )
        }
        .frame(width: reticleSize + 6, height: reticleSize + 6)
    }

    private var lockBadge: some View {
        HStack(spacing: 3.5) {
            Image(systemName: "lock.fill")
                .font(.system(size: 8, weight: .bold))
            Text(lockLabel.text)
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(WT.warn)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.68), in: Capsule())
        .accessibilityLabel(lockLabel.accessibilityLabel)
        .accessibilityIdentifier("vf.aeaf_lock_badge")
    }

    private func evSlider(readoutBelow: Bool) -> some View {
        let clampedProp = min(max(evBias.isFinite ? evBias : 0, -2.0), 2.0)
        let displayedEV = (isDraggingEV && dragStartEV != nil) ? lastStepEV : clampedProp
        let trackHeight = sliderHeight - sliderTrackPadding * 2
        let t = (displayedEV + 2.0) / 4.0
        let thumbY = sliderTrackPadding + (1.0 - CGFloat(t)) * trackHeight
        let showReadout = isDraggingEV || abs(displayedEV) >= 0.05
        let railOpacity: Double = showReadout ? 0.92 : 0.55
        let cleanEV = abs(displayedEV) < 0.05 ? 0.0 : displayedEV
        let readoutText = cleanEV == 0 ? "0.0" : String(format: "%+.1f", cleanEV)

        return ZStack {
            Canvas { ctx, size in
                let x = size.width * 0.5
                let topY = sliderTrackPadding
                let bottomY = size.height - sliderTrackPadding
                let midY = size.height * 0.5
                let thumbGap: CGFloat = 11

                var rail = Path()
                if thumbY - thumbGap > topY + 1 {
                    rail.move(to: CGPoint(x: x, y: topY))
                    rail.addLine(to: CGPoint(x: x, y: thumbY - thumbGap))
                }
                if thumbY + thumbGap < bottomY - 1 {
                    rail.move(to: CGPoint(x: x, y: thumbY + thumbGap))
                    rail.addLine(to: CGPoint(x: x, y: bottomY))
                }
                if !rail.isEmpty {
                    OverlayDraw.strokeOutlined(
                        &ctx,
                        rail,
                        color: WT.warn.opacity(railOpacity),
                        width: 1.25,
                        outlineOpacity: 0.36
                    )
                }

                // Subtle 0 EV detent tick when uncovered
                if abs(thumbY - midY) > thumbGap {
                    var zeroTick = Path()
                    zeroTick.move(to: CGPoint(x: x - 2.5, y: midY))
                    zeroTick.addLine(to: CGPoint(x: x + 2.5, y: midY))
                    OverlayDraw.strokeOutlined(
                        &ctx,
                        zeroTick,
                        color: WT.warn.opacity(railOpacity * 0.85),
                        width: 1.0,
                        outlineOpacity: 0.35
                    )
                }
            }

            ZStack {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.45))
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WT.warn)
            }
            .position(x: sliderWidth * 0.5, y: thumbY)
        }
        .frame(width: sliderWidth, height: sliderHeight)
        .contentShape(Rectangle())
        .overlay(alignment: readoutBelow ? .bottom : .top) {
            if showReadout {
                Text(readoutText)
                    .font(WT.label(10, weight: .semibold))
                    .foregroundStyle(WT.warn)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.black.opacity(0.60), in: Capsule())
                    .fixedSize()
                    .offset(y: readoutBelow ? 16 : -16)
                    .allowsHitTesting(false)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .local)
                .updating($isDraggingEV) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    if dragStartEV == nil {
                        isDimmed = false
                        let start = min(max(evBias.isFinite ? evBias : 0, -2.0), 2.0)
                        dragStartEV = start
                        lastStepEV = (start * 10.0).rounded() / 10.0
                    }
                    let start = dragStartEV ?? 0
                    let delta = Double(-value.translation.height / trackHeight) * 4.0
                    let raw = min(max(start + delta, -2.0), 2.0)
                    let stepped = (raw * 10.0).rounded() / 10.0
                    let normalized = abs(stepped) < 0.001 ? 0.0 : stepped
                    if normalized != lastStepEV {
                        lastStepEV = normalized
                        if normalized == 0 {
                            WT.hapticSelect()
                        }
                        onEVChange(normalized)
                    }
                }
                .onEnded { _ in
                    dragStartEV = nil
                    pulseToken &+= 1
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Exposure bias")
        .accessibilityValue("\(readoutText) EV")
        .accessibilityIdentifier("vf.ev_slider")
        .accessibilityAdjustableAction { direction in
            let current = min(max(evBias.isFinite ? evBias : 0, -2.0), 2.0)
            let delta = direction == .increment ? 0.1 : -0.1
            let next = (min(max(current + delta, -2.0), 2.0) * 10.0).rounded() / 10.0
            let normalized = abs(next) < 0.001 ? 0.0 : next
            pulseToken &+= 1
            isDimmed = false
            onEVChange(normalized)
        }
    }

    private func triggerSettle() {
        isDimmed = false
        pulseToken &+= 1
        if reduceMotion {
            reticleScale = 1.0
            reticleOpacity = 0.35
            withAnimation(WT.reducedFade) {
                reticleOpacity = 1.0
            }
        } else {
            reticleScale = 1.22
            reticleOpacity = 0.85
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                reticleScale = 1.0
                reticleOpacity = 1.0
            }
        }
    }
}

private struct FocusGestureSurface: UIViewRepresentable {
    var excludedRect: CGRect?
    var isEnabled: Bool
    var onTap: @MainActor (CGPoint) -> Void
    var onLongPress: @MainActor (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            excludedRect: excludedRect,
            isEnabled: isEnabled,
            onTap: onTap,
            onLongPress: onLongPress
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Viewfinder focus area"
        view.accessibilityHint = "Tap to focus, or press and hold to lock exposure and focus"

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.5
        longPress.numberOfTouchesRequired = 1
        longPress.allowableMovement = 12
        longPress.cancelsTouchesInView = false
        longPress.delaysTouchesBegan = false
        longPress.delaysTouchesEnded = false
        longPress.delegate = context.coordinator

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.numberOfTapsRequired = 1
        tap.numberOfTouchesRequired = 1
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.require(toFail: longPress)
        tap.delegate = context.coordinator

        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.excludedRect = excludedRect
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var excludedRect: CGRect?
        var isEnabled: Bool
        var onTap: @MainActor (CGPoint) -> Void
        var onLongPress: @MainActor (CGPoint) -> Void

        init(
            excludedRect: CGRect?,
            isEnabled: Bool,
            onTap: @escaping @MainActor (CGPoint) -> Void,
            onLongPress: @escaping @MainActor (CGPoint) -> Void
        ) {
            self.excludedRect = excludedRect
            self.isEnabled = isEnabled
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard isEnabled, recognizer.state == .ended, let np = normalizedLocation(of: recognizer) else {
                return
            }
            onTap(np)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard isEnabled, recognizer.state == .began, let np = normalizedLocation(of: recognizer) else {
                return
            }
            onLongPress(np)
        }

        private func normalizedLocation(of recognizer: UIGestureRecognizer) -> CGPoint? {
            guard let view = recognizer.view, view.bounds.width > 1, view.bounds.height > 1 else {
                return nil
            }
            let loc = recognizer.location(in: view)
            guard view.bounds.contains(loc) else { return nil }
            if let excludedRect, excludedRect.contains(loc) { return nil }
            return CGPoint(
                x: min(max(loc.x / view.bounds.width, 0), 1),
                y: min(max(loc.y / view.bounds.height, 0), 1)
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, let view = gestureRecognizer.view else { return false }
            if let excludedRect, excludedRect.contains(touch.location(in: view)) {
                return false
            }
            return true
        }
    }
}

// MARK: - 4. Scan Coverage Ring & Face Guide

/// Eight directions around the person, plus ceiling (top dot) and floor (bottom dot).
struct ScanCoverageRing: View {
    let progress: ScanProgress

    var body: some View {
        let bins = progress.azimuthBins
        let lookedUp = progress.lookedUp
        let lookedDown = progress.lookedDown

        Canvas { ctx, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let radius = min(size.width, size.height) * 0.5 - 3
            let empty = Color.white.opacity(0.24)

            for k in 0..<8 {
                let covered = k < bins.count && bins[k]
                let middle = -90.0 + Double(k) * 45.0
                var arc = Path()
                arc.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(middle - 18),
                    endAngle: .degrees(middle + 18),
                    clockwise: false
                )
                ctx.stroke(
                    arc,
                    with: .color(covered ? WT.ok : empty),
                    style: StrokeStyle(lineWidth: 4.5, lineCap: .butt)
                )
            }

            for (isCovered, y) in [(lookedUp, -6.5), (lookedDown, 6.5)] {
                let dot = CGRect(x: center.x - 3, y: center.y + y - 3, width: 6, height: 6)
                ctx.fill(Path(ellipseIn: dot), with: .color(isCovered ? WT.ok : empty))
            }
        }
    }
}

/// Oval that turns solid green once a face is found.
struct FaceGuideOverlay: View {
    let seesFace: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let height = min(max(80, geo.size.height) * 0.72, 320, max(60, geo.size.width) * 0.84)
            let style = StrokeStyle(lineWidth: 2, dash: seesFace ? [] : [7, 6])
            ZStack {
                Ellipse()
                    .stroke(Color.black.opacity(0.3), style: StrokeStyle(lineWidth: 4, dash: style.dash))
                Ellipse()
                    .stroke(seesFace ? WT.ok : Color.white.opacity(0.8), style: style)
            }
            .frame(width: height * 0.74, height: height)
            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: seesFace)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(seesFace ? "Face found" : "No face found")
        .accessibilityIdentifier("vf.scan_overlay")
    }
}

// MARK: - 5. Guided 360° Light Capture

struct HDRIGuideOverlay: View {
    let progress: HDRIProgress
    var insets = EdgeInsets()

    private struct ProjectedSector {
        let sector: HDRISector
        let angleDeg: Double
        let dirX: Double
        let dirY: Double
        let forward: Double
        let dist: CGFloat
        let point: CGPoint
        let isVisible: Bool
    }

    var body: some View {
        sphericalReticleCanvas
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: progress.alignedToTarget) { oldValue, newValue in
                if !oldValue && newValue {
                    WT.hapticLight()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                progress.coverageFraction >= 1
                    ? "Ready to finish"
                    : (progress.alignedToTarget ? "On target" : "Move to find the next target")
            )
            .accessibilityIdentifier("vf.hdri_overlay")
    }

    private var sphericalReticleCanvas: some View {
        let sectors = progress.sectors
        let curAz = progress.currentAzimuthDeg.isFinite ? progress.currentAzimuthDeg : 0
        let curEl = progress.currentElevationDeg.isFinite ? progress.currentElevationDeg : 0
        let nearestID = progress.nearestSectorID
        let aligned = progress.alignedToTarget

        return Canvas { ctx, size in
            guard size.width > 1, size.height > 1 else { return }
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let halfFOV: Double = 38.0
            let fovRadius = min(size.width, size.height) * 0.44
            let visibleBounds = CGRect(
                x: insets.leading,
                y: insets.top,
                width: max(0, size.width - insets.leading - insets.trailing),
                height: max(0, size.height - insets.top - insets.bottom)
            )

            let cElRad = curEl * .pi / 180.0
            let cosCEl = cos(cElRad)
            let sinCEl = sin(cElRad)

            let projected: [ProjectedSector] = sectors.map { sector in
                let dAzRad = OverlayDraw.wrapDegrees(sector.azimuthDeg - curAz) * .pi / 180.0
                let elRad = sector.elevationDeg * .pi / 180.0
                let cosEl = cos(elRad)
                let sinEl = sin(elRad)

                let x1 = cosEl * sin(dAzRad)
                let y1 = sinEl
                let z1 = cosEl * cos(dAzRad)

                let rx = x1
                let ry = y1 * cosCEl - z1 * sinCEl
                let rz = y1 * sinCEl + z1 * cosCEl

                let len = hypot(rx, ry)
                let angleDeg = atan2(len, rz) * 180.0 / .pi
                let dirX = len > 1e-5 ? rx / len : 1.0
                let dirY = len > 1e-5 ? -ry / len : 0.0
                let dist = CGFloat(angleDeg / halfFOV) * fovRadius
                let pt = CGPoint(
                    x: center.x + CGFloat(dirX) * dist,
                    y: center.y + CGFloat(dirY) * dist
                )
                let visible = rz > 0.05 && visibleBounds.contains(pt)
                return ProjectedSector(
                    sector: sector,
                    angleDeg: angleDeg,
                    dirX: dirX,
                    dirY: dirY,
                    forward: rz,
                    dist: dist,
                    point: pt,
                    isVisible: visible
                )
            }

            let nearestTarget = projected.first { $0.sector.id == nearestID && !$0.sector.captured }
                ?? projected.filter { !$0.sector.captured }.min { $0.angleDeg < $1.angleDeg }

            // Non-nearest visible sectors
            for item in projected where item.isVisible && item.sector.id != nearestTarget?.sector.id {
                let p = item.point
                if item.sector.captured {
                    let r: CGFloat = 6
                    let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect.insetBy(dx: -1, dy: -1)), with: .color(Color.black.opacity(0.45)))
                    ctx.fill(Path(ellipseIn: rect), with: .color(WT.ok))

                    var check = Path()
                    check.move(to: CGPoint(x: p.x - 2.8, y: p.y + 0.1))
                    check.addLine(to: CGPoint(x: p.x - 0.8, y: p.y + 2.1))
                    check.addLine(to: CGPoint(x: p.x + 3.0, y: p.y - 1.9))
                    ctx.stroke(
                        check,
                        with: .color(WT.base),
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
                    )
                } else {
                    let r: CGFloat = 7
                    let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                    OverlayDraw.strokeOutlined(
                        &ctx,
                        Path(ellipseIn: rect),
                        color: WT.ink.opacity(0.80),
                        width: 1.4,
                        outlineOpacity: 0.38
                    )
                    let dot = CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)
                    ctx.fill(Path(ellipseIn: dot), with: .color(WT.ink.opacity(0.55)))
                }
            }

            // Nearest uncaptured target dot
            if let target = nearestTarget, target.isVisible {
                let p = target.point
                let targetColor = aligned ? WT.ok : WT.ink
                let outerR: CGFloat = 12
                let outerRect = CGRect(x: p.x - outerR, y: p.y - outerR, width: outerR * 2, height: outerR * 2)
                ctx.fill(Path(ellipseIn: outerRect), with: .color(targetColor.opacity(0.20)))
                OverlayDraw.strokeOutlined(
                    &ctx,
                    Path(ellipseIn: outerRect),
                    color: targetColor,
                    width: 1.75,
                    outlineOpacity: 0.42
                )
                let innerR: CGFloat = 5
                let innerRect = CGRect(x: p.x - innerR, y: p.y - innerR, width: innerR * 2, height: innerR * 2)
                ctx.fill(Path(ellipseIn: innerRect.insetBy(dx: -0.75, dy: -0.75)), with: .color(Color.black.opacity(0.35)))
                ctx.fill(Path(ellipseIn: innerRect), with: .color(targetColor))
            }

            // Center alignment ring (46 pt diameter)
            let ringR: CGFloat = 23
            let ringRect = CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2)
            let ringColor = aligned ? WT.ok : WT.ink.opacity(0.70)
            OverlayDraw.strokeOutlined(
                &ctx,
                Path(ellipseIn: ringRect),
                color: ringColor,
                width: aligned ? 2.0 : 1.4,
                outlineOpacity: 0.42
            )

            // Subtle cardinal ticks on the alignment ring
            var ticks = Path()
            let tIn = ringR
            let tOut = ringR + 3.5
            ticks.move(to: CGPoint(x: center.x, y: center.y - tIn))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y - tOut))
            ticks.move(to: CGPoint(x: center.x, y: center.y + tIn))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y + tOut))
            ticks.move(to: CGPoint(x: center.x - tIn, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x - tOut, y: center.y))
            ticks.move(to: CGPoint(x: center.x + tIn, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x + tOut, y: center.y))
            OverlayDraw.strokeOutlined(&ctx, ticks, color: ringColor, width: 1.2, outlineOpacity: 0.35)

            // Directional chevron on a 64 pt orbit pointing toward nearest uncaptured sector
            if let target = nearestTarget, !aligned, (target.dist > 78 || !target.isVisible) {
                let orbitR: CGFloat = 64
                let theta = atan2(target.dirY, target.dirX)
                let tipX = center.x + CGFloat(cos(theta)) * orbitR
                let tipY = center.y + CGFloat(sin(theta)) * orbitR

                ctx.drawLayer { layer in
                    layer.translateBy(x: tipX, y: tipY)
                    layer.rotate(by: .radians(theta))
                    var chevron = Path()
                    chevron.move(to: CGPoint(x: -5, y: -6))
                    chevron.addLine(to: CGPoint(x: 2, y: 0))
                    chevron.addLine(to: CGPoint(x: -5, y: 6))
                    OverlayDraw.strokeOutlined(
                        &layer,
                        chevron,
                        color: WT.ink.opacity(0.92),
                        width: 2.0,
                        outlineOpacity: 0.48
                    )
                }
            }
        }
    }
}

// MARK: - 6. Chart / Ball & Clean Plate Guide Overlay

struct ChartGuideOverlay: View {
    let isCleanPlate: Bool

    var body: some View {
        Group {
            if isCleanPlate { cleanPlateCanvas } else { chartCanvas }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var cleanPlateCanvas: some View {
        Canvas { ctx, size in
            guard size.width > 60, size.height > 80 else { return }
            let inset = min(max(min(size.width, size.height) * 0.08, 20), 40)
            let rect = CGRect(
                x: inset,
                y: inset,
                width: max(20, size.width - inset * 2),
                height: max(20, size.height - inset * 2)
            )
            let arm = min(24, min(rect.width, rect.height) * 0.22)
            let brackets = OverlayDraw.cornerBrackets(in: rect, arm: arm)
            OverlayDraw.strokeOutlined(
                &ctx,
                brackets,
                color: WT.ink.opacity(0.68),
                width: 1.25,
                outlineOpacity: 0.34,
                cap: .square,
                join: .miter
            )

            // Subtle center registration cross
            let c = CGPoint(x: rect.midX, y: rect.midY)
            var cross = Path()
            cross.move(to: CGPoint(x: c.x - 10, y: c.y))
            cross.addLine(to: CGPoint(x: c.x - 3, y: c.y))
            cross.move(to: CGPoint(x: c.x + 3, y: c.y))
            cross.addLine(to: CGPoint(x: c.x + 10, y: c.y))
            cross.move(to: CGPoint(x: c.x, y: c.y - 10))
            cross.addLine(to: CGPoint(x: c.x, y: c.y - 3))
            cross.move(to: CGPoint(x: c.x, y: c.y + 3))
            cross.addLine(to: CGPoint(x: c.x, y: c.y + 10))
            OverlayDraw.strokeOutlined(&ctx, cross, color: WT.ink.opacity(0.42), width: 0.75, outlineOpacity: 0.28)
        }
    }

    private var chartCanvas: some View {
        Canvas { ctx, size in
            guard size.width > 80, size.height > 80 else { return }
            let avail = CGRect(
                x: 24,
                y: 20,
                width: max(60, size.width - 48),
                height: max(60, size.height - 40)
            )
            let isWide = size.width > size.height * 1.15
            let labelReserve: CGFloat = 22

            let leftBallCenter: CGPoint
            let rightBallCenter: CGPoint
            let ballDiameter: CGFloat
            let chartRect: CGRect

            if isWide {
                let maxH = max(60, avail.height * 0.78 - labelReserve)
                var chartH = min(maxH, 176)
                var chartW = chartH * 1.5
                var ballD = min(chartH * 0.68, 108)
                var ballGap: CGFloat = 18
                var groupGap: CGFloat = 28
                let rawTotalW = ballD * 2 + ballGap + groupGap + chartW
                let maxW = max(120, avail.width * 0.88)
                if rawTotalW > maxW {
                    let s = max(0.35, maxW / rawTotalW)
                    chartW *= s
                    chartH *= s
                    ballD *= s
                    ballGap *= s
                    groupGap *= s
                }
                let totalW = ballD * 2 + ballGap + groupGap + chartW
                let startX = avail.midX - totalW * 0.5
                let midY = avail.midY - labelReserve * 0.35
                ballDiameter = ballD
                leftBallCenter = CGPoint(x: startX + ballD * 0.5, y: midY)
                rightBallCenter = CGPoint(x: startX + ballD * 1.5 + ballGap, y: midY)
                chartRect = CGRect(
                    x: startX + ballD * 2 + ballGap + groupGap,
                    y: midY - chartH * 0.5,
                    width: chartW,
                    height: chartH
                )
            } else {
                var chartW = min(avail.width * 0.84, 296)
                var chartH = chartW * (2.0 / 3.0)
                var ballGap: CGFloat = 24
                var ballD = min((chartW - ballGap) * 0.46, 112)
                var rowGap: CGFloat = 22
                let rawTotalH = ballD + labelReserve + rowGap + chartH + labelReserve
                let maxH = max(90, avail.height * 0.84)
                if rawTotalH > maxH {
                    let s = max(0.35, (maxH - labelReserve * 2) / max(1, ballD + rowGap + chartH))
                    chartW *= s
                    chartH *= s
                    ballD *= s
                    ballGap *= s
                    rowGap *= s
                }
                let totalH = ballD + labelReserve + rowGap + chartH + labelReserve
                let topY = avail.midY - totalH * 0.5
                let ballY = topY + ballD * 0.5
                ballDiameter = ballD
                leftBallCenter = CGPoint(x: avail.midX - (ballD + ballGap) * 0.5, y: ballY)
                rightBallCenter = CGPoint(x: avail.midX + (ballD + ballGap) * 0.5, y: ballY)
                chartRect = CGRect(
                    x: avail.midX - chartW * 0.5,
                    y: topY + ballD + labelReserve + rowGap,
                    width: chartW,
                    height: chartH
                )
            }

            drawBallGuide(&ctx, center: leftBallCenter, diameter: ballDiameter, title: "Chrome ball")
            drawBallGuide(&ctx, center: rightBallCenter, diameter: ballDiameter, title: "Gray ball")
            drawColorCheckerGuide(&ctx, rect: chartRect)
        }
    }

    private func drawBallGuide(_ ctx: inout GraphicsContext, center: CGPoint, diameter: CGFloat, title: String) {
        let r = diameter * 0.5
        let rect = CGRect(x: center.x - r, y: center.y - r, width: diameter, height: diameter)
        OverlayDraw.strokeOutlined(
            &ctx,
            Path(ellipseIn: rect),
            color: WT.ink.opacity(0.72),
            width: 1.0,
            outlineOpacity: 0.34
        )

        var cross = Path()
        let gap: CGFloat = 2
        let arm: CGFloat = 7
        cross.move(to: CGPoint(x: center.x - arm, y: center.y))
        cross.addLine(to: CGPoint(x: center.x - gap, y: center.y))
        cross.move(to: CGPoint(x: center.x + gap, y: center.y))
        cross.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        cross.move(to: CGPoint(x: center.x, y: center.y - arm))
        cross.addLine(to: CGPoint(x: center.x, y: center.y - gap))
        cross.move(to: CGPoint(x: center.x, y: center.y + gap))
        cross.addLine(to: CGPoint(x: center.x, y: center.y + arm))
        OverlayDraw.strokeOutlined(&ctx, cross, color: WT.ink.opacity(0.65), width: 0.75, outlineOpacity: 0.30)

        OverlayDraw.drawBadge(
            &ctx,
            text: title,
            font: WT.label(9.5, weight: .medium),
            color: WT.ink.opacity(0.78),
            at: CGPoint(x: center.x, y: rect.maxY + 6),
            anchor: .top,
            background: Color.black.opacity(0.38),
            padX: 5,
            padY: 1.5,
            cornerRadius: 3.5
        )
    }

    private func drawColorCheckerGuide(_ ctx: inout GraphicsContext, rect: CGRect) {
        // Subtle 6×4 swatch hint lines
        var grid = Path()
        for col in 1..<6 {
            let x = rect.minX + rect.width * (CGFloat(col) / 6.0)
            grid.move(to: CGPoint(x: x, y: rect.minY))
            grid.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        for row in 1..<4 {
            let y = rect.minY + rect.height * (CGFloat(row) / 4.0)
            grid.move(to: CGPoint(x: rect.minX, y: y))
            grid.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        ctx.stroke(grid, with: .color(WT.ink.opacity(0.20)), lineWidth: 0.5)

        // Outer 3:2 frame
        OverlayDraw.strokeOutlined(
            &ctx,
            Path(rect),
            color: WT.ink.opacity(0.45),
            width: 0.75,
            outlineOpacity: 0.28
        )

        // Crisp corner ticks
        let arm = min(13, min(rect.width, rect.height) * 0.16)
        let corners = OverlayDraw.cornerBrackets(in: rect, arm: arm)
        OverlayDraw.strokeOutlined(
            &ctx,
            corners,
            color: WT.ink.opacity(0.86),
            width: 1.5,
            outlineOpacity: 0.36,
            cap: .square,
            join: .miter
        )

        OverlayDraw.drawBadge(
            &ctx,
            text: "Color chart",
            font: WT.label(9.5, weight: .medium),
            color: WT.ink.opacity(0.78),
            at: CGPoint(x: rect.midX, y: rect.maxY + 6),
            anchor: .top,
            background: Color.black.opacity(0.38),
            padX: 5,
            padY: 1.5,
            cornerRadius: 3.5
        )
    }
}

/// The last filmed take, faint, so the empty frame can be lined up with it.
struct LastTakeOnionSkin: View {
    let store: WitnessStore

    @State private var image: UIImage?

    private var take: RecordingBundle? {
        if store.doItAll.active {
            // Never an older take: the guided set is matched only with its own.
            return store.recordings.first { $0.hasVideo && $0.name == store.doItAll.bundleName }
        }
        return store.appendTarget.flatMap { $0.hasVideo ? $0 : nil } ?? store.recordings.first(where: \.hasVideo)
    }

    var body: some View {
        GeometryReader { geo in
            // A sideways still would only mislead, so it shows when both are held the same way.
            if let image, (image.size.width > image.size.height) == (geo.size.width > geo.size.height) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .opacity(0.3)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: take?.id) {
            guard let take else {
                image = nil
                return
            }
            let loaded = await store.backend?.loadThumbnail(for: take, maxSize: 1_400)
            if !Task.isCancelled { image = loaded }
        }
    }
}

// MARK: - 7. Full-Area AR Ruler & Survey Overlay

struct SurveyOverlayView: View {
    let store: WitnessStore
    /// Markers and the crosshair belong to the picture, so they go when it does.
    let isPictureReady: Bool
    @Binding var bottomBarHeight: CGFloat
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedKind: SurveyPoint.Kind = .point
    @State private var attachToLast: Bool = false
    @State private var useImperial: Bool = false

    private var resolvedAttachTarget: RecordingBundle? {
        if let appendTarget = store.appendTarget { return appendTarget }
        return attachToLast ? store.lastRecording : nil
    }

    private struct ReadoutItem: Identifiable {
        let id: String
        let label: String
        let value: String
    }

    var body: some View {
        let survey = store.survey

        ZStack {
            if isPictureReady {
                SurveyMarkersView(
                    survey: survey,
                    imperial: useImperial,
                    filledAspect: store.isSimulated ? nil : store.activePreviewAspect,
                    previewsNextPoint: true
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

                SurveyReticle(survey: survey, imperial: useImperial)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            GeometryReader { geo in
                let isWide = geo.size.width >= 600
                VStack(spacing: 0) {
                    topBar(survey: survey)
                    Spacer(minLength: 0)
                    bottomBar(survey: survey, isWide: isWide)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomBarHeight = $0 }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .onAppear {
            useImperial = store.survey.useImperial
        }
        .accessibilityIdentifier("survey.overlay")
    }

    private func topBar(survey: SurveySnapshot) -> some View {
        let items = makeReadoutItems(survey: survey)

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Group {
                    if items.isEmpty {
                        Text("Ruler")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        ViewThatFits(in: .horizontal) {
                            readoutStrip(items)
                            // Too long for one line: keep the newest measurement and the area.
                            readoutStrip(items.filter { $0.id == "last" || $0.id == "area" })
                            readoutStrip(Array(items.suffix(1)))
                        }
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: WT.hitMin)
                .glassEffect(WT.chromeGlass, in: .capsule)

                Spacer(minLength: 0)

                GlassCircleButton(symbol: "xmark", label: "Close ruler", id: "survey.close", action: onClose)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func readoutStrip(_ items: [ReadoutItem]) -> some View {
        HStack(spacing: 14) {
            ForEach(items) { item in
                HStack(spacing: 5) {
                    Text(item.label)
                        .foregroundStyle(.secondary)
                    Text(item.value)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .fixedSize()
    }

    private func makeReadoutItems(survey: SurveySnapshot) -> [ReadoutItem] {
        var out: [ReadoutItem] = []
        let imperial = useImperial
        if let h = survey.cameraHeightM, h.isFinite {
            out.append(ReadoutItem(id: "cam", label: "Height", value: Formatters.distance(h, imperial: imperial)))
        }
        if let last = survey.lastSegmentM, last.isFinite {
            out.append(ReadoutItem(id: "last", label: "Last", value: Formatters.distance(last, imperial: imperial)))
        }
        if survey.points.count >= 2, survey.totalPathM.isFinite, survey.totalPathM > 0 {
            out.append(ReadoutItem(id: "total", label: "Total", value: Formatters.distance(survey.totalPathM, imperial: imperial)))
        }
        if let area = survey.polygonAreaM2, area.isFinite, area > 0 {
            let formatted: String
            if imperial {
                let sqft = area * 10.7639104
                formatted = sqft < 100 ? String(format: "%.1f ft²", sqft) : String(format: "%.0f ft²", sqft)
            } else {
                formatted = area < 100 ? String(format: "%.2f m²", area) : String(format: "%.1f m²", area)
            }
            out.append(ReadoutItem(id: "area", label: "Area", value: formatted))
        }
        return out
    }

    private func bottomBar(survey: SurveySnapshot, isWide: Bool) -> some View {
        let isEmpty = survey.points.isEmpty

        return GlassEffectContainer(spacing: 8) {
            VStack(spacing: 10) {
                if !isEmpty, store.appendTarget == nil, let last = store.lastRecording {
                    attachButton(for: last)
                }
                if isWide {
                    HStack(spacing: 8) {
                        options(survey: survey, isEmpty: isEmpty)
                        Spacer(minLength: 8)
                        actions(isEmpty: isEmpty)
                    }
                } else {
                    HStack(spacing: 8) { options(survey: survey, isEmpty: isEmpty) }
                    HStack(spacing: 10) { actions(isEmpty: isEmpty) }
                }
            }
        }
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isEmpty)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private func options(survey: SurveySnapshot, isEmpty: Bool) -> some View {
        kindMenu
        GlassTextButton(title: survey.floorY == nil ? "Set floor" : "Floor set", id: "survey.set_floor") {
            WT.hapticLight()
            store.backend?.setSurveyFloorFromReticle()
        }
        .disabled(!isPictureReady)
        .accessibilityHint("Uses the surface under the crosshair")
        GlassTextButton(title: useImperial ? "Feet" : "Meters", id: "survey.units") {
            WT.hapticSelect()
            useImperial.toggle()
            store.survey.useImperial = useImperial
        }
        .accessibilityHint("Changes units")
        if !isEmpty {
            GlassCircleButton(symbol: "trash", label: "Delete all points", id: "survey.clear") {
                WT.hapticLight()
                store.backend?.clearSurveyPoints()
            }
        }
    }

    @ViewBuilder
    private func actions(isEmpty: Bool) -> some View {
        GlassCircleButton(symbol: "arrow.uturn.backward", label: "Undo", id: "survey.undo", size: 50) {
            WT.hapticLight()
            store.backend?.removeLastSurveyPoint()
        }
        .disabled(isEmpty)

        Button {
            WT.hapticMedium()
            store.backend?.addSurveyPoint(kind: selectedKind, label: nil)
        } label: {
            Label("Add Point", systemImage: "plus")
                .lineLimit(1)
        }
        .witnessProminent()
        .disabled(!isPictureReady)
        .accessibilityLabel("Add \(selectedKind.label) point")
        .accessibilityIdentifier("survey.add_point")

        Button("Save") {
            guard let backend = store.backend else { return }
            WT.hapticLight()
            backend.saveSurvey(attachTo: resolvedAttachTarget)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .disabled(isEmpty)
        .accessibilityIdentifier("survey.save")
    }

    private var kindMenu: some View {
        Menu {
            Picker("Point type", selection: $selectedKind) {
                ForEach(SurveyPoint.Kind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        } label: {
            HStack(spacing: 5) {
                Text(selectedKind.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
            .glassEffect(WT.interactiveGlass, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Point type")
        .accessibilityValue(selectedKind.label)
        .accessibilityIdentifier("survey.kind")
    }

    private func attachButton(for last: RecordingBundle) -> some View {
        Button {
            attachToLast.toggle()
            WT.hapticSelect()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: attachToLast ? "checkmark.circle.fill" : "circle")
                Text("Add to \(last.displayTitle(for: store.setupMode))")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityAddTraits(attachToLast ? .isSelected : [])
        .accessibilityIdentifier("survey.attach_last")
    }
}

// MARK: - Survey Markers & Reticle (Ruler and Previz)

/// Pins with their names, and the distance between each one and the next.
struct SurveyMarkersView: View {
    let survey: SurveySnapshot
    let imperial: Bool
    /// Shape of the tracked picture when it fills this view and is cropped. nil: this view is the picture.
    var filledAspect: CGFloat?
    /// A dashed line from the last point to the crosshair, for measuring the next one.
    var previewsNextPoint = false

    /// This redraw's pins. The storage is kept between redraws, so filling it allocates nothing.
    private static var pins: [SurveyPin] = []

    /// Maps ARKit's normalized imageResolution-space screenPoint into the full-bleed aspect-fill rect.
    private static func aspectFillRect(for rawAspect: CGFloat, in size: CGSize) -> CGRect {
        let baseAspect = (rawAspect.isFinite && rawAspect > 0.1) ? rawAspect : (4.0 / 3.0)
        let isPortrait = size.height > size.width
        let sourceAspect = isPortrait
            ? (baseAspect > 1.0 ? 1.0 / baseAspect : baseAspect)
            : (baseAspect < 1.0 ? 1.0 / baseAspect : baseAspect)
        let viewAspect = size.width / size.height
        if viewAspect < sourceAspect {
            let fillW = size.height * sourceAspect
            return CGRect(x: (size.width - fillW) * 0.5, y: 0, width: fillW, height: size.height)
        } else {
            let fillH = size.width / sourceAspect
            return CGRect(x: 0, y: (size.height - fillH) * 0.5, width: size.width, height: fillH)
        }
    }

    var body: some View {
        Canvas { ctx, size in
            guard size.width > 1, size.height > 1 else { return }
            let points = survey.points
            let viewport = CGRect(origin: .zero, size: size)
            let projectionRect = filledAspect.map { Self.aspectFillRect(for: $0, in: size) } ?? viewport
            let project: (CGPoint) -> CGPoint = { sp in
                CGPoint(
                    x: projectionRect.minX + sp.x * projectionRect.width,
                    y: projectionRect.minY + sp.y * projectionRect.height
                )
            }
            let labelBounds = viewport.insetBy(dx: 10, dy: 10)
            let pinBounds = viewport.insetBy(dx: -24, dy: -24)
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)

            // Pins are drawn last but measured first, so distance labels know where the names are.
            defer { Self.pins.removeAll(keepingCapacity: true) }
            for (index, pt) in points.enumerated() {
                guard let sp = pt.screenPoint,
                      sp.x.isFinite, sp.y.isFinite,
                      sp.x >= -0.05, sp.x <= 1.05,
                      sp.y >= -0.05, sp.y <= 1.05 else {
                    continue
                }
                let p = project(sp)
                guard pinBounds.contains(p) else { continue }
                Self.pins.append(measurePin(ctx, point: pt, index: index, at: p, clampIn: labelBounds))
            }

            // Rubber-band preview from last point to active reticle
            if previewsNextPoint,
               survey.reticleHitValid,
               let last = points.last,
               let sp = last.screenPoint,
               sp.x.isFinite, sp.y.isFinite,
               abs(sp.x) <= 2.0, abs(sp.y) <= 2.0 {
                let p = project(sp)
                var preview = Path()
                preview.move(to: p)
                preview.addLine(to: center)
                ctx.stroke(
                    preview,
                    with: .color(Color.black.opacity(0.32)),
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [4, 4])
                )
                ctx.stroke(
                    preview,
                    with: .color(WT.ink.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1.0, lineCap: .round, dash: [4, 4])
                )
            }

            // Connecting segments & midpoint 3D distance labels
            if points.count >= 2 {
                for i in 0..<(points.count - 1) {
                    let a = points[i]
                    let b = points[i + 1]
                    guard let sa = a.screenPoint, let sb = b.screenPoint,
                          sa.x.isFinite, sa.y.isFinite, sb.x.isFinite, sb.y.isFinite,
                          max(abs(sa.x), abs(sa.y)) <= 3.0 || max(abs(sb.x), abs(sb.y)) <= 3.0 else {
                        continue
                    }
                    let pa = project(sa)
                    let pb = project(sb)

                    var seg = Path()
                    seg.move(to: pa)
                    seg.addLine(to: pb)
                    OverlayDraw.strokeOutlined(
                        &ctx,
                        seg,
                        color: WT.ink.opacity(0.92),
                        width: 1.5,
                        outlineOpacity: 0.48
                    )

                    let mid = CGPoint(x: (pa.x + pb.x) * 0.5, y: (pa.y + pb.y) * 0.5)
                    let screenLen = hypot(pb.x - pa.x, pb.y - pa.y)
                    if screenLen > 30, labelBounds.contains(mid) {
                        let distM = Double(simd_distance(a.position, b.position))
                        let text = Formatters.distance(distM, imperial: imperial)
                        drawDistance(&ctx, text: text, from: pa, to: pb, clampIn: labelBounds)
                    }
                }
            }

            // Projected named 3D survey pins
            for pin in Self.pins {
                drawSurveyPin(&ctx, pin)
            }
        }
    }

    // MARK: Distance Labels

    private func drawDistance(
        _ ctx: inout GraphicsContext,
        text: String,
        from a: CGPoint,
        to b: CGPoint,
        clampIn bounds: CGRect
    ) {
        let resolved = ctx.resolve(Text(text).font(WT.label(10.5, weight: .semibold)).foregroundStyle(WT.ink))
        let textSize = resolved.measure(in: CGSize(width: 280, height: 40))
        let size = CGSize(width: textSize.width + 12, height: textSize.height + 5)
        guard let spot = Self.clearSpot(for: size, from: a, to: b, in: bounds) else { return }
        let box = CGRect(x: spot.x - size.width * 0.5, y: spot.y - size.height * 0.5, width: size.width, height: size.height)
        let capsule = Path(roundedRect: box, cornerRadius: size.height * 0.5, style: .continuous)
        ctx.fill(capsule, with: .color(Color.black.opacity(0.70)))
        ctx.stroke(capsule, with: .color(WT.hairlineStrong), lineWidth: 0.5)
        ctx.draw(resolved, at: spot, anchor: .center)
    }

    /// The middle of the line, or the nearest spot along it where the label clears every pin's name.
    /// nil when there is none.
    private static func clearSpot(for size: CGSize, from a: CGPoint, to b: CGPoint, in bounds: CGRect) -> CGPoint? {
        let halfW = size.width * 0.5, halfH = size.height * 0.5
        // Everywhere the label's own centre can be without leaving the picture.
        let room = bounds.width >= size.width && bounds.height >= size.height
            ? bounds.insetBy(dx: halfW, dy: halfH)
            : bounds
        let middle = CGPoint(
            x: min(max((a.x + b.x) * 0.5, room.minX), room.maxX),
            y: min(max((a.y + b.y) * 0.5, room.minY), room.maxY)
        )
        func nameArea(_ pin: SurveyPin) -> CGRect { pin.box.insetBy(dx: -halfW - 1, dy: -halfH - 1) }
        guard pins.contains(where: { nameArea($0).contains(middle) }) else { return middle }

        guard let inside = span(from: a, to: b, in: room) else { return nil }
        let low = max(0, inside.low), high = min(1, inside.high)
        guard low <= high else { return nil }
        let start = min(max(0.5, low), high)

        func slide(forward: Bool) -> CGFloat? {
            var t = start
            func leave(_ area: CGRect) -> Bool {
                guard let blocked = span(from: a, to: b, in: area), t > blocked.low, t < blocked.high else { return false }
                t = forward ? blocked.high : blocked.low
                return true
            }
            var moved = true
            while moved {
                moved = false
                for pin in pins {
                    // A dot may touch the label's rim, but never its digits.
                    let dotArea = CGRect(origin: pin.center, size: .zero).insetBy(dx: -halfW, dy: -9.5)
                    if leave(nameArea(pin)) || leave(dotArea) { moved = true }
                }
                guard t >= low, t <= high else { return nil }
            }
            return t
        }

        let ahead = slide(forward: true), behind = slide(forward: false)
        let isAheadNearer = abs((ahead ?? .infinity) - 0.5) <= abs((behind ?? .infinity) - 0.5)
        guard let t = isAheadNearer ? ahead : behind else { return nil }
        return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    /// The stretch of the endless line through a and b that is inside `area`, where a is 0 and b is 1.
    private static func span(from a: CGPoint, to b: CGPoint, in area: CGRect) -> (low: CGFloat, high: CGFloat)? {
        var low = -CGFloat.infinity, high = CGFloat.infinity
        func clip(_ start: CGFloat, _ length: CGFloat, _ near: CGFloat, _ far: CGFloat) {
            guard abs(length) > 0.001 else {
                if start <= near || start >= far { high = -.infinity }
                return
            }
            let first = (near - start) / length, second = (far - start) / length
            low = max(low, min(first, second))
            high = min(high, max(first, second))
        }
        clip(a.x, b.x - a.x, area.minX, area.maxX)
        clip(a.y, b.y - a.y, area.minY, area.maxY)
        return low < high ? (low, high) : nil
    }

    // MARK: Pins

    private static let dotRadius: CGFloat = 5.5

    private func measurePin(
        _ ctx: GraphicsContext,
        point: SurveyPoint,
        index: Int,
        at p: CGPoint,
        clampIn bounds: CGRect
    ) -> SurveyPin {
        // Label + kind micro-tag
        let trimmed = point.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "P\(index + 1)" : trimmed
        let kindText = point.kind.label
        let showTag = title.caseInsensitiveCompare(point.kind.label) != .orderedSame

        let resolvedTitle = ctx.resolve(Text(title).font(WT.label(10.5, weight: .semibold)).foregroundStyle(WT.ink))
        let titleSize = resolvedTitle.measure(in: CGSize(width: 180, height: 24))
        let resolvedTag = showTag
            ? ctx.resolve(Text(kindText).font(WT.label(8.5, weight: .medium)).foregroundStyle(WT.inkSecondary))
            : nil
        let tagSize = resolvedTag?.measure(in: CGSize(width: 100, height: 20)) ?? .zero

        let gap: CGFloat = showTag ? 5 : 0
        let padX: CGFloat = 6.5
        let padY: CGFloat = 2.5
        let boxW = titleSize.width + gap + tagSize.width + padX * 2
        let boxH = max(titleSize.height, tagSize.height) + padY * 2

        let dotR = Self.dotRadius
        let placeBelow = p.y - dotR - 6 - boxH < bounds.minY
        var boxX = p.x - boxW * 0.5
        var boxY = placeBelow ? (p.y + dotR + 6) : (p.y - dotR - 6 - boxH)
        if bounds.width >= boxW {
            boxX = min(max(boxX, bounds.minX), bounds.maxX - boxW)
        }
        if bounds.height >= boxH {
            boxY = min(max(boxY, bounds.minY), bounds.maxY - boxH)
        }

        return SurveyPin(
            kind: point.kind,
            isUnsure: point.confidence == 0,
            center: p,
            title: resolvedTitle,
            tag: resolvedTag,
            titleX: padX,
            tagX: padX + titleSize.width + gap,
            box: CGRect(x: boxX, y: boxY, width: boxW, height: boxH)
        )
    }

    private func drawSurveyPin(_ ctx: inout GraphicsContext, _ pin: SurveyPin) {
        let p = pin.center
        let pinColor: Color
        switch pin.kind {
        case .origin: pinColor = WT.warn
        case .floor: pinColor = WT.ok
        case .point, .aCam, .actor, .prop: pinColor = WT.ink
        }

        // Crisp dot with dark halo & low-confidence caution ring
        let outerR = Self.dotRadius
        let outerRect = CGRect(x: p.x - outerR, y: p.y - outerR, width: outerR * 2, height: outerR * 2)
        ctx.fill(Path(ellipseIn: outerRect.insetBy(dx: -1.5, dy: -1.5)), with: .color(Color.black.opacity(0.55)))
        ctx.fill(Path(ellipseIn: outerRect), with: .color(pinColor))
        if pin.isUnsure {
            ctx.stroke(Path(ellipseIn: outerRect.insetBy(dx: -2.0, dy: -2.0)), with: .color(WT.caution), lineWidth: 1.2)
        } else {
            let coreR: CGFloat = 1.8
            ctx.fill(
                Path(ellipseIn: CGRect(x: p.x - coreR, y: p.y - coreR, width: coreR * 2, height: coreR * 2)),
                with: .color(WT.base)
            )
        }

        let capsule = Path(roundedRect: pin.box, cornerRadius: pin.box.height * 0.5, style: .continuous)
        ctx.fill(capsule, with: .color(Color.black.opacity(0.72)))
        ctx.stroke(capsule, with: .color(WT.hairlineStrong), lineWidth: 0.5)

        ctx.draw(pin.title, at: CGPoint(x: pin.box.minX + pin.titleX, y: pin.box.midY), anchor: .leading)
        if let tag = pin.tag {
            ctx.draw(tag, at: CGPoint(x: pin.box.minX + pin.tagX, y: pin.box.midY + 0.5), anchor: .leading)
        }
    }
}

/// A pin on the picture with its name measured, ready to draw.
private struct SurveyPin {
    let kind: SurveyPoint.Kind
    let isUnsure: Bool
    let center: CGPoint
    let title: GraphicsContext.ResolvedText
    let tag: GraphicsContext.ResolvedText?
    let titleX: CGFloat
    let tagX: CGFloat
    let box: CGRect
}

/// Crosshair with the live distance to whatever is under it.
struct SurveyReticle: View {
    let survey: SurveySnapshot
    let imperial: Bool
    /// For when something covers the picture just below the crosshair.
    var isDistanceAbove = false

    var body: some View {
        let valid = survey.reticleHitValid
        let hasDistance = valid && (survey.reticleDistanceM?.isFinite == true)
        let distanceText: String
        if valid, let d = survey.reticleDistanceM, d.isFinite {
            distanceText = Formatters.distance(d, imperial: imperial)
        } else {
            distanceText = "No surface"
        }

        return ZStack {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let color = valid ? WT.ink : WT.ink.opacity(0.35)
                let gap: CGFloat = 4.5
                let outer: CGFloat = 14 // 28 pt total precision crosshair

                var cross = Path()
                cross.move(to: CGPoint(x: c.x - outer, y: c.y))
                cross.addLine(to: CGPoint(x: c.x - gap, y: c.y))
                cross.move(to: CGPoint(x: c.x + gap, y: c.y))
                cross.addLine(to: CGPoint(x: c.x + outer, y: c.y))
                cross.move(to: CGPoint(x: c.x, y: c.y - outer))
                cross.addLine(to: CGPoint(x: c.x, y: c.y - gap))
                cross.move(to: CGPoint(x: c.x, y: c.y + gap))
                cross.addLine(to: CGPoint(x: c.x, y: c.y + outer))
                OverlayDraw.strokeOutlined(&ctx, cross, color: color, width: 1.5, outlineOpacity: valid ? 0.48 : 0.25)

                let dotR: CGFloat = 1.75
                let dot = CGRect(x: c.x - dotR, y: c.y - dotR, width: dotR * 2, height: dotR * 2)
                ctx.fill(Path(ellipseIn: dot.insetBy(dx: -0.75, dy: -0.75)), with: .color(Color.black.opacity(valid ? 0.45 : 0.22)))
                ctx.fill(Path(ellipseIn: dot), with: .color(color))
            }
            .frame(width: 34, height: 34)

            Text(distanceText)
                .font(WT.label(12, weight: .semibold))
                .foregroundStyle(hasDistance ? WT.ink : WT.inkSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.60), in: Capsule())
                .offset(y: isDistanceAbove ? -30 : 30)
                .accessibilityLabel("Reticle distance")
                .accessibilityValue(distanceText)
                .accessibilityIdentifier("survey.reticle_distance")
        }
    }
}

// MARK: - Shared Overlay Drawing Helpers

private enum OverlayDraw {
    static func strokeOutlined(
        _ ctx: inout GraphicsContext,
        _ path: Path,
        color: Color,
        width: CGFloat,
        outlineOpacity: Double = 0.38,
        cap: CGLineCap = .round,
        join: CGLineJoin = .round
    ) {
        if outlineOpacity > 0.001 {
            ctx.stroke(
                path,
                with: .color(Color.black.opacity(outlineOpacity)),
                style: StrokeStyle(lineWidth: width + 1.4, lineCap: cap, lineJoin: join)
            )
        }
        ctx.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: width, lineCap: cap, lineJoin: join)
        )
    }

    static func cornerBrackets(in rect: CGRect, arm: CGFloat) -> Path {
        let a = min(arm, min(rect.width, rect.height) * 0.45)
        var p = Path()
        // Top-left
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + a))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + a, y: rect.minY))
        // Top-right
        p.move(to: CGPoint(x: rect.maxX - a, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + a))
        // Bottom-right
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - a))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - a, y: rect.maxY))
        // Bottom-left
        p.move(to: CGPoint(x: rect.minX + a, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - a))
        return p
    }

    static func drawBadge(
        _ ctx: inout GraphicsContext,
        text: String,
        font: Font,
        color: Color,
        at point: CGPoint,
        anchor: UnitPoint = .center,
        background: Color = Color.black.opacity(0.42),
        border: Color? = nil,
        padX: CGFloat = 5,
        padY: CGFloat = 2,
        cornerRadius: CGFloat = 4,
        clampIn bounds: CGRect? = nil
    ) {
        let resolved = ctx.resolve(Text(text).font(font).foregroundStyle(color))
        let textSize = resolved.measure(in: CGSize(width: 280, height: 40))
        let boxW = textSize.width + padX * 2
        let boxH = textSize.height + padY * 2
        var originX = point.x - boxW * anchor.x
        var originY = point.y - boxH * anchor.y
        if let bounds, bounds.width >= boxW, bounds.height >= boxH {
            originX = min(max(originX, bounds.minX), bounds.maxX - boxW)
            originY = min(max(originY, bounds.minY), bounds.maxY - boxH)
        }
        let rect = CGRect(x: originX, y: originY, width: boxW, height: boxH)
        let r = min(cornerRadius, min(boxW, boxH) * 0.5)
        let shape = Path(roundedRect: rect, cornerRadius: r, style: .continuous)
        ctx.fill(shape, with: .color(background))
        if let border {
            ctx.stroke(shape, with: .color(border), lineWidth: 0.5)
        }
        ctx.draw(resolved, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
    }

    static func wrapDegrees(_ deg: Double) -> Double {
        guard deg.isFinite else { return 0 }
        var d = deg.truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return d
    }
}
