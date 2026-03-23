import ApplicationServices
import AppKit
import Foundation
import simd

@MainActor
final class FocusRouter: NSObject {
    private let sceneState: SceneState
    private let headPoseEstimator: HeadPoseEstimator
    private var timer: Timer?
    private var currentCandidateID: CGDirectDisplayID?
    private var candidateSince = Date()
    private var focusedDisplayID: CGDirectDisplayID?

    init(sceneState: SceneState, headPoseEstimator: HeadPoseEstimator) {
        self.sceneState = sceneState
        self.headPoseEstimator = headPoseEstimator
        super.init()
    }

    func start() {
        timer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(handleTimer), userInfo: nil, repeats: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc
    private func handleTimer() {
        tick()
    }

    private func tick() {
        guard headPoseEstimator.isReady else {
            sceneState.activeMonitorID = nil
            currentCandidateID = nil
            return
        }

        let pose = headPoseEstimator.currentPose
        let hits = sceneState.monitors.compactMap { monitor in
            monitor.raycast(origin: .zero, direction: pose.forwardVector)
        }
        let closestHit = hits.min { lhs, rhs in
            lhs.distance < rhs.distance
        }

        sceneState.activeMonitorID = closestHit?.displayID

        guard let closestHit else {
            currentCandidateID = nil
            return
        }

        if currentCandidateID != closestHit.displayID {
            currentCandidateID = closestHit.displayID
            candidateSince = Date()
            return
        }

        guard Date().timeIntervalSince(candidateSince) >= 0.35 else {
            return
        }

        guard focusedDisplayID != closestHit.displayID else {
            return
        }

        routeFocus(to: closestHit)
        focusedDisplayID = closestHit.displayID
    }

    private func routeFocus(to hit: GazeHit) {
        guard AXIsProcessTrusted() else {
            return
        }

        CGWarpMouseCursorPosition(hit.screenPoint)

        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let copyResult = AXUIElementCopyElementAtPosition(systemWide, Float(hit.screenPoint.x), Float(hit.screenPoint.y), &elementRef)
        guard copyResult == .success,
              let element = elementRef
        else {
            return
        }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }

        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) != .success {
            _ = AXUIElementCopyAttributeValue(element, kAXTopLevelUIElementAttribute as CFString, &windowRef)
        }

        if let rawWindow = windowRef {
            let window = rawWindow as! AXUIElement
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }
}
