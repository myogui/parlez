import Foundation
import CoreAudio
import AVFoundation
import AppKit

/// The "them" track: a CoreAudio process tap over every process belonging to the meeting app, wrapped
/// in a private aggregate device whose main sub-device is the default output.
///
/// Rules that each cost a recording:
///  * `kAudioTapPropertyFormat` lies about the rate (always 48 kHz). The aggregate's stream format lies
///    too. We count frames against the host clock and build the converter from that, keep measuring,
///    and require two consecutive windows to agree before switching.
///  * Buffers arrive interleaved or planar depending on the device behind the aggregate. Read the
///    layout, never assume it.
///  * The IOProc must not allocate or block: samples go to a ring buffer, a timer drains it.
///  * HAL teardown deadlocks against a blocked main thread; all HAL calls run on `queue`, and the wav
///    is closed before them.
///  * A tap bound to processes that restart goes quiet with no error. We watch the process set and the
///    data flow and rebuild the Core Audio side without touching the file.
final class ProcessTapRecorder {
    let meter = LevelMeter()
    private(set) var rebuilds = 0
    private(set) var paddedSeconds = 0.0
    private(set) var measuredRate: Double = 0
    var droppedFrames: Int { ring.dropped }
    var onEvent: ((String) -> Void)?

    private let queue = DispatchQueue(label: "parley.tap")
    private let ioQueue = DispatchQueue(label: "parley.tap.io", qos: .userInteractive)
    private let ring = RingBuffer(capacity: 96_000 * 30)
    private let scratchCapacity = 32_768
    private let scratch: UnsafeMutablePointer<Float>
    private var writer: WavWriter?
    private var resampler: Resampler?
    private var startRef = Date()
    private var running = false
    private var needsPad = true

    private var bundleID = ""
    private var tappedObjects: [AudioObjectID] = []
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var drainTimer: DispatchSourceTimer?
    private var tick = 0
    private var builtAt: Date?
    private var lastDataAt: Date?
    private var nominalRate: Double = 48_000

    // Shared with the IOProc, guarded by ioLock.
    private var ioLock = os_unfair_lock()
    private var ioFramesBeforeLast: UInt64 = 0
    private var ioFrames: UInt64 = 0
    private var ioLastHost: UInt64 = 0
    private var ioCallbacks: UInt64 = 0

    // Rate measurement windows.
    private var windowFrames: UInt64 = 0
    private var windowHost: UInt64 = 0
    private var candidateRate: Double = 0
    private var candidateHits = 0
    private static let standardRates: [Double] = [8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000]
    private static let timebase: Double = {
        var tb = mach_timebase_info(); mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9  // seconds per host tick
    }()

    init() {
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
    }
    deinit { scratch.deallocate() }

    var seconds: Double { queue.sync { writer?.seconds ?? 0 } }

    /// Bundle id that taps everything the Mac plays, except Parley: a recap, a video, a browser tab.
    static let allOutput = "*"

    func start(url: URL, bundleID: String, startRef: Date) throws {
        writer = try WavWriter(url: url)
        self.bundleID = bundleID
        self.startRef = startRef
        running = true
        needsPad = true
        queue.async { [weak self] in
            guard let self else { return }
            self.buildTap()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25)
            t.setEventHandler { [weak self] in self?.onTick() }
            t.resume()
            self.drainTimer = t
        }
    }

    func stop(_ completion: @escaping () -> Void) {
        running = false
        queue.async { [weak self] in
            guard let self else { completion(); return }
            self.drainTimer?.cancel(); self.drainTimer = nil
            if self.resampler == nil { self.adoptRate(self.nominalRate, why: "fallback at stop") }
            self.drain()
            self.padToClock(allowance: 0)
            // Close the file before any HAL call: AudioDeviceStop can wait on coreaudiod.
            self.writer?.close()
            self.tearDownHAL()
            if self.ring.dropped > 0 { Log.warn("Tap: dropped \(self.ring.dropped) frames in total") }
            completion()
        }
    }

    // MARK: Process discovery

    /// Audio process objects belonging to the app: same bundle prefix, or descended from one of its PIDs.
    /// For `allOutput`, Parley's own objects: the ones the global tap leaves out.
    func processObjects() -> [AudioObjectID] {
        let own = bundleID == ProcessTapRecorder.allOutput
        // "pid:1234" taps one process by PID (used by --taptest for afplay, which has no bundle id).
        let byPID = bundleID.hasPrefix("pid:") ? pid_t(bundleID.dropFirst(4)) : nil
        let rootPIDs: Set<pid_t> = byPID.map { [$0] } ?? Set(NSWorkspace.shared.runningApplications
            .filter { ($0.bundleIdentifier ?? "").hasPrefix(bundleID) }
            .map { $0.processIdentifier })
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var objs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objs) == noErr else { return [] }
        var out: [AudioObjectID] = []
        for o in objs {
            let bundle = AudioWatcher.stringProperty(o, kAudioProcessPropertyBundleID) ?? ""
            let pid = pid_t(bitPattern: AudioWatcher.uint32Property(o, kAudioProcessPropertyPID) ?? 0)
            if own { if pid == getpid() { out.append(o) }; continue }
            var matches = byPID == nil && !bundleID.isEmpty && bundle.hasPrefix(bundleID)
            if !matches, pid > 0 {
                var p: pid_t? = pid
                var hops = 0
                while let cur = p, cur > 1, hops < 6 {
                    if rootPIDs.contains(cur) { matches = true; break }
                    p = PowerAssertions.parentPID(cur); hops += 1
                }
            }
            if matches { out.append(o) }
        }
        return out.sorted()
    }

    // MARK: Build / teardown (always on `queue`)

    private func buildTap() {
        guard running else { return }
        let objs = processObjects()
        let global = bundleID == ProcessTapRecorder.allOutput
        guard global || !objs.isEmpty else {
            Log.warn("Tap: no audio processes found for \(bundleID); will retry")
            tappedObjects = []
            return
        }
        let desc = global ? CATapDescription(stereoGlobalTapButExcludeProcesses: objs) : CATapDescription(stereoMixdownOfProcesses: objs)
        desc.isPrivate = true
        desc.muteBehavior = CATapMuteBehavior(rawValue: 0)!   // CATapUnmuted: muting would stop the user hearing the call
        desc.name = "Parley tap"
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(desc, &tap)
        guard status == noErr, tap != kAudioObjectUnknown else {
            Log.error("Tap: AudioHardwareCreateProcessTap failed (\(status)); check System Audio Recording permission")
            onEvent?("App audio tap failed (\(status))")
            return
        }
        tapID = tap

        // Reported for the log only. It says 48 kHz whatever the hardware does.
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &asbdSize, &asbd) == noErr {
            let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            if !isFloat || asbd.mBitsPerChannel != 32 { Log.error("Tap: unexpected sample format flags=\(asbd.mFormatFlags) bits=\(asbd.mBitsPerChannel)") }
            nominalRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
        }

        guard let outDev = AudioWatcher.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
              let outUID = AudioWatcher.uid(of: outDev) else {
            Log.error("Tap: no default output device"); tearDownHAL(); return
        }
        let outRate = AudioWatcher.nominalSampleRate(outDev) ?? 0
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "com.parley.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceNameKey: "Parley capture",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &agg)
        guard status == noErr, agg != kAudioObjectUnknown else {
            Log.error("Tap: AudioHardwareCreateAggregateDevice failed (\(status))"); tearDownHAL(); return
        }
        aggregateID = agg

        os_unfair_lock_lock(&ioLock)
        ioFrames = 0; ioFramesBeforeLast = 0; ioLastHost = 0; ioCallbacks = 0
        os_unfair_lock_unlock(&ioLock)
        windowFrames = 0; windowHost = 0; candidateRate = 0; candidateHits = 0

        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, ioQueue) { [weak self] _, inData, inTime, _, _ in
            self?.ioProc(inData, inTime)
        }
        guard status == noErr, let proc else {
            Log.error("Tap: AudioDeviceCreateIOProcIDWithBlock failed (\(status))"); tearDownHAL(); return
        }
        procID = proc
        status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else {
            Log.error("Tap: AudioDeviceStart failed (\(status))"); tearDownHAL(); return
        }
        tappedObjects = objs
        builtAt = Date()
        lastDataAt = nil
        let names = objs.map { "\(AudioWatcher.stringProperty($0, kAudioProcessPropertyBundleID) ?? "?")" }
        Log.info(String(format: "Tap: running over %d process(es) [%@]; tap says %.0f Hz, output '%@' says %.0f Hz. Measuring.",
                        objs.count, names.joined(separator: ", "), nominalRate, AudioWatcher.name(of: outDev), outRate))
    }

    private func tearDownHAL() {
        if aggregateID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func rebuild(reason: String) {
        guard running else { return }
        rebuilds += 1
        Log.info("Tap: rebuilding (\(reason)), rebuild #\(rebuilds)")
        drain()
        tearDownHAL()
        needsPad = true
        resampler = nil
        buildTap()
    }

    // MARK: IOProc (ioQueue, must not allocate or block)

    private func ioProc(_ inData: UnsafePointer<AudioBufferList>, _ inTime: UnsafePointer<AudioTimeStamp>) {
        let frames = ring.writeMixdown(inData, scratch: scratch, scratchCapacity: scratchCapacity)
        os_unfair_lock_lock(&ioLock)
        ioFramesBeforeLast = ioFrames
        ioFrames += UInt64(frames)
        ioLastHost = inTime.pointee.mHostTime
        ioCallbacks += 1
        os_unfair_lock_unlock(&ioLock)
    }

    // MARK: Timer (queue)

    private func onTick() {
        guard running else { return }
        tick += 1
        measureRate()
        drain()
        if tick % 12 == 0 { checkHealth() }
    }

    private func measureRate() {
        os_unfair_lock_lock(&ioLock)
        let frames = ioFramesBeforeLast, host = ioLastHost, callbacks = ioCallbacks
        os_unfair_lock_unlock(&ioLock)
        guard callbacks > 1, host > 0 else { return }
        if windowHost == 0 { windowHost = host; windowFrames = frames; return }
        let seconds = Double(host &- windowHost) * ProcessTapRecorder.timebase
        guard seconds >= 1.0 else { return }
        let raw = Double(frames - windowFrames) / seconds
        windowHost = host; windowFrames = frames
        // Snap to a standard rate; anything else is a bursty window, not a rate.
        guard let snapped = ProcessTapRecorder.standardRates.first(where: { abs(raw - $0) / $0 < 0.025 }) else {
            candidateHits = 0
            if resampler == nil, let b = builtAt, Date().timeIntervalSince(b) > 3 {
                adoptRate(nominalRate, why: String(format: "measurement inconclusive (%.0f Hz raw)", raw))
            }
            return
        }
        if resampler == nil { adoptRate(snapped, why: String(format: "measured %.0f Hz", raw)); return }
        if snapped == measuredRate { candidateHits = 0; return }
        if snapped == candidateRate { candidateHits += 1 } else { candidateRate = snapped; candidateHits = 1 }
        if candidateHits >= 2 {
            adoptRate(snapped, why: String(format: "two windows measured %.0f Hz", raw))
            onEvent?("Call audio now at \(Int(snapped)) Hz")
            candidateHits = 0
        }
    }

    private func adoptRate(_ rate: Double, why: String) {
        measuredRate = rate
        resampler = Resampler(inputRate: rate)
        Log.info("Tap: converter built for \(Int(rate)) Hz -> 16000 Hz (\(why))")
    }

    private func drain() {
        guard let writer else { return }
        // Hold the first second in the ring until the clock says what rate it is.
        guard let resampler else { return }
        let samples = ring.readAll()
        guard !samples.isEmpty else { return }
        lastDataAt = Date()
        let out = resampler.process(samples)
        meter.update(out)
        let inFlight = Double(out.count) / kTargetSampleRate
        if needsPad {
            needsPad = false
            padToClock(allowance: inFlight + 0.1)
        } else {
            let expected = Date().timeIntervalSince(startRef) * kTargetSampleRate
            if expected - Double(writer.framesWritten + out.count) > kTargetSampleRate * 1.5 { padToClock(allowance: inFlight + 0.1) }
        }
        writer.append(out)
    }

    /// Pads to wall clock minus audio already drained and waiting (`allowance`), so the padding never
    /// lands on top of the moment that audio belongs to.
    private func padToClock(allowance: Double) {
        guard let writer else { return }
        let expected = Int((Date().timeIntervalSince(startRef) - allowance) * kTargetSampleRate)
        let missing = expected - writer.framesWritten
        guard missing > Int(kTargetSampleRate * 0.05) else { return }
        writer.appendSilence(frames: missing)
        paddedSeconds += Double(missing) / kTargetSampleRate
        Log.info(String(format: "Tap: padded %.2fs of silence into the app audio track", Double(missing) / kTargetSampleRate))
    }

    private func checkHealth() {
        let objs = processObjects()
        if tapID == kAudioObjectUnknown {
            if !objs.isEmpty { rebuild(reason: "processes appeared") }
            return
        }
        if objs != tappedObjects {
            rebuild(reason: "process set changed \(tappedObjects.count) -> \(objs.count)")
            return
        }
        // An idle app produces no callbacks at all, which is normal. A dead tap is one that stays silent
        // while coreaudiod says the app is playing.
        let appPlaying = tappedObjects.contains { (AudioWatcher.uint32Property($0, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0 }
        let reference = lastDataAt ?? builtAt ?? Date()
        if appPlaying, Date().timeIntervalSince(reference) > 6 {
            rebuild(reason: "app is playing but no buffers for 6s")
        }
    }
}
