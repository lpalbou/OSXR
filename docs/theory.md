# Theory

This document explains the main mathematical and geometrical ideas behind `OSXR`.

## 1. Virtual Displays Versus Rendered XR Panels

The backing macOS displays and the visible XR panels are not the same thing.

- The backing displays are ordinary 2D macOS virtual monitors.
- The XR panels are 3D surfaces onto which those 2D desktops are rendered.

That distinction explains many behaviors that feel “almost native” but not fully compositor-native.

## 2. Panel Geometry

Each monitor is represented by a surface with:

- a physical width in meters
- a distance from the user in meters
- a yaw angle
- an optional curvature

### Screen Size

`Screen Size` controls the physical width of the rendered panel.

### Screen Distance

`Screen Distance` controls how far the whole panel sits from the user.

### Angle

`Angle` controls the spread and toe-in between panels.

The important rule is:

- changing angle should not secretly change the chosen screen size
- changing angle should not secretly change the chosen screen distance

Only spacing and orientation should change.

### Curve

`Curve` bends the panel horizontally. This helps reduce the harsh perspective distortion you get when looking at a large side panel rendered as one perfectly flat rectangle.

## 3. Why Side Panels Look Distorted

If a large monitor is flat and you look at it from an oblique angle:

- the far edge recedes
- the near edge dominates
- text and UI feel skewed

Two standard mitigations are:

1. arrange the monitors on a real arc rather than a flat wall
2. render each panel as a mildly curved surface instead of a single flat quad

`OSXR` uses both ideas.

## 4. IMU Orientation Estimation

The XREAL IMU provides:

- gyroscope readings
- accelerometer readings

Gyroscope integration gives smooth short-term rotation, but it drifts over time.

Accelerometer-derived gravity gives a long-term pitch/roll reference, but it is noisy and can be corrupted by motion.

That is why the estimator fuses them instead of trusting either one alone.

## 5. Why Yaw Is Harder Than Pitch and Roll

Pitch and roll can be corrected against gravity.

Yaw cannot be corrected from gravity alone.

Without a magnetic or external world reference, yaw always depends heavily on gyro integration and gyro-bias handling. That is the main reason recentering is useful even in a well-tuned inertial-only workspace.

## 6. Calibration

Calibration estimates:

- gyro bias
- gravity orientation
- the centered pose baseline

If the user moves during calibration, the estimated bias and baseline become wrong.

## 7. Adaptive Smoothing

Fixed smoothing creates a bad XR trade-off:

- strong smoothing reduces jitter
- but it also adds lag during deliberate head motion

`OSXR` therefore uses adaptive smoothing on the displayed pose:

- when motion is tiny, smoothing is stronger
- when motion is deliberate, smoothing relaxes so the workspace can follow more naturally

This is conceptually similar to a One Euro style speed-adaptive filter.

## 8. Runtime Gyro Bias Correction

Gyro bias is not only a startup problem. It can drift with time and temperature.

`OSXR` therefore also performs slow runtime bias correction, but only when the headset appears stationary for long enough. Doing this too aggressively can itself create drift, because the filter may mistakenly “learn” the tail end of a head turn as if it were sensor bias.

## 9. Why Recenter Still Exists

Even with better filtering and bias correction:

- inertial-only yaw will never be perfect forever
- the user’s comfort reference can change
- tiny cumulative errors can still build up

So recentering remains an intentional part of the UX.

## 10. The Practical Goal

The purpose of all of this math is not mathematical purity. It is to make the XR workspace feel:

- stable when you are still
- responsive when you move on purpose
- readable at off-axis angles
- configurable enough to match personal comfort
