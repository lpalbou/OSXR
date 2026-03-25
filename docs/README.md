# OSXR Documentation

This folder contains the working documentation for `OSXR`, a native macOS XR workspace for XREAL One Pro glasses.

## Start Here

- [Getting Started](getting-started.md)
  - Requirements, build, launch, permissions, first run
- [Architecture](architecture.md)
  - How `OSXR` is structured and how the runtime fits together
- [API](api.md)
  - Package targets, main runtime components, controls, and operator-facing interfaces
- [FAQ](faq.md)
  - Practical answers to the most common setup and behavior questions
- [Theory](theory.md)
  - Geometry, filtering, calibration, and why the XR workspace behaves the way it does

## Recommended Reading Order

If you are new to the project:

1. Read [Getting Started](getting-started.md).
2. Read [FAQ](faq.md) if something looks wrong at runtime.
3. Read [Architecture](architecture.md) and [Theory](theory.md) if you want to extend the project.

If you want to modify the code:

1. Read [Architecture](architecture.md).
2. Read [API](api.md).
3. Read [Theory](theory.md) before touching monitor geometry or head-tracking code.
