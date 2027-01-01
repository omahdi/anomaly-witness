import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import ImageIO
import Observation
import RealityKit

// MARK: - Take Detail

/// One recording, pushed inside the Library's navigation stack: Preview, 3D and Info.
struct InspectorView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    var initialTab: InspectorTab? = nil
    let onClose: () -> Void

    @State private var currentBundle: RecordingBundle
    @State private var selectedTab: InspectorTab
    @State private var userPickedTab = false
    @State private var prompt = RecordingPromptState()

    @State private var detail: RecordingDetail?
    @State private var mesh = MeshData()
    @State private var isLoading = true
    @State private var isLoadingMesh = false
    /// Set once everything has loaded, so coming back from Files never starts over.
    @State private var loadedBundleID: String?
    @State private var didTeardown = false
    @State private var notes = InspectorNotes()

    // Preview
    @State private var source: PreviewSource?
    @State private var playback = InspectorPlaybackController()
    @State private var sound = InspectorSoundPlayer()
    @State private var selectedVideoID: String?
    @State private var look: Setup.Screen.PreviewLook = .rec709
    @State private var videoLoadToken: UInt64 = 0
    @State private var ticks: [TimelineTick] = []
    @State private var waveforms: [String: WaveformData] = [:]
    @State private var failedWaveforms: Set<String> = []
    @State private var comparesMicrophones = true
    @State private var depthPalette: DepthPalette = .turbo
    @State private var showsConfidence = false
    @State private var stills: [URL: UIImage] = [:]
    @State private var failedStills: Set<URL> = []
    @State private var exposure = 0
    @State private var exposedLight: UIImage?
    @State private var plateIndex = 0
    @State private var isStillZoomed = false
    @State private var stillZoomResetToken = 0

    // 3D
    private enum MeshPoseSource: Equatable { case none, take, scan }
    @State private var meshPoseSource: MeshPoseSource = .none
    @State private var shading: SpaceShadingMode = .clay
    @State private var showsCeiling = false
    @State private var showsMeasurements = true
    @State private var showsSun = true
    @State private var spaceResetTrigger = 0
    @State private var quickLookItem: QuickLookItem?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    private static let looks: [Setup.Screen.PreviewLook] = [.rec709, .agx, .raw]

    init(
        store: WitnessStore,
        router: WitnessRouter,
        bundle: RecordingBundle,
        initialTab: InspectorTab? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.bundle = bundle
        self.initialTab = initialTab
        self.onClose = onClose
        _currentBundle = State(initialValue: bundle)
        _selectedTab = State(initialValue: initialTab ?? Self.defaultTab(for: bundle))
    }

    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    // MARK: Body

    var body: some View {
        screen
            .task(id: bundle.id) { await loadBundle() }
            .onAppear { reopenIfNeeded() }
            .onDisappear { closePlayback() }
            .onChange(of: store.recordings) { _, recordings in
                if let updated = recordings.first(where: { $0.id == bundle.id }) {
                    currentBundle = updated
                } else if !store.isLoadingLibrary {
                    onClose()
                }
            }
            .onChange(of: selectedTab) { _, tab in
                router.inspectorTab = tab
                if tab == .info { pauseAll() }
                if tab == .space { sound.pause() }
            }
            .onChange(of: playback.itemDuration) { _, _ in rebuildTimelineTicks() }
            .onChange(of: router.librarySheet) { _, sheet in
                if sheet != nil { pauseAll() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { pauseAll() }
                if phase == .background { notes.flush() }
            }
            .sheet(item: $quickLookItem) { item in
                QuickLookSheet(url: item.url)
                    .ignoresSafeArea()
                    .preferredColorScheme(.dark)
            }
    }

    private var screen: some View {
        tabContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                // Pictures sit on black, right up under the glass toolbar.
                if selectedTab != .info { Color.black.ignoresSafeArea() }
            }
            .safeAreaBar(edge: .top, spacing: 0) {
                if !isCompactHeight, tabs.count > 1 {
                    tabPicker
                        .frame(maxWidth: 480)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                }
            }
            .overlay(alignment: .top) { LibraryToast(store: store) }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .modifier(RecordingPrompts(store: store, state: $prompt, willDelete: {
                notes.discard()
                pauseAll()
            }))
    }

    /// Shows "Take 2" instead of truncating "Long Script Title · Take 2" when the default title is unchanged.
    private var navigationTitleText: String {
        if let n = currentBundle.scriptTakeNumber,
           let scriptTitle = currentBundle.scriptTitle {
            let defaultTitle = ScriptTakeHelper.defaultTitle(scriptTitle: scriptTitle, takeNumber: n)
            if currentBundle.title == nil || currentBundle.title == defaultTitle {
                return "Take \(n)"
            }
        }
        return currentBundle.displayTitle(for: store.setupMode)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .preview: previewTab
        case .space: spaceTab
        case .info: infoTab
        }
    }

    // MARK: Tabs

    /// Only the tabs with something to show. Info is always there.
    private var tabs: [InspectorTab] {
        InspectorTab.allCases.filter { hasContent(for: $0) }
    }

    private func hasContent(for tab: InspectorTab) -> Bool {
        switch tab {
        case .info:
            return true
        case .preview:
            if let detail { return !Self.sources(in: detail).isEmpty }
            return isLoading && Self.mayHavePreview(currentBundle)
        case .space:
            let hasModel = currentBundle.hasMesh || currentBundle.hasObjectScan || currentBundle.hasRoomPlan
            guard let detail else { return isLoading && hasModel }
            if !mesh.isEmpty || modelURL(in: detail) != nil { return true }
            return isLoadingMesh && detail.meshURL != nil
        }
    }

    private var tabPicker: some View {
        Picker("View", selection: Binding(get: { selectedTab }, set: pickTab)) {
            ForEach(tabs) { tab in
                Text(tab.label).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("inspector.tabs")
    }

    private func pickTab(_ tab: InspectorTab) {
        userPickedTab = true
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { selectedTab = tab }
    }

    /// Moves off a tab that turned out to be empty.
    private func settleTab() {
        guard !hasContent(for: selectedTab) else { return }
        selectedTab = tabs.first ?? .info
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isCompactHeight, tabs.count > 1 {
            ToolbarItem(placement: .principal) {
                tabPicker.frame(width: 280)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            moreMenu
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Button("Export") { router.openExport(currentBundle) }
                .fontWeight(.semibold)
                .accessibilityIdentifier("inspector.export")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button(
                currentBundle.flagged ? "Remove Circle" : "Circle Take",
                systemImage: currentBundle.flagged ? "star.slash" : "star",
                action: toggleCircle
            )
            Button("Rename", systemImage: "pencil") {
                prompt.rename(currentBundle, setup: store.setupMode)
            }
            Button("Move to Project", systemImage: "rectangle.stack") {
                prompt.moving = currentBundle
            }
            Button("Browse Files", systemImage: "folder") {
                router.openFiles(currentBundle)
            }
            if (store.gear.laser || store.isSimulated) && !BundleLibrary.CaptureOutput.mesh.wouldOverwrite(in: currentBundle.url) {
                Menu("Add to This Take", systemImage: "plus") {
                    Button("3D Scan", systemImage: "cube", action: addScan)
                }
            }
            Button("Send to Mac", systemImage: "laptopcomputer.and.iphone") {
                router.openOffload(currentBundle)
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) {
                prompt.deleting = currentBundle
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("inspector.more")
    }

    private func toggleCircle() {
        WT.hapticSelect()
        let target = currentBundle
        currentBundle.flagged.toggle()
        Task {
            await store.backend?.toggleFlag(target)
            if let updated = store.recordings.first(where: { $0.id == target.id }) {
                currentBundle = updated
            }
        }
    }

    /// Moves this take to another script, or takes it out of its script when nil.
    private func assignScript(_ script: ScriptProject?) {
        WT.hapticSelect()
        let target = currentBundle
        Task {
            guard let updated = await store.backend?.assignRecording(target, to: script) else {
                WT.hapticNotify(.error)
                store.showToast("Couldn’t update this take")
                return
            }
            currentBundle = updated
            if let fresh = await store.backend?.loadDetail(for: updated) { detail = fresh }
            store.showToast(script.map { "Assigned to \($0.title)" } ?? "Removed from script")
        }
    }

    private func addScan() {
        let target = currentBundle
        let backend = store.backend
        notes.flush()
        closePlayback()
        router.dismissAll()
        Task {
            await Task.yield()
            backend?.startAppendCapture(into: target, mode: .scan, submode: ScanSubmode.lidar.rawValue)
        }
    }

    // MARK: - Preview

    @ViewBuilder
    private var previewTab: some View {
        if let detail, let source {
            previewPicture(source, detail: detail)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 8) {
                    previewControls(source, detail: detail)
                }
        } else if isLoading {
            ProgressView()
                .accessibilityLabel("Loading recording")
        } else {
            ContentUnavailableView("Nothing to preview", systemImage: "film")
        }
    }

    @ViewBuilder
    private func previewPicture(_ source: PreviewSource, detail: RecordingDetail) -> some View {
        switch source {
        case .video:
            videoPicture
        case .depth(let id):
            if let stream = detail.depthStreams.first(where: { $0.id == id }) {
                InspectorDepthHost(
                    store: store,
                    stream: stream,
                    videos: detail.videos,
                    playback: playback,
                    duration: effectiveDuration,
                    palette: depthPalette,
                    showsConfidence: showsConfidence
                )
                .id(stream.id)
            }
        case .light:
            stillPicture(Self.lightURL(in: detail), label: "Light map", exposed: exposure == 0 ? nil : exposedLight)
                .task(id: exposure) { await exposeLight(Self.lightURL(in: detail)) }
        case .plates:
            platePictures(detail.cleanPlateURLs)
        case .sound(let id):
            let shown = soundTracks(for: id, in: detail)
            InspectorSoundPane(
                tracks: shown,
                names: InspectorNames.sounds(detail.audioTracks),
                selectedID: id,
                waveforms: waveforms,
                failedIDs: failedWaveforms,
                player: sound,
                duration: soundDuration(shown),
                onScrub: { sound.seek(to: $0) }
            )
            .task(id: shown.map(\.id)) { await loadWaveforms(shown) }
        }
    }

    private var videoPicture: some View {
        ZStack {
            InspectorPlayerLayerView(player: playback.player)
            if let error = playback.videoError {
                ContentUnavailableView("This video can’t be played", systemImage: "film", description: error.isEmpty ? nil : Text(error))
            } else if !playback.isItemReady {
                ProgressView()
            }
        }
        .contentShape(.rect)
        .onTapGesture {
            guard effectiveDuration > 0, playback.videoError == nil else { return }
            playback.togglePlayPause()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activeVideo.map { InspectorNames.camera($0.id) } ?? "Video")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(playback.isPlaying ? "Pauses" : "Plays")
        .accessibilityIdentifier("inspector.video")
    }

    @ViewBuilder
    private func stillPicture(_ url: URL?, label: String, exposed: UIImage? = nil) -> some View {
        if let url, let image = exposed ?? stills[url] {
            ZoomableImageView(image: image, isZoomed: $isStillZoomed, resetToken: stillZoomResetToken)
                .accessibilityLabel(label)
        } else if let url, !failedStills.contains(url) {
            ProgressView()
                .task(id: url) { await loadStill(url) }
        } else {
            ContentUnavailableView("This picture can’t be shown", systemImage: "photo")
        }
    }

    private func platePictures(_ urls: [URL]) -> some View {
        TabView(selection: $plateIndex) {
            ForEach(Array(urls.enumerated()), id: \.offset) { index, url in
                stillPicture(url, label: "Clean plate \(index + 1) of \(urls.count)")
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .onChange(of: plateIndex) { _, _ in resetZoom() }
    }

    // MARK: Preview controls

    /// One glass bar and at most two menus, floating below the picture.
    private func previewControls(_ source: PreviewSource, detail: RecordingDetail) -> some View {
        let sources = Self.sources(in: detail)

        return GlassEffectContainer(spacing: 10) {
            if isCompactHeight {
                HStack(spacing: 10) {
                    if sources.count > 1 { sourceMenu(source, sources: sources, detail: detail) }
                    if hasTimeline(source) {
                        playbackBar(source, detail: detail)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if hasViewOptions(source, detail: detail) { viewMenu(source, detail: detail) }
                }
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        if sources.count > 1 { sourceMenu(source, sources: sources, detail: detail) }
                        Spacer(minLength: 0)
                        if hasViewOptions(source, detail: detail) { viewMenu(source, detail: detail) }
                    }
                    if hasTimeline(source) { playbackBar(source, detail: detail) }
                }
            }
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func sourceMenu(_ source: PreviewSource, sources: [PreviewSource], detail: RecordingDetail) -> some View {
        Menu {
            Picker("Source", selection: Binding(get: { source }, set: { show($0) })) {
                ForEach(sources, id: \.self) { item in
                    Label(name(of: item, in: detail), systemImage: item.symbol).tag(item)
                }
            }
            .pickerStyle(.inline)
        } label: {
            FloatingMenuLabel(title: name(of: source, in: detail), symbol: source.symbol)
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Source: \(name(of: source, in: detail))")
        .accessibilityIdentifier("inspector.source")
    }

    private func hasViewOptions(_ source: PreviewSource, detail: RecordingDetail) -> Bool {
        switch source {
        case .video, .depth, .light: true
        case .plates: isStillZoomed
        case .sound(let id): canCompareMicrophones(id, in: detail)
        }
    }

    /// Only the options that change what is on screen now.
    private func viewMenu(_ source: PreviewSource, detail: RecordingDetail) -> some View {
        Menu {
            switch source {
            case .video:
                Picker("Look", selection: Binding(get: { look }, set: switchLook)) {
                    ForEach(Self.looks, id: \.self) { item in
                        Text(item == .raw ? "Original" : item.label).tag(item)
                    }
                }
                .pickerStyle(.inline)
            case .depth(let id):
                Picker("Colors", selection: $depthPalette) {
                    ForEach(DepthPalette.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                if detail.depthStreams.first(where: { $0.id == id })?.confidenceBinURL != nil {
                    Toggle("Mark Low Confidence", isOn: $showsConfidence)
                }
            case .light:
                Picker("Exposure", selection: $exposure) {
                    ForEach([2, 1, 0, -1, -2], id: \.self) { stops in
                        Text(Self.exposureName(stops)).tag(stops)
                    }
                }
                .pickerStyle(.inline)
            case .plates:
                EmptyView()
            case .sound:
                Toggle("Show Both Microphones", isOn: $comparesMicrophones)
            }
            if source.isStill, isStillZoomed {
                Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: resetZoom)
            }
        } label: {
            FloatingMenuLabel(title: "View", symbol: "slider.horizontal.3")
        }
        .buttonStyle(.glass)
        .accessibilityIdentifier("inspector.view")
    }

    private static func exposureName(_ stops: Int) -> String {
        switch stops {
        case 2: "Two Stops Brighter"
        case 1: "One Stop Brighter"
        case -1: "One Stop Darker"
        case -2: "Two Stops Darker"
        default: "As Captured"
        }
    }

    private func hasTimeline(_ source: PreviewSource) -> Bool {
        switch source {
        case .video, .depth: effectiveDuration > 0
        case .light, .plates: false
        case .sound: true
        }
    }

    @ViewBuilder
    private func playbackBar(_ source: PreviewSource, detail: RecordingDetail) -> some View {
        Group {
            if case .sound(let id) = source {
                if let track = detail.audioTracks.first(where: { $0.id == id }) {
                    SoundTimelineHost(
                        store: store,
                        sound: sound,
                        track: track,
                        duration: soundDuration(soundTracks(for: id, in: detail)),
                        isCompact: isCompactHeight
                    )
                }
            } else {
                InspectorTimelineHost(
                    playback: playback,
                    duration: effectiveDuration,
                    ticks: ticks,
                    waveform: takeSound(in: detail).flatMap { waveforms[$0.id] },
                    isCompact: isCompactHeight
                )
                .task(id: takeSound(in: detail)?.id) {
                    if let track = takeSound(in: detail) { await loadWaveforms([track]) }
                }
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: isCompactHeight ? 22 : 26, style: .continuous))
    }

    // MARK: Preview sources

    private static func sources(in detail: RecordingDetail) -> [PreviewSource] {
        var sources = detail.videos.map { PreviewSource.video($0.id) }
        sources += detail.depthStreams.map { PreviewSource.depth($0.id) }
        if lightURL(in: detail) != nil { sources.append(.light) }
        if !detail.cleanPlateURLs.isEmpty { sources.append(.plates) }
        sources += detail.audioTracks.map { PreviewSource.sound($0.id) }
        return sources
    }

    /// Pictures come before data, so depth and sound open only when there is nothing else to see.
    private static func openingSource(in detail: RecordingDetail) -> PreviewSource? {
        let all = sources(in: detail)
        if let main = detail.videos.first(where: \.isMain) ?? detail.videos.first { return .video(main.id) }
        return all.first(where: \.isStill) ?? all.first
    }

    private static func lightURL(in detail: RecordingDetail) -> URL? {
        detail.hdriPreviewURL ?? detail.hdriHDRURL ?? detail.hdriEXRURL
    }

    private func name(of source: PreviewSource, in detail: RecordingDetail) -> String {
        switch source {
        case .video(let id):
            return InspectorNames.camera(id)
        case .depth(let id):
            guard let stream = detail.depthStreams.first(where: { $0.id == id }) else { return "Depth" }
            return InspectorNames.depth(stream, among: detail.depthStreams)
        case .light:
            return "Light Map"
        case .plates:
            return detail.cleanPlateURLs.count == 1 ? "Clean Plate" : "Clean Plates"
        case .sound(let id):
            return InspectorNames.sounds(detail.audioTracks)[id] ?? "Sound"
        }
    }

    private func show(_ next: PreviewSource) {
        guard next != source, let detail else { return }
        resetZoom()
        switch next {
        case .video(let id):
            sound.pause()
            switchVideo(to: id, in: detail)
        case .depth(let id):
            sound.pause()
            // Depth follows the clock of the video it was recorded with.
            let isScanDepth = id.hasPrefix("scan/")
            if isScanDepth != (activeVideo?.id == "scan"),
               let match = detail.videos.first(where: { ($0.id == "scan") == isScanDepth }) {
                switchVideo(to: match.id, in: detail)
            }
        case .light, .plates:
            pauseAll()
        case .sound(let id):
            pauseAll()
            if let track = detail.audioTracks.first(where: { $0.id == id }) {
                sound.select(track, store: store)
            }
        }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { source = next }
    }

    private func resetZoom() {
        stillZoomResetToken &+= 1
        isStillZoomed = false
    }

    private func pauseAll() {
        if playback.isPlaying { playback.pause() }
        if sound.isPlaying { sound.pause() }
    }

    // MARK: Sound

    private func canCompareMicrophones(_ id: String, in detail: RecordingDetail) -> Bool {
        let roles = detail.audioTracks.map(\.role)
        guard roles.contains("front"), roles.contains("back"),
              let role = detail.audioTracks.first(where: { $0.id == id })?.role else { return false }
        return role == "front" || role == "back"
    }

    private func soundTracks(for id: String, in detail: RecordingDetail) -> [AudioTrackRef] {
        if comparesMicrophones, canCompareMicrophones(id, in: detail) {
            return ["front", "back"].compactMap { role in detail.audioTracks.first { $0.role == role } }
        }
        return detail.audioTracks.filter { $0.id == id }
    }

    private func soundDuration(_ tracks: [AudioTrackRef]) -> Double {
        let lengths = tracks.flatMap { [waveforms[$0.id]?.durationSeconds ?? 0, $0.durationSeconds] }
            .filter { SafeNumber.secondsRange.contains($0) }
        return max(lengths.max() ?? 0, 0.001)
    }

    /// The sound recorded with the take, drawn under its timeline.
    private func takeSound(in detail: RecordingDetail) -> AudioTrackRef? {
        guard let video = activeVideo, video.id != "scan" else { return nil }
        let order = video.id == "face" ? ["front", "mov", "back"] : ["back", "mov", "front"]
        return (order + ["stereo", "foa", "external"]).lazy
            .compactMap { role in detail.audioTracks.first { $0.role == role } }
            .first
    }

    private func loadWaveforms(_ tracks: [AudioTrackRef]) async {
        for track in tracks where waveforms[track.id] == nil && !failedWaveforms.contains(track.id) {
            let waveform = await store.backend?.loadWaveform(track: track, buckets: 240)
            guard !Task.isCancelled else { return }
            if let waveform {
                waveforms[track.id] = waveform
            } else {
                failedWaveforms.insert(track.id)
            }
        }
    }

    // MARK: Pictures

    private func loadStill(_ url: URL) async {
        let work = Task.detached(priority: .userInitiated) { Self.downsampleStill(at: url, maxPixelSize: 2048) }
        let image = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled else { return }
        guard let image else {
            failedStills.insert(url)
            return
        }
        // Keep the light map, this plate and its neighbours, so a long set of plates never fills memory.
        let light = detail.flatMap(Self.lightURL)
        let nearby = (detail?.cleanPlateURLs ?? []).enumerated()
            .filter { abs($0.offset - plateIndex) <= 1 }
            .map(\.element)
        stills = stills.filter { $0.key == light || nearby.contains($0.key) }
        stills[url] = image
        if url == light, exposure != 0 { await exposeLight(url) }
    }

    private func exposeLight(_ url: URL?) async {
        guard exposure != 0, let url, let image = stills[url] else {
            exposedLight = nil
            return
        }
        let stops = Float(exposure)
        let result = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let input = CIImage(image: image) else { return nil }
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = input
            filter.ev = stops
            guard let output = filter.outputImage,
                  let picture = CIContext().createCGImage(output, from: input.extent) else { return nil }
            return UIImage(cgImage: picture)
        }.value
        guard !Task.isCancelled else { return }
        exposedLight = result
    }

    nonisolated private static func downsampleStill(at url: URL, maxPixelSize: Int = 1600) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              !Task.isCancelled else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - 3D

    @ViewBuilder
    private var spaceTab: some View {
        if let detail, !mesh.isEmpty {
            let tracked = isTrackedVideo(activeVideo, in: detail)
            let followsTime = !mesh.poses.isEmpty && (activeVideo == nil || tracked)

            ZStack(alignment: .bottom) {
                InspectorSpaceHost(
                    mesh: mesh,
                    playback: playback,
                    tracksTime: followsTime,
                    showGlimpse: tracked,
                    shading: shading,
                    cutCeiling: !showsCeiling,
                    showSurvey: showsMeasurements,
                    showSun: showsSun,
                    resetTrigger: spaceResetTrigger,
                    videoRotationOverride: activeVideo.map { $0.rotationInFile ?? $0.rotation }
                )
                .ignoresSafeArea()

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        if followsTime, effectiveDuration > 0 {
                            CameraPathButton(playback: playback)
                        }
                        Spacer(minLength: 0)
                        spaceMenu(detail)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        } else if isLoading || isLoadingMesh {
            ProgressView()
                .accessibilityLabel("Loading 3D")
        } else if let detail, let url = modelURL(in: detail) {
            ZStack(alignment: .bottomTrailing) {
                ModelFileView(url: url, resetTrigger: spaceResetTrigger)
                    .ignoresSafeArea()
                Menu {
                    Button("Reset View", systemImage: "arrow.counterclockwise") { spaceResetTrigger &+= 1 }
                    quickLookButtons(detail)
                } label: {
                    FloatingMenuLabel(title: "View", symbol: "slider.horizontal.3")
                }
                .buttonStyle(.glass)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .accessibilityIdentifier("inspector.space.view")
            }
        } else {
            ContentUnavailableView("No 3D in this take", systemImage: "cube")
        }
    }

    private func spaceMenu(_ detail: RecordingDetail) -> some View {
        Menu {
            if mesh.triangleCount > 0 {
                Picker("Surface", selection: $shading) {
                    ForEach(shadings) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            }
            Section {
                if mesh.triangleCount > 0 {
                    Toggle("Ceiling", isOn: $showsCeiling)
                }
                if !mesh.surveyPoints.isEmpty {
                    Toggle("Measurements", isOn: $showsMeasurements)
                }
                if mesh.sunDirection != nil {
                    Toggle("Sun", isOn: $showsSun)
                }
            }
            Section {
                Button("Reset View", systemImage: "arrow.counterclockwise") { spaceResetTrigger &+= 1 }
                quickLookButtons(detail)
            }
        } label: {
            FloatingMenuLabel(title: "View", symbol: "slider.horizontal.3")
        }
        .buttonStyle(.glass)
        .accessibilityIdentifier("inspector.space.view")
    }

    private var shadings: [SpaceShadingMode] {
        [.color, .clay, .classes, .wire].filter { mode in
            switch mode {
            case .color: mesh.hasColors
            case .classes: mesh.hasClasses
            case .clay, .wire: true
            }
        }
    }

    @ViewBuilder
    private func quickLookButtons(_ detail: RecordingDetail) -> some View {
        if let url = detail.objectUSDZURL {
            Button("Quick Look Object", systemImage: "eye") { quickLookItem = QuickLookItem(url: url) }
        }
        if let url = detail.roomPlanUSDZURL {
            Button("Quick Look Room", systemImage: "eye") { quickLookItem = QuickLookItem(url: url) }
        }
    }

    private func modelURL(in detail: RecordingDetail) -> URL? {
        detail.objectUSDZURL ?? detail.roomPlanUSDZURL
    }

    private func isTrackedVideo(_ video: VideoStreamRef?, in detail: RecordingDetail) -> Bool {
        guard let video, !mesh.poses.isEmpty else { return false }
        switch meshPoseSource {
        case .scan:
            return video.id == "scan"
        case .take:
            return video.id == "back"
        case .none:
            return false
        }
    }

    /// Mirrors `BundleLibrary.loadMesh(for:)`'s pose-file selection so the 3D frustum and
    /// playback clock only bind to the video stream matching the loaded `path.csv`.
    private static func resolveMeshPoseSource(for detail: RecordingDetail) -> MeshPoseSource {
        let root = detail.bundle.url
        let fm = FileManager.default
        func isNonEmpty(_ rel: String) -> Bool {
            let p = root.appending(path: rel).path
            return ((try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
        let loadedFromScan = isNonEmpty("scan/room_colored.ply") || isNonEmpty("scan/room.obj")
        let hasTakePath = fm.fileExists(atPath: root.appending(path: "take/path.csv").path)
        let hasScanPath = fm.fileExists(atPath: root.appending(path: "scan/path.csv").path)
        if hasTakePath, (detail.scanSharesSpace || !hasScanPath || !loadedFromScan) {
            return .take
        }
        if hasScanPath {
            return .scan
        }
        if hasTakePath {
            return .take
        }
        return .none
    }

    // MARK: - Info

    private var infoTab: some View {
        InspectorInfoPane(
            store: store,
            bundle: currentBundle,
            detail: detail,
            mesh: InspectorMeshCounts(
                points: mesh.vertices.count,
                triangles: mesh.triangleCount,
                cameraPositions: mesh.poses.count
            ),
            notes: notes,
            onToggleCircle: toggleCircle,
            onJumpToTime: jump,
            onOpenScript: { router.openScriptDetail($0) },
            onAssignScript: assignScript
        )
    }

    /// Shows the moment a problem happened.
    private func jump(to seconds: Double) {
        guard let video = activeVideo else { return }
        sound.pause()
        source = .video(video.id)
        pickTab(.preview)
        playback.pause()
        playback.seek(to: max(0, seconds))
    }

    // MARK: - Loading

    private func loadBundle() async {
        guard loadedBundleID != bundle.id else { return }
        videoLoadToken &+= 1
        playback.clearVideo(resetTime: true)
        playback.store = store

        let synced = store.recordings.first { $0.id == bundle.id } ?? bundle
        currentBundle = synced
        notes.load(synced, store: store)
        detail = nil
        mesh = MeshData()
        isLoading = true
        router.inspectorTab = selectedTab

        let loaded = await store.backend?.loadDetail(for: synced)
        guard !Task.isCancelled else { return }

        detail = loaded
        isLoadingMesh = loaded != nil
        isLoading = false
        guard let loaded else {
            settleTab()
            return
        }

        currentBundle = store.recordings.first { $0.id == bundle.id } ?? loaded.bundle
        meshPoseSource = Self.resolveMeshPoseSource(for: loaded)
        selectedVideoID = (loaded.videos.first(where: \.isMain) ?? loaded.videos.first)?.id
        source = Self.openingSource(in: loaded)
        if case .sound(let id) = source, let track = loaded.audioTracks.first(where: { $0.id == id }) {
            sound.select(track, store: store)
        }
        if let video = activeVideo {
            loadVideoStream(video, seekTo: 0, resumePlaying: false)
        }
        syncPlaybackMetrics()
        rebuildTimelineTicks()

        if initialTab == nil, !userPickedTab {
            selectedTab = Self.defaultTab(for: loaded.bundle)
        }
        // The camera path is only known once the 3D data is read, so leave that tab alone for now.
        if selectedTab != .space { settleTab() }

        let loadedMesh = await store.backend?.loadMesh(for: loaded) ?? MeshData()
        guard !Task.isCancelled else { return }
        mesh = loadedMesh
        shading = loadedMesh.hasColors ? .color : .clay
        isLoadingMesh = false
        loadedBundleID = bundle.id
        settleTab()
        syncPlaybackMetrics()
        rebuildTimelineTicks()
    }

    /// Brings the video back after Files or Technical Details covered this screen.
    private func reopenIfNeeded() {
        guard didTeardown else { return }
        didTeardown = false
        if let video = activeVideo {
            loadVideoStream(video, seekTo: playback.currentTime, resumePlaying: false)
        }
    }

    private func closePlayback() {
        didTeardown = true
        videoLoadToken &+= 1
        sound.stop()
        playback.teardown()
        InspectorPlaybackAudioSession.restoreIfNeeded(store: store)
    }

    private static func mayHavePreview(_ bundle: RecordingBundle) -> Bool {
        bundle.hasVideo || bundle.hasHDRI || bundle.hasCleanPlate || bundle.hasDepth
            || bundle.hasRoomTone || bundle.hasIR || LibraryView.hasAudioStems(in: bundle)
    }

    private static func defaultTab(for bundle: RecordingBundle) -> InspectorTab {
        let hasModel = bundle.hasMesh || bundle.hasObjectScan || bundle.hasRoomPlan
        if bundle.isScan, hasModel { return .space }
        if mayHavePreview(bundle) { return .preview }
        return hasModel ? .space : .info
    }

    // MARK: Video

    private var activeVideo: VideoStreamRef? {
        guard let detail else { return nil }
        return detail.videos.first { $0.id == selectedVideoID }
            ?? detail.videos.first(where: \.isMain)
            ?? detail.videos.first
    }

    private func loadVideoStream(_ video: VideoStreamRef, seekTo: Double?, resumePlaying: Bool) {
        videoLoadToken &+= 1
        let token = videoLoadToken
        Task {
            let composition = await store.backend?.makePlaybackComposition(for: video, look: look)
            guard token == videoLoadToken else { return }
            playback.loadVideo(
                video,
                composition: composition,
                seekTo: seekTo,
                resumePlaying: resumePlaying && selectedTab != .info
            )
            syncPlaybackMetrics()
            rebuildTimelineTicks()
        }
    }

    private func switchVideo(to id: String, in detail: RecordingDetail) {
        guard id != activeVideo?.id, let video = detail.videos.first(where: { $0.id == id }) else { return }
        let time = playback.currentTime
        let wasPlaying = playback.isPlaying
        selectedVideoID = id
        loadVideoStream(video, seekTo: time, resumePlaying: wasPlaying)
    }

    private func switchLook(to next: Setup.Screen.PreviewLook) {
        guard next != look else { return }
        look = next
        guard let video = activeVideo else { return }
        videoLoadToken &+= 1
        let token = videoLoadToken
        Task {
            let composition = await store.backend?.makePlaybackComposition(for: video, look: next)
            guard token == videoLoadToken else { return }
            if playback.activeVideoID == video.id {
                playback.applyComposition(composition)
            } else {
                playback.loadVideo(
                    video,
                    composition: composition,
                    seekTo: playback.currentTime,
                    resumePlaying: playback.isPlaying
                )
            }
        }
    }

    // MARK: Timeline

    private var effectiveDuration: Double {
        if playback.hasVideoItem, playback.itemDuration > 0 { return playback.itemDuration }
        return fallbackDuration
    }

    /// Best known length before the video has opened, or for a recording without one.
    private var fallbackDuration: Double {
        Self.recordingDuration(bundle: currentBundle, detail: detail, video: activeVideo, poses: mesh.poses)
    }

    nonisolated static func recordingDuration(
        bundle: RecordingBundle, detail: RecordingDetail?, video: VideoStreamRef?, poses: [CameraPoseSample]
    ) -> Double {
        var lengths = [detail?.bundle.durationSeconds ?? 0, bundle.durationSeconds]
        if let video, SafeNumber.countRange.contains(video.frameCount), SafeNumber.fpsRange.contains(video.fps) {
            lengths.append(Double(video.frameCount) / video.fps)
        }
        if let first = poses.first, let last = poses.last {
            lengths.append(last.tHost - first.tHost)
        }
        lengths.append(detail?.streamStats.compactMap {
            SafeNumber.double($0.lastTHost - $0.firstTHost, in: SafeNumber.secondsRange)
        }.max() ?? 0)
        if let depth = detail?.depthStreams.first, depth.frameCount > 1, SafeNumber.countRange.contains(depth.frameCount) {
            lengths.append(Double(depth.frameCount) / 30)
        }
        return lengths.first { $0 > 0 && SafeNumber.secondsRange.contains($0) } ?? 0
    }

    private var frameRate: Double {
        if let video = activeVideo, SafeNumber.fpsRange.contains(video.fps) { return video.fps }
        return detail?.streamStats.map(\.nominalFPS).first { SafeNumber.fpsRange.contains($0) } ?? 30
    }

    private func syncPlaybackMetrics() {
        playback.updateMetrics(fallbackDuration: fallbackDuration, fps: frameRate)
    }

    private func rebuildTimelineTicks() {
        guard let detail, effectiveDuration > 0 else {
            ticks = []
            return
        }
        let duration = effectiveDuration
        let t0 = detail.firstHostTime
        var seen = Set<Int>()
        var found: [TimelineTick] = []

        func appendTick(seconds: Double, kind: TimelineTick.Kind) {
            guard seconds.isFinite, seconds >= -0.05, seconds <= duration + 0.05 else { return }
            let frac = min(max(seconds / duration, 0), 1)
            let bucket = Int((frac * 600).rounded()) * 4 + kind.rawValue
            if seen.insert(bucket).inserted {
                found.append(TimelineTick(fraction: frac, kind: kind))
            }
        }

        for marker in detail.markers {
            var rel = marker.relativeSeconds
            if (!rel.isFinite || rel < 0), t0 > 0 {
                rel = marker.tHost - t0
            }
            switch marker.kind.lowercased() {
            case "marker":
                appendTick(seconds: rel, kind: .marker)
            case "slate", "chirp":
                appendTick(seconds: rel, kind: .slate)
            case "drop":
                appendTick(seconds: rel, kind: .drop)
            default:
                break
            }
        }

        for event in detail.slateEvents {
            appendTick(seconds: event.tHostScheduled - t0, kind: .slate)
        }

        for drop in detail.drops where drop.kind != .ignoredBoundary {
            appendTick(seconds: drop.tHost - t0, kind: .drop)
        }

        found.sort { $0.kind.rawValue < $1.kind.rawValue }
        ticks = found
    }

}

// MARK: - Supporting Models

private enum PreviewSource: Hashable {
    case video(String)
    case depth(String)
    case light
    case plates
    case sound(String)

    var isStill: Bool { self == .light || self == .plates }

    var symbol: String {
        switch self {
        case .video: "video"
        case .depth: "square.3.layers.3d"
        case .light: "sun.max"
        case .plates: "photo"
        case .sound: "waveform"
        }
    }
}

private struct QuickLookItem: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
}

private struct TimelineTick: Equatable, Sendable {
    enum Kind: Int, Sendable {
        case marker = 0
        case slate = 1
        case drop = 2
    }
    let fraction: Double
    let kind: Kind
}

private struct FloatingMenuLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .frame(minHeight: 30)
    }
}

// MARK: - Playback Controller

private final class PlaybackObserverBag: @unchecked Sendable {
    var player: AVPlayer?
    var timeToken: Any?
    var endObserver: NSObjectProtocol?
    var statusObservation: NSKeyValueObservation?
    var durationObservation: NSKeyValueObservation?
    var timeControlObservation: NSKeyValueObservation?
    var syntheticTask: Task<Void, Never>?

    func detachItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        durationObservation?.invalidate()
        durationObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    func detachAll() {
        syntheticTask?.cancel()
        syntheticTask = nil
        detachItemObservers()
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let timeToken, let player {
            player.removeTimeObserver(timeToken)
            self.timeToken = nil
        }
        player?.pause()
    }

    deinit {
        detachAll()
    }
}

@MainActor
@Observable
private final class InspectorPlaybackController {
    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored let glimpse = SpaceVideoGlimpse()
    @ObservationIgnored private let bag = PlaybackObserverBag()
    @ObservationIgnored weak var store: WitnessStore?
    @ObservationIgnored private var attachedItem: AVPlayerItem?
    @ObservationIgnored private var itemGeneration: UInt64 = 0
    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var isSeeking: Bool = false
    @ObservationIgnored private var pendingSeekTime: Double?
    @ObservationIgnored private var deferredSeekTime: Double?
    @ObservationIgnored private var pendingPlayAfterSeek: Bool = false
    @ObservationIgnored private var isScrubbing: Bool = false
    @ObservationIgnored private var wasPlayingBeforeScrub: Bool = false
    @ObservationIgnored private var didReachEnd: Bool = false

    var currentTime: Double = 0
    var itemDuration: Double = 0
    var fallbackDuration: Double = 0
    var activeFPS: Double = 30
    var isPlaying: Bool = false
    var hasVideoItem: Bool = false
    var isItemReady: Bool = false
    var activeVideoID: String?
    var videoError: String?

    var effectiveDuration: Double {
        if hasVideoItem, itemDuration > 0 { return itemDuration }
        return fallbackDuration
    }

    init() {
        player.actionAtItemEnd = .pause
        bag.player = player
        ensureTimeControlObserver()
    }

    func updateMetrics(fallbackDuration: Double, fps: Double) {
        self.fallbackDuration = fallbackDuration.isFinite ? max(0, fallbackDuration) : 0
        self.activeFPS = (fps.isFinite && fps > 0) ? fps : 30
        let dur = effectiveDuration
        if dur > 0, currentTime > dur {
            currentTime = dur
        }
    }

    func loadVideo(
        _ video: VideoStreamRef,
        composition: AVVideoComposition?,
        seekTo targetTime: Double?,
        resumePlaying: Bool
    ) {
        stopSyntheticClock()
        player.pause()
        detachGlimpse()
        bag.detachItemObservers()

        itemGeneration &+= 1
        seekGeneration &+= 1
        let itemGen = itemGeneration

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        didReachEnd = false
        isItemReady = false
        itemDuration = 0
        videoError = nil
        activeVideoID = video.id
        hasVideoItem = true
        if video.fps > 0, video.fps.isFinite {
            activeFPS = video.fps
        }

        guard FileManager.default.fileExists(atPath: video.url.path) else {
            player.replaceCurrentItem(with: nil)
            hasVideoItem = false
            isPlaying = false
            videoError = "Video file is missing"
            return
        }

        let asset = AVURLAsset(url: video.url)
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = composition
        glimpse.isComposedUpright = (composition != nil)
        item.add(glimpse.output)
        attachedItem = item

        let requestedTime = max(0, targetTime ?? 0)
        currentTime = requestedTime
        if requestedTime > 0.001 {
            deferredSeekTime = requestedTime
        }
        pendingPlayAfterSeek = resumePlaying
        isPlaying = resumePlaying

        bag.statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let statusRaw = observed.status.rawValue
            let errMsg = observed.error?.localizedDescription
            let dur = observed.duration
            let durSeconds: Double? = (dur.isValid && dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0) ? dur.seconds : nil
            Task { @MainActor [weak self] in
                self?.handleItemStatus(
                    generation: itemGen,
                    statusRaw: statusRaw,
                    errorMessage: errMsg,
                    durationSeconds: durSeconds
                )
            }
        }

        bag.durationObservation = item.observe(\.duration, options: [.new]) { [weak self] observed, _ in
            let dur = observed.duration
            let durSeconds: Double? = (dur.isValid && dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0) ? dur.seconds : nil
            guard let durSeconds else { return }
            Task { @MainActor [weak self] in
                guard let self, self.itemGeneration == itemGen else { return }
                self.itemDuration = durSeconds
            }
        }

        bag.endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidPlayToEnd(generation: itemGen)
            }
        }

        ensureTimeControlObserver()
        ensureTimeObserver()
        player.replaceCurrentItem(with: item)
    }

    func applyComposition(_ composition: AVVideoComposition?) {
        guard let item = player.currentItem else { return }
        item.videoComposition = composition
        glimpse.isComposedUpright = (composition != nil)
        glimpse.reset()
        if !isPlaying, item.status == .readyToPlay {
            seek(to: currentTime)
        }
    }

    func clearVideo(resetTime: Bool) {
        stopSyntheticClock()
        player.pause()
        detachGlimpse()
        bag.detachItemObservers()
        itemGeneration &+= 1
        seekGeneration &+= 1
        player.replaceCurrentItem(with: nil)

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        didReachEnd = false
        isPlaying = false
        hasVideoItem = false
        isItemReady = false
        activeVideoID = nil
        itemDuration = 0
        videoError = nil
        if resetTime {
            currentTime = 0
        }
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func teardown() {
        stopSyntheticClock()
        detachGlimpse()
        itemGeneration &+= 1
        seekGeneration &+= 1
        bag.detachAll()
        player.replaceCurrentItem(with: nil)

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        isPlaying = false
        hasVideoItem = false
        isItemReady = false
        activeVideoID = nil
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        isScrubbing = false
        wasPlayingBeforeScrub = false
        let dur = effectiveDuration
        guard dur > 0 else { return }

        if hasVideoItem, let item = player.currentItem {
            guard item.status != .failed else {
                isPlaying = false
                return
            }
            InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: store)
            if item.status == .unknown || !isItemReady {
                pendingPlayAfterSeek = true
                isPlaying = true
                return
            }
            if didReachEnd || currentTime >= dur - 0.04 {
                didReachEnd = false
                isPlaying = true
                seek(to: 0, playWhenDone: true)
            } else if isSeeking {
                pendingPlayAfterSeek = true
                isPlaying = true
            } else {
                ensureTimeControlObserver()
                ensureTimeObserver()
                player.play()
                isPlaying = true
            }
        } else {
            if didReachEnd || currentTime >= dur - 0.02 {
                currentTime = 0
                didReachEnd = false
            }
            isPlaying = true
            startSyntheticClock()
        }
    }

    func pause() {
        isPlaying = false
        pendingPlayAfterSeek = false
        stopSyntheticClock()
        player.pause()
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func step(frames: Int) {
        pause()
        let fps = max(1.0, activeFPS)
        let currentFrame = (currentTime * fps).rounded()
        let targetFrame = max(0, currentFrame + Double(frames))
        seek(to: targetFrame / fps)
    }

    func beginScrub() {
        guard !isScrubbing else { return }
        isScrubbing = true
        wasPlayingBeforeScrub = isPlaying
        if isPlaying {
            pause()
        }
    }

    func scrub(to seconds: Double) {
        seek(to: seconds)
    }

    func endScrub(at seconds: Double) {
        let clamped = clampTime(seconds)
        if abs(clamped - currentTime) > 0.0005 {
            seek(to: clamped)
        }
        isScrubbing = false
        let shouldResume = wasPlayingBeforeScrub
        wasPlayingBeforeScrub = false
        if shouldResume, effectiveDuration > 0, clamped < effectiveDuration - 0.04 {
            play()
        }
    }

    func seek(to seconds: Double, playWhenDone: Bool = false) {
        let clamped = clampTime(seconds)
        currentTime = clamped
        if effectiveDuration > 0, clamped < effectiveDuration - 0.04 {
            didReachEnd = false
        }

        guard hasVideoItem, let item = player.currentItem else {
            if playWhenDone { play() }
            return
        }
        guard item.status != .failed else { return }

        if playWhenDone {
            pendingPlayAfterSeek = true
        }
        if item.status == .unknown || !isItemReady {
            deferredSeekTime = clamped
            return
        }
        deferredSeekTime = nil
        if isSeeking {
            pendingSeekTime = clamped
            return
        }
        performSeek(to: clamped)
    }

    private func performSeek(to seconds: Double) {
        isSeeking = true
        pendingSeekTime = nil
        seekGeneration &+= 1
        let gen = seekGeneration
        let target = CMTime(seconds: seconds, preferredTimescale: 60_000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.performSeek(to: next)
                } else {
                    self.isSeeking = false
                    if self.pendingPlayAfterSeek {
                        self.pendingPlayAfterSeek = false
                        InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: self.store)
                        self.player.play()
                        self.isPlaying = true
                    }
                }
            }
        }
    }

    private func ensureTimeControlObserver() {
        guard bag.timeControlObservation == nil else { return }
        bag.player = player
        bag.timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let statusRaw = observed.timeControlStatus.rawValue
            Task { @MainActor [weak self] in
                guard let self,
                      let status = AVPlayer.TimeControlStatus(rawValue: statusRaw),
                      status == .paused,
                      self.player.timeControlStatus == .paused else { return }
                guard self.hasVideoItem,
                      self.isItemReady,
                      self.isPlaying,
                      !self.isSeeking,
                      !self.isScrubbing,
                      !self.pendingPlayAfterSeek else { return }
                self.isPlaying = false
                InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: self.store)
            }
        }
    }

    private func ensureTimeObserver() {
        guard bag.timeToken == nil else { return }
        bag.player = player
        let interval = CMTime(value: 1, timescale: 30)
        bag.timeToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds: Double? = (time.isValid && time.isNumeric && time.seconds.isFinite) ? time.seconds : nil
            MainActor.assumeIsolated {
                self?.handlePeriodicTime(seconds)
            }
        }
    }

    private func handlePeriodicTime(_ seconds: Double?) {
        guard hasVideoItem, isItemReady, deferredSeekTime == nil, !isScrubbing, !isSeeking, let seconds else { return }
        let clamped = max(0, seconds)
        if itemDuration > 0 {
            currentTime = min(clamped, itemDuration)
        } else {
            currentTime = clamped
        }
    }

    private func handleItemStatus(
        generation: UInt64,
        statusRaw: Int,
        errorMessage: String?,
        durationSeconds: Double?
    ) {
        guard itemGeneration == generation, let status = AVPlayerItem.Status(rawValue: statusRaw) else { return }
        if let durationSeconds {
            itemDuration = durationSeconds
        }
        switch status {
        case .readyToPlay:
            isItemReady = true
            videoError = nil
            if let deferred = deferredSeekTime {
                deferredSeekTime = nil
                let clamped = clampTime(deferred)
                currentTime = clamped
                if pendingPlayAfterSeek, effectiveDuration > 0, clamped >= effectiveDuration - 0.04 {
                    pendingPlayAfterSeek = false
                    isPlaying = false
                    didReachEnd = true
                }
                performSeek(to: clamped)
            } else if pendingPlayAfterSeek, !isSeeking {
                pendingPlayAfterSeek = false
                InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: store)
                player.play()
                isPlaying = true
            }
        case .failed:
            isItemReady = false
            isPlaying = false
            pendingPlayAfterSeek = false
            deferredSeekTime = nil
            videoError = errorMessage ?? ""
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func handleDidPlayToEnd(generation: UInt64) {
        guard itemGeneration == generation else { return }
        player.pause()
        isPlaying = false
        pendingPlayAfterSeek = false
        didReachEnd = true
        if effectiveDuration > 0 {
            currentTime = effectiveDuration
        }
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    private func startSyntheticClock() {
        stopSyntheticClock()
        bag.syntheticTask = Task { @MainActor [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self, self.isPlaying, !self.hasVideoItem else { break }
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                let dt = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                let dur = self.effectiveDuration
                guard dur > 0 else {
                    self.isPlaying = false
                    break
                }
                let next = self.currentTime + min(max(dt, 0), 0.25)
                if next >= dur {
                    self.currentTime = dur
                    self.isPlaying = false
                    self.didReachEnd = true
                    break
                } else {
                    self.currentTime = next
                }
            }
        }
    }

    private func stopSyntheticClock() {
        bag.syntheticTask?.cancel()
        bag.syntheticTask = nil
    }

    private func detachGlimpse() {
        if let prev = attachedItem, prev.outputs.contains(where: { $0 === glimpse.output }) {
            prev.remove(glimpse.output)
        }
        attachedItem = nil
        glimpse.isComposedUpright = false
        glimpse.reset()
    }

    private func clampTime(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        let dur = effectiveDuration
        if dur > 0 {
            return min(max(seconds, 0), dur)
        }
        return max(0, seconds)
    }
}

// MARK: - Playback Hosts

/// These read the playback time so InspectorView does not have to, which keeps its body (and the mesh
/// it compares) from running again on every frame.
private struct InspectorTimelineHost: View {
    let playback: InspectorPlaybackController
    let duration: Double
    let ticks: [TimelineTick]
    let waveform: WaveformData?
    let isCompact: Bool

    var body: some View {
        InspectorTimelineBar(
            currentTime: playback.currentTime,
            duration: duration,
            isPlaying: playback.isPlaying,
            ticks: ticks,
            waveform: waveform,
            isCompact: isCompact,
            onTogglePlay: { playback.togglePlayPause() },
            onScrubChanged: { seconds in
                playback.beginScrub()
                playback.scrub(to: seconds)
            },
            onScrubEnded: { playback.endScrub(at: $0) }
        )
    }
}

private struct SoundTimelineHost: View {
    let store: WitnessStore
    let sound: InspectorSoundPlayer
    let track: AudioTrackRef
    let duration: Double
    let isCompact: Bool

    var body: some View {
        InspectorTimelineBar(
            currentTime: sound.time,
            duration: duration,
            isPlaying: sound.isPlaying,
            ticks: [],
            waveform: nil,
            isCompact: isCompact,
            onTogglePlay: { sound.toggle(track, store: store) },
            onScrubChanged: { sound.scrub(to: $0) },
            onScrubEnded: { sound.endScrub(at: $0, track: track) }
        )
    }
}

private struct InspectorDepthHost: View {
    let store: WitnessStore
    let stream: DepthStreamRef
    let videos: [VideoStreamRef]
    let playback: InspectorPlaybackController
    let duration: Double
    let palette: DepthPalette
    let showsConfidence: Bool

    var body: some View {
        InspectorDepthPane(
            store: store,
            stream: stream,
            currentTime: playback.currentTime,
            duration: duration,
            videos: videos,
            palette: palette,
            showsConfidence: showsConfidence
        )
    }
}

private struct InspectorSpaceHost: View {
    let mesh: MeshData
    let playback: InspectorPlaybackController
    let tracksTime: Bool
    let showGlimpse: Bool
    let shading: SpaceShadingMode
    let cutCeiling: Bool
    let showSurvey: Bool
    let showSun: Bool
    let resetTrigger: Int
    let videoRotationOverride: Int?

    var body: some View {
        SpaceView(
            mesh: mesh,
            time: tracksTime ? playback.currentTime : nil,
            glimpse: showGlimpse ? playback.glimpse : nil,
            shading: shading,
            cutCeiling: cutCeiling,
            showSurvey: showSurvey,
            showSun: showSun,
            isPlaying: playback.isPlaying,
            resetTrigger: resetTrigger,
            videoRotationOverride: videoRotationOverride
        )
    }
}

/// Plays the camera's movement through the 3D scene.
private struct CameraPathButton: View {
    let playback: InspectorPlaybackController

    var body: some View {
        Button {
            playback.togglePlayPause()
        } label: {
            Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(playback.isPlaying ? "Pause camera movement" : "Play camera movement")
        .accessibilityIdentifier("inspector.space.play")
    }
}

// MARK: - Timeline

private struct InspectorTimelineBar: View {
    let currentTime: Double
    let duration: Double
    let isPlaying: Bool
    let ticks: [TimelineTick]
    let waveform: WaveformData?
    let isCompact: Bool
    let onTogglePlay: () -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void

    @State private var isDragging = false
    @State private var lastScrubSeconds: Double?
    @GestureState private var isGestureActive = false

    private static let inset: CGFloat = 6
    private static let trackCenter: CGFloat = 22
    private static let waveformTop: CGFloat = 38
    private static let waveformHeight: CGFloat = 26

    private var showsWaveform: Bool { !isCompact && waveform?.peaks.isEmpty == false }
    private var elapsed: String { Formatters.duration(currentTime, showTenths: true) }
    private var total: String { Formatters.duration(duration, showTenths: true) }

    var body: some View {
        Group {
            if isCompact {
                HStack(spacing: 10) {
                    playButton
                    Text(elapsed)
                    scrubber
                    Text(total).foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
                .padding(.trailing, 16)
            } else {
                VStack(spacing: 0) {
                    scrubber
                    ZStack {
                        HStack {
                            Text(elapsed)
                            Spacer()
                            Text(total).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, Self.inset)
                        playButton
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 4)
            }
        }
        .font(.footnote.weight(.medium))
        .monospacedDigit()
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var playButton: some View {
        Button(action: onTogglePlay) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.title2)
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(.primary)
                .frame(width: 48, height: WT.hitMin)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .accessibilityIdentifier("inspector.play_pause")
    }

    private var scrubber: some View {
        GeometryReader { geo in
            Canvas { context, size in draw(in: &context, size: size) }
                .contentShape(.rect)
                .gesture(scrubGesture(width: geo.size.width))
                .onChange(of: isGestureActive) { _, active in
                    // The system can cancel a drag without ending it.
                    guard !active, isDragging else { return }
                    isDragging = false
                    let target = lastScrubSeconds ?? currentTime
                    lastScrubSeconds = nil
                    onScrubEnded(target)
                }
        }
        .frame(height: showsWaveform ? Self.waveformTop + Self.waveformHeight + 2 : WT.hitMin)
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue("\(elapsed) of \(total)")
        .accessibilityIdentifier("inspector.scrubber")
        .accessibilityAdjustableAction { direction in
            let step = max(0.1, duration * 0.05)
            let target = direction == .increment ? min(duration, currentTime + step) : max(0, currentTime - step)
            onScrubChanged(target)
            onScrubEnded(target)
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let inset = Self.inset
        let usable = max(1, size.width - inset * 2)
        let middle = Self.trackCenter
        let fraction = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
        let headX = inset + usable * CGFloat(fraction)

        let height: CGFloat = isDragging ? 8 : 6
        let track = CGRect(x: inset, y: middle - height / 2, width: usable, height: height)
        context.fill(Path(roundedRect: track, cornerRadius: height / 2), with: .color(.white.opacity(0.22)))
        var played = track
        played.size.width = max(height, headX - inset)
        context.fill(Path(roundedRect: played, cornerRadius: height / 2), with: .color(.white.opacity(0.85)))

        for tick in ticks {
            let tall: CGFloat = tick.kind == .drop ? 16 : 13
            let color: Color = switch tick.kind {
            case .marker: .white
            case .slate: WT.warn
            case .drop: WT.tally
            }
            let x = inset + usable * CGFloat(tick.fraction)
            context.fill(
                Path(roundedRect: CGRect(x: x - 1, y: middle - tall / 2, width: 2, height: tall), cornerRadius: 1),
                with: .color(color)
            )
        }

        if showsWaveform, let waveform {
            let length = waveform.durationSeconds > 0 && duration > 0
                ? min(1, waveform.durationSeconds / duration) : 1
            let bars = max(1, Int(usable * CGFloat(length) / 3))
            let center = Self.waveformTop + Self.waveformHeight / 2
            for bar in 0..<bars {
                let first = bar * waveform.peaks.count / bars
                let last = max(first + 1, (bar + 1) * waveform.peaks.count / bars)
                let peak = waveform.peaks[first..<min(last, waveform.peaks.count)]
                    .reduce(Float(0)) { max($0, $1.isFinite ? abs($1) : 0) }
                // A square root keeps quiet speech visible at this size.
                let tall = max(2, CGFloat(min(1, peak).squareRoot()) * Self.waveformHeight)
                let x = inset + CGFloat(bar) * 3
                context.fill(
                    Path(roundedRect: CGRect(x: x, y: center - tall / 2, width: 2, height: tall), cornerRadius: 1),
                    with: .color(.white.opacity(x < headX ? 0.8 : 0.3))
                )
            }
        }

        let knob: CGFloat = isDragging ? 18 : 14
        context.fill(
            Path(ellipseIn: CGRect(x: headX - knob / 2, y: middle - knob / 2, width: knob, height: knob)),
            with: .color(.white)
        )
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        func seconds(at x: CGFloat) -> Double {
            let usable = max(1, width - Self.inset * 2)
            return Double(min(max((x - Self.inset) / usable, 0), 1)) * duration
        }
        return DragGesture(minimumDistance: 0)
            .updating($isGestureActive) { _, state, _ in state = true }
            .onChanged { value in
                isDragging = true
                let target = seconds(at: value.location.x)
                lastScrubSeconds = target
                onScrubChanged(target)
            }
            .onEnded { value in
                isDragging = false
                lastScrubSeconds = nil
                onScrubEnded(seconds(at: value.location.x))
            }
    }
}

// MARK: - 3D Model Files

/// Shows an object or room model that has no scanned mesh beside it. Drag to turn, pinch to zoom.
private struct ModelFileView: View {
    let url: URL
    let resetTrigger: Int

    @State private var isReady = false
    @State private var didFail = false

    var body: some View {
        RealityView { content in
            content.camera = .virtual
            do {
                let model = try await Entity(contentsOf: url)
                // Fit any size, from a mug to a warehouse, into the same view.
                let bounds = model.visualBounds(relativeTo: nil)
                let scale = 1 / max(bounds.extents.max(), 0.001)
                model.scale *= scale
                model.position -= bounds.center * scale
                content.add(model)

                let camera = PerspectiveCamera()
                camera.look(at: .zero, from: [0.9, 0.9, 1.5], relativeTo: nil)
                content.add(camera)
                isReady = true
            } catch {
                didFail = true
            }
        }
        .realityViewCameraControls(.orbit)
        .id(resetTrigger)
        .overlay {
            if didFail {
                ContentUnavailableView("This model can’t be shown", systemImage: "cube")
            } else if !isReady {
                ProgressView()
            }
        }
        .accessibilityLabel("3D model. Drag to turn, pinch to zoom.")
        .accessibilityIdentifier("inspector.space.model")
    }
}

// MARK: - Pinch-Zoomable Still Image View (HDRI & Clean Plates)

private struct ZoomableImageView: View {
    let image: UIImage
    @Binding var isZoomed: Bool
    var resetToken: Int = 0

    @State private var scale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero
    @GestureState private var isPanning: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let next = min(max(baseScale * value.magnification, 1.0), 6.0)
                            scale = next
                            let raw = CGSize(
                                width: baseOffset.width + dragTranslation.width,
                                height: baseOffset.height + dragTranslation.height
                            )
                            offset = clamp(raw, scale: next, in: geo.size)
                            isZoomed = next > 1.01
                        }
                        .onEnded { _ in
                            if scale <= 1.02 {
                                reset(animated: true)
                            } else {
                                baseScale = scale
                                if !isPanning && dragTranslation == .zero {
                                    baseOffset = offset
                                }
                                isZoomed = true
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 2)
                        .updating($isPanning) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            dragTranslation = value.translation
                            let raw = CGSize(
                                width: baseOffset.width + dragTranslation.width,
                                height: baseOffset.height + dragTranslation.height
                            )
                            offset = clamp(raw, scale: scale, in: geo.size)
                        }
                        .onEnded { _ in
                            baseOffset = offset
                            dragTranslation = .zero
                        },
                    isEnabled: scale > 1.01
                )
                .onChange(of: isPanning) { _, panning in
                    if !panning, dragTranslation != .zero {
                        baseOffset = offset
                        dragTranslation = .zero
                    }
                }
                .onTapGesture(count: 2) {
                    if scale > 1.01 {
                        reset(animated: true)
                    } else {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            scale = 2.5
                            baseScale = 2.5
                            offset = .zero
                            baseOffset = .zero
                            dragTranslation = .zero
                        }
                        isZoomed = true
                    }
                }
        }
        .clipped()
        .onChange(of: resetToken) { _, _ in
            reset(animated: true)
        }
        .onChange(of: image.size) { _, _ in
            reset(animated: false)
        }
    }

    private func reset(animated: Bool) {
        let apply = {
            scale = 1.0
            baseScale = 1.0
            offset = .zero
            baseOffset = .zero
            dragTranslation = .zero
        }
        if animated {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion), apply)
        } else {
            apply()
        }
        isZoomed = false
    }

    private func clamp(_ raw: CGSize, scale: CGFloat, in container: CGSize) -> CGSize {
        guard container.width > 1, container.height > 1, image.size.width > 0, image.size.height > 0 else {
            return .zero
        }
        let imgAspect = image.size.width / image.size.height
        let fitted = ViewfinderGeometry.fittedRect(in: container, aspect: imgAspect)
        let maxX = max(0, (fitted.width * scale - container.width) * 0.5)
        let maxY = max(0, (fitted.height * scale - container.height) * 0.5)
        return CGSize(
            width: min(max(raw.width, -maxX), maxX),
            height: min(max(raw.height, -maxY), maxY)
        )
    }
}
