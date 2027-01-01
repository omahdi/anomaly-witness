import Foundation
import SwiftUI

// MARK: - Shared Meter Scale & Flat-Band Drawing

private enum AudioMeterScale {
    struct Zone: Sendable {
        let lowerDB: Float
        let upperDB: Float
        let color: Color
    }

    static let minDB: Float = -54
    static let maxDB: Float = 0
    static let majorTicks: [Float] = [-48, -36, -24, -18, -12, -6, 0]
    static let minorTicks: [Float] = [-42, -30, -3]
    static let barNotchTicks: [Float] = [-48, -36, -24, -18, -12, -6, -0.5]

    static let consoleClipCapWidth: CGFloat = 5
    static let consoleClipCapGap: CGFloat = 3

    /// Clean flat broadcast color bands (no decorative gradients).
    static let zones: [Zone] = [
        Zone(lowerDB: -54.0, upperDB: -12.0, color: WT.ok),
        Zone(lowerDB: -12.0, upperDB: -6.0, color: WT.warn),
        Zone(lowerDB: -6.0, upperDB: -0.5, color: WT.caution),
        Zone(lowerDB: -0.5, upperDB: 0.0, color: WT.tally),
    ]

    static let restingChannels: [AudioChannelMeter] = [
        AudioChannelMeter(id: "front", label: "F", role: "Talent (Front)"),
        AudioChannelMeter(id: "back", label: "B", role: "Room (Back)"),
    ]

    static func resolveSnapshot(
        from hub: MeterHub,
        fallback: AudioMeterSnapshot
    ) -> (snapshot: AudioMeterSnapshot, channels: [AudioChannelMeter]) {
        let live = hub.latestAudio()
        if !live.channels.isEmpty {
            return (live, live.channels)
        }
        if !fallback.channels.isEmpty {
            return (fallback, fallback.channels)
        }
        let base = live.timestamp > fallback.timestamp ? live : fallback
        return (base, restingChannels)
    }

    static func fraction(for db: Float) -> CGFloat {
        guard !db.isNaN else { return 0 }
        if db <= minDB { return 0 }
        if db >= maxDB { return 1 }
        return CGFloat((db - minDB) / (maxDB - minDB))
    }

    static func peakHoldColor(for db: Float) -> Color {
        guard !db.isNaN else { return WT.ink }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.ink
    }

    static func peakReadoutColor(for db: Float) -> Color {
        guard db.isFinite, db > -90 else { return WT.inkTertiary }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.ink
    }

    static func distinctnessColor(_ distinctness: AudioDistinctness) -> Color {
        switch distinctness {
        case .distinct: WT.ok
        case .identicalHWMux: WT.warn
        case .single, .unverified: WT.inkTertiary
        }
    }

    static func sampleRateLabel(_ hz: Double) -> String {
        guard hz.isFinite, hz > 0 else { return "48 kHz" }
        let khz = hz / 1000.0
        if abs(khz - khz.rounded()) < 0.01 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", khz)
    }

    static func compactChannelLabel(_ raw: String, index: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "\(index + 1)" }
        if trimmed.count == 1 { return trimmed.uppercased() }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("ch") {
            let digits = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if let first = digits.first, first.isNumber {
                return String(first)
            }
        }
        return String(trimmed.prefix(1)).uppercased()
    }

    static func fillHorizontalZones(
        in ctx: inout GraphicsContext,
        rect: CGRect,
        from startFraction: CGFloat,
        to endFraction: CGFloat,
        opacity: Double
    ) {
        guard endFraction > startFraction, rect.width > 0, rect.height > 0 else { return }
        for zone in zones {
            let z0 = fraction(for: zone.lowerDB)
            let z1 = fraction(for: zone.upperDB)
            let lo = max(startFraction, z0)
            let hi = min(endFraction, z1)
            guard hi > lo else { continue }
            let x = rect.minX + lo * rect.width
            let w = (hi - lo) * rect.width
            ctx.fill(
                Path(CGRect(x: x, y: rect.minY, width: w, height: rect.height)),
                with: .color(zone.color.opacity(opacity))
            )
        }
    }

    static func fillVerticalZones(
        in ctx: inout GraphicsContext,
        rect: CGRect,
        from startFraction: CGFloat,
        to endFraction: CGFloat,
        opacity: Double
    ) {
        guard endFraction > startFraction, rect.width > 0, rect.height > 0 else { return }
        for zone in zones {
            let z0 = fraction(for: zone.lowerDB)
            let z1 = fraction(for: zone.upperDB)
            let lo = max(startFraction, z0)
            let hi = min(endFraction, z1)
            guard hi > lo else { continue }
            let yTop = rect.maxY - hi * rect.height
            let h = (hi - lo) * rect.height
            ctx.fill(
                Path(CGRect(x: rect.minX, y: yTop, width: rect.width, height: h)),
                with: .color(zone.color.opacity(opacity))
            )
        }
    }

    static func drawText(
        _ string: String,
        in ctx: inout GraphicsContext,
        at point: CGPoint,
        anchor: UnitPoint,
        font: Font,
        color: Color
    ) {
        var resolved = ctx.resolve(Text(string).font(font))
        resolved.shading = .color(color)
        ctx.draw(resolved, at: point, anchor: anchor)
    }
}

// MARK: - 1. Compact Viewfinder Audio Meter Button

/// Floating Liquid Glass meter pill that polls `MeterHub` internally at 24 Hz
/// so the enclosing viewfinder hierarchy is never invalidated on meter ticks.
struct CompactAudioMeterButton: View {
    let meterHub: MeterHub
    let fallback: () -> AudioMeterSnapshot
    var micDenied: Bool = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    nonisolated private static let barWidth: CGFloat = 4
    nonisolated private static let barSpacing: CGFloat = 2.5
    nonisolated private static let clipCapHeight: CGFloat = 2.5
    nonisolated private static let clipCapGap: CGFloat = 1.0
    nonisolated private static let trackHeight: CGFloat = 16.5
    nonisolated private static let labelGap: CGFloat = 2.0
    nonisolated private static let labelHeight: CGFloat = 8.0
    nonisolated private static let sideOverhang: CGFloat = 1.5
    nonisolated private static let pillHeight: CGFloat = 44

    var body: some View {
        let fallback = self.fallback()
        Button(action: action) {
            Group {
                if micDenied {
                    deniedContent
                } else {
                    TimelineView(
                        .animation(
                            minimumInterval: reduceMotion ? (1.0 / 10.0) : (1.0 / 24.0),
                            paused: scenePhase == .background
                        )
                    ) { _ in
                        let resolved = AudioMeterScale.resolveSnapshot(from: meterHub, fallback: fallback)
                        let visible = Array(resolved.channels.prefix(4))
                        barsCanvas(for: visible)
                    }
                }
            }
            .frame(minWidth: Self.pillHeight, minHeight: Self.pillHeight, maxHeight: Self.pillHeight)
            .glassEffect(WT.interactiveGlass, in: .capsule)
            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(micDenied ? "Microphone off, open audio controls" : "Audio meters, open audio controls")
        .accessibilityValue(micDenied ? "" : accessibilitySummary)
        .accessibilityIdentifier("vf.audio_meter")
    }

    private var deniedContent: some View {
        HStack(spacing: 4) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WT.tally)
            Text("Off")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
    }

    private func barsCanvas(for channels: [AudioChannelMeter]) -> some View {
        let count = max(1, channels.count)
        let barsWidth = CGFloat(count) * Self.barWidth + CGFloat(count - 1) * Self.barSpacing
        let canvasWidth = barsWidth + Self.sideOverhang * 2
        let canvasHeight = Self.clipCapHeight + Self.clipCapGap + Self.trackHeight + Self.labelGap + Self.labelHeight

        return Canvas { ctx, size in
            Self.drawCompactBars(channels, in: &ctx, size: size)
        }
        .frame(width: canvasWidth, height: canvasHeight)
        .padding(.horizontal, 12.5)
        .accessibilityHidden(true)
    }

    private var accessibilitySummary: String {
        let channels = AudioMeterScale.resolveSnapshot(from: meterHub, fallback: fallback()).channels
        let clipped = channels.contains(where: \.clipped)
        let maxPeak = channels.map(\.peakDBFS).filter(\.isFinite).max() ?? -96
        let peakText = maxPeak > -90 ? "peak \(WT.dbString(maxPeak)) dBFS" : "quiet"
        return clipped ? "Clipped, \(peakText)" : "\(channels.count) channels, \(peakText)"
    }

    nonisolated private static func drawCompactBars(
        _ channels: [AudioChannelMeter],
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        guard size.width > 0, size.height > 0, !channels.isEmpty else { return }

        for (index, ch) in channels.enumerated() {
            let x = sideOverhang + CGFloat(index) * (barWidth + barSpacing)
            let isClipped = ch.clipped

            // Sticky clip-hold cap at the top of each column.
            let capRect = CGRect(x: x, y: 0, width: barWidth, height: clipCapHeight)
            let capPath = Path(roundedRect: capRect, cornerRadius: 0.9, style: .continuous)
            if isClipped {
                ctx.fill(capPath, with: .color(WT.tally))
            } else {
                ctx.fill(capPath, with: .color(Color.black.opacity(0.42)))
                let capStroke = Path(roundedRect: capRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 0.8, style: .continuous)
                ctx.stroke(capStroke, with: .color(Color.white.opacity(0.10)), lineWidth: 0.5)
            }

            // Recessed dBFS meter track.
            let trackRect = CGRect(x: x, y: clipCapHeight + clipCapGap, width: barWidth, height: trackHeight)
            let trackPath = Path(roundedRect: trackRect, cornerRadius: 1.25, style: .continuous)

            let rmsFrac = AudioMeterScale.fraction(for: ch.rmsDBFS)
            let peakFrac = AudioMeterScale.fraction(for: ch.peakDBFS)

            ctx.drawLayer { layer in
                layer.clip(to: trackPath)
                layer.fill(Path(trackRect), with: .color(Color.black.opacity(0.58)))

                // Solid RMS fill and translucent peak extension above RMS.
                AudioMeterScale.fillVerticalZones(in: &layer, rect: trackRect, from: 0, to: rmsFrac, opacity: 0.96)
                if peakFrac > rmsFrac {
                    AudioMeterScale.fillVerticalZones(in: &layer, rect: trackRect, from: rmsFrac, to: peakFrac, opacity: 0.38)
                }

                // Keep the >= -0.5 dBFS red band legible on the compact 16.5 pt track.
                let hotRMS = !ch.rmsDBFS.isNaN && ch.rmsDBFS >= -0.5
                let hotPeak = !ch.peakDBFS.isNaN && ch.peakDBFS >= -0.5
                if hotRMS || hotPeak {
                    let tipRect = CGRect(x: trackRect.minX, y: trackRect.minY, width: trackRect.width, height: 1.25)
                    layer.fill(Path(tipRect), with: .color(WT.tally.opacity(hotRMS ? 0.98 : 0.72)))
                }

                // Crisp 1.5 pt peak-hold tick.
                if !ch.peakHoldDBFS.isNaN && ch.peakHoldDBFS > AudioMeterScale.minDB {
                    let holdFrac = AudioMeterScale.fraction(for: ch.peakHoldDBFS)
                    let tickH: CGFloat = 1.5
                    let rawY = trackRect.maxY - holdFrac * trackRect.height - tickH * 0.5
                    let tickY = min(max(rawY, trackRect.minY), trackRect.maxY - tickH)
                    let tickRect = CGRect(x: trackRect.minX, y: tickY, width: trackRect.width, height: tickH)
                    layer.fill(Path(tickRect), with: .color(AudioMeterScale.peakHoldColor(for: ch.peakHoldDBFS)))
                }
            }

            let trackStroke = Path(roundedRect: trackRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 1.1, style: .continuous)
            ctx.stroke(trackStroke, with: .color(Color.white.opacity(0.12)), lineWidth: 0.5)

            // Micro-label centered below the bar.
            let label = AudioMeterScale.compactChannelLabel(ch.label, index: index)
            AudioMeterScale.drawText(
                label,
                in: &ctx,
                at: CGPoint(x: trackRect.midX, y: trackRect.maxY + labelGap + labelHeight * 0.5),
                anchor: .center,
                font: .system(size: 7.5, weight: .semibold, design: .monospaced),
                color: isClipped ? WT.tally : WT.ink.opacity(0.84)
            )
        }
    }
}

// MARK: - 2. Full-Size Console Audio Meter Bank

/// Horizontal broadcast meter bank polling `MeterHub` at 24 Hz. It draws no surface of its own,
/// so place it in a `Form` row.
struct ConsoleAudioMeterView: View {
    let meterHub: MeterHub
    let fallback: AudioMeterSnapshot
    let onResetClip: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(
            .animation(
                minimumInterval: reduceMotion ? (1.0 / 10.0) : (1.0 / 24.0),
                paused: scenePhase == .background
            )
        ) { _ in
            let resolved = AudioMeterScale.resolveSnapshot(from: meterHub, fallback: fallback)
            meterBank(snapshot: resolved.snapshot, channels: resolved.channels)
        }
        .accessibilityIdentifier("audio.console_meters")
    }

    @ViewBuilder
    private func meterBank(snapshot: AudioMeterSnapshot, channels: [AudioChannelMeter]) -> some View {
        let totalClipped = channels.reduce(0) { $0 + max(0, $1.clippedSamples) }
        let anyClipped = channels.contains(where: \.clipped)

        VStack(alignment: .leading, spacing: 0) {
            headerRow(snapshot: snapshot, totalClipped: totalClipped, anyClipped: anyClipped)
                .padding(.bottom, 4)

            DBFSRulerCanvas(isTop: true)
                .frame(height: 17)
                .padding(.bottom, 8)
                .accessibilityHidden(true)

            VStack(spacing: 12) {
                ForEach(channels) { channel in
                    ConsoleChannelRow(channel: channel)
                }
            }

            DBFSRulerCanvas(isTop: false)
                .frame(height: 17)
                .padding(.top, 8)
                .accessibilityHidden(true)

            WitnessDivider(leading: 0)
                .padding(.vertical, 10)

            if channels.count >= 2 {
                AudioCorrelationBar(
                    correlation: snapshot.correlation,
                    diffDB: snapshot.frontBackDiffDB,
                    distinctness: snapshot.distinctness
                )
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(AudioMeterScale.distinctnessColor(snapshot.distinctness))
                        .frame(width: 6, height: 6)
                    Text(snapshot.distinctness.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func headerRow(snapshot: AudioMeterSnapshot, totalClipped: Int, anyClipped: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatCaption(snapshot))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                if snapshot.integratedLUFS.isFinite && snapshot.integratedLUFS > -70 {
                    HStack(spacing: 4) {
                        Text("Loudness")
                            .foregroundStyle(.secondary)
                        Text("\(WT.lufsString(snapshot.integratedLUFS)) LUFS")
                    }
                    .font(.footnote)
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                WT.hapticLight()
                onResetClip()
            } label: {
                HStack(spacing: 4.5) {
                    if anyClipped {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    Text(resetButtonTitle(totalClipped: totalClipped, anyClipped: anyClipped))
                        .font(.system(size: 11.5, weight: anyClipped ? .semibold : .medium).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(anyClipped ? WT.tally : WT.inkSecondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    anyClipped ? AnyShapeStyle(WT.tally.opacity(0.16)) : AnyShapeStyle(.quaternary),
                    in: .capsule
                )
                .frame(minWidth: WT.hitMin, minHeight: WT.hitMin, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(resetAccessibilityLabel(totalClipped: totalClipped, anyClipped: anyClipped))
            .accessibilityIdentifier("audio.reset_clip")
        }
        .frame(minHeight: WT.hitMin)
    }

    private func formatCaption(_ snapshot: AudioMeterSnapshot) -> String {
        var parts = [AudioMeterScale.sampleRateLabel(snapshot.sampleRate)]
        if snapshot.bitDepth > 0 {
            parts.append("\(snapshot.bitDepth)-bit")
        }
        return parts.joined(separator: ", ")
    }

    private func resetButtonTitle(totalClipped: Int, anyClipped: Bool) -> String {
        guard anyClipped else { return "Clear peaks" }
        if totalClipped > 0 {
            return "\(totalClipped.formatted()) \(totalClipped == 1 ? "clip" : "clips")"
        }
        return "Clipped"
    }

    private func resetAccessibilityLabel(totalClipped: Int, anyClipped: Bool) -> String {
        guard anyClipped else { return "Clear peak and clip holds" }
        if totalClipped > 0 {
            return "Reset clip hold, \(totalClipped) clipped \(totalClipped == 1 ? "sample" : "samples")"
        }
        return "Reset clip hold, clipping detected"
    }
}

private struct DBFSRulerCanvas: View {
    let isTop: Bool

    var body: some View {
        Canvas { ctx, size in
            Self.draw(isTop: isTop, in: &ctx, size: size)
        }
    }

    nonisolated private static func draw(isTop: Bool, in ctx: inout GraphicsContext, size: CGSize) {
        let reserved = AudioMeterScale.consoleClipCapWidth + AudioMeterScale.consoleClipCapGap
        let trackWidth = size.width - reserved
        guard trackWidth > 20, size.height > 8 else { return }

        let baseY = isTop ? (size.height - 0.5) : 0.5
        var baseline = Path()
        baseline.move(to: CGPoint(x: 0, y: baseY))
        baseline.addLine(to: CGPoint(x: trackWidth, y: baseY))
        ctx.stroke(baseline, with: .color(WT.hairlineSoft), lineWidth: 0.5)

        // Subtle minor ticks.
        for db in AudioMeterScale.minorTicks {
            let x = AudioMeterScale.fraction(for: db) * trackWidth
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: isTop ? size.height - 2.5 : 0))
            tick.addLine(to: CGPoint(x: x, y: isTop ? size.height : 2.5))
            ctx.stroke(tick, with: .color(WT.hairlineStrong), lineWidth: 0.5)
        }

        // Major ticks and tabular dBFS labels.
        let labelFont = WT.mono(9, weight: .medium)
        let labelY = isTop ? (size.height - 5) : 5
        let anchor: UnitPoint = isTop ? .bottom : .top

        if trackWidth >= 250 {
            AudioMeterScale.drawText(
                "dB",
                in: &ctx,
                at: CGPoint(x: 0, y: labelY),
                anchor: isTop ? .bottomLeading : .topLeading,
                font: WT.mono(8, weight: .medium),
                color: WT.inkTertiary.opacity(0.8)
            )
        }

        for db in AudioMeterScale.majorTicks {
            let x = AudioMeterScale.fraction(for: db) * trackWidth
            let isHot = db >= -12
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: isTop ? size.height - 4 : 0))
            tick.addLine(to: CGPoint(x: x, y: isTop ? size.height : 4))
            ctx.stroke(
                tick,
                with: .color(isHot ? WT.inkSecondary.opacity(0.75) : WT.inkTertiary),
                lineWidth: 0.75
            )

            let text = db == 0 ? "0" : "\(Int(db))"
            AudioMeterScale.drawText(
                text,
                in: &ctx,
                at: CGPoint(x: x, y: labelY),
                anchor: anchor,
                font: labelFont,
                color: db == 0 ? WT.inkSecondary : WT.inkTertiary
            )
        }
    }
}

private struct ConsoleChannelRow: View {
    let channel: AudioChannelMeter

    private var isClipped: Bool {
        channel.clipped
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Channel identity + clip counter aligned directly above the clip-hold cap.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(channel.label)
                    .font(WT.mono(13, weight: .bold))
                    .foregroundStyle(WT.ink)
                    .frame(minWidth: 14, alignment: .leading)
                    .lineLimit(1)

                if !channel.role.isEmpty {
                    Text(channel.role)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    if isClipped {
                        Circle()
                            .fill(WT.tally)
                            .frame(width: 5, height: 5)
                    }
                    Text(clipLabel)
                        .font(WT.mono(10, weight: isClipped ? .semibold : .medium))
                        .foregroundStyle(isClipped ? WT.tally : WT.inkTertiary)
                        .lineLimit(1)
                }
            }

            // 16 pt horizontal precision meter bar with sticky clip-hold cap.
            Canvas { ctx, size in
                Self.drawBar(channel, in: &ctx, size: size)
            }
            .frame(height: 16)

            // Compact tabular numeric strip.
            HStack(spacing: 4) {
                metricCell(
                    title: "PEAK",
                    value: WT.dbString(channel.peakDBFS),
                    valueColor: AudioMeterScale.peakReadoutColor(for: channel.peakDBFS),
                    alignment: .leading
                )
                metricCell(
                    title: "RMS",
                    value: WT.dbString(channel.rmsDBFS),
                    valueColor: (channel.rmsDBFS.isFinite && channel.rmsDBFS > -90) ? WT.inkSecondary : WT.inkTertiary,
                    alignment: .leading
                )
                metricCell(
                    title: "LUFS-M",
                    value: WT.lufsString(channel.lufsM),
                    valueColor: (channel.lufsM.isFinite && channel.lufsM > -70) ? WT.inkSecondary : WT.inkTertiary,
                    alignment: .leading
                )
                metricCell(
                    title: "LUFS-S",
                    value: WT.lufsString(channel.lufsS),
                    valueColor: (channel.lufsS.isFinite && channel.lufsS > -70) ? WT.inkSecondary : WT.inkTertiary,
                    alignment: .trailing
                )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(channel.role.isEmpty ? "Channel \(channel.label)" : "\(channel.label), \(channel.role)")
        .accessibilityValue(accessibilityValue)
    }

    private var clipLabel: String {
        let count = max(0, channel.clippedSamples)
        if count > 0 {
            return "CLIP \(count.formatted())"
        }
        return channel.clipped ? "CLIP" : "CLIP 0"
    }

    private var accessibilityValue: String {
        let peak = WT.dbString(channel.peakDBFS)
        let rms = WT.dbString(channel.rmsDBFS)
        let lufsM = WT.lufsString(channel.lufsM)
        let lufsS = WT.lufsString(channel.lufsS)
        let clips = max(0, channel.clippedSamples)
        return "Peak \(peak) dBFS, RMS \(rms) dBFS, LUFS-M \(lufsM), LUFS-S \(lufsS), \(clips) clipped \(clips == 1 ? "sample" : "samples")"
    }

    private func metricCell(
        title: String,
        value: String,
        valueColor: Color,
        alignment: Alignment
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(WT.inkTertiary)
            Text(value)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(valueColor)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    nonisolated private static func drawBar(
        _ channel: AudioChannelMeter,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        let capW = AudioMeterScale.consoleClipCapWidth
        let capGap = AudioMeterScale.consoleClipCapGap
        let trackWidth = size.width - capW - capGap
        guard trackWidth > 1, size.height > 1 else { return }

        let trackRect = CGRect(x: 0, y: 0, width: trackWidth, height: size.height)
        let trackPath = Path(roundedRect: trackRect, cornerRadius: 3.5, style: .continuous)

        let rmsFrac = AudioMeterScale.fraction(for: channel.rmsDBFS)
        let peakFrac = AudioMeterScale.fraction(for: channel.peakDBFS)
        let activeFrac = max(rmsFrac, peakFrac)

        ctx.drawLayer { layer in
            layer.clip(to: trackPath)
            layer.fill(Path(trackRect), with: .color(WT.base))

            // Faint scale guides on the recessed track.
            for db in AudioMeterScale.majorTicks where db < 0 {
                let x = AudioMeterScale.fraction(for: db) * trackWidth
                let isZoneEdge = db == -12 || db == -6
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0))
                line.addLine(to: CGPoint(x: x, y: size.height))
                layer.stroke(
                    line,
                    with: .color(Color.white.opacity(isZoneEdge ? 0.10 : 0.055)),
                    lineWidth: 0.75
                )
            }

            // Flat zone-colored RMS fill and softer peak fill above RMS.
            AudioMeterScale.fillHorizontalZones(in: &layer, rect: trackRect, from: 0, to: rmsFrac, opacity: 0.94)
            if peakFrac > rmsFrac {
                AudioMeterScale.fillHorizontalZones(in: &layer, rect: trackRect, from: rmsFrac, to: peakFrac, opacity: 0.34)
            }

            // Crisp dark scale notches across the illuminated portion of the bar.
            if activeFrac > 0 {
                for db in AudioMeterScale.barNotchTicks {
                    let f = AudioMeterScale.fraction(for: db)
                    guard f < activeFrac else { continue }
                    let x = f * trackWidth
                    var notch = Path()
                    notch.move(to: CGPoint(x: x, y: 0))
                    notch.addLine(to: CGPoint(x: x, y: size.height))
                    layer.stroke(notch, with: .color(WT.base.opacity(0.68)), lineWidth: 0.75)
                }
            }

            // Crisp 1.5 pt peak-hold tick.
            if !channel.peakHoldDBFS.isNaN && channel.peakHoldDBFS > AudioMeterScale.minDB {
                let holdFrac = AudioMeterScale.fraction(for: channel.peakHoldDBFS)
                let tickW: CGFloat = 1.5
                let rawX = holdFrac * trackWidth - tickW * 0.5
                let tickX = min(max(rawX, 0), max(0, trackWidth - tickW))
                let tickRect = CGRect(x: tickX, y: 0, width: tickW, height: size.height)
                layer.fill(Path(tickRect), with: .color(AudioMeterScale.peakHoldColor(for: channel.peakHoldDBFS)))
            }
        }

        let trackStroke = Path(roundedRect: trackRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 3.25, style: .continuous)
        ctx.stroke(trackStroke, with: .color(WT.hairlineSoft), lineWidth: 0.5)

        // Sticky clip-hold cap on the right edge.
        let isClipped = channel.clipped
        let capRect = CGRect(x: trackWidth + capGap, y: 0, width: capW, height: size.height)
        let capPath = Path(roundedRect: capRect, cornerRadius: 2, style: .continuous)
        ctx.fill(capPath, with: .color(isClipped ? WT.tally : WT.base))
        let capStroke = Path(roundedRect: capRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 1.75, style: .continuous)
        ctx.stroke(capStroke, with: .color(isClipped ? WT.tally : WT.hairlineSoft), lineWidth: 0.5)
    }
}

// MARK: - 3. Front/Back Correlation & Separation Bar

struct AudioCorrelationBar: View {
    let correlation: Float
    let diffDB: Float
    let distinctness: AudioDistinctness

    private var hasValidCorrelation: Bool {
        correlation.isFinite && distinctness != .single
    }

    private var clampedCorrelation: Float {
        guard correlation.isFinite else { return 0 }
        return min(max(correlation, -1), 1)
    }

    private var correlationText: String {
        guard hasValidCorrelation else { return "—" }
        let v = clampedCorrelation
        if abs(v) < 0.005 { return "0.00" }
        return String(format: "%+.2f", v)
    }

    private var diffText: String? {
        guard diffDB.isFinite, distinctness != .single else { return nil }
        return String(format: "Δ %.1f dB", abs(diffDB))
    }

    var body: some View {
        let dotColor = AudioMeterScale.distinctnessColor(distinctness)

        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)

                Text(distinctness.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(distinctness == .identicalHWMux ? WT.warn : WT.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    Text(correlationText)
                        .font(WT.mono(11.5, weight: .semibold))
                        .foregroundStyle(hasValidCorrelation ? WT.ink : WT.inkTertiary)

                    if let diffText {
                        Text("·")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WT.inkTertiary)
                        Text(diffText)
                            .font(WT.mono(11, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }

            Canvas { ctx, size in
                Self.drawBar(
                    correlation: clampedCorrelation,
                    isActive: hasValidCorrelation,
                    distinctness: distinctness,
                    in: &ctx,
                    size: size
                )
            }
            .frame(height: 12)

            ZStack {
                Text("-1")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("0")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text("+1")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(WT.mono(9, weight: .medium))
            .foregroundStyle(WT.inkTertiary)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Channel correlation")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("audio.correlation_bar")
    }

    private var accessibilityValue: String {
        var parts = [distinctness.label]
        if hasValidCorrelation {
            parts.append("correlation \(correlationText)")
        }
        if diffDB.isFinite, distinctness != .single {
            parts.append(String(format: "difference %.1f dB", abs(diffDB)))
        }
        return parts.joined(separator: ", ")
    }

    nonisolated private static func drawBar(
        correlation: Float,
        isActive: Bool,
        distinctness: AudioDistinctness,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        guard size.width > 4, size.height > 4 else { return }

        let trackH: CGFloat = 8
        let trackY = (size.height - trackH) * 0.5
        let trackRect = CGRect(x: 0, y: trackY, width: size.width, height: trackH)
        let trackPath = Path(roundedRect: trackRect, cornerRadius: 3, style: .continuous)
        let centerX = size.width * 0.5
        let needleX = CGFloat((correlation + 1) * 0.5) * size.width

        let accent: Color
        if !isActive {
            accent = WT.inkTertiary
        } else if distinctness == .identicalHWMux {
            accent = WT.warn
        } else if correlation < -0.5 {
            accent = WT.caution
        } else {
            accent = WT.ink
        }

        ctx.drawLayer { layer in
            layer.clip(to: trackPath)
            layer.fill(Path(trackRect), with: .color(WT.base))

            // Subtle fill from center 0 to current correlation.
            if isActive {
                let fillX = min(centerX, needleX)
                let fillW = abs(needleX - centerX)
                if fillW > 0.25 {
                    let fillOpacity = (distinctness == .identicalHWMux || correlation < -0.5) ? 0.32 : 0.26
                    layer.fill(
                        Path(CGRect(x: fillX, y: trackY, width: fillW, height: trackH)),
                        with: .color(accent.opacity(fillOpacity))
                    )
                }
            }

            // Minor ticks at -0.5 and +0.5.
            for frac in [CGFloat(0.25), CGFloat(0.75)] {
                let x = size.width * frac
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: trackY + 2))
                tick.addLine(to: CGPoint(x: x, y: trackY + trackH - 2))
                layer.stroke(tick, with: .color(WT.hairlineStrong), lineWidth: 0.75)
            }
        }

        let trackStroke = Path(roundedRect: trackRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 2.75, style: .continuous)
        ctx.stroke(trackStroke, with: .color(WT.hairlineSoft), lineWidth: 0.5)

        // Center 0 tick.
        var zeroTick = Path()
        zeroTick.move(to: CGPoint(x: centerX, y: max(0, trackY - 1)))
        zeroTick.addLine(to: CGPoint(x: centerX, y: min(size.height, trackY + trackH + 1)))
        ctx.stroke(zeroTick, with: .color(WT.inkTertiary), lineWidth: 1)

        // Crisp indicator needle.
        let needleW: CGFloat = 2
        let clampedX = min(max((isActive ? needleX : centerX) - needleW * 0.5, 0), size.width - needleW)
        let needleRect = CGRect(x: clampedX, y: 0, width: needleW, height: size.height)
        ctx.fill(
            Path(roundedRect: needleRect, cornerRadius: 1, style: .continuous),
            with: .color(isActive ? accent : WT.inkTertiary.opacity(0.6))
        )
    }
}

// MARK: - 4. Legacy Room Tone 10 Hz RMS Trace Chart

struct RoomToneTraceChart: View {
    let snapshot: RoomToneSnapshot
    var height: CGFloat = 110

    nonisolated private static let leftPad: CGFloat = 30
    nonisolated private static let rightPad: CGFloat = 8
    nonisolated private static let topPad: CGFloat = 10
    nonisolated private static let bottomPad: CGFloat = 10

    var body: some View {
        ZStack {
            Canvas { ctx, size in
                Self.draw(snapshot: snapshot, in: &ctx, size: size)
            }

            if snapshot.historyDB.isEmpty {
                Text("No level history")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WT.inkTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(WT.base.opacity(0.88), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .offset(x: (Self.leftPad - Self.rightPad) * 0.5)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: height)
        .background(WT.base, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Room tone level trace")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("audio.room_tone_chart")
    }

    private var accessibilityValue: String {
        guard !snapshot.historyDB.isEmpty else { return "No level history" }
        var parts: [String] = []
        if snapshot.noiseFloorDBFS.isFinite && snapshot.noiseFloorDBFS > -90 {
            parts.append("Noise floor \(WT.dbString(snapshot.noiseFloorDBFS)) dBFS")
        }
        let spikeCount = snapshot.spikes.count
        parts.append(spikeCount == 0 ? "no spikes" : "\(spikeCount) \(spikeCount == 1 ? "spike" : "spikes")")
        return parts.joined(separator: ", ")
    }

    nonisolated private static func draw(
        snapshot: RoomToneSnapshot,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        let plotW = size.width - leftPad - rightPad
        let plotH = size.height - topPad - bottomPad
        guard plotW > 8, plotH > 8 else { return }
        let plotRect = CGRect(x: leftPad, y: topPad, width: plotW, height: plotH)

        let minDB: Double = -80
        let maxHistory = snapshot.historyDB.filter(\.isFinite).max() ?? -96
        let maxSpike = snapshot.spikes.map(\.peakDBFS).filter(\.isFinite).max() ?? -96
        let expandToZero = (snapshot.peakDBFS.isFinite && snapshot.peakDBFS > -10) || maxHistory > -10 || maxSpike > -10
        let topDB: Double = expandToZero ? 0 : -10

        func yForDB(_ db: Double) -> CGFloat {
            let clamped = min(max(db, minDB), topDB)
            let t = (clamped - minDB) / (topDB - minDB)
            return plotRect.maxY - CGFloat(t) * plotRect.height
        }

        // Horizontal dB gridlines and tabular labels.
        let gridLevels: [Double] = expandToZero ? [0, -20, -40, -60, -80] : [-20, -40, -60, -80]
        let labelFont = WT.mono(8.5, weight: .medium)
        for level in gridLevels {
            let y = yForDB(level)
            var line = Path()
            line.move(to: CGPoint(x: plotRect.minX, y: y))
            line.addLine(to: CGPoint(x: plotRect.maxX, y: y))
            ctx.stroke(
                line,
                with: .color(level == -80 ? WT.hairlineStrong : WT.hairlineSoft),
                lineWidth: 0.5
            )
            AudioMeterScale.drawText(
                "\(Int(level))",
                in: &ctx,
                at: CGPoint(x: plotRect.minX - 5, y: y),
                anchor: .trailing,
                font: labelFont,
                color: WT.inkTertiary
            )
        }

        let safeTarget = snapshot.targetSeconds.isFinite ? max(0, snapshot.targetSeconds) : 0
        let safeElapsed = snapshot.elapsedSeconds.isFinite ? max(0, snapshot.elapsedSeconds) : 0
        let totalSpan = max(safeTarget, safeElapsed, 1.0)

        // Dashed noise-floor line.
        let showFloor = !snapshot.historyDB.isEmpty && snapshot.noiseFloorDBFS.isFinite && snapshot.noiseFloorDBFS > -90
        let floorColor = snapshot.isClean ? WT.ok.opacity(0.82) : WT.inkSecondary.opacity(0.78)
        let floorY = yForDB(Double(snapshot.noiseFloorDBFS))
        if showFloor {
            var floorPath = Path()
            floorPath.move(to: CGPoint(x: plotRect.minX, y: floorY))
            floorPath.addLine(to: CGPoint(x: plotRect.maxX, y: floorY))
            ctx.stroke(
                floorPath,
                with: .color(floorColor),
                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
            )
        }

        // 10 Hz RMS trace line aligned to the same time axis as spike markers.
        let history = snapshot.historyDB
        if !history.isEmpty {
            let count = history.count
            let sampleDuration = Double(max(count - 1, 0)) * 0.1
            let startFrac: Double
            let endFrac: Double
            if safeElapsed > 0.05 {
                let clampedEnd = min(1.0, safeElapsed / totalSpan)
                if count > 1 && sampleDuration < safeElapsed * 0.85 {
                    startFrac = max(0, (safeElapsed - sampleDuration) / totalSpan)
                    endFrac = clampedEnd
                } else if snapshot.phase == .done && safeElapsed >= totalSpan * 0.95 {
                    startFrac = 0
                    endFrac = 1.0
                } else {
                    startFrac = 0
                    endFrac = clampedEnd
                }
            } else {
                startFrac = 0
                endFrac = 1.0
            }

            var trace = Path()
            var penDown = false
            var lastPoint: CGPoint?
            var validCount = 0

            for (index, sample) in history.enumerated() {
                guard !sample.isNaN else {
                    penDown = false
                    continue
                }
                let localT = count > 1 ? Double(index) / Double(count - 1) : 1.0
                let frac = startFrac + (endFrac - startFrac) * localT
                let x = plotRect.minX + CGFloat(min(max(frac, 0), 1)) * plotRect.width
                let y = yForDB(Double(sample))
                let pt = CGPoint(x: x, y: y)
                if penDown {
                    trace.addLine(to: pt)
                } else {
                    trace.move(to: pt)
                    penDown = true
                }
                lastPoint = pt
                validCount += 1
            }

            ctx.drawLayer { layer in
                layer.clip(to: Path(plotRect.insetBy(dx: -2, dy: -2)))
                if validCount >= 2 {
                    layer.stroke(
                        trace,
                        with: .color(WT.ink),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )
                }
                if let lastPoint, validCount == 1 || snapshot.phase == .recording {
                    let r: CGFloat = 2.0
                    let dot = CGRect(x: lastPoint.x - r, y: lastPoint.y - r, width: r * 2, height: r * 2)
                    layer.fill(Path(ellipseIn: dot), with: .color(WT.ink))
                }
            }
        }

        // Spike ticks and top dots.
        if !snapshot.spikes.isEmpty {
            for spike in snapshot.spikes {
                guard spike.atSeconds.isFinite else { continue }
                let frac = min(max(spike.atSeconds / totalSpan, 0), 1)
                let x = plotRect.minX + CGFloat(frac) * plotRect.width
                let rawY = spike.peakDBFS.isFinite ? yForDB(Double(spike.peakDBFS)) : (plotRect.minY + 4)
                let spikeY = min(rawY, plotRect.maxY - 6)
                let isSevere = (spike.deltaAboveFloorDB.isFinite && spike.deltaAboveFloorDB >= 12)
                    || (spike.peakDBFS.isFinite && spike.peakDBFS >= -18)
                let color = isSevere ? WT.tally : WT.warn

                var stem = Path()
                stem.move(to: CGPoint(x: x, y: plotRect.maxY))
                stem.addLine(to: CGPoint(x: x, y: spikeY))
                ctx.stroke(stem, with: .color(color.opacity(0.55)), lineWidth: 1)

                let r: CGFloat = 2.25
                let dotRect = CGRect(x: x - r, y: spikeY - r, width: r * 2, height: r * 2)
                let dotPath = Path(ellipseIn: dotRect)
                ctx.fill(dotPath, with: .color(color))
                ctx.stroke(dotPath, with: .color(WT.base), lineWidth: 0.75)
            }
        }

        // Compact backed numeric tag on the noise-floor line.
        if showFloor {
            let floorText = WT.dbString(snapshot.noiseFloorDBFS)
            var resolved = ctx.resolve(Text(floorText).font(WT.mono(8.5, weight: .medium)))
            resolved.shading = .color(floorColor)
            let measured = resolved.measure(in: CGSize(width: 80, height: 20))
            let boxW = measured.width + 6
            let boxH = measured.height + 2
            if plotRect.width > boxW + 16 {
                let placeAbove = floorY - boxH - 2 >= plotRect.minY
                let boxY = placeAbove ? (floorY - boxH - 2) : (floorY + 2)
                let boxRect = CGRect(x: plotRect.maxX - boxW - 1, y: boxY, width: boxW, height: boxH)
                ctx.fill(
                    Path(roundedRect: boxRect, cornerRadius: 2.5, style: .continuous),
                    with: .color(WT.base.opacity(0.86))
                )
                ctx.draw(resolved, at: CGPoint(x: boxRect.midX, y: boxRect.midY), anchor: .center)
            }
        }
    }
}

// MARK: - 5. Schroeder Energy Decay Chart

struct SchroederDecayChart: View {
    let snapshot: IRSnapshot
    var height: CGFloat = 130

    nonisolated private static let leftPad: CGFloat = 28
    nonisolated private static let rightPad: CGFloat = 10
    nonisolated private static let topPad: CGFloat = 11
    nonisolated private static let bottomPad: CGFloat = 20

    var body: some View {
        ZStack {
            Canvas { ctx, size in
                Self.draw(snapshot: snapshot, in: &ctx, size: size)
            }

            if snapshot.decayCurveDB.isEmpty {
                Text(emptyPrompt)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WT.inkTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(WT.base.opacity(0.88), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .offset(
                        x: (Self.leftPad - Self.rightPad) * 0.5,
                        y: (Self.topPad - Self.bottomPad) * 0.5
                    )
                    .allowsHitTesting(false)
            }
        }
        .frame(height: height)
        .background(WT.base, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Schroeder energy decay curve")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("audio.schroeder_chart")
    }

    private var emptyPrompt: String {
        switch snapshot.phase {
        case .armed:
            snapshot.method == .clap ? "Waiting for clap" : "Armed for sweep"
        case .capturing:
            "Capturing decay…"
        case .analyzing:
            "Analyzing decay…"
        case .failed:
            "No usable decay captured"
        case .idle, .done:
            "No decay curve yet"
        }
    }

    private var accessibilityValue: String {
        guard !snapshot.decayCurveDB.isEmpty else { return emptyPrompt }
        var parts: [String] = []
        if let rt60 = snapshot.rt60Seconds, rt60.isFinite, rt60 > 0 {
            parts.append(String(format: "RT60 %.2fs", rt60))
        }
        if snapshot.decayDurationS.isFinite && snapshot.decayDurationS > 0 {
            parts.append(String(format: "window %.2fs", snapshot.decayDurationS))
        }
        return parts.isEmpty ? "Decay curve plotted from 0 to -60 dB" : parts.joined(separator: ", ")
    }

    nonisolated private static func draw(
        snapshot: IRSnapshot,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        let plotW = size.width - leftPad - rightPad
        let plotH = size.height - topPad - bottomPad
        guard plotW > 8, plotH > 12 else { return }
        let plotRect = CGRect(x: leftPad, y: topPad, width: plotW, height: plotH)

        func yForDB(_ db: Double) -> CGFloat {
            let clamped = min(max(db, -60), 0)
            let t = -clamped / 60.0
            return plotRect.minY + CGFloat(t) * plotRect.height
        }

        let y0 = yForDB(0)
        let y5 = yForDB(-5)
        let y25 = yForDB(-25)
        let y35 = yForDB(-35)
        let y60 = yForDB(-60)

        // Subtle flat T20/T30 evaluation band (-5 to -35 dB).
        let bandRect = CGRect(x: plotRect.minX, y: y5, width: plotRect.width, height: max(0, y35 - y5))
        ctx.fill(Path(bandRect), with: .color(Color.white.opacity(0.03)))

        // Solid boundary hairlines (0 and -60 dB) and dashed T20/T30 region hairlines (-5, -25, -35 dB).
        func strokeHorizontal(_ y: CGFloat, color: Color, style: StrokeStyle) {
            var p = Path()
            p.move(to: CGPoint(x: plotRect.minX, y: y))
            p.addLine(to: CGPoint(x: plotRect.maxX, y: y))
            ctx.stroke(p, with: .color(color), style: style)
        }

        strokeHorizontal(y0, color: WT.hairlineStrong, style: StrokeStyle(lineWidth: 0.5))
        strokeHorizontal(y5, color: WT.inkTertiary.opacity(0.65), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
        strokeHorizontal(y25, color: WT.inkTertiary.opacity(0.45), style: StrokeStyle(lineWidth: 0.75, dash: [2, 3]))
        strokeHorizontal(y35, color: WT.inkTertiary.opacity(0.65), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
        strokeHorizontal(y60, color: WT.hairlineStrong, style: StrokeStyle(lineWidth: 0.5))

        // Left dB tick labels (0, -25, -60).
        let labelFont = WT.mono(8.5, weight: .medium)
        for (text, y) in [("0", y0), ("-25", y25), ("-60", y60)] {
            AudioMeterScale.drawText(
                text,
                in: &ctx,
                at: CGPoint(x: plotRect.minX - 5, y: y),
                anchor: .trailing,
                font: labelFont,
                color: WT.inkTertiary
            )
        }

        // Subtle T20 / T30 region markers along the trailing edge.
        if plotRect.height >= 68 && plotRect.width >= 120 {
            let tagFont = WT.mono(8, weight: .medium)
            let tagColor = WT.inkTertiary.opacity(0.75)
            AudioMeterScale.drawText("T20", in: &ctx, at: CGPoint(x: plotRect.maxX - 2, y: y25 - 2), anchor: .bottomTrailing, font: tagFont, color: tagColor)
            AudioMeterScale.drawText("T30", in: &ctx, at: CGPoint(x: plotRect.maxX - 2, y: y35 - 2), anchor: .bottomTrailing, font: tagFont, color: tagColor)
        }

        // Time axis labels.
        let axisY = plotRect.maxY + 4
        AudioMeterScale.drawText(
            "0s",
            in: &ctx,
            at: CGPoint(x: plotRect.minX, y: axisY),
            anchor: .topLeading,
            font: labelFont,
            color: WT.inkTertiary
        )
        if snapshot.decayDurationS.isFinite && snapshot.decayDurationS > 0 {
            if plotRect.width >= 180 {
                AudioMeterScale.drawText(
                    String(format: "%.2fs", snapshot.decayDurationS * 0.5),
                    in: &ctx,
                    at: CGPoint(x: plotRect.midX, y: axisY),
                    anchor: .top,
                    font: labelFont,
                    color: WT.inkTertiary.opacity(0.8)
                )
            }
            AudioMeterScale.drawText(
                String(format: "%.2fs", snapshot.decayDurationS),
                in: &ctx,
                at: CGPoint(x: plotRect.maxX, y: axisY),
                anchor: .topTrailing,
                font: labelFont,
                color: WT.inkTertiary
            )
        }

        let curve = snapshot.decayCurveDB
        guard !curve.isEmpty else { return }

        // Subtle vertical dashed crossing markers for the -5 / -25 / -35 dB window.
        let f5 = crossingFraction(in: curve, targetDB: -5)
        let f25 = crossingFraction(in: curve, targetDB: -25)
        let f35 = crossingFraction(in: curve, targetDB: -35)

        let vStyle = StrokeStyle(lineWidth: 0.75, dash: [2, 3])
        if let f5 {
            let x = plotRect.minX + f5 * plotRect.width
            let endY = f35 != nil ? y35 : (f25 != nil ? y25 : y35)
            var p = Path()
            p.move(to: CGPoint(x: x, y: y5))
            p.addLine(to: CGPoint(x: x, y: endY))
            ctx.stroke(p, with: .color(WT.inkTertiary.opacity(0.45)), style: vStyle)
        }
        if let f25 {
            let x = plotRect.minX + f25 * plotRect.width
            var p = Path()
            p.move(to: CGPoint(x: x, y: y5))
            p.addLine(to: CGPoint(x: x, y: y25))
            ctx.stroke(p, with: .color(WT.inkTertiary.opacity(0.35)), style: vStyle)
        }
        if let f35 {
            let x = plotRect.minX + f35 * plotRect.width
            var p = Path()
            p.move(to: CGPoint(x: x, y: y5))
            p.addLine(to: CGPoint(x: x, y: y35))
            ctx.stroke(p, with: .color(WT.inkTertiary.opacity(0.45)), style: vStyle)
        }

        // Crisp Schroeder decay curve.
        var path = Path()
        var penDown = false
        var validCount = 0
        var lastPoint: CGPoint?
        let denom = Double(max(curve.count - 1, 1))

        for (index, value) in curve.enumerated() {
            guard !value.isNaN else {
                penDown = false
                continue
            }
            let frac = curve.count > 1 ? CGFloat(Double(index) / denom) : 0
            let pt = CGPoint(x: plotRect.minX + frac * plotRect.width, y: yForDB(Double(value)))
            if penDown {
                path.addLine(to: pt)
            } else {
                path.move(to: pt)
                penDown = true
            }
            lastPoint = pt
            validCount += 1
        }

        ctx.drawLayer { layer in
            layer.clip(to: Path(plotRect.insetBy(dx: -1.5, dy: -1.5)))
            if validCount >= 2 {
                layer.stroke(
                    path,
                    with: .color(WT.ink),
                    style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
                )
            } else if let lastPoint {
                let r: CGFloat = 2
                layer.fill(
                    Path(ellipseIn: CGRect(x: lastPoint.x - r, y: lastPoint.y - r, width: r * 2, height: r * 2)),
                    with: .color(WT.ink)
                )
            }
        }

        // Crisp tiny crossing points on the curve at -5, -25, and -35 dB.
        for (frac, y) in [(f5, y5), (f25, y25), (f35, y35)] {
            guard let frac else { continue }
            let x = plotRect.minX + frac * plotRect.width
            let r: CGFloat = 1.9
            let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            ctx.fill(dot, with: .color(WT.ink))
            ctx.stroke(dot, with: .color(WT.base), lineWidth: 0.75)
        }
    }

    nonisolated private static func crossingFraction(in curve: [Float], targetDB: Double) -> CGFloat? {
        guard curve.count >= 2 else { return nil }
        let denom = Double(curve.count - 1)
        for i in 1..<curve.count {
            let a = Double(curve[i - 1])
            let b = Double(curve[i])
            guard a.isFinite, b.isFinite else { continue }
            if a >= targetDB && b <= targetDB {
                let span = a - b
                let local = span > 1e-6 ? (a - targetDB) / span : 0
                return CGFloat((Double(i - 1) + local) / denom)
            }
        }
        return nil
    }
}

// MARK: - 6. Octave-Band RT60 Bars

struct OctaveRT60Bars: View {
    let octaveRT60: [String: Double]
    var height: CGFloat = 92

    private struct Band: Identifiable, Sendable {
        let key: String
        let label: String
        let spoken: String
        var id: String { key }
    }

    private static let bands: [Band] = [
        Band(key: "250", label: "250", spoken: "250 Hz"),
        Band(key: "500", label: "500", spoken: "500 Hz"),
        Band(key: "1000", label: "1k", spoken: "1 kHz"),
        Band(key: "2000", label: "2k", spoken: "2 kHz"),
        Band(key: "4000", label: "4k", spoken: "4 kHz"),
    ]

    var body: some View {
        let maxVal = Self.bands.compactMap { validValue(for: $0.key) }.max() ?? 0
        let ceiling = max(0.8, maxVal * 1.15)

        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Self.bands) { band in
                let value = validValue(for: band.key)
                let fraction = value.map { min(max($0 / ceiling, 0), 1) }

                VStack(spacing: 4) {
                    Text(value.map(formatSeconds) ?? "—")
                        .font(WT.mono(10.5, weight: .medium))
                        .foregroundStyle(value != nil ? WT.ink : WT.inkTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)

                    Canvas { ctx, size in
                        Self.drawTrack(fraction: fraction, in: &ctx, size: size)
                    }
                    .frame(maxWidth: 52, maxHeight: .infinity)

                    Text(band.label)
                        .font(WT.mono(10, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Octave-band RT60")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("audio.octave_rt60")
    }

    private func validValue(for key: String) -> Double? {
        guard let v = octaveRT60[key], v.isFinite, v > 0 else { return nil }
        return v
    }

    private func formatSeconds(_ value: Double) -> String {
        value >= 10 ? String(format: "%.1fs", value) : String(format: "%.2fs", value)
    }

    private var accessibilityValue: String {
        let entries = Self.bands.compactMap { band -> String? in
            guard let v = validValue(for: band.key) else { return nil }
            return "\(band.spoken) \(formatSeconds(v))"
        }
        return entries.isEmpty ? "No measurements" : entries.joined(separator: ", ")
    }

    nonisolated private static func drawTrack(
        fraction: Double?,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        guard size.width > 1, size.height > 2 else { return }
        let rect = CGRect(origin: .zero, size: size)
        let trackPath = Path(roundedRect: rect, cornerRadius: 4, style: .continuous)

        ctx.drawLayer { layer in
            layer.clip(to: trackPath)
            layer.fill(Path(rect), with: .color(WT.base))

            // Subtle midpoint reference hairline.
            let midY = size.height * 0.5
            var mid = Path()
            mid.move(to: CGPoint(x: 0, y: midY))
            mid.addLine(to: CGPoint(x: size.width, y: midY))
            layer.stroke(mid, with: .color(Color.white.opacity(0.055)), lineWidth: 0.5)

            if let fraction {
                let fillH = min(size.height, max(2, CGFloat(fraction) * size.height))
                let topRadius = min(2.5, fillH * 0.5)
                let fillRect = CGRect(x: 0, y: size.height - fillH, width: size.width, height: fillH + topRadius)
                layer.fill(
                    Path(roundedRect: fillRect, cornerRadius: topRadius, style: .continuous),
                    with: .color(WT.ink)
                )
            }
        }

        let strokePath = Path(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 3.75, style: .continuous)
        ctx.stroke(strokePath, with: .color(WT.hairlineSoft), lineWidth: 0.5)
    }
}
