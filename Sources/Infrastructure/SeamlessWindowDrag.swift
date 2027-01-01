import AppKit
import UniSpaceApplication
import UniSpaceDomain

/// Value snapshot of a mouse or key event from the desktop input tap.
public struct WindowDragInput: Sendable {
    let type: CGEventType
    let location: CGPoint
    let keyCode: Int64

    init(type: CGEventType, event: CGEvent) {
        self.type = type
        location = event.location
        keyCode = type == .keyDown ? event.getIntegerValueField(.keyboardEventKeycode) : 0
    }
}

@MainActor
final class SeamlessWindowDrag {
    struct Window {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect

        static func under(_ point: CGPoint) -> Window? {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID) as? [[String: Any]] else { return nil }
            return under(point, in: list)
        }

        static func under(_ point: CGPoint, in list: [[String: Any]]) -> Window? {
            for item in list {
                // WindowServer overlays can cover the display without receiving clicks.
                guard (item[kCGWindowLayer as String] as? Int) == 0,
                      (item[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let bounds = item[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                      rect.contains(point) else { continue }
                guard let id = item[kCGWindowNumber as String] as? CGWindowID,
                      let pid = item[kCGWindowOwnerPID as String] as? pid_t else { return nil }
                return Window(id: id, pid: pid, frame: rect)
            }
            return nil
        }

        func currentFrame(onScreen: Bool = true) -> CGRect? {
            guard let list = CGWindowListCreateDescriptionFromArray([NSNumber(value: id)] as CFArray) as? [[String: Any]],
                  let item = list.first,
                  item[kCGWindowNumber as String] as? CGWindowID == id,
                  item[kCGWindowOwnerPID as String] as? pid_t == pid,
                  !onScreen || item[kCGWindowIsOnscreen as String] as? Bool == true,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }

        func moved(to current: CGRect, mouseDelta: CGPoint) -> Bool {
            let dx = current.minX - frame.minX, dy = current.minY - frame.minY
            // AppKit may constrain one axis at the desktop boundary. Require
            // matching motion on at least one axis and reject native resizes.
            return current.size == frame.size &&
                ((abs(dx) >= 4 && dx * mouseDelta.x > 0) || (abs(dy) >= 4 && dy * mouseDelta.y > 0))
        }
    }

    enum Item {
        case source(Window)
        case proxy(Window, WindowPresentationLease)

        var window: Window {
            switch self {
            case let .source(window), let .proxy(window, _): window
            }
        }
    }

    private var grabbed: (item: Item, start: CGPoint)?
    private var cancelled = false
    private var destination: EdgeTransition?
    private var preview: NSPanel?

    func cancel() {
        grabbed = nil
        cancelled = false
        clearPreview()
    }

    private func clearPreview() {
        destination = nil
        if preview?.isVisible == true { preview?.orderOut(nil) }
    }

    /// Returns true to keep the event out of KVM routing, not out of AppKit.
    func handle(
        _ event: WindowDragInput,
        localInputAvailable: Bool,
        pick: (CGPoint) -> Item?,
        route: (Item, CGPoint) -> EdgeTransition?,
        currentFrame: (Window) -> CGRect? = { $0.currentFrame() },
        name: (DeviceID) -> String,
        drop: (Item, EdgeTransition) -> Void
    ) -> Bool {
        guard localInputAvailable else { cancel(); return false }
        switch event.type {
        case .leftMouseDown:
            cancel()
            if let item = pick(event.location) { grabbed = (item, event.location) }
            return false
        case .leftMouseDragged, .leftMouseUp:
            let releasing = event.type == .leftMouseUp
            defer { if releasing { cancel() } }
            guard let grabbed else { return false }
            // WindowServer may not have applied the last drag event yet. Keep
            // a held local drag out of KVM without committing an unproven move.
            guard let point = appKitPoint(event.location), let target = route(grabbed.item, point) else {
                clearPreview(); return true
            }
            guard
                  let frame = currentFrame(grabbed.item.window),
                  grabbed.item.window.moved(to: frame, mouseDelta: CGPoint(
                    x: event.location.x - grabbed.start.x, y: event.location.y - grabbed.start.y)) else {
                clearPreview(); return true
            }
            if releasing {
                if !cancelled, let destination,
                   target.sourceDisplayID == destination.sourceDisplayID, target.sourceEdge == destination.sourceEdge,
                   target.targetDeviceID == destination.targetDeviceID, target.targetDisplayID == destination.targetDisplayID,
                   target.entryEdge == destination.entryEdge {
                    drop(grabbed.item, target)
                }
            } else if !cancelled {
                destination = target
                showPreview(at: point, text: "Release to send to \(name(target.targetDeviceID))")
            }
            return true
        case .keyDown:
            if grabbed != nil, event.keyCode == 53 { cancelled = true; clearPreview() }
            return false
        default:
            return false
        }
    }

    private func appKitPoint(_ point: CGPoint) -> CGPoint? {
        guard let primary = NSScreen.screens.first else { return nil }
        return CGPoint(x: point.x, y: primary.frame.maxY - point.y)
    }

    private func showPreview(at point: CGPoint, text: String) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(point) }) else { return }
        let panel: NSPanel
        if let preview {
            panel = preview
        } else {
            panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.backgroundColor = .windowBackgroundColor
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSTextField(labelWithString: "")
            preview = panel
        }
        guard let label = panel.contentView as? NSTextField else { return }
        label.stringValue = text
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        let size = CGSize(width: min(label.intrinsicContentSize.width + 24, 340), height: 32)
        let frame = screen.visibleFrame
        panel.setFrame(CGRect(x: min(max(point.x + 14, frame.minX), frame.maxX - size.width),
            y: min(max(point.y - 44, frame.minY), frame.maxY - size.height),
            width: size.width, height: size.height), display: true)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
