import SwiftUI
import UIKit
import AVFoundation
import CoreGraphics
import simd

// MARK: - Video Layer

struct InspectorPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?

    final class PlayerHostView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }

        var playerLayer: AVPlayerLayer {
            // Guaranteed by `layerClass`.
            layer as! AVPlayerLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            isOpaque = true
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = UIColor.black.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerHostView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    static func dismantleUIView(_ uiView: PlayerHostView, coordinator: ()) {
        uiView.playerLayer.player = nil
    }
}

// MARK: - Depth

enum DepthPalette: String, CaseIterable, Identifiable, Sendable {
    case turbo
    case grey

    var id: String { rawValue }
    var label: String {
        switch self {
        case .turbo: "Color"
        case .grey: "Gray"
        }
    }
}

private struct DepthRenderKey: Equatable {
    let frameToken: UInt64
    let palette: DepthPalette
    let confidenceOverlay: Bool
}

private struct RenderedDepth: @unchecked Sendable {
    let image: CGImage
}

private enum DepthImageRenderer {
    /// Accurate 6-term polynomial approximation of Google's Turbo colormap (`raw` in `0...1`).
    static func turbo(_ raw: Float) -> (Float, Float, Float) {
        let x = min(max(raw, 0), 1)

        var r: Float = 59.28637943
        r = r * x - 152.94239396
        r = r * x + 132.13108234
        r = r * x - 42.66032258
        r = r * x + 4.61539260
        r = r * x + 0.13572138

        var g: Float = 2.82956984
        g = g * x + 4.27729857
        g = g * x - 14.18503333
        g = g * x + 4.84296658
        g = g * x + 2.19418839
        g = g * x + 0.09140261

        var b: Float = 27.34824973
        b = b * x - 89.90310912
        b = b * x + 110.36276771
        b = b * x - 60.58204836
        b = b * x + 12.64194608
        b = b * x + 0.10667330

        return (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
    }

    /// Maps normalized distance `0` (nearest) ... `1` (farthest) to sRGB `0...1`.
    static func sampleRGB(norm: Float, palette: DepthPalette) -> (Float, Float, Float) {
        let clamped = norm.isFinite ? min(max(norm, 0), 1) : 0
        switch palette {
        case .turbo:
            return turbo(1.0 - clamped)
        case .grey:
            let v = 0.08 + (1.0 - clamped) * 0.92
            return (v, v, v)
        }
    }

    static func render(
        frame: DepthFrameData,
        palette: DepthPalette,
        confidenceOverlay: Bool
    ) -> RenderedDepth? {
        guard !Task.isCancelled else { return nil }
        let w = frame.width
        let h = frame.height
        guard SafeNumber.pixelRange.contains(w), SafeNumber.pixelRange.contains(h) else { return nil }
        let count = w * h
        guard frame.metres.count >= count else { return nil }

        var lo = frame.minM
        var hi = frame.maxM
        if !lo.isFinite || !hi.isFinite || lo <= 0 || hi <= lo {
            var scanMin = Float.greatestFiniteMagnitude
            var scanMax: Float = 0
            for i in 0..<count {
                let d = frame.metres[i]
                if d.isFinite, d > 0 {
                    if d < scanMin { scanMin = d }
                    if d > scanMax { scanMax = d }
                }
            }
            if scanMin.isFinite, scanMax > scanMin {
                lo = scanMin
                hi = scanMax
            } else if scanMin.isFinite, scanMax > 0 {
                lo = max(0.01, scanMin * 0.9)
                hi = scanMax * 1.1
            } else {
                lo = 0.2
                hi = 5.0
            }
        }
        let span = hi - lo
        let invSpan: Float = (span.isFinite && span > 1e-6) ? (1.0 / span) : 0.0

        var bytes = [UInt8](repeating: 0, count: count * 4)
        let hasConf = (frame.confidence?.count ?? 0) >= count

        let completed: Bool = frame.metres.withUnsafeBufferPointer { mBuf in
            bytes.withUnsafeMutableBufferPointer { outBuf in
                if hasConf, let conf = frame.confidence {
                    return conf.withUnsafeBufferPointer { cBuf in
                        fillPixels(
                            metres: mBuf,
                            confidence: cBuf,
                            out: outBuf,
                            width: w,
                            height: h,
                            lo: lo,
                            invSpan: invSpan,
                            palette: palette,
                            confidenceOverlay: confidenceOverlay
                        )
                    }
                } else {
                    return fillPixels(
                        metres: mBuf,
                        confidence: nil,
                        out: outBuf,
                        width: w,
                        height: h,
                        lo: lo,
                        invSpan: invSpan,
                        palette: palette,
                        confidenceOverlay: false
                    )
                }
            }
        }

        guard completed, !Task.isCancelled else { return nil }

        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let cgImage = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return RenderedDepth(image: cgImage)
    }

    private static func fillPixels(
        metres: UnsafeBufferPointer<Float>,
        confidence: UnsafeBufferPointer<UInt8>?,
        out: UnsafeMutableBufferPointer<UInt8>,
        width: Int,
        height: Int,
        lo: Float,
        invSpan: Float,
        palette: DepthPalette,
        confidenceOverlay: Bool
    ) -> Bool {
        guard let mBase = metres.baseAddress, let oBase = out.baseAddress else { return false }
        let cBase = confidence?.baseAddress

        for y in 0..<height {
            if (y & 63) == 0, Task.isCancelled { return false }
            let rowStart = y * width
            for x in 0..<width {
                let i = rowStart + x
                let o = i * 4
                let d = mBase[i]
                guard d.isFinite, d > 0 else {
                    oBase[o] = 0
                    oBase[o + 1] = 0
                    oBase[o + 2] = 0
                    oBase[o + 3] = 255
                    continue
                }

                let rawNorm = (d - lo) * invSpan
                let norm = rawNorm.isFinite ? rawNorm : 0.5
                var (r, g, b) = sampleRGB(norm: norm, palette: palette)

                if confidenceOverlay, let cBase {
                    let c = cBase[i]
                    if c == 0 {
                        let t: Float = ((x + y) & 3) == 0 ? 0.62 : 0.36
                        r += (1.0 - r) * t
                        g += (0.270588 - g) * t
                        b += (0.227451 - b) * t
                    } else if c == 1 {
                        let t: Float = 0.24
                        r += (1.0 - r) * t
                        g += (0.839216 - g) * t
                        b += (0.039216 - b) * t
                    }
                }

                let sr = r.isFinite ? min(max(r, 0), 1) : 0
                let sg = g.isFinite ? min(max(g, 0), 1) : 0
                let sb = b.isFinite ? min(max(b, 0), 1) : 0
                oBase[o] = UInt8((sr * 255.0).rounded())
                oBase[o + 1] = UInt8((sg * 255.0).rounded())
                oBase[o + 2] = UInt8((sb * 255.0).rounded())
                oBase[o + 3] = 255
            }
        }
        return true
    }
}

/// One depth stream, drawn at the playback time. Touch the picture to read a distance.
/// Give it a new identity for each stream so no frame from another stream can appear.
struct InspectorDepthPane: View {
    let store: WitnessStore
    let stream: DepthStreamRef
    let currentTime: Double
    let duration: Double
    let videos: [VideoStreamRef]
    let palette: DepthPalette
    let showsConfidence: Bool

    @State private var frame: DepthFrameData?
    @State private var frameToken: UInt64 = 0
    @State private var rendered: RenderedDepth?
    @State private var loadFailed = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: UInt64 = 0
    @State private var pendingIndex: Int?
    @State private var loadedIndex: Int?
    @State private var probePoint: CGPoint?
    @GestureState private var isDraggingProbe = false

    private var targetIndex: Int {
        guard stream.frameCount > 0, SafeNumber.countRange.contains(stream.frameCount),
              currentTime.isFinite, duration.isFinite else { return 0 }
        let fraction = min(max(currentTime / max(duration, 0.001), 0), 1)
        return Int((fraction * Double(stream.frameCount - 1)).rounded())
    }

    private var renderKey: DepthRenderKey {
        DepthRenderKey(frameToken: frameToken, palette: palette, confidenceOverlay: showsConfidence)
    }

    var body: some View {
        GeometryReader { geo in
            viewport(in: geo.size)
        }
        .onAppear { requestFrame(targetIndex) }
        .onChange(of: targetIndex) { _, index in requestFrame(index) }
        .onDisappear { cancelFrameLoad() }
        .task(id: renderKey) { await renderCurrentFrame() }
    }

    private func viewport(in size: CGSize) -> some View {
        let rotation = rotationDegrees(for: stream)
        let isQuarterTurn = rotation == 90 || rotation == 270
        let rawWidth = frame?.width ?? stream.width
        let rawHeight = frame?.height ?? stream.height
        let width = isQuarterTurn ? rawHeight : rawWidth
        let height = isQuarterTurn ? rawWidth : rawHeight
        let aspect: CGFloat = width > 0 && height > 0
            ? CGFloat(width) / CGFloat(height)
            : (isQuarterTurn ? 3.0 / 4.0 : 4.0 / 3.0)
        let fitted = ViewfinderGeometry.fittedRect(in: size, aspect: aspect, fill: false)

        return ZStack {
            Color.clear
            if let rendered {
                Image(
                    decorative: rendered.image,
                    scale: 1.0,
                    orientation: Self.imageOrientation(forClockwiseDegrees: rotation)
                )
                .interpolation(.none)
                .resizable()
                .frame(width: fitted.width, height: fitted.height)
                .position(x: fitted.midX, y: fitted.midY)

                if let probePoint, frame != nil {
                    DepthCrosshair()
                        .position(
                            x: fitted.minX + probePoint.x * fitted.width,
                            y: fitted.minY + probePoint.y * fitted.height
                        )
                        .allowsHitTesting(false)
                }
            } else if loadFailed || stream.frameCount == 0 {
                Text("Depth can’t be shown")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(.rect)
        .gesture(probeGesture(in: fitted))
        .onChange(of: isDraggingProbe) { _, dragging in
            if dragging { WT.hapticSelect() }
        }
        .overlay(alignment: probeIsNearTop(in: size, fitted: fitted) ? .bottom : .top) {
            if let probePoint, let frame,
               let sample = frame.depth(atNormalized: Self.unrotateNormalizedPoint(probePoint, clockwiseDegrees: rotation)) {
                probeReadout(metres: sample.metres, confidence: sample.confidence)
                    .padding(8)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Depth picture. Touch to measure a distance.")
        .accessibilityIdentifier("inspector.depth.canvas")
    }

    private func probeGesture(in fitted: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($isDraggingProbe) { value, state, _ in
                guard frame != nil, !state else { return }
                state = ViewfinderGeometry.normalizedPoint(for: value.startLocation, in: fitted) != nil
            }
            .onChanged { value in
                guard frame != nil, fitted.width > 1, fitted.height > 1 else { return }
                guard ViewfinderGeometry.normalizedPoint(for: value.startLocation, in: fitted) != nil else {
                    probePoint = nil
                    return
                }
                probePoint = CGPoint(
                    x: min(max((value.location.x - fitted.minX) / fitted.width, 0), 1),
                    y: min(max((value.location.y - fitted.minY) / fitted.height, 0), 1)
                )
            }
    }

    private func probeIsNearTop(in size: CGSize, fitted: CGRect) -> Bool {
        guard let probePoint, size.height > 1 else { return false }
        return fitted.minY + probePoint.y * fitted.height < size.height * 0.28
    }

    private func probeReadout(metres: Float, confidence: UInt8?) -> some View {
        let isValid = metres.isFinite && metres > 0
        var text = "No distance here"
        if isValid {
            let distance = Double(metres)
            text = "\(Formatters.distance(distance)) · \(Formatters.distance(distance, imperial: true))"
            if confidence == 0 { text += " · Low confidence" }
        }

        return Button {
            probePoint = nil
        } label: {
            HStack(spacing: 8) {
                Text(text)
                    .monospacedDigit()
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .frame(minHeight: 30)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(text)
        .accessibilityHint("Clears the measurement")
        .accessibilityIdentifier("inspector.depth.probe_readout")
    }

    private func rotationDegrees(for stream: DepthStreamRef) -> Int {
        let id = stream.id.lowercased()
        let matched: VideoStreamRef? = {
            if id.hasPrefix("scan/") || id.contains("scan") {
                return videos.first { $0.id == "scan" }
                    ?? videos.first { $0.id == "back" }
                    ?? videos.first { $0.id == "room" }
            }
            if id.contains("face") {
                return videos.first { $0.id == "face" }
            }
            if id.contains("room") {
                return videos.first { $0.id == "room" }
                    ?? videos.first { $0.id == "back" }
            }
            if id.contains("back") {
                return videos.first { $0.id == "back" }
                    ?? videos.first { $0.id == "room" }
            }
            return videos.first(where: \.isMain) ?? videos.first
        }()
        let raw = matched?.rotation ?? Self.infoRotation(for: stream) ?? 0
        switch ((raw % 360) + 360) % 360 {
        case 90: return 90
        case 180: return 180
        case 270: return 270
        default: return 0
        }
    }

    /// Reads `cameras[role].rotation` from the sibling `info.json` (e.g. `take/info.json`)
    /// when a depth stream was recorded without a matching `.mov` video stream.
    private static func infoRotation(for stream: DepthStreamRef) -> Int? {
        let infoURL = stream.binURL.deletingLastPathComponent().appending(path: "info.json")
        guard let info = SafeJSON.readDictionary(from: infoURL) else { return nil }
        let id = stream.id.lowercased()
        let roles: [String]
        if id.hasPrefix("scan/") || id.contains("scan") {
            roles = ["scan", "back", "room"]
        } else if id.contains("face") {
            roles = ["face"]
        } else if id.contains("room") {
            roles = ["room", "back"]
        } else if id.contains("back") {
            roles = ["back", "room"]
        } else {
            roles = ["back", "room", "face"]
        }
        if let cameras = info["cameras"] as? [String: [String: Any]] {
            for role in roles {
                if let rot = (cameras[role]?["rotation"] as? NSNumber)?.intValue {
                    return rot
                }
            }
        }
        return (info["rotation"] as? NSNumber)?.intValue
    }

    private static func imageOrientation(forClockwiseDegrees deg: Int) -> Image.Orientation {
        switch deg {
        case 90: .right
        case 180: .down
        case 270: .left
        default: .up
        }
    }

    private static func unrotateNormalizedPoint(_ p: CGPoint, clockwiseDegrees deg: Int) -> CGPoint {
        let x = min(max(p.x, 0), 1)
        let y = min(max(p.y, 0), 1)
        switch deg {
        case 90: return CGPoint(x: y, y: 1.0 - x)
        case 180: return CGPoint(x: 1.0 - x, y: 1.0 - y)
        case 270: return CGPoint(x: 1.0 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }

    private func cancelFrameLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        pendingIndex = nil
    }

    /// Loads one frame at a time and always finishes on the newest one asked for, so scrubbing never queues up.
    private func requestFrame(_ index: Int) {
        guard stream.frameCount > 0 else {
            loadFailed = true
            return
        }
        if loadedIndex == index, loadTask == nil { return }
        pendingIndex = index
        guard loadTask == nil else { return }

        loadGeneration &+= 1
        let generation = loadGeneration
        loadTask = Task {
            defer {
                if loadGeneration == generation { loadTask = nil }
            }
            while !Task.isCancelled, loadGeneration == generation, let next = pendingIndex {
                pendingIndex = nil
                if loadedIndex == next { continue }
                let loaded = await store.backend?.loadDepthFrame(stream: stream, index: next)
                guard !Task.isCancelled, loadGeneration == generation else { return }
                if let loaded {
                    frame = loaded
                    loadedIndex = next
                    loadFailed = false
                    frameToken &+= 1
                } else if frame == nil {
                    loadFailed = true
                }
            }
        }
    }

    private func renderCurrentFrame() async {
        guard let frame else { return }
        let token = frameToken
        let palette = palette
        let overlay = showsConfidence
        let work = Task.detached(priority: .userInitiated) {
            DepthImageRenderer.render(frame: frame, palette: palette, confidenceOverlay: overlay)
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, frameToken == token, let result else { return }
        rendered = result
    }
}

private struct DepthCrosshair: View {
    var body: some View {
        Canvas { ctx, size in
            let cx = size.width * 0.5
            let cy = size.height * 0.5
            let gap: CGFloat = 4
            let arm: CGFloat = 11

            var lines = Path()
            lines.move(to: CGPoint(x: cx - arm, y: cy))
            lines.addLine(to: CGPoint(x: cx - gap, y: cy))
            lines.move(to: CGPoint(x: cx + gap, y: cy))
            lines.addLine(to: CGPoint(x: cx + arm, y: cy))
            lines.move(to: CGPoint(x: cx, y: cy - arm))
            lines.addLine(to: CGPoint(x: cx, y: cy - gap))
            lines.move(to: CGPoint(x: cx, y: cy + gap))
            lines.addLine(to: CGPoint(x: cx, y: cy + arm))

            let ring = Path(ellipseIn: CGRect(x: cx - gap, y: cy - gap, width: gap * 2, height: gap * 2))

            ctx.stroke(lines, with: .color(.black.opacity(0.75)), lineWidth: 2.5)
            ctx.stroke(ring, with: .color(.black.opacity(0.75)), lineWidth: 2.2)
            ctx.stroke(lines, with: .color(WT.ink), lineWidth: 1.2)
            ctx.stroke(ring, with: .color(WT.ink), lineWidth: 1.0)
        }
        .frame(width: 26, height: 26)
    }
}

// MARK: - Sound

/// Plays one sound file at a time for the Preview tab.
@MainActor
@Observable
final class InspectorSoundPlayer {
    private(set) var trackID: String?
    private(set) var time: Double = 0
    private(set) var isPlaying = false
    private(set) var problem: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var resumesAfterScrub = false
    @ObservationIgnored private weak var store: WitnessStore?

    private static let owner = "audioPane"

    /// Makes a track current without playing it.
    func select(_ track: AudioTrackRef, store: WitnessStore) {
        self.store = store
        guard trackID != track.id else { return }
        stop()
        trackID = track.id
        time = 0
    }

    func toggle(_ track: AudioTrackRef, store: WitnessStore) {
        if isPlaying, trackID == track.id {
            pause()
        } else {
            select(track, store: store)
            play(track)
        }
    }

    func pause() {
        poll?.cancel()
        poll = nil
        player?.pause()
        isPlaying = false
        InspectorPlaybackAudioSession.deactivate(owner: Self.owner, store: store)
    }

    func stop() {
        pause()
        player?.stop()
        player = nil
        problem = nil
        resumesAfterScrub = false
    }

    func scrub(to seconds: Double) {
        if isPlaying {
            pause()
            resumesAfterScrub = true
        }
        seek(to: seconds)
    }

    func endScrub(at seconds: Double, track: AudioTrackRef) {
        seek(to: seconds)
        guard resumesAfterScrub else { return }
        resumesAfterScrub = false
        play(track)
    }

    func seek(to seconds: Double) {
        time = max(0, seconds)
        guard let player, player.duration > 0 else { return }
        time = min(time, player.duration)
        player.currentTime = min(time, max(0, player.duration - 0.01))
    }

    private func play(_ track: AudioTrackRef) {
        guard let store else { return }
        problem = nil
        guard InspectorPlaybackAudioSession.activate(owner: Self.owner, store: store) else {
            problem = "Stop recording to play this."
            return
        }
        if player == nil {
            guard let made = try? AVAudioPlayer(contentsOf: track.url), made.prepareToPlay() else {
                fail(track)
                return
            }
            player = made
        }
        guard let player else { return }
        if time >= player.duration - 0.05 { time = 0 }
        player.currentTime = min(time, max(0, player.duration - 0.01))
        guard player.play() else {
            self.player = nil
            fail(track)
            return
        }
        isPlaying = true
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player else { return }
                guard player.isPlaying else {
                    // The player rewinds itself at the end.
                    self.time = player.currentTime < 0.05 ? 0 : player.currentTime
                    self.pause()
                    return
                }
                self.time = player.currentTime
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func fail(_ track: AudioTrackRef) {
        problem = track.channels > 2
            ? "Surround sound can’t play here. Export it to listen."
            : "This sound can’t be played."
        InspectorPlaybackAudioSession.deactivate(owner: Self.owner, store: store)
    }
}

/// A big waveform for one sound, or the front and back microphones together.
struct InspectorSoundPane: View {
    let tracks: [AudioTrackRef]
    let names: [String: String]
    let selectedID: String
    let waveforms: [String: WaveformData]
    let failedIDs: Set<String>
    let player: InspectorSoundPlayer
    let duration: Double
    let onScrub: (Double) -> Void

    private var lanes: [WaveformLane] {
        tracks.map { track in
            WaveformLane(
                id: track.id,
                tag: tracks.count > 1 ? names[track.id] : nil,
                waveform: waveforms[track.id],
                duration: waveforms[track.id]?.durationSeconds ?? track.durationSeconds,
                isHighlighted: track.id == selectedID,
                isLoading: waveforms[track.id] == nil && !failedIDs.contains(track.id),
                isFailed: failedIDs.contains(track.id)
            )
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            WaveformCanvasView(lanes: lanes, totalDuration: duration, playTime: player.time, onScrub: onScrub)
                .frame(maxHeight: tracks.count > 1 ? 340 : 220)
                .accessibilityIdentifier("inspector.audio.waveform")
            if let problem = player.problem {
                Text(problem)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(16)
        .frame(maxWidth: 760, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }
}

private struct WaveformLane: Identifiable {
    let id: String
    let tag: String?
    let waveform: WaveformData?
    let duration: Double
    let isHighlighted: Bool
    let isLoading: Bool
    let isFailed: Bool
}

private struct WaveformCanvasView: View {
    let lanes: [WaveformLane]
    let totalDuration: Double
    let playTime: Double
    let onScrub: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let safeTotal = max(totalDuration, 0.001)
            let progress = min(max(playTime / safeTotal, 0), 1)

            ZStack {
                Canvas { ctx, size in
                    guard size.width > 1, size.height > 1, !lanes.isEmpty else { return }
                    let laneH = size.height / CGFloat(lanes.count)

                    // Subtle played-region wash.
                    let headX = CGFloat(progress) * size.width
                    if headX > 0.5 {
                        ctx.fill(
                            Path(CGRect(x: 0, y: 0, width: headX, height: size.height)),
                            with: .color(WT.ink.opacity(0.05))
                        )
                    }

                    for (laneIdx, lane) in lanes.enumerated() {
                        let top = CGFloat(laneIdx) * laneH
                        let midY = top + laneH * 0.5
                        let padY: CGFloat = lane.tag != nil ? 12 : 6
                        let halfAmp = max(4, laneH * 0.5 - padY)

                        // Zero-crossing hairline.
                        var zero = Path()
                        zero.move(to: CGPoint(x: 0, y: midY))
                        zero.addLine(to: CGPoint(x: size.width, y: midY))
                        ctx.stroke(zero, with: .color(WT.hairlineSoft), lineWidth: 0.5)

                        if laneIdx > 0 {
                            var sep = Path()
                            sep.move(to: CGPoint(x: 0, y: top))
                            sep.addLine(to: CGPoint(x: size.width, y: top))
                            ctx.stroke(sep, with: .color(WT.hairline), lineWidth: 0.5)
                        }

                        if let wave = lane.waveform, !wave.peaks.isEmpty {
                            let ratio = lane.duration > 0 ? min(max(lane.duration / safeTotal, 0.01), 1.0) : 1.0
                            let activeW = size.width * CGFloat(ratio)
                            let n = wave.peaks.count
                            let step = activeW / CGFloat(n)
                            let barW = max(1.0, step * 0.72)

                            var peakPath = Path()
                            var rmsPath = Path()
                            for i in 0..<n {
                                let rawP = wave.peaks[i]
                                let p = rawP.isFinite ? min(max(abs(CGFloat(rawP)), 0), 1) : 0
                                let rawR = i < wave.rms.count ? wave.rms[i] : 0
                                let r = rawR.isFinite ? min(max(abs(CGFloat(rawR)), 0), p) : 0
                                let x = CGFloat(i) * step + (step - barW) * 0.5
                                let ph = max(0.75, p * halfAmp)
                                peakPath.addRect(CGRect(x: x, y: midY - ph, width: barW, height: ph * 2))
                                if r > 0.002 {
                                    let rh = max(0.75, r * halfAmp)
                                    rmsPath.addRect(CGRect(x: x, y: midY - rh, width: barW, height: rh * 2))
                                }
                            }

                            let peakAlpha = lane.isHighlighted ? 0.45 : 0.24
                            let rmsAlpha = lane.isHighlighted ? 0.92 : 0.52
                            ctx.fill(peakPath, with: .color(WT.ink.opacity(peakAlpha)))
                            ctx.fill(rmsPath, with: .color(WT.ink.opacity(rmsAlpha)))

                            // Detected sync-offset ticks.
                            if !wave.detectedSyncOffsetsS.isEmpty {
                                var ticks = Path()
                                var caps = Path()
                                for offset in wave.detectedSyncOffsetsS where offset.isFinite && offset >= 0 && offset <= safeTotal {
                                    let tx = CGFloat(offset / safeTotal) * size.width
                                    ticks.move(to: CGPoint(x: tx, y: top + 1))
                                    ticks.addLine(to: CGPoint(x: tx, y: top + laneH - 1))
                                    caps.addRect(CGRect(x: tx - 2, y: top + 1, width: 4, height: 3))
                                }
                                ctx.stroke(ticks, with: .color(WT.warn), lineWidth: 1.0)
                                ctx.fill(caps, with: .color(WT.warn))
                            }
                        } else if lane.isFailed {
                            let msg = Text("Waveform unavailable")
                                .font(.system(size: 11))
                                .foregroundStyle(WT.inkTertiary)
                            ctx.draw(msg, at: CGPoint(x: size.width * 0.5, y: midY), anchor: .center)
                        }

                        if let tag = lane.tag {
                            let label = Text(tag)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(lane.isHighlighted ? WT.ink : WT.inkTertiary)
                            ctx.draw(label, at: CGPoint(x: 10, y: top + 12), anchor: .leading)
                        }
                    }

                    // 1.5 pt playhead line.
                    let clampedX = min(max(headX, 0.75), size.width - 0.75)
                    var head = Path()
                    head.move(to: CGPoint(x: clampedX, y: 0))
                    head.addLine(to: CGPoint(x: clampedX, y: size.height))
                    ctx.stroke(head, with: .color(WT.ink), lineWidth: 1.5)
                }

                if lanes.allSatisfy({ $0.waveform == nil }) && lanes.contains(where: \.isLoading) {
                    ProgressView()
                        .tint(WT.ink)
                        .controlSize(.small)
                }
            }
            .background(WT.base, in: .rect(cornerRadius: 16, style: .continuous))
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(coordinateSpace: .local)
                    .onEnded { value in
                        guard geo.size.width > 1 else { return }
                        let frac = min(max(Double(value.location.x / geo.size.width), 0), 1)
                        onScrub(frac * safeTotal)
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .local)
                    .onChanged { value in
                        guard geo.size.width > 1,
                              abs(value.translation.width) > abs(value.translation.height) else { return }
                        let frac = min(max(Double(value.location.x / geo.size.width), 0), 1)
                        onScrub(frac * safeTotal)
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio waveform")
            .accessibilityValue("\(Formatters.duration(playTime, showTenths: true)) of \(Formatters.duration(safeTotal, showTenths: true))")
            .accessibilityAdjustableAction { direction in
                let step = max(0.5, safeTotal * 0.05)
                switch direction {
                case .increment: onScrub(min(safeTotal, playTime + step))
                case .decrement: onScrub(max(0, playTime - step))
                @unknown default: break
                }
            }
        }
    }
}

/// Coordinates `AVAudioSession` `.playback` switching across Inspector video and audio panes
/// without clobbering active captures or a capture session already restored by `resumeFromModal()`.
@MainActor
enum InspectorPlaybackAudioSession {
    private struct Saved: @unchecked Sendable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        let preferredInput: AVAudioSessionPortDescription?
    }

    private static let audioQueue = DispatchQueue(label: "anomaly.witness.inspector.audio", qos: .userInitiated)
    nonisolated(unsafe) private static var saved: Saved?
    nonisolated(unsafe) private static var isPlaybackActive = false
    private static var activeOwners: Set<String> = []

    static func isCaptureActive(_ store: WitnessStore) -> Bool {
        store.phase.isActivelyRecording
            || store.isRecordingWildTrack
            || store.irSnapshot.phase == .armed
            || store.irSnapshot.phase == .capturing
            || store.irSnapshot.phase == .analyzing
    }

    @discardableResult
    static func activate(owner: String, store: WitnessStore?) -> Bool {
        if let store, isCaptureActive(store) { return false }
        activeOwners.insert(owner)
        // Defer AVAudioSession IPC off @MainActor and skip if a capture session is still tearing down.
        let canSwitchNow = store.map { $0.sessionOwner == SessionOwner.none } ?? true
        guard canSwitchNow else { return true }
        audioQueue.async {
            let session = AVAudioSession.sharedInstance()
            if saved == nil, session.category != .playback {
                // Never restore FOA's private AVAudioSessionModeSpatialCapture after playback;
                // AVCaptureSession re-enters it automatically on resume.
                let safeMode: AVAudioSession.Mode = (session.mode.rawValue == "AVAudioSessionModeSpatialCapture")
                    ? .videoRecording
                    : session.mode
                saved = Saved(
                    category: session.category,
                    mode: safeMode,
                    options: session.categoryOptions,
                    preferredInput: session.preferredInput
                )
            }
            let needsCat = session.category != .playback || session.mode != .default
            if needsCat {
                try? session.setCategory(.playback, mode: .default, options: [])
            }
            if needsCat || !isPlaybackActive {
                try? session.setActive(true)
                isPlaybackActive = true
            }
        }
        return true
    }

    /// Releases an owner without flipping back to `.playAndRecord` on every pause;
    /// `restoreIfNeeded(store:)` restores when the Inspector sheet dismisses.
    static func deactivate(owner: String, store: WitnessStore?) {
        _ = store
        activeOwners.remove(owner)
    }

    static func restoreIfNeeded(store: WitnessStore?) {
        activeOwners.removeAll()
        if let store, isCaptureActive(store) || store.sessionOwner != .none {
            audioQueue.async {
                saved = nil
                isPlaybackActive = false
            }
            return
        }
        audioQueue.async {
            isPlaybackActive = false
            guard let previous = saved else { return }
            saved = nil
            let session = AVAudioSession.sharedInstance()
            // If resumeFromModal() already reapplied the capture audio session, do not overwrite it.
            guard session.category == .playback else { return }
            try? session.setCategory(previous.category, mode: previous.mode, options: previous.options)
            if let input = previous.preferredInput {
                try? session.setPreferredInput(input)
            }
        }
    }
}

// MARK: - Plain Names

/// People never see stream names such as "room" or "take/face_depth".
enum InspectorNames {
    static func camera(_ role: String) -> String {
        switch role {
        case "face": "Front Camera"
        case "back": "Back Camera"
        case "room": "Room Camera"
        case "scan": "Scan Video"
        default: sentenceCaseSnake(role)
        }
    }

    static func depth(_ stream: DepthStreamRef, among streams: [DepthStreamRef]) -> String {
        guard streams.count > 1 else { return "Depth" }
        switch stream.id {
        case "take/face_depth": return "Front Depth"
        case "take/room_depth": return "Room Depth"
        case "scan/room_depth": return "Scan Depth"
        default: return stream.label
        }
    }

    /// Names every sound, numbering the ones that would read the same.
    static func sounds(_ tracks: [AudioTrackRef]) -> [String: String] {
        let bases = tracks.map { (id: $0.id, name: sound($0)) }
        let totals = Dictionary(grouping: bases, by: \.name).mapValues(\.count)
        var used: [String: Int] = [:]
        var names: [String: String] = [:]
        for base in bases {
            if totals[base.name, default: 0] > 1 {
                used[base.name, default: 0] += 1
                names[base.id] = "\(base.name) \(used[base.name, default: 1])"
            } else {
                names[base.id] = base.name
            }
        }
        return names
    }

    private static func sound(_ track: AudioTrackRef) -> String {
        switch track.role {
        case "front": "Front Microphone"
        case "back": "Back Microphone"
        case "foa": "Surround Sound"
        case "stereo": "Stereo Sound"
        case "external": "External Microphone"
        case "room_tone": "Room Tone"
        case "wild": "Wild Track"
        case "ir": "Room Echo"
        case "mov": "Camera Sound"
        default: track.label
        }
    }

    /// Used at the start of a sentence: "Room camera missed 4 frames".
    static func stream(_ raw: String) -> String {
        switch raw {
        case "face": "Front camera"
        case "back": "Back camera"
        case "room": "Room camera"
        case "scan": "Scan video"
        case "face_depth": "Front depth"
        case "room_depth": "Room depth"
        case "audio": "Sound"
        default: sentenceCaseSnake(raw.replacingOccurrences(of: "/", with: "_"))
        }
    }

    static func color(_ space: ColorDescriptor.Space) -> String {
        switch space {
        case .appleLog: "Apple Log"
        case .appleLog2: "Apple Log 2"
        case .hlgBT2020: "HDR (HLG)"
        case .pqBT2020: "HDR (PQ)"
        case .p3D65: "Display P3"
        case .rec709: "Rec.709"
        case .linear: "Linear"
        }
    }
}

// MARK: - Health in plain words

/// Older recordings store engineering terms, so every problem is worded from its code instead.
enum PlainHealth {
    static let good = "No problems found"
    /// The clean summary as stored in recordings.
    private static let storedGood = "Good take. No problems found."

    static func summary(_ raw: String, grade: HealthGrade) -> String {
        if grade == .clean || raw == "All streams intact" || raw == storedGood { return good }
        if raw.contains("dropped frame"), let count = firstNumber(in: raw) { return "Missed \(frames(count))" }
        return raw.isEmpty ? "This take has a problem." : raw
    }

    static func title(_ issue: HealthIssue, stats: [StreamDropStats]) -> String {
        let source = issue.stream.map(InspectorNames.stream) ?? "Second camera"
        switch issue.code {
        case "dropped_frames":
            let counted = stats.first { $0.stream == issue.stream }.flatMap { stat -> Int? in
                guard SafeNumber.countRange.contains(stat.droppedFrames),
                      SafeNumber.countRange.contains(stat.thermalShed) else { return nil }
                return max(0, stat.droppedFrames - stat.thermalShed)
            }
            guard let count = counted.flatMap({ $0 > 0 ? $0 : nil }) ?? firstNumber(in: issue.title) else {
                return "\(source) missed some frames"
            }
            return "\(source) missed \(frames(count))"
        case "thermal_shed": return "\(source) paused to keep the iPhone cool"
        case "silent_audio": return "No sound recorded"
        case "clipped_audio": return "Sound was too loud"
        case "identical_hw_mux": return "Front and back mics recorded the same sound"
        case "exposure_shift": return "Exposure changed during the take"
        case "tracking_loss": return "Camera tracking was weak"
        case "motion_smear": return "Fast movement blurred some frames"
        case "room_tone_spike": return "A noise interrupted the room tone"
        case "recovered_orphan":
            return issue.severity == .error
                ? "Recording ended early and may be incomplete"
                : "Recovered after an interruption"
        case "manifest_mismatch": return "Some files have changed"
        case "finalize_failed": return "Video didn’t finish saving"
        case "zero_frames": return "No video was recorded"
        case "write_error": return "Some data wasn’t saved"
        default: return issue.title
        }
    }

    private static func frames(_ count: Int) -> String {
        count == 1 ? "1 frame" : "\(count) frames"
    }

    private static func firstNumber(in text: String) -> Int? {
        text.split { !$0.isNumber }.first.flatMap { Int($0) }.flatMap { SafeNumber.int($0, in: SafeNumber.countRange) }
    }
}

// MARK: - Camera facts

/// The eight things worth knowing about each camera, formatted for people. Everything else about a
/// camera stays in its files.
struct CameraFacts: Identifiable {
    struct Row: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    let id: String
    let rows: [Row]
    var name: String { InspectorNames.camera(id) }

    static func all(in detail: RecordingDetail) -> [CameraFacts] {
        let filmed = detail.videos.map(\.id)
        let others = detail.cameraMetadata.keys.filter { !filmed.contains($0) }.sorted()
        return (filmed + others)
            .map { CameraFacts(role: $0, detail: detail) }
            .filter { !$0.rows.isEmpty }
    }

    private init(role: String, detail: RecordingDetail) {
        let raw = detail.cameraMetadata[role] ?? [:]
        let video = detail.videos.first { $0.id == role }
        func number(_ key: String) -> Double? {
            guard let value = raw[key].flatMap(Double.init), value.isFinite, value > 0 else { return nil }
            return value
        }

        var rows: [Row] = []
        func add(_ label: String, _ value: String?) {
            if let value { rows.append(Row(label: label, value: value)) }
        }

        add("Camera", raw["type"].map { Self.device($0, isFront: role == "face") })

        let width = video?.width ?? number("width").flatMap { Int(exactly: $0.rounded(.towardZero)) } ?? 0
        let height = video?.height ?? number("height").flatMap { Int(exactly: $0.rounded(.towardZero)) } ?? 0
        if SafeNumber.pixelRange.contains(width), SafeNumber.pixelRange.contains(height) {
            add("Resolution", "\(width) × \(height)")
        }

        let rate = video.map(\.fps) ?? number("fps") ?? 0
        add("Frame Rate", SafeNumber.fpsRange.contains(rate) ? "\(Setup.Camera.formatFPS(rate)) fps" : nil)

        let space = video?.colorSpace ?? raw["color_space"].flatMap(ColorDescriptor.Space.init(rawValue:))
        add("Color", space.map(InspectorNames.color))

        add("Shutter", number("exposure").flatMap { seconds in
            guard SafeNumber.secondsRange.contains(seconds) else { return nil }
            if seconds >= 0.5 { return String(format: "%.1f s", seconds) }
            return SafeNumber.int(1 / seconds, in: 1...100_000_000).map { "1/\($0) s" }
        })
        add("ISO", number("iso").flatMap { SafeNumber.int($0, in: 1...10_000_000) }.map { "\($0)" })
        add("White Balance", number("kelvin").flatMap { SafeNumber.int($0, in: 1...100_000) }.map { "\($0) K" })

        let lens = [
            number("focal_length_35mm").flatMap { SafeNumber.int($0, in: 1...65_536) }.map { "\($0) mm" },
            number("fstop").map { String(format: "ƒ/%.1f", $0) },
        ].compactMap { $0 }
        add("Lens", lens.isEmpty ? nil : lens.joined(separator: " · "))

        id = role
        self.rows = rows
    }

    private static func device(_ type: String, isFront: Bool) -> String {
        let side = isFront ? "Front" : "Back"
        let known = [
            ("TrueDepth", "TrueDepth"), ("LiDAR", "LiDAR"), ("UltraWide", "Ultra Wide"),
            ("Telephoto", "Telephoto"), ("Wide", "Wide"),
        ]
        guard let lens = known.first(where: { type.localizedCaseInsensitiveContains($0.0) }) else { return side }
        return "\(side) (\(lens.1))"
    }
}

// MARK: - Notes

/// Holds the note being typed and saves it shortly after typing stops. It outlives tab changes and
/// pushed screens, so nothing typed is ever lost or replaced by an older copy.
@MainActor
@Observable
final class InspectorNotes {
    var text = "" {
        didSet { if text != oldValue, text != saved { scheduleSave() } }
    }

    @ObservationIgnored private var saved = ""
    @ObservationIgnored private var bundle: RecordingBundle?
    @ObservationIgnored private weak var store: WitnessStore?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?

    func load(_ bundle: RecordingBundle, store: WitnessStore) {
        guard self.bundle?.id != bundle.id else { return }
        flush()
        self.bundle = bundle
        self.store = store
        saved = bundle.notes
        text = bundle.notes
    }

    func flush() {
        pending?.cancel()
        pending = nil
        // A deleted recording must not be brought back by a late save.
        guard text != saved, let bundle, let store,
              FileManager.default.fileExists(atPath: bundle.url.path) else { return }
        let notes = text
        saved = notes
        let previous = writing
        writing = Task {
            await previous?.value
            await store.backend?.updateRecordingNotes(bundle, notes: notes, slate: nil)
        }
    }

    /// Forgets unsaved typing, for a recording that is about to be deleted.
    func discard() {
        pending?.cancel()
        pending = nil
        saved = text
    }

    private func scheduleSave() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
}

// MARK: - Info

struct InspectorInfoPane: View {
    let store: WitnessStore
    let bundle: RecordingBundle
    let detail: RecordingDetail?
    let mesh: InspectorMeshCounts
    @Bindable var notes: InspectorNotes
    let onToggleCircle: () -> Void
    let onJumpToTime: (Double) -> Void
    var onOpenScript: ((String) -> Void)? = nil
    var onAssignScript: ((ScriptProject?) -> Void)? = nil

    @State private var fileCount: Int?
    @FocusState private var isEditingNotes: Bool

    var body: some View {
        Form {
            noteSection
            scriptSection
            resultSection
            detailSections
            filesSection
        }
        .witnessSheetForm()
        .contentMargins(.top, 8, for: .scrollContent)
        .monospacedDigit()
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: isEditingNotes) { _, editing in
            if !editing { notes.flush() }
        }
        .onDisappear { notes.flush() }
        .task(id: bundle.id) {
            if store.scripts.isEmpty { await store.backend?.refreshScripts() }
            let groups = await store.backend?.bundleFiles(for: bundle) ?? []
            let count = groups.reduce(0) { $0 + $1.items.count }
            fileCount = count > 0 ? count : nil
        }
        .accessibilityIdentifier("inspector.info")
    }

    private var noteSection: some View {
        Section {
            Toggle("Circle Take", isOn: Binding(get: { bundle.flagged }, set: { _ in onToggleCircle() }))
                .witnessSwitch()
                .accessibilityIdentifier("inspector.flag")
            TextField("Notes", text: $notes.text, axis: .vertical)
                .lineLimit(1...8)
                .focused($isEditingNotes)
                .accessibilityIdentifier("inspector.notes.field")
            if bundle.scriptID == nil, !assignableScripts.isEmpty {
                assignMenu("Script", value: "None")
            }
        }
    }

    // MARK: Script

    private var linkedScript: ScriptProject? {
        store.scripts.first { $0.id == bundle.scriptID }
    }

    private var assignableScripts: [ScriptProject] {
        store.scripts.filter { !$0.isArchived }
    }

    @ViewBuilder
    private var scriptSection: some View {
        if let scriptID = bundle.scriptID {
            Section("Script") {
                if linkedScript != nil {
                    Button {
                        onOpenScript?(scriptID)
                    } label: {
                        HStack(spacing: 8) {
                            linkedScriptLabel
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .accessibilityIdentifier("inspector.script.link")
                } else {
                    // The script was deleted. The take still carries its own copy of the title.
                    linkedScriptLabel
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("inspector.script.snapshot")
                }

                assignMenu("Change Script", value: nil)
            }
        }
    }

    private var linkedScriptLabel: some View {
        let title = linkedScript?.title ?? bundle.scriptTitle ?? detail?.scriptSnapshot?.scriptTitle ?? "Script"
        let take = (bundle.scriptTakeNumber ?? detail?.scriptSnapshot?.takeNumber).map { "Take \($0)" }
        let facts = [take, linkedScript == nil ? "Snapshot" : nil].compactMap { $0 }.joined(separator: " · ")

        return HStack(spacing: 8) {
            Label {
                Text(title)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "text.alignleft")
            }
            .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Text(facts)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
        }
    }

    private func assignMenu(_ title: String, value: String?) -> some View {
        Menu {
            ForEach(assignableScripts) { script in
                let isCurrent = script.id == bundle.scriptID
                Button {
                    guard !isCurrent else { return }
                    onAssignScript?(script)
                } label: {
                    if isCurrent { Image(systemName: "checkmark") }
                    Text(script.title)
                }
            }
            if bundle.scriptID != nil {
                Section {
                    Button("Remove from Script", systemImage: "minus.circle", role: .destructive) {
                        onAssignScript?(nil)
                    }
                }
            }
        } label: {
            LabeledContent(title) {
                HStack(spacing: 4) {
                    if let value { Text(value) }
                    Image(systemName: "chevron.up.chevron.down").font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("inspector.script.assign")
    }

    // MARK: Result

    private var grade: HealthGrade { detail?.health.grade ?? bundle.health }

    private var resultSection: some View {
        Section("Result") {
            let issues = detail?.health.issues ?? []
            if grade == .clean {
                Label {
                    Text(PlainHealth.good)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(WT.ok)
                }
                .accessibilityIdentifier("inspector.health.good")
            } else if issues.isEmpty {
                issueLabel(PlainHealth.summary(bundle.healthSummary, grade: grade), severity: .warn, at: nil)
            }
            ForEach(Array(issues.enumerated()), id: \.offset) { index, issue in
                issueRow(
                    PlainHealth.title(issue, stats: detail?.streamStats ?? []),
                    severity: issue.severity,
                    at: issue.atSeconds.flatMap { SafeNumber.double($0, in: SafeNumber.secondsRange) }
                )
                .accessibilityIdentifier("inspector.health.issue.\(index)")
            }
        }
    }

    @ViewBuilder
    private func issueRow(_ title: String, severity: HealthIssue.Severity, at seconds: Double?) -> some View {
        if let seconds, bundle.hasVideo {
            Button {
                onJumpToTime(seconds)
            } label: {
                issueLabel(title, severity: severity, at: seconds)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows this moment")
        } else {
            issueLabel(title, severity: severity, at: nil)
        }
    }

    private func issueLabel(_ title: String, severity: HealthIssue.Severity, at seconds: Double?) -> some View {
        HStack(spacing: 8) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: severity == .info ? "info.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(severity == .error ? WT.tally : (severity == .warn ? WT.caution : WT.inkSecondary))
            }
            if let seconds {
                Spacer(minLength: 0)
                Text(Formatters.duration(seconds))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: Details

    @ViewBuilder
    private var detailSections: some View {
        if let detail {
            let cameras = CameraFacts.all(in: detail)
            ForEach(cameras) { camera in
                Section(cameras.count > 1 ? camera.name : "Details") {
                    ForEach(camera.rows) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                }
            }
            let mainCamera = [detail.acam?.body, detail.acam?.lensModel]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if detail.sun != nil || !mainCamera.isEmpty {
                Section {
                    if !mainCamera.isEmpty {
                        LabeledContent("Main Camera", value: mainCamera)
                    }
                    if let sun = detail.sun {
                        LabeledContent(
                            "Sun",
                            value: String(format: "%.0f° direction · %.0f° high", sun.azimuthDeg, sun.elevationDeg)
                        )
                    }
                }
            }
        } else {
            Section {
                LabeledContent("Recorded", value: bundle.date.formatted(date: .abbreviated, time: .shortened))
                if bundle.durationSeconds > 0, SafeNumber.secondsRange.contains(bundle.durationSeconds) {
                    LabeledContent("Length", value: Formatters.duration(bundle.durationSeconds))
                }
            } header: {
                Text("Details")
            } footer: {
                Text("Some details couldn’t be read.")
            }
        }
    }

    // MARK: Files

    private var filesSection: some View {
        Section {
            NavigationLink(value: LibraryRoute.files(bundle)) {
                LabeledContent {
                    Text(filesLine)
                } label: {
                    Label("Browse Files", systemImage: "folder")
                }
            }
            .accessibilityIdentifier("inspector.files")

            if let detail {
                NavigationLink {
                    InspectorTechnicalView(store: store, detail: detail, mesh: mesh)
                } label: {
                    Label("Technical Details", systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("inspector.technical")
            }
        }
        .foregroundStyle(.primary)
    }

    private var filesLine: String {
        let size = Formatters.bytes(bundle.sizeBytes)
        guard let fileCount else { return size }
        return "\(fileCount) \(fileCount == 1 ? "file" : "files") · \(size)"
    }
}

struct InspectorMeshCounts: Equatable {
    var points = 0
    var triangles = 0
    var cameraPositions = 0
    var isEmpty: Bool { points == 0 && triangles == 0 && cameraPositions == 0 }
}

// MARK: - Technical Details

/// Everything a VFX supervisor might ask for, one level down from Info.
struct InspectorTechnicalView: View {
    let store: WitnessStore
    let detail: RecordingDetail
    let mesh: InspectorMeshCounts

    @State private var localManifest: ManifestReport?
    @State private var isCheckingFiles = false

    var body: some View {
        List {
            timingSection
            clockSection
            videoSection
            lensSection
            modelSection
            trackingSection
            soundSection
            roomSoundSections
            slateSection
            flickerSection
            sunSection
            surveySection
            mainCameraSection
            fileCheckSection
            recordingSection
        }
        .witnessSheetForm()
        .monospacedDigit()
        .overlay(alignment: .top) { LibraryToast(store: store) }
        .navigationTitle("Technical Details")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("inspector.technical.list")
    }

    /// Leaves the row out when there is nothing to say.
    @ViewBuilder
    private func row(_ title: String, _ value: String?, note: String? = nil) -> some View {
        if let value, !value.isEmpty {
            LabeledContent {
                Text(value)
                    .multilineTextAlignment(.trailing)
            } label: {
                Text(title)
                if let note, !note.isEmpty {
                    Text(note)
                }
            }
        }
    }

    // MARK: Timing

    @ViewBuilder
    private var timingSection: some View {
        if !detail.streamStats.isEmpty {
            Section("Frame Timing") {
                ForEach(detail.streamStats) { stat in
                    row(
                        InspectorNames.stream(stat.stream),
                        "\(stat.writtenFrames) of \(stat.expectedSlots) frames",
                        note: timingNote(stat)
                    )
                }
            }
        }
    }

    private func timingNote(_ stat: StreamDropStats) -> String {
        var parts: [String] = []
        if stat.achievedFPS > 0 { parts.append(String(format: "%.2f fps", stat.achievedFPS)) }
        if stat.maxDtMs.isFinite, stat.maxDtMs > 0 {
            parts.append(String(format: "longest gap %.1f ms", stat.maxDtMs))
        }
        if stat.droppedFrames > 0 { parts.append("\(stat.droppedFrames) missed") }
        if stat.thermalShed > 0 { parts.append("\(stat.thermalShed) skipped due to heat") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var clockSection: some View {
        if let sync = detail.clockSync {
            Section("Clock Sync") {
                row("Clock", "iPhone system clock")
                row("Drift", sync.driftPpm.map { String(format: "%+.2f parts per million", $0) })
                row("Time of Day Accuracy", String(format: "±%.2f ms", sync.wallClockBracketS * 1000))
                row("3D Tracking Offset", sync.arMinusHostS.map { String(format: "%+.2f ms", $0 * 1000) })
                row("Starting Timecode", sync.timecodeStart, note: sync.timecodeSource.map(timecodeSource))
                if let ntp = sync.ntp {
                    row("Internet Time", String(format: "%+.1f ms", ntp.offsetS * 1000), note: ntp.server)
                }
            }
        }
    }

    private func timecodeSource(_ raw: String) -> String {
        switch raw.lowercased() {
        case "rtc", "clock", "system": "From the iPhone clock"
        case "ntp": "From internet time"
        default: raw.contains("_") ? sentenceCaseSnake(raw) : raw
        }
    }

    // MARK: Cameras

    @ViewBuilder
    private var videoSection: some View {
        if !detail.videos.isEmpty {
            Section("Video") {
                ForEach(detail.videos) { video in
                    row(
                        InspectorNames.camera(video.id),
                        [video.codec, "\(video.bitDepth)-bit \(video.chromaSubsampling)"]
                            .filter { !$0.isEmpty }
                            .joined(separator: " · "),
                        note: stabilization(video.id)
                    )
                }
            }
        }
    }

    private func stabilization(_ role: String) -> String? {
        guard let raw = detail.cameraMetadata[role]?["active_stabilization"], let mode = Int(raw) else { return nil }
        return mode == 0 ? "Stabilization off" : "Stabilization: \(WT.stabilizationLabel(mode))"
    }

    @ViewBuilder
    private var lensSection: some View {
        if !detail.calibrations.isEmpty {
            Section("Lens Data") {
                ForEach(detail.calibrations) { lens in
                    row(
                        lens.displayName,
                        SafeNumber.int(lens.focalLength35mm, in: 1...65_536).map { "\($0) mm" }
                            ?? "\(lens.refWidth) × \(lens.refHeight)",
                        note: lensNote(lens)
                    )
                }
            }
        }
    }

    private func lensNote(_ lens: LensCalibrationSummary) -> String {
        var parts = [String(format: "Focal length %.0f px at %d wide", Double(lens.fx), lens.refWidth)]
        if let readout = lens.readoutMs { parts.append(String(format: "rolling shutter %.1f ms", readout)) }
        if lens.lutEntries > 0 { parts.append("distortion measured") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var modelSection: some View {
        if !mesh.isEmpty {
            Section("3D") {
                row("Points", mesh.points > 0 ? mesh.points.formatted() : nil)
                row("Triangles", mesh.triangles > 0 ? mesh.triangles.formatted() : nil)
                row("Camera Positions", mesh.cameraPositions > 0 ? mesh.cameraPositions.formatted() : nil)
            }
        }
    }

    @ViewBuilder
    private var trackingSection: some View {
        if let verdict = detail.verdict {
            Section("Ease of Tracking") {
                row("Result", verdict.grade.rawValue, note: verdict.why)
                row("Typical Blur", String(format: "%.2f%% of frame width", verdict.smearUsual * 100))
                row("Worst Blur", String(format: "%.2f%% of frame width", verdict.smearWorst * 100))
                row("Tracking Lost", WT.percentString(verdict.lostShare))
                row("Too Dark", WT.percentString(verdict.darkShare))
                row("LiDAR Coverage", verdict.laserReach.map { WT.percentString($0) })
            }
        }
    }

    // MARK: Sound

    @ViewBuilder
    private var soundSection: some View {
        if !detail.audioTracks.isEmpty {
            let names = InspectorNames.sounds(detail.audioTracks)
            Section("Sound") {
                ForEach(detail.audioTracks) { track in
                    row(
                        names[track.id] ?? track.label,
                        track.peakDBFS.map { "Peak \(WT.dbString($0)) dB" } ?? Formatters.duration(track.durationSeconds),
                        note: soundNote(track)
                    )
                }
                switch detail.audioDistinctness {
                case .distinct: row("Front and Back Mics", "Separate")
                case .identicalHWMux: row("Front and Back Mics", "Same sound")
                case .single, .unverified: EmptyView()
                }
            }
        }
    }

    private func soundNote(_ track: AudioTrackRef) -> String {
        var parts = [String(format: "%g kHz", track.sampleRate / 1000), "\(track.bitDepth)-bit"]
        parts.append(track.channels == 1 ? "1 channel" : "\(track.channels) channels")
        if let loudness = track.lufsI, loudness.isFinite, loudness > -70 {
            parts.append("\(WT.lufsString(loudness)) LUFS")
        }
        if track.clippedSamples > 0 { parts.append("too loud in places") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var roomSoundSections: some View {
        if let tone = detail.roomTone {
            Section("Room Tone") {
                RoomToneTraceChart(snapshot: tone, height: 110)
                    .padding(.vertical, 6)
                row("Background Level", "\(WT.dbString(tone.noiseFloorDBFS)) dB")
                row("Interruptions", tone.spikes.isEmpty ? "None" : "\(tone.spikes.count)")
            }
        }
        ForEach(Array(detail.irSnapshots.enumerated()), id: \.offset) { index, echo in
            Section(detail.irSnapshots.count > 1 ? "Room Echo \(index + 1)" : "Room Echo") {
                SchroederDecayChart(snapshot: echo, height: 130)
                    .padding(.vertical, 6)
                row("Echo Time (RT60)", echo.rt60Seconds.flatMap { $0.isFinite && $0 > 0 ? String(format: "%.2f s", $0) : nil })
                row("Early Echo (EDT)", echo.edtSeconds.flatMap { $0.isFinite && $0 > 0 ? String(format: "%.2f s", $0) : nil })
                row("Signal Above Noise", echo.snrDB.isFinite ? String(format: "%.0f dB", Double(echo.snrDB)) : nil)
            }
        }
    }

    @ViewBuilder
    private var slateSection: some View {
        if !detail.slateEvents.isEmpty {
            Section("Slate") {
                ForEach(detail.slateEvents) { event in
                    row(
                        slateKind(event.kind),
                        event.timecode,
                        note: "Scene \(event.scene)-\(event.shot), take \(event.take)"
                    )
                }
            }
        }
    }

    private func slateKind(_ raw: String) -> String {
        switch raw {
        case "head_clap": "Opening Clap"
        case "tail_clap": "Closing Clap"
        case "chirp": "Sync Chirp"
        case "pop": "Sync Tone"
        default: sentenceCaseSnake(raw)
        }
    }

    // MARK: Light

    @ViewBuilder
    private var flickerSection: some View {
        if let flicker = detail.flicker, flicker.detectedHz != nil || flicker.mainsHz != nil {
            Section("Light Flicker") {
                row("Flicker", flicker.detectedHz.map { String(format: "%.0f Hz", $0) })
                row("Power", flicker.mainsHz.map { "\($0) Hz" })
                row("Strength", String(format: "%.1f%%", flicker.modulationPercent), note: sentenceCaseSnake(flicker.severity))
            }
        }
    }

    @ViewBuilder
    private var sunSection: some View {
        if let sun = detail.sun {
            Section("Sun") {
                SunCompassDiagram(
                    azimuthDeg: sun.azimuthDeg,
                    elevationDeg: sun.elevationDeg,
                    trueHeadingDeg: sun.trueHeadingDeg
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                row("Azimuth", String(format: "%.1f°", sun.azimuthDeg))
                row("Elevation", String(format: "%.1f°", sun.elevationDeg))
                row("Light", sentenceCaseSnake(sun.phase))
                row("iPhone Heading", sun.trueHeadingDeg.map { String(format: "%.0f°", $0) })
                row("Sunrise", sun.sunriseUTC.flatMap(localTime))
                row("Sunset", sun.sunsetUTC.flatMap(localTime))
                row("Location", String(format: "%.4f, %.4f", sun.latitude, sun.longitude))
            }
        }
    }

    private func localTime(_ raw: String) -> String? {
        let date = (try? Date(raw, strategy: .iso8601))
            ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return date?.formatted(date: .omitted, time: .shortened)
    }

    // MARK: Set

    @ViewBuilder
    private var surveySection: some View {
        if !detail.surveyPoints.isEmpty || detail.cameraHeightM != nil {
            Section("Measurements") {
                row("Camera Height", detail.cameraHeightM.map(bothUnits))
                ForEach(Array(detail.surveyPoints.enumerated()), id: \.element.id) { index, point in
                    row(
                        point.label.isEmpty ? "\(point.kind.label) \(index + 1)" : point.label,
                        index == 0
                            ? "Start"
                            : bothUnits(Double(simd_distance(detail.surveyPoints[index - 1].position, point.position))),
                        note: String(
                            format: "x %.2f, y %.2f, z %.2f m",
                            Double(point.position.x), Double(point.position.y), Double(point.position.z)
                        )
                    )
                }
            }
        }
    }

    private func bothUnits(_ metres: Double) -> String {
        "\(Formatters.distance(metres)) · \(Formatters.distance(metres, imperial: true))"
    }

    @ViewBuilder
    private var mainCameraSection: some View {
        if let camera = detail.acam, !camera.body.isEmpty || !camera.lensModel.isEmpty || !camera.notes.isEmpty {
            Section("Main Camera") {
                row("Body", camera.body)
                row("Sensor", String(format: "%.1f × %.1f mm", camera.sensorWidthMM, camera.sensorHeightMM))
                row("Lens", camera.lensModel)
                row("Focal Length", String(format: "%g mm", camera.focalLengthMM))
                row("Stop", String(format: "T%.1f", camera.tStop))
                row("Focus Distance", Formatters.distance(camera.focusDistanceM))
                row("Squeeze", abs(camera.anamorphicSqueeze - 1) > 0.005 ? String(format: "%.2f×", camera.anamorphicSqueeze) : nil)
                row("Filters", [camera.ndFilter, camera.diffusionFilter].filter { !$0.isEmpty }.joined(separator: " · "))
                row("Frame Rate", "\(Setup.Camera.formatFPS(camera.fps)) fps")
                row("Shutter", String(format: "%.0f°", camera.shutterAngleDeg))
                row("ISO", "\(camera.iso)")
                row("White Balance", "\(camera.kelvin) K")
                row("Color", camera.colorSpace)
                row("Format", camera.codec)
                row("Camera Height", camera.cameraHeightM.map(bothUnits))
                row("Tilt", camera.tiltDeg.map { String(format: "%+.1f°", $0) })
                row("Roll", camera.rollDeg.map { String(format: "%+.1f°", $0) })
                row("Subject Distance", camera.subjectDistanceM.map(bothUnits))
                row("Tags", camera.vfxTags.joined(separator: ", "))
                if !camera.notes.isEmpty { Text(camera.notes) }
            }
        }
    }

    // MARK: File check

    private var manifest: ManifestReport {
        store.manifestProgress[detail.bundle.id] ?? localManifest ?? detail.manifest
    }

    private var fileCheckSection: some View {
        let report = manifest
        let isBusy = isCheckingFiles || report.state == .verifying

        return Section {
            row("Status", isBusy ? "Checking…" : fileCheckStatus(report))
            if isBusy, report.fileCount > 0 {
                ProgressView(value: min(max(report.progress, 0), 1))
            }
            fileList("Changed", report.mismatchedFiles)
            fileList("Missing", report.missingFiles)
            fileList("Added Later", report.extraFiles)
            Button(report.state == .missing ? "Add File Check" : "Verify Files") {
                checkFiles(creates: report.state == .missing)
            }
            .disabled(isBusy)
            .accessibilityIdentifier("inspector.manifest.verify")
        } header: {
            Text("File Check")
        } footer: {
            Text("Uses SHA-256 checksums.")
        }
    }

    private func fileCheckStatus(_ report: ManifestReport) -> String {
        switch report.state {
        case .missing: "Not set up"
        case .verifying: "Checking…"
        case .valid: report.checkedCount > 0 ? "All files match" : "Ready to check"
        case .mismatch: "Some files have changed"
        case .error: "Couldn’t check"
        }
    }

    @ViewBuilder
    private func fileList(_ title: String, _ files: [String]) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(files.prefix(8).joined(separator: "\n") + (files.count > 8 ? "\nand \(files.count - 8) more" : ""))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func checkFiles(creates: Bool) {
        guard !isCheckingFiles else { return }
        isCheckingFiles = true
        Task {
            defer { isCheckingFiles = false }
            let bundle = detail.bundle
            let report = creates
                ? await store.backend?.generateManifest(for: bundle)
                : await store.backend?.verifyManifest(for: bundle)
            guard let report else { return }
            localManifest = report
            if store.manifestProgress[bundle.id] != nil { store.manifestProgress[bundle.id] = report }
            WT.hapticNotify(report.state == .valid ? .success : .warning)
        }
    }

    // MARK: Recording

    private var recordingSection: some View {
        Section("Recording") {
            row("File", detail.bundle.name)
            row("Slate", detail.bundle.slateCode)
            row("Recorded", detail.bundle.date.formatted(date: .abbreviated, time: .shortened))
            row("Length", detail.bundle.durationSeconds > 0 && SafeNumber.secondsRange.contains(detail.bundle.durationSeconds)
                ? Formatters.duration(detail.bundle.durationSeconds, showTenths: true) : nil)
            row("Size", Formatters.bytes(detail.bundle.sizeBytes))
            row("Location", detail.bundle.isExternal ? "External drive" : "This iPhone")
            row("Recorded On", detail.deviceModel, note: detail.osVersion.isEmpty ? nil : "iOS \(detail.osVersion)")
            row("File Version", detail.schemaVersion)
            row("Source", detail.bundle.isSimulated ? "Demo recording" : nil)
        }
    }
}

// MARK: - Sun Compass & Elevation Diagram

private struct SunCompassDiagram: View {
    let azimuthDeg: Double
    let elevationDeg: Double
    let trueHeadingDeg: Double?

    var body: some View {
        let aboveHorizon = elevationDeg >= 0

        HStack(spacing: 6) {
            // 88x88 N/E/S/W compass with cos(elevation) projection.
            Canvas { ctx, size in
                let cx = size.width * 0.5
                let cy = size.height * 0.5
                let center = CGPoint(x: cx, y: cy)
                let outerR: CGFloat = 31

                // Concentric altitude rings: 0° (horizon), 30°, 60°.
                let r30 = outerR * CGFloat(cos(30.0 * .pi / 180.0))
                let r60 = outerR * 0.5
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2)),
                    with: .color(WT.base)
                )
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2)),
                    with: .color(WT.hairlineStrong),
                    lineWidth: 1.0
                )
                for r in [r30, r60] {
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                        with: .color(WT.hairlineSoft),
                        lineWidth: 0.5
                    )
                }

                // Cardinal crosshairs.
                var cross = Path()
                cross.move(to: CGPoint(x: cx - outerR, y: cy))
                cross.addLine(to: CGPoint(x: cx + outerR, y: cy))
                cross.move(to: CGPoint(x: cx, y: cy - outerR))
                cross.addLine(to: CGPoint(x: cx, y: cy + outerR))
                ctx.stroke(cross, with: .color(WT.hairlineSoft), lineWidth: 0.5)

                // Cardinal labels.
                let labelR: CGFloat = 38.5
                let cardinals: [(String, CGFloat, CGFloat, Bool)] = [
                    ("N", 0, -1, true),
                    ("E", 1, 0, false),
                    ("S", 0, 1, false),
                    ("W", -1, 0, false),
                ]
                for (text, dx, dy, isNorth) in cardinals {
                    let t = Text(text)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isNorth ? WT.ink : WT.inkTertiary)
                    ctx.draw(t, at: CGPoint(x: cx + dx * labelR, y: cy + dy * labelR), anchor: .center)
                }

                // Optional device true-heading tick on the horizon ring.
                if let heading = trueHeadingDeg, heading.isFinite {
                    let hRad = heading * .pi / 180.0
                    let hx = CGFloat(sin(hRad))
                    let hy = CGFloat(-cos(hRad))
                    var tick = Path()
                    tick.move(to: CGPoint(x: cx + hx * (outerR - 4), y: cy + hy * (outerR - 4)))
                    tick.addLine(to: CGPoint(x: cx + hx * (outerR + 2), y: cy + hy * (outerR + 2)))
                    ctx.stroke(tick, with: .color(WT.ink), lineWidth: 1.5)
                }

                // Azimuth ray & sun dot at cos(elevation).
                let azRad = azimuthDeg * .pi / 180.0
                let dx = CGFloat(sin(azRad))
                let dy = CGFloat(-cos(azRad))
                let elevClamped = min(max(elevationDeg, -90), 90)
                let dist = outerR * CGFloat(cos(elevClamped * .pi / 180.0))
                let sunPt = CGPoint(x: cx + dx * dist, y: cy + dy * dist)
                let rimPt = CGPoint(x: cx + dx * outerR, y: cy + dy * outerR)

                var ray = Path()
                ray.move(to: center)
                ray.addLine(to: rimPt)
                ctx.stroke(
                    ray,
                    with: .color(WT.warn.opacity(aboveHorizon ? 0.65 : 0.35)),
                    style: aboveHorizon
                        ? StrokeStyle(lineWidth: 1.2)
                        : StrokeStyle(lineWidth: 1.0, dash: [2.5, 2.5])
                )

                let dotR: CGFloat = 4.0
                let dotRect = CGRect(x: sunPt.x - dotR, y: sunPt.y - dotR, width: dotR * 2, height: dotR * 2)
                if aboveHorizon {
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(WT.warn))
                    ctx.stroke(Path(ellipseIn: dotRect), with: .color(WT.base), lineWidth: 1.0)
                } else {
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(WT.base))
                    ctx.stroke(Path(ellipseIn: dotRect), with: .color(WT.warn.opacity(0.7)), lineWidth: 1.2)
                }
            }
            .frame(width: 88, height: 88)

            // Subtle side elevation arc (-40° ... +90°).
            Canvas { ctx, _ in
                let ox: CGFloat = 4
                let oy: CGFloat = 56
                let r: CGFloat = 23

                // Upper quadrant arc (0° to 90°).
                var upper = Path()
                let steps = 24
                for i in 0...steps {
                    let a = (Double(i) / Double(steps)) * (.pi * 0.5)
                    let pt = CGPoint(x: ox + r * CGFloat(cos(a)), y: oy - r * CGFloat(sin(a)))
                    if i == 0 { upper.move(to: pt) } else { upper.addLine(to: pt) }
                }
                ctx.stroke(upper, with: .color(WT.hairlineStrong), lineWidth: 1.0)

                // Lower dashed arc (0° to -40°).
                var lower = Path()
                for i in 0...10 {
                    let a = -(Double(i) / 10.0) * (40.0 * .pi / 180.0)
                    let pt = CGPoint(x: ox + r * CGFloat(cos(a)), y: oy - r * CGFloat(sin(a)))
                    if i == 0 { lower.move(to: pt) } else { lower.addLine(to: pt) }
                }
                ctx.stroke(lower, with: .color(WT.hairlineSoft), style: StrokeStyle(lineWidth: 0.75, dash: [2, 2]))

                // Horizon & zenith axes.
                var axes = Path()
                axes.move(to: CGPoint(x: ox, y: oy))
                axes.addLine(to: CGPoint(x: ox + r + 2, y: oy))
                axes.move(to: CGPoint(x: ox, y: oy))
                axes.addLine(to: CGPoint(x: ox, y: oy - r - 2))
                ctx.stroke(axes, with: .color(WT.hairlineSoft), lineWidth: 0.75)

                let eDeg = min(max(elevationDeg, -40), 90)
                let eRad = eDeg * .pi / 180.0
                let sunPt = CGPoint(x: ox + r * CGFloat(cos(eRad)), y: oy - r * CGFloat(sin(eRad)))

                var ray = Path()
                ray.move(to: CGPoint(x: ox, y: oy))
                ray.addLine(to: sunPt)
                ctx.stroke(ray, with: .color(WT.warn.opacity(aboveHorizon ? 0.7 : 0.4)), lineWidth: 1.0)

                let dr: CGFloat = 2.8
                let rect = CGRect(x: sunPt.x - dr, y: sunPt.y - dr, width: dr * 2, height: dr * 2)
                if aboveHorizon {
                    ctx.fill(Path(ellipseIn: rect), with: .color(WT.warn))
                } else {
                    ctx.stroke(Path(ellipseIn: rect), with: .color(WT.warn.opacity(0.7)), lineWidth: 1.0)
                }

                let topLbl = Text("90°")
                    .font(.system(size: 7.5, weight: .medium))
                    .foregroundStyle(WT.inkTertiary)
                ctx.draw(topLbl, at: CGPoint(x: ox, y: oy - r - 9), anchor: .leading)

                let horLbl = Text("0°")
                    .font(.system(size: 7.5, weight: .medium))
                    .foregroundStyle(WT.inkTertiary)
                ctx.draw(horLbl, at: CGPoint(x: ox + r + 4, y: oy), anchor: .leading)
            }
            .frame(width: 40, height: 88)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "Sun compass, azimuth %.1f degrees, elevation %+.1f degrees", azimuthDeg, elevationDeg))
    }
}

// MARK: - Text

private func sentenceCaseSnake(_ raw: String) -> String {
    let spaced = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = spaced.first else { return raw }
    return String(first).uppercased() + spaced.dropFirst().lowercased()
}
