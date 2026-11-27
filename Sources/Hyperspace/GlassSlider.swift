import AppKit
import SwiftUI

// MARK: - Slider

/// A slider with a Liquid Glass thumb. The thumb gets larger while it is held, and the track shows through it.
struct GlassSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var press = PressState()

    private static let thumbSize = CGSize(width: 26, height: 16)
    private static let trackHeight: CGFloat = 4
    private static let height: CGFloat = 22

    private var fraction: CGFloat {
        CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
    }

    var body: some View {
        GeometryReader { geometry in
            // The thumb stays inside the track, so its centre moves over this distance.
            let travel = max(geometry.size.width - Self.thumbSize.width, 1)
            let thumbX = travel * min(max(fraction, 0), 1)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: Self.trackHeight)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: thumbX + Self.thumbSize.width / 2, height: Self.trackHeight)
                thumb
                    .scaleEffect(press.isPressed ? 1.3 : 1)
                    // Larger at once under the pointer, and back with a small bounce when it lets go.
                    .animation(
                        press.isPressed ? .easeOut(duration: 0.1) : .spring(response: 0.3, dampingFraction: 0.6),
                        value: press.isPressed
                    )
                    .offset(x: thumbX)
            }
            .frame(height: geometry.size.height)
            .overlay(
                PointerTracker(isEnabled: isEnabled) { phase, x in
                    track(phase, x: x, thumbCentre: thumbX + Self.thumbSize.width / 2, travel: travel)
                }
            )
        }
        .frame(height: Self.height)
        .accessibilityRepresentation {
            Slider(value: $value, in: range)
        }
    }

    @ViewBuilder private var thumb: some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .frame(width: Self.thumbSize.width, height: Self.thumbSize.height)
                .glassEffect(press.isPressed ? .clear : .regular, in: Capsule())
        } else {
            Capsule()
                .fill(Color.white)
                .frame(width: Self.thumbSize.width, height: Self.thumbSize.height)
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
        }
    }

    private func track(_ phase: PointerTracker.Phase, x: CGFloat, thumbCentre: CGFloat, travel: CGFloat) {
        switch phase {
        case .began:
            // A press on the thumb keeps the thumb where it is. A press on the track brings the thumb there.
            let distance = x - thumbCentre
            press.grabOffset = abs(distance) <= Self.thumbSize.width / 2 ? distance : 0
            press.isPressed = true
            if press.grabOffset != 0 { return }
        case .changed:
            break
        case .ended:
            press.isPressed = false
            return
        }
        let centre = x - press.grabOffset
        let fraction = min(max((centre - Self.thumbSize.width / 2) / travel, 0), 1)
        value = range.lowerBound + Double(fraction) * (range.upperBound - range.lowerBound)
    }
}

private final class PressState: ObservableObject {
    @Published var isPressed = false
    /// Where on the thumb the pointer took hold, from the centre of the thumb.
    var grabOffset: CGFloat = 0
}

/// Reports a press and a drag, with the horizontal position in the view.
///
/// An AppKit view and not a SwiftUI gesture, so a drag here can never be taken for a drag of the window.
private struct PointerTracker: NSViewRepresentable {
    enum Phase {
        case began, changed, ended
    }

    var isEnabled: Bool
    var onEvent: (Phase, CGFloat) -> Void

    final class TrackerView: NSView {
        var isEnabled = true
        var onEvent: (Phase, CGFloat) -> Void = { _, _ in }
        private var isTracking = false

        override var mouseDownCanMoveWindow: Bool { false }
        // The first click on a window that is not in front already moves the thumb.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            isTracking = true
            send(.began, event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard isTracking else { return }
            send(.changed, event)
        }

        override func mouseUp(with event: NSEvent) {
            guard isTracking else { return }
            isTracking = false
            send(.ended, event)
        }

        private func send(_ phase: Phase, _ event: NSEvent) {
            onEvent(phase, convert(event.locationInWindow, from: nil).x)
        }
    }

    func makeNSView(context: Context) -> TrackerView { TrackerView() }

    func updateNSView(_ view: TrackerView, context: Context) {
        view.isEnabled = isEnabled
        view.onEvent = onEvent
    }
}

/// The Command Line Tools have no support for `@State`, so the hover state is an object.
final class HoverState: ObservableObject {
    @Published var isHovered = false
}

