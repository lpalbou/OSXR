import CoreGraphics

struct WorkspaceSession {
    let xrDisplayID: CGDirectDisplayID
    let xrDisplayName: String
    let virtualMonitors: [MonitorSurface]
    let windowController: WorkspaceWindowController
    let captureCoordinator: ScreenCaptureCoordinator
}
