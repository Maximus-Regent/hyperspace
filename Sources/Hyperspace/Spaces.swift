import AppKit

/// The ordered spaces of one display.
struct SpaceLayout {
    let displayUUID: String
    let spaceIDs: [UInt64]
    var currentIndex: Int
    /// Normal desktops, without the spaces of full-screen apps.
    let desktopIDs: [UInt64]
    let screen: NSScreen

    let displayID: CGDirectDisplayID
    fileprivate let screenUUID: String?
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    static var underCursor: NSScreen? {
        let location = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(location, $0.frame, false) } ?? main ?? screens.first
    }
}

/// Read-only access to the space list through private CoreGraphics services.
enum Spaces {
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (Int32, CFString?) -> Unmanaged<CFArray>?

    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

    private static let mainConnection: MainConnectionFn? = {
        guard let pointer = dlsym(rtldDefault, "CGSMainConnectionID") else { return nil }
        return unsafeBitCast(pointer, to: MainConnectionFn.self)
    }()

    private typealias CopySpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?

    private static let copySpacesForWindows: CopySpacesForWindowsFn? = {
        guard let pointer = dlsym(rtldDefault, "CGSCopySpacesForWindows") else { return nil }
        return unsafeBitCast(pointer, to: CopySpacesForWindowsFn.self)
    }()

    /// The spaces a window is on. Empty when unknown, or when the window was never on screen.
    static func spaces(ofWindow windowNumber: Int) -> [UInt64] {
        guard windowNumber > 0, let mainConnection, let copySpacesForWindows else { return [] }
        let allSpaces: Int32 = 7
        let windows = [NSNumber(value: windowNumber)] as CFArray
        let spaces = copySpacesForWindows(mainConnection(), allSpaces, windows)?.takeRetainedValue() as? [NSNumber]
        return spaces?.map { $0.uint64Value } ?? []
    }

    private static let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFn? = {
        guard let pointer = dlsym(rtldDefault, "CGSCopyManagedDisplaySpaces") else { return nil }
        return unsafeBitCast(pointer, to: CopyManagedDisplaySpacesFn.self)
    }()

    static var isAvailable: Bool {
        mainConnection != nil && copyManagedDisplaySpaces != nil
    }

    /// Keep the dictionaries in their native form. Only a few fields of the WindowServer reply are needed.
    private static func displayEntry(for uuid: String?) -> NSDictionary? {
        guard let mainConnection, let copyManagedDisplaySpaces else { return nil }
        let connection = mainConnection()
        guard connection != 0,
              let displays = copyManagedDisplaySpaces(connection, nil)?.takeRetainedValue() as NSArray?,
              displays.count > 0
        else { return nil }

        // With "Displays have separate Spaces" off there is one entry, named "Main", for every display.
        if displays.count == 1 { return displays[0] as? NSDictionary }
        var main: NSDictionary?
        for case let display as NSDictionary in displays {
            guard let identifier = display["Display Identifier"] as? String else { continue }
            if identifier == uuid { return display }
            if identifier == "Main" { main = display }
        }
        return main
    }

    static func layout(for screen: NSScreen) -> SpaceLayout? {
        let id = screen.displayID
        return layout(for: screen, id: id, uuid: displayUUID(for: id))
    }

    /// The display is the same during a switch. Only its spaces need to be read again.
    static func layout(for previous: SpaceLayout) -> SpaceLayout? {
        layout(for: previous.screen, id: previous.displayID, uuid: previous.screenUUID)
    }

    private static func layout(for screen: NSScreen, id: CGDirectDisplayID, uuid: String?) -> SpaceLayout? {
        // One WindowServer round trip.
        let start = Perf.now
        defer { Perf.us("spaces.read", since: start) }
        guard let entry = displayEntry(for: uuid), let spaces = entry["Spaces"] as? NSArray,
              let current = ((entry["Current Space"] as? NSDictionary)?["id64"] as? NSNumber)?.uint64Value
        else { return nil }
        var ids: [UInt64] = []
        var desktops: [UInt64] = []
        ids.reserveCapacity(spaces.count)
        for case let space as NSDictionary in spaces {
            guard let id = (space["id64"] as? NSNumber)?.uint64Value else { continue }
            ids.append(id)
            if (space["type"] as? NSNumber)?.intValue == 0 { desktops.append(id) }
        }
        guard let index = ids.firstIndex(of: current) else { return nil }
        return SpaceLayout(
            displayUUID: (entry["Display Identifier"] as? String) ?? uuid ?? "Main",
            spaceIDs: ids, currentIndex: index, desktopIDs: desktops, screen: screen, displayID: id, screenUUID: uuid
        )
    }

    private static func displayUUID(for id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }
}
