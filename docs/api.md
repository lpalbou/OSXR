# API

`OSXR` is an application package, not a reusable Swift library. This document describes the project’s practical interfaces: package targets, key types, controls, and persisted operator-facing settings.

## SwiftPM Targets

### `XRVirtualDisplayBridge`

Small Objective-C target responsible for:

- creating virtual displays
- tearing them down
- exposing that functionality to Swift

### `XROSApp`

Main executable target responsible for:

- application startup
- permission handling
- menu bar and shortcuts
- XR display rendering
- IMU processing
- window rescue

## Key Runtime Types

### `AppController`

Coordinates:

- startup
- permission prompts and recovery
- menu-bar actions
- layout switching
- capture startup
- calibration and recenter

### `SceneState`

Holds the current XR workspace state:

- active monitor list
- selected layout mode
- selected screen size
- selected screen distance
- selected screen angle
- selected panel curve

### `MonitorSurface`

Represents one rendered XR monitor surface:

- display id and name
- pixel size
- yaw / pitch
- distance
- width
- lateral offset
- curvature

### `HeadPoseEstimator`

Consumes `IMUSample` values and produces the filtered `HeadPose` used by the renderer.

### `WorkspaceRenderer`

Consumes:

- `SceneState`
- the latest capture textures
- the current filtered head pose

And draws the XR workspace with Metal.

## Operator-Facing Controls

### Layout

- `2 screens`
- `3 screens`

### Geometry

- `Screen Size`
- `Screen Distance`
- `Angle`
- `Curve`

### Tracking

- `Center`
- `Calibrate`

### App Lifecycle

- `Quit`

## Shortcuts

- `Shift + Option + Command + Space`
  - recenter
- `Shift + Option + Command + R`
  - recalibrate
- `Shift + Option + Command + Q`
  - quit

## Persistence

The app stores user-facing layout preferences in `UserDefaults`, including:

- layout mode
- screen size preset
- screen distance preset
- angle preset
- curve preset

## Internal Data Sources

### IMU Source

`XREALIMUClient` auto-probes the XREAL One Pro IMU across the currently known firmware endpoints and packet formats.

- hosts: `169.254.2.1` and `169.254.1.1`
- port: `52998`
- formats:
  - legacy footer-delimited stream
  - newer fixed 134-byte frame stream

### Display Capture Source

`ScreenCaptureCoordinator` captures the created virtual displays with ScreenCaptureKit.

## Not a Stable Public API

The types in this repository are internal implementation details and may change freely. If you want to extend the project, treat this file as a guide to today’s structure, not as a compatibility contract.
