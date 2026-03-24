# Acknowledgments

`OSXR` is built entirely on Apple system frameworks — there are no third-party Swift packages. The following Apple technologies are the foundations the project depends on.

---

## Apple Frameworks

### ScreenCaptureKit
Captures the live pixel content of the virtual macOS displays and streams it to the Metal compositor.  
https://developer.apple.com/documentation/screencapturekit

### Metal & MetalKit
Renders the captured display surfaces as spatial panels inside the XREAL One Pro.  
https://developer.apple.com/metal

### CoreGraphics / CGVirtualDisplay (private API)
Creates real macOS virtual monitors that the system and apps treat as physical displays.  
https://developer.apple.com/documentation/coregraphics

> **Note:** `CGVirtualDisplay` is a private Apple API. Its use here is experimental and may break across macOS updates.

### AppKit
Menu-bar accessory lifecycle, systray item, and window management hooks.  
https://developer.apple.com/documentation/appkit

### Network framework
Establishes the UDP/TCP connection to the XREAL One Pro IMU link for head-tracking data.  
https://developer.apple.com/documentation/network

### CoreMedia
Handles the sample buffer timing pipeline between ScreenCaptureKit and the Metal renderer.  
https://developer.apple.com/documentation/coremedia

### QuartzCore / CALayer
Used for display synchronisation and layer-backed rendering coordination.  
https://developer.apple.com/documentation/quartzcore

### Carbon (RegisterEventHotKey)
Registers the global keyboard shortcuts (recenter, recalibrate, quit) that work regardless of which app has focus.  
https://developer.apple.com/documentation/carbon

### ApplicationServices / Accessibility (AXUIElement)
Allows `OSXR` to move and rescue ordinary app windows back onto the visible XR monitors.  
https://developer.apple.com/documentation/applicationservices

---

## Hardware

### XREAL One Pro
The only device currently tested and supported.  
https://www.xreal.com

---

## Author

Laurent-Philippe Albou, 2026  
Released under the [MIT License](LICENSE).
