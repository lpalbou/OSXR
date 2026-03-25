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
    var curvatureDegrees: Float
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
            SIMD4<Float>(basis.right.x, basis.right.y, basis.right.z, 0),
            SIMD4<Float>(basis.up.x, basis.up.y, basis.up.z, 0),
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
    case size35 = 35
    case size45 = 45
    case size55 = 55
    case size65 = 65
    case size75 = 75
    case size85 = 85
    case size95 = 95
    case size105 = 105
    case size115 = 115
    case size125 = 125
    case size135 = 135
    case size145 = 145
    case size155 = 155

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
    case distance60 = 60
    case distance80 = 80
    case distance100 = 100
    case distance120 = 120
    case distance140 = 140
    case distance160 = 160
    case distance180 = 180
    case distance200 = 200
    case distance220 = 220
    case distance240 = 240
    case distance260 = 260
    case distance280 = 280
    case distance300 = 300

    var meters: Float {
        Float(rawValue) / 100
    }

    var menuTitle: String {
        String(format: "%.2fm", meters)
    }
}

enum WorkspaceAnglePreset: Int, CaseIterable {
    case angle0 = 0
    case angle10 = 10
    case angle20 = 20
    case angle30 = 30
    case angle40 = 40
    case angle50 = 50
    case angle60 = 60
    case angle70 = 70
    case angle80 = 80
    case angle90 = 90

    var degrees: Float {
        Float(rawValue)
    }

    var menuTitle: String {
        "\(rawValue)°"
    }
}

enum WorkspaceCurvePreset: Int, CaseIterable {
    case curve0 = 0
    case curve5 = 5
    case curve10 = 10
    case curve15 = 15
    case curve20 = 20
    case curve25 = 25
    case curve30 = 30
    case curve35 = 35
    case curve40 = 40
    case curve45 = 45

    var degrees: Float {
        Float(rawValue)
    }

    var menuTitle: String {
        "\(rawValue)°"
    }
}

final class SceneState {
    var monitors: [MonitorSurface] = []
    var activeMonitorID: CGDirectDisplayID?
    var statusMessage: String = "Booting XR workspace..."
    var layoutMode: WorkspaceLayoutMode = .threeScreens
    var screenSizePreset: WorkspaceScreenSizePreset = .size55
    var screenDistancePreset: WorkspaceScreenDistancePreset = .distance200
    var anglePreset: WorkspaceAnglePreset = .angle30
    var curvePreset: WorkspaceCurvePreset = .curve15
    private let minimalVisibleGapMeters: Float = 0.004

    func resetLayout() {
        let widthMeters = screenSizePreset.widthMeters
        let baseDistanceMeters = screenDistancePreset.meters
        let adjacentAngleDegrees = max(anglePreset.degrees, 0)
        let curveDegrees = curvePreset.degrees
        let curveRadians = curveDegrees.radians
        let referencePixelWidth = Float(max(monitors.first?.pixelSize.width ?? 1920, 1))
        let metersPerPixel = widthMeters / referencePixelWidth
        let angleGapPixels: Float = adjacentAngleDegrees < 20 ? 0 : (adjacentAngleDegrees / 2) + 10
        let curveGapPixels: Float = curveDegrees * 0.5
        let interScreenGapMeters = minimalVisibleGapMeters + metersPerPixel * (angleGapPixels + curveGapPixels)

        let screenEdge = Self.panelEdgeMetrics(widthMeters: widthMeters, curvatureRadians: curveRadians)

        for index in monitors.indices {
            monitors[index].pitchDegrees = 0
            monitors[index].widthMeters = widthMeters
            monitors[index].distanceMeters = baseDistanceMeters
            monitors[index].curvatureDegrees = curveDegrees

            switch layoutMode {
            case .twoScreens:
                let halfAngle = adjacentAngleDegrees * 0.5
                let resolvedIndex = min(index, 1)
                let yawDegrees: Float = resolvedIndex == 0 ? -halfAngle : halfAngle
                let center = Self.twoScreenCenterPosition(
                    isLeft: resolvedIndex == 0,
                    baseDistanceMeters: baseDistanceMeters,
                    gapMeters: interScreenGapMeters,
                    edge: screenEdge,
                    yawDegrees: yawDegrees
                )
                monitors[index].yawDegrees = yawDegrees
                monitors[index].radialAngleDegrees = nil
                monitors[index].distanceMeters = -center.z
                monitors[index].lateralOffsetMeters = center.x
            case .threeScreens:
                let resolvedIndex = min(index, 2)
                let yawDegrees: Float
                let center: simd_float3

                switch resolvedIndex {
                case 0:
                    yawDegrees = -adjacentAngleDegrees
                    center = Self.sideScreenCenterPosition(
                        isLeft: true,
                        baseDistanceMeters: baseDistanceMeters,
                        gapMeters: interScreenGapMeters,
                        centerEdge: screenEdge,
                        sideEdge: screenEdge,
                        yawDegrees: yawDegrees
                    )
                case 1:
                    yawDegrees = 0
                    center = simd_float3(0, 0, -baseDistanceMeters)
                default:
                    yawDegrees = adjacentAngleDegrees
                    center = Self.sideScreenCenterPosition(
                        isLeft: false,
                        baseDistanceMeters: baseDistanceMeters,
                        gapMeters: interScreenGapMeters,
                        centerEdge: screenEdge,
                        sideEdge: screenEdge,
                        yawDegrees: yawDegrees
                    )
                }

                monitors[index].yawDegrees = yawDegrees
                monitors[index].radialAngleDegrees = nil
                monitors[index].distanceMeters = -center.z
                monitors[index].lateralOffsetMeters = center.x
            }
        }
    }

    private static func panelEdgeMetrics(widthMeters: Float, curvatureRadians: Float) -> (x: Float, z: Float) {
        guard abs(curvatureRadians) > 0.0001 else {
            return (widthMeters * 0.5, 0)
        }

        let radius = widthMeters / abs(curvatureRadians)
        let halfTheta = abs(curvatureRadians) * 0.5
        return (
            x: sinf(halfTheta) * radius,
            z: (1 - cosf(halfTheta)) * radius
        )
    }

    private static func twoScreenCenterPosition(
        isLeft: Bool,
        baseDistanceMeters: Float,
        gapMeters: Float,
        edge: (x: Float, z: Float),
        yawDegrees: Float
    ) -> simd_float3 {
        let seamX = (gapMeters * 0.5) * (isLeft ? -1 : 1)
        let seamZ = -baseDistanceMeters + edge.z
        return panelCenterPositionForInnerEdge(
            seamX: seamX,
            seamZ: seamZ,
            innerEdgeX: isLeft ? edge.x : -edge.x,
            innerEdgeZ: edge.z,
            yawDegrees: yawDegrees
        )
    }

    private static func sideScreenCenterPosition(
        isLeft: Bool,
        baseDistanceMeters: Float,
        gapMeters: Float,
        centerEdge: (x: Float, z: Float),
        sideEdge: (x: Float, z: Float),
        yawDegrees: Float
    ) -> simd_float3 {
        let seamX = (centerEdge.x + gapMeters) * (isLeft ? -1 : 1)
        let seamZ = -baseDistanceMeters + centerEdge.z
        return panelCenterPositionForInnerEdge(
            seamX: seamX,
            seamZ: seamZ,
            innerEdgeX: isLeft ? sideEdge.x : -sideEdge.x,
            innerEdgeZ: sideEdge.z,
            yawDegrees: yawDegrees
        )
    }

    private static func panelCenterPositionForInnerEdge(
        seamX: Float,
        seamZ: Float,
        innerEdgeX: Float,
        innerEdgeZ: Float,
        yawDegrees: Float
    ) -> simd_float3 {
        let yawRadians = yawDegrees.radians
        let normal = simd_float3(-sinf(yawRadians), 0, cosf(yawRadians))
        let right = simd_float3(cosf(yawRadians), 0, sinf(yawRadians))
        let seamOffset = right * innerEdgeX + normal * innerEdgeZ
        return simd_float3(seamX - seamOffset.x, 0, seamZ - seamOffset.z)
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
