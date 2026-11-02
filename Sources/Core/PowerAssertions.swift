import Foundation
import IOKit.pwr_mgt
import AppKit

/// IOKit power assertions. Two uses:
///  * a conferencing app names an assertion like "Microsoft Teams Call in progress", which on its own
///    proves a call is live;
///  * coreaudiod takes one assertion per active audio context and tags it with AssertionOnBehalfOfPID,
///    which is the only way macOS tells you which process is using the microphone.
struct PowerAssertion {
    var pid: pid_t
    var name: String
    var type: String
    var onBehalfOfPID: pid_t?
    var onBehalfOfName: String?
    /// coreaudiod lists what the context holds: "audio-in", "audio-out", a device UID.
    var resources: [String]
}

enum PowerAssertions {
    static func snapshot() -> [PowerAssertion] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess, let dict = unmanaged?.takeRetainedValue() else {
            return []
        }
        guard let byPID = dict as? [AnyHashable: Any] else { return [] }
        var out: [PowerAssertion] = []
        for (key, value) in byPID {
            let pid: pid_t
            if let n = key as? NSNumber { pid = n.int32Value } else if let s = key as? String, let v = Int32(s) { pid = v } else { continue }
            guard let list = value as? [[String: Any]] else { continue }
            for a in list {
                let name = a[kIOPMAssertionNameKey as String] as? String ?? ""
                let type = a[kIOPMAssertionTypeKey as String] as? String ?? ""
                let behalf = (a["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value
                let behalfName = a["AssertionOnBehalfOfBundleID"] as? String
                let resources = (a["ResourcesUsed"] as? [Any])?.compactMap { $0 as? String } ?? []
                out.append(PowerAssertion(pid: pid, name: name, type: type, onBehalfOfPID: behalf, onBehalfOfName: behalfName, resources: resources))
            }
        }
        return out
    }

    /// Assertions whose name says a call is in progress, mapped to the owning app.
    static func callAssertions(_ snapshot: [PowerAssertion]) -> [(pid: pid_t, app: NSRunningApplication?, name: String)] {
        let needles = ["call in progress", "call is in progress", "in a call", "meeting in progress", "voip call", "on a call"]
        return snapshot.compactMap { a in
            let lower = a.name.lowercased()
            guard needles.contains(where: { lower.contains($0) }) else { return nil }
            let pid = a.onBehalfOfPID ?? a.pid
            return (pid, NSRunningApplication(processIdentifier: pid), a.name)
        }
    }

    /// PIDs that coreaudiod is holding audio contexts for.
    static func audioClientPIDs(_ snapshot: [PowerAssertion]) -> Set<pid_t> {
        var pids = Set<pid_t>()
        for a in snapshot {
            guard let b = a.onBehalfOfPID else { continue }
            if a.name.lowercased().contains("audio") || a.name.lowercased().contains("com.apple.audio") || processName(a.pid) == "coreaudiod" {
                pids.insert(b)
            }
        }
        return pids
    }

    /// PIDs that coreaudiod says hold an input (microphone) context. The device-level "running
    /// somewhere" flag cannot tell Parley's own capture from the call's; this can.
    static func microphoneUserPIDs(_ snapshot: [PowerAssertion]) -> Set<pid_t> {
        var pids = Set<pid_t>()
        for a in snapshot where a.resources.contains("audio-in") {
            if let b = a.onBehalfOfPID { pids.insert(b) }
        }
        return pids
    }

    static func processName(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let n = proc_name(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : ""
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
