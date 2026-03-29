import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class WindowPlacementCoordinator {
    private struct WindowCandidate {
        let pid: pid_t
        let currentBounds: CGRect
    }

    private let excludedOwners: Set<String> = [
        "xr-os",
        "osxr",
        "OSXR",
        "Window Server",
        "Dock",
        "SystemUIServer",
        "Control Center",
        "NotificationCenter",
        "loginwindow",
    ]

    func placeVisibleWindows(on monitors: [MonitorSurface]) {
        guard AXIsProcessTrusted(), !monitors.isEmpty else {
            return
        }

        let orderedMonitors = preferredMonitorOrder(from: monitors)
        let targetFrames = orderedMonitors.map(targetFrame(for:))
        let candidates = visibleWindowCandidates(limit: targetFrames.count)

        for (candidate, targetFrame) in zip(candidates, targetFrames) {
            guard let window = preferredWindow(for: candidate.pid) else {
                continue
            }
            move(window: window, to: targetFrame)
        }
    }

    func rescueWindowsToVisibleMonitors(_ monitors: [MonitorSurface]) {
        guard AXIsProcessTrusted(), !monitors.isEmpty else {
            return
        }

        let orderedMonitors = preferredMonitorOrder(from: monitors)
        let allowedDisplayIDs = Set(monitors.map(\.id))
        let targetFrames = orderedMonitors.map(targetFrame(for:))
        let rescueCandidates = windowsOutsideVisibleMonitors(allowedDisplayIDs: allowedDisplayIDs)
        guard !rescueCandidates.isEmpty, !targetFrames.isEmpty else {
            return
        }

        var frameIndex = 0
        for candidate in rescueCandidates {
            guard let window = preferredWindow(for: candidate.pid) else {
                continue
            }
            let targetFrame = targetFrames[frameIndex % targetFrames.count]
            frameIndex += 1
            move(window: window, to: targetFrame)
        }
    }

    private func preferredMonitorOrder(from monitors: [MonitorSurface]) -> [MonitorSurface] {
        let byName = Dictionary(uniqueKeysWithValues: monitors.map { ($0.name, $0) })
        let preferredNames = ["XR Center", "XR Left", "XR Right", "XR Top", "XR Bottom"]
        let preferredOrder = preferredNames.compactMap { byName[$0] }
        guard preferredOrder.count == monitors.count else {
            return preferredOrder + monitors.filter { monitor in
                !preferredOrder.contains(where: { $0.id == monitor.id })
            }
        }
        return preferredOrder
    }

    private func targetFrame(for monitor: MonitorSurface) -> CGRect {
        var bounds = CGDisplayBounds(monitor.id)
        bounds = bounds.insetBy(dx: 12, dy: 18)
        bounds.origin.y += 6
        return bounds
    }

    private func visibleWindowCandidates(limit: Int) -> [WindowCandidate] {
        visibleWindowCandidates(limit: limit, filter: { _ in true })
    }

    private func windowsOutsideVisibleMonitors(allowedDisplayIDs: Set<CGDirectDisplayID>) -> [WindowCandidate] {
        visibleWindowCandidates(limit: Int.max) { candidate in
            guard let currentDisplayID = displayID(containing: candidate.currentBounds.center) else {
                return true
            }
            return !allowedDisplayIDs.contains(currentDisplayID)
        }
    }

    private func visibleWindowCandidates(limit: Int, filter: (WindowCandidate) -> Bool) -> [WindowCandidate] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var seenPIDs = Set<pid_t>()
        var candidates: [WindowCandidate] = []

        for window in rawList {
            guard let ownerName = window[kCGWindowOwnerName as String] as? String,
                  !excludedOwners.contains(ownerName),
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  !seenPIDs.contains(pid),
                  let boundsRaw = window[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsRaw as! CFDictionary),
                  bounds.width >= 420,
                  bounds.height >= 280,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0
            else {
                continue
            }

            let candidate = WindowCandidate(pid: pid, currentBounds: bounds)
            guard filter(candidate) else {
                continue
            }

            seenPIDs.insert(pid)
            candidates.append(candidate)

            if candidates.count >= limit {
                break
            }
        }

        return candidates
    }

    private func preferredWindow(for pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)

        if let focusedWindow = windowAttribute(kAXFocusedWindowAttribute as CFString, of: appElement) {
            return focusedWindow
        }

        if let mainWindow = windowAttribute(kAXMainWindowAttribute as CFString, of: appElement) {
            return mainWindow
        }

        guard let rawWindows = copyAttribute(kAXWindowsAttribute as CFString, of: appElement) as? [AXUIElement] else {
            return nil
        }

        return rawWindows.first(where: canMove)
    }

    private func move(window: AXUIElement, to frame: CGRect) {
        guard canMove(window) else {
            return
        }

        var origin = frame.origin
        if let originValue = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, originValue)
        }

        var size = frame.size
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }

        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    private func canMove(_ window: AXUIElement) -> Bool {
        var minimizedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
           let minimized = minimizedRef as? Bool,
           minimized {
            return false
        }
        return true
    }

    private func windowAttribute(_ attribute: CFString, of element: AXUIElement) -> AXUIElement? {
        guard let value = copyAttribute(attribute, of: element) else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func copyAttribute(_ attribute: CFString, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value
    }

    private func displayID(containing point: CGPoint) -> CGDirectDisplayID? {
        DisplayCatalog.allDisplays().first(where: { $0.bounds.contains(point) })?.id
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}
