import AppKit
import CoreGraphics
import Foundation

func screen(for id: CGDirectDisplayID) -> NSScreen? {
    NSScreen.screens.first { screen in
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return false
        }
        return number.uint32Value == id
    }
}

var activeCount: UInt32 = 0
CGGetOnlineDisplayList(0, nil, &activeCount)
let capacity = Int(max(activeCount, 1))
let ids = UnsafeMutablePointer<CGDirectDisplayID>.allocate(capacity: capacity)
defer { ids.deallocate() }

var resolvedCount: UInt32 = 0
let error = CGGetOnlineDisplayList(activeCount, ids, &resolvedCount)
guard error == .success else {
    print("CGGetOnlineDisplayList failed: \(error.rawValue)")
    exit(1)
}

for index in 0 ..< Int(resolvedCount) {
    let id = ids[index]
    let screenObject = screen(for: id)
    let name = screenObject?.localizedName ?? "Display \(id)"
    let bounds = CGDisplayBounds(id)
    let isVirtual = CGDisplayModelNumber(id) == 0x7669_7274
    print(
        "id=\(id) name=\(name) bounds=\(NSStringFromRect(bounds)) main=\(CGDisplayIsMain(id) != 0) builtin=\(CGDisplayIsBuiltin(id) != 0) virtual=\(isVirtual)"
    )
}
