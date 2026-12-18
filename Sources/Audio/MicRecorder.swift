import Foundation
import AVFoundation

/// The "you" track. Everything on it is the user, by construction.
///
/// Hard-won rules, each of which cost a recording:
///  * Touching `inputNode` or calling `start()` can block for minutes on a Bluetooth headset that is
///    still negotiating. All engine work happens on a background queue with a watchdog.
///  * A device change invalidates the input node. The tap stops and never resumes, silently. We listen
///    for `AVAudioEngineConfigurationChange` and also watch for buffers simply stopping.
///  * Restarting the same engine fails with -10868 forever. We build a whole new engine.
///  * `installTap` with an explicit format raises an uncatchable exception after two device changes.
///    We pass nil and convert from whatever arrives.
///  * The gap left by a rebuild is filled with silence so both tracks share one clock.
final class MicRecorder {
    let meter = LevelMeter()
    private(set) var deviceChanges = 0
    private(set) var paddedSeconds = 0.0
    var onEvent: ((String) -> Void)?

    private let queue = DispatchQueue(label: "parlez.mic.engine")
    private let writerQueue = DispatchQueue(label: "parlez.mic.writer")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var writer: WavWriter?
    private var resampler: Resampler?
    private var startRef = Date()
    private var running = false
    private var needsPad = true
    private var rebuildScheduled = false
    private var lastBufferAt: Date?
    private var engineBuiltAt: Date?
    private var watchdog: DispatchSourceTimer?
    private var currentDevice = ""

    static func requestPermission(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { completion(ok) } }
        default: completion(false)
        }
    }

    var seconds: Double { writerQueue.sync { writer?.seconds ?? 0 } }

    func start(url: URL, startRef: Date) throws {
        writer = try WavWriter(url: url)
        self.startRef = startRef
        running = true
        needsPad = true
        queue.async { [weak self] in self?.buildEngine() }

        let wd = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "parlez.mic.watchdog"))
        wd.schedule(deadline: .now() + 2, repeating: 2)
        wd.setEventHandler { [weak self] in self?.checkHealth() }
        wd.resume()
        watchdog = wd
    }

    func stop(_ completion: @escaping () -> Void) {
        running = false
        watchdog?.cancel(); watchdog = nil
        queue.async { [weak self] in
            guard let self else { completion(); return }
            self.tearDownEngine()
            self.writerQueue.sync {
                self.padToClock(allowance: 0)
                self.writer?.close()
            }
            completion()
        }
    }

    // MARK: Engine lifecycle (always on `queue`)

    private func buildEngine() {
        guard running else { return }
        let device = AudioWatcher.defaultInputName()
        let built = Date()
        let engine = AVAudioEngine()
        let input = engine.inputNode   // may block; that is why we are not on the main thread
        let fmt = input.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            Log.warn("Mic: no usable input format on '\(device)', retrying in 1s")
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.buildEngine() }
            return
        }
        // Format nil: build the converter from the buffers that arrive.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            Log.error("Mic: engine start failed on '\(device)': \(error). Retrying in 1s")
            input.removeTap(onBus: 0)
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.buildEngine() }
            return
        }
        self.engine = engine
        engineBuiltAt = Date()
        currentDevice = device
        lastBufferAt = nil
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Log.info("Mic: engine configuration changed (input now '\(AudioWatcher.defaultInputName())')")
            self?.scheduleRebuild(reason: "configuration change")
        }
        let took = Date().timeIntervalSince(built)
        Log.info(String(format: "Mic: engine running on '%@' %.0f Hz x%d (setup %.2fs)", device, fmt.sampleRate, fmt.channelCount, took))
        if took > 5 { onEvent?("Microphone took \(Int(took))s to start") }
    }

    private func tearDownEngine() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
        }
        engine = nil
    }

    private func scheduleRebuild(reason: String) {
        queue.async { [weak self] in
            guard let self, self.running, !self.rebuildScheduled else { return }
            self.rebuildScheduled = true
            // Several notifications arrive per device change; coalesce them.
            self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.running else { return }
                self.rebuildScheduled = false
                self.deviceChanges += 1
                Log.info("Mic: rebuilding engine (\(reason)), change #\(self.deviceChanges)")
                self.tearDownEngine()
                self.writerQueue.sync { self.needsPad = true; self.resampler = nil }
                self.buildEngine()
                self.onEvent?("Microphone switched to \(AudioWatcher.defaultInputName())")
            }
        }
    }

    private func checkHealth() {
        guard running else { return }
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if self.engine == nil {
                if let b = self.engineBuiltAt, Date().timeIntervalSince(b) > 15 {
                    Log.warn("Mic: engine setup still pending; input may be blocked negotiating")
                }
                return
            }
            let reference = self.lastBufferAt ?? self.engineBuiltAt ?? Date()
            if Date().timeIntervalSince(reference) > 4 {
                Log.warn("Mic: no buffers for 4s on '\(self.currentDevice)'")
                self.scheduleRebuild(reason: "buffers stopped")
            } else if AudioWatcher.defaultInputName() != self.currentDevice {
                self.scheduleRebuild(reason: "default input changed to \(AudioWatcher.defaultInputName())")
            }
        }
    }

    // MARK: Buffers

    private func handle(_ buffer: AVAudioPCMBuffer) {
        let mono = WavReader.monoMix(buffer)
        let rate = buffer.format.sampleRate
        guard !mono.isEmpty, rate > 0 else { return }
        lastBufferAt = Date()
        writerQueue.async { [weak self] in
            guard let self, let writer = self.writer else { return }
            if self.resampler == nil || self.resampler!.inputRate != rate {
                self.resampler = Resampler(inputRate: rate)
            }
            let out = self.resampler!.process(mono)
            self.meter.update(out)
            if self.needsPad {
                self.needsPad = false
                self.padToClock(allowance: Double(out.count) / kTargetSampleRate + 0.15)
            } else {
                // A stall longer than a second is a hole; fill it so later audio stays on the clock.
                let expected = Date().timeIntervalSince(self.startRef) * kTargetSampleRate
                let have = Double(writer.framesWritten + out.count)
                if expected - have > kTargetSampleRate * 1.0 { self.padToClock(allowance: Double(out.count) / kTargetSampleRate + 0.15) }
            }
            writer.append(out)
        }
    }

    /// Pads silence up to wall clock minus `allowance` seconds (audio in flight that is about to be
    /// written). Always on writerQueue.
    private func padToClock(allowance: Double) {
        guard let writer else { return }
        let expected = Int((Date().timeIntervalSince(startRef) - allowance) * kTargetSampleRate)
        let missing = expected - writer.framesWritten
        guard missing > Int(kTargetSampleRate * 0.05) else { return }
        writer.appendSilence(frames: missing)
        paddedSeconds += Double(missing) / kTargetSampleRate
        Log.info(String(format: "Mic: padded %.2fs of silence to stay on the clock", Double(missing) / kTargetSampleRate))
    }
}
