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
    private var statusMenu: NSMenu?
    private var imuStatus: IMUConnectionStatus = .disconnected("Waiting for XREAL One Pro IMU link...")
    private var startupStatusMessage = "Waiting for Screen Recording permission."
    private var permissionState = PermissionState.current
    private var hasPromptedForScreenCaptureThisLaunch = false
    private var hasPromptedForAccessibilityThisLaunch = false
    private var hasShownPermissionDialog = false
    private var hasPlacedInitialWindows = false
    private var xrDisplayName = "XR"
    private var transientOverlayMessage: String?
    private var transientOverlayExpiresAt = Date.distantPast
    private var transientOverlayStyle: WorkspaceWindowController.OverlayStyle = .standard
    private var runtimeTask: Task<Void, Never>?
    private var pendingRuntimeEvaluation = false
    private var pendingRuntimeForcePrompt = false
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
        hotkeyCenter?.stop()
        teardownWorkspaceImmediately()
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
        pendingRuntimeForcePrompt = pendingRuntimeForcePrompt || forcePrompt

        guard runtimeTask == nil else {
            pendingRuntimeEvaluation = true
            return
        }

        let resolvedForcePrompt = pendingRuntimeForcePrompt
        pendingRuntimeForcePrompt = false

        runtimeTask = Task { @MainActor [self] in
            await evaluateRuntime(trigger: trigger, forcePrompt: resolvedForcePrompt)
            runtimeTask = nil

            if pendingRuntimeEvaluation {
                pendingRuntimeEvaluation = false
                scheduleRuntimeEvaluation(trigger: .recovery)
            }
        }
    }

    private func evaluateRuntime(
        trigger: RuntimeTrigger,
        forcePrompt: Bool
    ) async {
        permissionState = PermissionState.current

        guard permissionState.canStartWorkspace else {
            if workspaceSession != nil {
                await teardownWorkspace()
            }

            startupStatusMessage = missingScreenCaptureMessage(for: permissionState)
            if forcePrompt || !hasShownPermissionDialog {
                hasShownPermissionDialog = true
                presentPermissionAlert(permissionState: permissionState)
            }
            sceneState.statusMessage = startupStatusMessage
            return
        }

        if trigger == .layoutChanged, workspaceSession != nil {
            do {
                try await reconfigureWorkspaceLayout()
                return
            } catch {
                await teardownWorkspace()

                guard let xrDisplay = DisplayCatalog.preferredXRDisplay() else {
                    startupStatusMessage = "Layout change failed: \(error.localizedDescription)"
                    sceneState.statusMessage = startupStatusMessage
                    return
                }

                startupStatusMessage = "Layout change failed in place. Rebuilding workspace..."
                sceneState.statusMessage = startupStatusMessage

                do {
                    let rebuiltSession = try await bootWorkspace(on: xrDisplay)
                    installWorkspace(rebuiltSession)
                    return
                } catch {
                    startupStatusMessage = "Layout change failed: \(error.localizedDescription)"
                    sceneState.statusMessage = startupStatusMessage
                    return
                }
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
        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 4.0)

        var windowController: WorkspaceWindowController?
        var captureCoordinator: ScreenCaptureCoordinator?

        do {
            await clearResidualVirtualDisplaysBeforeBoot()

            guard let stableXRDisplay = await waitForXRDisplay(id: xrDisplay.id, timeout: 2.0) else {
                throw WorkspaceBootError.xrDisplayUnavailable
            }

            let preferredMainDisplayID = DisplayCatalog
                .preferredDesktopCenterDisplay(excluding: [stableXRDisplay.id])?
                .id ?? CGMainDisplayID()

            let virtualMonitors = try virtualDisplayManager.createDefaultWorkspace(
                layoutMode: sceneState.layoutMode,
                preferredMainDisplayID: preferredMainDisplayID
            )
            let virtualIDs = Set(virtualMonitors.map(\.id))
            guard await waitUntil(timeout: 4.0, condition: {
                self.currentVirtualDisplayIDs().isSuperset(of: virtualIDs)
            }) else {
                throw WorkspaceBootError.virtualDisplaysUnavailable
            }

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
            throw error
        }
    }

    private func reconfigureWorkspaceLayout() async throws {
        guard let session = workspaceSession else {
            applyCurrentLayout()
            return
        }

        guard let xrDisplay = DisplayCatalog.display(id: session.xrDisplayID),
              xrDisplay.screen != nil
        else {
            throw WorkspaceBootError.xrDisplayUnavailable
        }

        suppressDisplayChangeHandling = true
        defer { suppressDisplayChangeHandling = false }
        extendDisplayStabilization(by: 4.0)

        initialWindowPlacementTask?.cancel()
        initialWindowPlacementTask = nil
        windowPlacementRefreshTask?.cancel()
        windowPlacementRefreshTask = nil
        cursorPlacementTask?.cancel()
        cursorPlacementTask = nil
        hasPlacedInitialWindows = false

        startupStatusMessage = "Updating XR layout..."
        sceneState.statusMessage = startupStatusMessage

        session.windowController.renderer.setCaptureCoordinator(nil)
        await session.captureCoordinator.stopAndWait()

        virtualDisplayManager.destroyAll()
        _ = await waitUntil(timeout: 2.5, condition: {
            DisplayCatalog.virtualDisplays().isEmpty
        })

        let preferredMainDisplayID = DisplayCatalog
            .preferredDesktopCenterDisplay(excluding: [session.xrDisplayID])?
            .id ?? CGMainDisplayID()

        let virtualMonitors = try virtualDisplayManager.createDefaultWorkspace(
            layoutMode: sceneState.layoutMode,
            preferredMainDisplayID: preferredMainDisplayID
        )
        let virtualIDs = Set(virtualMonitors.map(\.id))
        guard await waitUntil(timeout: 4.0, condition: {
            self.currentVirtualDisplayIDs().isSuperset(of: virtualIDs)
        }) else {
            throw WorkspaceBootError.virtualDisplaysUnavailable
        }

        allVirtualMonitors = virtualMonitors
        applyCurrentLayout()
        sceneState.activeMonitorID = nil
        try await session.captureCoordinator.startCapturing(displayIDs: sceneState.monitors.map(\.id))
        session.windowController.renderer.setCaptureCoordinator(session.captureCoordinator)

        workspaceSession = WorkspaceSession(
            xrDisplayID: session.xrDisplayID,
            xrDisplayName: xrDisplay.name,
            virtualMonitors: virtualMonitors,
            windowController: session.windowController,
            captureCoordinator: session.captureCoordinator
        )
        xrDisplayName = xrDisplay.name

        scheduleCursorPlacement(force: true, afterNanoseconds: 250_000_000)
        scheduleInitialWindowPlacement()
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

        clearWorkspaceModel()
        imuClient.stop()
        session?.windowController.renderer.setCaptureCoordinator(nil)
        session?.windowController.renderer.updateMonitors([])
        await session?.captureCoordinator.stopAndWait()
        session?.windowController.window.close()
        virtualDisplayManager.destroyAll()
    }

    private func teardownWorkspaceImmediately() {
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

        clearWorkspaceModel()
        imuClient.stop()
        session?.windowController.renderer.setCaptureCoordinator(nil)
        session?.windowController.renderer.updateMonitors([])
        session?.captureCoordinator.stop()
        session?.windowController.window.close()
        virtualDisplayManager.destroyAll()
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
        populateStatusMenu(menu)
        statusItem.menu = menu
        statusMenu = menu
        self.statusItem = statusItem
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let layoutMenuItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        let layoutSubmenu = NSMenu(title: "Layout")
        WorkspaceLayoutMode.allCases.forEach { mode in
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(selectLayoutAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.state = sceneState.layoutMode == mode ? .on : .off
            layoutSubmenu.addItem(item)
        }
        layoutMenuItem.submenu = layoutSubmenu
        menu.addItem(layoutMenuItem)

        let sizeMenuItem = NSMenuItem(title: "Screen Size", action: nil, keyEquivalent: "")
        let sizeSubmenu = NSMenu(title: "Screen Size")
        WorkspaceScreenSizePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectScreenSizeAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            item.state = sceneState.screenSizePreset == preset ? .on : .off
            sizeSubmenu.addItem(item)
        }
        sizeMenuItem.submenu = sizeSubmenu
        menu.addItem(sizeMenuItem)

        let distanceMenuItem = NSMenuItem(title: "Screen Distance", action: nil, keyEquivalent: "")
        let distanceSubmenu = NSMenu(title: "Screen Distance")
        WorkspaceScreenDistancePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectScreenDistanceAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            item.state = sceneState.screenDistancePreset == preset ? .on : .off
            distanceSubmenu.addItem(item)
        }
        distanceMenuItem.submenu = distanceSubmenu
        menu.addItem(distanceMenuItem)

        let angleMenuItem = NSMenuItem(title: "Angle", action: nil, keyEquivalent: "")
        let angleSubmenu = NSMenu(title: "Angle")
        WorkspaceAnglePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectAngleAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            item.state = sceneState.anglePreset == preset ? .on : .off
            angleSubmenu.addItem(item)
        }
        angleMenuItem.submenu = angleSubmenu
        menu.addItem(angleMenuItem)

        let curveMenuItem = NSMenuItem(title: "Curve", action: nil, keyEquivalent: "")
        let curveSubmenu = NSMenu(title: "Curve")
        WorkspaceCurvePreset.allCases.forEach { preset in
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectCurveAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            item.state = sceneState.curvePreset == preset ? .on : .off
            curveSubmenu.addItem(item)
        }
        curveMenuItem.submenu = curveSubmenu
        menu.addItem(curveMenuItem)

        let axisMenuItem = NSMenuItem(title: "Axis", action: nil, keyEquivalent: "")
        let axisSubmenu = NSMenu(title: "Axis")
        let yawItem = NSMenuItem(title: "Lock Yaw", action: #selector(toggleYawLockAction(_:)), keyEquivalent: "")
        yawItem.target = self
        yawItem.state = headPoseEstimator.isYawLocked ? .on : .off
        axisSubmenu.addItem(yawItem)

        let pitchItem = NSMenuItem(title: "Lock Pitch", action: #selector(togglePitchLockAction(_:)), keyEquivalent: "")
        pitchItem.target = self
        pitchItem.state = headPoseEstimator.isPitchLocked ? .on : .off
        axisSubmenu.addItem(pitchItem)

        let rollItem = NSMenuItem(title: "Lock Roll", action: #selector(toggleRollLockAction(_:)), keyEquivalent: "")
        rollItem.target = self
        rollItem.state = headPoseEstimator.isRollLocked ? .on : .off
        axisSubmenu.addItem(rollItem)

        axisMenuItem.submenu = axisSubmenu
        menu.addItem(axisMenuItem)

        menu.addItem(NSMenuItem(title: "Center", action: #selector(recenterAction), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Calibrate", action: #selector(recalibrateAction), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quitAction), keyEquivalent: ""))
        menu.items.forEach { item in
            item.target = self
        }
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

        sceneState.layoutMode = mode
        persistPreferences()
        populateStatusMenu(statusMenu ?? NSMenu())

        if workspaceWindowController != nil {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleRuntimeEvaluation(trigger: .layoutChanged)
            }
        } else {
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
        populateStatusMenu(statusMenu ?? NSMenu())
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
        populateStatusMenu(statusMenu ?? NSMenu())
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
        populateStatusMenu(statusMenu ?? NSMenu())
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
        populateStatusMenu(statusMenu ?? NSMenu())
        scheduleWindowPlacementRefresh()
    }

    @objc
    private func toggleYawLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setYawLocked(!headPoseEstimator.isYawLocked)
        populateStatusMenu(statusMenu ?? NSMenu())
    }

    @objc
    private func togglePitchLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setPitchLocked(!headPoseEstimator.isPitchLocked)
        populateStatusMenu(statusMenu ?? NSMenu())
    }

    @objc
    private func toggleRollLockAction(_ sender: NSMenuItem) {
        headPoseEstimator.setRollLocked(!headPoseEstimator.isRollLocked)
        populateStatusMenu(statusMenu ?? NSMenu())
    }

    @objc
    private func quitAction() {
        NSApplication.shared.terminate(nil)
    }

    private func presentPermissionAlert(permissionState: PermissionState) {
        let needsScreenCapture = !permissionState.screenCaptureGranted
        let needsAccessibility = !permissionState.accessibilityGranted
        guard needsScreenCapture || needsAccessibility else {
            return
        }

        startupStatusMessage = needsScreenCapture
            ? missingScreenCaptureMessage(for: permissionState)
            : "Accessibility is optional, but OSXR needs it for automatic window placement."

        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = needsScreenCapture
            ? "Allow Permissions To Start OSXR"
            : "Allow Accessibility For OSXR"
        alert.informativeText = permissionPromptMessage(
            needsScreenCapture: needsScreenCapture,
            needsAccessibility: needsAccessibility
        )
        alert.addButton(withTitle: "Grant Permissions")
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Quit")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if needsScreenCapture {
                _ = requestScreenCapturePermissionIfNeeded(prompt: true, allowRepeatPrompt: true)
            }
            if needsAccessibility {
                _ = requestAccessibilityPermissionIfNeeded(prompt: true, allowRepeatPrompt: true)
            }

            self.permissionState = PermissionState.current
            startupStatusMessage = self.permissionState.canStartWorkspace
                ? "Permissions updated. Starting XR workspace..."
                : missingScreenCaptureMessage(for: self.permissionState)
            scheduleRuntimeEvaluation(trigger: .permissionChanged)
        case .alertThirdButtonReturn:
            quitAction()
        default:
            startupStatusMessage = needsScreenCapture
                ? "Grant Screen Recording when you're ready to start OSXR."
                : "Grant Accessibility when you want automatic window placement."
        }
    }

    private func permissionPromptMessage(
        needsScreenCapture: Bool,
        needsAccessibility: Bool
    ) -> String {
        switch (needsScreenCapture, needsAccessibility) {
        case (true, true):
            return "Screen Recording is required to show the virtual desktops. Accessibility is optional, but it lets OSXR place and rescue app windows onto the XR monitors."
        case (true, false):
            return "Screen Recording is required to show the XR workspace."
        case (false, true):
            return "Accessibility is optional, but it lets OSXR place and rescue app windows onto the XR monitors."
        case (false, false):
            return ""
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

    private func requestScreenCapturePermissionIfNeeded(
        prompt: Bool,
        allowRepeatPrompt: Bool = false
    ) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }

        guard prompt else {
            return false
        }

        if hasPromptedForScreenCaptureThisLaunch, !allowRepeatPrompt {
            return false
        }

        hasPromptedForScreenCaptureThisLaunch = true
        return CGRequestScreenCaptureAccess()
    }

    private func requestAccessibilityPermissionIfNeeded(
        prompt: Bool,
        allowRepeatPrompt: Bool = false
    ) -> Bool {
        if AXIsProcessTrusted() {
            return true
        }

        guard prompt else {
            return false
        }

        if hasPromptedForAccessibilityThisLaunch, !allowRepeatPrompt {
            return false
        }

        hasPromptedForAccessibilityThisLaunch = true
        let promptKey = "AXTrustedCheckOptionPrompt"
        return AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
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

    private func clearResidualVirtualDisplaysBeforeBoot() async {
        guard !DisplayCatalog.virtualDisplays().isEmpty else {
            return
        }

        virtualDisplayManager.destroyAll()
        _ = await waitUntil(timeout: 2.5, condition: {
            DisplayCatalog.virtualDisplays().isEmpty
        })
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
}
