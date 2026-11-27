import AppKit
import SwiftUI

// MARK: - Window

/// Opens the settings window. The window is made new each time, so its previews run only while it is open.
///
/// A borderless, blurred panel. The header and the empty areas move it; Escape, Command-W and Done close it.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let cornerRadius: CGFloat = 24

    private var window: NSWindow?

    func show() {
        if window == nil {
            let view = SettingsView(settings: .shared, status: .shared) { [weak self] in
                self?.window?.close()
            }
            window = Self.makePanel(view, delegate: self)
        }
        // A regular app while the window is open, so Command-Tab finds it.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.invalidateShadow()
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.window = nil
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// A borderless, blurred panel with round corners around `content`, as big as the content wants to be.
    /// The settings window and the setup window are both one.
    static func makePanel<Content: View>(_ content: Content, delegate: NSWindowDelegate) -> SettingsWindow {
        let host = NSHostingView(rootView: content)
        let frame = CGRect(origin: .zero, size: host.fittingSize)

        let window = SettingsWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.delegate = delegate

        let blur = NSVisualEffectView(frame: frame)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]

        host.frame = frame
        host.autoresizingMask = [.width, .height]

        let container = NSView(frame: frame)
        container.wantsLayer = true
        container.layer?.cornerRadius = cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.addSubview(blur)
        container.addSubview(host)

        window.contentView = container
        host.layoutSubtreeIfNeeded()
        window.setContentSize(host.fittingSize)
        window.center()
        return window
    }
}

final class SettingsWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        if command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        // The app has no main menu, so Command-Q has no Quit item to go through while this window is in front.
        if command, event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    /// The drag starts here, before the content gets the click.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, isInDragArea(event.locationInWindow) {
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
            performDrag(with: event)
            return
        }
        super.sendEvent(event)
    }

    let dragRegions = NSHashTable<NSView>.weakObjects()

    private func isInDragArea(_ point: CGPoint) -> Bool {
        let fromTop = frame.height - point.y
        if fromTop >= 0, fromTop <= SettingsLayout.padding { return true }
        return dragRegions.allObjects.contains { $0.window === self && $0.convert($0.bounds, to: nil).contains(point) }
    }
}

/// Marks the area behind it as a place to hold and move the window. Put it only behind views that take no clicks.
struct WindowDragRegion: NSViewRepresentable {
    final class RegionView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? SettingsWindow)?.dragRegions.add(self)
        }
    }

    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) {}
}

enum SettingsLayout {
    static let padding: CGFloat = 22
    static let columnGap: CGFloat = 22
    static let cardSpacing: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 16
    static let groupRadius: CGFloat = 14
    static let sideColumnWidth: CGFloat = 300
    /// The well that holds a preview: the preview plus a little air above and below.
    static let wellSize = CGSize(width: TransitionPreview.size.width + 4, height: TransitionPreview.size.height + 18)
    static var cardWidth: CGFloat { wellSize.width + cardPadding * 2 }
}

/// Dark and slightly blue in dark mode, white in light mode. See-through, so the blur shows.
let panelTint = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 0.66)
        : NSColor(white: 1, alpha: 0.55)
}

// MARK: - Content

struct SettingsView: View {
    let settings: AppSettings
    let status: AppStatus
    var close: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Header(settings: settings, status: status)

            HStack(alignment: .top, spacing: SettingsLayout.columnGap) {
                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel("Transition")
                    TransitionGrid(settings: settings)
                }

                SideColumn(settings: settings, status: status, close: close)
                    .frame(width: SettingsLayout.sideColumnWidth)
            }
            // As tall as the taller column, so the buttons sit on the line of the last row of cards.
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(SettingsLayout.padding)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: panelTint))
        .overlay(
            RoundedRectangle(cornerRadius: SettingsWindowController.cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                .allowsHitTesting(false)
        )
    }
}

// MARK: Header

private struct Header: View {
    let settings: AppSettings
    let status: AppStatus

    private var enabled: Binding<Bool> {
        Binding(
            get: { settings.transition.isCustom },
            set: { settings.transition = $0 ? settings.lastCustomTransition : .system }
        )
    }

    var body: some View {
        HStack(spacing: 14) {
            // Everything left of the switch takes no clicks, so all of it moves the window.
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hyperspace")
                        .font(.system(size: 18, weight: .semibold))
                    StatusLine(settings: settings, status: status)
                }
                Color.clear.frame(maxWidth: .infinity, minHeight: 44)
            }
            .background(WindowDragRegion())

            Toggle("Enabled", isOn: enabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Use Hyperspace transitions")
        }
    }
}

private struct StatusLine: View {
    let settings: AppSettings
    let status: AppStatus

    private var state: (text: String, color: Color) {
        if !settings.transition.isCustom {
            return ("Off: macOS handles the switch", .secondary)
        }
        if status.isActive {
            return ("Active · \(settings.transition.title)", .green)
        }
        return (status.blocker ?? "Starting…", .orange)
    }

    var body: some View {
        let state = state
        HStack(spacing: 6) {
            Circle()
                .fill(state.color)
                .frame(width: 7, height: 7)
                .shadow(color: state.color.opacity(status.isActive ? 0.7 : 0), radius: 3)
            Text(state.text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SectionLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: Transition grid

private struct TransitionGrid: View {
    let settings: AppSettings

    private static let rows: [[TransitionStyle]] = {
        let styles = TransitionStyle.allCases
        return stride(from: 0, to: styles.count, by: 2).map {
            Array(styles[$0..<min($0 + 2, styles.count)])
        }
    }()

    var body: some View {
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
                    }
                }
            }
        }
    }
}

struct TransitionCard: View {
    let style: TransitionStyle
    let speed: Double
    let dockMovesWithSpace: Bool
    let isSelected: Bool
    let select: () -> Void

    @StateObject private var hover = HoverState()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
        let wellShape = RoundedRectangle(
            cornerRadius: SettingsLayout.cardRadius - SettingsLayout.cardPadding / 2, style: .continuous
        )

        Button(action: select) {
            VStack(alignment: .leading, spacing: 10) {
                TransitionPreview(style: style, speed: speed, dockMovesWithSpace: dockMovesWithSpace)
                    .frame(width: SettingsLayout.wellSize.width, height: SettingsLayout.wellSize.height)
                    .background(wellShape.fill(Color.primary.opacity(0.045)))
                    .overlay(wellShape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(style.title)
                            .font(.system(size: 13, weight: .semibold))
                        Text(style.tagline)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.2))
                }
                .padding(.horizontal, 2)
            }
            .padding(SettingsLayout.cardPadding)
            .frame(width: SettingsLayout.cardWidth, alignment: .leading)
            .background(
                shape
                    .fill(isSelected
                        ? Color.accentColor.opacity(0.12)
                        : Color.primary.opacity(hover.isHovered ? 0.06 : 0.03))
                    .animation(hover.isHovered ? nil : .easeOut(duration: 0.15), value: hover.isHovered)
            )
            .overlay(
                shape.strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08),
                    lineWidth: isSelected ? 1.5 : 1
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
        .accessibilityLabel(style.title)
        .accessibilityHint(style.detail)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: Side column

private struct SideColumn: View {
    @Bindable var settings: AppSettings
    let status: AppStatus
    let close: () -> Void

    private var opensAtLogin: Binding<Bool> {
        Binding(get: { status.opensAtLogin }, set: { status.setOpensAtLogin($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if status.needsPermissions {
                PermissionCard(status: status)
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Motion")
                Group {
                    VStack(spacing: 14) {
                        SliderRow(title: "Speed", value: $settings.speed, range: AppSettings.speedRange)
                            .disabled(!settings.transition.isDrawn)
                        SliderRow(
                            title: "Swipe sensitivity", value: $settings.sensitivity,
                            range: AppSettings.sensitivityRange
                        )
                        .disabled(!settings.transition.isCustom)
                    }
                    .padding(14)
                }
                .groupBox()
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Behavior")
                VStack(spacing: 0) {
                    SwitchRow(title: "Dock and menu bar move along", isOn: $settings.dockMovesWithSpace)
                        .disabled(!settings.transition.isDrawn)
                    RowDivider()
                    SwitchRow(title: "Rounded screen corners", isOn: $settings.roundedCorners)
                        .disabled(!settings.transition.isDrawn)
                    RowDivider()
                    SwitchRow(title: "Open at login", isOn: opensAtLogin)
                    RowDivider()
                    // Never disabled: with the icon hidden, this window is the only way back to it.
                    SwitchRow(title: "Show in menu bar", isOn: $settings.showsMenuBarIcon)
                }
                .groupBox()
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button {
                    status.captureSpaces()
                } label: {
                    Label("Recapture Spaces", systemImage: "arrow.triangle.2.circlepath")
                }
                .controlSize(.large)
                .disabled(!status.isActive || !settings.transition.isDrawn)
                .help("Take fresh pictures of every space, used by the drawn transitions")

                Spacer(minLength: 0)

                Button("Done", action: close)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct PermissionCard: View {
    let status: AppStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.orange)
                Text("Two permissions needed")
                    .font(.system(size: 13, weight: .semibold))
            }
            PermissionRow(
                title: "Accessibility", granted: status.hasAccessibility,
                url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            )
            PermissionRow(
                title: "Screen Recording", granted: status.hasScreenRecording,
                url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            )
            HStack {
                Text("Screen Recording needs a relaunch.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Button("Relaunch") { status.relaunch() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayout.groupRadius, style: .continuous)
                .fill(Color.orange.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsLayout.groupRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let url: String

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted ? Color.green : Color.secondary)
            Text(title)
                .font(.system(size: 12.5))
            Spacer()
            if granted {
                Text("Allowed")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Button("Allow…") {
                    if let url = URL(string: url) { NSWorkspace.shared.open(url) }
                }
                .controlSize(.small)
            }
        }
    }
}

// MARK: Rows

extension View {
    /// A grouped panel, like a section of System Settings, drawn on the blur.
    func groupBox() -> some View {
        let shape = RoundedRectangle(cornerRadius: SettingsLayout.groupRadius, style: .continuous)
        return self
            .background(shape.fill(Color.primary.opacity(0.04)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

struct RowDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
            .padding(.leading, 14)
    }
}

/// The name and the value on one line, the slider below. The slider moves in equal steps of "twice as much".
private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.isEnabled) private var isEnabled

    private var exponent: Binding<Double> {
        Binding(
            get: { log2(value) },
            set: { newValue in
                // A small catch at normal, which is hard to find by hand.
                let snapped = abs(newValue) < 0.05 ? 0 : newValue
                let next = min(max(pow(2, snapped), range.lowerBound), range.upperBound)
                if next != value { value = next }
            }
        )
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5))
                Spacer()
                Text(String(format: "%.1f×", value))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(abs(value - 1) < 0.01 ? Color.secondary : Color.accentColor)
            }
            GlassSlider(value: exponent, range: log2(range.lowerBound)...log2(range.upperBound))
                .accessibilityLabel(title)
                .accessibilityValue(String(format: "%.1f times", value))
        }
        .opacity(isEnabled ? 1 : 0.4)
    }
}

struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
                .font(.system(size: 12.5))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .opacity(isEnabled ? 1 : 0.4)
    }
}
