import Foundation
import AppKit

/// Decides when a call starts and ends from three signals, none needing a permission:
///  1. CoreAudio says some input device is running.
///  2. NSWorkspace says a known meeting app is running.
///  3. IOKit lists a power assertion named like "... Call in progress".
/// 1 and 2 together, held for debounceSeconds, is the ordinary path. 3 alone is enough.
final class CallDetector {
    struct DetectedCall {
        var app: WatchedApp
        var pid: pid_t
        var reason: String
    }

    var config: Config
    var onCallDetected: ((DetectedCall) -> Void)?
    var onCallEnded: (() -> Void)?
    /// Human-readable status for the menu.
    private(set) var status = "Idle"

    private let watcher: AudioWatcher
    private var timer: Timer?
    private var candidateSince: Date?
    private var candidate: DetectedCall?
    private var activeCall: DetectedCall?
    private var absentSince: Date?
    private var cooldownUntil: Date?
    private var suspended = false

    init(config: Config) {
        self.config = config
        self.watcher = AudioWatcher(ignoredSubstrings: config.ignoredInputDeviceSubstrings)
    }

    func start() {
        watcher.onChange = { [weak self] in DispatchQueue.main.async { self?.evaluate() } }
        watcher.start()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.evaluate() }
        evaluate()
    }

    /// The user declined this call; stay quiet for a while.
    func snooze() {
        cooldownUntil = Date().addingTimeInterval(config.cooldownMinutes * 60)
        candidateSince = nil; candidate = nil
        status = "Snoozed until \(formatTime(cooldownUntil!))"
    }

    /// Called while a recording is running: detection then only watches for the end.
    func markCallActive(_ call: DetectedCall) { activeCall = call; absentSince = nil }
    func markCallInactive() { activeCall = nil; absentSince = nil; candidateSince = nil; candidate = nil }

    // MARK: Evaluation

    func currentSignals() -> (inputRunning: Bool, inputs: [String], apps: [(WatchedApp, pid_t)], callAssertions: [(pid: pid_t, app: NSRunningApplication?, name: String)], micUsers: Set<pid_t>) {
        let input = watcher.anyInputRunning()
        let running = NSWorkspace.shared.runningApplications
        var apps: [(WatchedApp, pid_t)] = []
        for w in config.activeWatchedApps {
            if let r = running.first(where: { $0.bundleIdentifier == w.bundleID }) { apps.append((w, r.processIdentifier)) }
        }
        let snapshot = PowerAssertions.snapshot()
        return (input.running, input.names, apps, PowerAssertions.callAssertions(snapshot), PowerAssertions.microphoneUserPIDs(snapshot))
    }

    /// Whether `pid` is the call's app or one of its helpers. Teams, Zoom and the browsers do their
    /// audio in a child process with its own bundle id, prefixed by the app's; the parent chain is the
    /// fallback for helpers without a bundle.
    private func process(_ pid: pid_t, belongsTo call: DetectedCall) -> Bool {
        if pid == call.pid { return true }
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, bundle.hasPrefix(call.app.bundleID) { return true }
        var p = pid
        for _ in 0..<10 {
            guard let parent = PowerAssertions.parentPID(p), parent > 1 else { return false }
            if parent == call.pid { return true }
            p = parent
        }
        return false
    }

    private func isParley(_ pid: pid_t) -> Bool {
        if pid == getpid() { return true }
        guard let own = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == own
    }

    private func evaluate() {
        let s = currentSignals()
        var detected: DetectedCall?

        // Signal 3 alone.
        for c in s.callAssertions {
            let bundle = c.app?.bundleIdentifier ?? ""
            let app = config.activeWatchedApps.first(where: { bundle.hasPrefix($0.bundleID) })
                ?? WatchedApp(name: c.app?.localizedName ?? PowerAssertions.processName(c.pid), bundleID: bundle)
            detected = DetectedCall(app: app, pid: c.pid, reason: "assertion '\(c.name)'")
            break
        }
        // Signals 1 + 2. A mic held only by Parley itself (a --selftest, a second copy of the app)
        // is not a call; when coreaudiod names no holder at all we cannot tell and trust the device.
        let inputByOthers = s.inputRunning && (s.micUsers.isEmpty || !s.micUsers.allSatisfy(isParley))
        if detected == nil, inputByOthers, let (app, pid) = s.apps.first {
            // Prefer the watched app that coreaudiod says owns an audio context.
            let audioPIDs = PowerAssertions.audioClientPIDs(PowerAssertions.snapshot())
            let owning = s.apps.first(where: { audioPIDs.contains($0.1) }) ?? (app, pid)
            detected = DetectedCall(app: owning.0, pid: owning.1, reason: "input \(s.inputs.joined(separator: ", ")) + \(owning.0.name)")
        }

        if let active = activeCall {
            // Only watch for the end: the app gone, or no audio and no assertion.
            let appStillRunning = NSRunningApplication(processIdentifier: active.pid) != nil
                || s.apps.contains(where: { $0.0.bundleID == active.app.bundleID })
            // Signal 1 is blind here: Parley's own capture keeps the input device "running" for as
            // long as the recording lasts. Ask coreaudiod who holds a microphone context instead and
            // look for the call's app among them. Parley is in that list whenever its mic engine is
            // up, so when it is missing the OS is not reporting resources and the device flag is all
            // there is.
            let others = s.micUsers.filter { !isParley($0) }
            let appUsesMic = s.micUsers.contains(where: isParley)
                ? others.contains(where: { process($0, belongsTo: active) })
                : s.inputRunning
            let stillLive = appStillRunning && (appUsesMic || !s.callAssertions.isEmpty)
            if stillLive { absentSince = nil; status = "Recording \(active.app.name)" }
            else {
                if absentSince == nil {
                    absentSince = Date()
                    Log.info("Call seems over: app running=\(appStillRunning) app on mic=\(appUsesMic) other mic users=\(others.sorted()) assertions=\(s.callAssertions.count); ending in \(Int(config.callEndSeconds))s unless it resumes")
                }
                if Date().timeIntervalSince(absentSince!) >= config.callEndSeconds {
                    Log.info("Call ended: app running=\(appStillRunning) app on mic=\(appUsesMic) assertions=\(s.callAssertions.count)")
                    absentSince = nil
                    onCallEnded?()
                }
            }
            return
        }

        if let until = cooldownUntil {
            if Date() < until {
                if detected == nil { cooldownUntil = nil; status = "Idle" } // call ended, cooldown over
                return
            }
            cooldownUntil = nil
        }

        guard let d = detected else {
            candidateSince = nil; candidate = nil
            status = s.apps.isEmpty ? "Idle" : "Watching \(s.apps.map { $0.0.name }.joined(separator: ", "))"
            return
        }
        let needed = d.reason.hasPrefix("assertion") ? min(2.0, config.debounceSeconds) : config.debounceSeconds
        if candidateSince == nil || candidate?.app.bundleID != d.app.bundleID { candidateSince = Date(); candidate = d }
        let held = Date().timeIntervalSince(candidateSince!)
        status = "Possible call in \(d.app.name) (\(Int(held))s)"
        if held >= needed {
            Log.info("Call detected: \(d.app.name) pid \(d.pid) via \(d.reason)")
            candidateSince = nil; candidate = nil
            onCallDetected?(d)
        }
    }

    private func formatTime(_ d: Date) -> String {
        let f = DateFormatter(); f.timeStyle = .short; return f.string(from: d)
    }
}
