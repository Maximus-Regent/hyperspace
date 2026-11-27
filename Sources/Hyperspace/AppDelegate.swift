import AppKit
import ApplicationServices
import CDockSwipe
import os
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    private static let loginItemSetUpKey = "loginItemSetUp"

    private var statusItem: NSStatusItem?
    private let controller = TransitionController()
    private var permissionTimer: Timer?

    private let settings = AppSettings.shared
    private let settingsWindow = SettingsWindowController()
    private let setupWindow = SetupWindowController()
    private let setup = SetupProgress.shared
    private var coach: NSPopover?
    private let status = AppStatus.shared
    private var hasAccessibility = false
    private var hasScreenRecording = false
    private var tapInstalled = false
    private var keyTapInstalled = false
    private var hasTrackpad = false

    private let log = Logger(subsystem: "com.maximusregent.hyperspace", category: "state")
    private var lastStatus = ""
    private var didCaptureSpaces = false
    private var captureAttempts = 0
    /// Accessibility was on at the last evaluation. When it comes back after it was taken away, the taps
    /// made before are dead: macOS does not deliver to them again.
    private var hadAccessibility = false
    /// The kind of image the spaces were captured as: with the Dock in it, or without.
    private var capturedWithDock: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        settings.onActivationChange = { [weak self] in
            DispatchQueue.main.async { self?.evaluate() }
        }

        setUpStatusItem()
        status.relaunch = { [weak self] in self?.relaunch() }
        status.captureSpaces = { [weak self] in self?.captureSpaces() }
        status.setOpensAtLogin = { [weak self] enabled in
            self?.setOpensAtLogin(enabled)
            self?.evaluate()
        }
        status.refresh = { [weak self] in self?.evaluate() }
        status.captureForSetup = { [weak self] done in self?.captureForSetup(done) }
        setupWindow.onClose = { [weak self] finished in self?.setupDidClose(finished: finished) }

        // Someone who used an earlier version is set up already.
        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.loginItemSetUpKey)
        if firstLaunch {
            // Saved now, so a relaunch in the middle of the setup does not take this user for an old one.
            setup.recordStart()
        } else if !setup.hasRecord {
            setup.isComplete = true
        }
        let showsSetup = !setup.isComplete || CommandLine.arguments.contains("--setup")

        // Open at login is on by default. This runs one time, so a later choice in the menu stays.
        if firstLaunch {
            UserDefaults.standard.set(true, forKey: Self.loginItemSetUpKey)
            setOpensAtLogin(true)
        }
        log.notice("opens at login: \(self.opensAtLogin)")

        controller.hideMenuBarIcon = { [weak self] screen in
            self?.hideIconForLoader(on: screen)
        }
        controller.showMenuBarIcon = { [weak self] in
            self?.statusItem?.button?.alphaValue = 1
        }

        SpaceShortcuts.onStep = { [weak self] step in
            self?.controller.keyboardStep(step)
        }

        MultitouchMonitor.shared.onFrame = { [weak self] frame in
            self?.controller.handle(frame)
        }
        MultitouchMonitor.shared.onRestart = { [weak self] in
            self?.controller.inputWasReset()
        }
        MultitouchMonitor.shared.onDevicesChanged = { [weak self] in
            guard let self else { return }
            self.hasTrackpad = MultitouchMonitor.shared.start()
            self.evaluate()
        }
        hasTrackpad = MultitouchMonitor.shared.start()
        MultitouchMonitor.shared.watchDevices()

        // Both prompts appear one time. The timer below sees the result. The setup asks for them itself,
        // each with its reason, when the user gets to them.
        if !showsSetup {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
            if !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
            }
        }

        if showsSetup {
            setupWindow.show(from: setup.isComplete ? .welcome : nil)
        }
        evaluate()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        // The permissions and the keyboard shortcuts change in System Settings. See `updatePolling`.
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(frontAppChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
    }

    /// Turns the transition on only when every part it needs works. If not, the system swipe stays as it is.
    private func evaluate() {
        hasAccessibility = AXIsProcessTrusted()
        let screenRecording = CGPreflightScreenCaptureAccess()
        if screenRecording, !hasScreenRecording {
            controller.prewarm()
        }
        hasScreenRecording = screenRecording

        if hasAccessibility, !hadAccessibility, tapInstalled || keyTapInstalled {
            // Taken away and given again: make new taps.
            log.notice("accessibility came back, installing the event taps again")
            ds_tap_remove()
            ds_keys_remove()
        }
        hadAccessibility = hasAccessibility
        tapInstalled = ds_tap_is_alive()
        keyTapInstalled = ds_keys_is_alive()
        if hasAccessibility, !tapInstalled {
            tapInstalled = ds_tap_install()
        }
        if hasAccessibility, !keyTapInstalled {
            keyTapInstalled = SpaceShortcuts.install()
            if !keyTapInstalled { log.notice("keyboard tap could not be installed") }
        }
        if !hasTrackpad {
            hasTrackpad = MultitouchMonitor.shared.start()
        }
        controller.swipeFingers = TrackpadGestures.spaceSwitchFingers()

        let active = settings.transition.isCustom && hasAccessibility && hasScreenRecording && tapInstalled && hasTrackpad
            && Spaces.isAvailable
        let summary = "active=\(active) transition=\(settings.transition.rawValue) accessibility=\(hasAccessibility) "
            + "screenRecording=\(hasScreenRecording) tap=\(tapInstalled) trackpad=\(hasTrackpad) spaces=\(Spaces.isAvailable)"
        if summary != lastStatus {
            lastStatus = summary
            log.notice("\(summary, privacy: .public)")
        }

        controller.isEnabled = active
        MultitouchMonitor.shared.setDeliveryEnabled(active && controller.swipeFingers != nil)
        // Off and Instant draw nothing, so they keep no images.
        controller.drawsTransitions = active && settings.transition.isDrawn
        // The images of the other spaces are of the wrong kind after this setting changes. Capture them again.
        if capturedWithDock != settings.dockMovesWithSpace {
            capturedWithDock = settings.dockMovesWithSpace
            didCaptureSpaces = false
        }
        // Instant draws nothing and needs no images. They are taken when a drawn transition is chosen.
        // While the setup is open, it takes the pictures itself, after it says what is about to happen.
        if active, settings.transition.isDrawn, !didCaptureSpaces, Config.captureSpacesAtLaunch, !setupWindow.isOpen {
            didCaptureSpaces = true
            captureAttempts = 0
            captureSpacesAtLaunch()
        }
        ds_tap_set_suppress(active)
        // The keyboard shortcuts get the same transition as the swipe. Read again each time: the user can
        // change the shortcuts in System Settings.
        SpaceShortcuts.update(enabled: active && keyTapInstalled)
        statusItem?.button?.appearsDisabled = !active
        status.update(
            accessibility: hasAccessibility, screenRecording: hasScreenRecording, trackpad: hasTrackpad,
            spaces: Spaces.isAvailable, gestureFilter: !hasAccessibility || tapInstalled, active: active,
            opensAtLogin: opensAtLogin
        )
        if let statusItem, statusItem.isVisible != settings.showsMenuBarIcon {
            statusItem.isVisible = settings.showsMenuBarIcon
        }
        updatePolling()
    }

    /// The visit of all spaces cannot start during a swipe. Try again a few times, then leave it to the
    /// swipes themselves, which capture each space they reach.
    private func captureSpacesAtLaunch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.controller.isEnabled, self.settings.transition.isDrawn else {
                self?.didCaptureSpaces = false
                return
            }
            if !self.controller.captureAllSpaces() {
                self.captureAttempts += 1
                if self.captureAttempts < 5 {
                    self.captureSpacesAtLaunch()
                }
            }
        }
    }

    private static let systemSettingsBundleID = "com.apple.systempreferences"

    /// True when no part waits for the user or for a device, so nothing can change without a notice.
    private var isFullySetUp: Bool {
        hasAccessibility && hasScreenRecording && tapInstalled && keyTapInstalled && hasTrackpad
    }

    /// `evaluate` runs every 2 s only while its result can change with no notice to the app:
    /// - a part is missing (a permission not given yet, no trackpad found, a tap not installed);
    /// - System Settings is in front, where the user gives and takes away the permissions and changes
    ///   the keyboard shortcuts.
    /// At all other times the app has no timer. A change of the app's own settings, a wake, a change of
    /// the displays and the menu call `evaluate` directly.
    private func updatePolling() {
        let settingsInFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.systemSettingsBundleID
        // A missing permission or System Settings in front: the user is about to change something, so look
        // often. A missing trackpad comes with a notice (`watchDevices`), and a key tap that cannot be made
        // now will rarely work in 2 s: look rarely, so a Mac with no trackpad does not poll all day.
        let interval: TimeInterval? = (!hasAccessibility || !hasScreenRecording || settingsInFront) ? 2
            : (isFullySetUp ? nil : 30)
        if permissionTimer?.timeInterval != interval {
            permissionTimer?.invalidate()
            permissionTimer = nil
            if let interval {
                let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.evaluate() }
                timer.tolerance = interval / 4
                RunLoop.main.add(timer, forMode: .common)
                permissionTimer = timer
            }
        }
    }

    @objc private func frontAppChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier == Self.systemSettingsBundleID else { return }
        // To the front: the timer starts. Away from the front: one last read of what the user changed.
        evaluate()
    }

    @objc private func didWake() {
        // The contact callbacks can stop after sleep. `start` registers again only when a device is not
        // running or the devices changed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.hasTrackpad = MultitouchMonitor.shared.start()
            self.evaluate()
        }
    }

    @objc private func screensChanged() {
        // A display change does not change the trackpads: `watchDevices` reports those.
        controller.displaysChanged()
        evaluate()
    }

    // MARK: - Menu

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = MenuBarIcon.image()
        }
        let menu = NSMenu()
        // The items say themselves when they can be used. With this on, AppKit would enable every item
        // that has a target and an action, whatever `isEnabled` says.
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.isVisible = settings.showsMenuBarIcon
        statusItem = item
    }

    /// The user opened the app again while it runs: from Spotlight, Finder or Launchpad. This is the way
    /// to the settings when the icon is hidden, and it does the same when the icon is there.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if setup.isComplete {
            settingsWindow.show()
        } else {
            setupWindow.show()
        }
        return false
    }

    // MARK: - Setup

    func popoverDidClose(_ notification: Notification) {
        coach = nil
    }

    @objc private func openSetup() {
        setupWindow.show()
    }

    /// The pictures of every space, for the step of the setup that says so first.
    private func captureForSetup(_ done: @escaping (Bool) -> Void) {
        evaluate()
        let started = controller.captureAllSpaces { [weak self] complete in
            if complete { self?.didCaptureSpaces = true }
            done(complete)
        }
        if !started { done(false) }
    }

    private func setupDidClose(finished: Bool) {
        // No visit of all spaces now: it would freeze the screen below the popover. Each swipe captures
        // the spaces it reaches, and Recapture is in the menu.
        didCaptureSpaces = true
        evaluate()
        // Where the app went: it has no window and no Dock icon, only the icon in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.showCoach(finished: finished)
        }
    }

    private func showCoach(finished: Bool) {
        // Not when the icon is hidden, or behind the notch where there is no room for it.
        guard settings.showsMenuBarIcon, let button = statusItem?.button, let window = button.window,
              window.occlusionState.contains(.visible)
        else { return }
        coach?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        // A transient popover closes on a click elsewhere only while its app is active.
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController = NSHostingController(rootView: CoachView(finished: finished) { [weak self] in
            self?.coach?.close()
        })
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        coach = popover
    }

    /// Hides the icon and gives its place on `screen`, for the loader on the cover of the visit of all
    /// spaces. `nil`, and the icon stays, when the icon is not on that screen or the menu bar is not shown.
    private func hideIconForLoader(on screen: NSScreen) -> Overlay.Loader? {
        guard settings.showsMenuBarIcon, let button = statusItem?.button, let window = button.window,
              window.occlusionState.contains(.visible)
        else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard screen.frame.contains(frame) else { return nil }
        // The menu bar is light or dark with the wallpaper, and the icon is the opposite. So is the loader.
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let alpha: CGFloat = button.appearsDisabled ? 0.35 : 1
        button.alphaValue = 0
        return Overlay.Loader(frame: frame, color: CGColor(gray: dark ? 1 : 0, alpha: alpha))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        evaluate()
        menu.removeAllItems()

        menu.addItem(.sectionHeader(title: statusTitle))

        let enabled = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        enabled.target = self
        enabled.state = settings.transition.isCustom ? .on : .off
        menu.addItem(enabled)

        // Quick switching, without the window.
        let transitions = NSMenu()
        for style in TransitionStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(chooseTransition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.transition == style ? .on : .off
            item.toolTip = style.detail
            transitions.addItem(item)
        }
        let transitionItem = NSMenuItem(title: "Transition", action: nil, keyEquivalent: "")
        transitionItem.submenu = transitions
        menu.addItem(transitionItem)

        let open = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        open.target = self
        menu.addItem(open)
        if !setup.isComplete {
            menu.addItem(actionItem("Continue Setup…", #selector(openSetup)))
        }
        menu.addItem(.separator())

        let capture = actionItem("Recapture All Spaces", #selector(captureSpaces))
        capture.isEnabled = controller.drawsTransitions
        menu.addItem(capture)

        let login = actionItem("Open at Login", #selector(toggleOpensAtLogin))
        login.state = opensAtLogin ? .on : .off
        menu.addItem(login)

        menu.addItem(actionItem("Hide from Menu Bar…", #selector(hideFromMenuBar)))

        var problems: [NSMenuItem] = []
        if !hasAccessibility {
            problems.append(actionItem("Allow Accessibility Access…", #selector(openAccessibilitySettings)))
        }
        if !hasScreenRecording {
            problems.append(actionItem("Allow Screen Recording…", #selector(openScreenRecordingSettings)))
        }
        if !hasTrackpad {
            problems.append(infoItem("No trackpad found"))
        }
        if !Spaces.isAvailable {
            problems.append(infoItem("Space list is not available on this macOS version"))
        }
        if hasAccessibility, !tapInstalled {
            problems.append(infoItem("Could not start the gesture filter"))
        }
        if !problems.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Needs Attention"))
            problems.forEach(menu.addItem)
            if !hasAccessibility || !hasScreenRecording {
                menu.addItem(actionItem("Relaunch Hyperspace", #selector(relaunch)))
            }
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Hyperspace", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    /// The first line of the menu: what the app is doing right now.
    private var statusTitle: String {
        if !settings.transition.isCustom { return "Hyperspace · Off" }
        if controller.isEnabled { return "Hyperspace · \(settings.transition.title)" }
        return "Hyperspace · \(status.blocker ?? "Starting…")"
    }

    @objc private func chooseTransition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = TransitionStyle(rawValue: raw) else { return }
        settings.transition = style
        evaluate()
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func toggleEnabled() {
        settings.transition = settings.transition.isCustom ? .system : settings.lastCustomTransition
        evaluate()
    }

    private var opensAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                // macOS can ask the user to allow it first. The switch would only flip back with no word.
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log.error("open at login: \(error.localizedDescription, privacy: .public)")
        }
    }

    @objc private func toggleOpensAtLogin() {
        setOpensAtLogin(!opensAtLogin)
    }

    /// Asks first: with no icon there is no menu, so the user must know the way back before it goes.
    @objc private func hideFromMenuBar() {
        let alert = NSAlert()
        alert.messageText = "Hide Hyperspace from the menu bar?"
        alert.informativeText = "Hyperspace stays on. To get to its settings, open Hyperspace again "
            + "from Spotlight or the Applications folder. “Show in menu bar” there brings the icon back."
        alert.addButton(withTitle: "Hide")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // The observer of the settings takes the icon away. See `evaluate`.
        settings.showsMenuBarIcon = false
    }

    @objc private func captureSpaces() {
        // After the menu has closed, so it is not in the frozen image.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.controller.captureAllSpaces(again: true)
        }
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    @objc private func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    @objc private func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Screen Recording access applies only after a new launch.
    @objc private func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        // Without this the new instance sees this one, takes itself for a duplicate, and exits.
        configuration.arguments = ["--replace"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                // Quit only when the new instance runs. If it did not open, this one keeps working.
                guard let app, error == nil, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                    self?.log.error("relaunch failed: \(error?.localizedDescription ?? "no new instance", privacy: .public)")
                    let alert = NSAlert()
                    alert.messageText = "Hyperspace couldn’t relaunch"
                    alert.informativeText = error?.localizedDescription ?? "Quit Hyperspace and open it again."
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }
}
