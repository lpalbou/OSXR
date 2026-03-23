import CoreGraphics
import CoreMedia
import Foundation
import Metal
import ScreenCaptureKit

enum ScreenCaptureCoordinatorError: LocalizedError {
    case permissionDenied
    case textureCacheUnavailable
    case displaysUnavailable([CGDirectDisplayID])
    case streamStartFailed(CGDirectDisplayID, String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required to capture the virtual displays."
        case .textureCacheUnavailable:
            return "Failed to create a Metal texture cache for ScreenCaptureKit."
        case .displaysUnavailable:
            return "The virtual displays are not ready for capture yet."
        case .streamStartFailed(let displayID, let message):
            return "Failed to start capture for display \(displayID): \(message)"
        }
    }
}

final class ScreenCaptureCoordinator: @unchecked Sendable {
    private struct CapturedFrame {
        let backing: CVMetalTexture
        let texture: MTLTexture
    }

    private let device: MTLDevice
    private let textureCache: CVMetalTextureCache
    private let lock = NSLock()
    private var streams: [CGDirectDisplayID: SCStream] = [:]
    private var outputs: [CGDirectDisplayID: DisplayStreamOutput] = [:]
    private var frames: [CGDirectDisplayID: CapturedFrame] = [:]

    init(device: MTLDevice) throws {
        self.device = device

        var cache: CVMetalTextureCache?
        let result = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard result == kCVReturnSuccess, let cache else {
            throw ScreenCaptureCoordinatorError.textureCacheUnavailable
        }

        textureCache = cache
    }

    func startCapturing(displayIDs: [CGDirectDisplayID]) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureCoordinatorError.permissionDenied
        }

        let shareableContent = try await waitForShareableContent(for: displayIDs)

        for displayID in displayIDs {
            guard let display = shareableContent.displays.first(where: { $0.displayID == displayID }) else {
                continue
            }

            let filter = SCContentFilter(
                display: display,
                excludingApplications: [],
                exceptingWindows: []
            )

            let configuration = SCStreamConfiguration()
            configuration.width = Int(CGDisplayPixelsWide(displayID))
            configuration.height = Int(CGDisplayPixelsHigh(displayID))
            configuration.showsCursor = true
            configuration.queueDepth = 5
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.pixelFormat = kCVPixelFormatType_32BGRA

            let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
            let output = DisplayStreamOutput(displayID: displayID, coordinator: self)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "com.xros.capture.\(displayID)"))
            streams[displayID] = stream
            outputs[displayID] = output
            do {
                try await stream.startCapture()
            } catch {
                throw ScreenCaptureCoordinatorError.streamStartFailed(displayID, error.localizedDescription)
            }
        }
    }

    func stop() {
        let streams = Array(self.streams.values)
        self.streams.removeAll()
        self.outputs.removeAll()
        lock.lock()
        frames.removeAll()
        lock.unlock()

        for stream in streams {
            stream.stopCapture { _ in }
        }
    }

    func latestTexture(for displayID: CGDirectDisplayID) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return frames[displayID]?.texture
    }

    fileprivate func pushFrame(displayID: CGDirectDisplayID, sampleBuffer: CMSampleBuffer) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)

        var backingTexture: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            imageBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &backingTexture
        )

        guard result == kCVReturnSuccess,
              let backingTexture,
              let texture = CVMetalTextureGetTexture(backingTexture)
        else {
            return
        }

        lock.lock()
        frames[displayID] = CapturedFrame(backing: backingTexture, texture: texture)
        lock.unlock()
    }

    private func waitForShareableContent(for displayIDs: [CGDirectDisplayID]) async throws -> SCShareableContent {
        var latest = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        for _ in 0 ..< 30 {
            let availableIDs = Set(latest.displays.map(\.displayID))
            if Set(displayIDs).isSubset(of: availableIDs) {
                return latest
            }

            try await Task.sleep(nanoseconds: 250_000_000)
            latest = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        let missingIDs = displayIDs.filter { displayID in
            !latest.displays.contains(where: { $0.displayID == displayID })
        }
        throw ScreenCaptureCoordinatorError.displaysUnavailable(missingIDs)
    }
}

private final class DisplayStreamOutput: NSObject, SCStreamOutput {
    let displayID: CGDirectDisplayID
    unowned let coordinator: ScreenCaptureCoordinator

    init(displayID: CGDirectDisplayID, coordinator: ScreenCaptureCoordinator) {
        self.displayID = displayID
        self.coordinator = coordinator
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen else {
            return
        }
        coordinator.pushFrame(displayID: displayID, sampleBuffer: sampleBuffer)
    }
}
