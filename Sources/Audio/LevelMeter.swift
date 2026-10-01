import Foundation

/// Running peak with decay, 0...1, safe to update from audio threads and read from the UI.
final class LevelMeter {
    private var lock = os_unfair_lock()
    private var _peak: Float = 0
    private var _overallPeak: Float = 0
    private var lastUpdate = Date()

    func update(_ samples: [Float]) {
        var p: Float = 0
        for s in samples { let a = abs(s); if a > p { p = a } }
        os_unfair_lock_lock(&lock)
        if p > _peak { _peak = p }
        if p > _overallPeak { _overallPeak = p }
        lastUpdate = Date()
        os_unfair_lock_unlock(&lock)
    }

    /// Current level, decaying towards zero between updates.
    var level: Float {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let v = _peak
        _peak *= 0.6
        return min(1, v)
    }

    var overallPeak: Float { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _overallPeak }
}
