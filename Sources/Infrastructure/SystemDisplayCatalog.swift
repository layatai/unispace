import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import UniSpaceApplication
import UniSpaceDomain

public struct SystemDisplayCatalog: DisplayCatalog {
    public init() {}

    public func currentDisplays(for deviceID: DeviceID) -> [DisplayDescriptor] {
        NSScreen.screens.compactMap { screen in
            guard let id = Self.identifier(for: screen, deviceID: deviceID) else { return nil }
            let frame = screen.frame
            return DisplayDescriptor(
                id: id,
                deviceID: deviceID,
                name: screen.localizedName,
                frame: DisplayRect(
                    x: frame.origin.x,
                    y: frame.origin.y,
                    width: frame.size.width,
                    height: frame.size.height
                ),
                scaleFactor: screen.backingScaleFactor,
                isMain: screen == NSScreen.main
            )
        }
    }

    @MainActor
    static func screen(for id: DisplayID, deviceID: DeviceID) -> NSScreen? {
        NSScreen.screens.first { identifier(for: $0, deviceID: deviceID) == id }
    }

    private static func identifier(for screen: NSScreen, deviceID: DeviceID) -> DisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let displayUUID = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
              let uuid = UUID(uuidString: CFUUIDCreateString(nil, displayUUID) as String) else { return nil }
        #if DEBUG
        guard !SeamlessWindowParking.reserves(uuid) else { return nil }
        #endif
        return stableIdentifier(deviceID: deviceID, displayUUID: uuid)
    }

    /// Core Graphics UUIDs identify a physical display on one Mac, but the
    /// same value may occur on another Mac. Include UniSpace's persistent Mac
    /// ID so display identity is stable and unique throughout a workspace.
    static func stableIdentifier(deviceID: DeviceID, displayUUID: UUID) -> DisplayID {
        let input = Data("\(deviceID.rawValue.uuidString):\(displayUUID.uuidString)".utf8)
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80 // RFC 9562 UUID version 8 (custom)
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return DisplayID(rawValue: UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )))
    }
}
