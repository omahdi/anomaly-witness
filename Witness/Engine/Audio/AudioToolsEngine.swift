import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import UIKit
import os

// MARK: - Shared Real FFT Helper (Accelerate / vDSP)

/// Real-to-complex FFT utilities wrapping `vDSP_fft_zrip`.
///
/// Note on scaling (verified against `Accelerate.framework`):
/// `vDSP_fft_zrip` forward multiplies by `2`, and inverse omits `1/N` (so `inv(fwd(x)) = 2 * N * x`).
/// Multiplying two forward-transformed spectra and inverting therefore yields `4 * N * conv(a, b)`,
/// so we scale by `1 / (4 * N)`. DC and Nyquist sit in `(realp[0], imagp[0])` and are both purely real.
private enum RealFFT {
    static func nextLog2(atLeast length: Int) -> Int {
        var log2n = 2
        var n = 4
        while n < length {
            n <<= 1
            log2n += 1
        }
        return log2n
    }

    static func forward(
        setup: FFTSetup,
        log2n: Int,
        input: [Float],
        real: inout [Float],
        imag: inout [Float]
    ) {
        let n = 1 << log2n
        let halfN = n >> 1
        precondition(input.count == n && real.count == halfN && imag.count == halfN)
        input.withUnsafeBufferPointer { inBuf in
            real.withUnsafeMutableBufferPointer { rBuf in
                imag.withUnsafeMutableBufferPointer { iBuf in
                    guard let inBase = inBuf.baseAddress,
                          let rBase = rBuf.baseAddress,
                          let iBase = iBuf.baseAddress else { return }
                    var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                    inBase.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward))
                }
            }
        }
    }

    /// Computes `IFFT(op(A) * B) / (4 * N)` where `conjugateA == true` yields `conj(A) * B` (cross-correlation of `B` with template `A`).
    static func multiplyAndInverse(
        setup: FFTSetup,
        log2n: Int,
        aReal: [Float],
        aImag: [Float],
        bReal: [Float],
        bImag: [Float],
        conjugateA: Bool,
        cReal: inout [Float],
        cImag: inout [Float],
        output: inout [Float]
    ) {
        let n = 1 << log2n
        let halfN = n >> 1
        precondition(
            aReal.count == halfN && aImag.count == halfN &&
            bReal.count == halfN && bImag.count == halfN &&
            cReal.count == halfN && cImag.count == halfN &&
            output.count == n
        )
        let conjFlag: Int32 = conjugateA ? -1 : 1
        let dc = aReal[0] * bReal[0]
        let nyq = aImag[0] * bImag[0]

        aReal.withUnsafeBufferPointer { arBuf in
            aImag.withUnsafeBufferPointer { aiBuf in
                bReal.withUnsafeBufferPointer { brBuf in
                    bImag.withUnsafeBufferPointer { biBuf in
                        cReal.withUnsafeMutableBufferPointer { crBuf in
                            cImag.withUnsafeMutableBufferPointer { ciBuf in
                                output.withUnsafeMutableBufferPointer { outBuf in
                                    guard let ar = arBuf.baseAddress,
                                          let ai = aiBuf.baseAddress,
                                          let br = brBuf.baseAddress,
                                          let bi = biBuf.baseAddress,
                                          let cr = crBuf.baseAddress,
                                          let ci = ciBuf.baseAddress,
                                          let out = outBuf.baseAddress else { return }
                                    var aSplit = DSPSplitComplex(
                                        realp: UnsafeMutablePointer(mutating: ar),
                                        imagp: UnsafeMutablePointer(mutating: ai)
                                    )
                                    var bSplit = DSPSplitComplex(
                                        realp: UnsafeMutablePointer(mutating: br),
                                        imagp: UnsafeMutablePointer(mutating: bi)
                                    )
                                    var cSplit = DSPSplitComplex(realp: cr, imagp: ci)
                                    vDSP_zvmul(&aSplit, 1, &bSplit, 1, &cSplit, 1, vDSP_Length(halfN), conjFlag)
                                    // Restore packed real DC and Nyquist bins (vDSP_zvmul treats bin 0 as complex).
                                    cr[0] = dc
                                    ci[0] = nyq
                                    vDSP_fft_zrip(setup, &cSplit, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Inverse))
                                    out.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                                        vDSP_ztoc(&cSplit, 1, cPtr, 2, vDSP_Length(halfN))
                                    }
                                    var scale = 1.0 / Float(4 * n)
                                    vDSP_vsmul(out, 1, &scale, out, 1, vDSP_Length(n))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Exact linear convolution of `a` and `b` (length `a.count + b.count - 1`).
    static func convolve(_ a: [Float], _ b: [Float]) -> [Float] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let outLen = a.count + b.count - 1
        let log2n = nextLog2(atLeast: outLen)
        let n = 1 << log2n
        let halfN = n >> 1
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var padA = [Float](repeating: 0, count: n)
        var padB = [Float](repeating: 0, count: n)
        for i in 0..<a.count { let v = a[i]; padA[i] = v.isFinite ? v : 0 }
        for i in 0..<b.count { let v = b[i]; padB[i] = v.isFinite ? v : 0 }

        var aRe = [Float](repeating: 0, count: halfN)
        var aIm = [Float](repeating: 0, count: halfN)
        var bRe = [Float](repeating: 0, count: halfN)
        var bIm = [Float](repeating: 0, count: halfN)
        var cRe = [Float](repeating: 0, count: halfN)
        var cIm = [Float](repeating: 0, count: halfN)
        var out = [Float](repeating: 0, count: n)

        forward(setup: setup, log2n: log2n, input: padA, real: &aRe, imag: &aIm)
        forward(setup: setup, log2n: log2n, input: padB, real: &bRe, imag: &bIm)
        multiplyAndInverse(
            setup: setup,
            log2n: log2n,
            aReal: aRe,
            aImag: aIm,
            bReal: bRe,
            bImag: bIm,
            conjugateA: false,
            cReal: &cRe,
            cImag: &cIm,
            output: &out
        )
        return Array(out.prefix(outLen))
    }
}

// MARK: - Impulse Response Analyzer (Pure-Swift Testable)

/// ISO 3382-1 acoustic impulse-response analyzer with iterative Lundeby noise-floor truncation,
/// noise-subtracted Schroeder backward integration with analytic tail compensation,
/// 5 octave-band RT60s, and Farina exponential sine-sweep generation & FFT deconvolution.
enum IRAnalyzer {
    static let octaveCentersHz: [Int] = [250, 500, 1000, 2000, 4000]
    static let minSNRForT20DB: Double = 25.0
    static let minSNRForT30DB: Double = 40.0
    static let decayCurvePoints: Int = 100

    private struct DecayResult {
        var peakAmp: Float
        var peakIdx: Int
        var noiseMS: Double
        var snrDB: Double
        var edt: Double?
        var t20: Double?
        var t30: Double?
        var rt60: Double?
        var curveDB: [Float]
        var decayDurationS: Double
    }

    static func analyze(
        samples: [Float],
        sampleRate: Double,
        method: IRSnapshot.Method = .clap,
        impulseTHost: Double? = nil,
        rawClipped: Bool? = nil
    ) -> IRSnapshot {
        guard sampleRate.isFinite, sampleRate >= 1000 else {
            return IRSnapshot(
                phase: .failed,
                method: method,
                qualityNote: "Low SNR — invalid sample rate",
                impulseTHost: impulseTHost
            )
        }
        let minSamples = max(64, Int((sampleRate * 0.05).rounded()))
        guard samples.count >= minSamples else {
            return IRSnapshot(
                phase: .failed,
                method: method,
                elapsedSeconds: Double(samples.count) / sampleRate,
                qualityNote: "Low SNR — recording too short to measure decay",
                impulseTHost: impulseTHost
            )
        }

        // Sanitize non-finite samples once.
        var clean = samples
        for i in clean.indices where !clean[i].isFinite {
            clean[i] = 0
        }

        let totalDuration = Double(clean.count) / sampleRate
        let broad = analyzeBand(
            clean,
            sampleRate: sampleRate,
            peakHint: nil,
            preRollEndHint: nil,
            earlyWindowS: 0.005,
            blockWindowS: 0.010,
            buildCurve: true
        )

        let peakDB = AudioMeterEngine.dbFromLinear(broad.peakAmp)
        let noiseDB = AudioMeterEngine.dbFromMeanSquare(broad.noiseMS)
        let snrClamped = Float(max(0.0, min(120.0, broad.snrDB)))

        guard broad.peakAmp > 1e-6 else {
            return IRSnapshot(
                phase: .failed,
                method: method,
                elapsedSeconds: totalDuration,
                peakDBFS: AudioMeterEngine.floorDB,
                noiseFloorDBFS: AudioMeterEngine.floorDB,
                snrDB: 0,
                qualityNote: "Low SNR — no impulse detected",
                impulseTHost: impulseTHost
            )
        }

        var quality: String
        var rt60: Double?
        var t20: Double?
        var t30: Double?
        var edt: Double? = broad.edt
        var octaveRT60: [String: Double] = [:]

        if broad.snrDB < minSNRForT20DB {
            rt60 = nil
            t20 = nil
            t30 = nil
            if broad.snrDB < 15.0 { edt = nil }
            quality = String(format: "Low SNR (%.0f dB) — need ≥ 25 dB for reliable RT60", snrClamped)
        } else {
            t20 = broad.t20
            t30 = broad.snrDB >= minSNRForT30DB ? broad.t30 : nil
            if broad.snrDB >= minSNRForT30DB, let validT30 = t30 {
                rt60 = validT30
                quality = String(format: "Good · T30 (SNR %.0f dB)", snrClamped)
            } else if let validT20 = t20 {
                rt60 = validT20
                quality = broad.snrDB >= minSNRForT30DB
                    ? String(format: "Good · T20 (SNR %.0f dB)", snrClamped)
                    : String(format: "Fair · T20 (SNR %.0f dB)", snrClamped)
            } else {
                rt60 = nil
                quality = String(format: "Low SNR — insufficient decay range (%.0f dB)", snrClamped)
            }

            let isClipped = rawClipped ?? (method == .clap && peakDB >= AudioMeterEngine.clipThresholdDBFS)
            if isClipped {
                quality += " · Peak clipped"
            }

            // 5 octave-band RT60s (4th-order Butterworth-like 1-octave bandpass: HP at fc/sqrt(2) + LP at fc*sqrt(2)).
            let sqrt2 = 2.0.squareRoot()
            let preGuard = Int((sampleRate * 0.005).rounded())
            let preRollEnd = max(0, broad.peakIdx - preGuard)
            for fcInt in octaveCentersHz {
                let fc = Double(fcInt)
                guard fc * sqrt2 < sampleRate * 0.48 else { continue }
                let filtered = filterOctaveBand(clean, centerHz: fc, sampleRate: sampleRate)
                let earlyS = max(0.005, 4.0 / fc)
                let blockS = max(0.010, 5.0 / fc)
                let band = analyzeBand(
                    filtered,
                    sampleRate: sampleRate,
                    peakHint: broad.peakIdx,
                    preRollEndHint: preRollEnd,
                    earlyWindowS: earlyS,
                    blockWindowS: blockS,
                    buildCurve: false
                )
                if band.snrDB >= minSNRForT20DB, let bandRT = band.rt60 {
                    octaveRT60["\(fcInt)"] = bandRT
                }
            }
        }

        return IRSnapshot(
            phase: .done,
            method: method,
            elapsedSeconds: totalDuration,
            peakDBFS: peakDB,
            noiseFloorDBFS: noiseDB,
            snrDB: snrClamped,
            edtSeconds: edt,
            t20Seconds: t20,
            t30Seconds: t30,
            rt60Seconds: rt60,
            octaveRT60: octaveRT60,
            decayCurveDB: broad.curveDB,
            decayDurationS: broad.decayDurationS,
            qualityNote: quality,
            savedPath: nil,
            impulseTHost: impulseTHost
        )
    }

    /// Generates a Farina (2000) exponential sine sweep and its `-6 dB/oct` amplitude-modulated
    /// inverse filter, normalized so `deconvolve(recorded: sweep, inverse: inverse)` peaks at `1.0`
    /// at index `sweep.count - 1`.
    static func makeLogSweep(
        sampleRate: Double = 48_000,
        duration: Double = 1.5,
        f0: Double = 100,
        f1: Double = 18_000,
        amplitude: Float = 0.7
    ) -> (sweep: [Float], inverse: [Float]) {
        guard sampleRate.isFinite, sampleRate > 0,
              duration.isFinite, duration > 0,
              f0.isFinite, f0 > 0,
              f1.isFinite, amplitude.isFinite else {
            return ([], [])
        }
        let f1Safe = min(f1, sampleRate * 0.48)
        let f0Safe = min(f0, f1Safe * 0.5)
        guard f1Safe > f0Safe else { return ([], []) }

        let n = max(16, Int((sampleRate * duration).rounded()))
        let w1 = 2.0 * .pi * f0Safe
        let w2 = 2.0 * .pi * f1Safe
        let l = duration / log(w2 / w1)
        let fadeS = min(0.015, duration * 0.05)
        let amp = Double(amplitude)

        var sweep = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let edge = min(t, Double(n - 1 - i) / sampleRate)
            let env = (fadeS > 0 && edge < fadeS) ? 0.5 * (1.0 - cos(.pi * edge / fadeS)) : 1.0
            let phase = w1 * l * (exp(t / l) - 1.0)
            sweep[i] = Float(sin(phase) * env * amp)
        }

        // Time-reversed sweep weighted by exp(-t / L) = w1 / w(t) to flatten the pink sweep spectrum.
        var invDouble = [Double](repeating: 0, count: n)
        var peakNorm = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let s = Double(sweep[n - 1 - i])
            let w = exp(-t / l)
            invDouble[i] = s * w
            peakNorm += s * s * w
        }
        let scale = peakNorm > 1e-20 ? (1.0 / peakNorm) : 1.0
        var inverse = [Float](repeating: 0, count: n)
        for i in 0..<n {
            inverse[i] = Float(invDouble[i] * scale)
        }
        return (sweep: sweep, inverse: inverse)
    }

    /// FFT-based linear deconvolution of a recorded sweep against the inverse filter from `makeLogSweep`.
    /// Returns the full linear convolution (length `recorded.count + inverse.count - 1`);
    /// for a zero-latency loopback, the linear impulse peak lands at `inverse.count - 1`.
    static func deconvolve(recorded: [Float], inverse: [Float]) -> [Float] {
        RealFFT.convolve(recorded, inverse)
    }

    // MARK: - Internal DSP

    private static func filterOctaveBand(_ samples: [Float], centerHz: Double, sampleRate: Double) -> [Float] {
        let sqrt2 = 2.0.squareRoot()
        var hp = AudioBiquad.highPass(fc: centerHz / sqrt2, sampleRate: sampleRate)
        var lp = AudioBiquad.lowPass(fc: centerHz * sqrt2, sampleRate: sampleRate)
        var bp = AudioBiquad.bandPass(fc: centerHz, q: sqrt2, sampleRate: sampleRate)
        var out = [Float](repeating: 0, count: samples.count)
        samples.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for i in 0..<samples.count {
                    let y = bp.process(lp.process(hp.process(Double(s[i]))))
                    d[i] = Float(y)
                }
            }
        }
        return out
    }

    private static func analyzeBand(
        _ samples: [Float],
        sampleRate: Double,
        peakHint: Int?,
        preRollEndHint: Int?,
        earlyWindowS: Double,
        blockWindowS: Double,
        buildCurve: Bool
    ) -> DecayResult {
        let n = samples.count

        // Locate impulse peak (for octave bands, search around the broadband peak to allow filter group delay).
        var peakAmp: Float = 0
        var peakIdx = 0
        if let hint = peakHint {
            let lo = max(0, hint - Int((sampleRate * 0.005).rounded()))
            let hi = min(n, hint + Int((sampleRate * 0.060).rounded()))
            if hi > lo {
                samples.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    var idx: vDSP_Length = 0
                    vDSP_maxmgvi(base.advanced(by: lo), 1, &peakAmp, &idx, vDSP_Length(hi - lo))
                    peakIdx = lo + Int(idx)
                }
            }
        } else {
            var idx: vDSP_Length = 0
            vDSP_maxmgvi(samples, 1, &peakAmp, &idx, vDSP_Length(n))
            peakIdx = Int(idx)
        }

        let postLen = n - peakIdx
        guard peakAmp > 1e-6, postLen >= 64 else {
            return DecayResult(
                peakAmp: peakAmp, peakIdx: peakIdx, noiseMS: 1e-12, snrDB: 0,
                edt: nil, t20: nil, t30: nil, rt60: nil, curveDB: [], decayDurationS: 0
            )
        }

        // Estimate noise floor from post-peak tail (last 10%) and pre-roll (excluding 5 ms guard).
        let tailLen = max(32, postLen / 10)
        let tailStart = max(peakIdx, n - tailLen)
        let tailMS = meanSquare(samples, from: tailStart, to: n)

        let preEnd = preRollEndHint ?? max(0, peakIdx - Int((sampleRate * 0.005).rounded()))
        let minPre = max(32, Int((sampleRate * 0.020).rounded()))
        let hasPre = preEnd >= minPre
        let preMS = hasPre ? meanSquare(samples, from: 0, to: preEnd) : 0.0

        // Treat < -140 dBFS (1e-14) as synthetic digital zero so a zero-padded pre-roll doesn't mask noisy tails.
        let digitalZero = 1e-14
        var noiseMS: Double
        if hasPre && preMS >= digitalZero && tailMS >= digitalZero {
            noiseMS = min(preMS, tailMS)
        } else if tailMS >= digitalZero {
            noiseMS = tailMS
        } else if hasPre && preMS >= digitalZero {
            noiseMS = preMS
        } else {
            noiseMS = 1e-12
        }

        // Early energy: peak short-window mean-square right at the impulse onset (avoids 3-sigma crest-factor inflation).
        let earlyWin = min(postLen, max(16, Int((sampleRate * earlyWindowS).rounded())))
        var earlyMS = meanSquare(samples, from: peakIdx, to: peakIdx + earlyWin)
        let probeShift = min(max(0, postLen - earlyWin), earlyWin)
        if probeShift > 0 {
            let shifted = meanSquare(samples, from: peakIdx + probeShift / 2, to: peakIdx + probeShift / 2 + earlyWin)
            if shifted > earlyMS { earlyMS = shifted }
        }
        var snrDB = 10.0 * log10(max(earlyMS, 1e-20) / max(noiseMS, 1e-20))

        // Iterative Lundeby truncation using short-time averaged energy blocks.
        let blkLen = max(16, Int((sampleRate * blockWindowS).rounded()))
        let nBlk = postLen / blkLen
        var truncIdx = postLen
        var tailEnergySamples = 0.0

        if nBlk >= 4 {
            var blockDB = [Double](repeating: -200, count: nBlk)
            var blockT = [Double](repeating: 0, count: nBlk)
            var maxBlockDB = -200.0
            for k in 0..<nBlk {
                let s0 = peakIdx + k * blkLen
                let ms = meanSquare(samples, from: s0, to: s0 + blkLen)
                let db = 10.0 * log10(max(ms, 1e-20))
                blockDB[k] = db
                blockT[k] = (Double(k) + 0.5) * Double(blkLen) / sampleRate
                if db > maxBlockDB { maxBlockDB = db }
            }

            var noiseDB = 10.0 * log10(max(noiseMS, 1e-20))
            var xs: [Double] = []
            var ys: [Double] = []
            xs.reserveCapacity(nBlk)
            ys.reserveCapacity(nBlk)

            for _ in 0..<4 {
                // First sustained drop below noise + 5..7 dB.
                var stopK = nBlk
                for k in 1..<nBlk {
                    let b0 = blockDB[k] < noiseDB + 5.0
                    let b1 = (k + 1 >= nBlk) || blockDB[k + 1] < noiseDB + 7.0
                    let b2 = (k + 2 >= nBlk) || blockDB[k + 2] < noiseDB + 7.0
                    if b0 && b1 && b2 {
                        stopK = k
                        break
                    }
                }

                xs.removeAll(keepingCapacity: true)
                ys.removeAll(keepingCapacity: true)
                let lo = noiseDB + 5.0
                let hi = min(maxBlockDB, noiseDB + 30.0)
                for k in 0..<stopK where blockDB[k] >= lo && blockDB[k] <= hi {
                    xs.append(blockT[k])
                    ys.append(blockDB[k])
                }
                if xs.count < 3 {
                    xs.removeAll(keepingCapacity: true)
                    ys.removeAll(keepingCapacity: true)
                    for k in 0..<stopK where blockDB[k] >= lo {
                        xs.append(blockT[k])
                        ys.append(blockDB[k])
                    }
                }

                guard let fit = linearRegression(xs: xs, ys: ys), fit.slope < -0.5 else {
                    if stopK < nBlk && stopK >= 2 {
                        truncIdx = max(64, min(postLen, stopK * blkLen))
                        tailEnergySamples = 0.0
                    }
                    break
                }

                let tCross = (noiseDB - fit.intercept) / fit.slope
                guard tCross.isFinite, tCross > 0 else { break }

                // Refine noise floor from region starting 5 dB past the intersection point.
                let maxT = Double(postLen) / sampleRate
                let tNoise = tCross + (-5.0 / fit.slope)
                let noiseStart = (tNoise.isFinite && tNoise > 0 && tNoise < maxT)
                    ? Int((tNoise * sampleRate).rounded(.down))
                    : postLen
                if noiseStart > 0, postLen - noiseStart >= max(64, postLen / 10) {
                    let cand = meanSquare(samples, from: peakIdx + noiseStart, to: n)
                    if cand >= digitalZero {
                        noiseMS = (hasPre && preMS >= digitalZero) ? min(preMS, cand) : cand
                        noiseDB = 10.0 * log10(noiseMS)
                    }
                }

                let tTrunc = max(0.02, min(maxT, tCross))
                truncIdx = max(64, min(postLen, Int((tTrunc * sampleRate).rounded())))

                // Analytic Lundeby/Chu tail-energy compensation beyond `tTrunc`.
                let alpha = (-fit.slope) * log(10.0) / 10.0
                let pTruncDB = fit.intercept + fit.slope * (Double(truncIdx) / sampleRate)
                let pTrunc = pow(10.0, max(-160.0, min(20.0, pTruncDB)) / 10.0)
                tailEnergySamples = alpha > 1e-6 ? (pTrunc / alpha) * sampleRate : 0.0
            }

            snrDB = 10.0 * log10(max(earlyMS, 1e-20) / max(noiseMS, 1e-20))
        }

        // Schroeder backward integration with unbiased noise-floor subtraction.
        var edc = [Double](repeating: 0, count: truncIdx)
        var acc = tailEnergySamples
        var maxEDC = acc
        let subtractNoise = noiseMS >= digitalZero ? noiseMS : 0.0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let post = base.advanced(by: peakIdx)
            var i = truncIdx - 1
            while i >= 0 {
                let v = Double(post[i])
                acc += v * v - subtractNoise
                if acc < 0 { acc = 0 }
                edc[i] = acc
                if acc > maxEDC { maxEDC = acc }
                i -= 1
            }
        }

        guard maxEDC > 1e-30 else {
            return DecayResult(
                peakAmp: peakAmp, peakIdx: peakIdx, noiseMS: noiseMS, snrDB: max(0, snrDB),
                edt: nil, t20: nil, t30: nil, rt60: nil, curveDB: [], decayDurationS: 0
            )
        }

        var edcDB = [Double](repeating: -60.0, count: truncIdx)
        let invMax = 1.0 / maxEDC
        var minus60Idx = truncIdx - 1
        var foundMinus60 = false
        for i in 0..<truncIdx {
            let ratio = max(edc[i] * invMax, 1e-12)
            let db = min(0.0, 10.0 * log10(ratio))
            edcDB[i] = db
            if !foundMinus60 && db <= -60.0 {
                minus60Idx = i
                foundMinus60 = true
            }
        }

        let edt = fitDecayRT60(edcDB: edcDB, sampleRate: sampleRate, highDB: 0.0, lowDB: -10.0)
        let t20 = snrDB >= minSNRForT20DB
            ? fitDecayRT60(edcDB: edcDB, sampleRate: sampleRate, highDB: -5.0, lowDB: -25.0)
            : nil
        let t30 = snrDB >= minSNRForT30DB
            ? fitDecayRT60(edcDB: edcDB, sampleRate: sampleRate, highDB: -5.0, lowDB: -35.0)
            : nil
        let rt60: Double?
        if snrDB < minSNRForT20DB {
            rt60 = nil
        } else if snrDB >= minSNRForT30DB, let t30 {
            rt60 = t30
        } else {
            rt60 = t20
        }

        var curve: [Float] = []
        let curveEnd = max(1, foundMinus60 ? minus60Idx : (truncIdx - 1))
        let decayDur = Double(curveEnd) / sampleRate
        if buildCurve {
            let pts = min(decayCurvePoints, max(2, curveEnd + 1))
            curve.reserveCapacity(pts)
            for k in 0..<pts {
                let idx = (k * curveEnd) / max(1, pts - 1)
                let clamped = max(-60.0, min(0.0, edcDB[idx]))
                curve.append(Float(clamped))
            }
            if !curve.isEmpty { curve[0] = 0 }
        }

        return DecayResult(
            peakAmp: peakAmp,
            peakIdx: peakIdx,
            noiseMS: noiseMS,
            snrDB: max(0.0, snrDB),
            edt: edt,
            t20: t20,
            t30: t30,
            rt60: rt60,
            curveDB: curve,
            decayDurationS: decayDur
        )
    }

    private static func fitDecayRT60(
        edcDB: [Double],
        sampleRate: Double,
        highDB: Double,
        lowDB: Double
    ) -> Double? {
        guard edcDB.count >= 8 else { return nil }
        var i0 = -1
        var i1 = -1
        if highDB >= 0 {
            i0 = 0
        }
        for i in 0..<edcDB.count {
            let v = edcDB[i]
            if i0 < 0 && v <= highDB {
                i0 = i
            }
            if i0 >= 0 && v <= lowDB {
                i1 = i
                break
            }
        }
        guard i0 >= 0, i1 > i0 + 3 else { return nil }

        let span = i1 - i0
        let step = max(1, span / 2000)
        var xs: [Double] = []
        var ys: [Double] = []
        xs.reserveCapacity(span / step + 2)
        ys.reserveCapacity(span / step + 2)
        var i = i0
        while i <= i1 {
            xs.append(Double(i - i0) / sampleRate)
            ys.append(edcDB[i])
            i += step
        }
        if (i1 - i0) % step != 0 {
            xs.append(Double(i1 - i0) / sampleRate)
            ys.append(edcDB[i1])
        }

        guard let fit = linearRegression(xs: xs, ys: ys), fit.slope < -0.5 else { return nil }
        // Equivalent to (-10/slope)*6 for EDT, (-20/slope)*3 for T20, (-30/slope)*2 for T30.
        let rt60 = -60.0 / fit.slope
        guard rt60.isFinite, rt60 >= 0.02, rt60 <= 30.0 else { return nil }
        return rt60
    }

    private static func meanSquare(_ samples: [Float], from start: Int, to end: Int) -> Double {
        let lo = max(0, start)
        let hi = min(samples.count, end)
        let count = hi - lo
        guard count > 0 else { return 0 }
        var sum = 0.0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in lo..<hi {
                let v = Double(base[i])
                sum += v * v
            }
        }
        return sum / Double(count)
    }

    private static func linearRegression(xs: [Double], ys: [Double]) -> (slope: Double, intercept: Double)? {
        let n = min(xs.count, ys.count)
        guard n >= 2 else { return nil }
        var meanX = 0.0
        var meanY = 0.0
        for i in 0..<n {
            meanX += xs[i]
            meanY += ys[i]
        }
        let invN = 1.0 / Double(n)
        meanX *= invN
        meanY *= invN

        var sxx = 0.0
        var sxy = 0.0
        for i in 0..<n {
            let dx = xs[i] - meanX
            sxx += dx * dx
            sxy += dx * (ys[i] - meanY)
        }
        guard sxx > 1e-20 else { return nil }
        let slope = sxy / sxx
        let intercept = meanY - slope * meanX
        guard slope.isFinite, intercept.isFinite else { return nil }
        return (slope, intercept)
    }
}

// MARK: - Sync Tone Player (No MPVolumeView)

/// Plays the 0.35 s 1→6 kHz linear sync chirp and 1 kHz 1-frame sync pop via `AVAudioPlayer`.
/// Uses `AVAudioPlayer.volume` directly and never touches `MPVolumeView` or system volume.
final class SyncTonePlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "anomaly.witness.synctone", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let cachedLatency = OSAllocatedUnfairLock<Double>(initialState: 0)
    private let sampleRate: Double = 48_000
    private let chirpData: Data?
    private var chirpPlayer: AVAudioPlayer?
    private var popPlayers: [Int: AVAudioPlayer] = [:]
    private var resetObserverToken: NSObjectProtocol?

    init() {
        queue.setSpecific(key: queueKey, value: 1)
        let samples = PCMConverter.makeChirpSamples(
            sampleRate: 48_000,
            duration: 0.35,
            f0: 1000,
            f1: 6000,
            fadeS: 0.01,
            amplitude: 0.9
        )
        self.chirpData = try? StreamingWAVWriter.makeWAVData(
            planar: [samples],
            sampleRate: 48_000,
            bitDepth: 16
        )
        // Always dispatch eviction asynchronously onto `queue` so a synchronous `queue: nil`
        // notification fired during AVAudioSession IPC can never self-deadlock.
        self.resetObserverToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                self?.evictCachedPlayersOnQueue()
            }
        }
    }

    deinit {
        if let token = resetObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func onQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        }
        return queue.sync(execute: body)
    }

    /// Pre-warms the chirp `AVAudioPlayer` off the caller's thread so the first `playChirp()` starts quickly.
    func prepare() {
        queue.async { [weak self] in
            _ = self?.ensureChirpPlayerLocked()
        }
    }

    /// Non-blocking chirp trigger for `@MainActor` callers (e.g. Smart Slate clap).
    func playChirpAsync(volume: Float = 0.85, allowPlaybackReset: Bool = false) -> (tHostScheduled: Double, outputLatencyS: Double) {
        let scheduled = ClockSync.hostTimeNow()
        let lat = cachedLatency.withLock { $0 }
        queue.async { [weak self] in
            _ = self?.playChirpResult(volume: volume, allowPlaybackReset: allowPlaybackReset)
        }
        return (scheduled, lat)
    }

    /// Non-blocking pop trigger for `@MainActor` callers (e.g. Smart Slate clap).
    func playPopAsync(fps: Double = 30, volume: Float = 0.85, allowPlaybackReset: Bool = false) -> (tHostScheduled: Double, outputLatencyS: Double) {
        let scheduled = ClockSync.hostTimeNow()
        let lat = cachedLatency.withLock { $0 }
        queue.async { [weak self] in
            _ = self?.playPopResult(fps: fps, volume: volume, allowPlaybackReset: allowPlaybackReset)
        }
        return (scheduled, lat)
    }

    @discardableResult
    func playChirp(volume: Float = 0.85) -> (tHostScheduled: Double, outputLatencyS: Double) {
        let res = playChirpResult(volume: volume)
        return (res.tHostScheduled, res.outputLatencyS)
    }

    @discardableResult
    func playChirpResult(volume: Float = 0.85, allowPlaybackReset: Bool = false) -> (tHostScheduled: Double, outputLatencyS: Double, played: Bool) {
        onQueueSync {
            prepareOutputRouteOnQueue(allowPlaybackReset: allowPlaybackReset)
            let latency = max(0.0, AVAudioSession.sharedInstance().outputLatency)
            cachedLatency.withLock { $0 = latency }
            let wasCached = (chirpPlayer != nil)
            guard let player = ensureChirpPlayerLocked() else {
                return (ClockSync.hostTimeNow(), latency, false)
            }
            let first = trigger(player, volume: volume, latency: latency, alreadyPrepared: !wasCached)
            if first.played { return first }
            chirpPlayer = nil
            if wasCached, let fresh = ensureChirpPlayerLocked() {
                let retry = trigger(fresh, volume: volume, latency: latency, alreadyPrepared: true)
                if retry.played { return retry }
                chirpPlayer = nil
                AppLogger.warn("audio", "sync chirp playback failed after recreating player")
                return retry
            }
            AppLogger.warn("audio", "sync chirp playback failed")
            return first
        }
    }

    @discardableResult
    func playPop(fps: Double = 30, volume: Float = 0.85) -> (tHostScheduled: Double, outputLatencyS: Double) {
        let res = playPopResult(fps: fps, volume: volume)
        return (res.tHostScheduled, res.outputLatencyS)
    }

    @discardableResult
    func playPopResult(fps: Double = 30, volume: Float = 0.85, allowPlaybackReset: Bool = false) -> (tHostScheduled: Double, outputLatencyS: Double, played: Bool) {
        onQueueSync {
            prepareOutputRouteOnQueue(allowPlaybackReset: allowPlaybackReset)
            let latency = max(0.0, AVAudioSession.sharedInstance().outputLatency)
            cachedLatency.withLock { $0 = latency }
            let safeFPS = (fps.isFinite && fps > 0) ? fps : 30.0
            let key = Int((safeFPS * 100.0).rounded())
            let wasCached = (popPlayers[key] != nil)
            guard let player = ensurePopPlayerLocked(key: key, fps: safeFPS) else {
                return (ClockSync.hostTimeNow(), latency, false)
            }
            let first = trigger(player, volume: volume, latency: latency, alreadyPrepared: !wasCached)
            if first.played { return first }
            popPlayers.removeValue(forKey: key)
            if wasCached, let fresh = ensurePopPlayerLocked(key: key, fps: safeFPS) {
                let retry = trigger(fresh, volume: volume, latency: latency, alreadyPrepared: true)
                if retry.played { return retry }
                popPlayers.removeValue(forKey: key)
                AppLogger.warn("audio", "sync pop playback failed after recreating player")
                return retry
            }
            AppLogger.warn("audio", "sync pop playback failed")
            return first
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.chirpPlayer?.stop()
            for p in self.popPlayers.values { p.stop() }
        }
    }

    private func evictCachedPlayersOnQueue() {
        chirpPlayer = nil
        popPlayers.removeAll()
    }

    private func prepareOutputRouteOnQueue(allowPlaybackReset: Bool) {
        let session = AVAudioSession.sharedInstance()
        let isStaleSpatial = allowPlaybackReset && session.mode.rawValue == "AVAudioSessionModeSpatialCapture"
        if session.category == .soloAmbient || session.category == .ambient || isStaleSpatial {
            do {
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
            } catch {
                AppLogger.warn("audio", "sync tone playback category switch failed: \(error.localizedDescription)")
            }
        } else if session.category == .playAndRecord {
            let outputs = session.currentRoute.outputs
            if !outputs.isEmpty && outputs.allSatisfy({ $0.portType == .builtInReceiver }) {
                try? session.overrideOutputAudioPort(.speaker)
            }
        }
    }

    private func ensureChirpPlayerLocked() -> AVAudioPlayer? {
        if let existing = chirpPlayer { return existing }
        guard let data = chirpData,
              let player = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue) else {
            return nil
        }
        player.prepareToPlay()
        chirpPlayer = player
        return player
    }

    private func ensurePopPlayerLocked(key: Int, fps: Double) -> AVAudioPlayer? {
        if let cached = popPlayers[key] { return cached }
        let samples = PCMConverter.makePopSamples(
            sampleRate: sampleRate,
            fps: fps,
            freqHz: 1000,
            amplitude: 0.9
        )
        guard let data = try? StreamingWAVWriter.makeWAVData(planar: [samples], sampleRate: sampleRate, bitDepth: 16),
              let created = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue) else {
            return nil
        }
        created.prepareToPlay()
        popPlayers[key] = created
        return created
    }

    private func trigger(
        _ player: AVAudioPlayer,
        volume: Float,
        latency: Double,
        alreadyPrepared: Bool = false
    ) -> (tHostScheduled: Double, outputLatencyS: Double, played: Bool) {
        let clamped = volume.isFinite ? max(0.0, min(1.0, volume)) : 0.85
        let wasPlaying = player.isPlaying
        if wasPlaying {
            player.stop()
        }
        player.currentTime = 0
        player.volume = clamped
        if !alreadyPrepared || wasPlaying {
            player.prepareToPlay()
        }
        let tHost = ClockSync.hostTimeNow()
        let played = player.play()
        return (tHost, latency, played)
    }
}

// MARK: - Waveform Analyzer & Matched-Filter Chirp Detector

/// Streams WAV/CAF/MOV audio into `WaveformData` and detects 0.35 s 1→6 kHz linear sync chirps
/// using an overlap-save FFT normalized matched filter (zero-mean Pearson NCC) with 0.3 s NMS.
enum WaveformAnalyzer {
    static let chirpThreshold: Double = 0.25
    static let chirpRefractorySeconds: Double = 0.30
    private static let chirpMinRMS: Double = 5e-4 // ~ -66 dBFS

    static func analyze(track: AudioTrackRef, buckets: Int) async -> WaveformData? {
        guard FileManager.default.fileExists(atPath: track.url.path) else { return nil }
        let bucketCount = max(1, min(buckets, 16_384))
        let ext = track.url.pathExtension.lowercased()
        let preferAssetReader = (ext == "mov" || ext == "mp4" || ext == "m4v")

        if !preferAssetReader {
            let fileResult = await runOnIO {
                analyzeWithAudioFile(track: track, buckets: bucketCount)
            }
            if let fileResult { return fileResult }
        }

        // AVAssetReader path (primary for .mov/.mp4 and fallback for anything AVAudioFile declines).
        let asset = AVURLAsset(url: track.url)
        guard let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              !audioTracks.isEmpty else {
            return nil
        }
        let chosenTrack = selectAudioTrack(from: audioTracks, ref: track)
        let formatDescs = (try? await chosenTrack.load(.formatDescriptions)) ?? []
        let hintASBD = formatDescs.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let hintRate = hintASBD.map(\.mSampleRate) ?? (track.sampleRate > 0 ? track.sampleRate : 48_000)
        let hintChannels = hintASBD.map { Int($0.mChannelsPerFrame) } ?? max(1, track.channels)

        let boxed = AssetTrackBox(asset: asset, track: chosenTrack)
        return await runOnIO {
            analyzeWithAssetReader(
                asset: boxed.asset,
                assetTrack: boxed.track,
                ref: track,
                buckets: bucketCount,
                hintRate: hintRate,
                hintChannels: hintChannels
            )
        }
    }

    /// Detects onset timestamps (in seconds) of 0.35 s 1→6 kHz linear sync chirps in `samples`.
    /// Accurate to sub-millisecond (< 5 ms), handles arbitrary sample rates, polarity inversion,
    /// and DC offset, with greedy peak-first non-maximum suppression (0.3 s refractory).
    static func detectChirps(samples: [Float], sampleRate: Double) -> [Double] {
        guard let detector = StreamingChirpDetector(sampleRate: sampleRate) else { return [] }
        guard samples.count >= detector.templateLength else { return [] }
        detector.feed(samples)
        return detector.finish()
    }

    // MARK: - Readers

    private struct AssetTrackBox: @unchecked Sendable {
        let asset: AVURLAsset
        let track: AVAssetTrack
    }

    private static func runOnIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: work())
            }
        }
    }

    private static func selectAudioTrack(from tracks: [AVAssetTrack], ref: AudioTrackRef) -> AVAssetTrack {
        // Support explicit suffix like "mov:1" or "room.mov#1" when a .mov carries dual audio tracks.
        for sep: Character in [":", "#"] where ref.id.contains(sep) {
            if let last = ref.id.split(separator: sep).last,
               let idx = Int(last),
               tracks.indices.contains(idx) {
                return tracks[idx]
            }
        }
        return tracks[0]
    }

    private static func analyzeWithAudioFile(track: AudioTrackRef, buckets: Int) -> WaveformData? {
        guard let file = try? AVAudioFile(
            forReading: track.url,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ) else {
            return nil
        }
        let format = file.processingFormat
        let sr = format.sampleRate
        let chCount = Int(format.channelCount)
        let totalExpected = max(0, file.length)
        guard sr > 0, chCount > 0 else { return nil }

        let chunkFrames: AVAudioFrameCount = 32_768
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            return nil
        }

        let meter = makeMeter(channels: chCount, sampleRate: sr, bitDepth: track.bitDepth)
        let chirpDetectors = makeChirpDetectors(sampleRate: sr, channels: chCount, role: track.role)
        var acc = DirectBucketAccumulator(buckets: buckets, expectedFrames: totalExpected)
        var planar = (0..<chCount).map { _ in [Float]() }
        var totalRead: Int64 = 0
        var allSumSq = 0.0
        var allSampleCount: Int64 = 0

        while file.framePosition < totalExpected {
            let remaining = totalExpected - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
            do {
                try file.read(into: buffer, frameCount: toRead)
            } catch {
                break
            }
            let got = Int(buffer.frameLength)
            guard got > 0, let floatData = buffer.floatChannelData else { break }

            for ch in 0..<chCount {
                if planar[ch].count != got {
                    planar[ch] = [Float](repeating: 0, count: got)
                }
                planar[ch].withUnsafeMutableBufferPointer { dst in
                    guard let d = dst.baseAddress else { return }
                    memcpy(d, floatData[ch], got * MemoryLayout<Float>.size)
                    for i in 0..<got where !d[i].isFinite { d[i] = 0 }
                }
            }

            let t = Double(totalRead) / sr
            meter.process(planar: planar, tHost: t, sampleRate: sr)
            for (ch, det) in chirpDetectors.enumerated() where ch < planar.count {
                det.feed(planar[ch])
            }
            acc.ingest(planar: planar, frameCount: got, startFrame: totalRead, sumSqOut: &allSumSq, sampleCountOut: &allSampleCount)
            totalRead += Int64(got)
        }

        file.close()
        let (peaks, rms) = acc.finalize()
        let snap = meter.snapshot(at: Double(totalRead) / sr)
        let overallRMS = allSampleCount > 0
            ? AudioMeterEngine.dbFromMeanSquare(allSumSq / Double(allSampleCount))
            : AudioMeterEngine.floorDB

        return WaveformData(
            trackID: track.id,
            durationSeconds: Double(totalRead) / sr,
            sampleRate: sr,
            channels: chCount,
            peaks: peaks,
            rms: rms,
            peakDBFS: AudioMeterEngine.dbFromLinear(meter.overallPeakLinear),
            rmsDBFS: overallRMS,
            lufsI: snap.integratedLUFS,
            clippedSamples: meter.totalClippedSamples,
            detectedSyncOffsetsS: StreamingChirpDetector.finishMerged(chirpDetectors)
        )
    }

    private static func analyzeWithAssetReader(
        asset: AVURLAsset,
        assetTrack: AVAssetTrack,
        ref: AudioTrackRef,
        buckets: Int,
        hintRate: Double,
        hintChannels: Int
    ) -> WaveformData? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: assetTrack, outputSettings: settings)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else {
            AppLogger.warn("waveform", "AVAssetReader failed for \(ref.url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown")")
            return nil
        }

        let converter = PCMConverter()
        var sr = hintRate > 0 ? hintRate : 48_000
        var chCount = max(1, hintChannels)
        var meter: AudioMeterEngine?
        var chirpDetectors: [StreamingChirpDetector] = []
        var firstPTS: Double?
        var expectedChirpFrame: Int64 = 0
        var tiles = AdaptiveTileAccumulator()
        var totalRead: Int64 = 0
        var allSumSq = 0.0
        var allSampleCount: Int64 = 0

        while let sb = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sb) > 0,
                  let decoded = converter.decode(sb) else {
                continue
            }
            if meter == nil {
                sr = decoded.sampleRate
                chCount = decoded.channelCount
                meter = makeMeter(channels: chCount, sampleRate: sr, bitDepth: ref.bitDepth)
                chirpDetectors = makeChirpDetectors(sampleRate: sr, channels: chCount, role: ref.role)
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if pts.isNumeric, pts.seconds.isFinite {
                if let base = firstPTS {
                    let relSeconds = pts.seconds - base
                    let scaled = (relSeconds * sr).rounded()
                    if relSeconds > 0, scaled.isFinite, scaled < Double(Int64.max / 2) {
                        let relFrame = Int64(scaled)
                        let gap = relFrame - expectedChirpFrame
                        if gap > 1 {
                            for det in chirpDetectors {
                                det.advanceGap(samples: gap)
                            }
                            expectedChirpFrame += gap
                        }
                    }
                } else {
                    firstPTS = pts.seconds
                }
            }
            let t = Double(totalRead) / sr
            meter?.process(planar: decoded.channels, tHost: t, sampleRate: decoded.sampleRate)
            for (ch, det) in chirpDetectors.enumerated() where ch < decoded.channels.count {
                det.feed(decoded.channels[ch])
            }
            expectedChirpFrame += Int64(decoded.frameCount)
            tiles.ingest(planar: decoded.channels, frameCount: decoded.frameCount, sumSqOut: &allSumSq, sampleCountOut: &allSampleCount)
            totalRead += Int64(decoded.frameCount)
        }

        if reader.status == .reading {
            reader.cancelReading()
        }
        guard totalRead > 0 || reader.status == .completed else { return nil }

        let (peaks, rms) = tiles.finalize(buckets: buckets)
        let activeMeter = meter ?? makeMeter(channels: chCount, sampleRate: sr, bitDepth: ref.bitDepth)
        let snap = activeMeter.snapshot(at: Double(totalRead) / sr)
        let overallRMS = allSampleCount > 0
            ? AudioMeterEngine.dbFromMeanSquare(allSumSq / Double(allSampleCount))
            : AudioMeterEngine.floorDB

        return WaveformData(
            trackID: ref.id,
            durationSeconds: Double(totalRead) / sr,
            sampleRate: sr,
            channels: chCount,
            peaks: peaks,
            rms: rms,
            peakDBFS: AudioMeterEngine.dbFromLinear(activeMeter.overallPeakLinear),
            rmsDBFS: overallRMS,
            lufsI: snap.integratedLUFS,
            clippedSamples: activeMeter.totalClippedSamples,
            detectedSyncOffsetsS: StreamingChirpDetector.finishMerged(chirpDetectors).map { $0 + (firstPTS ?? 0.0) }
        )
    }

    private static func makeChirpDetectors(sampleRate: Double, channels: Int, role: String) -> [StreamingChirpDetector] {
        // Keep channel 0 (omnidirectional W) for FOA; otherwise inspect each channel (capped at 8)
        // so single-input multichannel interfaces (e.g. chirp on input 2) are detected without phase cancellation.
        let count = (role == "foa" || channels <= 1) ? 1 : min(channels, 8)
        var out: [StreamingChirpDetector] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            if let det = StreamingChirpDetector(sampleRate: sampleRate) {
                out.append(det)
            }
        }
        return out
    }

    private static func makeMeter(channels: Int, sampleRate: Double, bitDepth: Int) -> AudioMeterEngine {
        let m = AudioMeterEngine(sampleRate: sampleRate)
        let specs = (0..<channels).map {
            ChannelSpec(id: "ch\($0 + 1)", label: "\($0 + 1)", role: "Channel \($0 + 1)")
        }
        m.configure(channels: specs, sampleRate: sampleRate, bitDepth: bitDepth > 0 ? bitDepth : 24, strategy: "file")
        return m
    }

    // MARK: - Bucket Accumulators

    private struct DirectBucketAccumulator {
        let buckets: Int
        let expectedFrames: Int64
        var peaks: [Float]
        var sumSq: [Double]
        var counts: [Int]

        init(buckets: Int, expectedFrames: Int64) {
            self.buckets = buckets
            self.expectedFrames = max(1, expectedFrames)
            self.peaks = [Float](repeating: 0, count: buckets)
            self.sumSq = [Double](repeating: 0, count: buckets)
            self.counts = [Int](repeating: 0, count: buckets)
        }

        mutating func ingest(
            planar: [[Float]],
            frameCount: Int,
            startFrame: Int64,
            sumSqOut: inout Double,
            sampleCountOut: inout Int64
        ) {
            let chCount = planar.count
            guard chCount > 0, frameCount > 0 else { return }
            let b64 = Int64(buckets)
            for i in 0..<frameCount {
                var framePeak: Float = 0
                var frameSq = 0.0
                for ch in 0..<chCount {
                    let v = planar[ch][i]
                    let av = abs(v)
                    if av > framePeak { framePeak = av }
                    let vd = Double(v)
                    frameSq += vd * vd
                }
                sumSqOut += frameSq
                sampleCountOut += Int64(chCount)
                let b = min(buckets - 1, Int(((startFrame + Int64(i)) * b64) / expectedFrames))
                if framePeak > peaks[b] { peaks[b] = framePeak }
                sumSq[b] += frameSq / Double(chCount)
                counts[b] += 1
            }
        }

        func finalize() -> (peaks: [Float], rms: [Float]) {
            var outPeaks = [Float](repeating: 0, count: buckets)
            var outRMS = [Float](repeating: 0, count: buckets)
            for b in 0..<buckets {
                outPeaks[b] = min(1.0, max(0.0, peaks[b]))
                if counts[b] > 0 {
                    outRMS[b] = min(1.0, Float(sqrt(max(0.0, sumSq[b] / Double(counts[b])))))
                }
            }
            return (outPeaks, outRMS)
        }
    }

    /// Bounded-memory tile accumulator for streams whose exact frame count is unknown ahead of time.
    private struct AdaptiveTileAccumulator {
        private static let maxTiles = 65_536
        private var tileSize = 128
        private var tilePeaks: [Float] = []
        private var tileSumSq: [Double] = []
        private var tileCounts: [Int] = []
        private var curPeak: Float = 0
        private var curSumSq: Double = 0
        private var curCount: Int = 0

        mutating func ingest(
            planar: [[Float]],
            frameCount: Int,
            sumSqOut: inout Double,
            sampleCountOut: inout Int64
        ) {
            let chCount = planar.count
            guard chCount > 0, frameCount > 0 else { return }
            let invCh = 1.0 / Double(chCount)
            for i in 0..<frameCount {
                var framePeak: Float = 0
                var frameSq = 0.0
                for ch in 0..<chCount {
                    let v = planar[ch][i]
                    let av = abs(v)
                    if av > framePeak { framePeak = av }
                    let vd = Double(v)
                    frameSq += vd * vd
                }
                sumSqOut += frameSq
                sampleCountOut += Int64(chCount)
                if framePeak > curPeak { curPeak = framePeak }
                curSumSq += frameSq * invCh
                curCount += 1
                if curCount >= tileSize {
                    tilePeaks.append(curPeak)
                    tileSumSq.append(curSumSq)
                    tileCounts.append(curCount)
                    curPeak = 0
                    curSumSq = 0
                    curCount = 0
                    if tilePeaks.count >= Self.maxTiles {
                        compact()
                    }
                }
            }
        }

        private mutating func compact() {
            let pairs = tilePeaks.count / 2
            var np = [Float](); np.reserveCapacity(pairs)
            var ns = [Double](); ns.reserveCapacity(pairs)
            var nc = [Int](); nc.reserveCapacity(pairs)
            for i in 0..<pairs {
                let a = 2 * i, b = a + 1
                np.append(max(tilePeaks[a], tilePeaks[b]))
                ns.append(tileSumSq[a] + tileSumSq[b])
                nc.append(tileCounts[a] + tileCounts[b])
            }
            tilePeaks = np
            tileSumSq = ns
            tileCounts = nc
            tileSize *= 2
        }

        mutating func finalize(buckets: Int) -> (peaks: [Float], rms: [Float]) {
            if curCount > 0 {
                tilePeaks.append(curPeak)
                tileSumSq.append(curSumSq)
                tileCounts.append(curCount)
                curCount = 0
            }
            let tCount = tilePeaks.count
            guard tCount > 0 else {
                return ([Float](repeating: 0, count: buckets), [Float](repeating: 0, count: buckets))
            }
            var outPeaks = [Float](repeating: 0, count: buckets)
            var outRMS = [Float](repeating: 0, count: buckets)
            var bSq = [Double](repeating: 0, count: buckets)
            var bN = [Int](repeating: 0, count: buckets)

            if tCount >= buckets {
                for t in 0..<tCount {
                    let b = min(buckets - 1, (t * buckets) / tCount)
                    if tilePeaks[t] > outPeaks[b] { outPeaks[b] = tilePeaks[t] }
                    bSq[b] += tileSumSq[t]
                    bN[b] += tileCounts[t]
                }
                for b in 0..<buckets {
                    outPeaks[b] = min(1.0, max(0.0, outPeaks[b]))
                    if bN[b] > 0 {
                        outRMS[b] = min(1.0, Float(sqrt(max(0.0, bSq[b] / Double(bN[b])))))
                    }
                }
            } else {
                for b in 0..<buckets {
                    let t = min(tCount - 1, (b * tCount) / buckets)
                    outPeaks[b] = min(1.0, max(0.0, tilePeaks[t]))
                    if tileCounts[t] > 0 {
                        outRMS[b] = min(1.0, Float(sqrt(max(0.0, tileSumSq[t] / Double(tileCounts[t])))))
                    }
                }
            }
            return (outPeaks, outRMS)
        }
    }

    // MARK: - Overlap-Save FFT Normalized Matched Filter

    private final class StreamingChirpDetector {
        let sampleRate: Double
        let templateLength: Int
        private let log2n: Int
        private let fftN: Int
        private let step: Int
        private let setup: FFTSetup
        private let tmplSum: Double
        private let tmplVar: Double
        private let hReal: [Float]
        private let hImag: [Float]
        private let binSamples: Int

        private var xPad: [Float]
        private var xReal: [Float]
        private var xImag: [Float]
        private var cReal: [Float]
        private var cImag: [Float]
        private var corrOut: [Float]
        private var prefixSum: [Double]
        private var prefixSq: [Double]

        private var pending: [Float] = []
        private var pendingStart: Int64 = 0
        private var binBest: [Int64: (sample: Int64, score: Double)] = [:]

        init?(sampleRate: Double) {
            guard sampleRate.isFinite, sampleRate >= 4000 else { return nil }
            let f0 = 1000.0
            let fullF1 = 6000.0
            let fullDur = 0.35
            let nyqSafe = sampleRate * 0.45
            guard nyqSafe > f0 + 250.0 else { return nil }

            let f1 = min(fullF1, nyqSafe)
            let dur = fullDur * (f1 - f0) / (fullF1 - f0)
            let tmpl = PCMConverter.makeChirpSamples(
                sampleRate: sampleRate,
                duration: dur,
                f0: f0,
                f1: f1,
                fadeS: min(0.01, dur * 0.1),
                amplitude: 1.0
            )
            let m = tmpl.count
            guard m >= 64 else { return nil }

            var tSum = 0.0
            var tSq = 0.0
            for v in tmpl {
                let d = Double(v)
                tSum += d
                tSq += d * d
            }
            let tVar = tSq - (tSum * tSum) / Double(m)
            guard tVar > 1e-9 else { return nil }

            let log2n = RealFFT.nextLog2(atLeast: max(65_536, m * 2))
            let fftN = 1 << log2n
            let halfN = fftN >> 1
            guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else {
                return nil
            }

            var hPad = [Float](repeating: 0, count: fftN)
            for i in 0..<m { hPad[i] = tmpl[i] }
            var hr = [Float](repeating: 0, count: halfN)
            var hi = [Float](repeating: 0, count: halfN)
            RealFFT.forward(setup: setup, log2n: log2n, input: hPad, real: &hr, imag: &hi)

            self.sampleRate = sampleRate
            self.templateLength = m
            self.log2n = log2n
            self.fftN = fftN
            self.step = fftN - m + 1
            self.setup = setup
            self.tmplSum = tSum
            self.tmplVar = tVar
            self.hReal = hr
            self.hImag = hi
            self.binSamples = max(1, Int((sampleRate * 0.001).rounded()))

            self.xPad = [Float](repeating: 0, count: fftN)
            self.xReal = [Float](repeating: 0, count: halfN)
            self.xImag = [Float](repeating: 0, count: halfN)
            self.cReal = [Float](repeating: 0, count: halfN)
            self.cImag = [Float](repeating: 0, count: halfN)
            self.corrOut = [Float](repeating: 0, count: fftN)
            self.prefixSum = [Double](repeating: 0, count: fftN + 1)
            self.prefixSq = [Double](repeating: 0, count: fftN + 1)
            self.pending.reserveCapacity(fftN)
        }

        deinit {
            vDSP_destroy_fftsetup(setup)
        }

        func feed(_ samples: [Float]) {
            guard !samples.isEmpty else { return }
            var offset = 0
            while offset < samples.count {
                let space = fftN - pending.count
                let take = min(space, samples.count - offset)
                pending.append(contentsOf: samples[offset..<(offset + take)])
                offset += take
                if pending.count == fftN {
                    processPending(count: fftN)
                    pending.removeFirst(step)
                    pendingStart += Int64(step)
                }
            }
        }

        func advanceGap(samples gapSamples: Int64) {
            guard gapSamples > 0 else { return }
            if gapSamples <= Int64(templateLength) {
                feed([Float](repeating: 0, count: Int(gapSamples)))
                return
            }
            if pending.count >= templateLength {
                processPending(count: pending.count)
            }
            pendingStart += Int64(pending.count) + gapSamples
            pending.removeAll(keepingCapacity: true)
        }

        func finish() -> [Double] {
            Self.finishMerged([self])
        }

        static func finishMerged(_ detectors: [StreamingChirpDetector]) -> [Double] {
            var all: [(time: Double, score: Double)] = []
            for det in detectors {
                if det.pending.count >= det.templateLength {
                    det.processPending(count: det.pending.count)
                }
                det.pending.removeAll(keepingCapacity: false)
                for cand in det.binBest.values {
                    all.append((Double(cand.sample) / det.sampleRate, cand.score))
                }
            }
            guard !all.isEmpty else { return [] }
            // Greedy peak-first non-maximum suppression with 0.3 s refractory.
            all.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.time < $1.time
            }
            let refractory = WaveformAnalyzer.chirpRefractorySeconds
            var accepted: [Double] = []
            for cand in all {
                if accepted.allSatisfy({ abs($0 - cand.time) >= refractory }) {
                    accepted.append(cand.time)
                }
            }
            accepted.sort()
            return accepted
        }

        private func processPending(count blockLen: Int) {
            let m = templateLength
            let valid = blockLen - m + 1
            guard valid > 0 else { return }

            prefixSum[0] = 0
            prefixSq[0] = 0
            var runSum = 0.0
            var runSq = 0.0
            for i in 0..<blockLen {
                let raw = pending[i]
                let v = raw.isFinite ? raw : 0
                xPad[i] = v
                let d = Double(v)
                runSum += d
                runSq += d * d
                prefixSum[i + 1] = runSum
                prefixSq[i + 1] = runSq
            }
            if blockLen < fftN {
                for i in blockLen..<fftN { xPad[i] = 0 }
            }

            RealFFT.forward(setup: setup, log2n: log2n, input: xPad, real: &xReal, imag: &xImag)
            RealFFT.multiplyAndInverse(
                setup: setup,
                log2n: log2n,
                aReal: hReal,
                aImag: hImag,
                bReal: xReal,
                bImag: xImag,
                conjugateA: true,
                cReal: &cReal,
                cImag: &cImag,
                output: &corrOut
            )

            let invM = 1.0 / Double(m)
            let minVar = Double(m) * WaveformAnalyzer.chirpMinRMS * WaveformAnalyzer.chirpMinRMS
            let thresh = WaveformAnalyzer.chirpThreshold
            let bin64 = Int64(binSamples)

            for k in 0..<valid {
                let sx = prefixSum[k + m] - prefixSum[k]
                let sxx = prefixSq[k + m] - prefixSq[k]
                let varX = sxx - sx * sx * invM
                guard varX >= minVar else { continue }
                let cov = Double(corrOut[k]) - (sx * invM) * tmplSum
                let score = abs(cov) / sqrt(varX * tmplVar)
                if score >= thresh {
                    let globalIdx = pendingStart + Int64(k)
                    let bin = globalIdx / bin64
                    if let prev = binBest[bin] {
                        if score > prev.score {
                            binBest[bin] = (globalIdx, score)
                        }
                    } else {
                        binBest[bin] = (globalIdx, score)
                    }
                }
            }
        }
    }
}

// MARK: - Audio Tools Engine (Route Control, Standalone AVAudioEngine, Wild Track, IR)

/// Manages `AVAudioSession` route inspection/control and the standalone unprocessed `AVAudioEngine`
/// (`.measurement` mode) for `SessionOwner.audioOnly`, including live Wild Track and
/// Clap/Sweep Impulse Response capture.
final class AudioToolsEngine: @unchecked Sendable {
    enum AudioToolsError: Swift.Error, LocalizedError {
        case noInputAvailable
        case tapInstallFailed(String)
        case alreadyRecording(String)

        var errorDescription: String? {
            switch self {
            case .noInputAvailable: "No audio input is currently available."
            case .tapInstallFailed(let msg): "Could not attach microphone tap: \(msg)"
            case .alreadyRecording(let what): "\(what) is already in progress."
            }
        }
    }

    let meterHub: MeterHub
    let meterEngine: AudioMeterEngine

    private let workQueue = DispatchQueue(label: "anomaly.witness.audiotools", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()
    private let pcmConverter = PCMConverter()

    // Protected by `stateLock`.
    private var _supportsFOA: Bool
    private var _supportsStereo: Bool
    private var _isRunning: Bool = false
    private var _activeSampleRate: Double = 48_000
    private var _activeChannels: Int = 1
    private var _orientation: UIInterfaceOrientation = .portrait
    private var _irSnap = IRSnapshot()
    private var _isRecordingWild: Bool = false
    private var _wildElapsed: Double = 0
    private var _wildGeneration: UInt64 = 0
    private var _observerTokens: [NSObjectProtocol] = []
    private var _engineObserverToken: NSObjectProtocol?
    private var _micModeObserver: MicModeObserver?

    private var _onRouteChange: (@Sendable (AudioRouteInfo) -> Void)?
    private var _onMeter: (@Sendable (AudioMeterSnapshot) -> Void)?
    private var _onWildTrack: (@Sendable (Bool, Double, WildTrackInfo?) -> Void)?
    private var _onIR: (@Sendable (IRSnapshot) -> Void)?
    private var _onError: (@Sendable (String) -> Void)?
    private var _onEngineStopped: (@Sendable (String) -> Void)?

    // Accessed on `workQueue`.
    private var engine: AVAudioEngine?
    private var engineGeneration: UInt64 = 0
    private var wantsEngineRunning: Bool = false
    private var wasInterruptedWhileOpen: Bool = false
    private var tapInstalled: Bool = false
    private var lastOpenBluetooth: Bool = false
    private var lastMeterEmitHost: Double = 0
    private var lastWildEmitHost: Double = 0
    private var lastIREmitHost: Double = 0

    private var wildRun: WildTrackRun?
    private var irRun: IRRun?
    private var irGeneration: UInt64 = 0

    private final class MicModeObserver: NSObject, @unchecked Sendable {
        private static let keyPath = "activeMicrophoneMode"
        private let onChange: @Sendable () -> Void
        private let lock = NSLock()
        private var registered = false

        init(onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
            super.init()
            let ok = softLeaf("audio.observeMicMode", onError: { AppLogger.warn("audio", $0) }) {
                (AVCaptureDevice.self as AnyObject).addObserver(
                    self,
                    forKeyPath: Self.keyPath,
                    options: [.new],
                    context: nil
                )
            }
            lock.withLock { registered = ok }
        }

        func invalidate() {
            let shouldRemove = lock.withLock { () -> Bool in
                guard registered else { return false }
                registered = false
                return true
            }
            guard shouldRemove else { return }
            _ = softLeaf("audio.unobserveMicMode") {
                (AVCaptureDevice.self as AnyObject).removeObserver(self, forKeyPath: Self.keyPath)
            }
        }

        deinit {
            invalidate()
        }

        override func observeValue(
            forKeyPath keyPath: String?,
            of object: Any?,
            change: [NSKeyValueChangeKey: Any]?,
            context: UnsafeMutableRawPointer?
        ) {
            guard keyPath == Self.keyPath else { return }
            onChange()
        }
    }

    private final class WildTrackRun {
        let audioDir: URL
        let filename: String
        let wavURL: URL
        let tag: String
        let note: String
        let writer: StreamingWAVWriter
        let meter: AudioMeterEngine
        let sampleRate: Double
        var startTHost: Double?
        var frames: Int64 = 0

        init(audioDir: URL, filename: String, wavURL: URL, tag: String, note: String, writer: StreamingWAVWriter, meter: AudioMeterEngine, sampleRate: Double) {
            self.audioDir = audioDir
            self.filename = filename
            self.wavURL = wavURL
            self.tag = tag
            self.note = note
            self.writer = writer
            self.meter = meter
            self.sampleRate = sampleRate
        }
    }

    private final class IRRun {
        let generation: UInt64
        let method: IRSnapshot.Method
        let audioDir: URL
        let sampleRate: Double
        let triggerLinear: Float
        let tailSeconds: Double
        let preRollCapacity: Int
        let armGraceSamples: Int
        var armedSamplesSeen: Int = 0
        var phase: IRSnapshot.Phase
        var preRoll: [Float]
        var preRollPos: Int = 0
        var preRollCount: Int = 0
        var captured: [Float] = []
        var targetCapturedSamples: Int
        var impulseTHost: Double?
        var sweepInverse: [Float] = []
        var sweepPlayer: AVAudioPlayer?
        var sweepStarted: Bool = false
        var sweepLeadSamples: Int = 0
        var sweepStartTHost: Double?
        var timeoutTimer: DispatchSourceTimer?

        init(
            generation: UInt64,
            method: IRSnapshot.Method,
            audioDir: URL,
            sampleRate: Double,
            triggerLinear: Float,
            tailSeconds: Double
        ) {
            self.generation = generation
            self.method = method
            self.audioDir = audioDir
            self.sampleRate = sampleRate
            self.triggerLinear = triggerLinear
            self.tailSeconds = tailSeconds
            let preCap = max(1, Int((sampleRate * 0.10).rounded()))
            self.preRollCapacity = preCap
            self.preRoll = [Float](repeating: 0, count: preCap)
            self.armGraceSamples = Int((sampleRate * 0.15).rounded())
            self.phase = (method == .clap) ? .armed : .capturing
            self.targetCapturedSamples = preCap + Int((sampleRate * tailSeconds).rounded())
        }

        func pushPreRoll(_ sample: Float) {
            preRoll[preRollPos] = sample
            preRollPos = (preRollPos + 1) % preRollCapacity
            if preRollCount < preRollCapacity { preRollCount += 1 }
        }

        func drainPreRoll() -> [Float] {
            guard preRollCount > 0 else { return [] }
            var out = [Float](repeating: 0, count: preRollCount)
            let start = (preRollPos - preRollCount + preRollCapacity) % preRollCapacity
            for i in 0..<preRollCount {
                out[i] = preRoll[(start + i) % preRollCapacity]
            }
            return out
        }
    }

    init(
        meterHub: MeterHub = MeterHub(),
        supportsFOA: Bool = false,
        supportsStereo: Bool = true
    ) {
        self.meterHub = meterHub
        self.meterEngine = AudioMeterEngine(sampleRate: 48_000)
        self._supportsFOA = supportsFOA
        self._supportsStereo = supportsStereo
        workQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stopObservingRoute()
        closeSync()
    }

    // MARK: - Callbacks & State

    var onRouteChange: (@Sendable (AudioRouteInfo) -> Void)? {
        get { stateLock.withLock { _onRouteChange } }
        set { stateLock.withLock { _onRouteChange = newValue } }
    }
    var onMeter: (@Sendable (AudioMeterSnapshot) -> Void)? {
        get { stateLock.withLock { _onMeter } }
        set { stateLock.withLock { _onMeter = newValue } }
    }
    var onWildTrack: (@Sendable (Bool, Double, WildTrackInfo?) -> Void)? {
        get { stateLock.withLock { _onWildTrack } }
        set { stateLock.withLock { _onWildTrack = newValue } }
    }
    var onIR: (@Sendable (IRSnapshot) -> Void)? {
        get { stateLock.withLock { _onIR } }
        set { stateLock.withLock { _onIR = newValue } }
    }
    var onError: (@Sendable (String) -> Void)? {
        get { stateLock.withLock { _onError } }
        set { stateLock.withLock { _onError = newValue } }
    }
    /// Fired when the standalone `AVAudioEngine` fails to restart after a config change,
    /// interruption, or media-services reset while still owned.
    var onEngineStopped: (@Sendable (String) -> Void)? {
        get { stateLock.withLock { _onEngineStopped } }
        set { stateLock.withLock { _onEngineStopped = newValue } }
    }

    var isRunning: Bool { stateLock.withLock { _isRunning } }
    var irSnapshot: IRSnapshot { stateLock.withLock { _irSnap } }
    var isRecordingWildTrack: Bool { stateLock.withLock { _isRecordingWild } }
    var wildTrackElapsed: Double { stateLock.withLock { _wildElapsed } }

    func updateCapabilities(supportsFOA: Bool, supportsStereo: Bool) {
        stateLock.withLock {
            _supportsFOA = supportsFOA
            _supportsStereo = supportsStereo
        }
    }

    // MARK: - Static Audio Session & Route Helpers

    /// Configures the shared `AVAudioSession` for capture or unprocessed `.measurement`.
    static func configureAudioSession(
        bluetooth: Bool,
        measurement: Bool = false,
        preferSpeaker: Bool = false,
        activate: Bool = true
    ) {
        let t0 = ClockSync.hostTimeNow()
        let session = AVAudioSession.sharedInstance()
        let prevCategory = session.category
        let prevMode = session.mode
        let prevOptions = session.categoryOptions
        let leavingSpatial = (prevMode.rawValue == "AVAudioSessionModeSpatialCapture")

        var options: AVAudioSession.CategoryOptions = []
        if preferSpeaker || !measurement {
            options.insert(.defaultToSpeaker)
        }
        if bluetooth {
            options.insert(.allowBluetoothHFP)
            // iOS 26 full-bandwidth Bluetooth recording (requires `.default` mode per AVAudioSessionTypes.h).
            if !measurement {
                options.insert(.bluetoothHighQualityRecording)
            }
        }

        let mode: AVAudioSession.Mode
        if measurement {
            mode = .measurement
        } else if bluetooth {
            mode = .default
        } else {
            mode = .videoRecording
        }

        let needsCategory = prevCategory != .playAndRecord || prevMode != mode || prevOptions != options
        if needsCategory {
            func applyCategory(_ opts: AVAudioSession.CategoryOptions) throws {
                try session.setCategory(.playAndRecord, mode: mode, options: opts)
            }
            do {
                try applyCategory(options)
            } catch {
                if options.contains(.bluetoothHighQualityRecording) {
                    var fallback = options
                    fallback.remove(.bluetoothHighQualityRecording)
                    do {
                        try applyCategory(fallback)
                    } catch {
                        AppLogger.warn("audio", "setCategory fallback failed: \(error.localizedDescription)")
                    }
                } else if leavingSpatial {
                    // Deactivate briefly if audiomxd refuses to leave FOA SpatialCapture while active.
                    try? session.setActive(false)
                    do {
                        try applyCategory(options)
                    } catch {
                        AppLogger.warn("audio", "setCategory(\(mode.rawValue)) after SpatialCapture failed: \(error.localizedDescription)")
                    }
                } else {
                    AppLogger.warn("audio", "setCategory(\(mode.rawValue)) failed: \(error.localizedDescription)")
                }
            }
            if leavingSpatial, session.mode != mode {
                try? session.setActive(false)
                try? session.setCategory(.playAndRecord, mode: mode, options: options)
            }
        }

        if activate {
            if abs(session.preferredSampleRate - 48_000) > 1 {
                try? session.setPreferredSampleRate(48_000)
            }
            try? session.setPreferredIOBufferDuration(0.01)
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)

            do {
                try session.setActive(true)
            } catch {
                AppLogger.warn("audio", "setActive(true) failed: \(error.localizedDescription)")
            }

            if preferSpeaker {
                let outputs = session.currentRoute.outputs
                if outputs.isEmpty || outputs.allSatisfy({ $0.portType == .builtInReceiver }) {
                    try? session.overrideOutputAudioPort(.speaker)
                }
            }
        }

        let ms = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
        if prevMode != session.mode || ms > 100 {
            AppLogger.debug("audio", "configureAudioSession \(prevMode.rawValue) -> \(session.mode.rawValue) (activate=\(activate)) in \(ms) ms")
        }
    }

    /// Inspects the active `AVAudioSession` input route, data sources, polar patterns, gain, latency, and system mic mode.
    static func currentRouteInfo(
        supportsFOA: Bool = false,
        supportsStereo: Bool = true
    ) -> AudioRouteInfo {
        let session = AVAudioSession.sharedInstance()
        let input = session.currentRoute.inputs.first
            ?? session.preferredInput
            ?? session.availableInputs?.first
        let isExternal = input.map { $0.portType != .builtInMic } ?? false
        let sources = input?.dataSources ?? session.inputDataSources ?? []
        let selected = input?.selectedDataSource ?? session.inputDataSource
        let supportedPolars = (selected?.supportedPolarPatterns ?? []).compactMap(Self.polar(from:))
        let selectedPolar = selected?.selectedPolarPattern.flatMap(Self.polar(from:))
            ?? selected?.preferredPolarPattern.flatMap(Self.polar(from:))
            ?? supportedPolars.first
            ?? .omnidirectional
        let micMode = activeMicModeName()

        var notes: [String] = []
        if let btExt = input?.bluetoothMicrophoneExtension {
            if btExt.highQualityRecording.isEnabled {
                notes.append("Bluetooth HQ recording active")
            } else if btExt.highQualityRecording.isSupported {
                notes.append("Bluetooth HQ supported")
            }
        }
        if micMode == "voiceIsolation" {
            notes.append("Voice Isolation is on — switch to Standard for unprocessed audio")
        } else if micMode == "wideSpectrum" {
            notes.append("Wide Spectrum is on")
        }
        if isExternal, let input {
            notes.append("External (\(input.portType.rawValue))")
        } else if supportsFOA {
            notes.append("FOA capable")
        }

        let sr = session.sampleRate > 0 ? session.sampleRate : 48_000
        return AudioRouteInfo(
            inputName: input?.portName ?? "No Microphone",
            portType: input?.portType.rawValue ?? "None",
            isExternal: isExternal,
            availableDataSources: sources.map(\.dataSourceName),
            selectedDataSource: selected?.dataSourceName ?? "",
            supportedPolarPatterns: supportedPolars,
            selectedPolarPattern: selectedPolar,
            maxChannels: max(1, session.maximumInputNumberOfChannels),
            activeChannels: max(1, session.inputNumberOfChannels),
            sampleRate: sr,
            isInputGainSettable: session.isInputGainSettable,
            inputGain: session.inputGain,
            inputLatencyMs: max(0.0, session.inputLatency * 1000.0),
            outputLatencyMs: max(0.0, session.outputLatency * 1000.0),
            activeMicMode: micMode,
            supportsFOA: supportsFOA && !isExternal,
            supportsStereo: supportsStereo,
            hardwareNote: notes.joined(separator: " · ")
        )
    }

    /// Human-readable description of the active route (matches v1 `take/info.json` `microphone` field).
    static func listeningDescription() -> String {
        let session = AVAudioSession.sharedInstance()
        let input = session.currentRoute.inputs.first
        let source = input?.selectedDataSource
        let outputName = session.currentRoute.outputs.first?.portName ?? "nothing"
        let mode = activeMicModeName()
        var parts: [String?] = [
            input?.portName,
            source?.dataSourceName,
            source?.selectedPolarPattern?.rawValue,
            "\(session.inputNumberOfChannels) channels",
            session.mode.rawValue,
            mode == "standard" ? nil : "micMode=\(mode)",
            "played by \(outputName)",
        ]
        if input?.bluetoothMicrophoneExtension?.highQualityRecording.isEnabled == true {
            parts.append("BT-HQ")
        }
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    static func activeMicModeName() -> String {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .standard: return "standard"
        case .wideSpectrum: return "wideSpectrum"
        case .voiceIsolation: return "voiceIsolation"
        @unknown default: return "standard"
        }
    }

    static func showSystemMicModePicker() {
        let present: () -> Void = {
            _ = softLeaf("audio.showMicModes", onError: { AppLogger.warn("audio", $0) }) {
                AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            }
        }
        if Thread.isMainThread {
            present()
        } else {
            DispatchQueue.main.async(execute: present)
        }
    }

    /// Selects a data source (e.g. `"Front"`, `"Back"`, `"Bottom"`) by name or `AVAudioSession.Orientation`.
    @discardableResult
    static func setDataSource(
        _ name: String,
        polar: Setup.Sound.Polar? = nil,
        orientation: AVAudioSession.StereoOrientation? = nil
    ) -> Bool {
        let session = AVAudioSession.sharedInstance()
        guard let port = preferredConfigurableInputPort(session: session),
              let sources = port.dataSources, !sources.isEmpty else {
            return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let desiredOrientation = avOrientation(matching: trimmed)
        guard let target = sources.first(where: { $0.dataSourceName.lowercased() == trimmed })
            ?? desiredOrientation.flatMap({ ori in sources.first(where: { $0.orientation == ori }) })
            ?? sources.first(where: { $0.dataSourceName.lowercased().contains(trimmed) }) else {
            return false
        }

        do {
            if let polar {
                let avPolar = avPolarPattern(from: polar)
                if target.supportedPolarPatterns?.contains(avPolar) == true {
                    try target.setPreferredPolarPattern(avPolar)
                }
            }
            try port.setPreferredDataSource(target)
            try session.setPreferredInput(port)
            let effectivePolar = polar.map(avPolarPattern(from:)) ?? target.preferredPolarPattern ?? target.selectedPolarPattern
            if effectivePolar == .stereo {
                try session.setPreferredInputOrientation(orientation ?? .portrait)
            }
            return true
        } catch {
            AppLogger.warn("audio", "setDataSource(\(name)) failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    static func setDataSource(
        for side: Setup.Sound.Side,
        polar: Setup.Sound.Polar,
        orientation: AVAudioSession.StereoOrientation = .portrait
    ) -> Bool {
        switch side {
        case .me: return setDataSource("Front", polar: polar, orientation: orientation)
        case .room: return setDataSource("Back", polar: polar, orientation: orientation)
        case .bottom: return setDataSource("Bottom", polar: polar, orientation: orientation)
        case .around:
            let p: Setup.Sound.Polar = (polar == .stereo) ? .stereo : .omnidirectional
            return setDataSource("Back", polar: p, orientation: orientation)
                || setDataSource("Bottom", polar: .omnidirectional, orientation: orientation)
        }
    }

    @discardableResult
    static func setPolarPattern(
        _ polar: Setup.Sound.Polar,
        orientation: AVAudioSession.StereoOrientation = .portrait
    ) -> Bool {
        let session = AVAudioSession.sharedInstance()
        guard let port = preferredConfigurableInputPort(session: session),
              let source = port.selectedDataSource ?? port.preferredDataSource ?? port.dataSources?.first else {
            return false
        }
        let avPolar = avPolarPattern(from: polar)
        guard source.supportedPolarPatterns?.contains(avPolar) == true else {
            AppLogger.warn("audio", "polar pattern \(polar.rawValue) unsupported on \(source.dataSourceName)")
            return false
        }
        do {
            try source.setPreferredPolarPattern(avPolar)
            try port.setPreferredDataSource(source)
            try session.setPreferredInput(port)
            if avPolar == .stereo {
                try session.setPreferredInputOrientation(orientation)
            }
            return true
        } catch {
            AppLogger.warn("audio", "setPolarPattern(\(polar.rawValue)) failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    static func setPreferredInputOrientation(_ orientation: AVAudioSession.StereoOrientation) -> Bool {
        do {
            try AVAudioSession.sharedInstance().setPreferredInputOrientation(orientation)
            return true
        } catch {
            AppLogger.warn("audio", "setPreferredInputOrientation failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    static func setInputGain(_ gain: Float) -> Bool {
        let session = AVAudioSession.sharedInstance()
        guard session.isInputGainSettable, gain.isFinite else { return false }
        let clamped = max(0.0, min(1.0, gain))
        do {
            try session.setInputGain(clamped)
            return true
        } catch {
            AppLogger.warn("audio", "setInputGain(\(clamped)) failed: \(error.localizedDescription)")
            return false
        }
    }

    static func stereoOrientation(for orientation: UIInterfaceOrientation) -> AVAudioSession.StereoOrientation {
        switch orientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
    }

    static func avPolarPattern(from polar: Setup.Sound.Polar) -> AVAudioSession.PolarPattern {
        switch polar {
        case .omnidirectional: return .omnidirectional
        case .cardioid: return .cardioid
        case .subcardioid: return .subcardioid
        case .stereo: return .stereo
        }
    }

    static func polar(from av: AVAudioSession.PolarPattern) -> Setup.Sound.Polar? {
        switch av {
        case .omnidirectional: return .omnidirectional
        case .cardioid: return .cardioid
        case .subcardioid: return .subcardioid
        case .stereo: return .stereo
        default: return nil
        }
    }

    static func slugify(_ text: String) -> String {
        let lowered = text.lowercased()
        var out = ""
        var prevUnderscore = true
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            let isASCIIAlphaNum = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
            if isASCIIAlphaNum {
                out.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !prevUnderscore {
                out.append("_")
                prevUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        if out.count > 32 { out = String(out.prefix(32)) }
        while out.hasSuffix("_") { out.removeLast() }
        return out.isEmpty ? "take" : out
    }

    static func loadWildTracks(in audioDirectory: URL) -> [WildTrackInfo] {
        let url = audioDirectory.appending(path: "wild_tracks.json")
        return SafeJSON.readDecodable([WildTrackInfo].self, from: url) ?? []
    }

    static func loadIRSnapshots(in audioDirectory: URL) -> [IRSnapshot] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: audioDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return items
            .filter { $0.lastPathComponent.hasPrefix("ir_clap_") && $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { SafeJSON.readDecodable(IRSnapshot.self, from: $0) }
    }

    private static func preferredConfigurableInputPort(session: AVAudioSession) -> AVAudioSessionPortDescription? {
        let available = session.availableInputs ?? []
        if let active = session.currentRoute.inputs.first {
            let match = available.first(where: { $0.uid == active.uid }) ?? active
            if !(match.dataSources ?? []).isEmpty {
                return match
            }
            if active.portType != .builtInMic {
                // External mics (USB-C, TRRS, Bluetooth) without data sources must not
                // fall back to .builtInMic and hijack the active input route.
                return nil
            }
        }
        if let builtIn = available.first(where: { $0.portType == .builtInMic }) {
            return builtIn
        }
        return available.first ?? session.currentRoute.inputs.first
    }

    private static func avOrientation(matching lowered: String) -> AVAudioSession.Orientation? {
        switch lowered {
        case "front", "me": return .front
        case "back", "rear", "room": return .back
        case "bottom": return .bottom
        case "top": return .top
        case "left": return .left
        case "right": return .right
        default: return nil
        }
    }

    // MARK: - Route Observation

    func startObservingRoute() {
        let already = stateLock.withLock { !_observerTokens.isEmpty }
        guard !already else { return }
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let routeToken = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.refreshRouteAsync()
        }
        let inputsToken = nc.addObserver(
            forName: AVAudioSession.availableInputsChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.refreshRouteAsync()
        }
        let interruptionToken = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            let rawOpts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOpts)
            self?.workQueue.async { [weak self] in
                self?.handleInterruptionOnQueue(type: type, options: options)
            }
        }
        let resetToken = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                self?.handleMediaServicesResetOnQueue()
            }
        }
        let activeToken = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.emitRouteChange()
        }
        let micObs = MicModeObserver { [weak self] in
            self?.emitRouteChange()
        }
        let created = [routeToken, inputsToken, interruptionToken, resetToken, activeToken]

        let (duplicates, dupMicObs) = stateLock.withLock { () -> ([NSObjectProtocol], MicModeObserver?) in
            if _observerTokens.isEmpty {
                _observerTokens = created
                let oldMic = _micModeObserver
                _micModeObserver = micObs
                return ([], oldMic)
            }
            return (created, micObs)
        }
        for dup in duplicates {
            nc.removeObserver(dup)
        }
        dupMicObs?.invalidate()
    }

    func stopObservingRoute() {
        let (tokens, engineToken, micObs) = stateLock.withLock {
            () -> ([NSObjectProtocol], NSObjectProtocol?, MicModeObserver?) in
            let t = _observerTokens
            let e = _engineObserverToken
            let m = _micModeObserver
            _observerTokens.removeAll()
            _engineObserverToken = nil
            _micModeObserver = nil
            return (t, e, m)
        }
        let nc = NotificationCenter.default
        for token in tokens {
            nc.removeObserver(token)
        }
        if let engineToken {
            nc.removeObserver(engineToken)
        }
        micObs?.invalidate()
    }

    @discardableResult
    func refreshRoute() -> AudioRouteInfo {
        let (foa, stereo) = stateLock.withLock { (_supportsFOA, _supportsStereo) }
        let info = Self.currentRouteInfo(supportsFOA: foa, supportsStereo: stereo)
        onRouteChange?(info)
        return info
    }

    @discardableResult
    func setDataSource(_ name: String) -> Bool {
        let ori = Self.stereoOrientation(for: stateLock.withLock { _orientation })
        let ok = Self.setDataSource(name, orientation: ori)
        emitRouteChange()
        return ok
    }

    @discardableResult
    func setPolarPattern(_ polar: Setup.Sound.Polar) -> Bool {
        let ori = Self.stereoOrientation(for: stateLock.withLock { _orientation })
        let ok = Self.setPolarPattern(polar, orientation: ori)
        emitRouteChange()
        return ok
    }

    @discardableResult
    func setInputGain(_ gain: Float) -> Bool {
        let ok = Self.setInputGain(gain)
        emitRouteChange()
        return ok
    }

    private let pendingGainBox = OSAllocatedUnfairLock<(value: Float?, scheduled: Bool)>(initialState: (nil, false))

    /// Non-blocking route refresh for `@MainActor` callers; publishes once via `onRouteChange`.
    func refreshRouteAsync() {
        workQueue.async { [weak self] in
            self?.emitRouteChange()
        }
    }

    /// Non-blocking data-source selection for `@MainActor` callers; publishes once via `onRouteChange`.
    func setDataSourceAsync(_ name: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            _ = self.setDataSource(name)
        }
    }

    /// Non-blocking polar-pattern selection for `@MainActor` callers; publishes once via `onRouteChange`.
    func setPolarPatternAsync(_ polar: Setup.Sound.Polar, completion: (@Sendable (Bool) -> Void)? = nil) {
        workQueue.async { [weak self] in
            guard let self else { completion?(false); return }
            let ok = self.setPolarPattern(polar)
            completion?(ok)
        }
    }

    /// Coalesced non-blocking input-gain setter for slider drags on `@MainActor`.
    func setInputGainAsync(_ gain: Float) {
        let shouldSchedule = pendingGainBox.withLock { s -> Bool in
            s.value = gain
            guard !s.scheduled else { return false }
            s.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        workQueue.async { [weak self] in
            guard let self else { return }
            while let next = self.pendingGainBox.withLock({ s -> Float? in
                if let v = s.value {
                    s.value = nil
                    return v
                }
                s.scheduled = false
                return nil
            }) {
                _ = Self.setInputGain(next)
            }
            self.emitRouteChange()
        }
    }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let running = stateLock.withLock { () -> Bool in
            _orientation = orientation
            return _isRunning
        }
        guard running else { return }
        workQueue.async {
            let session = AVAudioSession.sharedInstance()
            if session.currentRoute.inputs.first?.selectedDataSource?.selectedPolarPattern == .stereo {
                _ = Self.setPreferredInputOrientation(Self.stereoOrientation(for: orientation))
            }
        }
    }

    func resetClipHold() {
        meterEngine.resetClipHold()
        guard stateLock.withLock({ _isRunning }) else { return }
        let snap = meterEngine.snapshot()
        meterHub.pushAudio(snap)
        onMeter?(snap)
    }

    func showSystemMicModePicker() {
        Self.showSystemMicModePicker()
    }

    private func emitRouteChange() {
        let (foa, stereo, cb) = stateLock.withLock { (_supportsFOA, _supportsStereo, _onRouteChange) }
        guard let cb else { return }
        cb(Self.currentRouteInfo(supportsFOA: foa, supportsStereo: stereo))
    }

    // MARK: - Standalone AVAudioEngine Lifecycle (SessionOwner.audioOnly)

    /// Starts the standalone unprocessed `.measurement` `AVAudioEngine` and pushes live meters to `meterHub`.
    /// Prefer `openAsync(...)` from Swift Concurrency contexts to avoid blocking a cooperative thread.
    func open(
        bluetooth: Bool = false,
        polar: Setup.Sound.Polar? = nil,
        dataSource: String? = nil,
        inputGain: Double = -1,
        orientation: UIInterfaceOrientation = .portrait
    ) throws {
        stateLock.withLock { _orientation = orientation }
        startObservingRoute()

        try syncOnWorkQueue {
            try self.openOnQueue(
                bluetooth: bluetooth,
                polar: polar,
                dataSource: dataSource,
                inputGain: inputGain,
                orientation: orientation
            )
        }
        emitRouteChange()
    }

    /// Async counterpart of `open(...)` that dispatches audio-session and `AVAudioEngine` startup
    /// onto `workQueue` without blocking the Swift Concurrency cooperative thread pool.
    @discardableResult
    func openAsync(
        bluetooth: Bool = false,
        polar: Setup.Sound.Polar? = nil,
        dataSource: String? = nil,
        inputGain: Double = -1,
        orientation: UIInterfaceOrientation = .portrait,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> AudioRouteInfo {
        if Task.isCancelled || isCancelled() { throw CancellationError() }
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("audio", "open enter (bt=\(bluetooth))")
        stateLock.withLock { _orientation = orientation }
        startObservingRoute()

        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        let shouldAbort: @Sendable () -> Bool = {
            taskCancelled.withLock { $0 } || isCancelled()
        }
        let route: AudioRouteInfo = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AudioRouteInfo, Error>) in
                workQueue.async { [self] in
                    if shouldAbort() {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try self.openOnQueue(
                            bluetooth: bluetooth,
                            polar: polar,
                            dataSource: dataSource,
                            inputGain: inputGain,
                            orientation: orientation,
                            isCancelled: shouldAbort
                        )
                        let info = self.refreshRoute()
                        let (sr, ch) = self.stateLock.withLock { (self._activeSampleRate, self._activeChannels) }
                        let ms = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
                        AppLogger.info("audio", "opened in \(ms) ms (sr=\(Int(sr)) ch=\(ch) mode=\(AVAudioSession.sharedInstance().mode.rawValue))")
                        cont.resume(returning: info)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
        return route
    }

    private func openOnQueue(
        bluetooth: Bool,
        polar: Setup.Sound.Polar?,
        dataSource: String?,
        inputGain: Double,
        orientation: UIInterfaceOrientation,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws {
        if isCancelled() { throw CancellationError() }
        lastOpenBluetooth = bluetooth
        wasInterruptedWhileOpen = false
        wantsEngineRunning = false
        stopEngineOnQueue()
        Self.configureAudioSession(bluetooth: bluetooth, measurement: true, preferSpeaker: true)
        if isCancelled() { throw CancellationError() }

        let stereoOri = Self.stereoOrientation(for: orientation)
        if let dataSource, !dataSource.isEmpty {
            _ = Self.setDataSource(dataSource, polar: polar, orientation: stereoOri)
        } else if let polar {
            _ = Self.setPolarPattern(polar, orientation: stereoOri)
        }
        if inputGain >= 0, inputGain <= 1 {
            _ = Self.setInputGain(Float(inputGain))
        }
        if isCancelled() { throw CancellationError() }

        try startEngineOnQueue()
        wantsEngineRunning = true
    }

    /// Stops any active capture (saving in-progress wild track, cancelling unfinished IR)
    /// and tears down the standalone `AVAudioEngine`.
    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("audio", "close enter")
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            workQueue.async { [self] in
                self.wantsEngineRunning = false
                self.wasInterruptedWhileOpen = false
                if let wt = self.wildRun {
                    _ = self.finalizeWildTrackOnQueue(wt, discard: false)
                } else {
                    self.invalidatePendingWildStartOnQueue()
                }
                self.cancelIRCaptureOnQueue()
                self.stopEngineOnQueue()
                AppLogger.info("audio", "closed in \(Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())) ms")
                cont.resume()
            }
        }
    }

    /// Synchronous teardown used by `deinit` and non-async callers.
    func closeSync() {
        syncOnWorkQueue {
            self.wantsEngineRunning = false
            self.wasInterruptedWhileOpen = false
            if let wt = self.wildRun {
                wt.writer.closeSync()
                self.wildRun = nil
            }
            self.stateLock.withLock {
                self._wildGeneration &+= 1
                self._isRecordingWild = false
                self._wildElapsed = 0
            }
            self.irGeneration &+= 1
            if let ir = self.irRun {
                ir.timeoutTimer?.cancel()
                ir.timeoutTimer = nil
                ir.sweepPlayer?.stop()
                self.irRun = nil
            }
            self.stopEngineOnQueue()
        }
    }

    /// Feeds externally supplied planar PCM (e.g. `SimulatorEngine` or unit tests) through the exact
    /// same metering, Wild Track, and IR capture pipeline.
    func ingestExternalPCM(planar: [[Float]], sampleRate: Double, tHost: Double) {
        guard !planar.isEmpty, !planar[0].isEmpty, sampleRate > 0, sampleRate.isFinite else { return }
        workQueue.async { [self] in
            self.handlePCMOnQueue(planar: planar, sampleRate: sampleRate, tHost: tHost)
        }
    }

    /// Ensures the standalone `AVAudioEngine` is running before starting a capture tool so
    /// Wild Track and IR never silently hang at 0 frames when `engine == nil`.
    private func ensureEngineRunningOnQueue() throws {
        if let eng = engine, eng.isRunning { return }
        if engine != nil {
            stopEngineOnQueue()
        }
        Self.configureAudioSession(bluetooth: lastOpenBluetooth, measurement: true, preferSpeaker: true)
        try startEngineOnQueue()
        wantsEngineRunning = true
        emitRouteChange()
    }

    private func startEngineOnQueue() throws {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.sampleRate.isFinite, format.channelCount > 0 else {
            throw AudioToolsError.noInputAvailable
        }

        let chCount = Int(format.channelCount)
        let sr = format.sampleRate
        configureMeter(channels: chCount, sampleRate: sr)

        engineGeneration &+= 1
        let gen = engineGeneration

        var tapError: String?
        let installed = softLeaf("audio.installTap", onError: { tapError = $0 }) {
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, when in
                self?.handleTapBuffer(buffer, when: when, generation: gen)
            }
        }
        guard installed else {
            throw AudioToolsError.tapInstallFailed(tapError ?? "invalid format")
        }
        tapInstalled = true

        eng.prepare()
        do {
            try eng.start()
        } catch {
            engineGeneration &+= 1
            softLeaf("audio.removeTap") { input.removeTap(onBus: 0) }
            tapInstalled = false
            throw error
        }

        self.engine = eng
        let cfgToken = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self, weak eng] _ in
            self?.workQueue.async { [weak self, weak eng] in
                self?.handleEngineConfigChangeOnQueue(for: eng)
            }
        }
        let prevToken = stateLock.withLock { () -> NSObjectProtocol? in
            let old = _engineObserverToken
            _engineObserverToken = cfgToken
            _isRunning = true
            _activeSampleRate = sr
            _activeChannels = chCount
            return old
        }
        if let prevToken {
            NotificationCenter.default.removeObserver(prevToken)
        }
    }

    private func stopEngineOnQueue() {
        engineGeneration &+= 1
        let prevToken = stateLock.withLock { () -> NSObjectProtocol? in
            let old = _engineObserverToken
            _engineObserverToken = nil
            _isRunning = false
            return old
        }
        if let prevToken {
            NotificationCenter.default.removeObserver(prevToken)
        }
        if let eng = engine {
            if tapInstalled {
                softLeaf("audio.removeTap") { eng.inputNode.removeTap(onBus: 0) }
                tapInstalled = false
            }
            eng.stop()
            engine = nil
        }
    }

    private func handleEngineConfigChangeOnQueue(for sourceEngine: AVAudioEngine?) {
        guard let sourceEngine, engine === sourceEngine else { return }
        guard wantsEngineRunning else { return }
        if AppForegroundGate.isBackgrounded {
            AppLogger.info("audio", "AVAudioEngine configuration changed while backgrounded; deferring restart")
            stopEngineOnQueue()
            onEngineStopped?("Audio paused in background")
            return
        }
        AppLogger.info("audio", "AVAudioEngine configuration changed; restarting tap")
        stopEngineOnQueue()
        do {
            try startEngineOnQueue()
            let (newSR, newCh) = stateLock.withLock { (_activeSampleRate, _activeChannels) }
            abortIncompatibleCapturesOnQueue(sampleRate: newSR, channels: newCh, routeChanged: true)
        } catch {
            let msg = "Microphone restart failed: \(error.localizedDescription)"
            AppLogger.warn("audio", msg)
            abortActiveCapturesOnQueue(reason: msg, notifyError: false)
            onError?(msg)
            onEngineStopped?(msg)
        }
        emitRouteChange()
    }

    private func handleInterruptionOnQueue(
        type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions
    ) {
        switch type {
        case .began:
            let hadCapture = wildRun != nil || irRun != nil
            guard engine != nil || wantsEngineRunning || hadCapture else { return }
            AppLogger.info("audio", "AVAudioSession interruption began")
            wasInterruptedWhileOpen = wantsEngineRunning
            abortActiveCapturesOnQueue(reason: "Audio interrupted", notifyError: hadCapture)
            stopEngineOnQueue()
            emitRouteChange()

        case .ended:
            guard wasInterruptedWhileOpen else { return }
            wasInterruptedWhileOpen = false
            guard wantsEngineRunning, engine == nil else { return }
            if options.contains(.shouldResume), !AppForegroundGate.isBackgrounded {
                AppLogger.info("audio", "AVAudioSession interruption ended; resuming engine")
                Self.configureAudioSession(bluetooth: lastOpenBluetooth, measurement: true, preferSpeaker: true)
                do {
                    try startEngineOnQueue()
                } catch {
                    let msg = "Microphone resume failed: \(error.localizedDescription)"
                    AppLogger.warn("audio", msg)
                    onError?(msg)
                    onEngineStopped?(msg)
                }
            } else {
                onEngineStopped?("Audio interruption ended without resume")
            }
            emitRouteChange()

        @unknown default:
            break
        }
    }

    private func handleMediaServicesResetOnQueue() {
        let hadCapture = wildRun != nil || irRun != nil
        guard engine != nil || wantsEngineRunning || hadCapture else { return }
        AppLogger.warn("audio", "AVAudioSession media services were reset")
        wasInterruptedWhileOpen = false
        abortActiveCapturesOnQueue(reason: "Audio system reset", notifyError: hadCapture)
        stopEngineOnQueue()
        if wantsEngineRunning, !AppForegroundGate.isBackgrounded {
            Self.configureAudioSession(bluetooth: lastOpenBluetooth, measurement: true, preferSpeaker: true)
            do {
                try startEngineOnQueue()
            } catch {
                let msg = "Microphone restart after reset failed: \(error.localizedDescription)"
                AppLogger.warn("audio", msg)
                onError?(msg)
                onEngineStopped?(msg)
            }
        } else if wantsEngineRunning {
            onEngineStopped?("Audio system reset while backgrounded")
        }
        emitRouteChange()
    }

    private func abortActiveCapturesOnQueue(reason: String, notifyError: Bool) {
        var stoppedAny = false
        if let wt = wildRun {
            stoppedAny = true
            _ = finalizeWildTrackOnQueue(wt, discard: false)
        } else {
            invalidatePendingWildStartOnQueue()
        }
        if let ir = irRun {
            stoppedAny = true
            failIROnQueue(ir, reason: reason)
        }
        if notifyError && stoppedAny {
            onError?(reason)
        }
    }

    private func abortIncompatibleCapturesOnQueue(sampleRate: Double, channels: Int, routeChanged: Bool) {
        let outCh = min(2, max(1, channels))
        if let wt = wildRun,
           abs(wt.sampleRate - sampleRate) > 1.0 || wt.writer.channels != outCh {
            _ = finalizeWildTrackOnQueue(wt, discard: false)
            onError?("Wild track stopped: audio format changed")
        }
        if let ir = irRun {
            if abs(ir.sampleRate - sampleRate) > 1.0 {
                failIROnQueue(ir, reason: "IR capture stopped: audio sample rate changed")
                onError?("IR capture stopped: audio sample rate changed")
            } else if routeChanged && ir.phase == .capturing {
                failIROnQueue(ir, reason: "IR capture stopped: audio route changed")
                onError?("IR capture stopped: audio route changed")
            }
        }
    }

    private func configureMeter(channels: Int, sampleRate: Double) {
        let specs: [ChannelSpec]
        if channels == 1 {
            specs = [ChannelSpec(id: "ch1", label: "M", role: "Mic")]
        } else if channels == 2 {
            specs = [
                ChannelSpec(id: "L", label: "L", role: "Left"),
                ChannelSpec(id: "R", label: "R", role: "Right"),
            ]
        } else {
            specs = (0..<channels).map {
                ChannelSpec(id: "ch\($0 + 1)", label: "\($0 + 1)", role: "Ch \($0 + 1)")
            }
        }
        meterEngine.configure(channels: specs, sampleRate: sampleRate, bitDepth: 24, strategy: "Measurement")
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer, when: AVAudioTime, generation: UInt64) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let asbd = buffer.format.streamDescription.pointee
        guard let decoded = pcmConverter.decode(
            audioBufferList: buffer.audioBufferList,
            asbd: asbd,
            frameCount: frames
        ) else {
            return
        }
        let tHost = when.isHostTimeValid
            ? ClockSync.machTicksToSeconds(when.hostTime)
            : ClockSync.hostTimeNow()
        workQueue.async { [weak self] in
            guard let self, self.engine != nil, self.engineGeneration == generation else { return }
            self.handlePCMOnQueue(planar: decoded.channels, sampleRate: decoded.sampleRate, tHost: tHost)
        }
    }

    private func handlePCMOnQueue(planar: [[Float]], sampleRate: Double, tHost: Double) {
        let prev = stateLock.withLock { (_activeSampleRate, _activeChannels) }
        if abs(prev.0 - sampleRate) > 1.0 || prev.1 != planar.count {
            stateLock.withLock {
                _activeSampleRate = sampleRate
                _activeChannels = planar.count
            }
            configureMeter(channels: planar.count, sampleRate: sampleRate)
        }

        meterEngine.process(planar: planar, tHost: tHost, sampleRate: sampleRate)
        let snap = meterEngine.snapshot(at: tHost)
        meterHub.pushAudio(snap)

        let now = ClockSync.hostTimeNow()
        if now - lastMeterEmitHost >= 0.08 {
            lastMeterEmitHost = now
            onMeter?(snap)
        }

        if let wt = wildRun {
            feedWildTrackOnQueue(wt, planar: planar, sampleRate: sampleRate, tHost: tHost, now: now)
        }
        if let ir = irRun, ir.phase == .armed || ir.phase == .capturing {
            feedIROnQueue(ir, mono: planar[0], sampleRate: sampleRate, tHost: tHost, now: now)
        }
    }

    // MARK: - Wild Track Recording (`audio/wild_<nn>_<slug>.wav` + `audio/wild_tracks.json`)

    @discardableResult
    func startWildTrack(tag: String, note: String = "", audioDirectory: URL) throws -> String {
        let gen: UInt64? = stateLock.withLock {
            if _isRecordingWild { return nil }
            _isRecordingWild = true
            _wildElapsed = 0
            _wildGeneration &+= 1
            return _wildGeneration
        }
        guard let gen else {
            throw AudioToolsError.alreadyRecording("Wild track")
        }
        let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTag = cleanTag.isEmpty ? "Wild" : cleanTag
        let slug = Self.slugify(displayTag)
        let predictedIdx = Self.nextIndexedNumber(
            in: audioDirectory,
            prefix: "wild_",
            existingCount: Self.loadWildTracks(in: audioDirectory).count
        )
        let predictedFilename = String(format: "wild_%02d_%@.wav", predictedIdx, slug)

        workQueue.async { [self] in
            guard self.stateLock.withLock({ self._wildGeneration == gen }) else { return }
            if self.wildRun != nil {
                self.onError?(AudioToolsError.alreadyRecording("Wild track").localizedDescription)
                return
            }
            do {
                try self.ensureEngineRunningOnQueue()
                try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
                let nextIdx = Self.nextIndexedNumber(
                    in: audioDirectory,
                    prefix: "wild_",
                    existingCount: Self.loadWildTracks(in: audioDirectory).count
                )
                let filename = String(format: "wild_%02d_%@.wav", nextIdx, slug)
                let wavURL = audioDirectory.appending(path: filename)

                let (sr, ch) = self.stateLock.withLock { (self._activeSampleRate, self._activeChannels) }
                let outChannels = min(2, max(1, ch))
                let writer = try StreamingWAVWriter(url: wavURL, sampleRate: sr, channels: outChannels, bitDepth: 24)
                let meter = AudioMeterEngine(sampleRate: sr)
                let specs = (0..<outChannels).map { ChannelSpec(id: "ch\($0 + 1)", label: "\($0 + 1)", role: "Wild \($0 + 1)") }
                meter.configure(channels: specs, sampleRate: sr, bitDepth: 24, strategy: "Wild Track")

                self.wildRun = WildTrackRun(
                    audioDir: audioDirectory,
                    filename: filename,
                    wavURL: wavURL,
                    tag: displayTag,
                    note: note,
                    writer: writer,
                    meter: meter,
                    sampleRate: sr
                )
                self.lastWildEmitHost = 0
                let cb = self.stateLock.withLock { () -> (@Sendable (Bool, Double, WildTrackInfo?) -> Void)? in
                    self._isRecordingWild = true
                    self._wildElapsed = 0
                    return self._onWildTrack
                }
                cb?(true, 0, nil)
            } catch {
                AppLogger.error("audio", "wild track start failed: \(error.localizedDescription)")
                let (wildCB, errCB) = self.stateLock.withLock {
                    () -> ((@Sendable (Bool, Double, WildTrackInfo?) -> Void)?, (@Sendable (String) -> Void)?) in
                    if self._wildGeneration == gen {
                        self._isRecordingWild = false
                        self._wildElapsed = 0
                    }
                    return (self._onWildTrack, self._onError)
                }
                wildCB?(false, 0, nil)
                errCB?("Wild track failed: \(error.localizedDescription)")
            }
        }
        return predictedFilename
    }

    @discardableResult
    func stopWildTrack(discard: Bool = false) async -> WildTrackInfo? {
        await withCheckedContinuation { (cont: CheckedContinuation<WildTrackInfo?, Never>) in
            workQueue.async { [self] in
                guard let run = self.wildRun else {
                    self.invalidatePendingWildStartOnQueue()
                    cont.resume(returning: nil)
                    return
                }
                let info = self.finalizeWildTrackOnQueue(run, discard: discard)
                cont.resume(returning: info)
            }
        }
    }

    private func invalidatePendingWildStartOnQueue() {
        let cb = stateLock.withLock { () -> (@Sendable (Bool, Double, WildTrackInfo?) -> Void)? in
            _wildGeneration &+= 1
            guard _isRecordingWild else { return nil }
            _isRecordingWild = false
            _wildElapsed = 0
            return _onWildTrack
        }
        cb?(false, 0, nil)
    }

    private func finalizeWildTrackOnQueue(_ run: WildTrackRun, discard: Bool) -> WildTrackInfo? {
        if wildRun === run {
            wildRun = nil
        }
        run.writer.closeSync()

        if discard {
            try? FileManager.default.removeItem(at: run.wavURL)
            let cb = stateLock.withLock { () -> (@Sendable (Bool, Double, WildTrackInfo?) -> Void)? in
                _wildGeneration &+= 1
                _isRecordingWild = false
                _wildElapsed = 0
                return _onWildTrack
            }
            cb?(false, 0, nil)
            return nil
        }

        if let writeErr = run.writer.lastError {
            if run.writer.framesWritten <= 0 {
                try? FileManager.default.removeItem(at: run.wavURL)
            }
            let msg = "Wild track write failed: \(writeErr.localizedDescription)"
            AppLogger.error("audio", msg)
            let (wildCB, errCB) = stateLock.withLock {
                () -> ((@Sendable (Bool, Double, WildTrackInfo?) -> Void)?, (@Sendable (String) -> Void)?) in
                _wildGeneration &+= 1
                _isRecordingWild = false
                _wildElapsed = 0
                return (_onWildTrack, _onError)
            }
            wildCB?(false, 0, nil)
            errCB?(msg)
            return nil
        }

        guard run.writer.framesWritten > 0 else {
            try? FileManager.default.removeItem(at: run.wavURL)
            let msg = "Wild track failed: no audio frames recorded"
            AppLogger.warn("audio", msg)
            let (wildCB, errCB) = stateLock.withLock {
                () -> ((@Sendable (Bool, Double, WildTrackInfo?) -> Void)?, (@Sendable (String) -> Void)?) in
                _wildGeneration &+= 1
                _isRecordingWild = false
                _wildElapsed = 0
                return (_onWildTrack, _onError)
            }
            wildCB?(false, 0, nil)
            errCB?(msg)
            return nil
        }

        let duration = Double(run.writer.framesWritten) / run.sampleRate
        let summaries = run.meter.summaries()
        let snap = run.meter.snapshot()
        let peakDB = AudioMeterEngine.dbFromLinear(run.meter.overallPeakLinear)
        let rmsDB = summaries.map(\.rmsDBFS).max() ?? AudioMeterEngine.floorDB
        let info = WildTrackInfo(
            filename: run.filename,
            tag: run.tag,
            note: run.note,
            durationSeconds: duration,
            startTHost: run.startTHost ?? run.writer.startTHost ?? ClockSync.hostTimeNow(),
            peakDBFS: peakDB,
            rmsDBFS: rmsDB,
            lufsI: snap.integratedLUFS
        )

        var all = Self.loadWildTracks(in: run.audioDir)
        all.append(info)
        let jsonURL = run.audioDir.appending(path: "wild_tracks.json")
        do {
            try SafeJSON.writeEncodable(all, to: jsonURL)
        } catch {
            AppLogger.error("audio", "failed to write wild_tracks.json: \(error.localizedDescription)")
        }

        let cb = stateLock.withLock { () -> (@Sendable (Bool, Double, WildTrackInfo?) -> Void)? in
            _wildGeneration &+= 1
            _isRecordingWild = false
            _wildElapsed = duration
            return _onWildTrack
        }
        cb?(false, duration, info)
        return info
    }

    private func feedWildTrackOnQueue(
        _ run: WildTrackRun,
        planar: [[Float]],
        sampleRate: Double,
        tHost: Double,
        now: Double
    ) {
        if run.writer.lastError != nil {
            _ = finalizeWildTrackOnQueue(run, discard: false)
            return
        }
        let outCh = min(2, max(1, planar.count))
        if abs(run.sampleRate - sampleRate) > 1.0 || run.writer.channels != outCh {
            _ = finalizeWildTrackOnQueue(run, discard: false)
            onError?("Wild track stopped: audio format changed")
            return
        }
        if run.startTHost == nil { run.startTHost = tHost }
        let slice = Array(planar.prefix(run.writer.channels))
        run.writer.append(planar: slice, tHost: tHost)
        run.meter.process(planar: slice, tHost: tHost, sampleRate: sampleRate)
        run.frames += Int64(planar[0].count)
        let elapsed = Double(run.frames) / run.sampleRate
        stateLock.withLock { _wildElapsed = elapsed }
        if now - lastWildEmitHost >= 0.1 {
            lastWildEmitHost = now
            onWildTrack?(true, elapsed, nil)
        }
    }

    // MARK: - Live IR Capture (100 ms pre-roll, clap trigger or log-sweep playback)

    func startIRCapture(
        method: IRSnapshot.Method,
        audioDirectory: URL,
        triggerThresholdDBFS: Float = -18.0,
        tailSeconds: Double = 2.5
    ) {
        let safeTail = max(0.5, min(10.0, tailSeconds.isFinite ? tailSeconds : 2.5))
        let trigDB = triggerThresholdDBFS.isFinite ? max(-48.0, min(-1.0, triggerThresholdDBFS)) : -18.0
        let trigLin = Float(pow(10.0, Double(trigDB) / 20.0))

        workQueue.async { [self] in
            if let prev = self.irRun {
                prev.timeoutTimer?.cancel()
                prev.timeoutTimer = nil
                prev.sweepPlayer?.stop()
                self.irRun = nil
            }
            self.irGeneration &+= 1
            let gen = self.irGeneration
            do {
                if method == .sweep {
                    guard try self.prepareEngineForSweepOnQueue() else {
                        let msg = "Disconnect headphones before the speaker sweep"
                        self.publishIR(IRSnapshot(phase: .failed, method: .sweep, qualityNote: msg))
                        self.onError?(msg)
                        return
                    }
                } else {
                    try self.ensureEngineRunningOnQueue()
                }
            } catch {
                AppLogger.error("audio", "IR capture start failed: \(error.localizedDescription)")
                self.publishIR(IRSnapshot(
                    phase: .failed,
                    method: method,
                    qualityNote: "Microphone unavailable: \(error.localizedDescription)"
                ))
                self.onError?("IR capture failed: \(error.localizedDescription)")
                return
            }
            let sr = self.stateLock.withLock { self._activeSampleRate }
            let run = IRRun(
                generation: gen,
                method: method,
                audioDir: audioDirectory,
                sampleRate: sr,
                triggerLinear: trigLin,
                tailSeconds: safeTail
            )

            if method == .sweep {
                let sweepDur = 1.5
                let (sweep, inverse) = IRAnalyzer.makeLogSweep(
                    sampleRate: sr,
                    duration: sweepDur,
                    f0: 100,
                    f1: min(18_000, sr * 0.45),
                    amplitude: 0.7
                )
                guard !sweep.isEmpty,
                      let wavData = try? StreamingWAVWriter.makeWAVData(planar: [sweep], sampleRate: sr, bitDepth: 16),
                      let player = try? AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue) else {
                    self.publishIR(IRSnapshot(
                        phase: .failed,
                        method: .sweep,
                        qualityNote: "Could not prepare sine sweep playback"
                    ))
                    return
                }
                player.volume = 0.85
                player.prepareToPlay()
                run.sweepInverse = inverse
                run.sweepPlayer = player
                run.sweepLeadSamples = Int((sr * 0.15).rounded())
                run.targetCapturedSamples = run.sweepLeadSamples + sweep.count + Int((sr * (safeTail + 0.25)).rounded())
                run.captured.reserveCapacity(run.targetCapturedSamples)
                self.irRun = run
                self.lastIREmitHost = 0
                self.scheduleIRTimeoutOnQueue(
                    for: run,
                    seconds: sweepDur + safeTail + 5.0,
                    message: "Sweep IR capture timed out"
                )
                self.publishIR(IRSnapshot(
                    phase: .capturing,
                    method: .sweep,
                    qualityNote: "Playing 1.5 s sweep — stay quiet"
                ))
            } else {
                run.captured.reserveCapacity(run.targetCapturedSamples)
                self.irRun = run
                self.lastIREmitHost = 0
                self.scheduleIRTimeoutOnQueue(
                    for: run,
                    seconds: 60.0,
                    message: "Timed out waiting for clap"
                )
                self.publishIR(IRSnapshot(
                    phase: .armed,
                    method: .clap,
                    qualityNote: "Armed — clap sharply once"
                ))
            }
        }
    }

    /// Routes sweep output to the built-in speaker before starting `AVAudioEngine` so the
    /// override cannot trigger a mid-capture config change or blast a sweep into headphones.
    /// Returns `false` if headphones remain the active output route.
    private func prepareEngineForSweepOnQueue() throws -> Bool {
        let headphonePorts: Set<AVAudioSession.Port> = [
            .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE
        ]
        let session = AVAudioSession.sharedInstance()
        let needsOverride: () -> Bool = {
            let outputs = session.currentRoute.outputs
            return outputs.isEmpty || outputs.contains {
                $0.portType == .builtInReceiver || headphonePorts.contains($0.portType)
            }
        }
        let hasHeadphones: () -> Bool = {
            session.currentRoute.outputs.contains { headphonePorts.contains($0.portType) }
        }

        let engineRunning = (engine?.isRunning == true)
        if !engineRunning {
            if engine != nil { stopEngineOnQueue() }
            Self.configureAudioSession(bluetooth: lastOpenBluetooth, measurement: true, preferSpeaker: true)
            if needsOverride() {
                try? session.overrideOutputAudioPort(.speaker)
            }
            if hasHeadphones() {
                return false
            }
            try startEngineOnQueue()
            wantsEngineRunning = true
            emitRouteChange()
            return true
        }

        if needsOverride() {
            stopEngineOnQueue()
            try? session.overrideOutputAudioPort(.speaker)
            let blocked = hasHeadphones()
            try startEngineOnQueue()
            emitRouteChange()
            return !blocked
        }
        return true
    }

    func cancelIRCapture() {
        workQueue.async { [self] in
            self.cancelIRCaptureOnQueue()
        }
    }

    private func cancelIRCaptureOnQueue() {
        irGeneration &+= 1
        if let run = irRun {
            run.timeoutTimer?.cancel()
            run.timeoutTimer = nil
            run.sweepPlayer?.stop()
            run.sweepPlayer = nil
            irRun = nil
        }
        let current = stateLock.withLock { _irSnap }
        if current.phase == .armed || current.phase == .capturing || current.phase == .analyzing {
            publishIR(IRSnapshot(phase: .idle, method: current.method))
        }
    }

    private func failIROnQueue(_ run: IRRun, reason: String) {
        run.timeoutTimer?.cancel()
        run.timeoutTimer = nil
        run.sweepPlayer?.stop()
        run.sweepPlayer = nil
        run.phase = .failed
        if irRun === run {
            irGeneration &+= 1
            irRun = nil
        }
        publishIR(IRSnapshot(
            phase: .failed,
            method: run.method,
            elapsedSeconds: Double(run.captured.count) / max(1.0, run.sampleRate),
            qualityNote: reason,
            impulseTHost: run.impulseTHost ?? run.sweepStartTHost
        ))
    }

    private func scheduleIRTimeoutOnQueue(for run: IRRun, seconds: Double, message: String) {
        run.timeoutTimer?.cancel()
        let gen = run.generation
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + max(1.0, seconds), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, let cur = self.irRun, cur.generation == gen else { return }
            AppLogger.warn("audio", "IR capture timeout: \(message)")
            self.failIROnQueue(cur, reason: message)
            self.onError?(message)
        }
        timer.resume()
        run.timeoutTimer = timer
    }

    private func feedIROnQueue(
        _ run: IRRun,
        mono: [Float],
        sampleRate: Double,
        tHost: Double,
        now: Double
    ) {
        if abs(run.sampleRate - sampleRate) > 1.0 {
            let msg = "IR capture stopped: audio sample rate changed"
            failIROnQueue(run, reason: msg)
            onError?(msg)
            return
        }
        if run.method == .clap && run.phase == .armed {
            var triggerIdx: Int?
            for i in 0..<mono.count {
                let s = mono[i].isFinite ? mono[i] : 0
                run.armedSamplesSeen += 1
                if run.armedSamplesSeen > run.armGraceSamples && abs(s) >= run.triggerLinear {
                    triggerIdx = i
                    break
                }
                run.pushPreRoll(s)
            }
            guard let idx = triggerIdx else { return }
            let pre = run.drainPreRoll()
            run.captured = pre
            run.targetCapturedSamples = pre.count + Int((run.sampleRate * run.tailSeconds).rounded())
            run.impulseTHost = tHost + Double(idx) / sampleRate
            run.phase = .capturing
            scheduleIRTimeoutOnQueue(
                for: run,
                seconds: run.tailSeconds + 5.0,
                message: "IR capture timed out"
            )
            let need = max(0, run.targetCapturedSamples - run.captured.count)
            let take = min(need, mono.count - idx)
            if take > 0 {
                run.captured.append(contentsOf: mono[idx..<(idx + take)])
            }
            publishIR(IRSnapshot(
                phase: .capturing,
                method: .clap,
                elapsedSeconds: Double(run.captured.count) / run.sampleRate,
                qualityNote: "Capturing decay — stay quiet",
                impulseTHost: run.impulseTHost
            ))
        } else if run.phase == .capturing {
            let need = max(0, run.targetCapturedSamples - run.captured.count)
            let take = min(need, mono.count)
            if take > 0 {
                run.captured.append(contentsOf: mono[0..<take])
            }
            if run.method == .sweep, !run.sweepStarted, run.captured.count >= run.sweepLeadSamples {
                run.sweepStarted = true
                run.sweepStartTHost = ClockSync.hostTimeNow()
                guard run.sweepPlayer?.play() == true else {
                    failIROnQueue(run, reason: "Sine sweep playback failed")
                    onError?("IR capture failed: could not play sine sweep")
                    return
                }
            }
        }

        if run.phase == .capturing {
            if run.captured.count >= run.targetCapturedSamples {
                finishIRCaptureOnQueue(run)
            } else if now - lastIREmitHost >= 0.1 {
                lastIREmitHost = now
                publishIR(IRSnapshot(
                    phase: .capturing,
                    method: run.method,
                    elapsedSeconds: Double(run.captured.count) / run.sampleRate,
                    qualityNote: run.method == .sweep ? "Playing sweep — stay quiet" : "Capturing decay — stay quiet",
                    impulseTHost: run.impulseTHost ?? run.sweepStartTHost
                ))
            }
        }
    }

    private func finishIRCaptureOnQueue(_ run: IRRun) {
        run.phase = .analyzing
        run.timeoutTimer?.cancel()
        run.timeoutTimer = nil
        run.sweepPlayer?.stop()
        run.sweepPlayer = nil
        let gen = run.generation
        let method = run.method
        let sr = run.sampleRate
        let audioDir = run.audioDir
        let raw = run.captured
        let inverse = run.sweepInverse
        let tailS = run.tailSeconds
        let impulseT = run.impulseTHost ?? run.sweepStartTHost
        if irRun === run { irRun = nil }

        publishIR(IRSnapshot(
            phase: .analyzing,
            method: method,
            elapsedSeconds: Double(raw.count) / sr,
            qualityNote: "Analyzing impulse response…",
            impulseTHost: impulseT
        ))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var rawPeak: Float = 0
            for s in raw where s.isFinite {
                let a = abs(s)
                if a > rawPeak { rawPeak = a }
            }
            let rawClipped = AudioMeterEngine.dbFromLinear(rawPeak) >= AudioMeterEngine.clipThresholdDBFS

            var irSamples: [Float]
            if method == .sweep, !inverse.isEmpty {
                let full = IRAnalyzer.deconvolve(recorded: raw, inverse: inverse)
                guard !full.isEmpty else {
                    self?.completeIR(gen: gen, snapshot: IRSnapshot(phase: .failed, method: .sweep, qualityNote: "Deconvolution failed"))
                    return
                }
                // Search for the linear IR peak inside the full-overlap region (skipping earlier harmonic distortion).
                let searchLo = max(0, inverse.count - Int((sr * 0.05).rounded()))
                let searchHi = min(full.count, max(searchLo + 1, raw.count))
                var peakVal: Float = 0
                var peakRel: vDSP_Length = 0
                full.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    vDSP_maxmgvi(base.advanced(by: searchLo), 1, &peakVal, &peakRel, vDSP_Length(searchHi - searchLo))
                }
                let peakIdx = searchLo + Int(peakRel)
                let pre = Int((sr * 0.10).rounded())
                let sliceStart = max(0, peakIdx - pre)
                let sliceEnd = min(raw.count, min(full.count, peakIdx + Int((sr * tailS).rounded())))
                irSamples = sliceEnd > sliceStart + 64
                    ? Array(full[sliceStart..<sliceEnd])
                    : full
                // Prevent 24-bit WAV clipping when the speaker is very close to the mic.
                if peakVal > 0.99 {
                    var scale = 0.95 / peakVal
                    irSamples.withUnsafeMutableBufferPointer { buf in
                        guard let base = buf.baseAddress else { return }
                        vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(buf.count))
                    }
                }
            } else {
                irSamples = raw
            }

            let finalSamples = irSamples
            let analyzed = IRAnalyzer.analyze(
                samples: finalSamples,
                sampleRate: sr,
                method: method,
                impulseTHost: impulseT,
                rawClipped: rawClipped
            )

            guard let self else { return }
            self.workQueue.async { [weak self] in
                guard let self, self.irGeneration == gen else { return }
                var snap = analyzed
                guard snap.phase != .failed, snap.rt60Seconds != nil else {
                    snap.phase = .failed
                    snap.savedPath = nil
                    self.publishIR(snap)
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
                    let idx = Self.nextIndexedNumber(in: audioDir, prefix: "ir_clap_", existingCount: 0)
                    let stem = String(format: "ir_clap_%02d", idx)
                    let wavURL = audioDir.appending(path: "\(stem).wav")
                    let jsonURL = audioDir.appending(path: "\(stem).json")
                    try StreamingWAVWriter.writeWAV(url: wavURL, planar: [finalSamples], sampleRate: sr, bitDepth: 24)
                    snap.savedPath = "audio/\(stem).wav"
                    try SafeJSON.writeEncodable(snap, to: jsonURL)
                } catch {
                    AppLogger.error("audio", "failed to save IR: \(error.localizedDescription)")
                    snap.phase = .failed
                    snap.savedPath = nil
                    snap.qualityNote = "Save failed: \(error.localizedDescription)"
                }
                self.publishIR(snap)
            }
        }
    }

    private func completeIR(gen: UInt64, snapshot: IRSnapshot) {
        workQueue.async { [weak self] in
            guard let self, self.irGeneration == gen else { return }
            self.publishIR(snapshot)
        }
    }

    private func publishIR(_ snap: IRSnapshot) {
        let cb = stateLock.withLock { () -> (@Sendable (IRSnapshot) -> Void)? in
            _irSnap = snap
            return _onIR
        }
        cb?(snap)
    }

    // MARK: - Helpers

    private static func nextIndexedNumber(in directory: URL, prefix: String, existingCount: Int) -> Int {
        var maxNum = existingCount
        if let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in files where name.hasPrefix(prefix) {
                let rest = name.dropFirst(prefix.count)
                let digits = rest.prefix { $0.isASCII && $0.isNumber }
                if let n = Int(digits), n > maxNum {
                    maxNum = n
                }
            }
        }
        return maxNum + 1
    }

    private func syncOnWorkQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try body()
        }
        return try workQueue.sync(execute: body)
    }
}
