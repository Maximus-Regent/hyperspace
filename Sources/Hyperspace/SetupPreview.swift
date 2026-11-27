#if DEBUG
import AppKit

/// Shows the setup window with made-up state, for screenshots. See `--preview-setup` in main.swift.
enum SetupPreview {
    private static let controller = SetupWindowController()

    static func run(step: SetupStep) -> Never {
        let env = ProcessInfo.processInfo.environment
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if let look = env["HS_LOOK"] { app.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua) }
        AppStatus.shared.update(
            accessibility: env["HS_AX"] == "1", screenRecording: env["HS_SR"] == "1",
            trackpad: env["HS_TRACKPAD"] != "0", spaces: true, gestureFilter: true,
            active: env["HS_SR"] == "1", opensAtLogin: true
        )
        SetupProgress.shared.askedForScreenRecording = env["HS_ASKED"] == "1"
        if let transition = env["HS_STYLE"].flatMap(TransitionStyle.init(rawValue:)) {
            AppSettings.shared.transition = transition
        }
        AppStatus.shared.captureForSetup = { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { done(true) }
        }
        SwipeTrial.previewState = env["HS_TRY"]
        controller.show(from: step)
        app.run()
        exit(0)
    }
}
#endif
