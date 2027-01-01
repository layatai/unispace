#if DEBUG
import ApplicationServices
import Foundation
import ScreenCaptureKit

/// Opt-in development path. macOS still owns the display; this code never creates one.
@MainActor
final class SeamlessWindowParking {
    nonisolated static let environmentKey = "UNISPACE_PARKING_DISPLAY_UUID"
    static var requested: Bool { ProcessInfo.processInfo.environment[environmentKey] != nil }
    nonisolated static func reserves(_ uuid: UUID) -> Bool {
        ProcessInfo.processInfo.environment[environmentKey].flatMap(UUID.init(uuidString:)) == uuid
    }

    static func display() throws -> (CGDirectDisplayID, CGRect) {
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success, count < displays.count else {
            throw ParkingError.displayUnavailable
        }
        let active = displays.prefix(Int(count))
        guard let id = active.first(where: { id in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let value = UUID(uuidString: CFUUIDCreateString(nil, uuid) as String) else { return false }
            return reserves(value)
        }), id != CGMainDisplayID(), CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0 else {
            throw ParkingError.displayUnavailable
        }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty, !active.contains(where: { $0 != id && CGDisplayBounds($0).intersects(bounds) }) else {
            throw ParkingError.displayUnavailable
        }
        return (id, bounds)
    }

    enum ParkingError: LocalizedError {
        case displayUnavailable, permissionOrWindow, cannotMove, cannotRestore
        var errorDescription: String? {
            switch self {
            case .displayUnavailable: "Connect the reserved extended parking display and try again."
            case .permissionOrWindow: "Cannot move this window to the parking display. Check Accessibility and use a movable, titled window."
            case .cannotMove: "The window could not be moved fully onto the parking display."
            case .cannotRestore: "Could not restore the window. Move it back from the parking display manually."
            }
        }
    }

    private let app: AXUIElement
    private let window: AXUIElement
    private let original: CGRect
    private let returnOrigin: CGPoint
    private let identity: SeamlessWindowDrag.Window
    private var reserved: (id: CGDirectDisplayID, bounds: CGRect)?
    private var cursorBeforeWarp: CGPoint?

    init(captured: SCWindow, identity: SeamlessWindowDrag.Window, returnOrigin: CGPoint?) throws {
        guard AXIsProcessTrusted(), let title = captured.title, !title.isEmpty else { throw ParkingError.permissionOrWindow }
        let app = AXUIElementCreateApplication(identity.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let matches = (Self.attribute(kAXWindowsAttribute, app) as? [AXUIElement] ?? []).filter {
            Self.attribute(kAXTitleAttribute, $0) as? String == title &&
                Self.frame($0).map { Self.matches($0, identity.frame) } == true
        }
        var movable: DarwinBoolean = false
        guard matches.count == 1, let window = matches.first,
              AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &movable) == .success,
              movable.boolValue, let frame = Self.frame(window) else { throw ParkingError.permissionOrWindow }
        self.app = app
        self.window = window
        self.identity = identity
        self.original = frame
        self.returnOrigin = returnOrigin ?? frame.origin
    }

    static func destination(for window: CGRect, on display: CGRect) -> CGRect? {
        let area = display.insetBy(dx: 24, dy: 48)
        guard area.width >= window.width, area.height >= window.height else { return nil }
        return CGRect(x: (area.midX - window.width / 2).rounded(), y: (area.midY - window.height / 2).rounded(),
                      width: window.width, height: window.height)
    }

    func park() async throws {
        let (id, bounds) = try Self.display()
        guard identity.currentFrame().map({ Self.matches($0, original) }) == true,
              let expected = Self.destination(for: original, on: bounds) else { throw ParkingError.cannotMove }
        reserved = (id, bounds) // A failed AX call may still have moved the window.
        guard setPosition(expected.origin) else { throw ParkingError.cannotMove }
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try Task.checkCancellation()
            if let frame = identity.currentFrame(), Self.matches(frame, expected), bounds.contains(frame) { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw ParkingError.cannotMove
    }

    var isFocused: Bool {
        guard let focused = Self.attribute(kAXFocusedWindowAttribute, app) else { return false }
        return CFEqual(focused, window)
    }

    func contains(_ frame: CGRect) -> Bool {
        guard let reserved, CGDisplayIsActive(reserved.id) != 0, CGDisplayBounds(reserved.id) == reserved.bounds else { return false }
        return reserved.bounds.contains(frame) && abs(frame.width - original.width) <= 2 && abs(frame.height - original.height) <= 2
    }

    func rememberCursor() {
        guard cursorBeforeWarp == nil, let reserved, let point = CGEvent(source: nil)?.location,
              !reserved.bounds.contains(point) else { return }
        cursorBeforeWarp = point
    }

    func restoreCursor() {
        defer { cursorBeforeWarp = nil }
        guard let cursorBeforeWarp, let reserved, let current = CGEvent(source: nil)?.location,
              reserved.bounds.contains(current) else { return }
        // A local user may have moved the pointer since the last remote event.
        // Only recover it if it is still on the invisible display.
        _ = CGWarpMouseCursorPosition(cursorBeforeWarp)
    }

    /// Synchronous so it can run from the app's termination notification.
    func restore() throws {
        guard reserved != nil else { return }
        reserved = nil
        guard let current = identity.currentFrame(onScreen: false) else { return } // Already closed.
        if abs(current.width - original.width) > 2 || abs(current.height - original.height) > 2 {
            var size = original.size
            if let value = AXValueCreate(.cgSize, &size) {
                _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
            }
        }
        let target = CGRect(origin: returnOrigin, size: original.size)
        guard setPosition(returnOrigin), Self.frame(window).map({ Self.matches($0, target) }) == true else {
            throw ParkingError.cannotRestore
        }
    }

    private func setPosition(_ origin: CGPoint) -> Bool {
        var point = origin
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    private static func matches(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= 2 && abs(first.minY - second.minY) <= 2 &&
            abs(first.width - second.width) <= 2 && abs(first.height - second.height) <= 2
    }

    private static func attribute(_ key: String, _ object: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(object, key as CFString, &value) == .success ? value : nil
    }

    private static func frame(_ window: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, window), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(kAXSizeAttribute, window), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}
#endif
