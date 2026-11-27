import os
import QuartzCore

/// Timing marks for `scripts/profile.sh`.
///
/// Each mark is a signpost event with one number. A signpost costs almost nothing when nobody records it,
/// so the marks stay in every build. `log stream --signpost` reads them from outside the app, which the
/// hardened runtime allows; attaching a profiler does not.
enum Perf {
    private static let signposter = OSSignposter(subsystem: "com.maximusregent.hyperspace", category: "perf")

    static var now: CFTimeInterval { CACurrentMediaTime() }

    /// A value with no unit of its own: a count, a direction, a progress.
    static func mark(_ name: StaticString, _ value: Double = 0) {
        signposter.emitEvent(name, "\(value, privacy: .public)")
    }

    /// Milliseconds since `start`.
    static func ms(_ name: StaticString, since start: CFTimeInterval) {
        signposter.emitEvent(name, "\((now - start) * 1000, privacy: .public)")
    }

    /// Microseconds since `start`, for work that takes less than a millisecond.
    static func us(_ name: StaticString, since start: CFTimeInterval) {
        signposter.emitEvent(name, "\((now - start) * 1_000_000, privacy: .public)")
    }
}

extension Perf {
    /// Runs `work` and marks how long it took, in milliseconds.
    static func timed<T>(_ name: StaticString, _ work: () -> T) -> T {
        let start = now
        defer { ms(name, since: start) }
        return work()
    }
}
