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
    static func desiredDisplayNames(for layoutMode: WorkspaceLayoutMode) -> [String] {
        switch layoutMode {
        case .twoScreens:
            return ["XR Center", "XR Right"]
        case .threeScreens:
            return ["XR Left", "XR Center", "XR Right"]
        case .fourScreens:
            return ["XR Left", "XR Center", "XR Right", "XR Top"]
        case .fiveScreens:
            return ["XR Left", "XR Center", "XR Right", "XR Top", "XR Bottom"]
        }
    }

    func createDefaultWorkspace(
        layoutMode: WorkspaceLayoutMode,
        preferredMainDisplayID: CGDirectDisplayID
    ) throws -> [MonitorSurface] {
        guard XRVirtualDisplayBridgeIsAvailable() else {
            throw VirtualDisplayManagerError.privateAPIUnavailable
        }

        let desiredNames = Self.desiredDisplayNames(for: layoutMode)

        // macOS currently places these private virtual displays in reverse creation order,
        // so create them right-to-left and then return them in the user-facing order.
        let creationOrder = Array(desiredNames.reversed())
        var created: [MonitorSurface] = []

        for name in creationOrder {
            var error: NSError?
            let displayID = XRVirtualDisplayBridgeCreate(
                1920,
                1080,
                110,
                60,
                false,
                false,
                name,
                &error
            )

            if displayID == 0 {
                throw VirtualDisplayManagerError.creationFailed(error?.localizedDescription ?? "Unknown virtual display error.")
            }

            created.append(MonitorSurface(
                id: displayID,
                name: name,
                pixelSize: CGSize(width: 1920, height: 1080),
                yawDegrees: 0,
                radialAngleDegrees: nil,
                curvatureDegrees: 0,
                pitchDegrees: 0,
                distanceMeters: 1.1,
                widthMeters: 1.0,
                lateralOffsetMeters: 0,
                verticalOffsetMeters: 0
            ))
        }

        XRVirtualDisplayBridgeNormalizeAll(preferredMainDisplayID)

        let byName = Dictionary(uniqueKeysWithValues: created.map { ($0.name, $0) })
        return desiredNames.compactMap { byName[$0] }
    }

    func destroyAll() {
        XRVirtualDisplayBridgeDestroyAll()
    }
}
