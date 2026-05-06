import AppKit
import CoreGraphics
import Foundation

private enum WorkspaceBootError: LocalizedError {
    case xrDisplayUnavailable
    case xrScreenUnavailable(String)
    case virtualDisplaysUnavailable
    case workspaceDisplaysUnavailable

    var errorDescription: String? {
        switch self {
        case .xrDisplayUnavailable:
            return "Connect XREAL One Pro to start the XR workspace."
        case .xrScreenUnavailable(let displayName):
            return "\(displayName) is connected, but macOS did not expose a usable screen for OSXR."
        case .virtualDisplaysUnavailable:
            return "OSXR could not make the virtual displays available."
        case .workspaceDisplaysUnavailable:
            return "OSXR created virtual displays, but the selected layout did not resolve to visible monitors."
        }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private enum PreferenceKey {
        static let layoutMode = "xr-os.layoutMode"
        static let screenSizePreset = "xr-os.screenSizePreset"
        static let screenDistancePreset = "xr-os.screenDistancePreset"
        static let anglePreset = "xr-os.anglePreset"
        static let curvePreset = "xr-os.curvePreset"
        static let screenCapturePermissionPrompted = "xr-os.permissionPrompted.screenCapture"
        static let accessibilityPermissionPrompted = "xr-os.permissionPrompted.accessibility"
    }

    private enum RuntimeTrigger {
        case launch
        case displayChanged
        case permissionChanged
        case userRequested
        case layoutChanged
        case recovery
    }

    private struct PermissionState: Equatable {
        let screenCaptureGranted: Bool
        let accessibilityGranted: Bool

        static var current: PermissionState {
            PermissionState(
                screenCaptureGranted: CGPreflightScreenCaptureAccess(),
                accessibilityGranted: AXIsProcessTrusted()
            )
        }

        var canStartWorkspace: Bool {
            screenCaptureGranted
        }
    }

    private enum PermissionKind {
        case screenCapture
        case accessibility

        var preferenceKey: String {
            switch self {
            case .screenCapture:
                return PreferenceKey.screenCapturePermissionPrompted
            case .accessibility:
                return PreferenceKey.accessibilityPermissionPrompted
            }
        }

        var messageText: String {
            switch self {
            case .screenCapture:
                return "Allow Screen Recording For OSXR"
            case .accessibility:
                return "Allow Accessibility For OSXR"
            }
        }

        var informativeText: String {
            switch self {
            case .screenCapture:
                return "Screen Recording is required to show the XR workspace. macOS may require relaunching OSXR after you grant it."
            case .accessibility:
                return "Accessibility is optional, but it lets OSXR place and rescue app windows onto the XR monitors."
            }
        }

        var grantButtonTitle: String {
            switch self {
            case .screenCapture:
                return "Grant Screen Recording"
            case .accessibility:
                return "Grant Accessibility"
            }
        }
    }

    private struct StatusMenuItems {
        let layoutItems: [WorkspaceLayoutMode: NSMenuItem]
        let screenSizeItems: [WorkspaceScreenSizePreset: NSMenuItem]
        let screenDistanceItems: [WorkspaceScreenDistancePreset: NSMenuItem]
        let angleItems: [WorkspaceAnglePreset: NSMenuItem]
        let curveItems: [WorkspaceCurvePreset: NSMenuItem]
        let yawLockItem: NSMenuItem
        let pitchLockItem: NSMenuItem
        let rollLockItem: NSMenuItem
        let permissionsItem: NSMenuItem
    }

    private let sceneState = SceneState()
    private let headPoseEstimator = HeadPoseEstimator()
    private let virtualDisplayManager = VirtualDisplayManager()
    private let imuClient = XREALIMUClient()
    private let windowPlacementCoordinator = WindowPlacementCoordinator()
    private let displayObserver = DisplayObserver()

    private var workspaceSession: WorkspaceSession?
    private var allVirtualMonitors: [MonitorSurface] = []
    private var hotkeyCenter: HotkeyCenter?
    private var overlayTimer: Timer?
    private var statusItem: NSStatusItem?
    private var statusMenuItems: StatusMenuItems?
    private var developmentFailsafe: DevelopmentFailsafe?
    private var imuStatus: IMUConnectionStatus = .disconnected("Waiting for XREAL One Pro IMU link...")
    private var startupStatusMessage = "Waiting for Screen Recording permission."
    private var permissionState = PermissionState.current
    private var permissionPromptInProgress = false
    private var hasPlacedInitialWindows = false
    private var xrDisplayName = "XR"
    private var transientOverlayMessage: String?
    private var transientOverlayExpiresAt = Date.distantPast
    private var transientOverlayStyle: WorkspaceWindowController.OverlayStyle = .standard
    private var runtimeTask: Task<Void, Never>?
    private var pendingRuntimeTrigger: RuntimeTrigger?
    private var pendingRuntimeForcePrompt = false
    private var pendingLayoutModeRequest: WorkspaceLayoutMode?
    private var workspaceTransitionCounter = 0
    private var suppressDisplayChangeHandling = false
    private var displayStabilizationDeadline = Date.distantPast
    private var displayChangeTask: Task<Void, Never>?
    private var transientOverlayTask: Task<Void, Never>?
    private var initialWindowPlacementTask: Task<Void, Never>?
    private var windowPlacementRefreshTask: Task<Void, Never>?
    private var cursorPlacementTask: Task<Void, Never>?

    private var workspaceWindowController: WorkspaceWindowController? {
        workspaceSession?.windowController
    }

    override init() {
        super.init()
        restorePreferences()
        bindIMUCallbacks()
        bindDisplayCallbacks()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        startDevelopmentFailsafeIfNeeded()
        buildStatusMenu()
        startHotkeys()
        startOverlayTimer()
        scheduleRuntimeEvaluation(trigger: .launch)
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayTimer?.invalidate()
        runtimeTask?.cancel()
        displayChangeTask?.cancel()
        transientOverlayTask?.cancel()
        initialWindowPlacementTask?.cancel()
        windowPlacementRefreshTask?.cancel()
        cursorPlacementTask?.cancel()
        developmentFailsafe?.cancel()
        hotkeyCenter?.stop()
        teardownWorkspaceImmediately()
    }

    private func startDevelopmentFailsafeIfNeeded() {
        guard developmentFailsafe == nil else {
            return
        }

        developmentFailsafe = DevelopmentFailsafe.configuredFromEnvironment()
        developmentFailsafe?.start()
    }

    private func bindIMUCallbacks() {
        imuClient.onStatus = { [weak self] status in
            Task { @MainActor in
                self?.imuStatus = status
            }
        }

        imuClient.onSample = { [weak self] sample in
            Task { @MainActor in
                self?.headPoseEstimator.process(sample: sample)
            }
        }
    }

    private func bindDisplayCallbacks() {
        displayObserver.onChange = { [weak self] in
            self?.handleDisplayConfigurationChange()
        }
    }

    private func handleDisplayConfigurationChange() {
        guard !suppressDisplayChangeHandling else {
            return
        }

        displayChangeTask?.cancel()
        let delay = displayEventDelay()
        displayChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else {
                return
            }
            self.displayChangeTask = nil
            self.scheduleRuntimeEvaluation(trigger: .displayChanged)
        }
    }

    private func startOrPromptWorkspace(forcePrompt: Bool = false) {
        scheduleRuntimeEvaluation(trigger: .userRequested, forcePrompt: forcePrompt)
    }

    private func scheduleRuntimeEvaluation(
        trigger: RuntimeTrigger,
        forcePrompt: Bool = false
    ) {
        if suppressDisplayChangeHandling {
            switch trigger {
            case .displayChanged, .recovery:
                return
            case .launch, .permissionChanged, .userRequested, .layoutChanged:
                break
            }
        }

        pendingRuntimeForcePrompt = pendingRuntimeForcePrompt || forcePrompt

        guard runtimeTask == nil else {
            pendingRuntimeTrigger = mergedRuntimeTrigger(current: pendingRuntimeTrigger, next: trigger)
            return
        }

        let resolvedTrigger = mergedRuntimeTrigger(current: pendingRuntimeTrigger, next: trigger)
        pendingRuntimeTrigger = nil
        let resolvedForcePrompt = pendingRuntimeForcePrompt
        pendingRuntimeForcePrompt = false

        runtimeTask = Task { @MainActor [self] in
            await evaluateRuntime(trigger: resolvedTrigger, forcePrompt: resolvedForcePrompt)
            runtimeTask = nil

            if let pendingRuntimeTrigger {
                self.pendingRuntimeTrigger = nil
                scheduleRuntimeEvaluation(trigger: pendingRuntimeTrigger)
            }
        }
    }

    private func mergedRuntimeTrigger(
        current: RuntimeTrigger?,
        next: RuntimeTrigger
    ) -> RuntimeTrigger {
        guard let current else {
            return next
        }

        if runtimeTriggerPriority(next) > runtimeTriggerPriority(current) {
            return next
        }
        return current
    }

    private func runtimeTriggerPriority(_ trigger: RuntimeTrigger) -> Int {
        switch trigger {
        case .layoutChanged:
            return 5
        case .userRequested:
            return 4
        case .permissionChanged:
            return 3
        case .launch:
            return 2
        case .displayChanged:
            return 1
        case .recovery:
            return 0
        }
    }

    private func evaluateRuntime(
        trigger: RuntimeTrigger,
        forcePrompt: Bool
    ) async {
        traceRuntime("evaluate trigger=\(describe(trigger: trigger)) pendingLayout=\(pendingLayoutModeRequest?.rawValue.description ?? "nil") session=\(workspaceSession != nil ? "yes" : "no")")
        permissionState = PermissionState.current

        guard permissionState.canStartWorkspace else {
            if workspaceSession != nil {
                await teardownWorkspace()
            }

            startupStatusMessage = missingScreenCaptureMessage(for: permissionState)
            presentMissingPermissionPrompts(permissionState: permissionState, forcePrompt: forcePrompt)
            sceneState.statusMessage = startupStatusMessage
            return
        }

        presentMissingPermissionPrompts(permissionState: permissionState, forcePrompt: forcePrompt)
        permissionState = PermissionState.current

        if trigger == .layoutChanged, let requestedLayoutMode = pendingLayoutModeRequest {
            if workspaceSession == nil {
                sceneState.layoutMode = requestedLayoutMode
                pendingLayoutModeRequest = nil
                persistPreferences()
                syncStatusMenuState()
            } else {
                do {
                    try await reconfigureWorkspaceLayout(to: requestedLayoutMode)
                    pendingLayoutModeRequest = nil
                    syncStatusMenuState()
                    return
                } catch {
                    pendingLayoutModeRequest = nil
                    syncStatusMenuState()
                    startupStatusMessage = "Layout change failed: \(error.localizedDescription)"
                    sceneState.statusMessage = startupStatusMessage
                    presentTransientOverlay(startupStatusMessage)
                    traceRuntime("layout change failed without teardown: \(error.localizedDescription)")
                    return
                }
            }
        }

        if trigger == .layoutChanged, workspaceSession != nil {
            do {
                try await reconfigureWorkspaceLayout(to: sceneState.layoutMode)
                return
            } catch {
                startupStatusMessage = "Layout change failed: \(error.localizedDescription)"
                sceneState.statusMessage = startupStatusMessage
                presentTransientOverlay(startupStatusMessage)
                traceRuntime("legacy layout path failed without teardown: \(error.localizedDescription)")
                return
            }
        }

        if workspaceSession != nil {
            let isHealthy: Bool
            switch trigger {
            case .displayChanged, .recovery:
                isHealthy = await waitUntil(timeout: 1.5, condition: { [self] in
                    workspaceSession.flatMap(workspaceSessionIsHealthy) ?? false
                })
            case .launch, .permissionChanged, .userRequested, .layoutChanged:
                isHealthy = workspaceSession.flatMap(workspaceSessionIsHealthy) ?? false
            }

            if isHealthy, let workspaceSession {
                if let xrDisplay = DisplayCatalog.display(id: workspaceSession.xrDisplayID) {
                    xrDisplayName = xrDisplay.name
                } else {
                    xrDisplayName = workspaceSession.xrDisplayName
                }
                return
            }

            traceRuntime("workspace unhealthy on trigger=\(describe(trigger: trigger)); tearing down")
            await teardownWorkspace()
        }

        guard let xrDisplay = DisplayCatalog.preferredXRDisplay() else {
            xrDisplayName = "XR"
            startupStatusMessage = disconnectedXRMessage
            sceneState.statusMessage = startupStatusMessage
            return
        }

        extendDisplayStabilization(by: 4.0)
        startupStatusMessage = "Preparing XR workspace on \(xrDisplay.name)..."
        sceneState.statusMessage = startupStatusMessage

        do {
            let workspaceSession = try await bootWorkspace(on: xrDisplay)
            installWorkspace(workspaceSession)
        } catch is CancellationError {
            return
        } catch {
            startupStatusMessage = "Startup failed: \(error.localizedDescription)"
            sceneState.statusMessage = startupStatusMessage
        }
    }

    private func workspaceSessionIsHealthy(_ session: WorkspaceSession) -> Bool {
        guard let xrDisplay = DisplayCatalog.display(id: session.xrDisplayID),
              xrDisplay.screen != nil,
              DisplayCatalog.isLikelyXRDisplay(xrDisplay)
        else {
            return false
        }

        let availableVirtualIDs = Set(DisplayCatalog.virtualDisplays().map(\.id))
        return Set(session.virtualMonitors.map(\.id)).isSubset(of: availableVirtualIDs)
    }

    private func bootWorkspace(on xrDisplay: DisplayDescriptor) async throws -> WorkspaceSession {
        let transitionID = nextWorkspaceTransitionID()
        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 4.0)
        displayChangeTask?.cancel()
        displayChangeTask = nil

        var windowController: WorkspaceWindowController?
        var captureCoordinator: ScreenCaptureCoordinator?

        do {
            trace(transitionID, "boot start on \(xrDisplay.name) [\(xrDisplay.id)] for layout \(sceneState.layoutMode.rawValue)")

            guard let stableXRDisplay = await waitForXRDisplay(id: xrDisplay.id, timeout: 2.0) else {
                throw WorkspaceBootError.xrDisplayUnavailable
            }

            let preferredMainDisplayID = DisplayCatalog
                .preferredDesktopCenterDisplay(excluding: [stableXRDisplay.id])?
                .id ?? CGMainDisplayID()

            let virtualMonitors = try await syncVirtualWorkspace(
                layoutMode: sceneState.layoutMode,
                preferredMainDisplayID: preferredMainDisplayID
            )
            trace(transitionID, "virtual displays ready: \(describe(monitors: virtualMonitors))")

            allVirtualMonitors = virtualMonitors
            applyCurrentLayout()

            guard !sceneState.monitors.isEmpty else {
                throw WorkspaceBootError.workspaceDisplaysUnavailable
            }

            guard let targetScreen = await waitForScreen(for: stableXRDisplay.id, timeout: 2.0) else {
                throw WorkspaceBootError.xrScreenUnavailable(stableXRDisplay.name)
            }

            let resolvedWindowController = try WorkspaceWindowController(
                screen: targetScreen,
                sceneState: sceneState,
                headPoseEstimator: headPoseEstimator
            )
            windowController = resolvedWindowController

            let resolvedCaptureCoordinator = try ScreenCaptureCoordinator(
                device: resolvedWindowController.renderer.device
            )
            captureCoordinator = resolvedCaptureCoordinator
            try await resolvedCaptureCoordinator.startCapturing(displayIDs: sceneState.monitors.map(\.id))
            resolvedWindowController.renderer.setCaptureCoordinator(resolvedCaptureCoordinator)
            trace(transitionID, "boot complete with captures on \(sceneState.monitors.map(\.name).joined(separator: ", "))")

            return WorkspaceSession(
                xrDisplayID: stableXRDisplay.id,
                xrDisplayName: stableXRDisplay.name,
                virtualMonitors: virtualMonitors,
                windowController: resolvedWindowController,
                captureCoordinator: resolvedCaptureCoordinator
            )
        } catch {
            await captureCoordinator?.stopAndWait()
            windowController?.renderer.setCaptureCoordinator(nil)
            windowController?.renderer.updateMonitors([])
            windowController?.window.close()
            clearWorkspaceModel()
            virtualDisplayManager.destroyAll()
            trace(transitionID, "boot failed: \(error.localizedDescription)")
            throw error
        }
    }

    private func reconfigureWorkspaceLayout(to targetLayoutMode: WorkspaceLayoutMode) async throws {
        let transitionID = nextWorkspaceTransitionID()
        guard let session = workspaceSession else {
            sceneState.layoutMode = targetLayoutMode
            persistPreferences()
            syncStatusMenuState()
            applyCurrentLayout()
            return
        }
        let previousLayoutMode = sceneState.layoutMode
        let previousXRDisplayName = DisplayCatalog.display(id: session.xrDisplayID)?.name ?? session.xrDisplayName

        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 4.0)
        displayChangeTask?.cancel()
        displayChangeTask = nil

        initialWindowPlacementTask?.cancel()
        initialWindowPlacementTask = nil
        windowPlacementRefreshTask?.cancel()
        windowPlacementRefreshTask = nil
        cursorPlacementTask?.cancel()
        cursorPlacementTask = nil
        hasPlacedInitialWindows = false

        startupStatusMessage = "Updating XR layout..."
        sceneState.statusMessage = startupStatusMessage
        trace(transitionID, "layout reconfigure start \(previousLayoutMode.rawValue) -> \(targetLayoutMode.rawValue)")

        session.windowController.renderer.setCaptureCoordinator(nil)
        await session.captureCoordinator.stopAndWait()
        trace(transitionID, "capture stopped")

        allVirtualMonitors = []
        sceneState.monitors = []
        sceneState.activeMonitorID = nil
        session.windowController.renderer.updateMonitors([])

        let preferredMainDisplayID = DisplayCatalog
            .preferredDesktopCenterDisplay(excluding: [session.xrDisplayID])?
            .id ?? CGMainDisplayID()

        do {
            let virtualMonitors = try await syncVirtualWorkspace(
                layoutMode: targetLayoutMode,
                preferredMainDisplayID: preferredMainDisplayID
            )
            trace(transitionID, "virtual displays reconciled: \(describe(monitors: virtualMonitors))")

            allVirtualMonitors = virtualMonitors
            sceneState.layoutMode = targetLayoutMode
            applyCurrentLayout()
            sceneState.activeMonitorID = nil
            try await session.captureCoordinator.startCapturing(displayIDs: sceneState.monitors.map(\.id))
            session.windowController.renderer.setCaptureCoordinator(session.captureCoordinator)
            trace(transitionID, "capture restarted on \(sceneState.monitors.map(\.name).joined(separator: ", "))")

            workspaceSession = WorkspaceSession(
                xrDisplayID: session.xrDisplayID,
                xrDisplayName: previousXRDisplayName,
                virtualMonitors: virtualMonitors,
                windowController: session.windowController,
                captureCoordinator: session.captureCoordinator
            )
            xrDisplayName = previousXRDisplayName
            persistPreferences()

            scheduleCursorPlacement(force: true, afterNanoseconds: 250_000_000)
            scheduleInitialWindowPlacement()
            trace(transitionID, "layout reconfigure complete")
        } catch {
            trace(transitionID, "layout reconfigure failed: \(error.localizedDescription)")
            try? await restoreWorkspaceAfterFailedLayoutChange(
                session: session,
                layoutMode: previousLayoutMode,
                preferredMainDisplayID: preferredMainDisplayID,
                transitionID: transitionID
            )
            throw error
        }
    }

    private func installWorkspace(_ session: WorkspaceSession) {
        workspaceSession = session
        xrDisplayName = session.xrDisplayName
        hasPlacedInitialWindows = false
        extendDisplayStabilization(by: 4.0)

        session.windowController.show()
        imuClient.start()
        beginCalibration()
        scheduleCursorPlacement(force: true, afterNanoseconds: 250_000_000)
        scheduleInitialWindowPlacement()

        if !permissionState.accessibilityGranted {
            presentTransientOverlay("Accessibility is disabled. Window placement stays manual.")
        }
    }

    private func teardownWorkspace() async {
        let transitionID = nextWorkspaceTransitionID()
        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 2.0)

        displayChangeTask?.cancel()
        displayChangeTask = nil
        transientOverlayTask?.cancel()
        transientOverlayTask = nil
        initialWindowPlacementTask?.cancel()
        initialWindowPlacementTask = nil
        windowPlacementRefreshTask?.cancel()
        windowPlacementRefreshTask = nil
        cursorPlacementTask?.cancel()
        cursorPlacementTask = nil

        let session = workspaceSession
        workspaceSession = nil

        trace(transitionID, "teardown start")
        clearWorkspaceModel()
        imuClient.stop()
        session?.windowController.renderer.setCaptureCoordinator(nil)
        session?.windowController.renderer.updateMonitors([])
        await session?.captureCoordinator.stopAndWait()
        session?.windowController.window.close()
        virtualDisplayManager.destroyAll()
        trace(transitionID, "teardown complete")
    }

    private func teardownWorkspaceImmediately() {
        let transitionID = nextWorkspaceTransitionID()
        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 2.0)

        displayChangeTask?.cancel()
        displayChangeTask = nil
        transientOverlayTask?.cancel()
        transientOverlayTask = nil
        initialWindowPlacementTask?.cancel()
        initialWindowPlacementTask = nil
        windowPlacementRefreshTask?.cancel()
        windowPlacementRefreshTask = nil
        cursorPlacementTask?.cancel()
        cursorPlacementTask = nil

        let session = workspaceSession
        workspaceSession = nil

        trace(transitionID, "immediate teardown start")
        clearWorkspaceModel()
        imuClient.stop()
        session?.windowController.renderer.setCaptureCoordinator(nil)
        session?.windowController.renderer.updateMonitors([])
        session?.captureCoordinator.stop()
        session?.windowController.window.close()
        virtualDisplayManager.destroyAll()
        trace(transitionID, "immediate teardown complete")
    }

    private func clearWorkspaceModel() {
        allVirtualMonitors = []
        sceneState.monitors = []
        sceneState.activeMonitorID = nil
        hasPlacedInitialWindows = false
    }

    private var disconnectedXRMessage: String {
        if permissionState.accessibilityGranted {
            return "Connect XREAL One Pro to start the XR workspace."
        }

        return "Connect XREAL One Pro to start the XR workspace. Accessibility is still disabled, so window placement will stay manual."
    }

    private func missingScreenCaptureMessage(for permissionState: PermissionState) -> String {
        if permissionState.accessibilityGranted {
            return "Screen Recording is required to start the XR workspace."
        }

        return "Screen Recording is required to start the XR workspace. Accessibility is also recommended for automatic window placement."
    }

    private func extendDisplayStabilization(by duration: TimeInterval) {
        let candidateDeadline = Date().addingTimeInterval(duration)
        if candidateDeadline > displayStabilizationDeadline {
            displayStabilizationDeadline = candidateDeadline
        }
    }

    private func displayEventDelay() -> UInt64 {
        let stabilizationDelay = max(displayStabilizationDeadline.timeIntervalSinceNow, 0)
        let totalDelay = stabilizationDelay + 0.75
        return UInt64(totalDelay * 1_000_000_000)
    }

    private func startOverlayTimer() {
        overlayTimer = Timer.scheduledTimer(
            timeInterval: 0.1,
            target: self,
            selector: #selector(handleOverlayTimer),
            userInfo: nil,
            repeats: true
        )
    }

    @objc
    private func handleOverlayTimer() {
        syncPermissionState()
        refreshOverlay()
    }

    private func syncPermissionState() {
        let currentPermissionState = PermissionState.current
        guard currentPermissionState != permissionState else {
            return
        }

        permissionState = currentPermissionState
        syncStatusMenuState()
        scheduleRuntimeEvaluation(trigger: .permissionChanged)
    }

    private func refreshOverlay() {
        let overlayText: String?
        let overlayStyle: WorkspaceWindowController.OverlayStyle

        if workspaceWindowController == nil {
            overlayText = startupStatusMessage
            overlayStyle = .standard
        } else if !imuStatus.isConnected {
            overlayText = imuStatus.message
            overlayStyle = .standard
        } else if let calibrationText = headPoseEstimator.overlayStatus {
            overlayText = calibrationText
            overlayStyle = .calibration
        } else if let transientOverlayMessage,
                  Date() < transientOverlayExpiresAt
        {
            overlayText = transientOverlayMessage
            overlayStyle = transientOverlayStyle
        } else {
            overlayText = nil
            overlayStyle = .standard
        }

        sceneState.statusMessage = overlayText ?? defaultStatusMessage
        workspaceWindowController?.setOverlayText(overlayText, style: overlayStyle)
        statusItem?.button?.contentTintColor = nil
        statusItem?.button?.toolTip = sceneState.statusMessage
    }

    private var defaultStatusMessage: String {
        guard workspaceWindowController != nil else {
            return startupStatusMessage
        }

        if permissionState.accessibilityGranted {
            return "XR workspace ready on \(xrDisplayName)"
        }

        return "XR workspace ready on \(xrDisplayName). Accessibility is disabled, so window placement is manual."
    }

    private func buildStatusMenu() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "rectangle.3.group.fill", accessibilityDescription: "OSXR")
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.title = "XR"
            button.toolTip = "OSXR"
        }

        let menu = NSMenu()
        statusItem.menu = menu
        statusMenuItems = buildStatusMenuItems(in: menu)
        syncStatusMenuState()
        self.statusItem = statusItem
    }

    private func buildStatusMenuItems(in menu: NSMenu) -> StatusMenuItems {
        let layoutMenuItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        let layoutSubmenu = NSMenu(title: "Layout")
        var layoutItems: [WorkspaceLayoutMode: NSMenuItem] = [:]
        WorkspaceLayoutMode.allCases.forEach { mode in
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(selectLayoutAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            layoutItems[mode] = item
            layoutSubmenu.addItem(item)
        }
        layoutMenuItem.submenu = layoutSubmenu
        menu.addItem(layoutMenuItem)

        let sizeMenuItem = NSMenuItem(title: "Screen Size", action: nil, keyEquivalent: "")
        let sizeSubmenu = NSMenu(title: "Screen Size")
        var screenSizeItems: [WorkspaceScreenSizePreset: NSMenuItem] = [:]
        WorkspaceScreenSizePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectScreenSizeAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            screenSizeItems[preset] = item
            sizeSubmenu.addItem(item)
        }
        sizeMenuItem.submenu = sizeSubmenu
        menu.addItem(sizeMenuItem)

        let distanceMenuItem = NSMenuItem(title: "Screen Distance", action: nil, keyEquivalent: "")
        let distanceSubmenu = NSMenu(title: "Screen Distance")
        var screenDistanceItems: [WorkspaceScreenDistancePreset: NSMenuItem] = [:]
        WorkspaceScreenDistancePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectScreenDistanceAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            screenDistanceItems[preset] = item
            distanceSubmenu.addItem(item)
        }
        distanceMenuItem.submenu = distanceSubmenu
        menu.addItem(distanceMenuItem)

        let angleMenuItem = NSMenuItem(title: "Angle", action: nil, keyEquivalent: "")
        let angleSubmenu = NSMenu(title: "Angle")
        var angleItems: [WorkspaceAnglePreset: NSMenuItem] = [:]
        WorkspaceAnglePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectAngleAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            angleItems[preset] = item
            angleSubmenu.addItem(item)
        }
        angleMenuItem.submenu = angleSubmenu
        menu.addItem(angleMenuItem)

        let curveMenuItem = NSMenuItem(title: "Curve", action: nil, keyEquivalent: "")
        let curveSubmenu = NSMenu(title: "Curve")
        var curveItems: [WorkspaceCurvePreset: NSMenuItem] = [:]
        WorkspaceCurvePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectCurveAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            curveItems[preset] = item
            curveSubmenu.addItem(item)
        }
        curveMenuItem.submenu = curveSubmenu
        menu.addItem(curveMenuItem)

        let axisMenuItem = NSMenuItem(title: "Axis", action: nil, keyEquivalent: "")
        let axisSubmenu = NSMenu(title: "Axis")
        let yawItem = NSMenuItem(title: "Lock Yaw", action: #selector(toggleYawLockAction(_:)), keyEquivalent: "")
        yawItem.target = self
        axisSubmenu.addItem(yawItem)

        let pitchItem = NSMenuItem(title: "Lock Pitch", action: #selector(togglePitchLockAction(_:)), keyEquivalent: "")
        pitchItem.target = self
        axisSubmenu.addItem(pitchItem)

        let rollItem = NSMenuItem(title: "Lock Roll", action: #selector(toggleRollLockAction(_:)), keyEquivalent: "")
        rollItem.target = self
        axisSubmenu.addItem(rollItem)

        axisMenuItem.submenu = axisSubmenu
        menu.addItem(axisMenuItem)

        let permissionsItem = NSMenuItem(title: "Grant Permissions", action: #selector(grantPermissionsAction), keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)

        let centerItem = NSMenuItem(title: "Center", action: #selector(recenterAction), keyEquivalent: "")
        centerItem.target = self
        menu.addItem(centerItem)

        let calibrateItem = NSMenuItem(title: "Calibrate", action: #selector(recalibrateAction), keyEquivalent: "")
        calibrateItem.target = self
        menu.addItem(calibrateItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitAction), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        return StatusMenuItems(
            layoutItems: layoutItems,
            screenSizeItems: screenSizeItems,
            screenDistanceItems: screenDistanceItems,
            angleItems: angleItems,
            curveItems: curveItems,
            yawLockItem: yawItem,
            pitchLockItem: pitchItem,
            rollLockItem: rollItem,
            permissionsItem: permissionsItem
        )
    }

    private func syncStatusMenuState() {
        guard let statusMenuItems else {
            return
        }

        statusMenuItems.layoutItems.forEach { mode, item in
            item.state = sceneState.layoutMode == mode ? .on : .off
        }
        statusMenuItems.screenSizeItems.forEach { preset, item in
            item.state = sceneState.screenSizePreset == preset ? .on : .off
        }
        statusMenuItems.screenDistanceItems.forEach { preset, item in
            item.state = sceneState.screenDistancePreset == preset ? .on : .off
        }
        statusMenuItems.angleItems.forEach { preset, item in
            item.state = sceneState.anglePreset == preset ? .on : .off
        }
        statusMenuItems.curveItems.forEach { preset, item in
            item.state = sceneState.curvePreset == preset ? .on : .off
        }

        statusMenuItems.yawLockItem.state = headPoseEstimator.isYawLocked ? .on : .off
        statusMenuItems.pitchLockItem.state = headPoseEstimator.isPitchLocked ? .on : .off
        statusMenuItems.rollLockItem.state = headPoseEstimator.isRollLocked ? .on : .off

        let missingPermissions = missingPermissionKinds(for: permissionState)
        statusMenuItems.permissionsItem.isHidden = missingPermissions.isEmpty
        statusMenuItems.permissionsItem.title = missingPermissions == [.accessibility]
            ? "Grant Accessibility"
            : "Grant Permissions"
    }

    private func beginCalibration() {
        headPoseEstimator.startCalibration(duration: 5)
    }

    private func recenterWorkspace() {
        headPoseEstimator.recenter()
    }

    @objc
    private func recalibrateAction() {
        guard workspaceWindowController != nil else {
            startOrPromptWorkspace(forcePrompt: true)
            return
        }
        beginCalibration()
    }

    @objc
    private func recenterAction() {
        guard workspaceWindowController != nil else {
            startOrPromptWorkspace(forcePrompt: true)
            return
        }
        recenterWorkspace()
    }

    @objc
    private func selectLayoutAction(_ sender: NSMenuItem) {
        guard let mode = WorkspaceLayoutMode(rawValue: sender.tag),
              sceneState.layoutMode != mode
        else {
            return
        }

        if workspaceWindowController != nil {
            pendingLayoutModeRequest = mode
            DispatchQueue.main.async { [weak self] in
                self?.scheduleRuntimeEvaluation(trigger: .layoutChanged)
            }
        } else {
            sceneState.layoutMode = mode
            pendingLayoutModeRequest = nil
            persistPreferences()
            syncStatusMenuState()
            applyCurrentLayout()
        }
    }

    @objc
    private func selectScreenSizeAction(_ sender: NSMenuItem) {
        guard let preset = WorkspaceScreenSizePreset(rawValue: sender.tag),
              sceneState.screenSizePreset != preset
        else {
            return
        }

        sceneState.screenSizePreset = preset
        persistPreferences()
        applyCurrentLayout()
        syncStatusMenuState()
        scheduleCursorPlacement(force: false)
        scheduleWindowPlacementRefresh()
    }

    @objc
    private func selectScreenDistanceAction(_ sender: NSMenuItem) {
        guard let preset = WorkspaceScreenDistancePreset(rawValue: sender.tag),
              sceneState.screenDistancePreset != preset
        else {
            return
        }

        sceneState.screenDistancePreset = preset
        persistPreferences()
        applyCurrentLayout()
        syncStatusMenuState()
        scheduleCursorPlacement(force: false)
        scheduleWindowPlacementRefresh()
    }

    @objc
    private func selectAngleAction(_ sender: NSMenuItem) {
        guard let preset = WorkspaceAnglePreset(rawValue: sender.tag),
              sceneState.anglePreset != preset
        else {
            return
        }

        sceneState.anglePreset = preset
        persistPreferences()
        applyCurrentLayout()
        syncStatusMenuState()
        scheduleCursorPlacement(force: false)
        scheduleWindowPlacementRefresh()
    }

    @objc
    private func selectCurveAction(_ sender: NSMenuItem) {
        guard let preset = WorkspaceCurvePreset(rawValue: sender.tag),
              sceneState.curvePreset != preset
        else {
            return
        }

        sceneState.curvePreset = preset
        persistPreferences()
        applyCurrentLayout()
        syncStatusMenuState()
        scheduleWindowPlacementRefresh()
    }

    @objc
    private func toggleYawLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setYawLocked(!headPoseEstimator.isYawLocked)
        syncStatusMenuState()
    }

    @objc
    private func togglePitchLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setPitchLocked(!headPoseEstimator.isPitchLocked)
        syncStatusMenuState()
    }

    @objc
    private func toggleRollLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setRollLocked(!headPoseEstimator.isRollLocked)
        syncStatusMenuState()
    }

    @objc
    private func quitAction() {
        NSApplication.shared.terminate(nil)
    }

    @objc
    private func grantPermissionsAction() {
        permissionState = PermissionState.current
        guard !missingPermissionKinds(for: permissionState).isEmpty else {
            startupStatusMessage = "OSXR permissions are already granted."
            sceneState.statusMessage = startupStatusMessage
            syncStatusMenuState()
            return
        }

        presentMissingPermissionPrompts(permissionState: permissionState, forcePrompt: true)
        scheduleRuntimeEvaluation(trigger: .permissionChanged)
    }

    private func presentMissingPermissionPrompts(
        permissionState: PermissionState,
        forcePrompt: Bool
    ) {
        guard !permissionPromptInProgress else {
            return
        }

        let permissionsToPrompt = missingPermissionKinds(for: permissionState).filter { permission in
            forcePrompt || !hasPromptedForPermission(permission)
        }
        guard !permissionsToPrompt.isEmpty else {
            return
        }

        permissionPromptInProgress = true
        defer {
            permissionPromptInProgress = false
        }

        NSApplication.shared.activate(ignoringOtherApps: true)

        var didRequestPermission = false
        permissionLoop: for permission in permissionsToPrompt {
            guard !permissionIsGranted(permission) else {
                markPermissionPrompted(permission)
                continue
            }

            markPermissionPrompted(permission)
            switch presentPermissionAlert(for: permission) {
            case .alertFirstButtonReturn:
                didRequestPermission = true
                _ = requestPermission(permission)
                self.permissionState = PermissionState.current
            case .alertThirdButtonReturn:
                quitAction()
                break permissionLoop
            default:
                startupStatusMessage = skippedPermissionMessage(for: permission)
                break permissionLoop
            }
        }

        self.permissionState = PermissionState.current
        syncStatusMenuState()
        if didRequestPermission {
            scheduleRuntimeEvaluation(trigger: .permissionChanged)
        }
    }

    private func missingPermissionKinds(for permissionState: PermissionState) -> [PermissionKind] {
        var missingPermissions: [PermissionKind] = []
        if !permissionState.screenCaptureGranted {
            missingPermissions.append(.screenCapture)
        }
        if !permissionState.accessibilityGranted {
            missingPermissions.append(.accessibility)
        }
        return missingPermissions
    }

    private func hasPromptedForPermission(_ permission: PermissionKind) -> Bool {
        UserDefaults.standard.bool(forKey: permission.preferenceKey)
    }

    private func markPermissionPrompted(_ permission: PermissionKind) {
        UserDefaults.standard.set(true, forKey: permission.preferenceKey)
    }

    private func permissionIsGranted(_ permission: PermissionKind) -> Bool {
        switch permission {
        case .screenCapture:
            return CGPreflightScreenCaptureAccess()
        case .accessibility:
            return AXIsProcessTrusted()
        }
    }

    private func presentPermissionAlert(for permission: PermissionKind) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = permission.messageText
        alert.informativeText = permission.informativeText
        alert.addButton(withTitle: permission.grantButtonTitle)
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Quit")
        return alert.runModal()
    }

    @discardableResult
    private func requestPermission(_ permission: PermissionKind) -> Bool {
        if permissionIsGranted(permission) {
            return true
        }

        switch permission {
        case .screenCapture:
            return CGRequestScreenCaptureAccess()
        case .accessibility:
            let promptKey = "AXTrustedCheckOptionPrompt"
            return AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        }
    }

    private func skippedPermissionMessage(for permission: PermissionKind) -> String {
        switch permission {
        case .screenCapture:
            return "Grant Screen Recording from the XR menu when you're ready to start OSXR."
        case .accessibility:
            return "Grant Accessibility from the XR menu when you want automatic window placement."
        }
    }

    private func startHotkeys() {
        guard hotkeyCenter == nil else {
            return
        }

        let hotkeyCenter = HotkeyCenter(
            quit: { [weak self] in self?.quitAction() },
            recalibrate: { [weak self] in self?.handleRecalibrateShortcut() },
            recenter: { [weak self] in self?.handleRecenterShortcut() }
        )
        hotkeyCenter.start()
        self.hotkeyCenter = hotkeyCenter
    }

    private func scheduleInitialWindowPlacement() {
        guard !hasPlacedInitialWindows else {
            return
        }

        hasPlacedInitialWindows = true
        initialWindowPlacementTask?.cancel()
        initialWindowPlacementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self, self.workspaceWindowController != nil else {
                return
            }
            self.windowPlacementCoordinator.placeVisibleWindows(on: self.sceneState.monitors)
            self.windowPlacementCoordinator.rescueWindowsToVisibleMonitors(self.sceneState.monitors)
            self.initialWindowPlacementTask = nil
        }
    }

    private func handleRecalibrateShortcut() {
        guard workspaceWindowController != nil else {
            startOrPromptWorkspace(forcePrompt: true)
            return
        }
        beginCalibration()
    }

    private func handleRecenterShortcut() {
        guard workspaceWindowController != nil else {
            startOrPromptWorkspace(forcePrompt: true)
            return
        }
        recenterWorkspace()
    }

    private func restorePreferences() {
        let defaults = UserDefaults.standard
        if let savedLayout = WorkspaceLayoutMode(rawValue: defaults.integer(forKey: PreferenceKey.layoutMode)) {
            sceneState.layoutMode = savedLayout
        }
        if let savedSize = WorkspaceScreenSizePreset(rawValue: defaults.integer(forKey: PreferenceKey.screenSizePreset)) {
            sceneState.screenSizePreset = savedSize
        }
        if let savedDistance = WorkspaceScreenDistancePreset(rawValue: defaults.integer(forKey: PreferenceKey.screenDistancePreset)) {
            sceneState.screenDistancePreset = savedDistance
        }
        if let savedAngle = WorkspaceAnglePreset(rawValue: defaults.integer(forKey: PreferenceKey.anglePreset)) {
            sceneState.anglePreset = savedAngle
        }
        if let savedCurve = WorkspaceCurvePreset(rawValue: defaults.integer(forKey: PreferenceKey.curvePreset)) {
            sceneState.curvePreset = savedCurve
        }
    }

    private func persistPreferences() {
        let defaults = UserDefaults.standard
        defaults.set(sceneState.layoutMode.rawValue, forKey: PreferenceKey.layoutMode)
        defaults.set(sceneState.screenSizePreset.rawValue, forKey: PreferenceKey.screenSizePreset)
        defaults.set(sceneState.screenDistancePreset.rawValue, forKey: PreferenceKey.screenDistancePreset)
        defaults.set(sceneState.anglePreset.rawValue, forKey: PreferenceKey.anglePreset)
        defaults.set(sceneState.curvePreset.rawValue, forKey: PreferenceKey.curvePreset)
    }

    private func presentTransientOverlay(
        _ message: String,
        style: WorkspaceWindowController.OverlayStyle = .standard
    ) {
        transientOverlayTask?.cancel()

        transientOverlayMessage = message
        transientOverlayExpiresAt = Date().addingTimeInterval(2)
        transientOverlayStyle = style

        transientOverlayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else {
                return
            }
            if self.transientOverlayMessage == message {
                self.transientOverlayMessage = nil
                self.transientOverlayExpiresAt = .distantPast
                self.transientOverlayStyle = .standard
            }
            self.transientOverlayTask = nil
        }
    }

    private func waitForXRDisplay(
        id displayID: CGDirectDisplayID,
        timeout: TimeInterval
    ) async -> DisplayDescriptor? {
        _ = await waitUntil(timeout: timeout, condition: {
            guard let display = DisplayCatalog.display(id: displayID) else {
                return false
            }
            return display.screen != nil && DisplayCatalog.isLikelyXRDisplay(display)
        })
        return DisplayCatalog.display(id: displayID)
    }

    private func waitForScreen(
        for displayID: CGDirectDisplayID,
        timeout: TimeInterval
    ) async -> NSScreen? {
        _ = await waitUntil(timeout: timeout, condition: {
            DisplayCatalog.display(id: displayID)?.screen != nil
        })
        return DisplayCatalog.display(id: displayID)?.screen
    }

    private func waitUntil(
        timeout: TimeInterval,
        pollIntervalNanoseconds: UInt64 = 100_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        if condition() {
            return true
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled {
                return false
            }

            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)

            if condition() {
                return true
            }
        }

        return condition()
    }

    private func currentVirtualDisplayIDs() -> Set<CGDirectDisplayID> {
        Set(DisplayCatalog.virtualDisplays().map(\.id))
    }

    private func syncVirtualWorkspace(
        layoutMode: WorkspaceLayoutMode,
        preferredMainDisplayID: CGDirectDisplayID
    ) async throws -> [MonitorSurface] {
        let virtualMonitors = try virtualDisplayManager.syncWorkspace(
            layoutMode: layoutMode,
            preferredMainDisplayID: preferredMainDisplayID
        )
        let expectedVirtualIDs = Set(virtualMonitors.map(\.id))
        guard await waitUntil(timeout: 4.0, condition: {
            self.currentVirtualDisplayIDs() == expectedVirtualIDs
        }) else {
            throw WorkspaceBootError.virtualDisplaysUnavailable
        }
        return virtualMonitors
    }

    private func restoreWorkspaceAfterFailedLayoutChange(
        session: WorkspaceSession,
        layoutMode: WorkspaceLayoutMode,
        preferredMainDisplayID: CGDirectDisplayID,
        transitionID: Int
    ) async throws {
        trace(transitionID, "attempting rollback to layout \(layoutMode.rawValue)")
        let restoredMonitors = try await syncVirtualWorkspace(
            layoutMode: layoutMode,
            preferredMainDisplayID: preferredMainDisplayID
        )
        allVirtualMonitors = restoredMonitors
        sceneState.layoutMode = layoutMode
        sceneState.activeMonitorID = nil
        applyCurrentLayout()
        try await session.captureCoordinator.startCapturing(displayIDs: sceneState.monitors.map(\.id))
        session.windowController.renderer.setCaptureCoordinator(session.captureCoordinator)
        workspaceSession = WorkspaceSession(
            xrDisplayID: session.xrDisplayID,
            xrDisplayName: session.xrDisplayName,
            virtualMonitors: restoredMonitors,
            windowController: session.windowController,
            captureCoordinator: session.captureCoordinator
        )
        xrDisplayName = session.xrDisplayName
        scheduleCursorPlacement(force: true, afterNanoseconds: 250_000_000)
        scheduleInitialWindowPlacement()
        trace(transitionID, "rollback complete: \(describe(monitors: restoredMonitors))")
    }

    private func applyCurrentLayout() {
        sceneState.monitors = visibleMonitors(for: sceneState.layoutMode)
        sceneState.resetLayout()
        workspaceWindowController?.renderer.updateMonitors(sceneState.monitors)
    }

    private func visibleMonitors(for mode: WorkspaceLayoutMode) -> [MonitorSurface] {
        let virtualByName = Dictionary(uniqueKeysWithValues: allVirtualMonitors.map { ($0.name, $0) })
        return VirtualDisplayManager
            .desiredDisplayNames(for: mode)
            .compactMap { virtualByName[$0] }
    }

    private func scheduleWindowPlacementRefresh(afterNanoseconds delay: UInt64 = 350_000_000) {
        guard workspaceWindowController != nil else {
            return
        }

        windowPlacementRefreshTask?.cancel()
        windowPlacementRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.workspaceWindowController != nil else {
                return
            }
            self.windowPlacementCoordinator.placeVisibleWindows(on: self.sceneState.monitors)
            self.windowPlacementRefreshTask = nil
        }
    }

    private func scheduleCursorPlacement(
        force: Bool,
        afterNanoseconds delay: UInt64 = 120_000_000
    ) {
        guard !sceneState.monitors.isEmpty else {
            return
        }

        cursorPlacementTask?.cancel()
        cursorPlacementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self else {
                return
            }
            self.placeCursorInsideVisibleWorkspaceIfNeeded(force: force)
            self.cursorPlacementTask = nil
        }
    }

    private func placeCursorInsideVisibleWorkspaceIfNeeded(force: Bool) {
        guard let event = CGEvent(source: nil) else {
            return
        }

        let cursorLocation = event.location
        let visibleBounds = sceneState.monitors.map { CGDisplayBounds($0.id) }
        let cursorAlreadyVisible = visibleBounds.contains { bounds in
            bounds.contains(cursorLocation)
        }

        guard force || !cursorAlreadyVisible else {
            return
        }

        guard let targetMonitor = preferredCursorMonitor() else {
            return
        }

        let bounds = CGDisplayBounds(targetMonitor.id)
        let targetLocation = CGPoint(x: bounds.midX, y: bounds.midY)
        CGWarpMouseCursorPosition(targetLocation)
    }

    private func preferredCursorMonitor() -> MonitorSurface? {
        switch sceneState.layoutMode {
        case .twoScreens:
            return sceneState.monitors.min { lhs, rhs in
                abs(lhs.lateralOffsetMeters) < abs(rhs.lateralOffsetMeters)
            }
        case .threeScreens, .fourScreens, .fiveScreens:
            return sceneState.monitors.first(where: { $0.name == "XR Center" }) ?? sceneState.monitors.first
        }
    }

    private func nextWorkspaceTransitionID() -> Int {
        workspaceTransitionCounter += 1
        return workspaceTransitionCounter
    }

    private func describe(monitors: [MonitorSurface]) -> String {
        monitors.map { "\($0.name)=\($0.id)" }.joined(separator: ", ")
    }

    private func trace(_ transitionID: Int, _ message: String) {
        print("[OSXR][Transition \(transitionID)] \(message)")
    }

    private func traceRuntime(_ message: String) {
        print("[OSXR][Runtime] \(message)")
    }

    private func describe(trigger: RuntimeTrigger) -> String {
        switch trigger {
        case .launch:
            return "launch"
        case .displayChanged:
            return "displayChanged"
        case .permissionChanged:
            return "permissionChanged"
        case .userRequested:
            return "userRequested"
        case .layoutChanged:
            return "layoutChanged"
        case .recovery:
            return "recovery"
        }
    }
}
