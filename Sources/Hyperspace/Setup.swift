import AppKit
import ApplicationServices
import Observation
import SwiftUI

// MARK: - Progress

enum SetupStep: String, CaseIterable {
    case welcome, permissions, transition, tryIt, done

    /// The place in the row of dots. The welcome has no dot.
    var dotIndex: Int? {
        switch self {
        case .welcome: return nil
        case .permissions: return 0
        case .transition: return 1
        case .tryIt: return 2
        case .done: return 3
        }
    }
}

/// Where the setup is. Saved, because Screen Recording needs a relaunch in the middle of it, and the new
/// instance must come back to the same step.
@Observable final class SetupProgress {
    static let shared = SetupProgress()

    private static let stepKey = "setupStep"
    private static let completeKey = "setupComplete"
    private static let askedForScreenRecordingKey = "setupAskedForScreenRecording"
    private let defaults = UserDefaults.standard

    var step: SetupStep {
        didSet { defaults.set(step.rawValue, forKey: Self.stepKey) }
    }

    var isComplete: Bool {
        didSet { defaults.set(isComplete, forKey: Self.completeKey) }
    }

    /// The user asked macOS for Screen Recording. From here the way on is System Settings and a relaunch.
    var askedForScreenRecording: Bool {
        didSet { defaults.set(askedForScreenRecording, forKey: Self.askedForScreenRecordingKey) }
    }

    /// False until this version has run one time.
    var hasRecord: Bool { defaults.object(forKey: Self.completeKey) != nil }

    /// On the first launch: from now on this user is known to be new, also after a relaunch.
    func recordStart() {
        if !hasRecord { defaults.set(false, forKey: Self.completeKey) }
    }

    private init() {
        step = defaults.string(forKey: Self.stepKey).flatMap(SetupStep.init(rawValue:)) ?? .welcome
        isComplete = defaults.bool(forKey: Self.completeKey)
        askedForScreenRecording = defaults.bool(forKey: Self.askedForScreenRecordingKey)
    }
}

// MARK: - Window

/// The setup: the first thing a new user sees. The same glass panel as the settings window.
final class SetupWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let progress = SetupProgress.shared

    /// After the window has closed. True when the user went through to the end.
    var onClose: (_ finished: Bool) -> Void = { _ in }

    var isOpen: Bool { window != nil }

    func show(from step: SetupStep? = nil) {
        if let step { progress.step = step }
        if window == nil {
            window = SettingsWindowController.makePanel(makeView(), delegate: self)
        }
        fitToContent(animate: false)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.invalidateShadow()
    }

    /// Each step is as tall as it needs. The top edge stays where it is, as in System Settings.
    func fitToContent(animate: Bool = true) {
        guard let window else { return }
        // A fresh view of the step alone: the window's own view still holds the step it leaves.
        let size = NSHostingView(rootView: makeView().environment(\.setupIsMeasuring, true)).fittingSize
        guard abs(size.height - window.frame.height) > 0.5 else { return }
        var frame = window.frame
        frame.origin.y += frame.height - size.height
        frame.size.height = size.height
        if animate, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true)
        }
    }

    private let trial = SwipeTrial()

    private func makeView() -> SetupView {
        SetupView(
            progress: progress, settings: .shared, status: .shared, trial: trial,
            finish: { [weak self] in self?.finish() },
            later: { [weak self] in self?.window?.close() },
            resize: { [weak self] in
                DispatchQueue.main.async { self?.fitToContent() }
            }
        )
    }

    private func finish() {
        progress.isComplete = true
        window?.close()
    }

    /// Escape, Command-W and Set Up Later all come here. The setup keeps its place for next time.
    func windowWillClose(_ notification: Notification) {
        let finished = progress.isComplete
        // At once: a reopen right after this must make a new window.
        window = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window == nil else { return }
            NSApp.setActivationPolicy(.accessory)
            self.onClose(finished)
        }
    }
}

// MARK: - Layout

private struct SetupIsMeasuringKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True in the copy of the setup that only measures the height of a step. It must start nothing.
    var setupIsMeasuring: Bool {
        get { self[SetupIsMeasuringKey.self] }
        set { self[SetupIsMeasuringKey.self] = newValue }
    }
}

private enum SetupLayout {
    static let columns = 3
    static var contentWidth: CGFloat {
        SettingsLayout.cardWidth * CGFloat(columns) + SettingsLayout.cardSpacing * CGFloat(columns - 1)
    }
}

private func fingerPhrase(_ fingers: ClosedRange<Int>?) -> String? {
    guard let fingers else { return nil }
    if fingers == 3...3 { return "three fingers" }
    if fingers == 4...4 { return "four fingers" }
    return "three or four fingers"
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Content

struct SetupView: View {
    let progress: SetupProgress
    let settings: AppSettings
    let status: AppStatus
    let trial: SwipeTrial
    let finish: () -> Void
    let later: () -> Void
    var resize: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch progress.step {
            case .welcome:
                WelcomeStep(go: go, later: later)
            case .permissions:
                PermissionsStep(progress: progress, status: status, go: go, later: later)
            case .transition:
                TransitionStep(settings: settings, go: go)
            case .tryIt:
                TryStep(settings: settings, status: status, trial: trial, go: go)
            case .done:
                DoneStep(settings: settings, status: status, go: go, finish: finish)
            }
        }
        .id(progress.step)
        .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 24)),
            removal: .opacity.combined(with: .offset(x: -24))
        ))
        .padding(SettingsLayout.padding)
        .frame(width: SetupLayout.contentWidth + SettingsLayout.padding * 2)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: panelTint))
        .overlay(
            RoundedRectangle(cornerRadius: SettingsWindowController.cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .onChange(of: progress.step) { resize() }
        .onChange(of: trial.swipe) { resize() }
        .onChange(of: trial.spaceCount) { resize() }
        .onChange(of: progress.askedForScreenRecording) { resize() }
    }

    private func go(_ step: SetupStep) {
        withAnimation(.easeInOut(duration: reduceMotion ? 0.2 : 0.32)) {
            progress.step = step
        }
    }
}

// MARK: Shared parts

/// The title area of a step: what part this is, the row of dots, the title and one line under it.
private struct StepHeader: View {
    let step: SetupStep
    let eyebrow: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel(eyebrow)
                    .padding(.leading, -4)
                Spacer()
                StepDots(current: step.dotIndex ?? 0)
            }
            .background(WindowDragRegion())
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StepDots: View {
    let current: Int

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<4) { index in
                Capsule()
                    .fill(index == current ? Color.accentColor : Color.primary.opacity(index < current ? 0.4 : 0.18))
                    .frame(width: index == current ? 18 : 6, height: 6)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(current + 1) of 4")
    }
}

/// The buttons at the bottom of a step: a quiet one on the left, the main one on the right.
private struct Footer<Middle: View>: View {
    var secondary: (title: String, action: () -> Void)?
    let primary: String
    var primaryDisabled = false
    var prominent = true
    let action: () -> Void
    @ViewBuilder var middle: Middle

    var body: some View {
        HStack(spacing: 14) {
            if let secondary {
                Button(secondary.title, action: secondary.action)
                    .controlSize(.large)
            }
            Spacer(minLength: 0)
            middle
            if prominent {
                Button(primary, action: action)
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(primaryDisabled)
            } else {
                Button(primary, action: action)
                    .controlSize(.large)
                    .disabled(primaryDisabled)
            }
        }
    }
}

private extension Footer where Middle == EmptyView {
    init(secondary: (title: String, action: () -> Void)?, primary: String, primaryDisabled: Bool = false,
         prominent: Bool = true, action: @escaping () -> Void) {
        self.init(
            secondary: secondary, primary: primary, primaryDisabled: primaryDisabled, prominent: prominent,
            action: action
        ) { EmptyView() }
    }
}

/// A rounded square with a symbol, like the icons in System Settings.
private struct SymbolTile: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.gradient))
            .accessibilityHidden(true)
    }
}

// MARK: - Welcome

private struct WelcomeStep: View {
    let go: (SetupStep) -> Void
    let later: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 14).frame(maxWidth: .infinity).background(WindowDragRegion())
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 76, height: 76)
                .accessibilityHidden(true)
            Text("Welcome to Hyperspace")
                .font(.system(size: 26, weight: .semibold))
                .padding(.top, 14)
                .accessibilityAddTraits(.isHeader)
            Text("macOS plays the same slide every time you switch desktops. Hyperspace replaces it with one you choose, or with none.")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)

            HeroPreview()
                .padding(.top, 26)

            Footer(secondary: ("Set Up Later", later), primary: "Get Started") { go(.permissions) }
                .overlay(
                    Text("Setup takes about a minute.")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                )
                .padding(.top, 24)
        }
    }
}

/// The four drawn transitions, one after another, large. The same drawings as the cards in Settings.
private struct HeroPreview: View {
    private static let styles: [TransitionStyle] = [.lightweight, .magnetic, .hexagon, .stack]
    private static let scale: CGFloat = 2.6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A new transition every two moves, while the last move rests, so the change is not in the middle of one.
    private func style(at date: Date) -> TransitionStyle {
        guard !reduceMotion else { return .lightweight }
        let slot = TransitionPreview.slot
        let index = Int(((date.timeIntervalSinceReferenceDate - slot * 0.7) / (slot * 2)).rounded(.down))
        return Self.styles[((index % 4) + 4) % 4]
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
        TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
            let style = style(at: timeline.date)
            VStack(spacing: 14) {
                ZStack {
                    TransitionPreview(style: style, speed: 1, scale: Self.scale)
                        .id(style)
                        .transition(.opacity)
                }
                .frame(height: TransitionPreview.size.height * Self.scale)

                HStack(spacing: 6) {
                    Text(style.title)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(style.tagline)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .id(style)
                .transition(.opacity)
            }
            .animation(.easeInOut(duration: 0.35), value: style)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background(shape.fill(Color.primary.opacity(0.045)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
            .accessibilityElement()
            .accessibilityLabel("A preview of the transitions")
        }
    }
}

// MARK: - Permissions

private struct PermissionsStep: View {
    let progress: SetupProgress
    let status: AppStatus
    let go: (SetupStep) -> Void
    let later: () -> Void

    @State private var askedForAccessibility = false
    @State private var fingers = TrackpadGestures.spaceSwitchFingers()
    @Environment(\.setupIsMeasuring) private var isMeasuring

    private static let accessibilityPane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    private static let screenRecordingPane = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    private static let trackpadPane = "x-apple.systempreferences:com.apple.Trackpad-Settings.extension"

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(
                step: .permissions, eyebrow: "Permissions", title: "Allow two permissions",
                subtitle: "Hyperspace needs them to see your swipe and to draw the switch. Nothing leaves your Mac."
            )

            VStack(spacing: 0) {
                PermissionLine(
                    symbol: "hand.point.up.left.fill", color: .blue, title: "Accessibility",
                    detail: "Lets Hyperspace see a desktop swipe before macOS does, and tell the Dock which desktop to show.",
                    granted: status.hasAccessibility
                ) {
                    Button("Allow…", action: allowAccessibility)
                }
                RowDivider().padding(.leading, 44)
                PermissionLine(
                    symbol: "rectangle.dashed.badge.record", color: .pink, title: "Screen Recording",
                    detail: screenRecordingDetail, granted: status.hasScreenRecording
                ) {
                    if progress.askedForScreenRecording {
                        HStack(spacing: 8) {
                            Button("Open Settings…") { open(Self.screenRecordingPane) }
                            Button("Relaunch") { status.relaunch() }
                        }
                    } else {
                        Button("Allow…", action: allowScreenRecording)
                    }
                }
            }
            .groupBox()

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Trackpad")
                trackpadLine.groupBox()
            }

            Spacer(minLength: 0)

            Footer(secondary: ("Set Up Later", later), primary: "Continue",
                   primaryDisabled: status.needsPermissions) {
                go(.transition)
            } middle: {
                if status.needsPermissions {
                    Text("Allow both to continue")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task {
            guard !isMeasuring else { return }
            // System Settings has no way to tell the app. Look every second while this step is open.
            while !Task.isCancelled {
                status.refresh()
                let now = TrackpadGestures.spaceSwitchFingers()
                if now != fingers { fingers = now }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var screenRecordingDetail: String {
        if progress.askedForScreenRecording, !status.hasScreenRecording {
            return "Turn on Hyperspace in System Settings, then relaunch it. macOS may offer to quit and reopen it for you."
        }
        return "Lets Hyperspace take a picture of each desktop to draw the switch. The pictures stay in memory."
    }

    @ViewBuilder private var trackpadLine: some View {
        let phrase = fingerPhrase(fingers)
        HStack(spacing: 14) {
            SymbolTile(symbol: "hand.draw.fill", color: .gray)
            VStack(alignment: .leading, spacing: 2) {
                Text("Desktop swipe")
                    .font(.system(size: 13, weight: .semibold))
                Text(trackpadDetail(phrase))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if !status.hasTrackpad {
                Text("No trackpad")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if let phrase {
                Label(phrase.capitalizedFirst, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)
            } else {
                Button("Open Trackpad Settings…") { open(Self.trackpadPane) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func trackpadDetail(_ phrase: String?) -> String {
        if !status.hasTrackpad {
            return "Hyperspace works with a trackpad. Connect one to use it."
        }
        if phrase == nil {
            return "The swipe between desktops is off. Turn on “Swipe between full-screen applications”, "
                + "or use Control‑arrow keys."
        }
        return "Hyperspace takes over the swipe that switches desktops, as set in Trackpad settings."
    }

    private func allowAccessibility() {
        // The first time, macOS shows its own prompt. After that, it shows nothing, so open the pane.
        if askedForAccessibility {
            open(Self.accessibilityPane)
        } else {
            askedForAccessibility = true
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        }
    }

    private func allowScreenRecording() {
        progress.askedForScreenRecording = true
        // macOS shows its prompt the first time only.
        if !CGRequestScreenCaptureAccess() {
            open(Self.screenRecordingPane)
        }
    }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }
}

private struct PermissionLine<Action: View>: View {
    let symbol: String
    let color: Color
    let title: String
    let detail: String
    let granted: Bool
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 14) {
            SymbolTile(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            } else {
                action
            }
        }
        .animation(.spring(duration: 0.35), value: granted)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Transition

private struct TransitionStep: View {
    @Bindable var settings: AppSettings
    let go: (SetupStep) -> Void
    /// With keyboard navigation on, the focus starts on the chosen card, not on the first one.
    @FocusState private var focused: TransitionStyle?

    private static let rows: [[TransitionStyle]] = {
        let styles = TransitionStyle.allCases
        return stride(from: 0, to: styles.count, by: SetupLayout.columns).map {
            Array(styles[$0..<min($0 + SetupLayout.columns, styles.count)])
        }
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StepHeader(
                step: .transition, eyebrow: "Transition", title: "Pick a transition",
                subtitle: "Each card shows the motion of the transition, at its real pace. Change it any time from the menu bar."
            )

            VStack(spacing: SettingsLayout.cardSpacing) {
                ForEach(Self.rows, id: \.first!.id) { row in
                    HStack(spacing: SettingsLayout.cardSpacing) {
                        ForEach(row) { style in
                            TransitionCard(
                                style: style,
                                speed: style.isDrawn ? settings.speed : 1,
                                dockMovesWithSpace: style.isDrawn && settings.dockMovesWithSpace,
                                isSelected: settings.transition == style
                            ) {
                                settings.transition = style
                            }
                            .focused($focused, equals: style)
                        }
                    }
                }
            }
            .onAppear {
                DispatchQueue.main.async { focused = settings.transition }
            }

            Spacer(minLength: 0)

            Footer(secondary: ("Back", { go(.permissions) }), primary: primaryTitle) {
                go(settings.transition == .system ? .done : .tryIt)
            } middle: {
                SpeedControl(value: $settings.speed)
                    .disabled(!settings.transition.isDrawn)
                    .padding(.trailing, 6)
            }
        }
    }

    private var primaryTitle: String {
        settings.transition == .system ? "Keep macOS Default" : "Use \(settings.transition.title)"
    }
}

/// The speed slider of Settings on one line, for the footer.
private struct SpeedControl: View {
    @Binding var value: Double
    @Environment(\.isEnabled) private var isEnabled

    private var exponent: Binding<Double> {
        Binding(
            get: { log2(value) },
            set: { newValue in
                let snapped = abs(newValue) < 0.05 ? 0 : newValue
                let range = AppSettings.speedRange
                let next = min(max(pow(2, snapped), range.lowerBound), range.upperBound)
                if next != value { value = next }
            }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("Speed")
                .font(.system(size: 12.5))
            GlassSlider(value: exponent, range: log2(AppSettings.speedRange.lowerBound)...log2(AppSettings.speedRange.upperBound))
                .frame(width: 140)
                .accessibilityLabel("Speed")
                .accessibilityValue(String(format: "%.1f times", value))
            Text(String(format: "%.1f×", value))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(abs(value - 1) < 0.01 ? Color.secondary : Color.accentColor)
                .frame(width: 30, alignment: .leading)
        }
        .opacity(isEnabled ? 1 : 0.4)
    }
}

// MARK: - Try it

/// Watches the desktops while the user tries the first swipe.
@Observable final class SwipeTrial {
    enum Pictures: Equatable { case needed, taking, taken, failed }
    enum Swipe: Equatable { case waiting, away, back }

    var pictures = Pictures.needed
    var swipe = Swipe.waiting
    private(set) var spaceCount = 2
    private(set) var onLastSpace = false

    @ObservationIgnored private var origin: UInt64?
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// The transition this trial is for. Another one starts it again.
    @ObservationIgnored private var style: TransitionStyle?
    /// Every desktop has a picture. Stays true when one drawn transition is changed for another.
    @ObservationIgnored private var hasPictures = false
    @ObservationIgnored private var knownSpaceCount: Int?

    /// From the start for a transition the user did not try yet.
    func prepare(for style: TransitionStyle) {
        guard style != self.style else { return }
        self.style = style
        swipe = .waiting
        pictures = style.isDrawn && !hasPictures ? .needed : .taken
    }

    func picturesFinished(complete: Bool) {
        hasPictures = complete
        pictures = complete ? .taken : .failed
        readLayout()
    }

    var canSwipe: Bool { pictures == .taken && spaceCount > 1 }

    #if DEBUG
    /// For `--preview-setup`: "taken", "away", "back" or "one".
    static var previewState: String?
    #endif

    func start() {
        #if DEBUG
        if let state = Self.previewState {
            if state != "needed" { pictures = .taken }
            if state == "away" { swipe = .away }
            if state == "back" { swipe = .back }
            if state == "one" { spaceCount = 1 }
            return
        }
        #endif
        readLayout()
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.spaceChanged()
        }
    }

    func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }

    /// The number of desktops, and where the swipe starts from while none was made yet.
    func readLayout() {
        #if DEBUG
        if Self.previewState != nil { return }
        #endif
        // The display that a swipe switches, and that the pictures are of.
        guard let screen = NSScreen.underCursor, let layout = Spaces.layout(for: screen),
              layout.spaceIDs.indices.contains(layout.currentIndex)
        else { return }
        let count = layout.spaceIDs.count
        if let known = knownSpaceCount, known != count, style?.isDrawn == true, pictures != .taking {
            // A new desktop has no picture yet.
            hasPictures = false
            pictures = .needed
        }
        knownSpaceCount = count
        if spaceCount != count { spaceCount = count }
        let last = layout.currentIndex == layout.spaceIDs.count - 1
        if swipe == .waiting {
            origin = layout.spaceIDs[layout.currentIndex]
            if onLastSpace != last { onLastSpace = last }
        }
    }

    private func spaceChanged() {
        // The visit for the pictures switches desktops too. Those are not the user's.
        guard pictures != .taking, canSwipe, let origin,
              let screen = NSScreen.underCursor, let layout = Spaces.layout(for: screen),
              layout.spaceIDs.indices.contains(layout.currentIndex)
        else {
            readLayout()
            return
        }
        let current = layout.spaceIDs[layout.currentIndex]
        switch swipe {
        case .waiting where current != origin: swipe = .away
        case .away where current == origin: swipe = .back
        default: break
        }
    }
}

private struct TryStep: View {
    let settings: AppSettings
    let status: AppStatus
    let trial: SwipeTrial
    let go: (SetupStep) -> Void

    @State private var fingers = TrackpadGestures.spaceSwitchFingers()
    @Environment(\.setupIsMeasuring) private var isMeasuring

    /// The swipe is off in Trackpad settings, so the keys are the way to switch.
    private var usesKeys: Bool { fingers == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if trial.swipe == .back {
                SuccessView(style: settings.transition, usesKeys: usesKeys)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                Spacer(minLength: 0)
                Footer(secondary: nil, primary: "Continue") { go(.done) }
            } else {
                StepHeader(
                    step: .tryIt, eyebrow: "Try it", title: "Try your first switch",
                    subtitle: "Feel \(settings.transition.title) on your own desktops."
                )
                VStack(spacing: 0) {
                    if !status.isActive {
                        blockedLine
                    } else {
                        if settings.transition.isDrawn {
                            picturesLine
                            RowDivider().padding(.leading, 52)
                        }
                        swipeLine
                    }
                }
                .groupBox()
                Spacer(minLength: 0)
                Footer(secondary: ("Back", { go(.transition) }), primary: "Skip", prominent: false) { go(.done) }
            }
        }
        .animation(.spring(duration: 0.45), value: trial.swipe)
        .onAppear {
            guard !isMeasuring else { return }
            trial.prepare(for: settings.transition)
            trial.start()
        }
        .onDisappear {
            guard !isMeasuring else { return }
            trial.stop()
        }
        .task {
            guard !isMeasuring else { return }
            // A desktop can be added in Mission Control while this step is open, and the transition turns
            // on a moment after it is chosen.
            while !Task.isCancelled {
                status.refresh()
                trial.readLayout()
                let now = TrackpadGestures.spaceSwitchFingers()
                if now != fingers { fingers = now }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    /// The transition is not running, so there is nothing to try. Says why.
    private var blockedLine: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(status.blocker ?? "Starting…")
                    .font(.system(size: 13, weight: .semibold))
                Text(blockedDetail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var blockedDetail: String {
        if status.needsPermissions { return "Go back and allow both permissions, then try it here." }
        if !status.hasTrackpad { return "Hyperspace works with a trackpad. Connect one, then try it here." }
        return "Hyperspace can’t switch desktops yet. You can skip this and try it later."
    }

    // MARK: Pictures

    private var picturesLine: some View {
        HStack(alignment: .top, spacing: 14) {
            NumberBadge(number: 1, done: trial.pictures == .taken)
            VStack(alignment: .leading, spacing: 3) {
                Text("Take a picture of each desktop")
                    .font(.system(size: 13, weight: .semibold))
                Text(picturesDetail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            switch trial.pictures {
            case .needed, .failed:
                Button(trial.pictures == .failed ? "Try Again" : "Take Pictures", action: takePictures)
                    .buttonStyle(.borderedProminent)
            case .taking:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Taking pictures")
            case .taken:
                Label(trial.spaceCount > 1 ? "\(trial.spaceCount) desktops" : "Done", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)
            }
        }
        .padding(16)
    }

    private var picturesDetail: String {
        switch trial.pictures {
        case .failed: return "Not every desktop got a picture. Wait for the screen to settle, then try again."
        case .taken: return "After this, Hyperspace keeps the pictures fresh by itself."
        default:
            return "\(settings.transition.title) is drawn from them. Hyperspace visits each desktop once, "
                + "and your screen holds still for about a second."
        }
    }

    private func takePictures() {
        trial.pictures = .taking
        status.captureForSetup { complete in
            trial.picturesFinished(complete: complete)
        }
    }

    // MARK: Swipe

    private var swipeLine: some View {
        let ready = trial.pictures == .taken
        return HStack(alignment: .center, spacing: 14) {
            NumberBadge(number: settings.transition.isDrawn ? 2 : 1, done: false)
                .frame(maxHeight: .infinity, alignment: .top)
            VStack(alignment: .leading, spacing: 3) {
                Text(swipeTitle)
                    .font(.system(size: 13, weight: .semibold))
                Text(swipeDetail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if ready, trial.spaceCount < 2 {
                    Button("Open Mission Control") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
                    }
                    .padding(.top, 6)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            Spacer(minLength: 12)
            if trial.spaceCount > 1 {
                if usesKeys {
                    KeyHint(right: !trial.onLastSpace)
                } else {
                    SwipeHint(fingers: fingers?.lowerBound ?? 3, left: !trial.onLastSpace, active: ready)
                }
            }
        }
        .padding(16)
        .frame(minHeight: 128)
        .opacity(ready ? 1 : 0.45)
        .animation(.easeOut(duration: 0.25), value: ready)
    }

    private var swipeTitle: String {
        if trial.spaceCount < 2 { return "Add a second desktop" }
        if trial.swipe == .away { return "Now come back" }
        if usesKeys {
            return "Press Control‑\(trial.onLastSpace ? "Left" : "Right") Arrow"
        }
        let phrase = fingerPhrase(fingers) ?? "three fingers"
        return "Swipe \(trial.onLastSpace ? "right" : "left") with \(phrase)"
    }

    private var swipeDetail: String {
        if trial.spaceCount < 2 {
            return "You have one desktop, so there is nothing to switch to. In Mission Control, click + at the top right."
        }
        if usesKeys {
            return "You land on the next desktop. Then press Control‑\(trial.onLastSpace ? "Right" : "Left") Arrow to come back here."
        }
        return "The desktop follows your fingers. Let go and it lands. Then swipe back to come back here."
    }
}

private struct NumberBadge: View {
    let number: Int
    let done: Bool

    var body: some View {
        ZStack {
            Circle().fill(done ? Color.green.opacity(0.18) : Color.primary.opacity(0.08))
            if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.green)
            } else {
                Text("\(number)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// A trackpad seen from above, with fingertips that swipe across it.
private struct SwipeHint: View {
    let fingers: Int
    let left: Bool
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || !active)) { timeline in
            let cycle: Double = 2.2
            // Still: the fingers rest in the middle of the pad.
            let still = reduceMotion || !active
            let t = still ? 0.8 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle)
            // Down at 0, moving from 0.45 to 1.15 s, up at 1.6, gone at 1.8.
            let move = still ? 0.5 : min(max((t - 0.45) / 0.7, 0), 1)
            let eased = move < 0.5 ? 2 * move * move : 1 - pow(-2 * move + 2, 2) / 2
            let presence = still ? 1 : (t < 0.15 ? t / 0.15 : (t < 1.6 ? 1 : max(0, 1 - (t - 1.6) / 0.2)))

            Canvas { context, size in
                let pad = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
                let padPath = Path(roundedRect: pad, cornerRadius: 12, style: .continuous)
                context.fill(padPath, with: .color(.primary.opacity(0.05)))
                context.stroke(padPath, with: .color(.primary.opacity(0.18)), lineWidth: 1)

                let travel: CGFloat = 46
                let direction: CGFloat = left ? -1 : 1
                let centre = CGPoint(
                    x: size.width / 2 - direction * travel / 2 + direction * travel * CGFloat(eased),
                    y: size.height / 2 + 4
                )
                let spacing: CGFloat = 15
                let rise: [CGFloat] = fingers >= 4 ? [3, -2, -4, 0] : [2, -3, 1]
                for index in 0..<fingers {
                    let x = centre.x + (CGFloat(index) - CGFloat(fingers - 1) / 2) * spacing
                    let y = centre.y + rise[index]
                    let dot = Path(ellipseIn: CGRect(x: x - 6, y: y - 7, width: 12, height: 14))
                    context.fill(dot, with: .color(.accentColor.opacity(0.85 * presence)))
                    // A short trail behind each fingertip while it moves.
                    if !still, move > 0, move < 1 {
                        var trail = Path()
                        trail.move(to: CGPoint(x: x - direction * 7, y: y))
                        trail.addLine(to: CGPoint(x: x - direction * 26, y: y))
                        context.stroke(trail, with: .color(.accentColor.opacity(0.25 * presence)),
                                       style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    }
                }
            }
        }
        .frame(width: 168, height: 104)
        .accessibilityHidden(true)
    }
}

/// Control and an arrow key, drawn as keys.
private struct KeyHint: View {
    let right: Bool

    var body: some View {
        HStack(spacing: 8) {
            Keycap(label: "control", wide: true)
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
            Keycap(label: right ? "→" : "←", wide: false)
        }
        .frame(width: 168, height: 104)
        .accessibilityHidden(true)
    }
}

private struct Keycap: View {
    let label: String
    let wide: Bool

    var body: some View {
        Text(label)
            .font(.system(size: wide ? 12 : 17, weight: .medium))
            .frame(width: wide ? 70 : 42, height: 42)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 0, y: 1.5)
    }
}

private struct SuccessView: View {
    let style: TransitionStyle
    let usesKeys: Bool
    @State private var shown = false

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.14))
                    .frame(width: 92, height: 92)
                    .scaleEffect(shown ? 1 : 0.6)
                Image(systemName: "checkmark")
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(.green)
                    .scaleEffect(shown ? 1 : 0.3)
                    .opacity(shown ? 1 : 0)
            }
            .padding(.top, 34)
            Text("That’s \(style.title)")
                .font(.system(size: 24, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(usesKeys
                ? "Every desktop switch with Control‑arrow keys now uses it. Turn on the swipe in Trackpad settings to use it there too."
                : "Every desktop switch now uses it, with your swipe and with Control‑arrow keys.")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity)
        .background(WindowDragRegion())
        .onAppear {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.62)) { shown = true }
            AccessibilityNotification.Announcement("That’s \(style.title). The switch worked.").post()
        }
    }
}

// MARK: - Done

private struct DoneStep: View {
    @Bindable var settings: AppSettings
    let status: AppStatus
    let go: (SetupStep) -> Void
    let finish: () -> Void

    @State private var fingers = TrackpadGestures.spaceSwitchFingers()

    private var opensAtLogin: Binding<Bool> {
        Binding(get: { status.opensAtLogin }, set: { status.setOpensAtLogin($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(
                step: .done, eyebrow: "Ready", title: "You’re all set",
                subtitle: settings.transition.isCustom
                    ? "Hyperspace runs in the background from now on. Here’s how it’s set up."
                    : "macOS keeps its own slide for now. Pick a transition any time from the menu bar."
            )

            VStack(spacing: 0) {
                SummaryRow(title: "Transition", value: summaryTransition) {
                    Button("Change") { go(.transition) }
                        .controlSize(.small)
                }
                RowDivider()
                SummaryRow(title: "Switch desktops with", value: summarySwitch) { EmptyView() }
                RowDivider()
                SwitchRow(title: "Open at login", isOn: opensAtLogin)
                RowDivider()
                SwitchRow(title: "Show in menu bar", isOn: $settings.showsMenuBarIcon)
            }
            .groupBox()

            HStack(spacing: 12) {
                Image(nsImage: MenuBarIcon.image())
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.08)))
                    .accessibilityHidden(true)
                Text(settings.showsMenuBarIcon
                    ? "Hyperspace lives in the menu bar. Click its icon to switch transitions or open Settings."
                    : "With no icon, open Hyperspace again from Applications or Spotlight to get to its settings.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)

            Spacer(minLength: 0)
            Footer(secondary: ("Back", { go(settings.transition == .system ? .transition : .tryIt) }),
                   primary: "Done", action: finish)
        }
    }

    private var summaryTransition: String {
        let style = settings.transition
        guard style.isDrawn, abs(settings.speed - 1) > 0.01 else { return style.title }
        return "\(style.title) at \(String(format: "%.1f×", settings.speed))"
    }

    private var summarySwitch: String {
        if !status.hasTrackpad { return "Needs a trackpad" }
        if let phrase = fingerPhrase(fingers) {
            return "A swipe with \(phrase), or Control‑arrow keys"
        }
        return "Control‑arrow keys"
    }
}

private struct SummaryRow<Trailing: View>: View {
    let title: String
    let value: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12.5))
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
    }
}

// MARK: - Coach

/// A popover on the menu bar icon after the setup closes: where the app went.
struct CoachView: View {
    let finished: Bool
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(finished ? "Hyperspace lives here" : "Finish setting up here")
                    .font(.system(size: 13, weight: .semibold))
                Text(finished
                    ? "Click the icon for transitions and Settings."
                    : "Click the icon and choose Continue Setup when you’re ready.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("OK", action: dismiss)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
                    .padding(.top, 4)
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }
}
