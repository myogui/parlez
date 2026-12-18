import Foundation
import CoreAudio

/// CoreAudio device queries and listeners. Signal 1 of detection is "some input device is running
/// somewhere", which needs no permission.
final class AudioWatcher {
    var onChange: (() -> Void)?
    private var listenedDevices: [AudioObjectID] = []
    private let queue = DispatchQueue(label: "parlez.audiowatcher")
    private var ignored: [String]

    init(ignoredSubstrings: [String]) {
        self.ignored = ignoredSubstrings
    }

    func start() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue) { [weak self] _, _ in
            self?.attachDeviceListeners(); self?.onChange?()
        }
        addr.mSelector = kAudioHardwarePropertyDefaultInputDevice
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue) { [weak self] _, _ in
            self?.onChange?()
        }
        attachDeviceListeners()
    }

    private func attachDeviceListeners() {
        for id in AudioWatcher.inputDevices() where !listenedDevices.contains(id) {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(id, &addr, queue) { [weak self] _, _ in self?.onChange?() }
            listenedDevices.append(id)
        }
    }

    /// True when any real input device reports running, ignoring virtual devices by name.
    func anyInputRunning() -> (running: Bool, names: [String]) {
        var names: [String] = []
        for id in AudioWatcher.inputDevices() {
            let name = AudioWatcher.name(of: id)
            if ignored.contains(where: { name.localizedCaseInsensitiveContains($0) }) { continue }
            if AudioWatcher.isRunningSomewhere(id) { names.append(name) }
        }
        return (!names.isEmpty, names)
    }

    // MARK: Static helpers

    static func allDevices() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func inputDevices() -> [AudioObjectID] {
        allDevices().filter { channelCount($0, scope: kAudioObjectPropertyScopeInput) > 0 }
    }

    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func name(of id: AudioObjectID) -> String {
        stringProperty(id, kAudioObjectPropertyName) ?? "Device \(id)"
    }

    static func uid(of id: AudioObjectID) -> String? {
        stringProperty(id, kAudioDevicePropertyDeviceUID)
    }

    static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let v = value?.takeRetainedValue() else { return nil }
        return v as String
    }

    static func uint32Property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var value: UInt32 = 0
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        (uint32Property(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        guard let v = uint32Property(AudioObjectID(kAudioObjectSystemObject), selector), v != kAudioObjectUnknown else { return nil }
        return v
    }

    static func nominalSampleRate(_ id: AudioObjectID) -> Double? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<Float64>.size)
        var value: Float64 = 0
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func defaultInputName() -> String {
        defaultDevice(kAudioHardwarePropertyDefaultInputDevice).map(name(of:)) ?? "none"
    }
}
