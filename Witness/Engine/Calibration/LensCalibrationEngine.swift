import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreGraphics
import Darwin
import simd
import os

/// Captures, persists, and summarizes factory `AVCameraCalibrationData` across back lenses
/// (Ultra-Wide, Wide, Telephoto), TrueDepth, and LiDAR, provides honest rolling-shutter readout
/// profiles (with optional `UserDefaults` user-calibrated overrides), and estimates focus distance.
enum LensCalibrationEngine {
    struct ReadoutProfile: Codable, Equatable, Sendable {
        var seconds: Double?
        var axis: String
        var sign: Int
        var source: String
        var legacyDirection: String
        var measuredOn: String?
    }

    private static let readoutOverridesKey = "witness.calibration.readoutOverrides.v1"
    private static let fullFrameDiagonalMM: Double = (36.0 * 36.0 + 24.0 * 24.0).squareRoot() // 43.2666 mm

    private static let ultraWideKey = AVCaptureDevice.DeviceType.builtInUltraWideCamera.rawValue
    private static let wideKey = AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue
    private static let telephotoKey = AVCaptureDevice.DeviceType.builtInTelephotoCamera.rawValue
    private static let trueDepthKey = AVCaptureDevice.DeviceType.builtInTrueDepthCamera.rawValue
    private static let lidarKey = AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue

    private static let canonicalOrder: [String] = [
        ultraWideKey,
        wideKey,
        telephotoKey,
        trueDepthKey,
        lidarKey,
    ]

    static var defaultDocumentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var defaultLensesURL: URL {
        defaultDocumentsURL.appending(path: "lenses.json")
    }

    /// Hardware machine identifier from `utsname().machine`.
    static var deviceModel: String {
        var sys = utsname()
        uname(&sys)
        return withUnsafePointer(to: &sys.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: ptr.pointee)) {
                String(cString: $0)
            }
        }
    }

    // MARK: - Rolling-Shutter Readout Profiles

    /// Returns the honest rolling-shutter readout profile for `(model, role, width, fps)`.
    /// iOS exposes no rolling-shutter SDK property; only verified hardware profiles are labeled
    /// `"measured_profile"`, explicit `UserDefaults` overrides are labeled `"user_calibrated"`,
    /// and everything else is labeled `"unmeasured"` with `seconds == nil`.
    static func readoutProfile(
        model: String = deviceModel,
        role: String,
        width: Int,
        fps: Double = 30
    ) -> ReadoutProfile {
        let rawRole = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canonical = canonicalRole(rawRole)

        var base: ReadoutProfile
        if model == "iPhone19,2" {
            switch canonical {
            case "room":
                let measured = width > 1920 ? 0.0093 : 0.0059
                // Guard against physically impossible readout durations at very high frame rates.
                if fps.isFinite && fps > 0 && (1.0 / fps) + 1e-6 < measured {
                    base = ReadoutProfile(
                        seconds: nil,
                        axis: "top_to_bottom",
                        sign: 1,
                        source: "unmeasured",
                        legacyDirection: "top to bottom",
                        measuredOn: "iPhone19,2"
                    )
                } else {
                    base = ReadoutProfile(
                        seconds: measured,
                        axis: "top_to_bottom",
                        sign: 1,
                        source: "measured_profile",
                        legacyDirection: "top to bottom",
                        measuredOn: "iPhone19,2"
                    )
                }
            case "face":
                base = ReadoutProfile(
                    seconds: nil,
                    axis: "left_to_right",
                    sign: 1,
                    source: "unmeasured",
                    legacyDirection: "left to right",
                    measuredOn: "iPhone19,2"
                )
            default:
                base = ReadoutProfile(
                    seconds: nil,
                    axis: "top_to_bottom",
                    sign: 1,
                    source: "unmeasured",
                    legacyDirection: "top to bottom",
                    measuredOn: nil
                )
            }
        } else {
            if canonical == "face" {
                base = ReadoutProfile(
                    seconds: nil,
                    axis: "left_to_right",
                    sign: 1,
                    source: "unmeasured",
                    legacyDirection: "left to right",
                    measuredOn: nil
                )
            } else {
                base = ReadoutProfile(
                    seconds: nil,
                    axis: "top_to_bottom",
                    sign: 1,
                    source: "unmeasured",
                    legacyDirection: "top to bottom",
                    measuredOn: nil
                )
            }
        }

        if let override = lookupUserReadoutOverride(model: model, rawRole: rawRole, canonicalRole: canonical, width: width) {
            let axis = override.axis ?? base.axis
            let sign = override.sign ?? base.sign
            return ReadoutProfile(
                seconds: override.seconds,
                axis: axis,
                sign: sign >= 0 ? 1 : -1,
                source: "user_calibrated",
                legacyDirection: axis.replacingOccurrences(of: "_", with: " "),
                measuredOn: model
            )
        }
        return base
    }

    /// Stores (or removes, when `seconds == nil`) a user-calibrated rolling-shutter readout override in `UserDefaults`.
    static func setUserReadoutOverride(
        model: String = deviceModel,
        role: String,
        width: Int? = nil,
        seconds: Double?,
        axis: String? = nil,
        sign: Int? = nil
    ) {
        let roleKey = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bucket = width.map { String($0) } ?? "*"
        let key = "\(model)|\(roleKey)|\(bucket)"
        var all = UserDefaults.standard.dictionary(forKey: readoutOverridesKey) ?? [:]
        if let seconds, seconds.isFinite, seconds > 0, seconds < 0.5 {
            var entry: [String: Any] = ["seconds": seconds]
            if let axis, !axis.isEmpty { entry["axis"] = axis }
            if let sign { entry["sign"] = sign >= 0 ? 1 : -1 }
            all[key] = entry
        } else {
            all.removeValue(forKey: key)
        }
        UserDefaults.standard.set(all, forKey: readoutOverridesKey)
    }

    static func clearUserReadoutOverrides() {
        UserDefaults.standard.removeObject(forKey: readoutOverridesKey)
    }

    private static func lookupUserReadoutOverride(
        model: String,
        rawRole: String,
        canonicalRole: String,
        width: Int
    ) -> (seconds: Double, axis: String?, sign: Int?)? {
        guard let all = UserDefaults.standard.dictionary(forKey: readoutOverridesKey), !all.isEmpty else {
            return nil
        }
        let tier = width > 1920 ? ">1920" : "<=1920"
        let roles = rawRole == canonicalRole ? [rawRole] : [rawRole, canonicalRole]
        for r in roles {
            for bucket in [String(width), tier, "*"] {
                let key = "\(model)|\(r)|\(bucket)"
                if let entry = all[key] as? [String: Any],
                   let sec = (entry["seconds"] as? NSNumber)?.doubleValue,
                   sec.isFinite, sec > 0, sec < 0.5 {
                    let axis = entry["axis"] as? String
                    let sign = (entry["sign"] as? NSNumber)?.intValue
                    return (sec, axis, sign)
                }
            }
        }
        return nil
    }

    private static func canonicalRole(_ lowerRole: String) -> String {
        switch lowerRole {
        case "face", "front", "truedepth", "true_depth", trueDepthKey.lowercased():
            return "face"
        case "room", "ultra wide", "ultrawide", "ultra_wide", "back_ultrawide", "back ultra wide", ultraWideKey.lowercased():
            return "room"
        default:
            return "back"
        }
    }

    // MARK: - Calibration Card Encoding (v1-Compatible)

    /// Encodes `AVCameraCalibrationData` with exact v1 `lenses.json` / `*_depth_camera.json` keys:
    /// `fx, fy, cx, cy, reference, pixel_mm, distortion_table, undistortion_table, distortion_center, extrinsic_columns`.
    /// `extrinsic_columns` is 4×3 column-major in millimetres.
    static func card(from cal: AVCameraCalibrationData) -> [String: Any] {
        let k = cal.intrinsicMatrix
        let e = cal.extrinsicMatrix
        let s = cal.intrinsicMatrixReferenceDimensions
        let dc = cal.lensDistortionCenter
        return [
            "fx": Double(SafeJSON.finite(k.columns.0.x)),
            "fy": Double(SafeJSON.finite(k.columns.1.y)),
            "cx": Double(SafeJSON.finite(k.columns.2.x)),
            "cy": Double(SafeJSON.finite(k.columns.2.y)),
            "reference": [SafeJSON.finite(Double(s.width)), SafeJSON.finite(Double(s.height))],
            "pixel_mm": Double(SafeJSON.finite(cal.pixelSize)),
            "distortion_table": decodeFloatLUT(cal.lensDistortionLookupTable),
            "undistortion_table": decodeFloatLUT(cal.inverseLensDistortionLookupTable),
            "distortion_center": [SafeJSON.finite(Double(dc.x)), SafeJSON.finite(Double(dc.y))],
            "extrinsic_columns": [e.columns.0, e.columns.1, e.columns.2, e.columns.3].map {
                [Double(SafeJSON.finite($0.x)), Double(SafeJSON.finite($0.y)), Double(SafeJSON.finite($0.z))]
            },
        ]
    }

    /// Alignment-safe extraction of a `Float32` lookup table from `Data`.
    private static func decodeFloatLUT(_ data: Data?) -> [Double] {
        guard let data, data.count >= MemoryLayout<Float>.size else { return [] }
        let count = data.count / MemoryLayout<Float>.size
        var floats = [Float](repeating: 0, count: count)
        _ = floats.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst, count: count * MemoryLayout<Float>.size)
        }
        return floats.map { Double(SafeJSON.finite($0)) }
    }

    // MARK: - Focus Distance Estimation

    /// Estimates focus distance in metres.
    /// Samples a 5×5 median around `focusPoint` (normalized `0...1`) when `depthBuffer` contains valid
    /// f16/f32 depth (or disparity, inverted to metres), returning `source = "depth"`.
    /// Otherwise falls back to an inverse-diopter approximation `minM / (1 - p)` capped at 100 m
    /// (`source = "lens_position_est"`), or `(nil, "unavailable")` when `minFocusDistanceMM <= 0`.
    static func estimateFocusDistanceM(
        lensPosition: Float,
        minFocusDistanceMM: Int,
        depthBuffer: CVPixelBuffer? = nil,
        focusPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> (metres: Double?, source: String) {
        if let depthBuffer, let depthM = sampleDepthMedian(depthBuffer, around: focusPoint) {
            return (depthM, "depth")
        }
        guard minFocusDistanceMM > 0, lensPosition.isFinite else {
            return (nil, "unavailable")
        }
        let minM = Double(minFocusDistanceMM) / 1000.0
        let p = min(max(Double(lensPosition), 0.0), 1.0)
        let denom = max(1.0 - p, 1e-6)
        let dist = min(minM / denom, 100.0)
        guard dist.isFinite, dist > 0 else { return (nil, "unavailable") }
        return (dist, "lens_position_est")
    }

    private static func sampleDepthMedian(_ pixelBuffer: CVPixelBuffer, around point: CGPoint) -> Double? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isFloat16: Bool
        let isDisparity: Bool
        switch fmt {
        case kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_OneComponent16Half:
            isFloat16 = true; isDisparity = false
        case kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_OneComponent32Float:
            isFloat16 = false; isDisparity = false
        case kCVPixelFormatType_DisparityFloat16:
            isFloat16 = true; isDisparity = true
        case kCVPixelFormatType_DisparityFloat32:
            isFloat16 = false; isDisparity = true
        default:
            return nil
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let nx = point.x.isFinite ? min(max(Double(point.x), 0.0), 1.0) : 0.5
        let ny = point.y.isFinite ? min(max(Double(point.y), 0.0), 1.0) : 0.5
        let cx = min(max(Int((nx * Double(width - 1)).rounded()), 0), width - 1)
        let cy = min(max(Int((ny * Double(height - 1)).rounded()), 0), height - 1)

        var values: [Double] = []
        values.reserveCapacity(25)
        for dy in -2...2 {
            let y = cy + dy
            guard y >= 0 && y < height else { continue }
            let row = base.advanced(by: y * bpr)
            for dx in -2...2 {
                let x = cx + dx
                guard x >= 0 && x < width else { continue }
                let raw: Double
                if isFloat16 {
                    let bits = row.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)
                    raw = Double(Float(Float16(bitPattern: bits)))
                } else {
                    let f = row.loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                    raw = Double(f)
                }
                guard raw.isFinite, raw > 0 else { continue }
                let metres = isDisparity ? (1.0 / raw) : raw
                if metres.isFinite && metres >= 0.02 && metres <= 100.0 {
                    values.append(metres)
                }
            }
        }
        guard !values.isEmpty else { return nil }
        values.sort()
        let mid = values.count / 2
        return values.count.isMultiple(of: 2) ? 0.5 * (values[mid - 1] + values[mid]) : values[mid]
    }

    // MARK: - Bundle Copy & Summary Loading

    /// Copies `Documents/lenses.json` (plus null-free `readout` dictionary) into `bundleURL/lenses.json`
    /// and writes `bundleURL/metadata/calibration_v2.json`.
    static func copyIntoBundle(
        _ bundleURL: URL,
        model: String = deviceModel,
        roomWidth: Int = 3840,
        roomFPS: Double = 30
    ) {
        copyIntoBundle(bundleURL, from: defaultLensesURL, model: model, roomWidth: roomWidth, roomFPS: roomFPS)
    }

    /// Copies a specified `lenses.json` (plus null-free `readout` dictionary) into `bundleURL/lenses.json`
    /// and writes `bundleURL/metadata/calibration_v2.json`.
    static func copyIntoBundle(
        _ bundleURL: URL,
        from sourceLensesURL: URL,
        model: String = deviceModel,
        roomWidth: Int = 3840,
        roomFPS: Double = 30
    ) {
        let faceProfile = readoutProfile(model: model, role: "face", width: 1920)
        let roomProfile = readoutProfile(model: model, role: "room", width: roomWidth, fps: roomFPS)
        let backProfile = readoutProfile(model: model, role: "back", width: roomWidth, fps: roomFPS)

        let readoutDict: [String: Any] = [
            "face": readoutDictionary(faceProfile),
            "room": readoutDictionary(roomProfile),
            "back": readoutDictionary(backProfile),
        ]

        var lensCards: [String: Any] = [:]
        if let existing = SafeJSON.readDictionary(from: sourceLensesURL) {
            for (k, v) in existing where k != "readout" {
                if let d = v as? [String: Any], d["fx"] != nil, d["fy"] != nil {
                    lensCards[k] = d
                }
            }
        }

        // Preserve v1 behavior: only emit bundle/lenses.json when factory lens cards exist.
        if !lensCards.isEmpty {
            var bundleLenses = lensCards
            bundleLenses["readout"] = readoutDict
            SafeJSON.write(bundleLenses, to: bundleURL.appending(path: "lenses.json"), pretty: true, keepNulls: false)
        }

        let summaries = summaries(from: lensCards, model: model, roomWidth: roomWidth, roomFPS: roomFPS)
        var v2: [String: Any] = [
            "schema": 2,
            "created_at": SafeJSON.isoString(),
            "device_model": model,
            "room_width": roomWidth,
            "has_factory_calibration": !summaries.isEmpty,
            "extrinsic_units": "mm",
            "extrinsic_layout": "4x3_column_major",
            "readout": [
                "face": readoutDictionary(faceProfile),
                "room": readoutDictionary(roomProfile),
                "room_4k": readoutDictionary(readoutProfile(model: model, role: "room", width: 3840)),
                "room_1080p": readoutDictionary(readoutProfile(model: model, role: "room", width: 1920)),
                "back": readoutDictionary(backProfile),
            ],
            "lenses": summaries.compactMap { SafeJSON.dictionary(from: $0) },
        ]
        if !lensCards.isEmpty {
            v2["lenses_file"] = "lenses.json"
            v2["cards"] = lensCards
        }
        SafeJSON.write(
            v2,
            to: bundleURL.appending(path: "metadata/calibration_v2.json"),
            pretty: true,
            keepNulls: false
        )
    }

    /// Null-free dictionary representation of a `ReadoutProfile` (omits `seconds` and `measured_on` when nil).
    private static func readoutDictionary(_ profile: ReadoutProfile) -> [String: Any] {
        var dict: [String: Any] = [
            "direction": profile.legacyDirection,
            "axis": profile.axis,
            "sign": profile.sign,
            "source": profile.source,
        ]
        if let s = profile.seconds, s.isFinite {
            dict["seconds"] = s
        }
        if let m = profile.measuredOn, !m.isEmpty {
            dict["measured_on"] = m
        }
        return dict
    }

    /// Loads `LensCalibrationSummary` items from `lensesURL` (defaulting to `Documents/lenses.json`).
    static func loadSummaries(from lensesURL: URL? = nil, model: String = deviceModel) -> [LensCalibrationSummary] {
        let url = lensesURL ?? defaultLensesURL
        guard let dict = SafeJSON.readDictionary(from: url) else { return [] }
        return summaries(from: dict, model: model, roomWidth: 3840)
    }

    private static func summaries(
        from dict: [String: Any],
        model: String,
        roomWidth: Int,
        roomFPS: Double = 30
    ) -> [LensCalibrationSummary] {
        let keys = dict.keys.filter { $0 != "readout" }.sorted { a, b in
            let ia = canonicalOrder.firstIndex(of: a) ?? Int.max
            let ib = canonicalOrder.firstIndex(of: b) ?? Int.max
            if ia != ib { return ia < ib }
            return a < b
        }

        var out: [LensCalibrationSummary] = []
        for key in keys {
            guard let card = dict[key] as? [String: Any],
                  let fx = number(card["fx"]), (1...65_536).contains(fx),
                  let fy = number(card["fy"]), (1...65_536).contains(fy),
                  let cx = number(card["cx"]),
                  let cy = number(card["cy"]) else {
                continue
            }
            var refW = 0, refH = 0
            if let ref = card["reference"] as? [Any], ref.count >= 2 {
                guard let w = number(ref[0]), let h = number(ref[1]),
                      let width = SafeNumber.int(w, in: SafeNumber.pixelRange),
                      let height = SafeNumber.int(h, in: SafeNumber.pixelRange) else { continue }
                (refW, refH) = (width, height)
            }
            let pixelMM = number(card["pixel_mm"]) ?? 0

            let lut = (card["distortion_table"] as? [Any])?.compactMap(number) ?? []
            let maxDist = lut.max(by: { abs($0) < abs($1) }) ?? 0.0

            var translation: [Float] = [0, 0, 0]
            if let cols = card["extrinsic_columns"] as? [Any], cols.count >= 4,
               let tCol = cols[3] as? [Any] {
                let vals = tCol.compactMap(number)
                if vals.count >= 3 {
                    translation = [Float(vals[0]), Float(vals[1]), Float(vals[2])]
                }
            }

            let hwMeta = hardwareMetadata(for: key, model: model, fx: fx, refW: refW, refH: refH)
            let role = readoutRole(for: key)
            let profile = readoutProfile(
                model: model,
                role: role,
                width: role == "face" ? 1920 : roomWidth,
                fps: role == "face" ? 30 : roomFPS
            )

            out.append(
                LensCalibrationSummary(
                    id: key,
                    displayName: displayName(for: key, focalLength35mm: hwMeta.focal35),
                    fx: Float(fx),
                    fy: Float(fy),
                    cx: Float(cx),
                    cy: Float(cy),
                    refWidth: refW,
                    refHeight: refH,
                    pixelSizeMM: Float(pixelMM),
                    focalLength35mm: hwMeta.focal35,
                    minFocusDistanceMM: hwMeta.minFocusMM,
                    lutEntries: lut.count,
                    maxDistortion: Float(maxDist),
                    translationMM: translation,
                    readoutMs: profile.seconds.map { $0 * 1000.0 },
                    readoutAxis: profile.axis,
                    readoutSign: profile.sign,
                    readoutSource: profile.source
                )
            )
        }
        return out
    }

    private static func number(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    private static func readoutRole(for deviceTypeKey: String) -> String {
        switch deviceTypeKey {
        case ultraWideKey: return "room"
        case trueDepthKey: return "face"
        default: return "back"
        }
    }

    private static func displayName(for deviceTypeKey: String, focalLength35mm: Double) -> String {
        let mm = SafeNumber.int(focalLength35mm, in: 1...65_536).map { " (\($0) mm)" } ?? ""
        switch deviceTypeKey {
        case ultraWideKey: return "Ultra Wide\(mm)"
        case wideKey: return "Wide\(mm)"
        case telephotoKey: return "Telephoto\(mm)"
        case trueDepthKey: return "TrueDepth\(mm)"
        case lidarKey: return "LiDAR\(mm)"
        default:
            let stripped = deviceTypeKey
                .replacingOccurrences(of: "AVCaptureDeviceTypeBuiltIn", with: "")
                .replacingOccurrences(of: "Camera", with: "")
            return stripped.isEmpty ? deviceTypeKey : "\(stripped)\(mm)"
        }
    }

    private static func hardwareMetadata(
        for deviceTypeKey: String,
        model: String,
        fx: Double,
        refW: Int,
        refH: Int
    ) -> (focal35: Double, minFocusMM: Int) {
        var focal35: Double = 0
        var minFocusMM: Int = 0

        #if !targetEnvironment(simulator)
        if model == deviceModel {
            let pos: AVCaptureDevice.Position = (deviceTypeKey == trueDepthKey) ? .front : .back
            let type = AVCaptureDevice.DeviceType(rawValue: deviceTypeKey)
            if let dev = AVCaptureDevice.default(type, for: .video, position: pos) {
                let nominal = Double(dev.nominalFocalLengthIn35mmFilm)
                if nominal.isFinite && nominal > 0 { focal35 = nominal }
                if dev.minimumFocusDistance > 0 { minFocusMM = dev.minimumFocusDistance }
            }
        }
        #endif

        if focal35 <= 0, fx > 0, refW > 0, refH > 0 {
            let diagPx = hypot(Double(refW), Double(refH))
            if diagPx > 0 {
                focal35 = ((fx / diagPx) * fullFrameDiagonalMM * 10.0).rounded() / 10.0
            }
        }

        if minFocusMM <= 0 && model == "iPhone19,2" {
            switch deviceTypeKey {
            case ultraWideKey: minFocusMM = 20
            case wideKey, lidarKey: minFocusMM = 120
            case telephotoKey: minFocusMM = 850
            case trueDepthKey: minFocusMM = 150
            default: break
            }
        }
        return (focal35, minFocusMM)
    }

    // MARK: - Simulator Fixtures

    /// Four realistic iPhone 18 Pro lens calibration summaries for Simulator / demo bundles.
    static func simulatorSummaries() -> [LensCalibrationSummary] {
        summaries(from: simulatorLensesJSON(), model: "iPhone19,2", roomWidth: 3840)
    }

    /// v1-compatible `lenses.json` dictionary for the 4 simulated iPhone 18 Pro lenses.
    static func simulatorLensesJSON() -> [String: Any] {
        func makeLUT(k1: Double, k2: Double, count: Int = 42) -> (fwd: [Double], inv: [Double]) {
            var fwd: [Double] = []
            var inv: [Double] = []
            fwd.reserveCapacity(count)
            inv.reserveCapacity(count)
            for i in 0..<count {
                let r = Double(i) / Double(count - 1)
                let r2 = r * r
                let d = k1 * r2 + k2 * r2 * r2
                fwd.append((d * 1_000_000).rounded() / 1_000_000)
                // First-order inverse radial magnification factor.
                let id = -d / max(0.5, 1.0 + d)
                inv.append((id * 1_000_000).rounded() / 1_000_000)
            }
            return (fwd, inv)
        }

        func makeCard(
            fx: Double, fy: Double, cx: Double, cy: Double,
            pixelMM: Double, k1: Double, k2: Double,
            tx: Double, ty: Double, tz: Double
        ) -> [String: Any] {
            let lut = makeLUT(k1: k1, k2: k2)
            return [
                "fx": fx,
                "fy": fy,
                "cx": cx,
                "cy": cy,
                "reference": [4032.0, 3024.0],
                "pixel_mm": pixelMM,
                "distortion_table": lut.fwd,
                "undistortion_table": lut.inv,
                "distortion_center": [cx, cy],
                "extrinsic_columns": [
                    [1.0, 0.0, 0.0],
                    [0.0, 1.0, 0.0],
                    [0.0, 0.0, 1.0],
                    [tx, ty, tz],
                ],
            ]
        }

        return [
            ultraWideKey: makeCard(
                fx: 1514.2, fy: 1514.8, cx: 2016.4, cy: 1511.2,
                pixelMM: 0.0014, k1: -0.068, k2: 0.019,
                tx: 0.0, ty: 19.2, tz: 0.0
            ),
            wideKey: makeCard(
                fx: 2795.6, fy: 2796.1, cx: 2015.8, cy: 1512.4,
                pixelMM: 0.00244, k1: -0.012, k2: 0.004,
                tx: 0.0, ty: 0.0, tz: 0.0
            ),
            telephotoKey: makeCard(
                fx: 11648.0, fy: 11650.5, cx: 2017.1, cy: 1510.9,
                pixelMM: 0.0014, k1: 0.009, k2: -0.002,
                tx: 16.8, ty: 9.6, tz: -0.4
            ),
            trueDepthKey: makeCard(
                fx: 2679.0, fy: 2679.4, cx: 2016.0, cy: 1512.0,
                pixelMM: 0.00122, k1: -0.018, k2: 0.005,
                tx: 0.0, ty: 0.0, tz: 0.0
            ),
        ]
    }

    // MARK: - Live Factory Calibration Capture

    private final class CalibrationToken: @unchecked Sendable {
        let id: UInt64
        private struct State {
            var cancelled = false
            var activeSession: AVCaptureSession?
            var activeQueue: DispatchQueue?
            var cancelHooks: [UInt64: @Sendable () -> Void] = [:]
            var nextHookID: UInt64 = 0
        }
        private let lock = OSAllocatedUnfairLock(uncheckedState: State())

        init(id: UInt64) {
            self.id = id
        }

        var isCancelled: Bool {
            lock.withLockUnchecked { $0.cancelled }
        }

        func setActiveSession(_ session: AVCaptureSession, on queue: DispatchQueue) -> Bool {
            lock.withLockUnchecked { s in
                guard !s.cancelled else { return false }
                s.activeSession = session
                s.activeQueue = queue
                return true
            }
        }

        func clearActiveSession(_ session: AVCaptureSession) {
            lock.withLockUnchecked { s in
                if s.activeSession === session {
                    s.activeSession = nil
                    s.activeQueue = nil
                }
            }
        }

        @discardableResult
        func addCancelHook(_ hook: @escaping @Sendable () -> Void) -> UInt64 {
            let (id, alreadyCancelled) = lock.withLockUnchecked { s -> (UInt64, Bool) in
                s.nextHookID &+= 1
                let hid = s.nextHookID
                if s.cancelled { return (hid, true) }
                s.cancelHooks[hid] = hook
                return (hid, false)
            }
            if alreadyCancelled { hook() }
            return id
        }

        func removeCancelHook(_ id: UInt64) {
            lock.withLockUnchecked { _ = $0.cancelHooks.removeValue(forKey: id) }
        }

        func cancel() {
            let (session, queue, hooks) = lock.withLockUnchecked {
                s -> (AVCaptureSession?, DispatchQueue?, [@Sendable () -> Void]) in
                s.cancelled = true
                let hs = Array(s.cancelHooks.values)
                s.cancelHooks.removeAll()
                return (s.activeSession, s.activeQueue, hs)
            }
            for hook in hooks { hook() }
            if let session, let queue {
                queue.async {
                    if session.isRunning { session.stopRunning() }
                }
            }
        }
    }

    private struct CoordinatorState {
        var nextID: UInt64 = 0
        var activeToken: CalibrationToken?
        var idleWaiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []
    }
    private static let coordinatorLock = OSAllocatedUnfairLock(uncheckedState: CoordinatorState())

    /// Cancels any active lens calibration run, stops its `AVCaptureSession`, and awaits idle (bounded).
    static func cancelAndWait(timeoutSeconds: Double = 5.0) async {
        let waiterID = UUID()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let token: CalibrationToken? = coordinatorLock.withLockUnchecked { s in
                guard let active = s.activeToken else { return nil }
                s.idleWaiters.append((waiterID, cont))
                return active
            }
            guard let token else {
                cont.resume()
                return
            }
            AppLogger.info("calibration", "cancelling active calibration run \(token.id)")
            let timer = DispatchWorkItem {
                let removed = coordinatorLock.withLockUnchecked { s -> CheckedContinuation<Void, Never>? in
                    guard let idx = s.idleWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return s.idleWaiters.remove(at: idx).cont
                }
                if let removed {
                    AppLogger.warn("calibration", "cancelAndWait timed out after \(String(format: "%.1f", timeoutSeconds))s")
                    removed.resume()
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0.2, timeoutSeconds),
                execute: timer
            )
            token.cancel()
        }
    }

    private static func acquireRunToken() async -> CalibrationToken? {
        for _ in 0..<3 {
            if Task.isCancelled { return nil }
            let acquired: CalibrationToken? = coordinatorLock.withLockUnchecked { s in
                guard s.activeToken == nil else { return nil }
                s.nextID &+= 1
                let t = CalibrationToken(id: s.nextID)
                s.activeToken = t
                return t
            }
            if let acquired { return acquired }
            await cancelAndWait(timeoutSeconds: 4.0)
        }
        return nil
    }

    private static func releaseRunToken(_ token: CalibrationToken) {
        let waiters: [CheckedContinuation<Void, Never>] = coordinatorLock.withLockUnchecked { s in
            guard s.activeToken === token else { return [] }
            s.activeToken = nil
            let pending = s.idleWaiters.map(\.cont)
            s.idleWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Captures factory `AVCameraCalibrationData` across Ultra-Wide, Wide, Telephoto, TrueDepth, and LiDAR
    /// (stopping each `AVCaptureSession` cleanly before starting the next, with timeouts), writes
    /// `documentsURL/lenses.json`, and returns the resulting summaries and status note.
    /// On Simulator, writes `simulatorLensesJSON()` and returns `simulatorSummaries()`.
    static func runCalibration(
        documentsURL: URL = defaultDocumentsURL
    ) async -> (summaries: [LensCalibrationSummary], note: String) {
        let lensesURL = documentsURL.appending(path: "lenses.json")

        #if targetEnvironment(simulator)
        let sim = simulatorLensesJSON()
        let ok = SafeJSON.write(sim, to: lensesURL, pretty: true, keepNulls: false)
        let list = simulatorSummaries()
        let note = ok
            ? "Simulated iPhone 18 Pro calibration saved (\(list.count) lenses)."
            : "Simulated iPhone 18 Pro calibration loaded (could not write lenses.json)."
        return (list, note)
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            return (loadSummaries(from: lensesURL), "Camera permission is required to calibrate lenses.")
        }

        guard let token = await acquireRunToken() else {
            return (loadSummaries(from: lensesURL), Task.isCancelled ? "Lens calibration cancelled." : "Previous calibration is still stopping.")
        }
        defer { releaseRunToken(token) }
        return await withTaskCancellationHandler {
            await performCalibration(lensesURL: lensesURL, token: token)
        } onCancel: {
            token.cancel()
        }
        #endif
    }

    #if !targetEnvironment(simulator)
    private static func performCalibration(
        lensesURL: URL,
        token: CalibrationToken
    ) async -> (summaries: [LensCalibrationSummary], note: String) {

        func isCancelled() -> Bool { token.isCancelled || Task.isCancelled }
        func cancelledResult() -> (summaries: [LensCalibrationSummary], note: String) {
            AppLogger.info("calibration", "calibration run \(token.id) cancelled")
            return (loadSummaries(from: lensesURL), "Lens calibration cancelled.")
        }

        guard !isCancelled() else { return cancelledResult() }

        // Preserve any previously captured lens cards so a partial run never wipes valid data.
        var merged: [String: Any] = [:]
        if let existing = SafeJSON.readDictionary(from: lensesURL) {
            for (k, v) in existing where k != "readout" {
                if let d = v as? [String: Any], d["fx"] != nil, d["fy"] != nil {
                    merged[k] = d
                }
            }
        }

        var newlyCaptured: [String: [String: Any]] = [:]
        let queue = DispatchQueue(label: "anomaly.witness.calibration", qos: .userInitiated)

        // Stage 1: Back virtual camera(s) -> Ultra-Wide, Wide, Telephoto.
        let backCandidates: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualWideCamera,
            .builtInDualCamera,
        ]
        var triedTypes = Set<AVCaptureDevice.DeviceType>()
        if !isCancelled(),
           let primaryType = backCandidates.first(where: { AVCaptureDevice.default($0, for: .video, position: .back) != nil }),
           let primary = AVCaptureDevice.default(primaryType, for: .video, position: .back) {
            triedTypes.insert(primaryType)
            let cards = await captureVirtualBack(device: primary, queue: queue, timeoutSeconds: 8.0, token: token)
            for (k, v) in cards { newlyCaptured[k] = v }
        }
        guard !isCancelled() else { return cancelledResult() }

        // Fallback to DualWide if Ultra-Wide or Wide is still missing.
        if (newlyCaptured[ultraWideKey] == nil || newlyCaptured[wideKey] == nil),
           !triedTypes.contains(.builtInDualWideCamera),
           let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            triedTypes.insert(.builtInDualWideCamera)
            let cards = await captureVirtualBack(device: dualWide, queue: queue, timeoutSeconds: 8.0, token: token)
            for (k, v) in cards where newlyCaptured[k] == nil { newlyCaptured[k] = v }
        }
        guard !isCancelled() else { return cancelledResult() }

        // Fallback to Dual (Wide + Telephoto) if Telephoto is still missing.
        if newlyCaptured[telephotoKey] == nil,
           !triedTypes.contains(.builtInDualCamera),
           let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back) {
            triedTypes.insert(.builtInDualCamera)
            let cards = await captureVirtualBack(device: dual, queue: queue, timeoutSeconds: 8.0, token: token)
            for (k, v) in cards where newlyCaptured[k] == nil { newlyCaptured[k] = v }
        }
        guard !isCancelled() else { return cancelledResult() }

        // Stage 2: TrueDepth (front).
        if let trueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) {
            if let cal = await captureDepthCalibration(device: trueDepth, queue: queue, timeoutSeconds: 5.0, token: token) {
                newlyCaptured[trueDepthKey] = cal
            } else if !isCancelled(),
                      let cal = await captureDepthPhotoCalibration(device: trueDepth, queue: queue, timeoutSeconds: 8.0, token: token) {
                newlyCaptured[trueDepthKey] = cal
            }
        }
        guard !isCancelled() else { return cancelledResult() }

        // Stage 3: LiDAR (back).
        if let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) {
            if let cal = await captureDepthCalibration(device: lidar, queue: queue, timeoutSeconds: 5.0, token: token) {
                newlyCaptured[lidarKey] = cal
            } else if !isCancelled(),
                      let cal = await captureDepthPhotoCalibration(device: lidar, queue: queue, timeoutSeconds: 8.0, token: token) {
                newlyCaptured[lidarKey] = cal
            }
        }
        guard !isCancelled() else { return cancelledResult() }

        for (k, v) in newlyCaptured {
            merged[k] = v
        }

        guard !newlyCaptured.isEmpty else {
            AppLogger.warn("calibration", "no camera calibration data captured on \(deviceModel)")
            let existing = loadSummaries(from: lensesURL)
            let note = existing.isEmpty
                ? "No factory calibration data was offered by this device's cameras."
                : "Could not refresh calibration; keeping saved lenses."
            return (existing, note)
        }

        let wrote = SafeJSON.write(merged, to: lensesURL, pretty: true, keepNulls: false)
        let list = summaries(from: merged, model: deviceModel, roomWidth: 3840)
        let names = canonicalOrder.filter { newlyCaptured[$0] != nil }.map(shortName)
        let extraNames = newlyCaptured.keys.filter { !canonicalOrder.contains($0) }.sorted().map(shortName)
        let joined = (names + extraNames).joined(separator: ", ")
        let note = wrote
            ? "Calibrated \(newlyCaptured.count) \(newlyCaptured.count == 1 ? "lens" : "lenses"): \(joined)."
            : "Captured \(newlyCaptured.count) lens(es) (\(joined)), but failed to save lenses.json."
        AppLogger.info("calibration", note)
        return (list, note)
    }
    #endif

    // MARK: - Device-Only Capture Helpers

    #if !targetEnvironment(simulator)
    private static func shortName(for deviceTypeKey: String) -> String {
        switch deviceTypeKey {
        case ultraWideKey: return "Ultra Wide"
        case wideKey: return "Wide"
        case telephotoKey: return "Telephoto"
        case trueDepthKey: return "TrueDepth"
        case lidarKey: return "LiDAR"
        default: return deviceTypeKey
        }
    }

    private static func disableGDCAndResetLogColor(on devices: [AVCaptureDevice]) {
        for dev in devices {
            let needsGDC = dev.isGeometricDistortionCorrectionSupported
            let needsColorReset = (dev.activeColorSpace == .appleLog || dev.activeColorSpace == .appleLog2)
            guard needsGDC || needsColorReset else { continue }
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                if needsGDC {
                    softLeaf("cal.gdc.\(dev.deviceType.rawValue)", onError: { AppLogger.warn("calibration", $0) }) {
                        dev.isGeometricDistortionCorrectionEnabled = false
                    }
                }
                if needsColorReset {
                    let supported = dev.activeFormat.supportedColorSpaces
                    if supported.contains(.sRGB) {
                        softLeaf("cal.cs.\(dev.deviceType.rawValue)") { dev.activeColorSpace = .sRGB }
                    } else if supported.contains(.P3_D65) {
                        softLeaf("cal.cs.\(dev.deviceType.rawValue)") { dev.activeColorSpace = .P3_D65 }
                    }
                }
            } catch {
                AppLogger.warn("calibration", "lockForConfiguration failed (\(dev.deviceType.rawValue)): \(error.localizedDescription)")
            }
        }
    }

    private static func makePhotoSettings(for output: AVCapturePhotoOutput) -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        if output.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else if output.availablePhotoCodecTypes.contains(.jpeg) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        } else {
            settings = AVCapturePhotoSettings()
        }
        settings.photoQualityPrioritization = .speed
        if output.supportedFlashModes.contains(.off) {
            settings.flashMode = .off
        }
        if output.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true
        }
        return settings
    }

    private static func captureVirtualBack(
        device: AVCaptureDevice,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        token: CalibrationToken
    ) async -> [String: [String: Any]] {
        guard !token.isCancelled else { return [:] }
        let session = AVCaptureSession()
        let output = AVCapturePhotoOutput()

        let ready: Bool = await withCheckedContinuation { cont in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let hookIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let settleBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: nil)
            let finishOnce: @Sendable (Bool) -> Void = { ok in
                let should = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard should else { return }
                if let hid = hookIDBox.withLock({ $0 }) {
                    token.removeCancelHook(hid)
                }
                settleBox.withLockUnchecked { $0 }?.cancel()
                cont.resume(returning: ok)
            }
            let hid = token.addCancelHook { finishOnce(false) }
            hookIDBox.withLock { $0 = hid }
            if resumed.withLock({ $0 }) {
                token.removeCancelHook(hid)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8.0) {
                if !resumed.withLock({ $0 }) {
                    AppLogger.warn("calibration", "virtual camera startup timed out after 8.0s")
                    finishOnce(false)
                }
            }

            queue.async {
                guard !token.isCancelled, let input = try? AVCaptureDeviceInput(device: device) else {
                    finishOnce(false)
                    return
                }
                session.beginConfiguration()
                session.automaticallyConfiguresCaptureDeviceForWideColor = false
                session.sessionPreset = .photo
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    finishOnce(false)
                    return
                }
                session.addInput(input)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    finishOnce(false)
                    return
                }
                session.addOutput(output)
                guard output.isVirtualDeviceConstituentPhotoDeliverySupported else {
                    session.commitConfiguration()
                    AppLogger.info("calibration", "\(device.deviceType.rawValue): constituent delivery unsupported")
                    finishOnce(false)
                    return
                }
                output.isVirtualDeviceConstituentPhotoDeliveryEnabled = true
                if output.isContentAwareDistortionCorrectionSupported {
                    output.isContentAwareDistortionCorrectionEnabled = false
                }
                output.maxPhotoQualityPrioritization = .speed
                session.commitConfiguration()
                disableGDCAndResetLogColor(on: [device] + device.constituentDevices)

                guard token.setActiveSession(session, on: queue) else {
                    finishOnce(false)
                    return
                }
                session.startRunning()
                if token.isCancelled {
                    if session.isRunning { session.stopRunning() }
                    finishOnce(false)
                    return
                }
                // Allow pipeline and AE/AF to settle before querying calibration support & shooting.
                let settle = DispatchWorkItem {
                    guard !token.isCancelled, session.isRunning, output.isCameraCalibrationDataDeliverySupported else {
                        if !token.isCancelled {
                            AppLogger.warn("calibration", "\(device.deviceType.rawValue): calibration delivery unsupported")
                        }
                        if session.isRunning { session.stopRunning() }
                        finishOnce(false)
                        return
                    }
                    finishOnce(true)
                }
                settleBox.withLockUnchecked { $0 = settle }
                if !resumed.withLock({ $0 }) {
                    queue.asyncAfter(deadline: .now() + 0.6, execute: settle)
                }
            }
        }
        guard ready, !token.isCancelled else {
            await stopSession(session, on: queue)
            token.clearActiveSession(session)
            return [:]
        }

        var collected: [String: [String: Any]] = [:]
        let constituents = device.constituentDevices

        // Build capture subsets (each >= 2 devices, required by AVCapturePhotoSettings):
        // try all constituents together first, then fall back to pairs for any missing lens.
        if !token.isCancelled, constituents.count >= 2 {
            let allCards = await shootConstituents(output: output, devices: constituents, queue: queue, timeoutSeconds: timeoutSeconds, token: token)
            for (k, v) in allCards { collected[k] = v }
        }

        if !token.isCancelled, constituents.count >= 3 {
            let uw = constituents.first { $0.deviceType == .builtInUltraWideCamera }
            let wide = constituents.first { $0.deviceType == .builtInWideAngleCamera }
            let tele = constituents.first { $0.deviceType == .builtInTelephotoCamera }

            if !token.isCancelled, (collected[ultraWideKey] == nil || collected[wideKey] == nil), let uw, let wide {
                let pair = await shootConstituents(output: output, devices: [uw, wide], queue: queue, timeoutSeconds: timeoutSeconds, token: token)
                for (k, v) in pair where collected[k] == nil { collected[k] = v }
            }
            if !token.isCancelled, collected[telephotoKey] == nil, let wide, let tele {
                let pair = await shootConstituents(output: output, devices: [wide, tele], queue: queue, timeoutSeconds: timeoutSeconds, token: token)
                for (k, v) in pair where collected[k] == nil { collected[k] = v }
            }
        }

        await stopSession(session, on: queue)
        token.clearActiveSession(session)
        return collected
    }

    private static func shootConstituents(
        output: AVCapturePhotoOutput,
        devices: [AVCaptureDevice],
        queue: DispatchQueue,
        timeoutSeconds: Double,
        token: CalibrationToken
    ) async -> [String: [String: Any]] {
        guard !token.isCancelled, devices.count >= 2 else { return [:] }
        return await withCheckedContinuation { cont in
            let hookIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let runner = PhotoCalibrationDelegate(timeoutSeconds: timeoutSeconds, queue: queue) { cards in
                if let hid = hookIDBox.withLock({ $0 }) {
                    token.removeCancelHook(hid)
                }
                cont.resume(returning: cards)
            }
            let hid = token.addCancelHook { [weak runner] in runner?.completeNow() }
            hookIDBox.withLock { $0 = hid }
            if token.isCancelled {
                token.removeCancelHook(hid)
                runner.completeNow()
                return
            }
            runner.armTimeout()
            queue.async {
                guard !token.isCancelled, !runner.isFinished, output.isCameraCalibrationDataDeliverySupported else {
                    runner.completeNow()
                    return
                }
                let settings = makePhotoSettings(for: output)
                settings.virtualDeviceConstituentPhotoDeliveryEnabledDevices = devices
                settings.isCameraCalibrationDataDeliveryEnabled = true
                let ok = softLeaf("cal.capturePhoto", onError: { AppLogger.warn("calibration", $0) }) {
                    output.capturePhoto(with: settings, delegate: runner)
                }
                if !ok {
                    runner.completeNow()
                }
            }
        }
    }

    private static func captureDepthCalibration(
        device: AVCaptureDevice,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        token: CalibrationToken
    ) async -> [String: Any]? {
        guard !token.isCancelled else { return nil }
        let session = AVCaptureSession()
        let depthOutput = AVCaptureDepthDataOutput()
        depthOutput.isFilteringEnabled = false
        depthOutput.alwaysDiscardsLateDepthData = true

        let result: [String: Any]? = await withCheckedContinuation { cont in
            let hookIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let runner = DepthCalibrationDelegate(timeoutSeconds: timeoutSeconds, queue: queue) { card in
                if let hid = hookIDBox.withLock({ $0 }) {
                    token.removeCancelHook(hid)
                }
                cont.resume(returning: card)
            }
            let hid = token.addCancelHook { [weak runner] in runner?.completeNow(nil) }
            hookIDBox.withLock { $0 = hid }
            if token.isCancelled {
                token.removeCancelHook(hid)
                runner.completeNow(nil)
                return
            }
            runner.armTimeout()
            queue.async {
                guard !token.isCancelled, !runner.isFinished, let input = try? AVCaptureDeviceInput(device: device) else {
                    runner.completeNow(nil)
                    return
                }
                session.beginConfiguration()
                session.automaticallyConfiguresCaptureDeviceForWideColor = false
                if session.canSetSessionPreset(.photo) {
                    session.sessionPreset = .photo
                }
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    runner.completeNow(nil)
                    return
                }
                session.addInput(input)
                guard session.canAddOutput(depthOutput) else {
                    session.commitConfiguration()
                    runner.completeNow(nil)
                    return
                }
                session.addOutput(depthOutput)
                depthOutput.setDelegate(runner, callbackQueue: queue)
                session.commitConfiguration()

                // Commit .photo first so activeFormat is final before selecting depth format and disabling GDC.
                selectDepthFormatIfNeeded(on: device)
                disableGDCAndResetLogColor(on: [device] + device.constituentDevices)

                guard !token.isCancelled, !runner.isFinished, token.setActiveSession(session, on: queue) else {
                    runner.completeNow(nil)
                    return
                }
                session.startRunning()
                if !session.isRunning || token.isCancelled || runner.isFinished {
                    if session.isRunning { session.stopRunning() }
                    runner.completeNow(nil)
                }
            }
        }

        await stopSession(session, on: queue, afterStop: {
            depthOutput.setDelegate(nil, callbackQueue: nil)
        })
        token.clearActiveSession(session)
        return result
    }

    private static func captureDepthPhotoCalibration(
        device: AVCaptureDevice,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        token: CalibrationToken
    ) async -> [String: Any]? {
        guard !token.isCancelled else { return nil }
        let session = AVCaptureSession()
        let output = AVCapturePhotoOutput()

        let cards: [String: [String: Any]] = await withCheckedContinuation { cont in
            let hookIDBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let runner = PhotoCalibrationDelegate(
                fallbackKey: device.deviceType.rawValue,
                timeoutSeconds: timeoutSeconds,
                queue: queue
            ) { cards in
                if let hid = hookIDBox.withLock({ $0 }) {
                    token.removeCancelHook(hid)
                }
                cont.resume(returning: cards)
            }
            let hid = token.addCancelHook { [weak runner] in runner?.completeNow() }
            hookIDBox.withLock { $0 = hid }
            if token.isCancelled {
                token.removeCancelHook(hid)
                runner.completeNow()
                return
            }
            runner.armTimeout()
            queue.async {
                guard !token.isCancelled, !runner.isFinished, let input = try? AVCaptureDeviceInput(device: device) else {
                    runner.completeNow()
                    return
                }
                session.beginConfiguration()
                session.automaticallyConfiguresCaptureDeviceForWideColor = false
                session.sessionPreset = .photo
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    runner.completeNow()
                    return
                }
                session.addInput(input)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    runner.completeNow()
                    return
                }
                session.addOutput(output)
                guard output.isDepthDataDeliverySupported else {
                    session.commitConfiguration()
                    runner.completeNow()
                    return
                }
                output.isDepthDataDeliveryEnabled = true
                output.maxPhotoQualityPrioritization = .speed
                session.commitConfiguration()
                disableGDCAndResetLogColor(on: [device] + device.constituentDevices)
                guard !token.isCancelled, !runner.isFinished, token.setActiveSession(session, on: queue) else {
                    runner.completeNow()
                    return
                }
                session.startRunning()
                if token.isCancelled || runner.isFinished {
                    if session.isRunning { session.stopRunning() }
                    runner.completeNow()
                    return
                }

                queue.asyncAfter(deadline: .now() + 0.5) {
                    guard !token.isCancelled, !runner.isFinished, session.isRunning, output.isDepthDataDeliveryEnabled else {
                        runner.completeNow()
                        return
                    }
                    let settings = makePhotoSettings(for: output)
                    settings.isDepthDataDeliveryEnabled = true
                    settings.isDepthDataFiltered = false
                    let ok = softLeaf("cal.depthPhoto", onError: { AppLogger.warn("calibration", $0) }) {
                        output.capturePhoto(with: settings, delegate: runner)
                    }
                    if !ok {
                        runner.completeNow()
                    }
                }
            }
        }

        await stopSession(session, on: queue)
        token.clearActiveSession(session)
        return cards[device.deviceType.rawValue] ?? cards.values.first
    }

    private static func selectDepthFormatIfNeeded(on device: AVCaptureDevice) {
        func bestDepthFormat(in formats: [AVCaptureDevice.Format]) -> AVCaptureDevice.Format? {
            let preferred: [OSType] = [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DepthFloat32]
            for pf in preferred {
                if let match = formats.first(where: { CMFormatDescriptionGetMediaSubType($0.formatDescription) == pf }) {
                    return match
                }
            }
            return formats.first
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.activeFormat.supportedDepthDataFormats.isEmpty {
                let candidate = device.formats
                    .filter { !$0.supportedDepthDataFormats.isEmpty }
                    .max { a, b in
                        let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                        let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                        return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
                    }
                if let candidate {
                    device.activeFormat = candidate
                }
            }
            if let depthFmt = bestDepthFormat(in: device.activeFormat.supportedDepthDataFormats) {
                device.activeDepthDataFormat = depthFmt
            }
        } catch {
            AppLogger.warn("calibration", "depth format lock failed (\(device.deviceType.rawValue)): \(error.localizedDescription)")
        }
    }

    private static func stopSession(
        _ session: AVCaptureSession,
        on queue: DispatchQueue,
        timeoutSeconds: Double = 4.0,
        afterStop: (@Sendable () -> Void)? = nil
    ) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { timedOut in
                let should = done.withLock { f -> Bool in
                    if f { return false }
                    f = true
                    return true
                }
                guard should else { return }
                if timedOut {
                    AppLogger.warn("calibration", "stopSession timed out after \(String(format: "%.1f", timeoutSeconds))s")
                }
                cont.resume()
            }
            let timer = DispatchWorkItem { finish(true) }
            let timerBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: timer)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0.2, timeoutSeconds),
                execute: timer
            )
            queue.async {
                if session.isRunning {
                    session.stopRunning()
                }
                afterStop?()
                timerBox.withLockUnchecked { $0 }?.cancel()
                finish(false)
            }
        }
    }

    /// Self-retaining, single-resume delegate for `AVCapturePhotoOutput` calibration shots.
    private final class PhotoCalibrationDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
        private struct State {
            var finished = false
            var cards: [String: [String: Any]] = [:]
            var completion: (([String: [String: Any]]) -> Void)?
            var timeoutWork: DispatchWorkItem?
            var selfRetain: PhotoCalibrationDelegate?
        }

        private let fallbackKey: String?
        private let timeoutSeconds: Double
        private let queue: DispatchQueue
        private let lock: OSAllocatedUnfairLock<State>

        init(
            fallbackKey: String? = nil,
            timeoutSeconds: Double,
            queue: DispatchQueue,
            completion: @escaping ([String: [String: Any]]) -> Void
        ) {
            self.fallbackKey = fallbackKey
            self.timeoutSeconds = timeoutSeconds
            self.queue = queue
            self.lock = OSAllocatedUnfairLock(uncheckedState: State(completion: completion))
            super.init()
            self.lock.withLockUnchecked { $0.selfRetain = self }
        }

        var isFinished: Bool { lock.withLockUnchecked { $0.finished } }

        func armTimeout() {
            let work = DispatchWorkItem { [weak self] in
                self?.completeNow(timedOut: true)
            }
            let shouldSchedule = lock.withLockUnchecked { s -> Bool in
                guard !s.finished, s.timeoutWork == nil else { return false }
                s.timeoutWork = work
                return true
            }
            if shouldSchedule {
                // Schedule off the serial capture queue so a stalled startRunning() cannot block the timeout.
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
            }
        }

        func completeNow(timedOut: Bool = false) {
            let (cb, cards, work, released) = lock.withLockUnchecked {
                s -> ((([String: [String: Any]]) -> Void)?, [String: [String: Any]], DispatchWorkItem?, PhotoCalibrationDelegate?) in
                guard !s.finished else { return (nil, [:], nil, nil) }
                s.finished = true
                let c = s.completion
                let w = s.timeoutWork
                let out = s.cards
                let r = s.selfRetain
                s.completion = nil
                s.timeoutWork = nil
                s.selfRetain = nil
                return (c, out, w, r)
            }
            guard let cb else { return }
            if timedOut {
                AppLogger.warn("calibration", "photo calibration timed out")
            }
            work?.cancel()
            cb(cards)
            withExtendedLifetime(released) {}
        }

        func photoOutput(
            _ output: AVCapturePhotoOutput,
            didFinishProcessingPhoto photo: AVCapturePhoto,
            error: Error?
        ) {
            if let error {
                AppLogger.warn("calibration", "photo processing error: \(error.localizedDescription)")
                return
            }
            guard let cal = photo.cameraCalibrationData ?? photo.depthData?.cameraCalibrationData else {
                return
            }
            let key = photo.sourceDeviceType?.rawValue ?? fallbackKey ?? "camera_\(photo.photoCount)"
            let encoded = LensCalibrationEngine.card(from: cal)
            lock.withLockUnchecked { s in
                if !s.finished {
                    s.cards[key] = encoded
                }
            }
        }

        func photoOutput(
            _ output: AVCapturePhotoOutput,
            didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
            error: Error?
        ) {
            if let error {
                AppLogger.warn("calibration", "photo capture finished with error: \(error.localizedDescription)")
            }
            completeNow()
        }
    }

    /// Self-retaining, single-resume delegate for `AVCaptureDepthDataOutput` calibration capture.
    private final class DepthCalibrationDelegate: NSObject, AVCaptureDepthDataOutputDelegate, @unchecked Sendable {
        private struct State {
            var finished = false
            var completion: (([String: Any]?) -> Void)?
            var timeoutWork: DispatchWorkItem?
            var selfRetain: DepthCalibrationDelegate?
        }

        private let timeoutSeconds: Double
        private let queue: DispatchQueue
        private let lock: OSAllocatedUnfairLock<State>

        init(
            timeoutSeconds: Double,
            queue: DispatchQueue,
            completion: @escaping ([String: Any]?) -> Void
        ) {
            self.timeoutSeconds = timeoutSeconds
            self.queue = queue
            self.lock = OSAllocatedUnfairLock(uncheckedState: State(completion: completion))
            super.init()
            self.lock.withLockUnchecked { $0.selfRetain = self }
        }

        var isFinished: Bool { lock.withLockUnchecked { $0.finished } }

        func armTimeout() {
            let work = DispatchWorkItem { [weak self] in
                self?.completeNow(nil, timedOut: true)
            }
            let shouldSchedule = lock.withLockUnchecked { s -> Bool in
                guard !s.finished, s.timeoutWork == nil else { return false }
                s.timeoutWork = work
                return true
            }
            if shouldSchedule {
                // Schedule off the serial capture queue so a stalled startRunning() cannot block the timeout.
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
            }
        }

        func completeNow(_ card: [String: Any]?, timedOut: Bool = false) {
            let (cb, work, released) = lock.withLockUnchecked {
                s -> ((([String: Any]?) -> Void)?, DispatchWorkItem?, DepthCalibrationDelegate?) in
                guard !s.finished else { return (nil, nil, nil) }
                s.finished = true
                let c = s.completion
                let w = s.timeoutWork
                let r = s.selfRetain
                s.completion = nil
                s.timeoutWork = nil
                s.selfRetain = nil
                return (c, w, r)
            }
            guard let cb else { return }
            if timedOut {
                AppLogger.warn("calibration", "depth calibration timed out")
            }
            work?.cancel()
            cb(card)
            withExtendedLifetime(released) {}
        }

        func depthDataOutput(
            _ output: AVCaptureDepthDataOutput,
            didOutput depthData: AVDepthData,
            timestamp: CMTime,
            connection: AVCaptureConnection
        ) {
            guard let cal = depthData.cameraCalibrationData else { return }
            completeNow(LensCalibrationEngine.card(from: cal))
        }
    }
    #endif
}
