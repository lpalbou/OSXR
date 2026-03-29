# Getting Started

## What OSXR Is

`OSXR` creates real macOS virtual displays, captures their live content, and renders them as spatial monitors on XREAL One Pro glasses.

It is a native macOS app, but it is not a macOS display driver. It behaves like a menu-bar XR workspace utility.

## Requirements

- macOS 13 or newer
- Xcode / Command Line Tools with Swift 6 support
- XREAL One Pro connected to the Mac
- Screen Recording permission
- Accessibility permission for automatic window placement and rescue

## Build

From the project root:

```bash
swift build
```

If Xcode has not been initialized on the machine yet:

```bash
sudo xcodebuild -license
```

## Launch

From the project root:

```bash
swift run
```

When launch succeeds:

- the app starts as a menu-bar accessory
- a menu-bar item named `XR` appears
- the XR workspace opens on the XREAL display
- backing macOS virtual displays are created

## First-Launch Permissions

### Screen Recording

This is required because `OSXR` uses ScreenCaptureKit to capture the content of the virtual displays it creates.

Without it:

- the XR panels can exist
- but they cannot show the real desktop contents

### Accessibility

This is optional, but strongly recommended, because `OSXR` uses Accessibility APIs to move and rescue windows back onto the visible XR monitors.

Without it:

- windows can open outside the visible XR pair/arc
- automatic recovery of those windows is limited

### If macOS Stops Prompting

Grant the permissions manually in:

- `System Settings > Privacy & Security > Screen Recording`
- `System Settings > Privacy & Security > Accessibility`

Then relaunch `OSXR`.

## First Run Advice

- Keep your head still during the startup calibration.
- Prefer `Follow` mode with `Stabilizer` turned off. `OSXR` already provides its own spatial layout and motion handling, so adding the glasses' stabilizer on top usually increases lag.
- Start in `2 screens` and tune size, distance, angle, and curve there before moving to `3 screens`.

## Controls

### Menu Bar

The `XR` menu exposes:

- `Layout`
- `Screen Size`
- `Screen Distance`
- `Angle`
- `Curve`
- `Center`
- `Calibrate`
- `Quit`

### Keyboard Shortcuts

- `Shift + Option + Command + Space`
  - recenter the workspace
- `Shift + Option + Command + R`
  - recalibrate drift
- `Shift + Option + Command + Q`
  - quit `OSXR`

## Common First Problems

### The screens are blank

Check Screen Recording permission first.

### A window opened somewhere I cannot see

Give `OSXR` a moment. The window rescue loop should pull ordinary windows back onto the visible XR monitors.

### The workspace drifts

Use `Calibrate`, stay still during calibration, and then use `Center` if needed.

For more detail, see [FAQ](faq.md) and [Theory](theory.md).
