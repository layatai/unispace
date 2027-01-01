import Foundation
import AppKit
import CoreVideo
import CoreMedia
import Network
import Testing
import XCTest
import UniSpaceApplication
import UniSpaceDomain
@testable import UniSpaceInfrastructure

@MainActor
struct NativeWindowDragTests {
    enum Gesture: CaseIterable { case move, select, resize, backAway, escape, changedPeer }

    @Test(arguments: Gesture.allCases) func edgeDropRequiresAnUncancelledNativeMove(_ gesture: Gesture) throws {
        let drag = SeamlessWindowDrag()
        let window = SeamlessWindowDrag.Window(id: 1, pid: 2, frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        var frame = window.frame
        var peer = DeviceID()
        let source = DisplayID(), target = DisplayID()
        var dropped: [DeviceID] = []
        // Use an artificial edge off any real monitor so tests don't open a panel.
        let edge = 50_000.0
        func mouse(_ type: CGEventType, x: Double) throws -> Bool {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: x, y: 50), mouseButton: .left))
            return handle(type, event)
        }
        func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
            drag.handle(WindowDragInput(type: type, event: event), localInputAvailable: true,
                pick: { _ in .source(window) }, route: { _, point in
                    guard point.x >= edge else { return nil }
                    return EdgeTransition(sourceDisplayID: source, sourceEdge: .right,
                        targetDisplayID: target, targetDeviceID: peer, entryEdge: .left, normalizedPosition: 0.5)
                }, currentFrame: { _ in frame }, name: { _ in "Peer" }, drop: { _, route in
                    dropped.append(route.targetDeviceID)
                })
        }
        #expect(try !mouse(.leftMouseDown, x: edge - 100))
        switch gesture {
        case .select: break
        case .resize: frame.size.width += 100; frame.origin.x += 100
        default: frame.origin.x += 100
        }
        #expect(try mouse(.leftMouseDragged, x: edge), "A held local drag never starts KVM routing")
        if gesture == .escape {
            let escape = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
            #expect(!handle(.keyDown, escape))
        }
        if gesture == .changedPeer { peer = DeviceID() }
        _ = try mouse(.leftMouseUp, x: gesture == .backAway ? edge - 10 : edge)
        #expect(dropped == (gesture == .move ? [peer] : []))
    }
}

@MainActor
final class SeamlessWindowConnectionTests: XCTestCase {
    func testDesktopOverlayDoesNotBlockPickingTheFrontNormalWindow() throws {
        let frame = CGRect(x: -1600, y: 200, width: 240, height: 300)
        let overlay: [String: Any] = [
            kCGWindowLayer as String: 20,
            kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: CGRect(x: -2560, y: 0, width: 2560, height: 1440).dictionaryRepresentation
        ]
        let frontWindow: [String: Any] = [
            kCGWindowLayer as String: 0,
            kCGWindowNumber as String: CGWindowID(42),
            kCGWindowOwnerPID as String: pid_t(12),
            kCGWindowBounds as String: frame.dictionaryRepresentation
        ]
        var backWindow = frontWindow
        backWindow[kCGWindowNumber as String] = CGWindowID(43)
        let titleBar = CGPoint(x: frame.midX, y: frame.minY + 8)

        let grabbed = try XCTUnwrap(SeamlessWindowDrag.Window.under(titleBar, in: [overlay, frontWindow, backWindow]))
        XCTAssertEqual(grabbed.id, 42)
        XCTAssertEqual(grabbed.pid, 12)
        XCTAssertEqual(grabbed.frame, frame)
        XCTAssertNil(SeamlessWindowDrag.Window.under(titleBar, in: [overlay]))
    }

    func testDropFrameStaysOnTheDestinationDisplay() {
        let screen = CGRect(x: -1440, y: 24, width: 1440, height: 876)
        let size = CGSize(width: 640, height: 480)
        let id = DisplayID()
        let left = SeamlessWindowProxy.dropFrame(size, in: screen,
            placement: SeamlessWindowPlacement(displayID: id, edge: .left, position: 0.75))
        XCTAssertEqual(left, CGRect(x: -1440, y: 215, width: 640, height: 480))
        let right = SeamlessWindowProxy.dropFrame(size, in: screen,
            placement: SeamlessWindowPlacement(displayID: id, edge: .right, position: 0))
        XCTAssertEqual(right.origin, CGPoint(x: -640, y: 24))
        let top = SeamlessWindowProxy.dropFrame(size, in: screen,
            placement: SeamlessWindowPlacement(displayID: id, edge: .top, position: 1))
        XCTAssertEqual(top.origin, CGPoint(x: -640, y: 420))
        let oversized = SeamlessWindowProxy.dropFrame(CGSize(width: 4000, height: 4000), in: screen,
            placement: SeamlessWindowPlacement(displayID: id, edge: .bottom, position: 0.5))
        XCTAssertEqual(oversized, screen)
    }

    func testClickHitTestIdentifiesOccludingWindow() {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 480).dictionaryRepresentation
        let shared: [String: Any] = [kCGWindowNumber as String: UInt32(42), kCGWindowBounds as String: bounds, kCGWindowLayer as String: 0]
        let cover: [String: Any] = [kCGWindowNumber as String: UInt32(99), kCGWindowBounds as String: bounds, kCGWindowLayer as String: 0]
        let dockOverlay: [String: Any] = [kCGWindowNumber as String: UInt32(23),
            kCGWindowBounds as String: bounds, kCGWindowLayer as String: 20, kCGWindowAlpha as String: 1]
        let point = CGPoint(x: 100, y: 100)
        XCTAssertEqual(SeamlessWindowInput.frontWindow(at: point, in: [cover, shared]), 99)
        XCTAssertEqual(SeamlessWindowInput.frontWindow(at: point, in: [shared, cover]), 42)
        XCTAssertEqual(SeamlessWindowInput.frontWindow(at: point, in: [dockOverlay, shared]), 42)
        XCTAssertNil(SeamlessWindowInput.frontWindow(at: CGPoint(x: 800, y: 800), in: [shared]))
    }

    func testCapturePreservesRetinaPixelsWithinProtocolLimits() throws {
        let retina = try SeamlessWindowCapture.captureSize(points: CGSize(width: 1280, height: 800), scale: 2)
        XCTAssertEqual(retina.width, 2560)
        XCTAssertEqual(retina.height, 1600)
        let standard = try SeamlessWindowCapture.captureSize(points: CGSize(width: 1280, height: 800), scale: 1)
        XCTAssertEqual(standard.width, 1280)
        XCTAssertEqual(standard.height, 800)
        let large = try SeamlessWindowCapture.captureSize(points: CGSize(width: 4000, height: 3000), scale: 2)
        XCTAssertLessThanOrEqual(large.width * large.height, SeamlessWindowLimits.maximumPixels)
        XCTAssertLessThanOrEqual(max(large.width, large.height), SeamlessWindowLimits.maximumDimension)
        XCTAssertEqual(large.width % 2, 0)
        XCTAssertEqual(large.height % 2, 0)
        XCTAssertThrowsError(try SeamlessWindowCapture.captureSize(points: .zero, scale: 2))
    }

    func testProxyWaitsForAnActualFrameBeforeShowing() async throws {
        _ = NSApplication.shared
        let frame = try await encodedFrame(epoch: UUID())
        let descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Pending fixture",
            application: "Fixture", width: 640, height: 480)
        let proxy = SeamlessWindowProxy(descriptor: descriptor, sourceName: "Source", waitForFrame: true)
        defer { proxy.close() }
        XCTAssertFalse(proxy.nativeWindow.isVisible)
        XCTAssertTrue(try proxy.display(frame))
        XCTAssertTrue(proxy.nativeWindow.isVisible)
    }

    #if DEBUG
    func testParkingPreservesSizeAndRefusesOversizedWindows() {
        let display = CGRect(x: -2560, y: -40, width: 2560, height: 1440)
        let window = CGRect(x: 33, y: 100, width: 800, height: 600)
        let frame = SeamlessWindowParking.destination(for: window, on: display)
        XCTAssertEqual(frame, CGRect(x: -1680, y: 380, width: 800, height: 600))
        XCTAssertNil(SeamlessWindowParking.destination(for: window.insetBy(dx: -1000, dy: 0), on: display))
    }
    #endif

    func testRetinaFrameEncodesAndDisplaysAtNativeResolution() async throws {
        _ = NSApplication.shared
        let frame = try await encodedFrame(epoch: UUID(), width: 2560, height: 1600)
        XCTAssertEqual(frame.width, 2560)
        XCTAssertEqual(frame.height, 1600)
        let descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Retina fixture",
            application: "Fixture", width: 1280, height: 800)
        let proxy = SeamlessWindowProxy(descriptor: descriptor, sourceName: "Source")
        defer { proxy.close() }
        XCTAssertTrue(try proxy.display(frame))
    }

    func testSourceIconRoundTripAndProxyWindowControls() throws {
        _ = NSApplication.shared
        var descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Icon fixture",
            application: "Fixture", width: 640, height: 480)
        let icon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        descriptor.applicationIconRGBA = try XCTUnwrap(WindowApplicationIcon.iconPixels(icon))
        descriptor.applicationIconPNG = try XCTUnwrap(WindowApplicationIcon.png(icon))
        let decodedIcon = try XCTUnwrap(WindowApplicationIcon.pngImage(descriptor.applicationIconPNG!))
        XCTAssertEqual(decodedIcon.size, NSSize(width: 256, height: 256))
        XCTAssertNil(WindowApplicationIcon.pngImage(Data([0, 1, 2])))
        XCTAssertNil(WindowApplicationIcon.pngImage(Data(count: 12_289)))
        try descriptor.validate()
        XCTAssertEqual(try PropertyListDecoder().decode(SeamlessWindowDescriptor.self,
            from: PropertyListEncoder().encode(descriptor)), descriptor)
        let original = NSApp.applicationIconImage
        let proxy = SeamlessWindowProxy(descriptor: descriptor, sourceName: "Source")
        defer { proxy.close() }
        XCTAssertNotNil(proxy.nativeWindow.miniwindowImage)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            XCTAssertFalse(try XCTUnwrap(proxy.nativeWindow.standardWindowButton(button)).isHidden)
        }
        proxy.close()
        XCTAssertTrue(NSApp.applicationIconImage === original)
        descriptor.applicationIconRGBA = Data(count: 4_097)
        XCTAssertThrowsError(try descriptor.validate())
        XCTAssertNil(WindowApplicationIcon.iconImage(Data(count: 4_097)))
    }

    func testCatalogConnectionCleanupNeverClaimsExclusiveDesktopInput() async throws {
        let source = DeviceID(), viewer = DeviceID()
        let workspace = WorkspaceSnapshot(id: WorkspaceID(), name: "Catalog cleanup", localDeviceID: source,
            devices: [DeviceDescriptor(id: source, name: "Source", peerAddresses: [try PeerAddress("127.0.0.1")], platform: .macOS),
                      DeviceDescriptor(id: viewer, name: "Viewer", platform: .macOS)])
        let capture = WindowCaptureFixture()
        let server = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false, capture: capture)
        defer { server.stop() }
        let key = Data(repeating: 9, count: 32)
        try server.start(workspace: workspace, local: source, key: key)
        try await eventually { server.listeningPorts.count == 2 && !server.isPresenting }
        let client = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false,
            directControlPort: server.listeningPorts[0], directVideoPort: server.listeningPorts[1])
        defer { client.stop() }
        try client.start(workspace: workspace, local: viewer, key: key)
        try await eventually { !client.isPresenting }
        var exclusiveTransitions = 0
        server.onChange = { if server.requiresExclusiveInput { exclusiveTransitions += 1 } }
        client.onChange = { if client.requiresExclusiveInput { exclusiveTransitions += 1 } }
        let catalog = try await client.fetchCatalog(from: source)
        XCTAssertEqual(catalog, [capture.descriptor])
        client.returnHome()
        try await eventually { server.status.hasPrefix("Connection ended") }
        XCTAssertEqual(exclusiveTransitions, 0,
            "Catalog cleanup must never tell the app to stop independent desktop control")
        server.onChange = nil
        client.onChange = nil
    }

    func testRemoteCatalogRequestIsSentAfterAuthentication() async throws {
        let source = DeviceID(), viewer = DeviceID()
        let workspace = WorkspaceSnapshot(id: WorkspaceID(), name: "Catalog fixture", localDeviceID: source,
            devices: [DeviceDescriptor(id: source, name: "Source", peerAddresses: [try PeerAddress("127.0.0.1")], platform: .macOS),
                      DeviceDescriptor(id: viewer, name: "Viewer", platform: .macOS)])
        let key = Data(repeating: 7, count: 32)
        let capture = WindowCaptureFixture()
        let server = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false, capture: capture)
        defer { server.stop() }
        try server.start(workspace: workspace, local: source, key: key)
        try await eventually { server.listeningPorts.count == 2 && !server.isPresenting }
        let client = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false,
            directControlPort: server.listeningPorts[0], directVideoPort: server.listeningPorts[1])
        defer { client.stop() }
        try client.start(workspace: workspace, local: viewer, key: key)
        try await eventually { !client.isPresenting }
        let windows = try await client.fetchCatalog(from: source)
        XCTAssertEqual(windows, [capture.descriptor])
        XCTAssertFalse(client.isPresenting)
        XCTAssertFalse(server.isPresenting)
    }

    func testSeamlessMouseEventsRouteThroughWindowServer() {
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown,
                     .rightMouseUp, .leftMouseDragged, .rightMouseDragged, .scrollWheel] {
            XCTAssertTrue(SeamlessWindowInput.postsThroughWindowServer(type))
        }
        XCTAssertFalse(SeamlessWindowInput.postsThroughWindowServer(.keyDown))
        XCTAssertFalse(SeamlessWindowInput.postsThroughWindowServer(.flagsChanged))
    }

    func testSeamlessInputMatchesTheStableNativeWindowIdentity() {
        let frame = CGRect(x: 10, y: 20, width: 800, height: 600)
        XCTAssertTrue(SeamlessWindowInput.matches(capturedID: 42, capturedFrame: frame,
                                                  listedID: 42, listedFrame: frame))
        XCTAssertFalse(SeamlessWindowInput.matches(capturedID: 42, capturedFrame: frame,
                                                   listedID: 43, listedFrame: frame))
    }

    func testEncryptedLoopbackDeliversControlAndEnforcesPayloadBound() async throws {
        let pair = try ConnectionPair()
        defer { pair.close() }
        let serverReady = expectation(description: "server authenticated")
        let clientReady = expectation(description: "client authenticated")
        let delivered = expectation(description: "control delivered")
        let message = SeamlessWindowMessage.heartbeat(UUID())
        pair.serverReady = { _ in serverReady.fulfill() }
        pair.serverPacket = { peer, data in
            XCTAssertEqual(peer, pair.clientID)
            XCTAssertEqual(try? SeamlessWindowCodec.decode(data), message)
            delivered.fulfill()
        }
        try await pair.start(clientReady: { _ in clientReady.fulfill() })
        let ready = await XCTWaiter.fulfillment(of: [serverReady, clientReady], timeout: 5)
        XCTAssertEqual(ready, .completed)
        XCTAssertTrue(pair.client?.send(try SeamlessWindowCodec.encode(message)) == true)
        XCTAssertFalse(pair.client?.send(Data(count: SeamlessWindowLimits.maximumControlBytes + 1)) == true)
        let result = await XCTWaiter.fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(result, .completed)
    }

    func testWrongWorkspaceKeyClosesWithoutAuthenticating() async throws {
        let pair = try ConnectionPair()
        defer { pair.close() }
        let closed = expectation(description: "wrong-key connection rejected")
        pair.serverClosed = { closed.fulfill() }
        pair.serverReady = { _ in XCTFail("Wrong key must not authenticate") }
        try await pair.start(clientKey: Data(repeating: 2, count: 32))
        let result = await XCTWaiter.fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertNil(pair.server?.peer)
    }

    func testVideoHelloCannotAuthenticateOnControlLane() async throws {
        let pair = try ConnectionPair()
        defer { pair.close() }
        let closed = expectation(description: "lane mismatch rejected")
        pair.serverClosed = { closed.fulfill() }
        pair.serverReady = { _ in XCTFail("Lane mismatch must not authenticate") }
        try await pair.start(clientLane: .video)
        let result = await XCTWaiter.fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertNil(pair.server?.peer)
    }

    func testRealH264FrameRendersAndProxyMapsInput() async throws {
        _ = NSApplication.shared
        let epoch = UUID()
        let frame = try await encodedFrame(epoch: epoch)
        try frame.validate()
        XCTAssertTrue(frame.keyframe)
        let descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Codec fixture", application: "Fixture", width: 640, height: 480)
        let host = ForegroundWindowFixture(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let proxy = SeamlessWindowProxy(descriptor: descriptor, sourceName: "Test Mac", window: host)
        defer { proxy.close() }
        XCTAssertTrue(try proxy.display(frame))
        try await eventually { proxy.isRendering }
        var inputs: [SeamlessInput] = []
        proxy.onInput = { inputs.append($0) }
        let content = try XCTUnwrap(proxy.nativeWindow.contentView)
        XCTAssertTrue(proxy.nativeWindow.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(proxy.nativeWindow.titlebarAppearsTransparent)
        XCTAssertEqual(proxy.nativeWindow.titleVisibility, .hidden)
        let titleDrag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: CGPoint(x: content.bounds.midX, y: proxy.nativeWindow.frame.height - 5),
            modifierFlags: [], timestamp: 1, windowNumber: proxy.nativeWindow.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let beforeTitleDrag = inputs.count
        let titleUp = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp,
            location: titleDrag.locationInWindow, modifierFlags: [], timestamp: 2,
            windowNumber: proxy.nativeWindow.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0))
        host.sendEvent(titleDrag)
        host.sendEvent(titleUp)
        XCTAssertEqual(inputs.dropFirst(beforeTitleDrag).map(\.kind), [.leftDown, .leftUp],
                       "Tabs in the title area must receive a complete click")
        XCTAssertEqual(host.localDrags, 0)
        let beforeLocalDrag = inputs.count
        let moved = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged,
            location: CGPoint(x: titleDrag.locationInWindow.x + 20, y: titleDrag.locationInWindow.y),
            modifierFlags: [], timestamp: 2, windowNumber: proxy.nativeWindow.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        content.mouseDown(with: titleDrag)
        content.mouseDragged(with: titleDrag)
        XCTAssertEqual(host.localDrags, 0, "Motion below the drag threshold must remain a click")
        content.mouseDragged(with: moved)
        content.mouseUp(with: titleDrag)
        XCTAssertEqual(host.localDrags, 1)
        XCTAssertEqual(inputs.count, beforeLocalDrag, "Title-area drags must not reach the source Mac")
        let inputsBeforeMove = inputs.count
        proxy.nativeWindow.setFrameOrigin(CGPoint(x: 120, y: 160))
        XCTAssertEqual(inputs.count, inputsBeforeMove, "Moving the proxy must not send remote input")
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: CGPoint(x: content.bounds.midX, y: content.bounds.midY), modifierFlags: [], timestamp: 1,
            windowNumber: proxy.nativeWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        content.mouseDown(with: click)
        let down = try XCTUnwrap(inputs.last(where: { $0.kind == .leftDown }))
        XCTAssertEqual(down.x, 0.5, accuracy: 0.01)
        XCTAssertEqual(down.y, 0.5, accuracy: 0.01)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 2, windowNumber: proxy.nativeWindow.windowNumber, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        content.keyDown(with: key)
        XCTAssertEqual(inputs.last?.kind, .keyDown)
        XCTAssertEqual(inputs.last?.modifiers, UInt64(NSEvent.ModifierFlags.command.rawValue))
        content.keyUp(with: key)
        XCTAssertEqual(inputs.last?.kind, .keyUp)
        host.foreground = false
        let beforeShortcut = inputs.count
        XCTAssertFalse(content.performKeyEquivalent(with: key))
        XCTAssertEqual(inputs.count, beforeShortcut, "Background windows must not forward shortcuts")
        host.foreground = true
        XCTAssertTrue(content.performKeyEquivalent(with: key))
        XCTAssertEqual(inputs.last?.kind, .keyDown)
        let flags = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .shift,
            timestamp: 3, windowNumber: proxy.nativeWindow.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56))
        content.flagsChanged(with: flags)
        XCTAssertEqual(inputs.last?.kind, .flagsChanged)
        XCTAssertEqual(inputs.last?.modifiers, UInt64(NSEvent.ModifierFlags.shift.rawValue))
        // Resizing the proxy changes letterboxing, never the source coordinates.
        proxy.nativeWindow.setContentSize(NSSize(width: 1_280, height: 480))
        for (type, expected) in [(NSEvent.EventType.mouseMoved, SeamlessInput.Kind.move),
            (.leftMouseUp, .leftUp), (.rightMouseDown, .rightDown), (.rightMouseUp, .rightUp),
            (.leftMouseDragged, .leftDrag), (.rightMouseDragged, .rightDrag)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 640, y: 240),
                modifierFlags: [], timestamp: 4, windowNumber: proxy.nativeWindow.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
            switch type {
            case .mouseMoved: content.mouseMoved(with: event)
            case .leftMouseUp: content.mouseUp(with: event)
            case .rightMouseDown: content.rightMouseDown(with: event)
            case .rightMouseUp: content.rightMouseUp(with: event)
            case .leftMouseDragged: content.mouseDragged(with: event)
            default: content.rightMouseDragged(with: event)
            }
            XCTAssertEqual(inputs.last?.kind, expected)
            XCTAssertEqual(try XCTUnwrap(inputs.last?.x), 0.5, accuracy: 0.01)
        }
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 10, y: 240),
            modifierFlags: [], timestamp: 5, windowNumber: proxy.nativeWindow.windowNumber,
            context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
        let beforeOutside = inputs.count
        content.mouseDown(with: outside)
        XCTAssertEqual(inputs.count, beforeOutside, "Letterbox clicks must not reach the source")
        content.mouseUp(with: outside)
        XCTAssertEqual(inputs.last?.kind, .leftUp, "Release must work outside the image")
        XCTAssertEqual(inputs.last?.x, 0)
        proxy.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertEqual(inputs.last?.kind, .releaseAll)
        let invalid = SeamlessVideoFrame(epoch: epoch, sequence: 1, width: 800, height: 480,
            keyframe: frame.keyframe, sps: frame.sps, pps: frame.pps, bytes: frame.bytes)
        XCTAssertThrowsError(try proxy.display(invalid))
        var returnedHome = false
        proxy.onClose = { returnedHome = true }
        let emergency = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.control, .option, .command], timestamp: 6,
            windowNumber: proxy.nativeWindow.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        content.keyDown(with: emergency)
        XCTAssertTrue(returnedHome)
        var visibility: [Bool] = []
        var requestedKeyframes = 0
        proxy.onVisibility = { visibility.append($0) }
        proxy.onKeyframeNeeded = { requestedKeyframes += 1 }
        host.minimized = true
        proxy.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification))
        XCTAssertEqual(inputs.last?.kind, .releaseAll)
        XCTAssertEqual(visibility.last, false)
        XCTAssertFalse(try proxy.display(frame))
        host.minimized = false
        proxy.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
        XCTAssertEqual(visibility.last, true)
        XCTAssertEqual(requestedKeyframes, 1)
        XCTAssertTrue(try proxy.display(frame))
        returnedHome = false
        proxy.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertTrue(returnedHome)
    }

    func testScaledOddSizedWindowFrameRenders() async throws {
        _ = NSApplication.shared
        let frame = try await encodedFrame(epoch: UUID(), width: 1_036, height: 1_080)
        let descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Odd fixture",
            application: "Fixture", width: 1_281, height: 1_335)
        let proxy = SeamlessWindowProxy(descriptor: descriptor, sourceName: "Test Mac")
        defer { proxy.close() }
        XCTAssertTrue(try proxy.display(frame))
    }

    func testBonjourServiceCanStartAndStopWithoutCapturingAWindow() async throws {
        let service = SeamlessWindowService(controlPort: .any, videoPort: .any)
        defer { service.stop() }
        let local = DeviceID()
        let workspace = WorkspaceSnapshot(id: WorkspaceID(), name: "Discovery fixture", localDeviceID: local,
            devices: [DeviceDescriptor(id: local, name: "Fixture", platform: .macOS)])
        try service.start(workspace: workspace, local: local, key: Data(repeating: 4, count: 32))
        try await eventually { service.listeningPorts.count == 2 && !service.isPresenting }
        let ports = service.listeningPorts
        let refreshed = WorkspaceSnapshot(id: workspace.id, name: "Refreshed fixture", localDeviceID: local,
            devices: workspace.devices)
        try service.start(workspace: refreshed, local: local, key: Data(repeating: 4, count: 32))
        XCTAssertEqual(service.listeningPorts, ports, "Workspace refresh must not rebind active listeners")
        XCTAssertNil(service.incoming)
        service.stop()
        try await eventually { !service.isPresenting }
        XCTAssertTrue(service.listeningPorts.isEmpty)
        XCTAssertEqual(service.status, "Window sharing is off")
    }

    func testReceiverAcceptsEncryptedOfferRendersMediaAndReturnsHomeOnDisconnect() async throws {
        try await receiverSession(unauthorizedInput: false)
    }

    func testReceiverRejectsSourceAttemptToInjectInputIntoViewer() async throws {
        try await receiverSession(unauthorizedInput: true)
    }

    private func receiverSession(unauthorizedInput: Bool) async throws {
        _ = NSApplication.shared
        let service = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false)
        defer { service.stop() }
        let local = DeviceID(), source = DeviceID(), workspaceID = WorkspaceID()
        let key = Data(repeating: 3, count: 32)
        let workspace = WorkspaceSnapshot(id: workspaceID, name: "Window fixture", localDeviceID: local,
            devices: [DeviceDescriptor(id: local, name: "Receiver", platform: .macOS),
                      DeviceDescriptor(id: source, name: "Source", platform: .macOS)])
        XCTAssertThrowsError(try service.start(workspace: workspace, local: local, key: Data()))
        try service.start(workspace: workspace, local: local, key: key)
        try await eventually { service.listeningPorts.count == 2 && !service.isPresenting }
        let controlReady = expectation(description: "client control ready")
        let videoReady = expectation(description: "client video ready")
        let delayedVideo = unauthorizedInput
        var clients: [SeamlessWindowConnection] = []
        defer { clients.forEach { $0.close() } }
        var messages: [SeamlessWindowMessage] = []
        for (index, lane) in [SeamlessWindowConnection.Lane.control, .video].enumerated() {
            let network = NWConnection(host: "127.0.0.1", port: service.listeningPorts[index], using: SeamlessWindowConnection.parameters())
            let client = try SeamlessWindowConnection(connection: network, lane: lane, workspace: workspaceID,
                local: source, allowed: [local], expected: local, key: key)
            client.onReady = { _ in (index == 0 ? controlReady : videoReady).fulfill() }
            client.onPacket = { _, data in if let message = try? SeamlessWindowCodec.decode(data) { messages.append(message) } }
            clients.append(client)
            if index == 0 || !delayedVideo { client.start() }
        }
        let connected = await XCTWaiter.fulfillment(of: delayedVideo ? [controlReady] : [controlReady, videoReady], timeout: 5)
        XCTAssertEqual(connected, .completed)
        let lease = WindowPresentationLease(windowID: RemoteWindowID(), source: source, destination: local)
        let descriptor = SeamlessWindowDescriptor(id: lease.windowID, title: "Fixture", application: "Fixture", width: 640, height: 480)
        XCTAssertTrue(clients[0].send(try SeamlessWindowCodec.encode(.offer(lease, descriptor))))
        // An offer auto-accepts. With no video connection yet it waits (leaving
        // `incoming` set) until one arrives; otherwise it completes atomically.
        if delayedVideo {
            try await eventually { service.incoming != nil }
            XCTAssertEqual(service.incoming?.0, lease)
            clients[1].start()
            let videoConnected = await XCTWaiter.fulfillment(of: [videoReady], timeout: 5)
            XCTAssertEqual(videoConnected, .completed)
        }
        try await eventually { messages.contains(.accept(lease)) }
        XCTAssertNil(service.incoming)
        XCTAssertTrue(service.isPresenting)
        let frame = try await encodedFrame(epoch: lease.epoch)
        XCTAssertTrue(clients[1].send(try SeamlessWindowCodec.encode(frame)))
        try await eventually { service.presentedFrameCount == 1 }
        let competing = WindowPresentationLease(windowID: RemoteWindowID(), source: source, destination: local)
        let competingDescriptor = SeamlessWindowDescriptor(id: competing.windowID, title: "Second window", application: "Fixture", width: 640, height: 480)
        XCTAssertTrue(clients[0].send(try SeamlessWindowCodec.encode(.offer(competing, competingDescriptor))))
        try await eventually { messages.contains(.reject(competing.epoch)) }
        XCTAssertTrue(service.isPresenting, "A competing offer must not evict the accepted presentation")
        XCTAssertNil(service.incoming)
        // A replay requests an IDR; it cannot replace the displayed access unit.
        try await eventually { !clients[1].isSending }
        XCTAssertTrue(clients[1].send(try SeamlessWindowCodec.encode(frame)))
        try await eventually { messages.contains(.keyframe(lease.epoch)) }
        XCTAssertEqual(service.presentedFrameCount, 1)
        // The real timer must renew the accepted session through its control
        // connection while video remains idle.
        try await eventually { messages.contains(.heartbeat(lease.epoch)) }
        XCTAssertTrue(clients[0].send(try SeamlessWindowCodec.encode(.heartbeat(lease.epoch))))
        if unauthorizedInput {
            // The viewer is never an input-injection target for its source.
            XCTAssertTrue(clients[0].send(try SeamlessWindowCodec.encode(.input(lease.epoch, SeamlessInput(kind: .keyDown)))))
        } else { clients[1].close() }
        try await eventually { !service.isPresenting }
        XCTAssertTrue(service.status.contains(unauthorizedInput ? "stopped" : "Connection ended"))
        service.returnHome(); service.stop()
        XCTAssertTrue(service.listeningPorts.isEmpty)
    }

    private func encodedFrame(epoch: UUID, width: Int = 640, height: Int = 480) async throws -> SeamlessVideoFrame {
        let encoded = expectation(description: "VideoToolbox emits H264")
        var result: SeamlessVideoFrame?
        let encoder = try WindowH264Output(epoch: epoch, width: width, height: height, onFrame: { frame in
            result = frame; encoded.fulfill(); return true
        }, onFailure: { XCTFail("Encoder failed") })
        defer { encoder.stop() }
        encoder.requestKeyframe()
        encoder.queue.async {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else { XCTFail("Pixel buffer allocation failed"); return }
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
                    memset(base, plane == 0 ? 16 : 128,
                        CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            encoder.encode(buffer, at: CMTime(value: 1, timescale: 30))
        }
        let completed = await XCTWaiter.fulfillment(of: [encoded], timeout: 10)
        XCTAssertEqual(completed, .completed)
        return try XCTUnwrap(result)
    }

    /// returnHome() while capture start is still in flight must not leave
    /// captureTask set: isPresenting would stay true forever and every later
    /// present() would fail with .unavailable until relaunch.
    func testReturnHomeDuringCaptureStartupDoesNotWedgePresenting() async throws {
        let receiver = try WindowReceiverFixture()
        receiver.start()
        defer { receiver.stop() }
        try await eventually { receiver.listeners.allSatisfy { ($0.port?.rawValue ?? 0) != 0 } }
        let capture = WindowCaptureFixture()
        capture.blocksStart = true
        let service = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false,
            directControlPort: try XCTUnwrap(receiver.listeners[0].port),
            directVideoPort: try XCTUnwrap(receiver.listeners[1].port), capture: capture)
        defer { capture.releaseStart(); service.stop() }
        let source = DeviceDescriptor(id: receiver.sourceID, name: "Source", platform: .macOS)
        let destination = DeviceDescriptor(id: receiver.destinationID, name: "Viewer",
            peerAddresses: [try PeerAddress("127.0.0.1")], platform: .macOS)
        let workspace = WorkspaceSnapshot(id: receiver.workspaceID, name: "Source fixture", localDeviceID: source.id,
            devices: [source, destination])
        try service.start(workspace: workspace, local: source.id, key: receiver.key)
        try await eventually { !service.isPresenting }
        try service.present(capture.descriptor, on: destination.id)
        XCTAssertTrue(service.requiresExclusiveInput, "An actual presentation must still request exclusive input")
        // Accepted, so beginCapture() is running and parked inside start().
        try await eventually { capture.starts == 1 }
        service.returnHome()
        service.returnHome()
        try await eventually { capture.stops == 1 }
        XCTAssertTrue(service.isPresenting, "Teardown must not admit a new owner while cancelled startup is settling")
        XCTAssertThrowsError(try service.present(capture.descriptor, on: destination.id))
        capture.releaseStart()
        try await eventually { !service.isPresenting }
        XCTAssertEqual(capture.stops, 1, "Repeated return must not queue another teardown")
        // The service must be usable again rather than permanently busy.
        try service.present(capture.descriptor, on: destination.id)
    }

    func testSourceRoutesOnlyItsLeaseInputAndReleasesOnWindowLoss() async throws {
        let receiver = try WindowReceiverFixture()
        receiver.start()
        defer { receiver.stop() }
        try await eventually { receiver.listeners.allSatisfy { ($0.port?.rawValue ?? 0) != 0 } }
        let capture = WindowCaptureFixture()
        let service = SeamlessWindowService(controlPort: .any, videoPort: .any, enableBonjour: false,
            directControlPort: try XCTUnwrap(receiver.listeners[0].port),
            directVideoPort: try XCTUnwrap(receiver.listeners[1].port), capture: capture)
        defer { service.stop() }
        let source = DeviceDescriptor(id: receiver.sourceID, name: "Source", platform: .macOS)
        let destination = DeviceDescriptor(id: receiver.destinationID, name: "Viewer",
            peerAddresses: [try PeerAddress("127.0.0.1")], platform: .macOS)
        let workspace = WorkspaceSnapshot(id: receiver.workspaceID, name: "Source fixture", localDeviceID: source.id,
            devices: [source, destination])
        try service.start(workspace: workspace, local: source.id, key: receiver.key)
        try await eventually { !service.isPresenting }
        let catalog = try await service.catalog()
        XCTAssertEqual(catalog, [capture.descriptor])
        try service.present(capture.descriptor, on: destination.id)
        try await eventually { capture.frameSink != nil && service.status.hasPrefix("Sharing") }
        let lease = try XCTUnwrap(receiver.lease)
        // The proxy can send input (e.g. a resign-key releaseAll) before the
        // very first video frame is sent; it must be dropped, not treated as
        // stale and used to tear down an otherwise-healthy session.
        try receiver.send(.input(lease.epoch, SeamlessInput(kind: .releaseAll)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(service.isPresenting, "An early input before the first frame must not end the session")
        let frame = try await encodedFrame(epoch: lease.epoch)
        XCTAssertTrue(capture.frameSink?(frame) == true)
        try await eventually { receiver.frames.count == 1 }
        XCTAssertEqual(receiver.frames[0], frame)
        let click = SeamlessInput(kind: .leftDown, x: 0.25, y: 0.75)
        capture.target.sendError = .inputBlocked
        let beforeBlocked = capture.target.releases
        try receiver.send(.input(lease.epoch, click))
        try await eventually { capture.target.releases > beforeBlocked }
        XCTAssertTrue(service.isPresenting, "A blocked title click must preserve the presentation")
        XCTAssertTrue(capture.target.events.isEmpty)
        capture.target.sendError = nil
        try receiver.send(.input(lease.epoch, click))
        try await eventually { capture.target.events.contains(click) }
        let initialReleases = capture.target.releases
        try receiver.send(.visibility(lease.epoch, false))
        try await eventually { capture.paused }
        XCTAssertGreaterThan(capture.target.releases, initialReleases)
        XCTAssertFalse(capture.frameSink?(frame) == true, "A minimized viewer must not receive video")
        try receiver.send(.visibility(lease.epoch, true))
        try await eventually { !capture.paused && capture.keyframes > 0 }
        let keyframes = capture.keyframes
        try receiver.send(.keyframe(lease.epoch))
        try await eventually { capture.keyframes > keyframes }
        // The source watchdog must restore control when the selected window is
        // gone, regardless of a still-healthy media connection.
        let stopped = capture.stops
        capture.target.isAvailable = false
        try await eventually { !service.isPresenting && capture.stops > stopped }
        XCTAssertGreaterThan(capture.target.releases, initialReleases)
        let oldFailure = capture.failureSink
        oldFailure?()
        XCTAssertFalse(service.isPresenting, "An old capture callback cannot revive its lease")
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line, _ predicate: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard predicate() else {
            XCTFail("Timed out waiting for the window session", file: file, line: line)
            throw SeamlessWindowError.unavailable
        }
    }
}

@MainActor
private final class ForegroundWindowFixture: SeamlessProxyWindow {
    var localDrags = 0
    override func performDrag(with event: NSEvent) { localDrags += 1 }
    var foreground = false
    var minimized = false
    override var isKeyWindow: Bool { foreground }
    override var isMiniaturized: Bool { minimized }
}

@MainActor
private final class WindowInputFixture: SeamlessInputTarget {
    var isAvailable = true
    var events: [SeamlessInput] = []
    var releases = 0
    var sendError: SeamlessWindowError?
    func send(_ input: SeamlessInput) throws {
        try input.validate()
        if let sendError { throw sendError }
        events.append(input)
    }
    func releaseAll() { releases += 1 }
}

@MainActor
private final class WindowCaptureFixture: SeamlessCaptureSource {
    let descriptor = SeamlessWindowDescriptor(id: RemoteWindowID(), title: "Fixture", application: "Fixture", width: 640, height: 480)
    let target = WindowInputFixture()
    var frameSink: (@MainActor @Sendable (SeamlessVideoFrame) -> Bool)?
    var failureSink: (@MainActor @Sendable () -> Void)?
    var keyframes = 0
    var paused = false
    var stops = 0
    /// Reproduces returnHome() running while capture startup is still in
    /// flight. Parks on a continuation rather than Task.sleep because a real
    /// SCStream.startCapture() is not cancellation-aware — a cancellable sleep
    /// would unblock on cancel and hide the wedge.
    var blocksStart = false
    private var startGate: CheckedContinuation<Void, Never>?
    var starts = 0
    func releaseStart() { startGate?.resume(); startGate = nil }
    func catalog() async throws -> [SeamlessWindowDescriptor] { [descriptor] }
    func inputTarget(for id: RemoteWindowID) throws -> any SeamlessInputTarget {
        guard id == descriptor.id else { throw SeamlessWindowError.unavailable }; return target
    }
    func start(id: RemoteWindowID, epoch: UUID,
               onFrame: @escaping @MainActor @Sendable (SeamlessVideoFrame) -> Bool,
               onFailure: @escaping @MainActor @Sendable () -> Void) async throws {
        starts += 1
        if blocksStart { await withCheckedContinuation { startGate = $0 } }
        frameSink = onFrame; failureSink = onFailure
    }
    func requestKeyframe() { keyframes += 1 }
    func setPaused(_ paused: Bool) { self.paused = paused }
    func stop() async { stops += 1 }
}

@MainActor
private final class WindowReceiverFixture {
    let sourceID = DeviceID(), destinationID = DeviceID(), workspaceID = WorkspaceID()
    let key = Data(repeating: 5, count: 32)
    let listeners: [NWListener]
    var connections: [SeamlessWindowConnection] = []
    var control: SeamlessWindowConnection?
    var lease: WindowPresentationLease?
    var frames: [SeamlessVideoFrame] = []
    init() throws {
        listeners = try [NWListener(using: SeamlessWindowConnection.parameters(), on: .any),
                         NWListener(using: SeamlessWindowConnection.parameters(), on: .any)]
    }
    func start() {
        for (index, listener) in listeners.enumerated() {
            listener.newConnectionHandler = { [weak self] network in
                Task { @MainActor [weak self] in
                    guard let self else { network.cancel(); return }
                    do {
                        let connection = try SeamlessWindowConnection(connection: network, lane: index == 0 ? .control : .video,
                            workspace: self.workspaceID, local: self.destinationID, allowed: [self.sourceID],
                            expected: self.sourceID, key: self.key)
                        self.connections.append(connection)
                        if index == 0 { self.control = connection }
                        connection.onPacket = { [weak self, weak connection] _, data in
                            guard let self else { return }
                            do {
                                if index == 1 { self.frames.append(try SeamlessWindowCodec.decodeFrame(data)); return }
                                if case let .offer(lease, _) = try SeamlessWindowCodec.decode(data) {
                                    self.lease = lease
                                    connection?.send(try SeamlessWindowCodec.encode(.accept(lease)))
                                }
                            } catch { XCTFail("Receiver fixture rejected a valid packet: \(error)") }
                        }
                        connection.start()
                    } catch { XCTFail("Receiver fixture connection failed: \(error)"); network.cancel() }
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
    }
    func send(_ message: SeamlessWindowMessage) throws {
        XCTAssertTrue(control?.send(try SeamlessWindowCodec.encode(message)) == true)
    }
    func stop() { listeners.forEach { $0.cancel() }; connections.forEach { $0.close() } }
}

@MainActor
private final class ConnectionPair {
    let serverID = DeviceID()
    let clientID = DeviceID()
    let workspace = WorkspaceID()
    let key = Data(repeating: 1, count: 32)
    let listener: NWListener
    var client: SeamlessWindowConnection?
    var server: SeamlessWindowConnection?
    var serverReady: ((DeviceID) -> Void)?
    var serverPacket: ((DeviceID, Data) -> Void)?
    var serverClosed: (() -> Void)?

    init() throws { listener = try NWListener(using: SeamlessWindowConnection.parameters(), on: .any) }

    func start(clientKey: Data? = nil, clientLane: SeamlessWindowConnection.Lane = .control,
               clientReady: ((DeviceID) -> Void)? = nil) async throws {
        let listening = XCTestExpectation(description: "listener ready")
        listener.stateUpdateHandler = { state in if case .ready = state { listening.fulfill() } }
        listener.newConnectionHandler = { [weak self] network in
            Task { @MainActor [weak self] in
                guard let self else { network.cancel(); return }
                do {
                    let server = try SeamlessWindowConnection(connection: network, lane: .control, workspace: self.workspace,
                        local: self.serverID, allowed: [self.clientID], expected: self.clientID, key: self.key)
                    self.server = server
                    server.onReady = self.serverReady; server.onPacket = self.serverPacket; server.onClosed = self.serverClosed
                    server.start()
                } catch { XCTFail("Could not create server: \(error)"); network.cancel() }
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        let result = await XCTWaiter.fulfillment(of: [listening], timeout: 3)
        XCTAssertEqual(result, .completed)
        let port = try XCTUnwrap(listener.port)
        let network = NWConnection(host: "127.0.0.1", port: port, using: SeamlessWindowConnection.parameters())
        let client = try SeamlessWindowConnection(connection: network, lane: clientLane, workspace: workspace,
            local: clientID, allowed: [serverID], expected: serverID, key: clientKey ?? key)
        self.client = client; client.onReady = clientReady
        client.start()
    }

    func close() {
        listener.cancel()
        client?.onClosed = nil; server?.onClosed = nil
        client?.close(); server?.close()
        client = nil; server = nil
    }
}
