import Testing
import Foundation
import CoreGraphics
import simd
@testable import Witness

@Suite("SunPosition, FlickerAnalyzer & LensCalibration")
struct SensorsAndCalibrationTests {
    private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int, _ s: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }

    @Test("SunPosition matches NOAA solstice, equinox, midnight, and unit-vector norms")
    func sunPositionNOAA() throws {
        // 1. March equinox 2026 (Mar 20 ~12:07 UTC solar noon at 0°, 0°): elevation near 90°.
        let eq = SunPosition.compute(date: utcDate(2026, 3, 20, 12, 7, 30), latitude: 0, longitude: 0)
        #expect(eq.elevationDeg > 89.0 && eq.elevationDeg <= 90.0)
        #expect(eq.phase == "day")

        // 2. June solstice 2026 at Greenwich (51.4779° N, 0° E) near solar noon (12:02 UTC):
        //    expected elevation ≈ 90 - 51.48 + 23.44 = 61.96°, azimuth ≈ 180° (due south).
        let jun = SunPosition.compute(date: utcDate(2026, 6, 21, 12, 2, 0), latitude: 51.4779, longitude: 0, trueHeadingDeg: 90)
        #expect(abs(jun.elevationDeg - 61.96) < 0.3)
        #expect(abs(jun.azimuthDeg - 180.0) < 1.5)
        #expect(jun.sunriseUTC != nil && jun.sunsetUTC != nil && jun.solarNoonUTC != nil)

        // 3. December solstice 2026 at Greenwich near solar noon (11:58 UTC):
        //    expected elevation ≈ 90 - 51.48 - 23.44 = 15.08° (+ ~0.06° refraction).
        let dec = SunPosition.compute(date: utcDate(2026, 12, 21, 11, 58, 0), latitude: 51.4779, longitude: 0)
        #expect(abs(dec.elevationDeg - 15.14) < 0.3)
        #expect(abs(dec.azimuthDeg - 180.0) < 1.5)

        // 4. Solar midnight at equator on equinox (00:07 UTC, 0°, 0°): elevation near -90°, night.
        let mid = SunPosition.compute(date: utcDate(2026, 3, 20, 0, 7, 30), latitude: 0, longitude: 0)
        #expect(mid.elevationDeg < -88.0)
        #expect(mid.phase == "night")

        // 5. Unit-vector norms (ENU and ARKit Y-up).
        let enu = SIMD3<Double>(jun.directionENU[0], jun.directionENU[1], jun.directionENU[2])
        #expect(abs(simd_length(enu) - 1.0) < 1e-6)
        let wy = try #require(jun.directionWorldYUp)
        let wv = SIMD3<Double>(wy[0], wy[1], wy[2])
        #expect(abs(simd_length(wv) - 1.0) < 1e-6)
        #expect(abs(wv.y - sin(jun.elevationDeg * .pi / 180.0)) < 1e-5)
    }

    @Test("FlickerAnalyzer detects 100 Hz and 120 Hz flicker and recommends flicker-free shutters")
    func flickerDetection() throws {
        let fs = 1000.0
        let n = 1024

        let s100 = (0..<n).map { i in Float(0.5 + 0.08 * sin(2 * .pi * 100.0 * Double(i) / fs)) }
        let r100 = FlickerAnalyzer.analyzeTemporal(samples: s100, sampleRateHz: fs)
        let hz100 = try #require(r100.detectedHz)
        #expect(abs(hz100 - 100.0) < 2.0)
        #expect(r100.mainsHz == 50)
        #expect(r100.modulationPercent > 10 && r100.modulationPercent < 25)
        #expect(r100.recommendedShutters.contains(50) && r100.recommendedShutters.contains(100))
        #expect(!r100.spectrum.isEmpty)

        let s120 = (0..<n).map { i in Float(0.5 + 0.06 * sin(2 * .pi * 120.0 * Double(i) / fs)) }
        let r120 = FlickerAnalyzer.analyzeTemporal(samples: s120, sampleRateHz: fs)
        let hz120 = try #require(r120.detectedHz)
        #expect(abs(hz120 - 120.0) < 2.0)
        #expect(r120.mainsHz == 60)
        #expect(r120.recommendedShutters.contains(60) && r120.recommendedShutters.contains(120))

        // Row-mean rolling-shutter banding profile (120 Hz across 50 ms readout -> 6 cycles).
        let rows = 1024
        let readout = 0.050
        let rowMeans = (0..<rows).map { y in Float(0.5 + 0.075 * sin(2 * .pi * 120.0 * (Double(y) / Double(rows)) * readout)) }
        let rRow = FlickerAnalyzer.analyzeRowProfile(rowMeans: rowMeans, readoutSeconds: readout)
        let rowHz = try #require(rRow.detectedHz)
        #expect(abs(rowHz - 120.0) < 5.0)

        // Flat DC signal -> no flicker.
        let flat = [Float](repeating: 0.5, count: n)
        let rFlat = FlickerAnalyzer.analyzeTemporal(samples: flat, sampleRateHz: fs)
        #expect(rFlat.severity == "none")
    }

    @Test("LensCalibrationEngine reports honest rolling-shutter profiles")
    func rollingShutterProfiles() {
        let r4k = LensCalibrationEngine.readoutProfile(model: "iPhone19,2", role: "room", width: 3840)
        #expect(abs((r4k.seconds ?? 0) - 0.0093) < 1e-6)
        #expect(r4k.axis == "top_to_bottom" && r4k.sign == 1 && r4k.source == "measured_profile")

        let rHD = LensCalibrationEngine.readoutProfile(model: "iPhone19,2", role: "room", width: 1920)
        #expect(abs((rHD.seconds ?? 0) - 0.0059) < 1e-6)

        let face = LensCalibrationEngine.readoutProfile(model: "iPhone19,2", role: "face", width: 3840)
        #expect(face.seconds == nil && face.axis == "left_to_right" && face.sign == 1)

        let other = LensCalibrationEngine.readoutProfile(model: "iPhone16,1", role: "room", width: 3840)
        #expect(other.seconds == nil && other.source == "unmeasured")
    }

    @Test("Saved calibration skips implausible references and focal lengths without losing the other lenses")
    func savedCalibrationNumbers() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cards = """
        {
          "x":{"fx":1000,"fy":1000,"cx":500,"cy":500,"reference":[1e300,1000]},
          "y":{"fx":1,"fy":1,"cx":1,"cy":1,"reference":[1e20,1]},
          "z":{"fx":1e300,"fy":1000,"cx":500,"cy":500,"reference":[1000,1000]},
          "badHeight":{"fx":1000,"fy":1000,"cx":500,"cy":500,"reference":[1000,1e300]},
          "missing":{"fx":1000,"fy":1000,"cx":500,"cy":500},
          "short":{"fx":1000,"fy":1000,"cx":500,"cy":500,"reference":[1000]},
          "valid":{"fx":1000,"fy":1000,"cx":500,"cy":500,"reference":[1000,1000]}
        }
        """
        try Data(cards.utf8).write(to: url)
        let summaries = LensCalibrationEngine.loadSummaries(from: url, model: "")
        #expect(summaries.map(\.displayName) == ["missing", "short", "valid (31 mm)"])
        #expect(summaries.map(\.refWidth) == [0, 0, 1000])
        #expect(summaries.map(\.refHeight) == [0, 0, 1000])
    }

    @Test("Legacy rotation wraps before snapping and preserves rounding for negative angles")
    func extremeRotation() {
        #expect(VideoDeveloper.normalizeRotation(Int.max) == 0)
        #expect(VideoDeveloper.normalizeRotation(Int.min) == 0)
        #expect(VideoDeveloper.normalizeRotation(-45) == 270)
        #expect(VideoDeveloper.normalizeRotation(450) == 90)
    }

    @Test("Restored speed and script size use the same labels as missing settings")
    func restoredLabels() {
        var saved = StorageManager.SavedBookmark(id: "test", name: "", bookmarkData: Data(), lastMeasuredMBps: -1e20)
        #expect(saved.slowWriteSpeedMBps == nil)
        saved.lastMeasuredMBps = 119.9
        #expect(saved.slowWriteSpeedMBps == 119)
        saved.lastMeasuredMBps = 120
        #expect(saved.slowWriteSpeedMBps == nil)
        #expect(PrompterEditorSheet.textSizeLabel(1e300) == "26 pt")
        #expect(PrompterEditorSheet.textSizeLabel(.nan) == "26 pt")
        #expect(PrompterEditorSheet.textSizeLabel(20.5) == "21 pt")
    }

    @Test("TurnMath.displayOrientation matches Viewfinder.metal for all 8 rotations and flips")
    func turnMathDisplayOrientation() throws {
        // Forward map raw (u, v) -> viewport (x, y) in normalized top-left coordinates.
        func forward(rot: Int, mirrored: Bool) -> CGAffineTransform {
            var t = TurnMath.transform(clockwiseDegrees: rot, width: 1, height: 1)
            if mirrored {
                t = t.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0))
            }
            return t
        }
        // Exact mirror of Viewfinder.metal's vf_upright_to_raw + upright horizontal flip.
        func shaderRawUV(viewUV: CGPoint, rot: Int, mirrored: Bool) -> CGPoint {
            let qx = mirrored ? 1 - viewUV.x : viewUV.x
            let qy = viewUV.y
            switch rot {
            case 90: return CGPoint(x: qy, y: 1 - qx)
            case 180: return CGPoint(x: 1 - qx, y: 1 - qy)
            case 270: return CGPoint(x: 1 - qy, y: qx)
            default: return CGPoint(x: qx, y: qy)
            }
        }

        let sample = CGPoint(x: 0.23, y: 0.71)
        let aspectFill = CGAffineTransform(scaleX: 1.35, y: 1.0).translatedBy(x: -0.175, y: 0)
        for rot in [0, 90, 180, 270] {
            for mirrored in [false, true] {
                let unit = forward(rot: rot, mirrored: mirrored)
                let scaled = unit.concatenating(aspectFill)
                let decoded = try #require(TurnMath.displayOrientation(from: scaled))
                #expect(decoded.rotationDeg == rot)
                #expect(decoded.isMirrored == mirrored)
                let viewPt = sample.applying(unit)
                let back = shaderRawUV(viewUV: viewPt, rot: decoded.rotationDeg, mirrored: decoded.isMirrored)
                #expect(abs(back.x - sample.x) < 1e-9 && abs(back.y - sample.y) < 1e-9)
            }
        }
        #expect(TurnMath.displayOrientation(from: CGAffineTransform(a: 0, b: 0, c: 0, d: 0, tx: 0, ty: 0)) == nil)
        #expect(TurnMath.displayOrientation(from: CGAffineTransform(a: .nan, b: 0, c: 0, d: 1, tx: 0, ty: 0)) == nil)
    }
}
