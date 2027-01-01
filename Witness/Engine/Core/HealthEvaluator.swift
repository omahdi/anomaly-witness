import Foundation
import os

/// Upgraded take-quality judge fixing v1's NaN/huge-jump bucket allocation trap,
/// empty-bucket `atSeconds` index shift, missing `blind` in `lost_share`, and hardcoded 2000 ISO.
final class JudgeEngine: @unchecked Sendable {
    enum Fault: String, Sendable {
        case fast = "Moved too fast"
        case dark = "Too dark"
        case close = "Too close"
        case blind = "Too little to see"
    }

    private struct Bucket {
        var n: Double = 0
        var smear: Double = 0
        var dark: Double = 0
        var black: Double = 0
        var close: Double = 0
        var lost: Double = 0
        var blind: Double = 0
    }

    private struct State {
        var buckets: [Int: Bucket] = [:] // sparse map keyed by 0.5 s bucket index (immune to huge jumps!)
        var lastBucketIndex: Int = -1
        var began: Double?
        var smears: [Float] = []
        var nearShares: [Double] = []
        var faceWidth: Double = 0
        var currentFault: Fault?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private static let maxBucketIndex = 172_800 // 24 hours of 0.5 s buckets

    /// Records one main-camera frame. `turningRadS` should come from `SensorEngine.turning(at: tHost)`.
    func recordFrame(
        tHost: Double,
        turningRadS: Double,
        exposureS: Double,
        focalPx: Double,
        widthPx: Double,
        iso: Double,
        maxISO: Double,
        underexposedStops: Double,
        lost: Bool = false,
        blind: Bool = false
    ) {
        guard tHost.isFinite else { return }
        let safeTurn = turningRadS.isFinite && turningRadS >= 0 ? min(turningRadS, 100.0) : 0
        let safeExp = exposureS.isFinite && exposureS >= 0 ? min(exposureS, 2.0) : 0
        let safeFocal = focalPx.isFinite && focalPx > 0 ? focalPx : max(widthPx, 1.0) * 0.8
        let safeWidth = widthPx.isFinite && widthPx >= 1 ? widthPx : 1.0
        let smear = min(10.0, safeTurn * safeExp * safeFocal / safeWidth)
        let denomISO = maxISO.isFinite && maxISO > 0 ? maxISO : 3200.0
        let gainShare = iso.isFinite && iso >= 0 ? iso / denomISO : 0
        let short = underexposedStops.isFinite ? underexposedStops : 0

        lock.withLock { s in
            let t0 = s.began ?? tHost
            s.began = t0
            let rel = tHost - t0
            guard rel >= -1.0, rel.isFinite else { return }
            let rawIdx = max(0.0, rel * 2.0)
            guard rawIdx <= Double(Self.maxBucketIndex) else { return }
            let idx = Int(rawIdx)

            if idx > s.lastBucketIndex, s.lastBucketIndex >= 0, let prev = s.buckets[s.lastBucketIndex] {
                s.currentFault = Self.fault(prev)
            }
            if idx > s.lastBucketIndex { s.lastBucketIndex = idx }

            var b = s.buckets[idx] ?? Bucket()
            b.n += 1
            b.smear += smear
            if gainShare > 0.8 { b.dark += 1 }
            if short > 1.0 { b.black += 1 }
            if s.faceWidth > 0.6 { b.close += 1 }
            if lost { b.lost += 1 }
            if blind { b.blind += 1 }
            s.buckets[idx] = b

            if s.smears.count < 200_000 {
                s.smears.append(Float(smear))
            }
        }
    }

    func setFaceWidth(_ widthFraction: Double) {
        guard widthFraction.isFinite else { return }
        lock.withLock { $0.faceWidth = max(0, min(1.5, widthFraction)) }
    }

    func recordLaserReach(_ share: Double) {
        guard share.isFinite else { return }
        lock.withLock {
            if $0.nearShares.count < 10_000 {
                $0.nearShares.append(max(0, min(1, share)))
            }
        }
    }

    var currentFault: Fault? { lock.withLock { $0.currentFault } }
    var isFaceTooClose: Bool { lock.withLock { $0.faceWidth > 0.6 } }

    var isInside: Bool {
        lock.withLock { s in
            guard !s.nearShares.isEmpty else { return false }
            let sorted = s.nearShares.sorted()
            return sorted[sorted.count / 2] > 0.4
        }
    }

    func verdict() -> Verdict {
        lock.withLock { s in
            // Preserve original bucket index so empty buckets never shift `atSeconds`!
            var ordered = s.buckets.filter { $0.value.n > 0 }.sorted { $0.key < $1.key }
            // Drop last 0.5 s bucket (hand reaching for stop button) when take > 2 s.
            if ordered.count > 4 { ordered.removeLast() }

            let sortedReach = s.nearShares.sorted()
            let reach: Double? = sortedReach.isEmpty ? nil : sortedReach[sortedReach.count / 2]
            let inside = (reach ?? 0) > 0.4

            guard !ordered.isEmpty else {
                return Verdict(grade: .hard, why: "No frames", atSeconds: nil, laserReach: reach, inside: inside)
            }

            let faults = ordered.map { Self.fault($0.value) }
            let all = Double(ordered.count)
            func share(_ pred: (Bucket, Fault?) -> Bool) -> Double {
                Double(zip(ordered.map(\.value), faults).filter(pred).count) / all
            }

            let lostBuckets = share { b, _ in b.smear / b.n > 0.05 || b.lost > b.n / 2 || b.blind > b.n / 2 || b.black > b.n / 2 }
            let weakBuckets = share { _, f in f != nil && f != .dark }
            let darkBuckets = share { _, f in f == .dark }

            let sortedSmears = s.smears.sorted()
            let usual = sortedSmears.isEmpty ? 0.0 : Double(sortedSmears[sortedSmears.count / 2])
            let worst = ordered.map { $0.value.smear / $0.value.n }.max() ?? 0.0
            let totalFrames = max(1.0, ordered.reduce(0.0) { $0 + $1.value.n })
            let darkShare = ordered.reduce(0.0) { $0 + $1.value.dark } / totalFrames
            // Includes both `lost` and `blind` (clamped to 1.0 if a frame was somehow flagged both).
            let lostShare = min(1.0, ordered.reduce(0.0) { $0 + min($1.value.n, $1.value.lost + $1.value.blind) } / totalFrames)

            let grade: Verdict.Grade
            if lostBuckets > 0.15 || usual > 0.02 {
                grade = .hard
            } else if lostBuckets > 0 || weakBuckets > 0.1 || darkBuckets > 0.5 || usual > 0.01 {
                grade = .ok
            } else {
                grade = .good
            }

            guard grade != .good else {
                return Verdict(grade: .good, why: nil, atSeconds: nil, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
            }

            if usual > 0.02 || (grade == .ok && usual > 0.01) {
                return Verdict(grade: grade, why: Fault.fast.rawValue, atSeconds: nil, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
            }

            var counts: [Fault: Int] = [:]
            for f in faults.compactMap({ $0 }) { counts[f, default: 0] += 1 }
            let top = counts.max { $0.value < $1.value }?.key
            let atSec: Double? = top.flatMap { w in
                guard Double(counts[w] ?? 0) / all <= 0.5 else { return nil }
                let worstEntry = ordered.indices
                    .filter { faults[$0] == w }
                    .max { ordered[$0].value.smear / ordered[$0].value.n < ordered[$1].value.smear / ordered[$1].value.n }
                return worstEntry.map { Double(ordered[$0].key) * 0.5 }
            }
            let whyLine: String? = top.map { w in
                if let at = atSec {
                    return "\(w.rawValue) at \(Int(at) / 60):\(String(format: "%02d", Int(at) % 60))"
                }
                return w.rawValue
            } ?? (usual > 0.01 ? Fault.fast.rawValue : nil)
            return Verdict(grade: grade, why: whyLine, atSeconds: atSec, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
        }
    }

    static func dictionary(from v: Verdict) -> [String: Any] {
        var d: [String: Any] = [
            "word": v.grade.rawValue,
            "smear_usual": SafeJSON.finite(v.smearUsual),
            "smear_worst": SafeJSON.finite(v.smearWorst),
            "dark_share": SafeJSON.finite(v.darkShare),
            "lost_share": SafeJSON.finite(v.lostShare),
        ]
        if let why = v.why { d["why"] = why }
        if let at = v.atSeconds, at.isFinite { d["at_seconds"] = at }
        if let reach = v.laserReach, reach.isFinite { d["laser_reach"] = reach }
        return d
    }

    static func verdict(from dict: [String: Any]) -> Verdict? {
        guard let word = dict["word"] as? String else { return nil }
        let grade = Verdict.Grade(rawValue: word) ?? .ok
        let reach = (dict["laser_reach"] as? NSNumber)?.doubleValue
        return Verdict(
            grade: grade,
            why: dict["why"] as? String,
            atSeconds: (dict["at_seconds"] as? NSNumber).flatMap { SafeNumber.double($0.doubleValue, in: SafeNumber.secondsRange) },
            smearUsual: (dict["smear_usual"] as? NSNumber)?.doubleValue ?? 0,
            smearWorst: (dict["smear_worst"] as? NSNumber)?.doubleValue ?? 0,
            darkShare: (dict["dark_share"] as? NSNumber)?.doubleValue ?? 0,
            lostShare: (dict["lost_share"] as? NSNumber)?.doubleValue ?? 0,
            laserReach: reach,
            inside: (reach ?? 0) > 0.4
        )
    }

    private static func fault(_ b: Bucket) -> Fault? {
        guard b.n > 0 else { return nil }
        if b.smear / b.n > 0.03 { return .fast }
        if b.blind > b.n / 2 { return .blind }
        if b.lost > b.n / 2 { return .fast }
        if b.black > b.n / 2 || b.dark > b.n / 2 { return .dark }
        if b.close > b.n / 2 { return .close }
        return nil
    }
}

/// Evaluates overall `TakeHealth` (`CLEAN` / `WARN` / `DROPS`) with structured `HealthIssue`s.
enum HealthEvaluator {
    struct Input: Sendable {
        var streamStats: [StreamDropStats] = []
        var mainStream: String?
        var audioExpected: Bool = true
        var audioPeakLinear: Float?
        var audioClippedSamples: Int = 0
        var audioDistinctness: AudioDistinctness = .unverified
        var exposureShiftCount: Int = 0
        var firstExposureShiftS: Double?
        var verdict: Verdict?
        var thermalShedStreams: [String] = []
        var roomToneSpikes: Int = 0
        var recovered: Bool = false
        var unfinished: Bool = false
        var manifestState: ManifestReport.State?
        var finalizeFailed: Bool = false
        var mainWrittenFrames: Int? = nil
        var writeErrors: [String] = []
        var missingDepthStreams: [String] = []
    }

    static let cleanSummary = "Good take. No problems found."
    /// Minimum paired video span before checking non-CFR depth streams for silent coverage gaps.
    static let minDepthCoverageTakeSeconds: Double = 3.0
    /// Minimum leading, interior, or trailing depth gap (in seconds) that raises a `depth_gap` warning.
    static let depthGapWarnSeconds: Double = 1.5

    /// Depth lands on every nth video frame. Allow for rounding near an integer ratio.
    static func configuredDepthFPS(videoDuration: Double, depthDuration: Double) -> Double {
        guard depthDuration.isFinite, depthDuration > 0 else { return 0 }
        let cap = 1 / depthDuration
        guard videoDuration.isFinite, videoDuration > 0 else { return cap }
        let video = 1 / videoDuration
        if video <= cap { return video }
        return video / ceil(video / cap - 0.01)
    }

    /// Older recordings store the previous clean sentence, so it is translated when they are read.
    static func plainSummary(_ stored: String) -> String {
        stored == "All streams intact" ? cleanSummary : stored
    }

    /// Plain name for a recorded stream, such as "Room camera".
    private static func streamName(_ stream: String) -> String {
        switch stream {
        case "room": return "Room camera"
        case "face": return "Front camera"
        case "back": return "Back camera"
        case "scan": return "Scan camera"
        case "face_depth": return "Front depth"
        case "room_depth", "scan_depth": return "Room depth"
        default:
            let words = stream.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }

    /// Detects long gaps and scattered missing frames on variable-rate depth streams
    /// where the camera may emit no drop callbacks and the tracker skips `pts_gap`.
    private static func depthCoverageIssues(_ input: Input) -> [HealthIssue] {
        let byName = Dictionary(input.streamStats.map { ($0.stream, $0) }, uniquingKeysWith: { _, latest in latest })
        let mainStream = input.mainStream
        var out: [HealthIssue] = []
        for st in input.streamStats {
            let ref: StreamDropStats?
            switch st.stream {
            case "face_depth":
                ref = byName["face"] ?? mainStream.flatMap { $0 == "scan" ? nil : byName[$0] }
            case "room_depth":
                if let mainStream, (mainStream == "room" || mainStream == "back"), let m = byName[mainStream] {
                    ref = m
                } else {
                    ref = byName["room"] ?? byName["back"]
                }
            case "scan_depth":
                ref = byName["scan"]
            default:
                continue
            }
            guard let ref, ref.writtenFrames > 1,
                  ref.firstTHost.isFinite, ref.lastTHost.isFinite else { continue }
            let refSpan = ref.lastTHost - ref.firstTHost
            guard refSpan >= minDepthCoverageTakeSeconds else { continue }

            // Keep the previous 30 Hz shedding allowance only for gaps when the rate is unknown.
            let hasDepthRate = st.nominalFPS.isFinite && st.nominalFPS > 0
            let shedSeconds = Double(max(0, st.thermalShed)) / (hasDepthRate ? st.nominalFPS : 30)

            if st.writtenFrames == 0 {
                // Only `face_depth` is guaranteed to have a live depth connection when registered;
                // `ARScanEngine` registers `room_depth`/`scan_depth` even on non-LiDAR devices.
                guard st.stream == "face_depth", refSpan >= depthGapWarnSeconds + shedSeconds else { continue }
                out.append(HealthIssue(
                    code: "depth_gap",
                    severity: .warn,
                    title: "\(streamName(st.stream)) wasn't recorded",
                    detail: String(format: "0 frames recorded over a %.1f s take.", refSpan),
                    stream: st.stream,
                    atSeconds: 0
                ))
                continue
            }

            guard st.firstTHost.isFinite, st.lastTHost.isFinite, st.lastTHost >= st.firstTHost else { continue }
            let leadGap = max(0, st.firstTHost - ref.firstTHost)
            let trailGap = max(0, ref.lastTHost - st.lastTHost)
            let interiorGap = (st.writtenFrames > 1 && st.maxDtMs.isFinite) ? max(0, st.maxDtMs / 1000.0) : 0
            let worstGap = max(leadGap, interiorGap, trailGap)
            if worstGap < depthGapWarnSeconds + shedSeconds {
                // The gap check can borrow another camera's timeline. Cadence needs the paired camera.
                guard st.stream != "face_depth" || ref.stream == "face",
                      !input.missingDepthStreams.contains(st.stream),
                      refSpan.isFinite, hasDepthRate else { continue }
                // Live tracking and scans sample every second successfully written video frame.
                var expected = st.nominalFPS * refSpan
                if ref.nominalFPS.isFinite, ref.nominalFPS > 0 {
                    let depthPerFrame = min(1, st.nominalFPS / ref.nominalFPS)
                    expected = min(expected, Double(ref.writtenFrames - 1) * depthPerFrame)
                }
                // droppedFrames already includes thermal shedding.
                let accounted = Double(st.writtenFrames) + Double(st.droppedFrames)
                guard accounted < 0.95 * expected, expected - accounted >= 5 else { continue }
                out.append(HealthIssue(
                    code: "depth_slow",
                    severity: .warn,
                    title: "\(streamName(st.stream)) ran slower than expected",
                    detail: String(
                        format: "%ld frames at %.1f Hz over %.1f s of video. Expected about %.0f frames at %.1f Hz.",
                        st.writtenFrames, Double(st.writtenFrames) / refSpan, refSpan, expected, expected / refSpan
                    ),
                    stream: st.stream,
                    atSeconds: nil
                ))
                continue
            }

            var parts: [String] = []
            if leadGap >= depthGapWarnSeconds {
                parts.append(String(format: "Started %.1f s late.", leadGap))
            }
            if interiorGap >= depthGapWarnSeconds {
                parts.append(String(format: "Longest gap %.1f s.", interiorGap))
            }
            if trailGap >= depthGapWarnSeconds {
                parts.append(String(format: "Stopped %.1f s early.", trailGap))
            }
            let atSeconds: Double?
            if leadGap >= depthGapWarnSeconds {
                atSeconds = 0
            } else if trailGap >= depthGapWarnSeconds, interiorGap < depthGapWarnSeconds {
                atSeconds = SafeNumber.double(max(0, st.lastTHost - ref.firstTHost), in: SafeNumber.secondsRange)
            } else {
                atSeconds = nil
            }
            out.append(HealthIssue(
                code: "depth_gap",
                severity: .warn,
                title: "\(streamName(st.stream)) cut out during the take",
                detail: "\(parts.joined(separator: " ")) \(st.writtenFrames) frames over \(String(format: "%.1f", refSpan)) s.",
                stream: st.stream,
                atSeconds: atSeconds
            ))
        }
        return out
    }

    static func evaluate(_ input: Input) -> TakeHealth {
        var issues: [HealthIssue] = []
        var totalDrops = 0
        var totalThermalShed = 0

        for st in input.streamStats {
            let dropped = SafeNumber.int(st.droppedFrames, in: SafeNumber.countRange) ?? 0
            let shed = SafeNumber.int(st.thermalShed, in: SafeNumber.countRange) ?? 0
            let nonThermal = max(0, SafeNumber.subtract(dropped, shed))
            totalDrops = SafeNumber.add(totalDrops, nonThermal)
            totalThermalShed = SafeNumber.add(totalThermalShed, shed)
            if nonThermal > 0 {
                let isMain = st.stream == input.mainStream
                issues.append(HealthIssue(
                    code: "dropped_frames",
                    severity: isMain ? .error : .warn,
                    title: "\(streamName(st.stream)) missed \(nonThermal) \(nonThermal == 1 ? "frame" : "frames")",
                    detail: "\(st.writtenFrames)/\(st.expectedSlots) slots written (max Δt \(String(format: "%.1f", st.maxDtMs)) ms).",
                    stream: st.stream,
                    atSeconds: nil
                ))
            }
            if shed > 0 {
                issues.append(HealthIssue(
                    code: "thermal_shed",
                    severity: .warn,
                    title: "\(streamName(st.stream)) paused to keep the iPhone cool",
                    detail: "\(shed) frames shed to protect the main camera from overheating.",
                    stream: st.stream,
                    atSeconds: nil
                ))
            }
        }

        if totalThermalShed == 0, !input.thermalShedStreams.isEmpty {
            let shed = input.thermalShedStreams
            issues.append(HealthIssue(
                code: "thermal_shed",
                severity: .warn,
                title: "\(streamName(shed.contains("room") ? "room" : shed[0])) paused to keep the iPhone cool",
                detail: "Reduced \(input.thermalShedStreams.joined(separator: ", ")) due to device heat.",
                stream: nil,
                atSeconds: nil
            ))
        }

        issues.append(contentsOf: depthCoverageIssues(input))

        for stream in input.missingDepthStreams {
            issues.append(HealthIssue(
                code: "depth_step_down",
                severity: .warn,
                title: "\(streamName(stream)) was on but not recorded",
                detail: "The camera opened without this depth stream.",
                stream: stream,
                atSeconds: nil
            ))
        }

        if input.audioExpected, let peak = input.audioPeakLinear, peak.isFinite, peak < 0.002 {
            issues.append(HealthIssue(
                code: "silent_audio",
                severity: .warn,
                title: "No sound recorded",
                detail: String(format: "Peak level was %.5f (< -54 dBFS). Check mic permission or input route.", peak),
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.audioClippedSamples > 0 {
            issues.append(HealthIssue(
                code: "clipped_audio",
                severity: .warn,
                title: "Sound was too loud",
                detail: "\(input.audioClippedSamples) samples reached ≥ -0.1 dBFS.",
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.audioDistinctness == .identicalHWMux {
            issues.append(HealthIssue(
                code: "identical_hw_mux",
                severity: .warn,
                title: "Front and back mics recorded the same sound",
                detail: "iOS routed the same hardware signal to both Front and Back ports. Switch strategy to FOA.",
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.exposureShiftCount > 0 {
            issues.append(HealthIssue(
                code: "exposure_shift",
                severity: .warn,
                title: "Exposure changed during the take",
                detail: "Detected \(input.exposureShiftCount) ISO, shutter, or white-balance drift event(s) during lock.",
                stream: input.mainStream,
                atSeconds: input.firstExposureShiftS
            ))
        }

        if let v = input.verdict {
            if v.lostShare > 0.05 {
                issues.append(HealthIssue(
                    code: "tracking_loss",
                    severity: v.lostShare > 0.2 ? .error : .warn,
                    title: "Camera tracking was weak",
                    detail: String(format: "%.0f%% of frames had limited or lost tracking.", v.lostShare * 100),
                    stream: input.mainStream,
                    atSeconds: v.atSeconds
                ))
            }
            if v.smearUsual > 0.01 || v.smearWorst > 0.05 {
                issues.append(HealthIssue(
                    code: "motion_smear",
                    severity: v.smearUsual > 0.02 ? .error : .warn,
                    title: "Fast movement blurred some frames",
                    detail: String(format: "Median smear %.2f%%, worst %.2f%% of frame width.", v.smearUsual * 100, v.smearWorst * 100),
                    stream: input.mainStream,
                    atSeconds: v.atSeconds
                ))
            }
        }

        if input.roomToneSpikes > 0 {
            issues.append(HealthIssue(
                code: "room_tone_spike",
                severity: .warn,
                title: "A noise interrupted the room tone",
                detail: "\(input.roomToneSpikes) transient(s) exceeded +8 dB above the noise floor.",
                stream: "room_tone",
                atSeconds: nil
            ))
        }

        if input.recovered || input.unfinished {
            issues.append(HealthIssue(
                code: "recovered_orphan",
                severity: input.unfinished ? .error : .warn,
                title: input.unfinished ? "Unfinished recording" : "Recovered after an interruption",
                detail: input.unfinished ? "Recording ended unexpectedly and may be incomplete." : "Bundle was repaired from its write-ahead journal.",
                stream: nil,
                atSeconds: nil
            ))
        }

        var manifestVerified: Bool?
        if let ms = input.manifestState {
            switch ms {
            case .valid: manifestVerified = true
            case .mismatch:
                manifestVerified = false
                issues.append(HealthIssue(
                    code: "manifest_mismatch",
                    severity: .error,
                    title: "Some files have changed",
                    detail: "One or more files differ from manifest.sha256.json.",
                    stream: nil,
                    atSeconds: nil
                ))
            case .error:
                manifestVerified = false
            default:
                break
            }
        }

        if input.finalizeFailed {
            issues.append(HealthIssue(
                code: "finalize_failed",
                severity: .error,
                title: "Video didn't finish saving",
                detail: "The writer failed while finishing the recording; the file may be incomplete or unplayable.",
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        if input.mainWrittenFrames == 0 {
            issues.append(HealthIssue(
                code: "zero_frames",
                severity: .error,
                title: "No video was recorded",
                detail: "The main stream (\(input.mainStream ?? "video")) recorded 0 frames.",
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        if !input.writeErrors.isEmpty {
            let preview = input.writeErrors.prefix(3).joined(separator: "; ")
            let extra = input.writeErrors.count > 3 ? " (+\(input.writeErrors.count - 3) more)" : ""
            issues.append(HealthIssue(
                code: "write_error",
                severity: .error,
                title: "Some data wasn't saved",
                detail: preview + extra,
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        let grade: HealthGrade
        let summary: String
        if input.finalizeFailed {
            grade = .drops
            summary = "Video didn't finish saving"
        } else if input.mainWrittenFrames == 0 {
            grade = .drops
            summary = "No video was recorded"
        } else if totalDrops > 0 {
            grade = .drops
            summary = totalDrops == 1 ? "1 dropped frame" : "\(totalDrops) dropped frames"
        } else if !input.writeErrors.isEmpty {
            let isVideoError = input.writeErrors.contains { err in
                let lower = err.lowercased()
                return lower.contains(".mov") || lower.contains("video") || lower.contains("movie")
            }
            grade = isVideoError ? .drops : .warn
            summary = "Some data wasn't saved"
        } else if !issues.isEmpty {
            grade = .warn
            summary = issues.count == 1 ? issues[0].title : "\(issues.count) warnings"
        } else {
            grade = .clean
            summary = cleanSummary
        }

        return TakeHealth(grade: grade, summary: summary, issues: issues, manifestVerified: manifestVerified)
    }
}

/// Debounced live framing & capture coach.
/// Separates one-time onboarding hints (dismissed permanently after learned) from persistent
/// safety/quality warnings (`Slower`, `More light`, `Too close`, `Low texture`, `Smudge`, `Exposure shifted`)
/// which are NEVER permanently silenced.
final class CoachEngine: @unchecked Sendable {
    enum Signal: Equatable, Sendable {
        // One-time onboarding hints
        case pressToFilm
        case walkALittle
        // Persistent quality warnings (never permanently silenced!)
        case slower
        case moreLight
        case stepBack
        case moreTexture
        case lensSmudged
        case exposureShifted
        case thermalWarm

        var isOnboarding: Bool {
            switch self {
            case .pressToFilm, .walkALittle: true
            default: false
            }
        }

        var id: String {
            switch self {
            case .pressToFilm: "press"
            case .walkALittle: "walk"
            case .slower: "slower"
            case .moreLight: "light"
            case .stepBack: "back"
            case .moreTexture: "texture"
            case .lensSmudged: "smudge"
            case .exposureShifted: "exp_shift"
            case .thermalWarm: "thermal"
            }
        }

        var hint: CoachHint {
            switch self {
            case .pressToFilm: CoachHint(id: id, text: "Press to film", tone: .neutral)
            case .walkALittle: CoachHint(id: id, text: "Move slightly for parallax", tone: .neutral)
            case .slower: CoachHint(id: id, text: "Slower", tone: .warn)
            case .moreLight: CoachHint(id: id, text: "More light", tone: .warn)
            case .stepBack: CoachHint(id: id, text: "Step back slightly", tone: .warn)
            case .moreTexture: CoachHint(id: id, text: "Show more room detail", tone: .warn)
            case .lensSmudged: CoachHint(id: id, text: "Clean camera lens", tone: .warn)
            case .exposureShifted: CoachHint(id: id, text: "Exposure shifted while locked", tone: .alert)
            case .thermalWarm: CoachHint(id: id, text: "iPhone is warm. Second camera paused.", tone: .warn)
            }
        }
    }

    private let defaults: UserDefaults
    private var active: Signal?
    private var candidate: (signal: Signal, since: Double)?
    private var shownAt: Double = 0
    private var clearedAt: Double = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(for signal: Signal) -> String { "witness.coach.learned.\(signal.id)" }

    func isLearned(_ signal: Signal) -> Bool {
        guard signal.isOnboarding else { return false }
        return defaults.integer(forKey: key(for: signal)) >= 2
    }

    private func markLearned(_ signal: Signal, count: Int = 1) {
        guard signal.isOnboarding else { return }
        let k = key(for: signal)
        defaults.set(defaults.integer(forKey: k) + count, forKey: k)
    }

    /// Evaluates the current highest-priority signal at monotonic time `t` (seconds).
    @discardableResult
    func update(signal raw: Signal?, at t: Double) -> CoachHint? {
        let incoming = raw.flatMap { isLearned($0) ? nil : $0 }

        // These describe live camera state. Don't hold them on screen after it changes.
        if let active, active != incoming, active == .thermalWarm || active == .lensSmudged {
            reset()
        }
        if let cur = active {
            if incoming == cur {
                clearedAt = 0
                return cur.hint
            }
            // Persistent alert can immediately replace an onboarding hint.
            if cur.isOnboarding, let incoming, !incoming.isOnboarding {
                active = incoming
                shownAt = t
                clearedAt = 0
                candidate = nil
                return incoming.hint
            }
            if clearedAt == 0 { clearedAt = t }
            if t - shownAt >= 1.2, t - clearedAt >= 0.6 {
                markLearned(cur)
                active = nil
                candidate = nil
                clearedAt = 0
            }
            return active?.hint
        }

        guard let incoming else {
            candidate = nil
            return nil
        }
        let debounce = incoming == .exposureShifted ? 0.2 : 0.65
        if candidate?.signal != incoming {
            candidate = (incoming, t)
        } else if let c = candidate, t - c.since >= debounce {
            active = incoming
            shownAt = t
            clearedAt = 0
            candidate = nil
        }
        return active?.hint
    }

    func showWelcomeIfNeeded(at t: Double) -> CoachHint? {
        guard active == nil, candidate == nil, !isLearned(.pressToFilm) else { return nil }
        active = .pressToFilm
        shownAt = t
        clearedAt = 0
        return active?.hint
    }

    func userPressedRecord() {
        if active == .pressToFilm {
            markLearned(.pressToFilm, count: 2)
        }
        reset()
    }

    func reset() {
        active = nil
        candidate = nil
        clearedAt = 0
    }
}
