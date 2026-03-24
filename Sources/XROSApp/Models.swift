import AppKit
import CoreGraphics
import Foundation
import simd

struct IMUSample: Sendable {
    let timestamp: Date
    let gx: Double
    let gy: Double
    let gz: Double
    let ax: Double
    let ay: Double
    let az: Double
}

struct HeadPose: Sendable {
    let yawRadians: Float
    let pitchRadians: Float
    let rollRadians: Float

    var forwardVector: simd_float3 {
        let cy = cosf(yawRadians)
        let sy = sinf(yawRadians)
        let cp = cosf(pitchRadians)
        let sp = sinf(pitchRadians)
        return simd_normalize(simd_float3(sy * cp, -sp, -cy * cp))
    }

    var viewMatrix: simd_float4x4 {
        simd_float4x4.rotation(yaw: -yawRadians, pitch: -pitchRadians, roll: -rollRadians)
    }
}

struct MonitorSurface: Identifiable, Sendable {
    let id: CGDirectDisplayID
    var name: String
    var pixelSize: CGSize
    var yawDegrees: Float
    var radialAngleDegrees: Float?
    var pitchDegrees: Float
    var distanceMeters: Float
    var widthMeters: Float
    var lateralOffsetMeters: Float

    var aspectRatio: Float {
        let width = max(Float(pixelSize.width), 1)
        let height = max(Float(pixelSize.height), 1)
        return width / height
    }

    var heightMeters: Float {
        widthMeters / max(aspectRatio, 0.1)
    }

    var centerPosition: simd_float3 {
        if let radialAngleDegrees {
            let angle = radialAngleDegrees.radians
            return simd_float3(sinf(angle) * distanceMeters, 0, -cosf(angle) * distanceMeters)
        }
        return simd_float3(lateralOffsetMeters, 0, -distanceMeters)
    }

    var modelMatrix: simd_float4x4 {
        let basis = planeBasis
        let center = centerPosition
        return simd_float4x4(
            SIMD4<Float>(basis.right.x * widthMeters, basis.right.y * widthMeters, basis.right.z * widthMeters, 0),
            SIMD4<Float>(basis.up.x * heightMeters, basis.up.y * heightMeters, basis.up.z * heightMeters, 0),
            SIMD4<Float>(basis.normal.x, basis.normal.y, basis.normal.z, 0),
            SIMD4<Float>(center.x, center.y, center.z, 1)
        )
    }

    func raycast(origin: simd_float3, direction: simd_float3) -> GazeHit? {
        let center = centerPosition
        let basis = planeBasis

        let denominator = simd_dot(direction, basis.normal)
        guard abs(denominator) > 0.0001 else {
            return nil
        }

        let t = simd_dot(center - origin, basis.normal) / denominator
        guard t > 0 else {
            return nil
        }

        let hitPoint = origin + direction * t
        let offset = hitPoint - center
        let localX = simd_dot(offset, basis.right)
        let localY = simd_dot(offset, basis.up)

        guard abs(localX) <= widthMeters * 0.5, abs(localY) <= heightMeters * 0.5 else {
            return nil
        }

        let uvX = CGFloat((localX / widthMeters) + 0.5)
        let uvY = CGFloat(0.5 - (localY / heightMeters))
        let displayBounds = CGDisplayBounds(id)
        let screenPoint = CGPoint(
            x: displayBounds.minX + displayBounds.width * uvX,
            y: displayBounds.minY + displayBounds.height * (CGFloat(1) - uvY)
        )

        return GazeHit(displayID: id, displayName: name, distance: t, uv: CGPoint(x: uvX, y: uvY), screenPoint: screenPoint)
    }

    private var planeBasis: (right: simd_float3, up: simd_float3, normal: simd_float3) {
        let yaw = yawDegrees.radians
        let pitch = pitchDegrees.radians
        let normal = simd_normalize(
            simd_float3(
                -sinf(yaw) * cosf(pitch),
                -sinf(pitch),
                cosf(yaw) * cosf(pitch)
            )
        )
        let upSeed = simd_float3(0, 1, 0)
        var right = simd_cross(upSeed, normal)
        if simd_length_squared(right) < 0.0001 {
            right = simd_float3(1, 0, 0)
        }
        right = simd_normalize(right)
        let up = simd_normalize(simd_cross(normal, right))
        return (right, up, normal)
    }
}

struct GazeHit: Sendable {
    let displayID: CGDirectDisplayID
    let displayName: String
    let distance: Float
    let uv: CGPoint
    let screenPoint: CGPoint
}

enum WorkspaceLayoutMode: Int, CaseIterable {
    case twoScreens = 2
    case threeScreens = 3

    var menuTitle: String {
        switch self {
        case .twoScreens:
            return "2 screens"
        case .threeScreens:
            return "3 screens"
        }
    }
}

enum WorkspaceScreenSizePreset: Int, CaseIterable {
    case size40 = 40
    case size55 = 55
    case size70 = 70
    case size85 = 85
    case size100 = 100
    case size115 = 115
    case size130 = 130

    var diagonalInches: Float {
        Float(rawValue)
    }

    var widthMeters: Float {
        let diagonalMeters = diagonalInches * 0.0254
        return diagonalMeters * (16 / sqrt(337))
    }

    var menuTitle: String {
        "\(rawValue)in"
    }
}

enum WorkspaceScreenDistancePreset: Int, CaseIterable {
    case distance120 = 120
    case distance160 = 160
    case distance200 = 200
    case distance240 = 240
    case distance280 = 280

    var meters: Float {
        Float(rawValue) / 100
    }

    var menuTitle: String {
        String(format: "%.2fm", meters)
    }
}

final class SceneState {
    var monitors: [MonitorSurface] = []
    var activeMonitorID: CGDirectDisplayID?
    var statusMessage: String = "Booting XR workspace..."
    var layoutMode: WorkspaceLayoutMode = .threeScreens
    var screenSizePreset: WorkspaceScreenSizePreset = .size55
    var screenDistancePreset: WorkspaceScreenDistancePreset = .distance200
    private let minimalVisibleGapMeters: Float = 0.004

    func resetLayout() {
        let widthMeters = screenSizePreset.widthMeters
        let distanceMeters = screenDistancePreset.meters
        let interScreenGapMeters = min(max(widthMeters * 0.0015, minimalVisibleGapMeters), 0.01)
        let step = widthMeters + interScreenGapMeters
        let halfSpan = step * 0.5
        let minimumThreeScreenStepDegrees = (2 * asinf(min(0.98, halfSpan / max(distanceMeters, 0.01)))).degrees

        for index in monitors.indices {
            monitors[index].pitchDegrees = 0
            monitors[index].widthMeters = widthMeters
            monitors[index].distanceMeters = distanceMeters

            switch layoutMode {
            case .twoScreens:
                let yaw: Float = index == 0 ? -12 : 12
                let lateralOffset: Float = index == 0 ? -(step * 0.5) : (step * 0.5)
                monitors[index].yawDegrees = yaw
                monitors[index].radialAngleDegrees = nil
                monitors[index].lateralOffsetMeters = lateralOffset
            case .threeScreens:
                let sideAngle = max(28, minimumThreeScreenStepDegrees)
                let yaws: [Float] = [-sideAngle, 0, sideAngle]
                let resolvedIndex = min(index, yaws.count - 1)
                monitors[index].yawDegrees = yaws[resolvedIndex]
                monitors[index].radialAngleDegrees = yaws[resolvedIndex]
                monitors[index].lateralOffsetMeters = 0
            }
        }
    }

    func activeMonitorIndex() -> Int? {
        guard let activeMonitorID else {
            return monitors.indices.contains(1) ? 1 : monitors.indices.first
        }
        return monitors.firstIndex(where: { $0.id == activeMonitorID }) ?? (monitors.indices.contains(1) ? 1 : monitors.indices.first)
    }

    func adjustActiveMonitor(yawDelta: Float = 0, pitchDelta: Float = 0, distanceDelta: Float = 0) {
        guard let index = activeMonitorIndex() else {
            return
        }

        monitors[index].yawDegrees += yawDelta
        monitors[index].pitchDegrees = max(-45, min(45, monitors[index].pitchDegrees + pitchDelta))
        monitors[index].distanceMeters = max(1.0, min(4.0, monitors[index].distanceMeters + distanceDelta))
    }
}

extension Float {
    var radians: Float { self * .pi / 180 }
    var degrees: Float { self * 180 / .pi }
}

extension simd_float4x4 {
    static func translation(_ value: simd_float3) -> simd_float4x4 {
        simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(value.x, value.y, value.z, 1)
        )
    }

    static func scale(x: Float, y: Float, z: Float) -> simd_float4x4 {
        simd_float4x4(
            SIMD4<Float>(x, 0, 0, 0),
            SIMD4<Float>(0, y, 0, 0),
            SIMD4<Float>(0, 0, z, 0),
            SIMD4<Float>(0, 0, 0, 1)
        )
    }

    static func rotation(yaw: Float, pitch: Float, roll: Float) -> simd_float4x4 {
        let yawMatrix = simd_float4x4(
            SIMD4<Float>(cosf(yaw), 0, -sinf(yaw), 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(sinf(yaw), 0, cosf(yaw), 0),
            SIMD4<Float>(0, 0, 0, 1)
        )

        let pitchMatrix = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, cosf(pitch), sinf(pitch), 0),
            SIMD4<Float>(0, -sinf(pitch), cosf(pitch), 0),
            SIMD4<Float>(0, 0, 0, 1)
        )

        let rollMatrix = simd_float4x4(
            SIMD4<Float>(cosf(roll), sinf(roll), 0, 0),
            SIMD4<Float>(-sinf(roll), cosf(roll), 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 0, 0, 1)
        )

        return yawMatrix * pitchMatrix * rollMatrix
    }

    static func perspective(fovYRadians: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let yScale = 1 / tanf(fovYRadians * 0.5)
        let xScale = yScale / aspect
        let zRange = far - near
        let zScale = -(far + near) / zRange
        let wzScale = -2 * far * near / zRange

        return simd_float4x4(
            SIMD4<Float>(xScale, 0, 0, 0),
            SIMD4<Float>(0, yScale, 0, 0),
            SIMD4<Float>(0, 0, zScale, -1),
            SIMD4<Float>(0, 0, wzScale, 0)
        )
    }
}
