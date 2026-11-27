import CoreGraphics
import Foundation
import QuartzCore

/// Turns raw touch frames into a horizontal three (or four) finger drag.
/// All distances are fractions of the trackpad width; positive is to the right.
final class SwipeRecognizer {
    /// Three fingers are down, direction not known yet.
    var onArm: (() -> Void)?
    /// The touch ended, or became something else, before a horizontal drag started.
    var onDisarm: (() -> Void)?
    var onBegin: (() -> Void)?
    var onChange: ((_ dx: CGFloat) -> Void)?
    /// `velocity` is trackpad widths per second. `cancelled` means the drag must snap back.
    var onEnd: ((_ velocity: CGFloat, _ cancelled: Bool) -> Void)?

    private enum State {
        case idle
        case pending
        case active
        /// Wait for the fingers to lift.
        case ignored
    }

    /// The finger counts that switch spaces, from the trackpad settings of macOS. Nil: none do.
    /// See `TrackpadGestures`.
    var fingerRange: ClosedRange<Int>? = 3...4 {
        didSet {
            if fingerRange != oldValue { reset() }
        }
    }

    /// The number of fingers in the last frame, for the log of a release.
    private(set) var lastFingerCount = 0
    /// The most contacts left out of one frame of this gesture (palms, a resting thumb).
    private(set) var rejectedInGesture = 0

    private var state = State.idle
    private var device: UInt = 0
    /// When the device of the gesture last sent a frame, on the main thread's clock.
    private var lastDeviceFrame: CFTimeInterval = 0
    private var fingerCount = 0
    private var start = CGPoint.zero
    private var origin: CGFloat = 0
    private var lastDX: CGFloat = 0
    private var history: [(time: Double, dx: CGFloat)] = []

    func handle(_ frame: TouchFrame) {
        guard let fingerRange else { return }
        let now = CACurrentMediaTime()
        if state != .idle, frame.device != device {
            // The device of this gesture can be gone (asleep, disconnected) with no lift frame. A touch that
            // was not a drag yet is safe to drop. A drag is ended by the controller's watchdog.
            guard state != .active, now - lastDeviceFrame > 0.5 else { return }
            let wasPending = state == .pending
            state = .idle
            if wasPending { onDisarm?() }
        }
        lastDeviceFrame = now

        let count = frame.count
        lastFingerCount = count
        if state == .idle { rejectedInGesture = 0 }
        rejectedInGesture = max(rejectedInGesture, frame.rejected)
        let centroid = frame.centroid

        switch state {
        case .idle:
            guard count >= fingerRange.lowerBound else { return }
            device = frame.device
            guard count <= fingerRange.upperBound else {
                state = .ignored
                return
            }
            state = .pending
            fingerCount = count
            start = centroid
            onArm?()

        case .pending:
            if count < fingerRange.lowerBound {
                state = .idle
                onDisarm?()
                return
            }
            if count > fingerRange.upperBound {
                state = .ignored
                onDisarm?()
                return
            }
            if count != fingerCount {
                fingerCount = count
                start = centroid
                return
            }
            let dx = centroid.x - start.x
            let dy = centroid.y - start.y
            if abs(dx) >= Config.directionSlop, abs(dx) > abs(dy) * 1.2 {
                state = .active
                // Measure from here so the first frame does not jump by the slop distance.
                origin = centroid.x
                lastDX = 0
                history.removeAll(keepingCapacity: true)
                history.append((frame.timestamp, 0))
                onBegin?()
            } else if abs(dy) >= Config.directionSlop {
                state = .ignored
                onDisarm?()
            }

        case .active:
            if count < fingerRange.lowerBound {
                // The lift frame is not used for position: the centroid jumps when a finger leaves.
                let velocity = releaseVelocity(at: frame.timestamp)
                state = .idle
                onEnd?(velocity, false)
                return
            }
            if count > fingerRange.upperBound {
                state = .ignored
                onEnd?(0, true)
                return
            }
            if count != fingerCount {
                fingerCount = count
                origin = centroid.x - lastDX
            }
            let dx = centroid.x - origin
            lastDX = dx
            history.append((frame.timestamp, dx))
            while let first = history.first, frame.timestamp - first.time > 0.1, history.count > 2 {
                history.removeFirst()
            }
            onChange?(dx)

        case .ignored:
            if count < fingerRange.lowerBound {
                state = .idle
            }
        }
    }

    /// Ends an active drag from outside, for example when frames stop arriving.
    func reset() {
        state = .idle
        history.removeAll(keepingCapacity: true)
    }

    private func releaseVelocity(at time: Double) -> CGFloat {
        guard let first = history.first, let last = history.last else { return 0 }
        let span = last.time - first.time
        // Fingers that stopped before the lift have no velocity.
        guard span > 0.012, time - last.time < 0.08 else { return 0 }
        return (last.dx - first.dx) / CGFloat(span)
    }
}
