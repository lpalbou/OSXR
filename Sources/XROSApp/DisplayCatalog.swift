import AppKit
import CoreGraphics
import Foundation

struct DisplayDescriptor {
    let id: CGDirectDisplayID
    let name: String
    let bounds: CGRect
    let isBuiltin: Bool
    let isVirtual: Bool
    let screen: NSScreen?
}

enum DisplayCatalog {
    static let virtualModelNumber: UInt32 = 0x7669_7274

    static func allDisplays() -> [DisplayDescriptor] {
        var activeCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &activeCount)

        let capacity = Int(max(activeCount, 1))
        let ids = UnsafeMutablePointer<CGDirectDisplayID>.allocate(capacity: capacity)
        defer { ids.deallocate() }

        var resolvedCount: UInt32 = 0
        let error = CGGetOnlineDisplayList(activeCount, ids, &resolvedCount)
        guard error == .success else {
            return []
        }

        return (0 ..< Int(resolvedCount)).map { index in
            let id = ids[index]
            let screen = screen(for: id)
            let resolvedName = screen?.localizedName ?? "Display \(id)"
            return DisplayDescriptor(
                id: id,
                name: resolvedName,
                bounds: CGDisplayBounds(id),
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isVirtual: isOSXRVirtualDisplay(id: id, name: resolvedName),
                screen: screen
            )
        }
    }

    static func preferredXRDisplay() -> DisplayDescriptor? {
        let xrDisplays = allDisplays()
            .filter { !$0.isVirtual }
            .filter(isLikelyXRDisplay)
        let ranked = xrDisplays.sorted { lhs, rhs in
            score(lhs) > score(rhs)
        }
        return ranked.first
    }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return number.uint32Value == id
        }
    }

    private static func score(_ display: DisplayDescriptor) -> Int {
        let lowercasedName = display.name.lowercased()
        var value = 0
        if lowercasedName.contains("xreal") || lowercasedName.contains("nreal") {
            value += 100
        }
        if lowercasedName.contains("one") || lowercasedName.contains("air") {
            value += 20
        }
        if !display.isBuiltin {
            value += 10
        }
        if display.bounds.width >= 1900, display.bounds.height >= 1000 {
            value += 5
        }
        return value
    }

    private static func isLikelyXRDisplay(_ display: DisplayDescriptor) -> Bool {
        let lowercasedName = display.name.lowercased()
        return lowercasedName.contains("xreal") || lowercasedName.contains("nreal")
    }

    private static func isOSXRVirtualDisplay(id: CGDirectDisplayID, name: String) -> Bool {
        if CGDisplayModelNumber(id) == virtualModelNumber {
            return true
        }

        switch name.lowercased() {
        case "xr left", "xr center", "xr right":
            return true
        default:
            return false
        }
    }
}
