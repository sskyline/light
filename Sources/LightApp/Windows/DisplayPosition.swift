import AppKit
import LightCore

extension NSScreen {
    var lightDisplayID: Int? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }

    var lightDescriptor: DisplayDescriptor {
        DisplayDescriptor(
            id: lightDisplayID,
            key: makeDisplayKey(localizedName: localizedName, size: frame.size, scale: backingScaleFactor),
            frame: frame, visibleFrame: visibleFrame
        )
    }
}

/// Store coordinates relative to the display's visible top-left corner so dock changes
/// and a rearrangement of monitors do not move a saved capsule to another screen.
struct DisplayPosition {
    let defaults: UserDefaults?
    private let key = "capsulePosition"

    func save(anchor: CGPoint, on display: DisplayDescriptor) {
        let area = display.visibleFrame
        var record: [String: Any] = [
            "displayKey": display.key,
            "x": anchor.x - area.minX,
            "top": area.maxY - anchor.y
        ]
        if let id = display.id { record["display"] = id }
        defaults?.set(record, forKey: key)
    }

    func read() -> SavedCapsulePosition? {
        guard let saved = defaults?.dictionary(forKey: key),
              let x = (saved["x"] as? NSNumber)?.doubleValue, x.isFinite,
              let top = (saved["top"] as? NSNumber)?.doubleValue, top.isFinite else { return nil }
        return SavedCapsulePosition(displayID: (saved["display"] as? NSNumber)?.intValue,
                                    displayKey: saved["displayKey"] as? String, x: CGFloat(x), top: CGFloat(top))
    }
}
