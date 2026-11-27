import AppKit
import Compression
import ScreenCaptureKit

/// A full-screen image of one space.
struct Snapshot {
    /// The screen as it looks, window shadows included.
    let image: CGImage
    /// The area around the camera with the island removed. It goes on top of `image`.
    var patch: CGImage?
    /// Where `patch` goes, in points from the top left of the screen.
    var patchFrame = CGRect.zero
    /// False when the image stops below the Dock: it has no Dock, no menu bar and no island.
    /// The overlay must then be below the Dock too, so the real ones show on top of it.
    var includesDock = true
    /// When the capture began. Waiting for the island must not make an old image fresh.
    var capturedAt = CACurrentMediaTime()

    /// Only images checked against the live Space ID can stand in for an earlier stability sample.
    var verifiedSpace = false
    let fingerprint = DesktopFingerprint()

    /// Bytes of pixels this keeps in memory.
    var byteCount: Int {
        DesktopFingerprint.capacity + image.bytesPerRow * image.height + (patch.map { $0.bytesPerRow * $0.height } ?? 0)
    }
}

/// Filled only on the sample queue. It never holds the full image.
final class DesktopFingerprint {
    fileprivate static let width = 96
    fileprivate static let height = 60
    static let capacity = width * height * 4
    fileprivate var pixels: [UInt8]?
}

/// A snapshot that uses less memory: the same pixels, compressed with no loss. Use from any thread.
///
/// A full-screen image is about 34 MB on a 3600 x 2364 display. The app keeps one for each space, and it
/// draws only the spaces near the current one. The others wait in this form.
struct PackedSnapshot {
    private let data: NSData
    private let width: Int
    private let height: Int
    private let bitsPerComponent: Int
    private let bitsPerPixel: Int
    private let bytesPerRow: Int
    private let colorSpace: CGColorSpace
    private let bitmapInfo: CGBitmapInfo
    private let shouldInterpolate: Bool
    private let intent: CGColorRenderingIntent
    private let patch: CGImage?
    private let patchFrame: CGRect
    let includesDock: Bool
    private let capturedAt: CFTimeInterval

    /// Bytes in memory, and bytes of the image this was made from.
    var byteCount: Int { data.length + (patch.map { $0.bytesPerRow * $0.height } ?? 0) }
    var fullByteCount: Int { bytesPerRow * height }

    /// Nil when the pixels cannot be read, or when the result is not much smaller.
    init?(_ snapshot: Snapshot) {
        let image = snapshot.image
        let size = image.bytesPerRow * image.height
        let limit = size - size / 4
        guard let colorSpace = image.colorSpace, let pixels = image.dataProvider?.data,
              CFDataGetLength(pixels) >= size, let source = CFDataGetBytePtr(pixels),
              let buffer = malloc(limit)
        else { return nil }
        let written = withExtendedLifetime(pixels) {
            compression_encode_buffer(buffer.assumingMemoryBound(to: UInt8.self), limit, source, size, nil, COMPRESSION_LZ4)
        }
        // Give back the unused pages. A photo that does not fit in the budget stays uncompressed.
        guard written > 0, written < limit, let trimmed = realloc(buffer, written) else {
            free(buffer)
            return nil
        }
        data = NSData(bytesNoCopy: trimmed, length: written, freeWhenDone: true)
        width = image.width
        height = image.height
        bitsPerComponent = image.bitsPerComponent
        bitsPerPixel = image.bitsPerPixel
        bytesPerRow = image.bytesPerRow
        self.colorSpace = colorSpace
        bitmapInfo = image.bitmapInfo
        shouldInterpolate = image.shouldInterpolate
        intent = image.renderingIntent
        patch = snapshot.patch
        patchFrame = snapshot.patchFrame
        includesDock = snapshot.includesDock
        capturedAt = snapshot.capturedAt
    }

    /// The snapshot this was made from, with the same pixels. About 15 ms for a full-screen image.
    func unpacked() -> Snapshot? {
        let size = fullByteCount
        guard let buffer = malloc(size) else { return nil }
        let written = withExtendedLifetime(data) {
            compression_decode_buffer(
                buffer.assumingMemoryBound(to: UInt8.self), size, data.bytes.assumingMemoryBound(to: UInt8.self),
                data.length, nil, COMPRESSION_LZ4
            )
        }
        guard written == size else {
            free(buffer)
            return nil
        }
        let pixels = NSData(bytesNoCopy: buffer, length: size, freeWhenDone: true)
        guard let provider = CGDataProvider(data: pixels),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: bitsPerComponent, bitsPerPixel: bitsPerPixel,
                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo, provider: provider,
                  decode: nil, shouldInterpolate: shouldInterpolate, intent: intent
              )
        else { return nil }
        return Snapshot(image: image, patch: patch, patchFrame: patchFrame, includesDock: includesDock, capturedAt: capturedAt)
    }

    /// True when both are the same stored data, not only equal data.
    func isSame(as other: PackedSnapshot) -> Bool {
        data === other.data
    }
}

/// Captures displays. Use from the main thread.
///
/// The window list preserves shadows and can leave the island out of the composite.
/// The separate island patch is for systems where the filtered window list is unavailable.
final class Snapshotter {
    /// The system process that draws the island, in a full-screen window above the menu bar.
    /// The island does not move with a space, so it must not be in the image of one.
    private static let islandOwnerBundleID = "com.apple.MenuBarAgent"
    private static let menuBarWindowLayer = 24

    private var displays: [CGDirectDisplayID: SCDisplay] = [:]
    private var islandWindows: [SCWindow] = []
    /// Windows of this app that are on screen (the overlay).
    private var ownWindows: [SCWindow] = []
    /// What a capture is for. Callers share a running capture only when they ask for the same thing:
    /// the same display, the same space, and the same kind of image.
    private struct CaptureKey: Hashable {
        let displayID: CGDirectDisplayID
        let includeDock: Bool
        /// The space the caller believes is on screen. Nil: any.
        let spaceID: UInt64?
    }

    /// The images of one capture that are in so far. Removed when the capture ends or is given up, so a
    /// late answer from the capture service has nowhere to keep its image.
    private final class Request {
        let key: CaptureKey
        var waiters: [(Snapshot?) -> Void]
        var timeout: Timer?
        var screenImage: CGImage?
        var patch: CGImage?
        let started = CACurrentMediaTime()
        init(key: CaptureKey, completion: @escaping (Snapshot?) -> Void) {
            self.key = key
            waiters = [completion]
        }
    }

    private var requests: [Int: Request] = [:]
    private var lastCaptureNumber = 0
    /// A capture takes much less than 0.1 s. The capture service can stop answering, and then the
    /// callers must not wait with no end.
    private static let captureTimeout: Double = 2

    /// A finished capture cancels its deadline, so it does not wake the app two seconds later.
    private static func deadline(_ expired: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: captureTimeout, repeats: false) { _ in expired() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Loads the display and window lists. It is slow, so do it before the first swipe.
    func refreshDisplays(_ completion: (() -> Void)? = nil) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            DispatchQueue.main.async {
                if let self, let content {
                    self.displays = content.displays.reduce(into: [:]) { $0[$1.displayID] = $1 }
                    self.islandWindows = content.windows.filter {
                        $0.owningApplication?.bundleIdentifier == Self.islandOwnerBundleID
                            && $0.windowLayer > Self.menuBarWindowLayer
                    }
                    let pid = ProcessInfo.processInfo.processIdentifier
                    self.ownWindows = content.windows.filter { $0.owningApplication?.processID == pid }
                }
                completion?()
            }
        }
    }

    /// Captures one display. Calls made while a capture of the same kind runs share its result.
    ///
    /// With `includeDock` false the image has only what is below the Dock. If that is not possible,
    /// the result is the full screen: look at `includesDock` of the snapshot.
    /// `spaceID` is the space the caller expects to capture. It only keeps captures for different spaces apart.
    func capture(
        screen: NSScreen, includeDock: Bool = true, spaceID: UInt64? = nil, completion: @escaping (Snapshot?) -> Void
    ) {
        let key = CaptureKey(displayID: screen.displayID, includeDock: includeDock, spaceID: spaceID)
        if let running = requests.values.first(where: { $0.key == key }) {
            running.waiters.append(completion)
            return
        }
        lastCaptureNumber += 1
        let number = lastCaptureNumber
        let request = Request(key: key, completion: completion)
        requests[number] = request
        let displayID = key.displayID

        request.timeout = Self.deadline { [weak self] in
            guard let self, self.requests[number] != nil else { return }
            // The display and window lists can be the cause, so the next capture loads them again.
            self.displays[displayID] = nil
            self.finish(number, nil)
        }

        if includeDock {
            captureScreen(screen, number)
        } else {
            captureBelowDock(screen: screen) { [weak self] snapshot in
                guard let self, self.requests[number] != nil else { return }
                if let snapshot {
                    self.finish(number, snapshot)
                } else {
                    self.captureScreen(screen, number)
                }
            }
        }
    }

    /// The full screen, as it looks.
    private func captureScreen(_ screen: NSScreen, _ number: Int) {
        let bounds = CGDisplayBounds(screen.displayID)
        guard let region = Self.islandRegion(on: screen), let imageFromArray = Self.imageFromArray else {
            captureWithPatch(screen, number)
            return
        }
        let strip = region.frame.offsetBy(dx: bounds.minX, dy: bounds.minY)
        Self.captureQueue.async { [weak self] in
            let image = Perf.timed("windowlist.screen") { Self.screenWithoutIsland(bounds, strip: strip, using: imageFromArray) }
            DispatchQueue.main.async {
                guard let self, let request = self.requests[number] else { return }
                if let image {
                    self.finish(number, Snapshot(image: image, capturedAt: request.started))
                } else {
                    self.captureWithPatch(screen, number)
                }
            }
        }
    }

    private typealias ImageFromArrayFn = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    private static let imageFromArray: ImageFromArrayFn? = {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray") else { return nil }
        return unsafeBitCast(pointer, to: ImageFromArrayFn.self)
    }()

    private static func screenWithoutIsland(_ bounds: CGRect, strip: CGRect, using makeImage: ImageFromArrayFn) -> CGImage? {
        let owners = NSRunningApplication.runningApplications(withBundleIdentifier: islandOwnerBundleID)
        guard !owners.isEmpty else { return windowListImage?(bounds, 1, 0, 0)?.takeRetainedValue() }
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary],
              !windows.isEmpty else { return nil }
        // The array contains window numbers as pointers, in front-to-back order. They are not CFNumbers.
        let ids = CFArrayCreateMutable(nil, windows.count, nil)!
        for window in windows {
            guard let number = (window[kCGWindowNumber] as? NSNumber)?.uint32Value else { return nil }
            if let layer = (window[kCGWindowLayer] as? NSNumber)?.intValue, layer > menuBarWindowLayer,
               let pid = (window[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
               owners.contains(where: { $0.processIdentifier == pid }) {
                guard let info = window[kCGWindowBounds] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: info) else { return nil }
                if frame == bounds || strip.contains(frame) { continue }
                // A window crossing the edge of the strip might also draw elsewhere. Patch only the strip.
                if frame.intersects(strip) { return nil }
            }
            CFArrayAppendValue(ids, UnsafeRawPointer(bitPattern: UInt(number)))
        }
        guard CFArrayGetCount(ids) > 0 else { return nil }
        let image = makeImage(bounds, ids, 0)?.takeRetainedValue()
        if image != nil { Perf.mark("capture.islandWindows", Double(windows.count - CFArrayGetCount(ids))) }
        return image
    }

    private func captureWithPatch(_ screen: NSScreen, _ number: Int) {
        let displayID = screen.displayID
        let region = Self.islandRegion(on: screen)
        guard let windowListImage = Self.windowListImage else {
            finish(number, nil)
            return
        }
        var outstanding = 1

        // A timeout drops both partial images. The callbacks only hold the request number.
        let done: () -> Void = { [weak self] in
            outstanding -= 1
            guard outstanding == 0, let self, let request = self.requests[number] else { return }
            guard let image = request.screenImage else {
                self.displays[displayID] = nil
                self.finish(number, nil)
                return
            }
            self.finish(number, Snapshot(
                image: image, patch: request.patch, patchFrame: region?.frame ?? .zero, capturedAt: request.started
            ))
        }

        // The window list preserves shadows. SCScreenshotManager.captureImage(in:) leaks a full-screen
        // IOSurface per call on macOS 27.
        let bounds = CGDisplayBounds(displayID)
        Self.captureQueue.async { [weak self] in
            let onScreenOnly: UInt32 = 1 << 0
            let start = Perf.now
            let image = windowListImage(bounds, onScreenOnly, 0, 0)?.takeRetainedValue()
            Perf.ms("windowlist.screen", since: start)
            DispatchQueue.main.async {
                self?.requests[number]?.screenImage = image
                done()
            }
        }
        guard let region else { return }
        outstanding += 1
        // The full screen can be captured while ScreenCaptureKit looks for the island window.
        let addPatch = { [weak self] in
            guard let self, self.requests[number] != nil else { return }
            guard let display = self.displays[displayID] else {
                // The patch needs the display list. The full-screen image does not: keep it, with no patch.
                done()
                return
            }
            guard !self.islandWindows.isEmpty else {
                done()
                return
            }
            self.capturePatch(display: display, excluding: self.islandWindows, region: region) { [weak self] image in
                self?.requests[number]?.patch = image
                done()
            }
        }
        if displays[displayID] == nil {
            refreshDisplays(addPatch)
        } else {
            addPatch()
        }
    }

    private struct PatchRegion {
        let frame: CGRect
        let sourceRect: CGRect
        let size: CGSize
        let crop: CGRect
    }

    private func capturePatch(
        display: SCDisplay, excluding windows: [SCWindow], region: PatchRegion, completion: @escaping (CGImage?) -> Void
    ) {
        // Capturing only these pixels avoids a second full-screen surface and a bitmap copy on the main thread.
        Self.patchQueue.async {
            let filter = SCContentFilter(display: display, excludingWindows: windows)
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = region.sourceRect
            configuration.width = Int(region.size.width)
            configuration.height = Int(region.size.height)
            configuration.showsCursor = false
            configuration.captureResolution = .best
            configuration.colorSpaceName = CGColorSpace.displayP3
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in
                let patch: CGImage?
                if let image, image.width == Int(region.size.width), image.height == Int(region.size.height) {
                    patch = region.crop == CGRect(origin: .zero, size: region.size) ? image : image.cropping(to: region.crop)
                } else {
                    patch = nil
                }
                DispatchQueue.main.async { completion(patch) }
            }
        }
    }

    // MARK: - Capture below the overlay

    private typealias WindowListImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImage`. It is not in the current SDK, but it is the one capture that can take
    /// "everything below this window" with window shadows.
    private static let windowListImage: WindowListImageFn? = {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(pointer, to: WindowListImageFn.self)
    }()

    // MARK: - Capture below the Dock

    private static let captureQueue = DispatchQueue(label: "com.maximusregent.hyperspace.capture", qos: .userInteractive, autoreleaseFrequency: .workItem)
    // The filter and the window list can start together. Submitting the filter also takes time.
    private static let patchQueue = DispatchQueue(label: "com.maximusregent.hyperspace.patch", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private static let dockBundleID = "com.apple.dock"
    private static let dockWindowLayer = Int(CGWindowLevelForKey(.dockWindow))

    /// Everything below the Dock window, window shadows included. The menu bar and the island are above
    /// the Dock, so they are not in the image either. Nil when the Dock has no window on screen.
    func captureBelowDock(screen: NSScreen, completion: @escaping (Snapshot?) -> Void) {
        let started = CACurrentMediaTime()
        let bounds = CGDisplayBounds(screen.displayID)
        Self.captureQueue.async {
            let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: Self.dockBundleID).first?.processIdentifier
            let onScreenBelowWindow: UInt32 = 1 << 2
            var snapshot: Snapshot?
            if let dockPID, let window = Self.dockWindow(ownedBy: dockPID, on: bounds),
               let image = Perf.timed("windowlist.belowDock", { Self.windowListImage?(bounds, onScreenBelowWindow, window, 0)?.takeRetainedValue() }) {
                snapshot = Snapshot(image: image, includesDock: false, capturedAt: started)
            }
            DispatchQueue.main.async {
                completion(snapshot)
            }
        }
    }

    /// The window the Dock draws itself in. The order of windows is the same on all displays, so a Dock
    /// window on a different display is also a correct limit for this one.
    private static func dockWindow(ownedBy pid: pid_t, on bounds: CGRect) -> UInt32? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as NSArray? else {
            return nil
        }
        var onDisplay: UInt32?
        var anywhere: UInt32?
        // The list goes from front to back. The last match is the lowest, so no Dock window is below it.
        for case let window as NSDictionary in windows {
            guard (window[kCGWindowOwnerPID] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer] as? NSNumber)?.intValue == dockWindowLayer,
                  let number = (window[kCGWindowNumber] as? NSNumber)?.uint32Value
            else { continue }
            anywhere = number
            if let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
               frame.intersects(bounds) {
                onDisplay = number
            }
        }
        return onDisplay ?? anywhere
    }

    private static let sampleQueue = DispatchQueue(label: "com.maximusregent.hyperspace.sample", qos: .userInteractive, autoreleaseFrequency: .workItem)
    /// Shrink in the source colour space. Converting a Retina desktop to grey first converts millions of
    /// pixels that the comparison will never read.
    private static func thumbnail(_ image: CGImage) -> CGImage? {
        let size = CGRect(x: 0, y: 0, width: DesktopFingerprint.width, height: DesktopFingerprint.height)
        let color = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: DesktopFingerprint.width, height: DesktopFingerprint.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: color,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: size)
        return context.makeImage()
    }

    private static func pixels(of thumbnail: CGImage, grey: Bool) -> [UInt8]? {
        let width = thumbnail.width, height = thumbnail.height
        let stride = width * (grey ? 1 : 4)
        var pixels = [UInt8](repeating: 0, count: stride * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                space: grey ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: grey ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    struct Reference {
        // A queued sample may never run if WindowServer stops answering. The cache owns the images.
        struct Image {
            weak var image: CGImage?
            weak var fingerprint: DesktopFingerprint?

            init(_ snapshot: Snapshot) {
                image = snapshot.image
                fingerprint = snapshot.fingerprint
            }

            fileprivate func pixels() -> [UInt8]? {
                guard let fingerprint else { return nil }
                if let pixels = fingerprint.pixels { return pixels }
                guard let image, let small = Snapshotter.thumbnail(image) else { return nil }
                let result = Snapshotter.pixels(of: small, grey: false)
                fingerprint.pixels = result
                return result
            }
        }

        let destination: Image
        let departure: Image

        init(destination: Snapshot, departure: Snapshot) {
            self.destination = Image(destination)
            self.departure = Image(departure)
        }
    }

    enum LiveMatch {
        case unknown, destination, waiting
    }

    /// A positive match must distinguish the destination from the desktop the Dock just left.
    /// A missing window, a colour change, or a blank frame falls back to the temporal check.
    private static func match(_ live: CGImage, reference: Reference, ignoring strip: CGRect) -> LiveMatch {
        guard let actual = pixels(of: live, grey: false), let expected = reference.destination.pixels(),
              let before = reference.departure.pixels() else { return .unknown }
        var distinct = 0, detail = 0, expectedDetail = 0
        var toTotal = 0, fromTotal = 0, toMax = 0, fromMax = 0
        let count = DesktopFingerprint.width * DesktopFingerprint.height
        let anchor = actual.count / 2
        for pixel in 0..<count {
            let i = pixel * 4
            let y = pixel / DesktopFingerprint.width
            if CGFloat(y) < strip.maxY, strip.contains(CGPoint(x: pixel % DesktopFingerprint.width, y: y)) { continue }
            var toError = 0, fromError = 0, difference = 0
            var contrast = 0, expectedContrast = 0
            for channel in 0..<3 {
                let value = Int(actual[i + channel])
                let to = Int(expected[i + channel]), from = Int(before[i + channel])
                toError = max(toError, abs(value - to))
                fromError = max(fromError, abs(value - from))
                difference = max(difference, abs(to - from))
                contrast = max(contrast, abs(value - Int(actual[anchor + channel])))
                expectedContrast = max(expectedContrast, abs(to - Int(expected[anchor + channel])))
            }
            toMax = max(toMax, toError)
            fromMax = max(fromMax, fromError)
            toTotal += toError
            fromTotal += fromError
            if difference > 20 { distinct += 1 }
            if contrast > 20 { detail += 1 }
            if expectedContrast > 20 { expectedDetail += 1 }
        }
        // A blank compositor frame can repeat while windows are drawing.
        if detail == 0 && expectedDetail * 50 > count { return .waiting }
        guard distinct * 50 > count else { return .unknown }
        if detail * 50 > count, toMax <= 12 && toTotal < count { return .destination }
        if fromMax <= 12 && fromTotal < count { return .waiting }
        return .unknown
    }

    /// A small copy of the whole screen below our window, and which cached desktop it shows, if either.
    func sampleBelow(
        windowNumber: Int, screen: NSScreen, reference: Reference? = nil, completion: @escaping ([UInt8]?, LiveMatch) -> Void
    ) {
        let bounds = CGDisplayBounds(screen.displayID)
        var strip = CGRect.null
        if reference != nil, let region = Self.islandRegion(on: screen) {
            // The live menu bar contains the island. Both transition images have it removed.
            strip = region.frame.applying(CGAffineTransform(
                scaleX: CGFloat(DesktopFingerprint.width) / bounds.width,
                y: CGFloat(DesktopFingerprint.height) / bounds.height
            )).integral.insetBy(dx: -1, dy: -1)
        }
        let ignored = strip
        Self.sampleQueue.async {
            let onScreenBelowWindow: UInt32 = 1 << 2
            let nominalResolution: UInt32 = 1 << 4
            var sample: [UInt8]?
            var match = LiveMatch.unknown
            if windowNumber > 0,
               let image = Perf.timed("windowlist.sample", {
                   Self.windowListImage?(bounds, onScreenBelowWindow, UInt32(windowNumber), nominalResolution)?.takeRetainedValue()
               }), let small = Self.thumbnail(image) {
                sample = Self.pixels(of: small, grey: true)
                if let reference { match = Self.match(small, reference: reference, ignoring: ignored) }
            }
            let result = (sample, match)
            DispatchQueue.main.async { completion(result.0, result.1) }
        }
    }

    /// True when two samples show the same screen. A text cursor that blinks does not count as a change.
    ///
    /// `sameDesktop` asks a different question: are the two samples of the same desktop, with some time
    /// between them? Small changes (a clock, text that is being written) are then allowed. Two different
    /// desktops differ in most of the picture, so this test is safe to make much less strict.
    static func samplesMatch(_ a: [UInt8], _ b: [UInt8], sameDesktop: Bool = false) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var total = 0
        var changed = 0
        for index in a.indices {
            let difference = abs(Int(a[index]) - Int(b[index]))
            total += difference
            if difference > 16 { changed += 1 }
        }
        if sameDesktop {
            return Double(total) / Double(a.count) < 6 && changed * 12 < a.count
        }
        return Double(total) / Double(a.count) < 0.6 && changed * 400 < a.count
    }

    /// Captures a screen as it is below one of our windows, while that window covers it.
    /// Call `refreshDisplays` after the window is on screen and before this, so the window is known.
    /// `includesDock` says if that window is above the Dock. If it is not, the image has no island to cover.
    func captureBelow(windowNumber: Int, screen: NSScreen, includesDock: Bool = true, completion: @escaping (Snapshot?) -> Void) {
        let started = CACurrentMediaTime()
        let bounds = CGDisplayBounds(screen.displayID)
        guard windowNumber > 0 else {
            completion(nil)
            return
        }
        // The window list capture takes tens of milliseconds for a full screen: not on the main thread.
        Self.captureQueue.async { [weak self] in
            let onScreenBelowWindow: UInt32 = 1 << 2
            let image = Perf.timed("windowlist.below") { Self.windowListImage?(bounds, onScreenBelowWindow, UInt32(windowNumber), 0)?.takeRetainedValue() }
            DispatchQueue.main.async {
                guard let self, let image else {
                    completion(nil)
                    return
                }
                let snapshot = Snapshot(image: image, includesDock: includesDock, capturedAt: started)
                self.addIslandPatch(to: snapshot, screen: screen, completion: completion)
            }
        }
    }

    /// Holds a snapshot while the capture service works on its patch. On a timeout it is emptied, so a
    /// callback that never comes back does not keep a full-screen image alive.
    private final class PendingPatch {
        var snapshot: Snapshot?
        var timeout: Timer?
        var completion: ((Snapshot?) -> Void)?
        init(_ snapshot: Snapshot, _ completion: @escaping (Snapshot?) -> Void) {
            self.snapshot = snapshot
            self.completion = completion
        }

        func complete(patch: CGImage?, frame: CGRect) {
            guard var snapshot, let completion else { return }
            timeout?.invalidate()
            timeout = nil
            self.snapshot = nil
            self.completion = nil
            snapshot.patch = patch
            snapshot.patchFrame = frame
            completion(snapshot)
        }
    }

    private func addIslandPatch(to snapshot: Snapshot, screen: NSScreen, completion: @escaping (Snapshot?) -> Void) {
        let displayID = screen.displayID
        guard snapshot.includesDock, let region = Self.islandRegion(on: screen), !islandWindows.isEmpty, !ownWindows.isEmpty,
              let display = displays[displayID]
        else {
            completion(snapshot)
            return
        }
        let pending = PendingPatch(snapshot, completion)
        capturePatch(display: display, excluding: islandWindows + ownWindows, region: region) { [weak pending] image in
            pending?.complete(patch: image, frame: region.frame)
        }
        // No patch is better than no image.
        pending.timeout = Self.deadline {
            pending.complete(patch: nil, frame: .zero)
        }
    }

    private func finish(_ number: Int, _ snapshot: Snapshot?) {
        guard let request = requests.removeValue(forKey: number) else { return }
        request.timeout?.invalidate()
        for callback in request.waiters {
            callback(snapshot)
        }
    }

    /// The area that can hold the island, in points from the top left of the screen. Nil when the screen has no camera housing.
    private static func islandRegion(on screen: NSScreen) -> PatchRegion? {
        guard screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea
        else { return nil }
        let minX = left.maxX - screen.frame.minX
        let maxX = right.minX - screen.frame.minX
        let width = maxX - minX
        guard width > 0 else { return nil }
        // One housing width more on each side, in case the island is wider than the housing.
        let frame = CGRect(x: minX - width, y: 0, width: width * 3, height: screen.safeAreaInsets.top)
            .intersection(CGRect(origin: .zero, size: screen.frame.size))
        let scale = screen.backingScaleFactor
        let toPixels = CGAffineTransform(scaleX: scale, y: scale)
        let toPoints = toPixels.inverted()
        let pixels = frame.applying(toPixels).integral
        guard !pixels.isEmpty else { return nil }
        // ScreenCaptureKit pads an odd-sized output with transparent pixels. Capture on even boundaries
        // and trim the extra row or column. The crop holds only the small patch surface.
        let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
        let display = CGRect(origin: .zero, size: screen.frame.size).applying(toPixels)
        let aligned = pixels.applying(half).integral.applying(half.inverted()).intersection(display)
        return PatchRegion(
            frame: pixels.applying(toPoints), sourceRect: aligned.applying(toPoints), size: aligned.size,
            crop: pixels.offsetBy(dx: -aligned.minX, dy: -aligned.minY)
        )
    }

    /// What a desktop picture is made from. Read on the main thread, used on any thread.
    private struct WallpaperRequest {
        let url: URL
        let width: Int
        let height: Int
    }

    private static let wallpaperQueue = DispatchQueue(label: "com.maximusregent.hyperspace.wallpaper", qos: .userInitiated, autoreleaseFrequency: .workItem)

    private static func wallpaperRequest(for screen: NSScreen) -> WallpaperRequest? {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        let scale = screen.backingScaleFactor
        let width = Int((screen.frame.width * scale).rounded())
        let height = Int((screen.frame.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        return WallpaperRequest(url: url, width: width, height: height)
    }

    /// The desktop picture, for a space we have not seen yet.
    ///
    /// It takes more than 0.1 s for a large picture, so this is only for when the picture was not made
    /// ahead of time: see the version with a completion.
    func wallpaper(for screen: NSScreen) -> Snapshot? {
        Self.wallpaperRequest(for: screen).flatMap(Self.renderWallpaper)
    }

    /// The same picture, made off the main thread. `completion` is called on the main thread.
    func wallpaper(for screen: NSScreen, completion: @escaping (Snapshot?) -> Void) {
        guard let request = Self.wallpaperRequest(for: screen) else {
            completion(nil)
            return
        }
        Self.wallpaperQueue.async {
            let snapshot = Self.renderWallpaper(request)
            DispatchQueue.main.async {
                completion(snapshot)
            }
        }
    }

    private static func renderWallpaper(_ request: WallpaperRequest) -> Snapshot? {
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }

        let width = request.width
        let height = request.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3),
              let bitmap = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }

        // Aspect fill.
        let fill = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * fill, height: CGFloat(image.height) * fill)
        let rect = CGRect(
            x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2,
            width: size.width, height: size.height
        )
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: rect)
        return bitmap.makeImage().map { Snapshot(image: $0) }
    }
}
