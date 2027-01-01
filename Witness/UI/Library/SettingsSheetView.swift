import ARKit
import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings: ten rows people need, and one Advanced page for the rest.
struct SettingsSheetView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .title3) private var setupIconWidth: CGFloat = 30

    @State private var showFolderPicker = false
    @State private var isAddingDrive = false
    @State private var driveError: String?
    @State private var showPhotosDenied = false

    var body: some View {
        NavigationStack(path: $router.settingsPath) {
            Form {
                setupSection
                permissionSection
                recordingSection
                moreSection
                aboutSection
            }
            .witnessSheetForm()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("settings.close")
                }
            }
            .navigationDestination(for: SettingsPage.self) { page in
                switch page {
                case .advanced: AdvancedSettingsView(store: store)
                }
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): addDrive(url)
            case .failure(let error): driveError = error.localizedDescription
            }
        }
        .alert(
            "Couldn’t use this drive",
            isPresented: Binding(get: { driveError != nil }, set: { if !$0 { driveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(driveError ?? "")
        }
        .alert("Photos access is off", isPresented: $showPhotosDenied) {
            Button("Open Settings") { WT.openAppSettings() }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear(perform: refresh)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
    }

    private func refresh() {
        store.backend?.refreshStorageTargets()
        store.backend?.refreshPermissions()
    }

    // MARK: - Setup

    private var setupChoices: [AppSetupMode] {
        AppSetupMode.allCases.filter { $0 != .scan }
    }

    private var setupSection: some View {
        Section {
            ForEach(setupChoices) { mode in
                let isCurrent = store.setupMode == mode
                Button {
                    choose(mode)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: mode.symbol)
                            .font(.title3)
                            .foregroundStyle(Color.primary)
                            .frame(width: setupIconWidth)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title)
                                .foregroundStyle(Color.primary)
                            Text(shortDetail(mode))
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.primary)
                            .opacity(isCurrent ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .disabled(store.phase.isBusy)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityIdentifier("settings.setup.\(mode.rawValue)")
            }
        } header: {
            Text("Setup")
        } footer: {
            Text("Sets your default camera, mode, and exports.")
        }
    }

    private func shortDetail(_ mode: AppSetupMode) -> String {
        switch mode {
        case .companion: "Mounted on your main camera"
        case .solo: "Both cameras and depth"
        case .scan: "3D models and floor plans"
        }
    }

    private func choose(_ mode: AppSetupMode) {
        guard mode != store.setupMode else { return }
        WT.hapticSelect()
        // Apply before closing, so the camera resumes once and in the right mode.
        store.backend?.applySetupMode(mode)
        onClose()
    }

    // MARK: - Permissions (only when something needed is off)

    private var permissionProblem: String? {
        switch (store.permissions.camera == .denied, store.permissions.microphone == .denied) {
        case (true, true): "Camera and microphone access are off"
        case (true, false): "Camera access is off"
        case (false, true): "Microphone access is off"
        case (false, false): nil
        }
    }

    @ViewBuilder
    private var permissionSection: some View {
        if let permissionProblem {
            Section {
                HStack(spacing: 12) {
                    Label {
                        Text(permissionProblem)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(WT.caution)
                    }
                    Spacer(minLength: 8)
                    Button("Open Settings") { WT.openAppSettings() }
                        .buttonStyle(.bordered)
                        .frame(minHeight: WT.hitMin)
                        .accessibilityIdentifier("settings.permission.open_settings")
                }
            }
        }
    }

    // MARK: - Recording

    private var recordingSection: some View {
        Section("Recording") {
            VideoQualityMenu(store: store)
                .disabled(store.phase.isBusy)
                .accessibilityIdentifier("settings.quality")

            if store.gear.supportsMultiCam {
                Toggle("Record Both Cameras", isOn: Binding(
                    get: { store.recordsBothCameras },
                    set: { store.backend?.setRecordBothCameras($0) }
                ))
                .witnessSwitch()
                .disabled(store.phase.isBusy)
                .accessibilityIdentifier("settings.both_cameras")
            }

            Toggle("Save a Copy to Photos", isOn: Binding(
                get: { store.setup.files.photos },
                set: { setSavesToPhotos($0) }
            ))
            .witnessSwitch()
            .accessibilityIdentifier("settings.photos")

            saveToMenu
        }
    }

    private func setSavesToPhotos(_ isOn: Bool) {
        store.setPreference { $0.files.photos = isOn }
        guard isOn else { return }
        Task { @MainActor in
            if store.permissions.photos == .undetermined {
                await store.backend?.requestOptionalPermission(.photos)
            }
            // A switch that is on but saves nothing would be worse than one that turns itself off.
            if store.permissions.photos == .denied {
                store.setPreference { $0.files.photos = false }
                showPhotosDenied = true
            }
        }
    }

    // MARK: - Save To

    private var drives: [StorageTarget] {
        store.storageTargets.filter { $0.kind == .externalFolder }
    }

    private var activeDrive: StorageTarget? {
        drives.first { $0.id == store.activeStorageTarget?.id }
    }

    private var saveToValue: String {
        if isAddingDrive { return "Connecting…" }
        guard let activeDrive else { return "This iPhone" }
        return activeDrive.isConnected ? activeDrive.name : "\(activeDrive.name), not connected"
    }

    private var saveToMenu: some View {
        Menu {
            if let iPhone = store.storageTargets.first(where: { $0.kind == .internalDisk }) {
                targetButton(iPhone, name: "This iPhone", isCurrent: activeDrive == nil)
            }
            ForEach(drives) { drive in
                targetButton(drive, name: drive.name, isCurrent: drive.id == activeDrive?.id)
            }
            Divider()
            Button("Use External Drive…", systemImage: "externaldrive.badge.plus", action: pickDrive)
            if !drives.isEmpty {
                Menu("Remove Drive", systemImage: "minus.circle") {
                    ForEach(drives) { drive in
                        Button(drive.name, role: .destructive) {
                            store.backend?.removeExternalStorageFolder(id: drive.id)
                        }
                    }
                }
            }
        } label: {
            LabeledContent("Save To") {
                HStack(spacing: 4) {
                    Text(saveToValue).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote)
                }
            }
        }
        .disabled(isAddingDrive || store.phase.isBusy)
        .accessibilityIdentifier("settings.save_to")
    }

    private func targetButton(_ target: StorageTarget, name: String, isCurrent: Bool) -> some View {
        Button {
            guard !isCurrent else { return }
            WT.hapticSelect()
            store.backend?.selectStorageTarget(id: target.id)
        } label: {
            if isCurrent { Image(systemName: "checkmark") }
            Text(name)
            Text(target.isConnected ? "\(Formatters.bytes(target.freeBytes)) free" : "Not connected")
        }
        .disabled(!target.isConnected || target.url == nil)
    }

    private func pickDrive() {
        Task { @MainActor in
            #if !targetEnvironment(simulator)
            if store.gear.supportsExternalStorage, AVExternalStorageDevice.authorizationStatus == .notDetermined {
                await store.backend?.requestOptionalPermission(.externalStorage)
            }
            #endif
            showFolderPicker = true
        }
    }

    private func addDrive(_ url: URL) {
        guard let backend = store.backend else { return }
        isAddingDrive = true
        let isScoped = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            defer {
                if isScoped { url.stopAccessingSecurityScopedResource() }
                isAddingDrive = false
            }
            do {
                try await backend.addExternalStorageFolder(url)
                WT.hapticNotify(.success)
            } catch {
                WT.hapticNotify(.error)
                driveError = error.localizedDescription
            }
        }
    }

    // MARK: - Send to Mac & Advanced

    private var moreSection: some View {
        Section {
            Button {
                router.openOffload(nil)
            } label: {
                HStack(spacing: 8) {
                    Text("Send to Mac")
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 8)
                    if store.offload.isRunning {
                        Text("On").foregroundStyle(Color.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("settings.offload")

            NavigationLink("Advanced", value: SettingsPage.advanced)
                .accessibilityIdentifier("settings.advanced")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section("About") {
            Button {
                onClose()
                router.onboardingStep = .welcome
                router.showOnboarding = true
            } label: {
                Text("Replay Welcome")
                    .foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("settings.replay_onboarding")

            webLink("Send Feedback", id: "settings.feedback",
                    destination: URL(string: "https://github.com/anomalyco/witness/issues")!)
            webLink("Privacy Policy", id: "settings.privacy_policy",
                    destination: URL(string: "https://github.com/anomalyco/witness/blob/main/PRIVACY.md")!)

            LabeledContent("Version") {
                Text(versionText).monospacedDigit()
            }
            .accessibilityIdentifier("settings.version")
        }
    }

    private func webLink(_ title: String, id: String, destination: URL) -> some View {
        Link(destination: destination) {
            HStack {
                Text(title)
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
    }

    private var versionText: String {
        func value(_ key: String, fallback: String) -> String {
            let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String
            return raw.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        return "\(value("CFBundleShortVersionString", fallback: "2.0")) (\(value("CFBundleVersion", fallback: "6")))"
    }
}

private extension WitnessStore {
    /// Changes the setup in use, which tells the camera, then every other preset, so all of them agree.
    func setPreference(_ edit: (inout Setup) -> Void) {
        updateSetup(edit)
        ways.updateAll(edit)
    }

    func preference<Value>(_ path: WritableKeyPath<Setup, Value>) -> Binding<Value> {
        Binding(
            get: { self.setup[keyPath: path] },
            set: { value in self.setPreference { $0[keyPath: path] = value } }
        )
    }
}

// MARK: - Advanced

private struct AdvancedSettingsView: View {
    let store: WitnessStore

    @AppStorage("witness.offload.requirePIN") private var requirePIN = true
    @State private var testingDriveID: String?
    @State private var driveSpeeds: [String: Double] = [:]

    #if DEBUG || targetEnvironment(simulator)
    @State private var isLoadingDemo = false
    #endif

    private var drives: [StorageTarget] {
        store.storageTargets.filter { $0.kind != .internalDisk && $0.isConnected && $0.url != nil }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Require PIN", isOn: $requirePIN)
                    .witnessSwitch()
                    .accessibilityIdentifier("settings.require_pin")
            } header: {
                Text("Send to Mac")
            } footer: {
                if !requirePIN { Text("Anyone on the same Wi-Fi can copy your recordings.") }
            }

            Section {
                Toggle("Use Internet Time", isOn: store.preference(\.files.ntpSync))
                    .witnessSwitch()
                    .accessibilityIdentifier("settings.internet_time")
                Toggle("Show Timecode", isOn: store.preference(\.screen.showTimecode))
                    .witnessSwitch()
                    .accessibilityIdentifier("settings.show_timecode")
                Picker("Timecode Source", selection: store.preference(\.files.timecode)) {
                    ForEach(Setup.Files.TimecodeSource.allCases, id: \.self) { source in
                        Text(label(source)).tag(source)
                    }
                }
                .accessibilityIdentifier("settings.timecode_source")
            } footer: {
                Text("Internet time comes from time.apple.com when you start recording.")
            }

            Section {
                Picker("Light Map Size", selection: store.preference(\.hdri.resolutionWidth)) {
                    ForEach([1024, 2048, 4096], id: \.self) { width in
                        Text("\(width / 1024)K").tag(width)
                    }
                }
                .accessibilityIdentifier("settings.light_map_size")
            }

            Section {
                Toggle("Swap Front and Back Mics", isOn: store.preference(\.sound.foaFlipX))
                    .witnessSwitch()
                    .accessibilityIdentifier("settings.swap_mics")
            }

            if ARWorldTrackingConfiguration.supportsUserFaceTracking {
                Section {
                    Toggle("Capture My Expressions While Scanning", isOn: store.preference(\.scan.face))
                        .witnessSwitch()
                        .accessibilityIdentifier("settings.capture_expressions")
                } footer: {
                    Text("The front camera saves your face movement in the recording while you make a Mesh scan.")
                }
            }

            if !drives.isEmpty {
                Section {
                    ForEach(drives) { drive in
                        speedTestRow(drive)
                    }
                }
            }

            Section {
                NavigationLink("Diagnostics") { DiagnosticsSettingsView(store: store) }
                    .accessibilityIdentifier("settings.diagnostics")
                NavigationLink("Device") { DeviceSettingsView(gear: store.gear) }
                    .accessibilityIdentifier("settings.device")
            }

            #if DEBUG || targetEnvironment(simulator)
            Section {
                Button(action: loadDemoTakes) {
                    HStack {
                        Text("Load Demo Takes")
                            .foregroundStyle(Color.primary)
                        Spacer()
                        if isLoadingDemo { ProgressView() }
                    }
                    .contentShape(Rectangle())
                }
                .disabled(isLoadingDemo)
                .accessibilityIdentifier("settings.seed_demo")
            }
            #endif
        }
        .witnessSheetForm()
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func label(_ source: Setup.Files.TimecodeSource) -> String {
        switch source {
        case .rtc: "Time of Day"
        case .frameCount: "Frame Count"
        case .external: "External"
        }
    }

    private func speedTestRow(_ drive: StorageTarget) -> some View {
        Button {
            testSpeed(of: drive)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Drive Speed Test")
                        .foregroundStyle(Color.primary)
                    Text(drive.name)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
                Spacer(minLength: 8)
                if testingDriveID == drive.id {
                    ProgressView()
                } else if let speed = driveSpeeds[drive.id] ?? drive.measuredWriteMBps, speed.isFinite, speed > 0 {
                    Text(String(format: "%.0f MB/s", speed))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .disabled(testingDriveID != nil || store.phase.isBusy)
        .accessibilityIdentifier("settings.bench.\(drive.id)")
    }

    private func testSpeed(of drive: StorageTarget) {
        guard testingDriveID == nil else { return }
        WT.hapticLight()
        testingDriveID = drive.id
        Task { @MainActor in
            // The backend explains a failed test in its own message.
            if let speed = await store.backend?.benchmarkStorageTarget(id: drive.id), speed.isFinite, speed > 0 {
                driveSpeeds[drive.id] = speed
                WT.hapticNotify(.success)
            }
            testingDriveID = nil
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    private func loadDemoTakes() {
        guard !isLoadingDemo else { return }
        WT.hapticLight()
        isLoadingDemo = true
        Task { @MainActor in
            await store.backend?.seedDemoBundlesIfNeeded(force: true)
            await store.backend?.refreshLibrary()
            isLoadingDemo = false
            store.showToast("Demo takes loaded")
        }
    }
    #endif
}

// MARK: - Diagnostics

private struct DiagnosticsSettingsView: View {
    let store: WitnessStore

    var body: some View {
        let t = store.telemetry
        Form {
            Section("iPhone") {
                row("Temperature", WT.thermalLabel(t.thermalLevel))
                row("System Pressure", pressureText)
                row("Battery", batteryText)
            }
            Section("Recording") {
                row("Camera", store.sessionOwner.label)
                row("Write Speed", megabytes(t.writeSpeedMBps))
                row("Expected Speed", megabytes(t.estimatedMBps))
                row("Buffer Used", WT.percentString(t.bufferPressure))
            }
            Section {
                row("Camera Hardware", WT.percentString(t.hardwareCost))
                row("System", WT.percentString(t.systemPressureCost))
            } header: {
                Text("Two-camera load")
            } footer: {
                Text("At 100%, both cameras cannot run together.")
            }
            Section("Timecode") {
                row("Now", t.timecode.isEmpty ? "00:00:00:00" : t.timecode)
                if !t.timecodeSourceName.isEmpty {
                    row("Source", t.timecodeSourceName)
                }
                row("Status", t.externalSyncActive ? "External sync" : t.timecodeLocked ? "Locked" : "Not locked")
            }
        }
        .witnessSheetForm()
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value).monospacedDigit()
        }
    }

    private func megabytes(_ value: Double) -> String {
        String(format: "%.1f MB/s", value.isFinite ? max(0, value) : 0)
    }

    private var pressureText: String {
        let t = store.telemetry
        let level = t.pressureLevel.isEmpty ? "Nominal" : t.pressureLevel.replacingOccurrences(of: "_", with: " ").capitalized
        let factors = t.pressureFactors.filter { !$0.isEmpty }
        return factors.isEmpty ? level : "\(level) (\(factors.joined(separator: ", ")))"
    }

    private var batteryText: String {
        let t = store.telemetry
        guard t.batteryLevel.isFinite, t.batteryLevel >= 0 else { return t.batteryCharging ? "Charging" : "—" }
        let percent = WT.percentString(Double(t.batteryLevel))
        return t.batteryCharging ? "\(percent), charging" : percent
    }
}

// MARK: - Device

private struct DeviceSettingsView: View {
    let gear: Gear

    private struct Capability: Identifiable {
        let title: String
        let isSupported: Bool
        var id: String { title }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Model", value: gear.deviceModel.isEmpty ? "iPhone" : gear.deviceModel)
                LabeledContent("iOS") {
                    Text(systemVersion).monospacedDigit()
                }
            } footer: {
                if gear.isSimulated { Text("Showing a simulated iPhone.") }
            }

            Section("Lenses") {
                if lenses.isEmpty {
                    Text("None found").foregroundStyle(.secondary)
                }
                ForEach(Array(lenses.enumerated()), id: \.offset) { _, lens in
                    LabeledContent(name(lens)) {
                        Text(optics(lens)).monospacedDigit()
                    }
                }
            }

            Section("Features") {
                ForEach(capabilities) { item in
                    LabeledContent(item.title) {
                        Image(systemName: item.isSupported ? "checkmark" : "minus")
                            .fontWeight(.semibold)
                            .foregroundStyle(item.isSupported ? Color.primary : Color.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.title)
                    .accessibilityValue(item.isSupported ? "Available" : "Not available")
                }
            }
        }
        .witnessSheetForm()
        .navigationTitle("Device")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var systemVersion: String {
        let raw = gear.osVersion.isEmpty ? UIDevice.current.systemVersion : gear.osVersion
        return raw.hasPrefix("iOS ") ? String(raw.dropFirst(4)) : raw
    }

    /// LiDAR is listed as a feature, and the front wide lens is the TrueDepth camera.
    private var lenses: [Gear.Lens] {
        gear.lenses
            .filter { lens in
                let name = lens.name.lowercased()
                return name != "lidar" && !(lens.front && name == "wide" && gear.trueDepth)
            }
            .sorted { a, b in
                a.front == b.front ? a.focalLength35mm < b.focalLength35mm : !a.front
            }
    }

    private func name(_ lens: Gear.Lens) -> String {
        let base = WT.lensDisplayName(lens.name)
        return lens.front ? "Front \(base)" : base
    }

    private func optics(_ lens: Gear.Lens) -> String {
        var parts: [String] = []
        if lens.focalLength35mm.isFinite, lens.focalLength35mm > 0 {
            parts.append("\(Int(lens.focalLength35mm.rounded())) mm")
        }
        let aperture = lens.defaultAperture > 0 ? lens.defaultAperture : (lens.apertures.first ?? 0)
        if aperture.isFinite, aperture > 0 {
            parts.append(String(format: "ƒ/%.1f", aperture))
        }
        return parts.joined(separator: " · ")
    }

    private var capabilities: [Capability] {
        [
            Capability(title: "Apple Log 2", isSupported: gear.supportsAppleLog2),
            Capability(title: "ProRes", isSupported: gear.proRes),
            Capability(title: "ProRes RAW", isSupported: gear.supportsProResRAW),
            Capability(title: "ProRAW", isSupported: gear.supportsProRAW),
            Capability(title: "Two cameras at once", isSupported: gear.supportsMultiCam),
            Capability(title: "LiDAR", isSupported: gear.laser),
            Capability(title: "TrueDepth", isSupported: gear.trueDepth),
            Capability(title: "Room scans", isSupported: gear.supportsRoomPlan),
            Capability(title: "Mesh scans", isSupported: gear.supportsSceneReconstruction),
            Capability(title: "Object scans", isSupported: gear.supportsObjectCapture),
            Capability(title: "Object models on iPhone", isSupported: gear.supportsPhotogrammetry),
            Capability(title: "Face scans", isSupported: gear.supportsFaceTracking),
            Capability(title: "Spatial audio", isSupported: gear.supportsFOA),
            Capability(title: "Stereo audio", isSupported: gear.supportsStereoAudio),
            Capability(title: "Wind noise removal", isSupported: gear.supportsWindNoiseRemoval),
            Capability(title: "Constant color", isSupported: gear.supportsConstantColor),
            Capability(title: "External drives", isSupported: gear.supportsExternalStorage),
            Capability(title: "External sync", isSupported: gear.supportsExternalSync),
            Capability(title: "Camera Control", isSupported: gear.supportsCameraControl),
            Capability(title: "Lens smudge detection", isSupported: gear.supportsSmudgeDetection),
        ]
    }
}
