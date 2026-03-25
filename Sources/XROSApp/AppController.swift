import AppKit
import CoreGraphics
import Foundation

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private enum PreferenceKey {
        static let layoutMode = "xr-os.layoutMode"
        static let screenSizePreset = "xr-os.screenSizePreset"
        static let screenDistancePreset = "xr-os.screenDistancePreset"
        static let anglePreset = "xr-os.anglePreset"
        static let curvePreset = "xr-os.curvePreset"
    }

    private let sceneState = SceneState()
    private let headPoseEstimator = HeadPoseEstimator()
    private let virtualDisplayManager = VirtualDisplayManager()
    private let imuClient = XREALIMUClient()
    private let windowPlacementCoordinator = WindowPlacementCoordinator()

    private var workspaceWindowController: WorkspaceWindowController?
    private var captureCoordinator: ScreenCaptureCoordinator?
    private var allVirtualMonitors: [MonitorSurface] = []
    private var hotkeyCenter: HotkeyCenter?
    private var overlayTimer: Timer?
    private var windowRescueTimer: Timer?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var imuStatus: IMUConnectionStatus = .disconnected("Waiting for XREAL One Pro IMU link...")
    private var captureStatusMessage: String?
    private var permissionStatusMessage = "Waiting for Screen Recording and Accessibility permission."
    private var isRetryingCapture = false
    private var nextCaptureRetryAt = Date.distantPast
    private var hasPromptedForScreenCaptureThisLaunch = false
    private var hasPromptedForAccessibilityThisLaunch = false
    private var hasShownPermissionDialog = false
    private var isBootingWorkspace = false
    private var hasPlacedInitialWindows = false
    private var xrDisplayName = "XR"
    private let debugLogURL = URL(fileURLWithPath: "/tmp/osxr-debug.log")

    override init() {
        super.init()
        restorePreferences()
        bindIMUCallbacks()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.removeItem(at: debugLogURL)
        buildStatusMenu()
        startHotkeys()
        startOverlayTimer()
        startWindowRescueTimer()

        Task { @MainActor in
            await startOrPromptWorkspace()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayTimer?.invalidate()
        windowRescueTimer?.invalidate()
        hotkeyCenter?.stop()
        captureCoordinator?.stop()
        imuClient.stop()
        virtualDisplayManager.destroyAll()
    }

    private func startOrPromptWorkspace(forcePrompt: Bool = false) async {
        guard workspaceWindowController == nil, !isBootingWorkspace else {
            return
        }

        if hasAllRequiredPermissions {
            isBootingWorkspace = true
            await bootWorkspace()
            isBootingWorkspace = false
            return
        }

        if forcePrompt || !hasShownPermissionDialog {
            hasShownPermissionDialog = true
            presentPermissionAlert()
        }
    }

    private func bootWorkspace() async {
        guard hasAllRequiredPermissions else {
            permissionStatusMessage = "Waiting for Screen Recording and Accessibility permission."
            return
        }

        await clearResidualVirtualDisplaysBeforeBoot()

        let discoveredDisplays = DisplayCatalog.allDisplays()
        debugLog("OSXR DEBUG pre-boot displays:")
        for display in discoveredDisplays {
            debugLog(
                "  id=\(display.id) name=\(display.name) bounds=\(display.bounds) builtin=\(display.isBuiltin) virtual=\(display.isVirtual) hasScreen=\(display.screen != nil)"
            )
        }

        guard let xrDisplay = await waitForXRDisplayReady() else {
            xrDisplayName = "XR"
            permissionStatusMessage = "Connect XREAL One Pro to start the XR workspace."
            sceneState.statusMessage = permissionStatusMessage
            return
        }

        xrDisplayName = xrDisplay.name
        debugLog("OSXR DEBUG selected initial XR display id=\(xrDisplay.id) name=\(xrDisplay.name) bounds=\(xrDisplay.bounds) hasScreen=\(xrDisplay.screen != nil)")

        var windowController: WorkspaceWindowController?
        var captureCoordinator: ScreenCaptureCoordinator?
        do {
            debugLog("OSXR DEBUG boot step: create virtual displays for layout \(sceneState.layoutMode.rawValue)")
            let monitors = try virtualDisplayManager.createDefaultWorkspace(layoutMode: sceneState.layoutMode)
            allVirtualMonitors = monitors
            applyCurrentLayout()
            await waitForVirtualDisplays(count: allVirtualMonitors.count)
            try? await Task.sleep(nanoseconds: 300_000_000)

            guard let targetDisplay = await waitForXRDisplayReady(),
                  let targetScreen = targetDisplay.screen
            else {
                throw NSError(
                    domain: "osxr.window",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "XREAL One Pro is connected, but macOS did not expose a usable screen after virtual display setup."]
                )
            }

            xrDisplayName = targetDisplay.name
            debugLog("OSXR DEBUG target XR display id=\(targetDisplay.id) name=\(targetDisplay.name) bounds=\(targetDisplay.bounds) hasScreen=\(targetDisplay.screen != nil)")
            debugLog("OSXR DEBUG target NSScreen name=\(targetScreen.localizedName) frame=\(targetScreen.frame)")

            debugLog("OSXR DEBUG boot step: create workspace window")
            let resolvedWindowController = try WorkspaceWindowController(
                screen: targetScreen,
                sceneState: sceneState,
                headPoseEstimator: headPoseEstimator
            )
            resolvedWindowController.show()
            windowController = resolvedWindowController
            workspaceWindowController = resolvedWindowController

            scheduleCursorPlacement(force: true, afterNanoseconds: 250_000_000)
            scheduleInitialWindowPlacement()

            debugLog("OSXR DEBUG boot step: create capture coordinator")
            let resolvedCaptureCoordinator = try ScreenCaptureCoordinator(device: resolvedWindowController.renderer.device)
            captureCoordinator = resolvedCaptureCoordinator
            self.captureCoordinator = resolvedCaptureCoordinator
            resolvedWindowController.renderer.captureCoordinator = resolvedCaptureCoordinator
            do {
                debugLog("OSXR DEBUG boot step: start capture for displays \(monitors.map(\.id))")
                try await resolvedCaptureCoordinator.startCapturing(displayIDs: monitors.map(\.id))
                captureStatusMessage = nil
                debugLog("OSXR DEBUG boot step: capture started")
            } catch {
                debugLog("OSXR DEBUG capture start error: \(error.localizedDescription)")
                captureStatusMessage = captureMessage(for: error)
                nextCaptureRetryAt = Date().addingTimeInterval(1.5)
            }

            debugLog("OSXR DEBUG boot step: start IMU and calibration")
            imuClient.start()
            beginCalibration()
            debugLog("OSXR DEBUG boot step: boot complete")
        } catch {
            debugLog("OSXR DEBUG boot failed: \(error.localizedDescription)")
            captureCoordinator?.stop()
            windowController?.window.close()
            workspaceWindowController = nil
            self.captureCoordinator = nil
            captureStatusMessage = nil
            allVirtualMonitors = []
            sceneState.monitors = []
            sceneState.activeMonitorID = nil
            virtualDisplayManager.destroyAll()
            sceneState.statusMessage = "Startup failed: \(error.localizedDescription)"
        }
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

    private func startOverlayTimer() {
        overlayTimer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(handleOverlayTimer), userInfo: nil, repeats: true)
    }

    private func startWindowRescueTimer() {
        windowRescueTimer?.invalidate()
        windowRescueTimer = Timer.scheduledTimer(timeInterval: 0.75, target: self, selector: #selector(handleWindowRescueTimer), userInfo: nil, repeats: true)
    }

    @objc
    private func handleOverlayTimer() {
        if workspaceWindowController == nil, hasAllRequiredPermissions {
            Task { @MainActor in
                await startOrPromptWorkspace()
            }
        }
        refreshOverlay()
    }

    @objc
    private func handleWindowRescueTimer() {
        guard workspaceWindowController != nil else {
            return
        }
        windowPlacementCoordinator.rescueWindowsToVisibleMonitors(sceneState.monitors)
    }

    private func refreshOverlay() {
        if workspaceWindowController != nil {
            maybeRecoverCapture()
        }

        let overlayText: String?
        if workspaceWindowController == nil {
            overlayText = permissionStatusMessage
        } else if let captureStatusMessage {
            overlayText = captureStatusMessage
        } else if !imuStatus.isConnected {
            overlayText = imuStatus.message
        } else if let calibrationText = headPoseEstimator.overlayStatus {
            overlayText = calibrationText
        } else {
            overlayText = nil
        }

        sceneState.statusMessage = overlayText ?? "XR workspace ready on \(xrDisplayName)"
        workspaceWindowController?.setOverlayText(overlayText)
        statusItem?.button?.contentTintColor = nil
        statusItem?.button?.toolTip = sceneState.statusMessage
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
        self.statusMenu = menu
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
            Task { @MainActor in
                await startOrPromptWorkspace(forcePrompt: true)
            }
            return
        }
        beginCalibration()
    }

    @objc
    private func recenterAction() {
        guard workspaceWindowController != nil else {
            Task { @MainActor in
                await startOrPromptWorkspace(forcePrompt: true)
            }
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
        applyCurrentLayout()
        populateStatusMenu(statusMenu ?? NSMenu())
        scheduleCursorPlacement(force: true)
        scheduleWindowPlacementRefresh()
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

    private func retryCapture(prompt: Bool) async {
        guard let captureCoordinator else {
            return
        }

        if prompt {
            _ = requestScreenCapturePermissionIfNeeded(prompt: true, allowRepeatPrompt: true)
        }
        captureCoordinator.stop()

        do {
            try await captureCoordinator.startCapturing(displayIDs: sceneState.monitors.map(\.id))
            captureStatusMessage = nil
            nextCaptureRetryAt = .distantPast
        } catch {
            captureStatusMessage = captureMessage(for: error)
            nextCaptureRetryAt = Date().addingTimeInterval(1.5)
        }
    }

    private func maybeRecoverCapture() {
        guard captureStatusMessage != nil,
              !isRetryingCapture,
              Date() >= nextCaptureRetryAt,
              CGPreflightScreenCaptureAccess()
        else {
            return
        }

        isRetryingCapture = true
        Task { @MainActor in
            await retryCapture(prompt: false)
            isRetryingCapture = false
        }
    }

    private func teardownWorkspace() {
        captureCoordinator?.stop()
        captureCoordinator = nil
        workspaceWindowController?.window.close()
        workspaceWindowController = nil
        captureStatusMessage = nil
        allVirtualMonitors = []
        sceneState.monitors = []
        sceneState.activeMonitorID = nil
        hasPlacedInitialWindows = false
        virtualDisplayManager.destroyAll()
    }

    private func restartWorkspace() async {
        guard hasAllRequiredPermissions else {
            await startOrPromptWorkspace(forcePrompt: true)
            return
        }

        guard !isBootingWorkspace else {
            return
        }

        teardownWorkspace()
        await waitForVirtualDisplays(count: 0)
        isBootingWorkspace = true
        await bootWorkspace()
        isBootingWorkspace = false
    }

    private var hasAllRequiredPermissions: Bool {
        CGPreflightScreenCaptureAccess() && AXIsProcessTrusted()
    }

    private func presentPermissionAlert() {
        permissionStatusMessage = "OSXR needs Screen Recording and Accessibility before starting the XR workspace."

        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Allow Permissions To Start OSXR"
        alert.informativeText = "OSXR needs Screen Recording and Accessibility before it can start the XR workspace. Approve the macOS permission prompts first. The workspace will not open until access is granted."
        alert.addButton(withTitle: "Grant Permissions")
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Quit")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            _ = requestScreenCapturePermissionIfNeeded(prompt: true, allowRepeatPrompt: true)
            _ = requestAccessibilityPermissionIfNeeded(prompt: true, allowRepeatPrompt: true)
            permissionStatusMessage = hasAllRequiredPermissions
                ? "Permissions granted. Starting XR workspace..."
                : "Finish granting Screen Recording and Accessibility, then OSXR will start automatically."
        case .alertThirdButtonReturn:
            quitAction()
        default:
            permissionStatusMessage = "Open OSXR from the menu bar when you're ready to grant permissions."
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
        scheduleWindowPlacementRefresh(afterNanoseconds: 900_000_000)
    }

    private func handleRecalibrateShortcut() {
        guard workspaceWindowController != nil else {
            Task { @MainActor in
                await startOrPromptWorkspace(forcePrompt: true)
            }
            return
        }
        beginCalibration()
    }

    private func handleRecenterShortcut() {
        guard workspaceWindowController != nil else {
            Task { @MainActor in
                await startOrPromptWorkspace(forcePrompt: true)
            }
            return
        }
        recenterWorkspace()
    }

    private func captureMessage(for error: Error) -> String {
        guard let captureError = error as? ScreenCaptureCoordinatorError else {
            return "Unable to start capturing the virtual displays: \(error.localizedDescription)"
        }

        switch captureError {
        case .permissionDenied:
            return "Screen Recording permission is required. Approve the prompt, then capture will start automatically."
        case .displaysUnavailable:
            return "Waiting for the virtual displays to become available for capture..."
        case .streamStartFailed:
            return "The virtual displays were created, but ScreenCaptureKit could not attach yet. Retrying automatically..."
        case .textureCacheUnavailable:
            return captureError.localizedDescription
        }
    }

    private func requestScreenCapturePermissionIfNeeded(prompt: Bool, allowRepeatPrompt: Bool = false) -> Bool {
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

    private func requestAccessibilityPermissionIfNeeded(prompt: Bool, allowRepeatPrompt: Bool = false) -> Bool {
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

    private func debugLog(_ message: String) {
        let line = message + "\n"
        let data = Data(line.utf8)
        if FileManager.default.fileExists(atPath: debugLogURL.path),
           let handle = try? FileHandle(forWritingTo: debugLogURL) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: debugLogURL, options: .atomic)
        }
    }

    private func presentTransientOverlay(_ message: String) {
        sceneState.statusMessage = message
        workspaceWindowController?.setOverlayText(message)

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else {
                return
            }
            if self.sceneState.statusMessage == message {
                self.workspaceWindowController?.setOverlayText(nil)
            }
        }
    }

    private func waitForVirtualDisplays(count targetCount: Int) async {
        for _ in 0 ..< 24 {
            let currentCount = DisplayCatalog.allDisplays().filter(\.isVirtual).count
            if currentCount == targetCount {
                return
            }
            try? await Task.sleep(nanoseconds: 125_000_000)
        }
    }

    private func clearResidualVirtualDisplaysBeforeBoot() async {
        let residualDisplays = DisplayCatalog.allDisplays().filter(\.isVirtual)
        guard !residualDisplays.isEmpty else {
            return
        }

        debugLog("OSXR DEBUG clearing residual virtual displays: \(residualDisplays.map(\.name))")
        virtualDisplayManager.destroyAll()
        await waitForVirtualDisplays(count: 0)
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    private func waitForXRDisplayReady() async -> DisplayDescriptor? {
        for _ in 0 ..< 32 {
            if let display = DisplayCatalog.preferredXRDisplay(),
               display.screen != nil {
                return display
            }
            try? await Task.sleep(nanoseconds: 125_000_000)
        }
        return nil
    }

    private func applyCurrentLayout() {
        sceneState.monitors = visibleMonitors(for: sceneState.layoutMode)
        sceneState.resetLayout()
        applyVirtualDisplayArrangement()
    }

    private func visibleMonitors(for mode: WorkspaceLayoutMode) -> [MonitorSurface] {
        switch mode {
        case .twoScreens:
            if allVirtualMonitors.count >= 3 {
                return [allVirtualMonitors[1], allVirtualMonitors[2]]
            }
            return Array(allVirtualMonitors.prefix(2))
        case .threeScreens:
            return allVirtualMonitors
        }
    }

    private func scheduleWindowPlacementRefresh(afterNanoseconds delay: UInt64 = 350_000_000) {
        guard workspaceWindowController != nil else {
            return
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            windowPlacementCoordinator.placeVisibleWindows(on: sceneState.monitors)
            windowPlacementCoordinator.rescueWindowsToVisibleMonitors(sceneState.monitors)
        }
    }

    private func applyVirtualDisplayArrangement() {
        guard allVirtualMonitors.count >= 2 else {
            return
        }

        let monitorsByName = Dictionary(uniqueKeysWithValues: allVirtualMonitors.map { ($0.name, $0) })
        guard let centerMonitor = monitorsByName["XR Center"],
              let rightMonitor = monitorsByName["XR Right"]
        else {
            return
        }

        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success,
              let configuration
        else {
            return
        }

        let centerBounds = CGDisplayBounds(centerMonitor.id)
        let centerWidth = Int32(centerBounds.width.rounded())
        let centerHeight = Int32(centerBounds.height.rounded())
        let hiddenYOffset = -(centerHeight + 240)

        switch sceneState.layoutMode {
        case .twoScreens:
            CGConfigureDisplayOrigin(configuration, centerMonitor.id, 0, 0)
            CGConfigureDisplayOrigin(configuration, rightMonitor.id, centerWidth, 0)
            if let leftMonitor = monitorsByName["XR Left"] {
                CGConfigureDisplayOrigin(configuration, leftMonitor.id, 0, hiddenYOffset)
            }
        case .threeScreens:
            guard let leftMonitor = monitorsByName["XR Left"] else {
                CGCancelDisplayConfiguration(configuration)
                return
            }
            let leftBounds = CGDisplayBounds(leftMonitor.id)
            let leftWidth = Int32(leftBounds.width.rounded())
            CGConfigureDisplayOrigin(configuration, leftMonitor.id, 0, 0)
            CGConfigureDisplayOrigin(configuration, centerMonitor.id, leftWidth, 0)
            CGConfigureDisplayOrigin(configuration, rightMonitor.id, leftWidth + Int32(centerBounds.width.rounded()), 0)
        }

        let result = CGCompleteDisplayConfiguration(configuration, .forAppOnly)
        if result != .success {
            CGCancelDisplayConfiguration(configuration)
        }
    }

    private func scheduleCursorPlacement(force: Bool, afterNanoseconds delay: UInt64 = 120_000_000) {
        guard !sceneState.monitors.isEmpty else {
            return
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            placeCursorInsideVisibleWorkspaceIfNeeded(force: force)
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
            return sceneState.monitors.first
        case .threeScreens:
            return sceneState.monitors.first(where: { $0.name == "XR Center" }) ?? sceneState.monitors.first
        }
    }
}
