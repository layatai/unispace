import ApplicationServices
import CoreMedia
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func reportError(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

private func close(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 &&
        abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
}

private func parkingFrame(window: CGRect, display: CGRect, others: [CGRect]) -> CGRect? {
    let area = display.insetBy(dx: 24, dy: 48)
    guard !others.contains(where: { $0.intersects(display) }), area.width > 0, area.height > 0,
          window.width >= 16, window.height >= 16,
          window.width <= area.width, window.height <= area.height else { return nil }
    return CGRect(x: (area.midX - window.width / 2).rounded(), y: (area.midY - window.height / 2).rounded(),
                  width: window.width, height: window.height)
}

@MainActor
private func waitFor(_ message: String, seconds: Int = 4, _ condition: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        try Task.checkCancellation()
        if try condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < deadline
    throw Failure(message)
}

private struct Desktop: Equatable {
    let main = CGMainDisplayID()
    let displays: [CGDirectDisplayID: CGRect]

    init(excluding: CGDirectDisplayID = kCGNullDirectDisplay) throws {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { throw Failure("Cannot enumerate active displays.") }
        displays = Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).filter { $0 != excluding }.map {
            ($0, CGDisplayBounds($0))
        })
    }
}

@MainActor
private struct Target {
    let window: SCWindow
    let pid: pid_t
    let element: AXUIElement
    let original: CGRect

    init(window: SCWindow) throws {
        guard let pid = window.owningApplication?.processID, let title = window.title, !title.isEmpty else {
            throw Failure("Choose a visible, titled window.")
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let matches = (Self.attribute(kAXWindowsAttribute, app) as? [AXUIElement] ?? []).filter {
            Self.attribute(kAXTitleAttribute, $0) as? String == title &&
                Self.frame($0).map { close($0, window.frame) } == true
        }
        var movable: DarwinBoolean = false
        guard matches.count == 1, let element = matches.first, let original = Self.frame(element),
              AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &movable) == .success,
              movable.boolValue else { throw Failure("Could not identify exactly one movable Accessibility window.") }
        self.window = window
        self.pid = pid
        self.element = element
        self.original = original
    }

    func listedFrame(onScreen: Bool = true) -> CGRect? {
        guard let windows = CGWindowListCreateDescriptionFromArray([NSNumber(value: window.windowID)] as CFArray)
                as? [[String: Any]], let item = windows.first,
              item[kCGWindowOwnerPID as String] as? pid_t == pid,
              item[kCGWindowNumber as String] as? CGWindowID == window.windowID,
              !onScreen || item[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = item[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    func setPosition(_ point: CGPoint) throws {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point),
              AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success else {
            throw Failure("The application refused the window position.")
        }
    }

    func restore() async throws {
        guard listedFrame(onScreen: false) != nil else { throw Failure("The selected window no longer exists.") }
        if let frame = Self.frame(element), abs(frame.width - original.width) > 2 || abs(frame.height - original.height) > 2 {
            var size = original.size
            if let value = AXValueCreate(.cgSize, &size) {
                // Attempt to restore the position even if the app rejects its original size.
                _ = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
            }
        }
        do { try setPosition(original.origin) }
        catch { throw Failure("The app refused to restore the window to \(original.origin). Move it back manually.") }
        try await waitFor("Could not verify the original window frame \(original). Move it back manually.") {
            listedFrame(onScreen: false).map { close($0, original) } == true
        }
    }

    private static func attribute(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, element), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(kAXSizeAttribute, element), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}

// Only the timestamp is shared. No pixels leave the capture callback.
private final class Frames: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.layatai.unispace.headless-probe.frames")
    private let lock = NSLock()
    private var latest: UInt64 = 0

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let info = attachments.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue,
              CMSampleBufferGetImageBuffer(sample) != nil, let timestamp = info[.displayTime] as? UInt64 else { return }
        lock.withLock { latest = max(latest, timestamp) }
    }

    func received(after timestamp: UInt64) -> Bool { lock.withLock { latest > timestamp } }
}

@MainActor
private func park(_ target: Target, on display: CGRect, originalDesktop: Desktop) async throws {
    guard let frame = target.listedFrame(), close(frame, target.original),
          let parked = parkingFrame(window: frame, display: display, others: Array(originalDesktop.displays.values)) else {
        throw Failure("The original window changed or cannot fit safely on the parking display.")
    }
    let frames = Frames()
    let config = SCStreamConfiguration()
    config.width = 640; config.height = 480
    config.queueDepth = 3
    config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
    config.showsCursor = false
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: target.window), configuration: config, delegate: nil)
    try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
    try await stream.startCapture()
    var attemptedMove = false
    var failure: (any Error)?
    do {
        try await waitFor("No complete frame before parking.") { frames.received(after: 0) }
        guard target.listedFrame().map({ close($0, target.original) }) == true else {
            throw Failure("Window moved before the probe was ready.")
        }
        attemptedMove = true
        try target.setPosition(parked.origin)
        try await waitFor("The original window did not move fully onto the virtual display.") {
            target.listedFrame().map { close($0, parked) && display.contains($0) } == true
        }
        print("Parked the same window at \(parked.origin); waiting for a fresh frame.")
        let parkedAt = mach_absolute_time()
        try await waitFor("No fresh frame after parking. Use a window with continuously changing content.") {
            guard target.listedFrame().map({ close($0, parked) && display.contains($0) }) == true else {
                throw Failure("The parked window moved or became unavailable.")
            }
            return frames.received(after: parkedAt)
        }
        print("The existing single-window stream delivered a fresh frame while parked.")
    } catch { failure = error }
    if attemptedMove {
        // Cancellation stops the experiment, not the restore.
        do {
            try await Task { try await target.restore() }.value
            print("Restored the original window frame.")
        } catch {
            if let failure { reportError("Probe stopped: \(failure.localizedDescription)") }
            failure = error
        }
    }
    do { try await stream.stopCapture() }
    catch { if failure == nil { failure = error } }
    if let failure { throw failure }
}

@MainActor
private func windows() async throws -> [SCWindow] {
    guard CGPreflightScreenCaptureAccess() else {
        throw Failure("Enable Screen Recording for the terminal running this probe, then relaunch it.")
    }
    return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows.filter {
        $0.windowLayer == 0 && $0.isOnScreen && $0.owningApplication != nil && !($0.title ?? "").isEmpty
    }
}

@MainActor
private func run(_ arguments: [String]) async throws {
    if arguments == ["--self-test"] {
        let display = CGRect(x: -2560, y: -200, width: 2560, height: 1440)
        let original = CGRect(x: 100, y: 100, width: 801, height: 601)
        let physical = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        guard let parked = parkingFrame(window: original, display: display, others: [physical]),
              display.contains(parked), parked.size == original.size, !physical.intersects(parked),
              parkingFrame(window: original, display: display, others: [display]) == nil,
              parkingFrame(window: original.insetBy(dx: -2000, dy: 0), display: display, others: []) == nil else {
            throw Failure("Parking geometry self-test failed.")
        }
        print("Parking geometry self-test passed.")
        return
    }
    if arguments == ["--list"] {
        for window in try await windows() {
            print("\(window.windowID)\t\(window.owningApplication?.applicationName ?? "?")\t\(String(reflecting: window.title ?? ""))")
        }
        return
    }
    let target: Target?
    let holdingDisplay = arguments == ["--hold-display"]
    if holdingDisplay || arguments == ["--check-display"] {
        target = nil
    } else if arguments.count == 2, arguments[0] == "--window", let id = CGWindowID(arguments[1]), id != 0 {
        guard AXIsProcessTrusted() else {
            throw Failure("Enable Accessibility for the terminal running this probe, then relaunch it.")
        }
        guard let window = try await windows().first(where: { $0.windowID == id }) else {
            throw Failure("Window ID was not found. Run --list again.")
        }
        target = try Target(window: window)
    } else {
        throw Failure("Usage: HeadlessWindowProbe --list | --window <id> | --check-display | --hold-display | --self-test")
    }

    let original = try Desktop()
    // Don't replace the fallback display on a genuinely headless host.
    guard CGDisplayModelNumber(original.main) != 0x76697274, original.displays[original.main] != nil else {
        throw Failure("This probe needs an active physical primary display.")
    }
    try Task.checkCancellation()
    var id: CGDirectDisplayID = 0
    var owner = UniSpaceCreateProbeDisplay(&id)
    guard owner != nil, original.displays[id] == nil else { throw Failure("Could not create a distinct virtual display.") }
    var failure: (any Error)?
    do {
        try await waitFor("The virtual display did not become active.") { try Desktop().displays[id] != nil }
        guard CGDisplayIsInMirrorSet(id) == 0, try Desktop(excluding: id) == original else {
            throw Failure("The new display is mirrored or changed the original desktop layout.")
        }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty, !original.displays.values.contains(where: { $0.intersects(bounds) }) else {
            throw Failure("The virtual display overlaps a pre-existing display.")
        }
        print("Created virtual display \(id) at \(bounds).")
        if holdingDisplay {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
                throw Failure("No UUID for the virtual display.")
            }
            print("UNISPACE_PARKING_DISPLAY_UUID=\(CFUUIDCreateString(nil, uuid) as String)")
            try await Task.sleep(for: .seconds(Int64.max / 1_000_000_000))
        }
        if let target { try await park(target, on: bounds, originalDesktop: original) }
    } catch is CancellationError where holdingDisplay {
        // Stopping the display holder is its normal exit path.
    } catch { failure = error }
    withExtendedLifetime(owner) {}
    owner = nil
    do {
        try await Task {
            try await waitFor("Could not verify display removal and the original desktop layout.") { try Desktop() == original }
        }.value
        print("Removed the virtual display; original desktop layout verified.")
    } catch {
        if let failure { reportError("Probe stopped: \(failure.localizedDescription)") }
        failure = error
    }
    if let failure { throw failure }
}

@main
struct HeadlessWindowProbe {
    @MainActor static func main() async {
        let task = Task { try await run(Array(CommandLine.arguments.dropFirst())) }
        let signals: [Int32] = [SIGINT, SIGTERM]
        let handlers = signals.map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { task.cancel() }
            source.resume()
            return source
        }
        defer { handlers.forEach { $0.cancel() } }
        do { try await task.value }
        catch {
            reportError(error.localizedDescription)
            exit(error is CancellationError ? 130 : 1)
        }
    }
}
