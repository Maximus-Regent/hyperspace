import Foundation
import Observation

/// What the app can do right now, for the settings window. `AppDelegate.evaluate` is the only writer.
///
/// The values change only when they differ, so a poll every 2 s does not redraw the window.
/// `@Observable`, like `AppSettings`: the views hold it as a plain property and redraw only for what they read.
@Observable final class AppStatus {
    static let shared = AppStatus()

    private(set) var hasAccessibility = false
    private(set) var hasScreenRecording = false
    private(set) var hasTrackpad = true
    private(set) var spacesAvailable = true
    private(set) var gestureFilterRunning = true
    /// True when the custom transition is on and every part it needs works.
    private(set) var isActive = false
    private(set) var opensAtLogin = false

    /// Actions the window asks the app delegate for.
    @ObservationIgnored var relaunch: () -> Void = {}
    @ObservationIgnored var captureSpaces: () -> Void = {}
    @ObservationIgnored var setOpensAtLogin: (Bool) -> Void = { _ in }
    /// Reads the permissions and the devices again now, instead of at the next poll.
    @ObservationIgnored var refresh: () -> Void = {}
    /// Takes a picture of every space for the setup. The answer is false when the visit could not start or
    /// did not get every space.
    @ObservationIgnored var captureForSetup: (@escaping (Bool) -> Void) -> Void = { $0(false) }

    var needsPermissions: Bool { !hasAccessibility || !hasScreenRecording }

    /// Why the app is not active although a custom transition is chosen, or nil.
    var blocker: String? {
        if needsPermissions { return "Waiting for permissions" }
        if !hasTrackpad { return "No trackpad found" }
        if !spacesAvailable { return "Spaces API unavailable on this macOS" }
        if !gestureFilterRunning { return "Gesture filter could not start" }
        return nil
    }

    func update(
        accessibility: Bool, screenRecording: Bool, trackpad: Bool, spaces: Bool,
        gestureFilter: Bool, active: Bool, opensAtLogin: Bool
    ) {
        set(\.hasAccessibility, accessibility)
        set(\.hasScreenRecording, screenRecording)
        set(\.hasTrackpad, trackpad)
        set(\.spacesAvailable, spaces)
        set(\.gestureFilterRunning, gestureFilter)
        set(\.isActive, active)
        set(\.opensAtLogin, opensAtLogin)
    }

    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppStatus, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }
}
