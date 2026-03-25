# FAQ

## Is OSXR a real macOS XR display driver?

No. It is a native macOS app that:

- creates real virtual displays
- captures them
- re-renders them into a 3D XR workspace

That is why it feels close to native in many places, but not identical to a true compositor-level solution.

## Why do I need Screen Recording permission?

Because the app captures the virtual displays it creates with ScreenCaptureKit. Without permission, the panels can exist but cannot show live desktop content.

## Why do I need Accessibility permission?

Because the app uses Accessibility APIs to move or rescue windows back into the visible XR workspace.

## Which XREAL mode should I use?

Use `Follow` mode with `Stabilizer` turned off.

`OSXR` is already doing its own spatial arrangement and head-motion filtering. In practice, adding the glasses' own stabilizer on top tends to make the workspace feel stickier rather than more anchored.

## Why can head tracking still drift?

Because yaw is inferred from inertial data rather than from an absolute world reference. Bias calibration and filtering reduce drift, but they cannot eliminate every source of inertial error.

For more detail, see [Theory](theory.md).

## Why do Mission Control and three-finger desktop gestures not behave like true XR desktops?

Because macOS still handles Spaces and gesture semantics at the normal display/window level. The XR panels are re-rendered representations of captured displays, not compositor-owned native XR Spaces.

## Why did a window open outside the XR monitors?

Some apps use unusual window classes or timing. `OSXR` runs a window rescue pass continuously, but certain windows may still briefly appear outside the visible pair or arc before being moved.

## Why are there hidden or backing displays at all?

Because the XR panels need real macOS desktops behind them so normal apps can open on them and be captured.

## Why does calibration require me to stay still?

Calibration estimates:

- gyro bias
- gravity reference
- the current “centered” pose

If you move during that period, those values are polluted and the workspace will anchor poorly.

## What if the screens are blank or brown?

Check:

1. Screen Recording permission
2. that the app is still running
3. that the XREAL display is still connected

## What if the workspace feels too jittery or too laggy?

Tune the layout first, then recalibrate. If it still feels off, the head-pose filter likely needs retuning. The estimator already uses adaptive smoothing, but different users may prefer different trade-offs.
