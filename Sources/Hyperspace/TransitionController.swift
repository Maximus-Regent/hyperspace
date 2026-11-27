import AppKit
import QuartzCore
import CDockSwipe
import os

private let log = Logger(subsystem: "com.maximusregent.hyperspace", category: "spaces")

/// Connects the gesture to the overlay and to the real space switch.
///
/// `progress` is measured from the space the Dock will show when everything settles:
/// 0 is that space, +1 the space to its right, -1 the space to its left.
/// When a swipe commits, the real switch is posted at once below the overlay,
/// the base moves to the new space, and the spring always runs to 0.
///
/// A press of the keyboard shortcut is a swipe that commits at once. A press during a transition moves
/// the base again and keeps the position and the speed of the picture, so the picture turns around from
/// where it is. The Dock gets one switch at a time: see `pumpDock`.
final class TransitionController {
    private enum Phase {
        case idle
        /// Fingers control `progress`.
        case dragging
        /// The spring runs to 0.
        case settling
        /// At rest on a snapshot, waiting for the live desktop below to be ready.
        case holding
        /// Fade from the snapshot to the live desktop.
        case revealing
        /// Visiting every space behind a frozen image of the screen, to capture it.
        case touring
    }

    /// Set to false to make every gesture callback do nothing.
    var isEnabled = false {
        didSet {
            if !isEnabled, oldValue { abort() }
        }
    }

    /// True while a transition that is drawn from images is chosen and the app is active. When it turns
    /// false the images go, so Off and Instant keep no full-screen images in memory; when it turns true
    /// they are made again.
    var drawsTransitions = false {
        didSet {
            guard drawsTransitions != oldValue else { return }
            if drawsTransitions {
                // Build the panel before the first gesture. Off and Instant need no window or layers.
                _ = overlay
                prewarm()
            } else {
                releaseImages()
            }
        }
    }

    /// The finger counts that switch spaces. See `TrackpadGestures`.
    var swipeFingers: ClosedRange<Int>? {
        get { recognizer.fingerRange }
        set {
            guard newValue != recognizer.fingerRange else { return }
            if waitingForLayout || phase == .dragging || instantSwipeActive { abort() }
            recognizer.fingerRange = newValue
        }
    }

    private var preparedOverlay: Overlay?
    private var overlayIsVisible: Bool { preparedOverlay?.isVisible == true }
    private var overlay: Overlay {
        if let preparedOverlay { return preparedOverlay }
        let overlay = Overlay()
        preparedOverlay = overlay
        return overlay
    }
    private let snapshotter = Snapshotter()
    private let recognizer = SwipeRecognizer()

    private enum Input {
        case touch(TouchFrame)
        case key(Int, CFTimeInterval)
    }
    private var bufferedFrameTime: CFTimeInterval?
    private var inputDeadline: Timer?
    private var waitingForLayout: Bool { inputDeadline != nil }
    private var inputToken = 0
    private var pendingInputs: [Input] = []
    private var dockReadToken = 0
    private var readingDock = false
    private var nextDockRead: CFTimeInterval = 0
    private var pumpWaitStart: CFTimeInterval = 0

    private var phase = Phase.idle
    private var layout: SpaceLayout?
    private var baseIndex = 0
    /// The space the Dock was last sent to. Not `baseIndex` while a switch still waits for the Dock.
    private var dockIndex = 0
    /// When the last switch was posted in this transition. 0: none yet.
    private var dockPostTime: CFTimeInterval = 0
    /// The release that waits for the snapshot is a press of the keyboard shortcut.
    private var keyPending = false
    private var progress: CGFloat = 0
    private var velocity: CGFloat = 0
    private var dragOrigin: CGFloat = 0
    private var signedTravel = Config.travelPerTrackpadWidth

    // For `Perf`: when the fingers came down, when the swipe got a direction, when the picture was let go,
    // and when the check of the live desktop began. 0: not in this gesture.
    private var armTime: CFTimeInterval = 0
    private var beginTime: CFTimeInterval = 0
    private var releaseTime: CFTimeInterval = 0
    private var liveCheckTime: CFTimeInterval = 0
    private var liveReadyTime: CFTimeInterval = 0
    private var sampleCount = 0
    private var departureID: UInt64?

    // Snapshot of the current space for the gesture in progress.
    private var captureToken = 0
    private var captureStarted: CFTimeInterval = 0
    private var captureFinished = false
    private var captureFailed = false
    /// A release that arrived before the snapshot.
    private var pendingRelease: (target: Int, velocity: CGFloat)?

    /// The image of the current space has no Dock in it, so the overlay goes below the real Dock.
    /// It comes from the capture and not from the setting: the capture can fail to leave the Dock out.
    private var overlayIsBelowDock = false

    /// An image is of one space on one display. With "Displays have separate Spaces" off, every display
    /// shows the same spaces, and each display has its own picture of them.
    private struct ImageKey: Hashable {
        let display: CGDirectDisplayID
        let space: UInt64
    }

    /// Full images, for the spaces near the current one. A space is in `cache` or in `packed`, not in both.
    private var cache: [ImageKey: Snapshot] = [:]
    /// Compressed images, for the spaces that are too far away to show. See `Config.fullImageRadius`.
    private var packed: [ImageKey: PackedSnapshot] = [:]
    /// Every image in `cache` or `packed`, oldest first.
    private var cacheOrder: [ImageKey] = []
    private var packing: Set<ImageKey> = []
    private var unpacking: Set<ImageKey> = []
    /// Images that did not compress well enough. They are not tried again until they are replaced.
    private var incompressible: Set<ImageKey> = []
    private static let packQueue = DispatchQueue(label: "com.maximusregent.hyperspace.pack", qos: .utility, autoreleaseFrequency: .workItem)
    private static let unpackQueue = DispatchQueue(label: "com.maximusregent.hyperspace.unpack", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private var wallpapers: [CGDirectDisplayID: Snapshot] = [:]
    /// Counts the changes of the displays, so a picture made for the displays before a change is not kept.
    private var wallpaperGeneration = 0
    /// Displays whose desktop picture is being made, or could not be made (it is in a folder the app may
    /// not read, for example). Neither is tried again until the displays change.
    private var wallpapersLoading: Set<CGDirectDisplayID> = []
    private var wallpapersFailed: Set<CGDirectDisplayID> = []
    private var knownSpaces: [String: [UInt64]] = [:]

    /// The visit of all spaces freezes the screen below a picture of it. A loader on that picture, where
    /// the menu bar icon is, shows that the app is at work. The real icon cannot do this: it is below the cover.
    ///
    /// `hideMenuBarIcon` is called before the picture for the cover is taken. It hides the icon, so the
    /// picture has an empty place for the loader, and returns that place. `nil`: no loader on this screen.
    var hideMenuBarIcon: ((NSScreen) -> Overlay.Loader?)?
    /// Called when the cover is on screen and hides the menu bar, and when a visit stops for any reason.
    var showMenuBarIcon: (() -> Void)?
    /// How long the menu bar needs to draw without the icon before the picture is taken.
    private static let iconHideTime = 0.08

    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var phaseStart: CFTimeInterval = 0
    private var lastFrameTime: CFTimeInterval = 0
    private var watchdog: Timer?
    /// Removes the overlay if a transition does not end. See `startOverlayGuard`.
    private var overlayGuard: Timer?
    /// When the picture last started to move to rest by itself (settling, holding, revealing).
    private var restStart: CFTimeInterval = 0

    /// The Dock reports intermediate state for a moment after a synthetic swipe, so our own
    /// count is the truth during that time. A swipe past the last space can wedge the Dock.
    private var lastSwitch: (displayUUID: String, spaceIDs: [UInt64], index: Int, time: CFTimeInterval)?
    private var didSwitch = false

    // The wait for a stable live desktop before the fade.
    private var stabilityToken = 0
    private var stabilityStarted = false
    /// The live desktop below shows the new space and has stopped changing.
    private var liveReady = false
    /// The overlay is removed in one step at the end, with no fade. See `Overlay.canFadeOut`.
    private var revealIsCut = false
    private var lastSample: [UInt8]?
    private var refreshToken = 0


    /// Space indexes still to visit, in order. The last one is the space the visit started on.
    /// A swipe in the Instant transition is in progress, and it has already switched (or cannot).
    private var instantSwipeActive = false
    private var instantSwipeFired = false
    /// The space the Instant swipe started on, the direction of its first movement (+1 or -1),
    /// and the number of spaces it has gone since, with a sign.
    private var instantOrigin = 0
    private var instantDirection = 0
    private var instantSteps = 0
    /// Keeps the Dock going to the space the swipe asked for, one step at a time, also after the fingers lift.
    private var instantPump: Timer?

    private var tourRoute: [Int] = []
    /// For the visit in progress. See `captureAllSpaces`.
    private var visitCompletion: ((Bool) -> Void)?
    private var tourToken = 0
    /// The kind of image this visit makes: with the Dock in it, or without.
    private var tourIncludesDock = true
    /// A small copy of the desktop the visit started on. The cover goes away only when the live desktop
    /// looks like this again.
    private var tourOriginSample: [UInt8]?

    init() {
        recognizer.onArm = { [weak self] in self?.arm() }
        recognizer.onBegin = { [weak self] in self?.begin() }
        recognizer.onChange = { [weak self] dx in self?.change(dx) }
        recognizer.onEnd = { [weak self] velocity, cancelled in self?.end(velocity: velocity, cancelled: cancelled) }
    }

    func handle(_ frame: TouchFrame) {
        guard isEnabled, phase != .touring else { return }
        if waitingForLayout { buffer(.touch(frame)); return }
        recognizer.handle(frame)
    }

    /// A release or a second key can arrive during the first layout read. Keep their order.
    private func buffer(_ input: Input) {
        guard pendingInputs.count < 128 else { abort(); return }
        pendingInputs.append(input)
    }

    private func cancelInputRead() {
        inputToken += 1
        inputDeadline?.invalidate()
        inputDeadline = nil
        pendingInputs.removeAll()
    }

    private func readInputLayout(_ use: @escaping (SpaceLayout?, Bool) -> Void) {
        guard let screen = NSScreen.underCursor else { use(nil, false); return }
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in self?.abort() }
        inputDeadline = timer
        RunLoop.main.add(timer, forMode: .common)
        inputToken += 1
        let token = inputToken
        let number = preparedOverlay?.windowNumber
        Spaces.readLayout(for: screen, checkingWindow: number) { [weak self] live, memberships in
            guard let self, self.waitingForLayout, token == self.inputToken else { return }
            let inputs = self.pendingInputs
            self.pendingInputs.removeAll()
            self.inputDeadline?.invalidate()
            self.inputDeadline = nil
            if let live, let panel = self.preparedOverlay, number == panel.windowNumber {
                panel.ensureOnAllDesktops(live.desktopIDs, memberships: memberships)
            }
            let adjusted = self.adjustedLayout(live)
            use(adjusted, live != nil && adjusted?.currentIndex == live?.currentIndex)
            for input in inputs {
                switch input {
                case .touch(let frame):
                    self.bufferedFrameTime = frame.received
                    self.handle(frame)
                    self.bufferedFrameTime = nil
                case .key(let direction, let time): self.keyboardStep(direction, received: time)
                }
            }
        }
    }

    func prewarm() {
        guard drawsTransitions else { return }
        snapshotter.refreshDisplays { [weak self] in
            // The first capture after launch is slower than the ones after it. Take it now and throw it
            // away, so the first swipe does not pay for it. A swipe that starts during it shares its result.
            guard let self, self.drawsTransitions, self.phase == .idle, !self.waitingForLayout,
                  let screen = NSScreen.main else { return }
            let token = self.captureToken
            Spaces.readLayout(for: screen) { [weak self] layout, _ in
                guard let self, let layout, self.drawsTransitions, token == self.captureToken,
                      self.phase == .idle, !self.overlayIsVisible else { return }
                self.snapshotter.capture(
                    screen: screen, includeDock: AppSettings.shared.dockMovesWithSpace,
                    spaceID: layout.spaceIDs[layout.currentIndex]
                ) { _ in }
            }
        }
        prepareWallpapers()
    }

    func displaysChanged() {
        if waitingForLayout { abort() }
        // A transition on a display that is gone, or that changed size, has a display link that no longer
        // ticks and a picture of the wrong size. It cannot finish, so end it now.
        if phase != .idle || overlayIsVisible || instantSwipeActive {
            let screenStillThere = layout.map { layout in
                NSScreen.screens.contains { $0.displayID == layout.displayID && $0.frame == layout.screen.frame }
            } ?? false
            if !screenStillThere {
                log.notice("displays changed during a transition, ending it")
                abort()
            }
        }
        wallpapers.removeAll()
        wallpapersLoading.removeAll()
        wallpapersFailed.removeAll()
        wallpaperGeneration += 1
        if phase == .idle {
            captureToken += 1
            refreshToken += 1
            if !instantSwipeActive, instantPump == nil { layout = nil }
            forgetAllImages()
        }
        guard drawsTransitions else { return }
        snapshotter.refreshDisplays()
        prepareWallpapers()
    }

    /// Drops every image and every picture, and makes any work in flight throw its result away.
    private func releaseImages() {
        if waitingForLayout || phase != .idle || overlayIsVisible { abort() }
        preparedOverlay = nil
        forgetAllImages()
        wallpapers.removeAll()
        wallpapersLoading.removeAll()
        wallpaperGeneration += 1
        refreshToken += 1
        captureToken += 1
        log.notice("released all images")
    }

    /// Makes the desktop picture of each display now, off the main thread. A swipe to a space with no
    /// image shows that picture, and making it in the swipe stops the main thread for more than 0.1 s.
    private func prepareWallpapers() {
        guard drawsTransitions else { return }
        let generation = wallpaperGeneration
        for screen in NSScreen.screens {
            let displayID = screen.displayID
            guard wallpapers[displayID] == nil, !wallpapersLoading.contains(displayID),
                  !wallpapersFailed.contains(displayID)
            else { continue }
            wallpapersLoading.insert(displayID)
            snapshotter.wallpaper(for: screen) { [weak self] snapshot in
                // The displays changed during the work, or the images were released.
                guard let self, generation == self.wallpaperGeneration else { return }
                self.wallpapersLoading.remove(displayID)
                if let snapshot {
                    self.wallpapers[displayID] = snapshot
                } else {
                    self.wallpapersFailed.insert(displayID)
                    log.notice("no desktop picture for display \(displayID): spaces with no image show a placeholder")
                }
            }
        }
    }

    // MARK: - Gesture

    private var isInstant: Bool {
        AppSettings.shared.transition == .instant
    }

    private func arm() {
        // Instant draws nothing, so it needs no image.
        guard Config.captureOnTouchDown, !isInstant, phase == .idle, !overlayIsVisible else { return }
        armTime = bufferedFrameTime ?? Perf.now
        Perf.mark("gesture.arm")
        prepare()
    }

    private func begin() {
        beginTime = bufferedFrameTime ?? Perf.now
        Perf.mark("gesture.begin", overlayIsVisible ? 2 : (isInstant ? 1 : 0))
        // One gesture uses one scrolling direction. Read the system preference again for the next gesture.
        let natural = (UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool) ?? true
        signedTravel = natural ? -Config.travelPerTrackpadWidth : Config.travelPerTrackpadWidth
        if isInstant, phase == .idle, !overlayIsVisible {
            if instantPump == nil {
                // Only the list of spaces is needed, to know if there is a space in that direction.
                readInputLayout { [weak self] live, _ in
                    guard let self else { return }
                    self.layout = live
                    self.setBase(live?.currentIndex ?? 0)
                    self.beginInstant()
                }
            } else {
                beginInstant()
            }
            return
        }

        let now = CACurrentMediaTime()
        lastFrameTime = now
        startWatchdog()

        if overlayIsVisible {
            // Catch the transition in flight and continue from where it is.
            log.notice("begin: caught the overlay in phase \(String(describing: self.phase), privacy: .public) at progress \(self.progress)")
            stopLink()
            stabilityToken += 1
            stabilityStarted = false
            liveReady = false
            overlay.alpha = 1
            pendingRelease = nil
            keyPending = false
            dragOrigin = progress
            velocity = 0
            phase = .dragging
            return
        }

        if layout == nil || now - captureStarted > Config.snapshotMaxAge {
            prepare { [weak self] in self?.beginDrag() }
        } else {
            beginDrag()
        }
    }

    private func beginInstant() {
        instantOrigin = baseIndex
        instantDirection = 0
        instantSteps = 0
        instantSwipeActive = layout != nil
        instantSwipeFired = false
        if instantSwipeActive {
            lastFrameTime = CACurrentMediaTime()
            startWatchdog()
        }
    }

    private func beginDrag() {
        guard layout != nil else {
            // No space information: leave the gesture alone.
            stopWatchdog()
            recognizer.reset()
            return
        }

        progress = 0
        velocity = 0
        dragOrigin = 0
        didSwitch = false
        pendingRelease = nil
        keyPending = false
        phase = .dragging
        if captureFinished, !captureFailed {
            present()
        }
    }

    // MARK: - Keyboard

    /// A press of the shortcut for the space to the left (-1) or to the right (+1).
    func keyboardStep(_ direction: Int, received: CFTimeInterval = Perf.now) {
        guard isEnabled, direction != 0 else { return }
        if waitingForLayout { buffer(.key(direction, received)); return }
        Perf.mark("key", Double(direction))
        if phase == .idle, !overlayIsVisible {
            armTime = received
            beginTime = armTime
            releaseTime = armTime
        }

        if isInstant {
            guard phase == .idle, !overlayIsVisible, !instantSwipeActive else { return }
            if instantPump == nil {
                readInputLayout { [weak self] live, _ in
                    guard let self, let live else { return }
                    self.layout = live
                    self.setBase(live.currentIndex)
                    self.stepInstant(direction)
                }
            } else {
                stepInstant(direction)
            }
            return
        }

        switch phase {
        case .touring:
            return

        case .dragging:
            // Fingers have the transition. Only a press that still waits for its snapshot takes one more.
            guard keyPending, let release = pendingRelease, let layout,
                  layout.spaceIDs.indices.contains(baseIndex + release.target + direction)
            else { return }
            pendingRelease = (release.target + direction, 0)

        case .idle:
            guard !overlayIsVisible else { return }
            if layout == nil || CACurrentMediaTime() - captureStarted > Config.snapshotMaxAge {
                prepare { [weak self] in self?.startKey(direction) }
            } else {
                startKey(direction)
            }

        case .settling, .holding, .revealing:
            guard let layout, layout.spaceIDs.indices.contains(baseIndex + direction) else { return }
            // Catch the transition in flight. The picture stays where it is and keeps its speed:
            // only the place where it comes to rest changes.
            log.notice("key: direction \(direction) in phase \(String(describing: self.phase), privacy: .public) at progress \(self.progress) velocity \(self.velocity)")
            overlay.alpha = 1
            commit(target: direction, velocity: velocity)
        }
    }

    private func stepInstant(_ direction: Int) {
        guard let layout else { return }
        baseIndex = min(max(baseIndex + direction, 0), layout.spaceIDs.count - 1)
        startDockPump()
    }

    private func startKey(_ direction: Int) {
        guard let layout, layout.spaceIDs.indices.contains(baseIndex + direction) else {
            // No space in that direction, or no space information.
            captureToken += 1
            reset()
            return
        }
        log.notice("key: start, direction \(direction)")
        progress = 0
        velocity = 0
        dragOrigin = 0
        didSwitch = false
        phase = .dragging
        keyPending = true
        pendingRelease = (direction, 0)
        if captureFinished {
            captureDidFinish()
        } else {
            switchWithoutOverlayIfLate()
        }
    }

    /// A release can come before the snapshot. When the snapshot takes too long, switch with no transition.
    private func switchWithoutOverlayIfLate() {
        let token = captureToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.captureToken == token, let release = self.pendingRelease else { return }
            self.pendingRelease = nil
            self.captureToken += 1
            self.switchWithoutOverlay(release.target)
        }
    }

    private func change(_ dx: CGFloat) {
        if instantSwipeActive {
            lastFrameTime = CACurrentMediaTime()
            instantChange(progress(forFingerTravel: dx))
            return
        }
        guard phase == .dragging, pendingRelease == nil else { return }
        let now = CACurrentMediaTime()
        lastFrameTime = now
        var raw = dragOrigin + progress(forFingerTravel: dx)

        // With a high sensitivity one drag can pass several spaces. Each time the fingers have crossed a
        // whole space, that space becomes the one the transition is measured from, and the Dock is sent
        // there below the overlay. The drag then goes on to the next space, or back again.
        let crossed = Int(raw.rounded(.towardZero))
        if crossed != 0, overlayIsVisible {
            let before = baseIndex
            progress = raw
            retarget(by: crossed)
            let moved = CGFloat(baseIndex - before)
            dragOrigin -= moved
            raw -= moved
        } else {
            pumpDock()
        }

        progress = constrain(raw)
        if overlayIsVisible {
            overlay.render(progress: progress)
        }
    }

    private func end(velocity fingerVelocity: CGFloat, cancelled: Bool) {
        if instantSwipeActive {
            instantSwipeActive = false
            stopWatchdog()
            finishInstantIfDone()
            return
        }
        guard phase == .dragging, pendingRelease == nil else { return }
        stopWatchdog()

        let releaseVelocity = progress(forFingerTravel: fingerVelocity)
        let target = cancelled ? 0 : self.target(for: progress, velocity: releaseVelocity)
        releaseTime = bufferedFrameTime ?? Perf.now
        Perf.mark("gesture.release", Double(target))
        log.notice("end: progress \(self.progress) velocity \(releaseVelocity) target \(target) cancelled \(cancelled) fingers \(self.recognizer.lastFingerCount) rejected \(self.recognizer.rejectedInGesture) overlay \(self.overlayIsVisible) captureFinished \(self.captureFinished) captureFailed \(self.captureFailed)")

        if overlayIsVisible {
            commit(target: target, velocity: releaseVelocity)
        } else if target == 0 {
            // Nothing was shown and nothing changes.
            reset()
        } else if captureFinished {
            // The snapshot failed. Switch with no transition instead of doing nothing.
            switchWithoutOverlay(target)
        } else {
            // A very fast flick can end before the snapshot arrives. Run the animation when it does.
            pendingRelease = (target, releaseVelocity)
            switchWithoutOverlayIfLate()
        }
    }

    // MARK: - Instant

    /// How far the fingers must come back past a step before that step is undone, in spaces.
    /// Without it, fingers that rest on the line between two steps would switch back and forth.
    private static let instantBackMargin: CGFloat = 0.15

    /// `travel` is how far the fingers have moved since the swipe started, in spaces, with the swipe
    /// sensitivity in it. The first movement switches one space at once. After that, each further whole
    /// space of travel switches one more, as a scroll does, and travel back undoes them.
    /// At normal sensitivity a full trackpad width is under one space, so one swipe is one space.
    private func instantChange(_ travel: CGFloat) {
        guard let layout else { return }
        if !instantSwipeFired {
            guard travel != 0 else { return }
            instantSwipeFired = true
            instantDirection = travel > 0 ? 1 : -1
        }
        // In the direction of the first movement. The first step is there at no travel at all.
        let forward = travel * CGFloat(instantDirection) + 1
        var steps = instantSteps * instantDirection
        while forward >= CGFloat(steps + 1) { steps += 1 }
        while forward < CGFloat(steps) - Self.instantBackMargin { steps -= 1 }

        let wanted = min(max(instantOrigin + steps * instantDirection, 0), layout.spaceIDs.count - 1)
        // At the first or the last space the count stops too, so the way back starts at once.
        instantSteps = wanted - instantOrigin
        guard wanted != baseIndex else { return }
        baseIndex = wanted
        startDockPump()
    }

    /// The pump sleeps once the Dock has caught up. The fingers can ask for another step until they lift.
    private func finishInstantIfDone() {
        guard dockIndex == baseIndex || layout == nil || phase != .idle else { return }
        instantPump?.invalidate()
        instantPump = nil
        if !instantSwipeActive, phase == .idle, !overlayIsVisible {
            layout = nil
        }
    }

    private func target(for progress: CGFloat, velocity: CGFloat) -> Int {
        var target = 0
        if progress > Config.commitThreshold, hasNext {
            target = 1
        } else if progress < -Config.commitThreshold, hasPrevious {
            target = -1
        }

        if velocity > Config.flickVelocity {
            if target == -1 {
                target = 0
            } else if progress > Config.flickMinProgress, hasNext {
                target = 1
            }
        } else if velocity < -Config.flickVelocity {
            if target == 1 {
                target = 0
            } else if progress < -Config.flickMinProgress, hasPrevious {
                target = -1
            }
        }
        return target
    }

    private func commit(target: Int, velocity releaseVelocity: CGFloat) {
        // A press of the shortcut during a snap starts the next one here.
        if target != 0 {
            retarget(by: target)
        }
        velocity = min(max(releaseVelocity, -TransitionMath.maxReleaseVelocity), TransitionMath.maxReleaseVelocity)
        stabilityToken += 1
        stabilityStarted = false
        liveReady = false
        phase = .settling
        restStart = CACurrentMediaTime()
        startLink()
    }

    /// Goes to the space `target` steps from the base with no picture: all of the steps, one at a time.
    private func switchWithoutOverlay(_ target: Int) {
        log.notice("switch with no overlay, target \(target)")
        guard target != 0, let layout else {
            reset()
            return
        }
        let destination = min(max(baseIndex + target, 0), layout.spaceIDs.count - 1)
        let dockAt = dockIndex
        reset()
        // `reset` forgets the space list. The pump needs it until the Dock has arrived.
        self.layout = layout
        baseIndex = destination
        dockIndex = dockAt
        dockPostTime = 0
        startDockPump()
    }

    /// Sends the Dock to `baseIndex` one step at a time, with no picture, then forgets the space list.
    private func startDockPump() {
        pumpDock()
        if instantPump == nil, dockIndex != baseIndex {
            // The Dock takes one step at a time. This sends the next one when the step before is done.
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.pumpDock()
                self.finishInstantIfDone()
            }
            RunLoop.main.add(timer, forMode: .common)
            instantPump = timer
        }
        finishInstantIfDone()
    }

    /// Sets the space the transition is measured from, when the Dock is at rest on that space.
    private func setBase(_ index: Int) {
        invalidateDockRead()
        departureID = nil
        baseIndex = index
        dockIndex = index
        dockPostTime = 0
    }

    private var limit: CGFloat { CGFloat(Overlay.reach) }

    /// Moves the place where the transition comes to rest by a number of spaces. The picture does not move.
    private func retarget(by requested: Int) {
        guard let layout else { return }
        let destination = min(max(baseIndex + requested, 0), layout.spaceIDs.count - 1)
        let steps = destination - baseIndex
        guard steps != 0 else {
            pumpDock()
            return
        }
        baseIndex = destination
        unpackNearImages()
        // There is a picture for `limit` spaces to each side. More than that is rare, and the picture jumps.
        progress = min(max(progress - CGFloat(steps), -limit), limit)
        didSwitch = true
        pumpDock()
        // The screens get new images and new positions. Both must reach the display in the
        // same frame: new images in the old positions show the wrong desktop for one frame.
        CATransaction.begin()
        assignCards()
        overlay.render(progress: progress)
        CATransaction.commit()
    }

    /// Sends the Dock one space closer to `baseIndex`, when it has finished the step before.
    ///
    /// The picture is free of the Dock: it turns around at once. The Dock is not: a swipe that is posted
    /// while the Dock is busy with another one can be lost. So the Dock gets one at a time, below the overlay.
    private func pumpDock() {
        guard let layout, dockIndex != baseIndex else { pumpWaitStart = 0; return }
        let requested = Perf.now
        if pumpWaitStart == 0 { pumpWaitStart = requested }
        if requested - pumpWaitStart > 1.2 {
            // A lost reply must also stop an Instant pump, which has no overlay watchdog.
            followDock(at: dockIndex)
            return
        }
        guard let token = startDockRead() else { return }
        let window = overlayIsVisible ? preparedOverlay?.windowNumber : nil
        Spaces.readLayout(for: layout.screen, previous: layout, checkingWindow: window) { [weak self] live, memberships in
            guard let self, self.finishDockRead(token), self.dockIndex != self.baseIndex else { return }
            // The main queue may have been blocked since the reply. Read again before posting.
            guard Perf.now - requested < 0.05 else { return }
            guard let live, live.spaceIDs == layout.spaceIDs else {
                self.followDock(at: self.dockIndex)
                return
            }
            if live.currentIndex != self.dockIndex {
                // A quick second gesture can start while the Dock still reports the space before it.
                var posted = self.dockPostTime
                if let last = self.lastSwitch, last.displayUUID == layout.displayUUID,
                   last.spaceIDs == layout.spaceIDs, last.index == self.dockIndex {
                    posted = last.time
                }
                guard CACurrentMediaTime() - posted > 1 else { return }
                self.followDock(at: live.currentIndex)
                return
            }
            if let window, let panel = self.preparedOverlay, panel.windowNumber == window {
                panel.ensureOnAllDesktops(live.desktopIDs, memberships: memberships)
            }
            let direction = self.baseIndex > self.dockIndex ? 1 : -1
            if !self.postSwitch(direction, live: live) { self.followDock(at: self.dockIndex) }
            if self.instantPump != nil { self.finishInstantIfDone() }
        }
    }

    private func startDockRead() -> Int? {
        let now = CACurrentMediaTime()
        guard !readingDock, now >= nextDockRead else { return nil }
        readingDock = true
        nextDockRead = now + 1.0 / 30
        return dockReadToken
    }

    private func finishDockRead(_ token: Int) -> Bool {
        guard token == dockReadToken else { return false }
        readingDock = false
        return true
    }

    private func invalidateDockRead() {
        dockReadToken += 1
        readingDock = false
        nextDockRead = 0
        pumpWaitStart = 0
    }

    /// The Dock cannot go where the picture goes. Makes the picture go where the Dock is.
    private func followDock(at actual: Int) {
        let moved = baseIndex - actual
        setBase(actual)
        guard moved != 0 else { return }
        unpackNearImages()
        progress = min(max(progress + CGFloat(moved), -limit), limit)
        if overlayIsVisible {
            CATransaction.begin()
            assignCards()
            overlay.render(progress: progress)
            CATransaction.commit()
        }
        if phase == .holding || phase == .revealing {
            // The picture is not at rest now.
            stabilityToken += 1
            stabilityStarted = false
            liveReady = false
            overlay.alpha = 1
            phase = .settling
            restStart = CACurrentMediaTime()
        }
    }

    /// Makes the Dock switch one space now, from the space it was last sent to, with no animation of its own.
    private func postSwitch(_ target: Int, live: SpaceLayout?) -> Bool {
        guard let layout, layout.spaceIDs.indices.contains(dockIndex + target) else { return false }
        // A swipe past the last space can wedge the Dock. If a desktop was added or removed since this
        // gesture read the list, our index is not safe: do not switch.
        guard let live, live.spaceIDs == layout.spaceIDs else {
            log.notice("the list of spaces changed during a gesture, no switch")
            return false
        }
        if phase == .touring, overlayIsVisible, overlay.ensureOnAllDesktops(layout.desktopIDs) {
            log.notice("replaced the overlay window at the switch: it was not on every desktop")
        }
        guard ds_post_switch(target > 0 ? DSDirectionRight : DSDirectionLeft) else { return false }
        departureID = layout.spaceIDs[dockIndex]
        dockIndex += target
        Perf.mark("dock.post", Double(target))
        dockPostTime = CACurrentMediaTime()
        invalidateDockRead()
        lastSwitch = (layout.displayUUID, layout.spaceIDs, dockIndex, dockPostTime)
        return true
    }

    // MARK: - Snapshot

    /// Reads the space list and starts the snapshot of the current space.
    private func prepare(then ready: (() -> Void)? = nil) {
        // A switch with no picture can still be sending the Dock its steps. This gesture starts from where
        // the Dock was last sent, and the pump must not forget the space list in the middle of it.
        instantPump?.invalidate()
        instantPump = nil
        refreshToken += 1
        captureToken += 1
        captureFinished = false
        captureFailed = false
        invalidateDockRead()
        layout = nil
        readInputLayout { [weak self] live, confirmed in
            guard let self else { return }
            self.layout = live
            if let live { self.prepareCapture(live, confirmed: confirmed) }
            ready?()
        }
    }

    private func prepareCapture(_ layout: SpaceLayout, confirmed: Bool) {
        setBase(layout.currentIndex)
        unpackNearImages()
        captureStarted = CACurrentMediaTime()

        let token = captureToken
        let spaceID = layout.spaceIDs[baseIndex]
        let key = ImageKey(display: layout.displayID, space: spaceID)
        let includeDock = AppSettings.shared.dockMovesWithSpace
        if let fresh = cache[key], fresh.includesDock == includeDock,
           captureStarted - fresh.capturedAt <= Config.snapshotMaxAge {
            // The age is measured from capture, even if several touches share this image.
            Perf.ms("capture.reused", since: fresh.capturedAt)
            captureStarted = fresh.capturedAt
            overlayIsBelowDock = !fresh.includesDock
            captureFinished = true
            return
        }
        let captureTime = Perf.now
        snapshotter.capture(
            screen: layout.screen, includeDock: includeDock, spaceID: spaceID
        ) { [weak self] snapshot in
            Perf.ms(snapshot == nil ? "capture.failed" : "capture", since: captureTime)
            guard let self, token == self.captureToken else { return }
            // The image is of this space only if the space is still on screen. If it is not, the picture
            // would show one desktop and land on another: switch with no picture instead.
            // The Dock can still report the previous space after our own switch. Such an image can
            // draw the transition but cannot confirm that a later switch has landed.
            func finish(_ accepted: Snapshot?, verified: Bool = false) {
                guard token == self.captureToken else { return }
                if var accepted {
                    accepted.verifiedSpace = verified
                    self.overlayIsBelowDock = !accepted.includesDock
                    self.store(accepted, for: key, in: layout)
                }
                self.captureFinished = true
                self.captureFailed = accepted == nil
                self.captureDidFinish()
            }
            if snapshot != nil, confirmed {
                Spaces.readCurrentSpace(in: layout) { id in finish(id == spaceID ? snapshot : nil, verified: id == spaceID) }
            } else {
                finish(snapshot)
            }
        }
    }

    private func captureDidFinish() {
        guard phase == .dragging, !overlayIsVisible else { return }
        if !captureFailed {
            present()
        }
        guard let release = pendingRelease else { return }
        pendingRelease = nil
        if overlayIsVisible {
            commit(target: release.target, velocity: release.velocity)
        } else {
            switchWithoutOverlay(release.target)
        }
    }

    private func currentLayout() -> SpaceLayout? {
        NSScreen.underCursor.flatMap { adjustedLayout(Spaces.layout(for: $0)) }
    }

    private func adjustedLayout(_ live: SpaceLayout?) -> SpaceLayout? {
        guard var layout = live else { return nil }
        if let lastSwitch,
           lastSwitch.displayUUID == layout.displayUUID,
           lastSwitch.spaceIDs == layout.spaceIDs,
           CACurrentMediaTime() - lastSwitch.time < 1.0,
           layout.spaceIDs.indices.contains(lastSwitch.index) {
            layout.currentIndex = lastSwitch.index
        }
        forgetRemovedSpaces(layout)
        return layout
    }

    /// Drops the images of spaces that are gone, so a removed desktop does not keep its memory.
    private func forgetRemovedSpaces(_ layout: SpaceLayout) {
        defer { knownSpaces[layout.displayUUID] = layout.spaceIDs }
        guard let before = knownSpaces[layout.displayUUID], before != layout.spaceIDs else { return }
        let removed = Set(before).subtracting(layout.spaceIDs)
        for key in cacheOrder where removed.contains(key.space) {
            cache[key] = nil
            packed[key] = nil
            incompressible.remove(key)
        }
        cacheOrder.removeAll { removed.contains($0.space) }
        log.notice("spaces changed: \(before.count) to \(layout.spaceIDs.count), \(removed.count) removed")
    }

    private func store(_ snapshot: Snapshot, for key: ImageKey, in layout: SpaceLayout) {
        cache[key] = snapshot
        // The new image replaces the old one in each form.
        packed[key] = nil
        incompressible.remove(key)
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        evictOldImages(keeping: key, near: layout, index: layout.currentIndex)
    }

    /// Drops the oldest images until there are at most `Config.snapshotCacheLimit` of them and they take
    /// at most `Config.snapshotMemoryBudget` bytes. The count alone is not a limit: on a 5K display 16 full
    /// images are more than 700 MB, and photos as desktop pictures barely compress.
    /// The image just stored and the images that can show in the current transition stay.
    private func evictOldImages(keeping newest: ImageKey, near lastLayout: SpaceLayout, index lastIndex: Int) {
        var bytes = imageBytes()
        guard cacheOrder.count > Config.snapshotCacheLimit || bytes > Config.snapshotMemoryBudget else { return }
        // A background unpack can finish after the transition has let go of its layout.
        let current = layout ?? lastLayout
        let centre = layout == nil ? lastIndex : baseIndex
        var protected: Set<ImageKey> = [newest]
        for index in max(centre - Overlay.reach, 0)...min(centre + Overlay.reach, current.spaceIDs.count - 1) {
            protected.insert(ImageKey(display: current.displayID, space: current.spaceIDs[index]))
        }
        var index = 0
        while index < cacheOrder.count,
              cacheOrder.count > Config.snapshotCacheLimit || bytes > Config.snapshotMemoryBudget {
            let key = cacheOrder[index]
            if protected.contains(key) {
                index += 1
                continue
            }
            bytes -= Self.bytes(of: key, cache: cache, packed: packed)
            cacheOrder.remove(at: index)
            cache[key] = nil
            packed[key] = nil
            incompressible.remove(key)
        }
    }

    private func imageBytes() -> Int {
        cacheOrder.reduce(0) { $0 + Self.bytes(of: $1, cache: cache, packed: packed) }
    }

    private static func bytes(of key: ImageKey, cache: [ImageKey: Snapshot], packed: [ImageKey: PackedSnapshot]) -> Int {
        if let snapshot = cache[key] { return snapshot.byteCount }
        return packed[key]?.byteCount ?? 0
    }

    private func forgetAllImages() {
        cache.removeAll()
        packed.removeAll()
        cacheOrder.removeAll()
        incompressible.removeAll()
    }

    /// The kind of image we have of a space: with the Dock in it, or without. Nil when we have none.
    private func imageIncludesDock(_ key: ImageKey) -> Bool? {
        cache[key]?.includesDock ?? packed[key]?.includesDock
    }

    // MARK: - Memory

    /// Compresses the images of the spaces that are far from the current one, a moment after a transition,
    /// when nothing moves. A new swipe cancels it.
    private func packFarImages(_ token: Int) {
        if cache.count <= 2 * Config.fullImageRadius + 1 {
            // Even a short row has far spaces when the current desktop is at one end.
            guard let layout, layout.spaceIDs.indices.contains(where: { index in
                guard abs(index - baseIndex) > Config.fullImageRadius else { return false }
                let key = ImageKey(display: layout.displayID, space: layout.spaceIDs[index])
                return cache[key] != nil && !incompressible.contains(key)
            }) else { return }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, token == self.refreshToken, self.phase == .idle, !self.overlayIsVisible else { return }
            var candidates: [ImageKey] = []
            let displays = Set(self.cache.keys.lazy.filter { !self.incompressible.contains($0) }.map(\.display))
            for screen in NSScreen.screens where displays.contains(screen.displayID) {
                guard let layout = Spaces.layout(for: screen) else { continue }
                for (index, spaceID) in layout.spaceIDs.enumerated()
                where abs(index - layout.currentIndex) > Config.fullImageRadius {
                    candidates.append(ImageKey(display: layout.displayID, space: spaceID))
                }
            }
            self.packNext(candidates[...], token: token)
        }
    }

    /// Queue the keys, so a new gesture can cancel the rest without holding their full-screen images.
    private func packNext(_ candidates: ArraySlice<ImageKey>, token: Int) {
        guard token == refreshToken, phase == .idle, !overlayIsVisible else { return }
        for index in candidates.indices {
            let key = candidates[index]
            guard let snapshot = cache[key], !incompressible.contains(key), packing.insert(key).inserted else { continue }
            let remaining = candidates.suffix(from: index + 1)
            Self.packQueue.async { [weak self] in
                let stored = PackedSnapshot(snapshot)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.packing.remove(key)
                    if self.cache[key]?.image === snapshot.image {
                        if let stored {
                            if token == self.refreshToken, self.phase == .idle {
                                self.cache[key] = nil
                                self.packed[key] = stored
                                log.info("packed the image of space \(key.space): \(stored.fullByteCount / 1_000_000) MB to \(stored.byteCount / 1_000_000) MB")
                            }
                        } else {
                            self.incompressible.insert(key)
                        }
                    }
                    self.packNext(remaining, token: token)
                }
            }
            return
        }
    }

    /// Makes full images again for the spaces that are near the base now, off the main thread.
    /// It runs one step before such a space can show, so the image is there when a card needs it.
    private func unpackNearImages() {
        guard let layout, !packed.isEmpty else { return }
        let centre = baseIndex
        for (index, spaceID) in layout.spaceIDs.enumerated() where abs(index - baseIndex) <= Config.fullImageRadius {
            let key = ImageKey(display: layout.displayID, space: spaceID)
            guard let stored = packed[key], !unpacking.contains(key) else { continue }
            unpacking.insert(key)
            Self.unpackQueue.async { [weak self] in
                let snapshot = stored.unpacked()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.unpacking.remove(key)
                    // The space has a newer image now, or `content(at:)` could not wait for this one.
                    guard let current = self.packed[key], current.isSame(as: stored) else { return }
                    self.packed[key] = nil
                    if let snapshot {
                        self.cache[key] = snapshot
                        self.evictOldImages(keeping: key, near: layout, index: centre)
                    } else {
                        self.cacheOrder.removeAll { $0 == key }
                    }
                }
            }
        }
    }

    private func content(at index: Int) -> CardContent {
        guard let layout, layout.spaceIDs.indices.contains(index) else { return .none }
        let key = ImageKey(display: layout.displayID, space: layout.spaceIDs[index])
        if let snapshot = cache[key] {
            return .snapshot(snapshot)
        }
        if let stored = packed[key] {
            // `unpackNearImages` has not finished this one. A card needs it now, so the main thread makes it.
            let started = CACurrentMediaTime()
            packed[key] = nil
            if let snapshot = stored.unpacked() {
                cache[key] = snapshot
                evictOldImages(keeping: key, near: layout, index: baseIndex)
                log.notice("unpacked an image in the transition: \(Int((CACurrentMediaTime() - started) * 1000)) ms on the main thread")
                return .snapshot(snapshot)
            }
            cacheOrder.removeAll { $0 == key }
        }
        // The desktop picture is made off the main thread. Until it is there, or when it cannot be made,
        // a space with no image shows the placeholder: making it here stops the main thread for 0.1 s or more.
        if wallpapers[layout.displayID] == nil {
            prepareWallpapers()
        }
        return wallpapers[layout.displayID].map { .snapshot($0) } ?? .placeholder
    }

    // MARK: - Overlay

    private func present() {
        guard let layout else { return }
        let start = Perf.now
        defer {
            Perf.ms("present", since: start)
            if armTime > 0 { Perf.ms("latency.touchToFrame", since: armTime) }
            if beginTime > 0 { Perf.ms("latency.directionToFrame", since: beginTime) }
        }
        overlay.isBelowDock = overlayIsBelowDock
        overlay.style = AppSettings.shared.transition
        overlay.roundsCorners = AppSettings.shared.roundedCorners
        CATransaction.begin()
        overlay.attach(to: layout.screen)
        assignCards()
        overlay.render(progress: progress)
        CATransaction.commit()
        overlay.present()
        startOverlayGuard()
    }

    private func assignCards() {
        overlay.setCards { offset in self.content(at: self.baseIndex + offset) }
    }

    private var hasNext: Bool {
        guard let layout else { return false }
        return baseIndex + 1 < layout.spaceIDs.count
    }

    private var hasPrevious: Bool {
        layout != nil && baseIndex > 0
    }

    private func constrain(_ raw: CGFloat) -> CGFloat {
        if raw > 0, !hasNext { return Self.rubberBand(raw) }
        if raw < 0, !hasPrevious { return -Self.rubberBand(-raw) }
        // One space, or as far as the picture already was when the fingers caught it.
        let limit = max(1, abs(dragOrigin))
        return min(max(raw, -limit), limit)
    }

    private static func rubberBand(_ distance: CGFloat) -> CGFloat {
        let limit = Config.edgeRubberBand
        return (1 - 1 / (distance * 0.55 / limit + 1)) * limit
    }

    /// Content follows the fingers: with natural scrolling, fingers that move left bring in the space on the right.
    private func progress(forFingerTravel dx: CGFloat) -> CGFloat {
        dx * signedTravel * CGFloat(AppSettings.shared.sensitivity)
    }

    // MARK: - Animation

    private func startLink() {
        guard link == nil, let screen = layout?.screen ?? NSScreen.main else { return }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        lastTick = 0
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        // The time between two frames, against the frame time of the display: a longer gap is a dropped frame.
        if lastTick > 0 {
            Perf.mark("tick.gap", (now - lastTick) * 1000)
        } else {
            Perf.mark("tick.frameTime", link.duration * 1000)
        }
        let delta = lastTick == 0 ? link.duration : min(now - lastTick, 1.0 / 30)
        lastTick = now
        let tickStart = Perf.now
        defer { Perf.us("tick.work", since: tickStart) }

        if phase == .settling || phase == .holding || phase == .revealing {
            pumpDock()
        }

        switch phase {
        case .settling:
            stepSpring(CGFloat(delta))
            overlay.render(progress: progress)
            startLiveCheckIfNeeded()
            if abs(progress) < Config.revealStartDistance {
                // Close enough: the last points of travel finish below the fade.
                if liveReady {
                    startReveal()
                } else if isSettled {
                    progress = 0
                    velocity = 0
                    overlay.render(progress: 0)
                    phase = .holding
                    phaseStart = now
                }
            }

        case .holding:
            startLiveCheckIfNeeded(force: now - phaseStart > 0.5)
            if liveReady {
                startReveal()
            }

        case .revealing:
            if !isSettled {
                stepSpring(CGFloat(delta))
                overlay.render(progress: isSettled ? 0 : progress)
            }
            if revealIsCut {
                // No fade to hide the last points of travel: wait until the picture is exactly in place.
                if isSettled {
                    reset()
                }
            } else {
                let alpha = 1 - CGFloat(max(0, now - phaseStart)) / Config.revealDuration
                if alpha <= 0 {
                    reset()
                } else {
                    overlay.alpha = alpha
                }
            }

        case .idle, .dragging, .touring:
            break
        }
    }

    private var isSettled: Bool {
        TransitionMath.isSettled(progress: progress, velocity: velocity)
    }

    /// Starts to look at the live desktop below the overlay near the end of the snap.
    /// It starts only when the Dock shows the new space: before that, the old space would look "ready".
    private func startLiveCheckIfNeeded(force: Bool = false) {
        guard !liveReady, !stabilityStarted else { return }
        guard didSwitch else {
            // Nothing changed below, the live desktop is what the snapshot shows.
            liveReady = true
            return
        }
        // The Dock still has a switch to do.
        guard dockIndex == baseIndex else { return }
        guard force || abs(progress) < Config.liveCheckStartDistance, let layout,
              let read = startDockRead() else { return }
        let check = stabilityToken
        Spaces.readCurrentSpace(in: layout) { [weak self] id in
            guard let self, self.finishDockRead(read), self.stabilityToken == check,
                  self.phase == .holding || self.phase == .settling, self.baseIndex == self.dockIndex else { return }
            if id == layout.spaceIDs[self.baseIndex] {
                self.beginLiveCheck()
            } else if force {
                // The Dock missed its switch. Bring the picture back to the space it actually shows.
                if let id, let actual = layout.spaceIDs.firstIndex(of: id) {
                    self.followDock(at: actual)
                } else {
                    self.reset()
                }
            }
        }
    }

    private func beginLiveCheck() {
        stabilityStarted = true
        lastSample = nil
        stabilityToken += 1
        liveCheckTime = Perf.now
        liveReadyTime = 0
        sampleCount = 0
        revealIsCut = false
        if dockPostTime > 0 { Perf.ms("dock.postToConfirmed", since: dockPostTime) }
        let token = stabilityToken
        sampleLiveDesktop(token, deadline: CACurrentMediaTime() + Config.revealMaxWait)
        // The deadline above is checked when a sample comes back. A capture that hangs never comes back,
        // so the deadline also has a timer of its own.
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.revealMaxWait + 0.2) { [weak self] in
            guard let self, token == self.stabilityToken, !self.liveReady,
                  self.phase == .settling || self.phase == .holding
            else { return }
            log.notice("the check of the live desktop did not answer, removing the cover")
            self.markLiveReady(cut: true)
        }
    }

    private func markLiveReady(cut: Bool = false) {
        guard !liveReady else { return }
        liveReady = true
        liveReadyTime = Perf.now
        revealIsCut = cut
        Perf.ms("phase.sampleToReady", since: liveCheckTime)
        Perf.mark("live.samples", Double(sampleCount))
        if phase == .holding || (phase == .settling && abs(progress) < Config.revealStartDistance) {
            startReveal()
        }
    }

    private func startReveal() {
        if releaseTime > 0 { Perf.ms("phase.releaseToReveal", since: releaseTime) }
        if liveCheckTime > 0 { Perf.ms("phase.liveCheck", since: liveCheckTime) }
        if liveReadyTime > 0 { Perf.ms("phase.readyToReveal", since: liveReadyTime) }
        stabilityToken += 1
        stabilityStarted = false
        lastSample = nil
        revealIsCut = revealIsCut || !overlay.canFadeOut
        phase = .revealing
        phaseStart = CACurrentMediaTime()
    }

    /// Accept a known destination or two stable looks. The departure can be perfectly still too.
    private func sampleLiveDesktop(_ token: Int, deadline: CFTimeInterval) {
        guard let layout else {
            markLiveReady()
            return
        }
        var reference: Snapshotter.Reference?
        if tourOriginSample == nil, let departureID,
           let from = cache[ImageKey(display: layout.displayID, space: departureID)],
           let to = cache[ImageKey(display: layout.displayID, space: layout.spaceIDs[baseIndex])],
           to.verifiedSpace, from.verifiedSpace, to.includesDock != overlayIsBelowDock, from.includesDock == to.includesDock,
           Perf.now - to.capturedAt < Config.liveReferenceMaxAge, Perf.now - from.capturedAt < Config.liveReferenceMaxAge {
            reference = Snapshotter.Reference(destination: to, departure: from)
        }
        sampleCount += 1
        snapshotter.sampleBelow(windowNumber: overlay.windowNumber, screen: layout.screen, reference: reference) { [weak self] sample, match in
            // A new swipe that catches the overlay ends this check.
            guard let self, token == self.stabilityToken, !self.liveReady,
                  self.phase == .settling || self.phase == .holding else { return }
            guard let sample else {
                self.markLiveReady(cut: true)
                return
            }
            if self.sampleCount == 1, reference != nil { Perf.mark("live.cacheMatch", match == .destination ? 1 : 0) }
            if match == .destination {
                self.markLiveReady()
                return
            }
            if let origin = self.tourOriginSample {
                // After a visit of all spaces: not "has it stopped changing" but "is it the desktop we
                // started on". A desktop that was visited can look still and be the wrong one.
                if Snapshotter.samplesMatch(origin, sample, sameDesktop: true) {
                    self.markLiveReady()
                    return
                }
            } else if match != .waiting, let previous = self.lastSample, Snapshotter.samplesMatch(previous, sample) {
                self.markLiveReady()
                return
            }
            if CACurrentMediaTime() > deadline {
                log.info("live desktop still changing, removing the cover")
                self.markLiveReady(cut: true)
            } else {
                self.lastSample = match == .waiting ? nil : sample
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                    guard let self, token == self.stabilityToken else { return }
                    self.sampleLiveDesktop(token, deadline: deadline)
                }
            }
        }
    }

    private func stepSpring(_ delta: CGFloat) {
        TransitionMath.stepSpring(
            progress: &progress, velocity: &velocity, delta: delta, speed: CGFloat(AppSettings.shared.speed),
            limit: limit
        )
    }

    private var dockHasLanded: Bool {
        dockIsOn(baseIndex)
    }

    /// True when the Dock shows the space at `index`. Also true when that cannot be known.
    private func dockIsOn(_ index: Int) -> Bool {
        guard let layout, layout.spaceIDs.indices.contains(index),
              let live = Spaces.layout(for: layout)
        else { return true }
        return live.spaceIDs.indices.contains(live.currentIndex)
            && live.spaceIDs[live.currentIndex] == layout.spaceIDs[index]
    }

    // MARK: - Capture of every space

    /// macOS draws only the active space, so a space can be captured only while it is active.
    /// This shows a frozen image of the screen, switches through the spaces we have no image of below it,
    /// captures each one, and comes back. It takes about a second.
    /// `again` also replaces the images we already have.
    /// Returns false when the visit could not start now (a swipe is in progress, for example).
    /// `completion` runs on the main thread when the visit is over and the screen is live again, or at once
    /// when there is nothing to visit. Not when this returns false. Its value is true when every space of
    /// the display has an image now: a visit can stop early.
    @discardableResult
    func captureAllSpaces(again: Bool = false, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard isEnabled, drawsTransitions, phase == .idle, !waitingForLayout, !overlayIsVisible, instantPump == nil,
              let layout = currentLayout()
        else { return false }
        // One space: nothing to visit, and nothing to try again.
        guard layout.spaceIDs.count > 1 else {
            completion?(true)
            return true
        }

        if again {
            forgetAllImages()
        }
        let origin = layout.currentIndex
        let includeDock = AppSettings.shared.dockMovesWithSpace
        // An image of the other kind (with the Dock, or without it) is as good as no image.
        let unknown = layout.spaceIDs.indices.filter {
            $0 != origin && imageIncludesDock(ImageKey(display: layout.displayID, space: layout.spaceIDs[$0])) != includeDock
        }
        guard let lowest = unknown.min(), let highest = unknown.max() else {
            completion?(true)
            return true
        }

        // Go to the nearer end first, then to the other end, then back.
        let low = min(lowest, origin)
        let high = max(highest, origin)
        let stops = origin - low <= high - origin ? [low, high, origin] : [high, low, origin]
        var route: [Int] = []
        var position = origin
        for stop in stops {
            while position != stop {
                position += stop > position ? 1 : -1
                route.append(position)
            }
        }

        log.notice("visit start: \(layout.spaceIDs.count) spaces, on index \(origin), route \(route, privacy: .public)")
        recognizer.reset()
        captureToken += 1
        tourToken += 1
        let token = tourToken
        self.layout = layout
        setBase(origin)
        tourRoute = route
        progress = 0
        velocity = 0
        phase = .touring
        visitCompletion = completion

        // The overlay covers the screen, so nothing may leave it there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3 + 0.8 * Double(route.count)) { [weak self] in
            guard let self, self.isTouring(token) else { return }
            self.reset()
        }

        tourIncludesDock = includeDock
        tourOriginSample = nil

        /// Shows the cover, then starts the visit.
        func begin(cover: Snapshot, loader: Overlay.Loader? = nil) {
            presentCover(cover)
            overlay.showLoader(loader)
            if loader != nil {
                // The icon comes back below the cover. Not at once: the cover must be on screen first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.showMenuBarIcon?()
                }
            }
            // The captures below need to know the overlay window, which is on screen only now.
            snapshotter.refreshDisplays { [weak self] in
                guard let self, self.isTouring(token) else { return }
                // What the desktop below the cover looks like before the first switch.
                self.snapshotter.sampleBelow(windowNumber: self.overlay.windowNumber, screen: layout.screen) { [weak self] sample, _ in
                    guard let self, self.isTouring(token) else { return }
                    self.tourOriginSample = sample
                    self.visitNextSpace(token)
                }
            }
        }

        snapshotter.capture(screen: layout.screen, includeDock: includeDock) { [weak self] snapshot in
            guard let self, self.isTouring(token) else { return }
            guard let snapshot else {
                self.reset()
                return
            }
            self.store(snapshot, for: ImageKey(display: layout.displayID, space: layout.spaceIDs[origin]), in: layout)
            // The image above is for the transitions, so it has the icon in it. The cover gets its own.
            let loader = self.hideMenuBarIcon?(layout.screen)
            if snapshot.includesDock, loader == nil {
                begin(cover: snapshot)
                return
            }
            // One more image, of the whole screen, for one of two reasons. The image for the transition has no
            // Dock and no menu bar, and the cover must have them, because it is above everything. Or the cover
            // gets a loader, and the image must not have the icon where the loader goes.
            DispatchQueue.main.asyncAfter(deadline: .now() + (loader == nil ? 0 : Self.iconHideTime)) { [weak self] in
                guard let self, self.isTouring(token) else { return }
                self.snapshotter.capture(screen: layout.screen, includeDock: true) { [weak self] full in
                    guard let self, self.isTouring(token) else { return }
                    guard let full else {
                        self.reset()
                        return
                    }
                    begin(cover: full, loader: loader)
                }
            }
        }
        return true
    }

    /// Shows a frozen image of the whole screen above everything, the Dock and the menu bar too.
    ///
    /// The Dock draws a space switch in its own layer, below the real Dock and above normal windows.
    /// An overlay just below the Dock can be under that layer for one frame, and the space that is being
    /// visited then shows through. Above everything, nothing can be on top of the cover.
    private func presentCover(_ cover: Snapshot) {
        guard let layout else { return }
        overlay.ensureOnAllDesktops(layout.desktopIDs)
        overlay.isBelowDock = false
        overlay.style = .lightweight
        overlay.roundsCorners = AppSettings.shared.roundedCorners
        CATransaction.begin()
        overlay.attach(to: layout.screen)
        overlay.setCards { offset in offset == 0 ? .snapshot(cover) : .none }
        overlay.render(progress: 0)
        CATransaction.commit()
        overlay.present()
        startOverlayGuard()
    }

    /// True when each space of the display under the pointer has an image of the kind the settings ask for.
    private func hasImageOfEverySpace() -> Bool {
        guard let layout = currentLayout() else { return false }
        let includeDock = AppSettings.shared.dockMovesWithSpace
        return layout.spaceIDs.allSatisfy {
            imageIncludesDock(ImageKey(display: layout.displayID, space: $0)) == includeDock
        }
    }

    private func isTouring(_ token: Int) -> Bool {
        phase == .touring && token == tourToken
    }

    private func visitNextSpace(_ token: Int) {
        guard let layout, !tourRoute.isEmpty else {
            finishTour()
            return
        }
        let index = tourRoute.removeFirst()
        guard postSwitch(index > baseIndex ? 1 : -1, live: Spaces.layout(for: layout)) else {
            finishTour()
            return
        }
        // `postSwitch` moved `dockIndex` to the same space.
        baseIndex = index
        let key = ImageKey(display: layout.displayID, space: layout.spaceIDs[index])
        let includesDock = tourIncludesDock
        let needsCapture = imageIncludesDock(key) != includesDock

        // Never post the next swipe before the Dock has finished this one.
        waitForDock(token, deadline: CACurrentMediaTime() + 1.0) { [weak self] in
            guard let self else { return }
            guard needsCapture else {
                // Only on the way to another space. The Dock has finished this switch, and that is all
                // the next one needs: a swipe posts its next switch on the same condition (`pumpDock`).
                self.visitNextSpace(token)
                return
            }
            // The space gets time to draw itself before the capture.
            DispatchQueue.main.asyncAfter(deadline: .now() + Config.visitSettleTime) { [weak self] in
                guard let self, self.isTouring(token) else { return }
                let finish: (Snapshot?) -> Void = { [weak self] snapshot in
                    guard let self, self.isTouring(token) else { return }
                    log.notice("visit: index \(index) captured \(snapshot != nil), with the Dock \(includesDock)")
                    if let snapshot {
                        self.store(snapshot, for: key, in: layout)
                    }
                    self.visitNextSpace(token)
                }
                if includesDock {
                    // Everything below the cover.
                    self.snapshotter.captureBelow(windowNumber: self.overlay.windowNumber, screen: layout.screen, completion: finish)
                } else {
                    // Everything below the Dock. The cover is above the Dock, so it is not in the image.
                    self.snapshotter.captureBelowDock(screen: layout.screen, completion: finish)
                }
            }
        }
    }

    private func waitForDock(_ token: Int, deadline: CFTimeInterval, then: @escaping () -> Void) {
        guard isTouring(token) else { return }
        if dockHasLanded {
            then()
        } else if CACurrentMediaTime() > deadline {
            // The Dock did not follow. Stop here and show where it really is.
            log.error("visit: the Dock did not reach index \(self.baseIndex)")
            finishTour()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                self?.waitForDock(token, deadline: deadline, then: then)
            }
        }
    }

    private func finishTour() {
        tourRoute.removeAll()
        tourToken += 1
        guard let layout, overlayIsVisible else {
            reset()
            return
        }
        // Show the space the Dock is on, also when the visit stopped early.
        if let live = Spaces.layout(for: layout), live.spaceIDs == layout.spaceIDs {
            setBase(live.currentIndex)
        } else {
            setBase(baseIndex)
        }
        log.notice("visit end: on index \(self.baseIndex), \(self.cacheOrder.count) spaces captured")
        // The cover stays as it is, a picture of the desktop the visit started on.
        didSwitch = true
        stabilityStarted = false
        liveReady = false
        phase = .holding
        phaseStart = CACurrentMediaTime()
        restStart = phaseStart
        startLink()
    }

    // MARK: - Reset

    private func reset() {
        cancelInputRead()
        invalidateDockRead()
        if phase == .revealing { Perf.ms("phase.reveal", since: phaseStart) }
        if beginTime > 0, overlayIsVisible { Perf.ms("gesture.total", since: beginTime) }
        armTime = 0
        beginTime = 0
        releaseTime = 0
        liveCheckTime = 0
        liveReadyTime = 0
        revealIsCut = false
        if overlayIsVisible, phase != .revealing {
            log.notice("reset with the overlay visible in phase \(String(describing: self.phase), privacy: .public)")
        }
        stopLink()
        stopWatchdog()
        stopOverlayGuard()
        let switched = didSwitch && overlayIsVisible
        if overlayIsVisible {
            overlay.hide()
        }
        stabilityToken += 1
        stabilityStarted = false
        liveReady = false
        lastSample = nil
        refreshToken += 1
        if switched, Config.refreshAfterSwitch, isEnabled, drawsTransitions {
            refreshCurrentSpace(refreshToken)
        }
        packFarImages(refreshToken)
        phase = .idle
        layout = nil
        progress = 0
        velocity = 0
        didSwitch = false
        pendingRelease = nil
        keyPending = false
        dockPostTime = 0
        captureFinished = false
        captureFailed = false
        tourRoute.removeAll()
        tourToken += 1
        // Only the end of a visit of all spaces uses this. A swipe must not wait for that desktop.
        tourOriginSample = nil
        showMenuBarIcon?()
        // The end of a visit, finished or stopped: the screen is live again.
        if let completion = visitCompletion {
            visitCompletion = nil
            completion(hasImageOfEverySpace())
        }
    }

    /// Captures the space we just arrived on, now that the overlay is gone and the desktop is at rest.
    /// A new swipe cancels it, because a swipe takes its own capture.
    private func refreshCurrentSpace(_ token: Int) {
        guard let layout else { return }
        let spaceID = layout.spaceIDs[baseIndex]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, token == self.refreshToken, self.phase == .idle, !self.overlayIsVisible else { return }
            Spaces.readCurrentSpace(in: layout) { [weak self] before in
                guard let self, before == spaceID, token == self.refreshToken, !self.overlayIsVisible else { return }
                self.snapshotter.capture(
                    screen: layout.screen, includeDock: AppSettings.shared.dockMovesWithSpace, spaceID: spaceID
                ) { [weak self] snapshot in
                    guard let self, let snapshot, token == self.refreshToken, !self.overlayIsVisible else { return }
                    Spaces.readCurrentSpace(in: layout) { [weak self] after in
                        guard let self, token == self.refreshToken, !self.overlayIsVisible, after == spaceID else { return }
                        var checked = snapshot
                        checked.verifiedSpace = true
                        self.store(checked, for: ImageKey(display: layout.displayID, space: spaceID), in: layout)
                    }
                }
            }
        }
    }

    /// Stops everything now, for example when the app is disabled in the middle of a swipe.
    private func abort() {
        instantSwipeActive = false
        instantPump?.invalidate()
        instantPump = nil
        captureToken += 1
        recognizer.reset()
        reset()
    }

    /// The trackpad devices were registered again: a touch in progress will never send its lift frame.
    /// An open drag ends where it is, as when the trackpad stops reporting.
    func inputWasReset() {
        if waitingForLayout { abort(); return }
        if instantSwipeActive {
            instantSwipeActive = false
            stopWatchdog()
            recognizer.reset()
            finishInstantIfDone()
            return
        }
        if phase == .dragging, pendingRelease == nil {
            recognizer.reset()
            end(velocity: 0, cancelled: false)
            return
        }
        recognizer.reset()
    }

    // The overlay covers the whole screen, so a drag must never stay open if the trackpad stops reporting.
    private func startWatchdog() {
        stopWatchdog()
        var staleChecks = 0
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.instantSwipeActive || (self.phase == .dragging && self.pendingRelease == nil) else { return }
            guard CACurrentMediaTime() - self.lastFrameTime > 1.0 else {
                staleChecks = 0
                return
            }
            // Two checks in a row. If the main thread was busy, touch frames wait in its queue, and this
            // timer can run before them: one more turn lets them arrive, so a busy moment does not end the drag.
            staleChecks += 1
            if staleChecks >= 2 {
                log.notice("the trackpad stopped reporting during a drag, ending it")
                self.recognizer.reset()
                self.end(velocity: 0, cancelled: false)
            }
        }
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    /// The overlay covers the whole screen and takes no clicks, so it must never stay. Every way a
    /// transition ends goes through the display link or a capture callback. If the display link stops
    /// (its display is gone) or a callback never comes, this removes the overlay.
    private func startOverlayGuard() {
        guard overlayGuard == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.overlayIsVisible else {
                self.stopOverlayGuard()
                return
            }
            switch self.phase {
            case .settling, .holding, .revealing:
                // A snap takes well under a second, and the wait for the live desktop at most
                // `Config.revealMaxWait`. A key press during the snap starts the clock again.
                let stuck = CACurrentMediaTime() - self.restStart > 3
                let linkStopped = self.lastTick > 0 && CACurrentMediaTime() - self.lastTick > 1
                if stuck || linkStopped {
                    log.error("the overlay did not finish (phase \(String(describing: self.phase), privacy: .public)), removing it")
                    self.abort()
                }
            case .idle:
                log.error("the overlay was visible with no transition, removing it")
                self.abort()
            case .dragging, .touring:
                // The drag has the trackpad watchdog, and the visit has a timeout of its own.
                break
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        overlayGuard = timer
    }

    private func stopOverlayGuard() {
        overlayGuard?.invalidate()
        overlayGuard = nil
    }
}
