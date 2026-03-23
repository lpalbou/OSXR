# xr-os

`xr-os` is a native macOS XR workspace for XREAL One Pro glasses.

It creates real macOS virtual displays, captures their live desktop content with ScreenCaptureKit, and renders them as movable monitors in a head-tracked workspace on the glasses display.

The runtime is an accessory-style macOS agent with a menu bar control surface, so it behaves like a workspace daemon instead of a normal docked app window.

## What It Does

- Creates three true macOS virtual monitors.
- Renders them in a spatial workspace on the XR display with Metal.
- Uses the XREAL One Pro IMU link directly at `169.254.2.1:52998`.
- Auto-calibrates for 5 seconds at startup to reduce drift.
- Supports manual recalibration and workspace recentering shortcuts.
- Uses gaze-driven monitor selection to move pointer and app focus toward the display you are looking at.
- Exposes monitor movement controls from a menu bar item so the layout can be adjusted around the user.

## Architecture

- `XRVirtualDisplayBridge`
  - Minimal Objective-C bridge over the undocumented `CGVirtualDisplay` macOS API.
  - Isolated to one target so the private API footprint stays small and replaceable.
- `XREALIMUClient`
  - Direct TCP reader for XREAL One Pro IMU frames.
  - No external driver or runtime dependency.
- `HeadPoseEstimator`
  - Bias calibration plus complementary-filter pose estimation.
- `ScreenCaptureCoordinator`
  - ScreenCaptureKit streams for each virtual display.
- `WorkspaceRenderer`
  - Metal-based compositor that places the captured displays in a 3D workspace.
- `FocusRouter`
  - Best-effort focus routing through cursor warping and Accessibility APIs.

## Shortcuts

- `Shift` + `Option` + `Command` + `R`
  - Recalibrate for 5 seconds.
- `Shift` + `Option` + `Command` + `Space`
  - Recenter the whole workspace in front of the current pose.
- `Shift` + `Option` + `Command` + `Q`
  - Quit `xr-os` immediately.
- Status item menu
  - Move the active virtual monitor left, right, up, down, nearer, or farther.
  - Retry ScreenCaptureKit after granting Screen Recording permission.
  - Open the relevant macOS privacy panes instead of triggering repeated prompts automatically.
  - Request missing permissions again on demand.

## Permissions

The first run needs:

- Screen Recording
  - Required for ScreenCaptureKit to ingest the virtual monitor content.
- Accessibility
  - Required for gaze-assisted focus routing.

The app now prompts for missing Screen Recording and Accessibility access once at startup, then falls back to explicit retry/settings actions instead of looping repeated prompts.

## Running

1. Accept the local Apple/Xcode license if it has not been accepted yet:
   - `sudo xcodebuild -license`
2. Launch the workspace:
   - `swift run`

## Notes

- This implementation uses macOS private virtual-display APIs because public APIs do not expose creation of true new desktop monitors.
- If the One Pro IMU link is unavailable, verify the glasses expose the `169.254.2.1` link and that the Ethernet/network path is enabled in the device developer menu.
- If head tracking is unavailable, the overlay will wait for IMU data instead of pretending calibration completed.
- The current renderer is monoscopic, with head-tracked spatial placement driven by the glasses pose.
- Multi-display capture on macOS virtual displays is known to have edge cases after reconnects, so the bridge and capture stack are kept intentionally modular.
