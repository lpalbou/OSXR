import CoreGraphics
import Foundation
import XRVirtualDisplayBridge

enum VirtualDisplayManagerError: LocalizedError {
    case privateAPIUnavailable
    case creationFailed(String)

    var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            return "The private CGVirtualDisplay API is unavailable on this macOS version."
        case .creationFailed(let message):
            return message
        }
    }
}

final class VirtualDisplayManager {
    private static let displayWidth: UInt32 = 1920
    private static let displayHeight: UInt32 = 1080
    private static let displayPixelsPerInch: UInt32 = 110
    private static let displayRefreshRate = 60.0

    static func desiredDisplayNames(for layoutMode: WorkspaceLayoutMode) -> [String] {
        switch layoutMode {
        case .twoScreens:
            return ["XR Left", "XR Right"]
        case .threeScreens:
            return ["XR Left", "XR Center", "XR Right"]
        case .fourScreens:
            return ["XR Left", "XR Center", "XR Right", "XR Top"]
        case .fiveScreens:
            return ["XR Left", "XR Center", "XR Right", "XR Top", "XR Bottom"]
        }
    }

    func syncWorkspace(
        layoutMode: WorkspaceLayoutMode,
        preferredMainDisplayID: CGDirectDisplayID
    ) throws -> [MonitorSurface] {
        guard XRVirtualDisplayBridgeIsAvailable() else {
            throw VirtualDisplayManagerError.privateAPIUnavailable
        }

        let desiredNames = Self.desiredDisplayNames(for: layoutMode)
        let desiredNameSet = Set(desiredNames)
        let existingDisplays = Dictionary(grouping: DisplayCatalog.virtualDisplays(), by: \.name)
        var displayIDsByName: [String: CGDirectDisplayID] = [:]
        var displayIDsToDestroy: [CGDirectDisplayID] = []

        for name in desiredNames {
            let candidates = (existingDisplays[name] ?? []).sorted { $0.id < $1.id }
            if let preservedDisplay = candidates.first {
                displayIDsByName[name] = preservedDisplay.id
                displayIDsToDestroy.append(contentsOf: candidates.dropFirst().map(\.id))
            }
        }

        for (name, displays) in existingDisplays where !desiredNameSet.contains(name) {
            displayIDsToDestroy.append(contentsOf: displays.map(\.id))
        }

        let uniqueDestroyIDs = Array(Set(displayIDsToDestroy)).sorted()
        if !uniqueDestroyIDs.isEmpty {
            log("destroying virtual displays: \(uniqueDestroyIDs.map(String.init).joined(separator: ", "))")
            uniqueDestroyIDs.forEach { displayID in
                _ = XRVirtualDisplayBridgeDestroy(displayID)
            }
        }

        // macOS currently places these private virtual displays in reverse creation order,
        // so create them right-to-left and then return them in the user-facing order.
        let creationOrder = desiredNames.reversed().filter { displayIDsByName[$0] == nil }
        if !creationOrder.isEmpty {
            log("creating virtual displays: \(creationOrder.joined(separator: ", "))")
        }

        for name in creationOrder {
            var error: NSError?
            let displayID = XRVirtualDisplayBridgeCreate(
                Self.displayWidth,
                Self.displayHeight,
                Self.displayPixelsPerInch,
                Self.displayRefreshRate,
                false,
                false,
                name,
                &error
            )

            if displayID == 0 {
                throw VirtualDisplayManagerError.creationFailed(error?.localizedDescription ?? "Unknown virtual display error.")
            }

            displayIDsByName[name] = displayID
        }

        XRVirtualDisplayBridgeNormalizeAll(preferredMainDisplayID)

        let monitors = desiredNames.compactMap { name -> MonitorSurface? in
            guard let displayID = displayIDsByName[name] else {
                return nil
            }
            return makeMonitorSurface(displayID: displayID, name: name)
        }

        log("active virtual workspace: \(monitors.map { "\($0.name)=\($0.id)" }.joined(separator: ", "))")
        return monitors
    }

    func destroyAll() {
        XRVirtualDisplayBridgeDestroyAll()
    }

    private func makeMonitorSurface(
        displayID: CGDirectDisplayID,
        name: String
    ) -> MonitorSurface {
        MonitorSurface(
            id: displayID,
            name: name,
            pixelSize: CGSize(
                width: max(CGFloat(CGDisplayPixelsWide(displayID)), 1),
                height: max(CGFloat(CGDisplayPixelsHigh(displayID)), 1)
            ),
            yawDegrees: 0,
            radialAngleDegrees: nil,
            curvatureDegrees: 0,
            pitchDegrees: 0,
            distanceMeters: 1.1,
            widthMeters: 1.0,
            lateralOffsetMeters: 0,
            verticalOffsetMeters: 0
        )
    }

    private func log(_ message: String) {
        print("[OSXR][VirtualDisplay] \(message)")
    }
}
