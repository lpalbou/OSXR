# Architecture

## Overview

`OSXR` has three main jobs:

1. Create real macOS virtual displays.
2. Capture those displays in real time.
3. Re-render them as spatial panels on the XREAL display using head tracking.

It is implemented as a SwiftPM executable app plus a small Objective-C bridge over the private macOS virtual-display API.

## Package Structure

- `Package.swift`
  - SwiftPM package definition
- `Sources/XRVirtualDisplayBridge`
  - Objective-C bridge around `CGVirtualDisplay`
- `Sources/XROSApp`
  - main app code

## Main Runtime Components

### App Layer

- `XROSMain.swift`
  - process entry point
- `AppController.swift`
  - app lifecycle, menu bar, permissions, workspace startup, layout updates
- `HotkeyCenter.swift`
  - global shortcuts

### Display Layer

- `VirtualDisplayManager.swift`
  - creates and tears down the backing virtual displays
- `DisplayCatalog.swift`
  - enumerates physical and virtual displays, including the XREAL screen
- `ScreenCaptureCoordinator.swift`
  - captures the backing displays with ScreenCaptureKit

### XR Rendering Layer

- `WorkspaceRenderer.swift`
  - Metal renderer for the virtual monitor surfaces
- `Models.swift`
  - monitor geometry, layout presets, angle/curve math

### Tracking Layer

- `XREALIMUClient.swift`
  - connects to the XREAL IMU stream
- `HeadPoseEstimator.swift`
  - calibration, gyro bias handling, orientation estimation, adaptive smoothing

### Interaction Layer

- `WindowPlacementCoordinator.swift`
  - rescues ordinary app windows back onto visible XR monitors
- `FocusRouter.swift`
  - tracks which monitor is currently being looked at and can route monitor selection logic

## Runtime Flow

1. The app launches as a menu-bar accessory.
2. It validates permissions.
3. It locates the XREAL display.
4. It creates backing virtual displays.
5. It starts ScreenCaptureKit streams for those displays.
6. It opens a full-display Metal window on the XREAL screen.
7. It starts consuming IMU samples.
8. The renderer draws each monitor surface every frame using the current filtered head pose.

## Why Mission Control / Spaces Are Limited

`OSXR` is not a true XR-native compositor or macOS display driver.

The system still sees:

- ordinary virtual displays
- an app window on the XREAL display

That means some system gestures and Space semantics still belong to macOS’s normal windowing model rather than to the 3D panels themselves.

## Design Trade-Offs

### Why use real virtual displays?

Because they let macOS treat the XR panels like actual displays for normal window placement and desktop rendering.

### Why re-render them in Metal?

Because the XREAL glasses need a single XR scene on their display, not several independent floating native windows.

### Why not build a driver instead?

There is no public Apple XR display-driver path for this exact use case. `OSXR` therefore uses the best currently available native-app architecture.
