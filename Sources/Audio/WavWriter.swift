import Foundation
import AVFoundation

let kTargetSampleRate: Double = 16_000

/// 16 kHz mono 16-bit PCM writer. Header is patched on close; `framesWritten` is the track clock.
final class WavWriter {
    let url: URL
    private var handle: FileHandle
    private(set) var framesWritten: Int = 0
    private let lock = NSLock()
    private var closed = false

    init(url: URL) throws {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        handle.write(WavWriter.header(frames: 0))
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let v = max(-1, min(1, samples[i]))
            pcm[i] = Int16(v * 32767)
        }
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        pcm.withUnsafeBufferPointer { handle.write(Data(buffer: $0)) }
        framesWritten += samples.count
    }

    func appendSilence(frames: Int) {
        guard frames > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        handle.write(Data(count: frames * 2))
        framesWritten += frames
    }

    var seconds: Double { Double(framesWritten) / kTargetSampleRate }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        handle.seek(toFileOffset: 0)
        handle.write(WavWriter.header(frames: framesWritten))
        try? handle.close()
    }

    private static func header(frames: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let dataBytes = UInt32(frames * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + dataBytes)
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(kTargetSampleRate)); u32(UInt32(kTargetSampleRate) * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(dataBytes)
        return d
    }
}

/// Reads any wav/caf AVFoundation understands and returns 16 kHz mono float samples.
enum WavReader {
    static func duration(of path: String) -> Double? {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        return Double(f.length) / f.fileFormat.sampleRate
    }

    static func read(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let inFmt = file.processingFormat
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: kTargetSampleRate, channels: 1, interleaved: false)!
        var out: [Float] = []
        out.reserveCapacity(Int(Double(file.length) * kTargetSampleRate / inFmt.sampleRate) + 1024)
        let chunk: AVAudioFrameCount = 65536
        let resampler = Resampler(inputRate: inFmt.sampleRate)
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: chunk) else { break }
            try file.read(into: buf, frameCount: chunk)
            if buf.frameLength == 0 { break }
            let mono = monoMix(buf)
            if inFmt.sampleRate == kTargetSampleRate { out.append(contentsOf: mono) }
            else { out.append(contentsOf: resampler.process(mono)) }
        }
        _ = outFmt
        return out
    }

    /// Averages channels of a non-interleaved float buffer.
    static func monoMix(_ buf: AVAudioPCMBuffer) -> [Float] {
        let n = Int(buf.frameLength)
        guard n > 0 else { return [] }
        if let ch = buf.floatChannelData {
            let c = Int(buf.format.channelCount)
            if c == 1 { return Array(UnsafeBufferPointer(start: ch[0], count: n)) }
            var out = [Float](repeating: 0, count: n)
            let scale = 1 / Float(c)
            for k in 0..<c { let p = ch[k]; for i in 0..<n { out[i] += p[i] * scale } }
            return out
        }
        if let ch = buf.int16ChannelData {
            let c = Int(buf.format.channelCount)
            var out = [Float](repeating: 0, count: n)
            let scale = 1 / (Float(c) * 32768)
            if buf.format.isInterleaved {
                let p = ch[0]
                for i in 0..<n { var s: Float = 0; for k in 0..<c { s += Float(p[i * c + k]) }; out[i] = s * scale }
            } else {
                for k in 0..<c { let p = ch[k]; for i in 0..<n { out[i] += Float(p[i]) * scale } }
            }
            return out
        }
        return [Float](repeating: 0, count: n)
    }

    /// Writes 16 kHz mono samples to a wav. Used by tests and speaker clips.
    static func write(_ samples: [Float], to url: URL) throws {
        let w = try WavWriter(url: url)
        w.append(samples)
        w.close()
    }
}

/// Mono float resampler from any rate to 16 kHz, with proper filtering via AVAudioConverter.
/// Keeps converter state across calls so chunk boundaries are seamless.
final class Resampler {
    let inputRate: Double
    private let converter: AVAudioConverter?
    private let inFmt: AVAudioFormat
    private let outFmt: AVAudioFormat

    init(inputRate: Double) {
        self.inputRate = inputRate
        // Build formats inside this scope: an escaped pointer from withUnsafePointer would dangle.
        inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false)!
        outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: kTargetSampleRate, channels: 1, interleaved: false)!
        converter = inputRate == kTargetSampleRate ? nil : AVAudioConverter(from: inFmt, to: outFmt)
    }

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard let conv = converter else { return samples }
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let cap = AVAudioFrameCount(Double(samples.count) * kTargetSampleRate / inputRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return [] }
        var consumed = false
        var err: NSError?
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return inBuf
        }
        if status == .error { Log.error("Resampler: \(err?.localizedDescription ?? "unknown")"); return [] }
        let n = Int(outBuf.frameLength)
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
    }
}

/// Fixed-capacity single-producer ring buffer of floats. `write` never allocates or blocks beyond the
/// lock, so it is safe to call from an IOProc. Overflow drops the newest samples and counts them.
final class RingBuffer {
    private var storage: [Float]
    private var head = 0  // next write
    private var tail = 0  // next read
    private var count = 0
    private var lock = os_unfair_lock()
    private(set) var dropped = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
        storage = [Float](repeating: 0, count: capacity)
    }

    func write(_ p: UnsafePointer<Float>, count n: Int) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        var toWrite = n
        if toWrite > capacity - count { dropped += toWrite - (capacity - count); toWrite = capacity - count }
        var i = 0
        while i < toWrite {
            let run = min(toWrite - i, capacity - head)
            storage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: head).update(from: p.advanced(by: i), count: run)
            }
            head = (head + run) % capacity
            i += run
        }
        count += toWrite
    }

    /// Mono mixdown of a planar or interleaved Float32 AudioBufferList straight into the ring.
    /// Written as a loop over a small stack scratch so the IOProc never allocates.
    func writeMixdown(_ abl: UnsafePointer<AudioBufferList>, scratch: UnsafeMutablePointer<Float>, scratchCapacity: Int) -> Int {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
        guard list.count > 0, let first = list[0].mData else { return 0 }
        let bytesPerSample = 4
        var frames: Int
        if list.count == 1 {
            // Interleaved (or mono): one buffer holding all channels.
            let ch = max(1, Int(list[0].mNumberChannels))
            frames = Int(list[0].mDataByteSize) / (bytesPerSample * ch)
            frames = min(frames, scratchCapacity)
            let p = first.assumingMemoryBound(to: Float.self)
            if ch == 1 { write(p, count: frames); return frames }
            let scale = 1 / Float(ch)
            for i in 0..<frames {
                var s: Float = 0
                for k in 0..<ch { s += p[i * ch + k] }
                scratch[i] = s * scale
            }
        } else {
            // Planar: one buffer per channel.
            frames = Int(list[0].mDataByteSize) / bytesPerSample
            frames = min(frames, scratchCapacity)
            let scale = 1 / Float(list.count)
            for i in 0..<frames { scratch[i] = 0 }
            for b in 0..<list.count {
                guard let d = list[b].mData else { continue }
                let p = d.assumingMemoryBound(to: Float.self)
                let n = min(frames, Int(list[b].mDataByteSize) / bytesPerSample)
                for i in 0..<n { scratch[i] += p[i] * scale }
            }
        }
        write(UnsafePointer(scratch), count: frames)
        return frames
    }

    func readAll() -> [Float] {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        var i = 0
        while i < count {
            let run = min(count - i, capacity - tail)
            out.withUnsafeMutableBufferPointer { dst in
                storage.withUnsafeBufferPointer { src in
                    dst.baseAddress!.advanced(by: i).update(from: src.baseAddress!.advanced(by: tail), count: run)
                }
            }
            tail = (tail + run) % capacity
            i += run
        }
        count = 0
        return out
    }

    var available: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return count }
}
