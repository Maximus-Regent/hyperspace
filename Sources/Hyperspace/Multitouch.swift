import CoreGraphics
import Foundation
import IOKit
import os

/// One trackpad report. The centre of the fingers in contact is normalized 0...1 on each axis.
struct TouchFrame {
    let device: UInt
    let timestamp: Double
    let count: Int
    let centroid: CGPoint
    /// The registration this frame came from. Frames of an earlier one are dropped. See `MultitouchMonitor.start`.
    let generation: Int
    /// When the multitouch thread had it, for the delivery time in `Perf`.
    let received: CFTimeInterval
    /// Contacts left out of `count` and `centroid`: palms, and a resting thumb. See `PalmRejection`.
    let rejected: Int
}

/// Raw trackpad contacts through the private MultitouchSupport framework.
final class MultitouchMonitor {
    static let shared = MultitouchMonitor()

    /// Called on the main thread. Only frames with 3+ fingers, plus the first frame after, are delivered.
    var onFrame: ((TouchFrame) -> Void)?
    /// Called on the main thread after the devices were registered again. A gesture in progress is gone.
    var onRestart: (() -> Void)?
    /// Called on the main thread when a multitouch device was added or removed.
    var onDevicesChanged: (() -> Void)?

    private typealias DeviceRef = UnsafeMutableRawPointer
    fileprivate typealias ContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterFn = @convention(c) (DeviceRef, ContactCallback) -> Void
    private typealias StartFn = @convention(c) (DeviceRef, Int32) -> Int32
    private typealias StopFn = @convention(c) (DeviceRef) -> Int32
    private typealias IsRunningFn = @convention(c) (DeviceRef) -> Bool
    private typealias GetIDFn = @convention(c) (DeviceRef, UnsafeMutablePointer<UInt64>) -> Int32

    private var createList: CreateListFn?
    private var register: RegisterFn?
    private var unregister: RegisterFn?
    private var startDevice: StartFn?
    private var stopDevice: StopFn?
    private var isRunning: IsRunningFn?
    private var getDeviceID: GetIDFn?

    private var deviceList: CFArray?
    private var devices: [DeviceRef] = []
    private var deviceIDs: [UInt64] = []

    /// State the multitouch threads share with the main thread.
    fileprivate struct Shared {
        var deliversFrames = false
        var tracking: Set<UInt> = []
        var generation = 0
    }
    fileprivate let shared = OSAllocatedUnfairLock(initialState: Shared())

    /// An inactive app has no gesture to deliver to the main thread.
    func setDeliveryEnabled(_ enabled: Bool) {
        shared.withLock { $0.deliversFrames = enabled }
    }

    /// The registration that frames on the main thread must come from.
    private(set) var generation = 0
    private(set) var deviceCount = 0

    private var notificationPort: IONotificationPortRef?
    private var notificationIterators: [io_iterator_t] = []
    private var pendingDeviceCheck = false

    private init() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW) else { return }
        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        createList = symbol("MTDeviceCreateList", CreateListFn.self)
        register = symbol("MTRegisterContactFrameCallback", RegisterFn.self)
        unregister = symbol("MTUnregisterContactFrameCallback", RegisterFn.self)
        startDevice = symbol("MTDeviceStart", StartFn.self)
        stopDevice = symbol("MTDeviceStop", StopFn.self)
        isRunning = symbol("MTDeviceIsRunning", IsRunningFn.self)
        getDeviceID = symbol("MTDeviceGetDeviceID", GetIDFn.self)
    }

    var isAvailable: Bool {
        createList != nil && register != nil && startDevice != nil
    }

    /// Starts listening on every multitouch device, unless it already listens on exactly the devices there are.
    ///
    /// A restart is not free: MultitouchSupport keeps the stack of each thread it ends mapped, about 33 KB a
    /// device, so restarting on every wake and every display change grows the app with no end.
    /// Returns false when no device is found.
    @discardableResult
    func start() -> Bool {
        guard let createList, let register, let startDevice else { return false }
        guard let list = createList()?.takeRetainedValue() else {
            stop()
            return false
        }
        let found = Self.devices(in: list)
        let ids = found.map(id(of:))
        let unchanged = !devices.isEmpty && ids == deviceIDs && !ids.contains(0)
            && devices.allSatisfy { isRunning?($0) ?? true }
        if unchanged {
            return true
        }

        let hadDevices = !devices.isEmpty
        stop()
        deviceList = list
        generation += 1
        let generation = generation
        shared.withLock {
            $0.tracking.removeAll()
            $0.generation = generation
        }
        for device in found {
            register(device, contactCallback)
            _ = startDevice(device, 0)
            devices.append(device)
        }
        deviceIDs = ids
        deviceCount = devices.count
        if hadDevices {
            onRestart?()
        }
        return !devices.isEmpty
    }

    func stop() {
        for device in devices {
            unregister?(device, contactCallback)
            _ = stopDevice?(device)
        }
        devices.removeAll()
        deviceIDs.removeAll()
        deviceList = nil
        deviceCount = 0
        shared.withLock { $0.tracking.removeAll() }
    }

    /// The touch surfaces in the list. Not every multitouch device is one: a MacBook also lists "Kiwi",
    /// a built-in device with a 1 x 1 sensor. Starting that one makes the trackpad service inside
    /// WindowServer fail an assertion over and over (about 150 times a minute, with no finger on the
    /// trackpad), which costs WindowServer time for as long as the app runs. A trackpad has a sensor grid.
    private static func devices(in list: CFArray) -> [DeviceRef] {
        (0..<CFArrayGetCount(list)).compactMap { index -> DeviceRef? in
            guard let raw = CFArrayGetValueAtIndex(list, index) else { return nil }
            let device = UnsafeMutableRawPointer(mutating: raw)
            return isTouchSurface(device) ? device : nil
        }
    }

    private typealias SensorDimensionsFn = @convention(c) (DeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32

    private static let sensorDimensions: SensorDimensionsFn? = {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW), let pointer = dlsym(handle, "MTDeviceGetSensorDimensions") else { return nil }
        return unsafeBitCast(pointer, to: SensorDimensionsFn.self)
    }()

    private static func isTouchSurface(_ device: DeviceRef) -> Bool {
        // Without the function, keep the old behaviour: every device.
        guard let sensorDimensions else { return true }
        var rows: Int32 = 0
        var columns: Int32 = 0
        guard sensorDimensions(device, &rows, &columns) == 0 else { return true }
        return rows > 1 && columns > 1
    }

    /// 0 when unknown.
    private func id(of device: DeviceRef) -> UInt64 {
        var id: UInt64 = 0
        guard let getDeviceID, getDeviceID(device, &id) == 0 else { return 0 }
        return id
    }

    /// Tells `onDevicesChanged` when a trackpad is connected or disconnected, with no polling.
    func watchDevices() {
        guard notificationPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notificationPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port, type, IOServiceMatching("AppleMultitouchDevice"), { context, iterator in
                    guard let context else { return }
                    let monitor = Unmanaged<MultitouchMonitor>.fromOpaque(context).takeUnretainedValue()
                    MultitouchMonitor.drain(iterator)
                    monitor.scheduleDeviceCheck()
                }, context, &iterator
            )
            guard result == KERN_SUCCESS else { continue }
            // The notifications start only after the first drain.
            Self.drain(iterator)
            notificationIterators.append(iterator)
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let object = IOIteratorNext(iterator), object != 0 {
            IOObjectRelease(object)
        }
    }

    /// A device comes with several services at once: look one time, a moment later.
    private func scheduleDeviceCheck() {
        guard !pendingDeviceCheck else { return }
        pendingDeviceCheck = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pendingDeviceCheck = false
            self?.onDevicesChanged?()
        }
    }
}

// Layout of one contact in the frame callback (MTTouch, 96 bytes):
//   20: int32 state (3 = making contact, 4 = touching)
//   24: int32 part of the hand (1 thumb, 2 to 5 fingers, higher: palm or other, 0: not known yet)
//   32: float normalized x, 36: float normalized y
//   60: float major axis, 64: float minor axis of the contact ellipse, in millimetres
private let touchStride = 96
private let stateOffset = 20
private let handPartOffset = 24
private let xOffset = 32
private let yOffset = 36
private let majorAxisOffset = 60
private let minorAxisOffset = 64

private let contactCallback: MultitouchMonitor.ContactCallback = { device, touches, count, timestamp, _ in
    let monitor = MultitouchMonitor.shared
    let deviceID = UInt(bitPattern: device)

    var contacts = 0
    var x: CGFloat = 0
    var y: CGFloat = 0
    var palms = 0
    var thumbs = 0
    var thumbX: CGFloat = 0
    var thumbY: CGFloat = 0
    if let touches, count > 0 {
        for index in 0..<Int(count) {
            let touch = touches + index * touchStride
            let state = touch.load(fromByteOffset: stateOffset, as: Int32.self)
            guard state == 3 || state == 4 else { continue }
            let kind = PalmRejection.classify(
                code: touch.load(fromByteOffset: handPartOffset, as: Int32.self),
                majorAxis: touch.load(fromByteOffset: majorAxisOffset, as: Float.self),
                minorAxis: touch.load(fromByteOffset: minorAxisOffset, as: Float.self)
            )
            if kind == .palm {
                palms += 1
                continue
            }
            let px = CGFloat(touch.load(fromByteOffset: xOffset, as: Float.self))
            let py = CGFloat(touch.load(fromByteOffset: yOffset, as: Float.self))
            contacts += 1
            x += px
            y += py
            if kind == .thumb {
                thumbs += 1
                thumbX += px
                thumbY += py
            }
        }
    }
    // A thumb can be part of a swipe. Only when it makes more fingers than a swipe has is it a thumb at rest.
    var rejected = palms
    if contacts > 4, thumbs > 0, contacts - thumbs >= 3 {
        contacts -= thumbs
        x -= thumbX
        y -= thumbY
        rejected += thumbs
    }

    // Only the first frame below three fingers is needed to end a gesture.
    let tracking = contacts >= 3
    let generation = monitor.shared.withLock { shared -> Int? in
        guard shared.deliversFrames else { return nil }
        if tracking {
            shared.tracking.insert(deviceID)
        } else if shared.tracking.remove(deviceID) == nil {
            return nil
        }
        return shared.generation
    }
    guard let generation else { return 0 }

    let centroid = contacts == 0 ? CGPoint.zero : CGPoint(x: x / CGFloat(contacts), y: y / CGFloat(contacts))
    let frame = TouchFrame(
        device: deviceID, timestamp: timestamp, count: contacts, centroid: centroid, generation: generation,
        received: Perf.now, rejected: rejected
    )
    DispatchQueue.main.async {
        // A frame that waited in the queue while the devices were registered again belongs to no gesture now.
        guard frame.generation == monitor.generation else { return }
        let start = Perf.now
        Perf.us("touch.delivery", since: frame.received)
        if frame.rejected > 0 { Perf.mark("touch.rejected", Double(frame.rejected)) }
        monitor.onFrame?(frame)
        Perf.us("touch.handle", since: start)
    }
    return 0
}
