#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// The camera controls for simulator screenshots. Words after the colon combine with "+":
/// - `prostrip[:<value>|lock][+help][+manual][+at<number>][+speed][+24][+one][+lidaroff][+locked][+clash][+wide|+narrow]`,
///   value is fps, shutter, iris, iso, wb, tint or focus
/// - `looks[:<look>|imports][+end][+ax]`, ax is a large accessibility text size
/// - `controls[:<page>][+stereo][+look][+exposure][+add][+clash|+nodepth][+ax]`, page 2 and up scrolls down one screen
///   at a time, exposure opens Exposure & Focus, add shows the "+" sheet instead
///
/// `+loading` stays in the first moments of a launch, before the cameras are known. `+loads` leaves them after 6 seconds.
/// `+waiting` knows the cameras, but none has reported yet. Every view also takes a text size: `+xl`, `+ax` or `+ax5`.
struct ControlsGallery: View {
    let kind: String
    let words: [String]
    let router: WitnessRouter
    private let appStore: WitnessStore

    @State private var isReady = false
    /// A store no camera reports to, so it stays as staged.
    @State private var stagedStore: WitnessStore?

    private var store: WitnessStore { stagedStore ?? appStore }

    init(kind: String, arg: String?, store: WitnessStore, router: WitnessRouter) {
        self.kind = kind
        words = arg?.split(separator: "+").map(String.init) ?? []
        appStore = store
        self.router = router
    }

    private var value: ProValue? { words.lazy.compactMap(ProValue.init(rawValue:)).first }

    private var typeSize: DynamicTypeSize {
        words.contains("ax5") ? .accessibility5 : words.contains("ax") ? .accessibility2 : words.contains("xl") ? .xLarge : .large
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()
            if isReady {
                switch kind {
                case "prostrip": strips
                case "looks": looks
                default: controls
                }
            }
        }
        .tint(WT.ink)
        .dynamicTypeSize(typeSize)
        .task {
            // The simulated camera starts first, so its first reading does not undo these.
            try? await Task.sleep(for: .milliseconds(600))
            if !Set(words).isDisjoint(with: ["loading", "loads", "waiting"]) { stagedStore = Self.launching(like: appStore) }
            if words.contains("waiting") { store.gear = appStore.gear }
            seed()
            isReady = true
            if words.contains("loads") { await finishLaunch() }
            // The picker reads the real look library as it opens, so samples go in after that.
            guard words.contains("imports") else { return }
            try? await Task.sleep(for: .milliseconds(800))
            importSamples()
        }
    }

    // MARK: Strip

    /// A strip with its explainer open needs the whole height, as it has over the real picture.
    private var isTall: Bool { words.contains("help") || words.contains("lock") }

    private var strips: some View {
        VStack(spacing: 0) {
            backdrop(Color(white: 0.96), bars: Color(white: 0.78)) {
                if !isTall { strip.padding(.bottom, 14) }
            }
            backdrop(Color(white: 0.46), bars: Color(white: 0.36)) {
                VStack(spacing: 14) {
                    if !isTall { strip }
                    Circle()
                        .strokeBorder(.white, lineWidth: 4)
                        .frame(width: WT.shutterSize, height: WT.shutterSize)
                }
                .padding(.bottom, 34)
            }
        }
        .overlay {
            if isTall { strip }
        }
        .ignoresSafeArea()
    }

    private var strip: some View {
        ProStripView(store: store, router: router, opened: value, help: isTall)
            .frame(width: words.contains("wide") ? 760 : words.contains("narrow") ? 355 : nil)
            .padding(.horizontal, 10)
            .scaleEffect(words.contains("wide") ? 0.5 : 1)
    }

    private func backdrop(_ color: Color, bars: Color, @ViewBuilder content: () -> some View) -> some View {
        ZStack(alignment: .bottom) {
            color
            HStack(spacing: 44) {
                ForEach(0..<5, id: \.self) { _ in bars.frame(width: 34) }
            }
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    // MARK: Sheets

    private var looks: some View {
        scrolled(to: words.contains("end") ? 2 : 1) {
            NavigationStack {
                LookPickerView(store: store)
                    .navigationTitle("Look")
                    .navigationBarTitleDisplayMode(.inline)
                    .containerBackground(.clear, for: .navigation)
            }
        }
    }

    private var controls: some View {
        scrolled(to: words.lazy.compactMap { Int($0) }.first ?? 1) {
            if words.contains("add") {
                AddSheet(store: store, router: router)
            } else {
                ProDrawerView(store: store, router: router, pickingLook: words.contains("look"))
            }
        }
    }

    /// A sheet cannot be scrolled from launch arguments, so later pages lay it out tall and slide it up.
    private func scrolled(to page: Int, @ViewBuilder content: @escaping () -> some View) -> some View {
        GeometryReader { proxy in
            let screen = proxy.size.height
            content()
                .frame(height: screen * CGFloat(max(page, 1)))
                .offset(y: -(screen * CGFloat(max(page, 1) - 1)))
        }
        .background(WT.sheet)
    }

    // MARK: State

    private static func launching(like live: WitnessStore) -> WitnessStore {
        let store = WitnessStore()
        store.isSimulated = false
        store.gear = .empty
        store.didDiscoverGear = false
        store.setup = live.setup
        store.mode = live.mode
        store.isFront = live.isFront
        return store
    }

    /// The cameras are known first, and the first reading follows.
    private func finishLaunch() async {
        try? await Task.sleep(for: .seconds(6))
        store.gear = appStore.gear
        try? await Task.sleep(for: .seconds(2))
        store.reading = appStore.reading
    }

    private func seed() {
        if words.contains("exposure") { router.controlsPath = [.pro] }
        if words.contains("one") { store.backend?.setRecordBothCameras(false) }
        if words.contains("stereo") { store.gear.supportsStereoDepth = true }
        if words.contains("lidaroff") { store.updateSetup { $0.lidar = false } }
        if words.contains("24") {
            LeadFormat(store: store).update(store, keep: .rate) { $0.fps = 24 }
        }
        if words.contains("speed") { store.setShutter(.speed(60), lead: LeadFormat(store: store)) }
        if words.contains("manual"), let value { store.setProAuto(value, false, lead: LeadFormat(store: store)) }
        if let value, let next = words.lazy.compactMap({ $0.hasPrefix("at") ? Double($0.dropFirst(2)) : nil }).first {
            store.setProValue(value, to: next, isSettled: true, lead: LeadFormat(store: store))
        }
        if words.contains("clash") {
            // One camera at 120 fps is faster than LiDAR depth can follow.
            store.backend?.setRecordBothCameras(false)
            store.updateSetup {
                $0.live = false
                $0[keyPath: $0.lead(front: store.isFront)].fps = 120
            }
        }
        if words.contains("nodepth") {
            store.sessionOwner = .avCapture(multiCam: true)
            store.updateDepthStepDown(CaptureDepth(room: true))
        }
        if words.contains("locked") { store.backend?.setVFXLock(true) }
        if let look = words.lazy.compactMap(BuiltInLook.init(rawValue:)).first {
            store.updateSetup { setup in
                setup.screen.look = .customLUT
                setup.screen.customLUT = look.filename
            }
        }
    }

    /// Two throwaway files outside the look library, so nothing stays behind in it.
    private func importSamples() {
        let folder = FileManager.default.temporaryDirectory
        store.luts = [(BuiltInLook.filmic, "Day exterior"), (.cool, "Night, first pass")].compactMap { look, title in
            let url = folder.appending(path: "\(title).cube")
            guard (try? Data(look.cubeFileText(for: .appleLog).utf8).write(to: url)) != nil else { return nil }
            return LUTItem(filename: url.lastPathComponent, title: title, kind: .threeD, size: 33, url: url)
        }
    }
}
#endif