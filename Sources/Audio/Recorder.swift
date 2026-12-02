import Foundation

/// Both tracks for one session, started against one wall-clock reference so their timelines agree.
final class Recorder {
    let mic = MicRecorder()
    let tap = ProcessTapRecorder()
    private(set) var startRef = Date()
    private(set) var session: Session?
    var isRecording: Bool { session != nil }
    private var micOn = true
    var onEvent: ((String) -> Void)? {
        didSet { mic.onEvent = onEvent; tap.onEvent = onEvent }
    }

    var elapsed: Double { Date().timeIntervalSince(startRef) }

    /// `mic: false` records the app (or all output) alone, for playback where the mic would only pick
    /// up the same sound again from the speakers.
    func start(session: Session, mic micOn: Bool = true) throws {
        startRef = Date()
        self.session = session
        self.micOn = micOn
        session.startedAt = startRef
        session.save()
        if micOn { try mic.start(url: URL(fileURLWithPath: session.micPath), startRef: startRef) }
        try tap.start(url: URL(fileURLWithPath: session.callPath), bundleID: session.bundleID, startRef: startRef)
        Log.info("Recording started: \(session.directory)")
    }

    /// Stops both tracks off the main thread and reports back on main.
    func stop(_ completion: @escaping (Session) -> Void) {
        guard let s = session else { return }
        session = nil
        let group = DispatchGroup()
        if micOn { group.enter(); mic.stop { group.leave() } }
        group.enter(); tap.stop { group.leave() }
        group.notify(queue: .main) { [self] in
            s.endedAt = Date()
            s.micDeviceChanges = mic.deviceChanges
            s.callTapRebuilds = tap.rebuilds
            s.callDroppedFrames = tap.droppedFrames
            // Both tracks pad from the same reference, so the measured offset is what remains.
            let micLen = WavReader.duration(of: s.micPath) ?? 0
            let callLen = WavReader.duration(of: s.callPath) ?? 0
            s.callOffsetSeconds = 0
            s.set(.recorded)
            Log.info(String(format: "Recording stopped: mic %.1fs (%d device changes, %.1fs padded), call %.1fs (%d rebuilds, %d dropped, %.1fs padded, %.0f Hz)",
                            micLen, mic.deviceChanges, mic.paddedSeconds, callLen, tap.rebuilds, tap.droppedFrames, tap.paddedSeconds, tap.measuredRate))
            completion(s)
        }
    }
}
