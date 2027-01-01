import Testing
import Foundation
import AVFoundation
import CoreMedia
@testable import Witness

@Suite("Audio: PCM, WAV, BS.1770-4 LUFS, IR & Chirp")
struct AudioTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private func makePCMSampleBuffer(data: Data, asbd: AudioStreamBasicDescription, frames: Int) throws -> CMSampleBuffer {
        var desc = asbd
        var fd: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &desc, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd) == noErr)
        var bb: CMBlockBuffer?
        #expect(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr)
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb!, offsetIntoDestination: 0, dataLength: data.count) }
        var sb: CMSampleBuffer?
        #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb!, formatDescription: fd!, sampleCount: frames, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sb) == noErr)
        return try #require(sb)
    }

    @Test("PCMConverter decodes 16-bit, 24-bit packed LE, 32-bit int, 32-bit float (interleaved & non-interleaved)")
    func pcmConverterFormats() throws {
        let conv = PCMConverter()
        let ch0: [Float] = [0.0, 0.5, -0.5, 0.25]
        let ch1: [Float] = [0.125, -0.25, 0.75, -0.75]
        let n = ch0.count

        // 16-bit interleaved
        var d16 = Data()
        for i in 0..<n {
            for v in [ch0[i], ch1[i]] {
                var s = Int16((v * 32768).rounded()).littleEndian
                withUnsafeBytes(of: &s) { d16.append(contentsOf: $0) }
            }
        }
        let asbd16 = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        let r16 = try #require(conv.decode(try makePCMSampleBuffer(data: d16, asbd: asbd16, frames: n)))
        #expect(r16.channelCount == 2 && r16.frameCount == n)
        for i in 0..<n {
            #expect(abs(r16.channels[0][i] - ch0[i]) < 1e-4)
            #expect(abs(r16.channels[1][i] - ch1[i]) < 1e-4)
        }

        // 24-bit packed LE interleaved
        var d24 = Data()
        for i in 0..<n {
            for v in [ch0[i], ch1[i]] {
                let s = Int32((Double(v) * 8_388_608.0).rounded())
                d24.append(UInt8(truncatingIfNeeded: s))
                d24.append(UInt8(truncatingIfNeeded: s >> 8))
                d24.append(UInt8(truncatingIfNeeded: s >> 16))
            }
        }
        let asbd24 = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0)
        let r24 = try #require(conv.decode(try makePCMSampleBuffer(data: d24, asbd: asbd24, frames: n)))
        for i in 0..<n {
            #expect(abs(r24.channels[0][i] - ch0[i]) < 1e-6)
            #expect(abs(r24.channels[1][i] - ch1[i]) < 1e-6)
        }

        // 32-bit int interleaved
        var d32i = Data()
        for i in 0..<n {
            for v in [ch0[i], ch1[i]] {
                var s = Int32((Double(v) * 2_147_483_648.0).rounded()).littleEndian
                withUnsafeBytes(of: &s) { d32i.append(contentsOf: $0) }
            }
        }
        let asbd32i = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let r32i = try #require(conv.decode(try makePCMSampleBuffer(data: d32i, asbd: asbd32i, frames: n)))
        for i in 0..<n {
            #expect(abs(r32i.channels[0][i] - ch0[i]) < 1e-6)
            #expect(abs(r32i.channels[1][i] - ch1[i]) < 1e-6)
        }

        // 32-bit float non-interleaved via AVAudioPCMBuffer AudioBufferList
        let fmtNI = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let bufNI = try #require(AVAudioPCMBuffer(pcmFormat: fmtNI, frameCapacity: AVAudioFrameCount(n)))
        bufNI.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            bufNI.floatChannelData![0][i] = ch0[i]
            bufNI.floatChannelData![1][i] = ch1[i]
        }
        let r32f = try #require(conv.decode(audioBufferList: bufNI.audioBufferList, asbd: fmtNI.streamDescription.pointee, frameCount: n))
        #expect(r32f.channels[0] == ch0 && r32f.channels[1] == ch1)
    }

    @Test("PCMConverter FOA ACN/SN3D cardioid decode and foaFlipX")
    func foaCardioid() throws {
        // Sound strictly from +X (back/room): W = 1, Y = 0, Z = 0, X = 1
        let foa: [[Float]] = [[1.0, 0.6], [0, 0], [0, 0], [1.0, -0.6]]
        let normal = try #require(PCMConverter.decodeFOACardioids(channels: foa, flipX: false))
        #expect(abs(normal.back[0] - 1.0) < 1e-6 && abs(normal.front[0] - 0.0) < 1e-6)
        #expect(abs(normal.back[1] - 0.0) < 1e-6 && abs(normal.front[1] - 0.6) < 1e-6)

        let flipped = try #require(PCMConverter.decodeFOACardioids(channels: foa, flipX: true))
        #expect(abs(flipped.front[0] - 1.0) < 1e-6 && abs(flipped.back[0] - 0.0) < 1e-6)
    }

    @Test("StreamingWAVWriter 24-bit WAV round-trip and header repair")
    func streamingWAVRoundTrip() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "test.wav")
        let sr = 48_000.0
        let samples = (0..<9600).map { Float(sin(2 * .pi * 1000.0 * Double($0) / sr) * 0.5) }
        let w = try StreamingWAVWriter(url: url, sampleRate: sr, channels: 1, bitDepth: 24)
        w.append(mono: Array(samples[0..<4800]), tHost: 10.0)
        w.append(mono: Array(samples[4800..<9600]), tHost: 10.1)
        await w.close()
        #expect(w.framesWritten == 9600)
        #expect(try StreamingWAVWriter.repairWAVHeader(at: url) == false)

        let af = try AVAudioFile(forReading: url)
        #expect(af.length == 9600)
        #expect(af.fileFormat.streamDescription.pointee.mBitsPerChannel == 24)
    }

    @Test("AudioMeterEngine 1 kHz sine peak/RMS/BS.1770-4 LUFS-M, clip-hold, and distinct vs identicalHWMux")
    func audioMeterBS1770AndDistinctness() {
        let sr = 48_000.0
        let n = Int(sr * 1.0)
        // -6.02 dBFS (amp 0.5) 1 kHz mono sine -> peak -6.02, RMS -9.03, LUFS-M ≈ -9.03
        let sine = (0..<n).map { Float(0.5 * sin(2 * .pi * 1000.0 * Double($0) / sr)) }
        let m = AudioMeterEngine(sampleRate: sr)
        m.configure(channels: [.init(id: "front", label: "F", role: "Front")], sampleRate: sr, bitDepth: 24, strategy: "mono")
        m.process(channelID: "front", samples: sine, tHost: 1.0)
        let snap = m.snapshot(at: 2.0)
        let ch = snap.channels[0]
        #expect(abs(ch.peakDBFS - (-6.02)) < 0.15)
        #expect(abs(ch.rmsDBFS - (-9.03)) < 0.2)
        #expect(abs(ch.lufsM - (-9.03)) < 0.25, "Expected ~-9.03 LUFS-M, got \(ch.lufsM)")
        #expect(!ch.clipped)
        #expect(snap.distinctness == .single)

        // Clip-hold at 0.995 (>= -0.1 dBFS).
        m.process(channelID: "front", samples: [0.995, -0.995, 0.0], tHost: 2.01)
        #expect(m.snapshot(at: 2.02).channels[0].clipped)
        #expect(m.totalClippedSamples >= 2)
        m.resetClipHold()
        #expect(!m.snapshot(at: 2.03).channels[0].clipped)

        // Identical HW mux (even when back arrives before front!).
        let mux = AudioMeterEngine(sampleRate: sr)
        mux.configure(channels: [.init(id: "front", label: "F", role: "F"), .init(id: "back", label: "B", role: "B")], sampleRate: sr, bitDepth: 24, strategy: "ports")
        mux.process(channelID: "back", samples: Array(sine.prefix(9600)), tHost: 5.0)
        mux.process(channelID: "front", samples: Array(sine.prefix(9600)), tHost: 5.0)
        #expect(mux.snapshot(at: 5.2).distinctness == .identicalHWMux)

        // Distinct signals (1 kHz vs 370 Hz at lower level).
        let other = (0..<9600).map { Float(0.08 * sin(2 * .pi * 370.0 * Double($0) / sr)) }
        let dist = AudioMeterEngine(sampleRate: sr)
        dist.configure(channels: [.init(id: "front", label: "F", role: "F"), .init(id: "back", label: "B", role: "B")], sampleRate: sr, bitDepth: 24, strategy: "foa")
        dist.process(planar: [Array(sine.prefix(9600)), other], tHost: 10.0)
        #expect(dist.snapshot(at: 10.2).distinctness == .distinct)
    }

    @Test("IRAnalyzer estimates 0.6 s RT60 within ±0.08 s and rejects low SNR (< 25 dB)")
    func irAnalyzerRT60() throws {
        let sr = 48_000.0
        let ir = StudioSceneRenderer.makeSyntheticIR(sampleRate: sr, rt60: 0.60, duration: 1.8, seed: 123)
        let res = IRAnalyzer.analyze(samples: ir, sampleRate: sr, method: .clap)
        let rt60 = try #require(res.rt60Seconds, "Expected valid RT60, note=\(res.qualityNote) snr=\(res.snrDB)")
        #expect(abs(rt60 - 0.60) <= 0.08, "Expected 0.60 ± 0.08 s, got \(rt60)")
        #expect(!res.decayCurveDB.isEmpty)

        // Low SNR: impulse buried in loud noise (~10 dB SNR).
        var rng = StudioSceneRenderer.RNG(seed: 555)
        var noisy = (0..<Int(sr * 1.2)).map { _ in rng.nextSigned() * 0.20 }
        noisy[4800] = 0.65
        let low = IRAnalyzer.analyze(samples: noisy, sampleRate: sr, method: .clap)
        #expect(low.rt60Seconds == nil)
        #expect(low.qualityNote.localizedCaseInsensitiveContains("Low SNR"))
    }

    @Test("WaveformAnalyzer detects embedded 1->6 kHz sync chirp accurately")
    func chirpDetection() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sr = 48_000.0
        let (front, _) = StudioSceneRenderer.makeDualMicAudio(sampleRate: sr, duration: 2.5, chirpAtS: 0.72, seed: 88)
        let url = dir.appending(path: "front.wav")
        try StreamingWAVWriter.writeWAV(url: url, planar: [front], sampleRate: sr, bitDepth: 24)

        let ref = AudioTrackRef(id: "front", label: "Front", role: "front", url: url, channels: 1, sampleRate: sr, bitDepth: 24, durationSeconds: 2.5, clippedSamples: 0)
        let wf = try #require(await WaveformAnalyzer.analyze(track: ref, buckets: 100))
        #expect(wf.peaks.count == 100)
        let hit = try #require(wf.detectedSyncOffsetsS.first)
        #expect(abs(hit - 0.72) < 0.02, "Expected chirp at 0.72 s, got \(hit)")
    }
}
