import Foundation

/// Which horizontal swipes switch spaces, as set in System Settings > Trackpad > More Gestures >
/// "Swipe between full-screen applications". The app takes over only those swipes, so a three-finger
/// drag or a swipe between pages keeps doing what the user set it to.
enum TrackpadGestures {
    /// The built-in trackpad, then the Magic Trackpad. System Settings writes both.
    private static let domains = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad",
    ]
    /// The value of the swipe keys that means "switch spaces".
    private static let switchesSpaces = 2

    /// Nil when no finger count switches spaces. 3...4 when the settings cannot be read.
    static func spaceSwitchFingers() -> ClosedRange<Int>? {
        let three = value("TrackpadThreeFingerHorizSwipeGesture")
        let four = value("TrackpadFourFingerHorizSwipeGesture")
        guard three != nil || four != nil else { return 3...4 }
        let threeFingerDrag = (value("TrackpadThreeFingerDrag") ?? 0) != 0
        let allowsThree = three == switchesSpaces && !threeFingerDrag
        let allowsFour = four == switchesSpaces
        switch (allowsThree, allowsFour) {
        case (true, true): return 3...4
        case (true, false): return 3...3
        case (false, true): return 4...4
        case (false, false): return nil
        }
    }

    private static func value(_ key: String) -> Int? {
        for domain in domains {
            // Another process writes these, so read the current file and not a cached copy.
            CFPreferencesAppSynchronize(domain as CFString)
            if let number = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? NSNumber {
                return number.intValue
            }
        }
        return nil
    }
}
