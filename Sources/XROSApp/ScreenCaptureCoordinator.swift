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

    private struct PreparedStream {
        let displayID: CGDirectDisplayID
        let stream: SCStream
        let output: DisplayStreamOutput
    }

    private let device: MTLDevice
    private let textureCache: CVMetalTextureCache
    private let frameLock = NSLock()
    private let streamLock = NSLock()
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
        let requestedDisplayIDs = Array(Set(displayIDs)).sorted()
        guard !requestedDisplayIDs.isEmpty else {
            await stopAndWait()
            return
        }

        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureCoordinatorError.permissionDenied
        }

        let shareableContent = try await waitForShareableContent(for: requestedDisplayIDs)
        let preparedStreams = try requestedDisplayIDs.map { displayID in
            try prepareStream(for: displayID, using: shareableContent)
        }

        let previousStreams = takeActiveStreams()
        clearFrames()
        await stop(streams: previousStreams)

        var startedStreams: [SCStream] = []
        for preparedStream in preparedStreams {
            do {
                try await preparedStream.stream.startCapture()
                startedStreams.append(preparedStream.stream)
            } catch {
                await stop(streams: startedStreams + [preparedStream.stream])
                throw ScreenCaptureCoordinatorError.streamStartFailed(
                    preparedStream.displayID,
                    error.localizedDescription
                )
            }
        }

        install(preparedStreams)
    }

    func stop() {
        let streams = takeActiveStreams()
        clearFrames()

        for stream in streams {
            stream.stopCapture { _ in }
        }
    }

    func stopAndWait() async {
        let streams = takeActiveStreams()
        clearFrames()
        await stop(streams: streams)
    }

    func latestTexture(for displayID: CGDirectDisplayID) -> MTLTexture? {
        frameLock.lock()
        defer { frameLock.unlock() }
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

        frameLock.lock()
        frames[displayID] = CapturedFrame(backing: backingTexture, texture: texture)
        frameLock.unlock()
    }

    private func waitForShareableContent(for displayIDs: [CGDirectDisplayID]) async throws -> SCShareableContent {
        var latest = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        for _ in 0 ..< 40 {
            let availableIDs = Set(latest.displays.map(\.displayID))
            if Set(displayIDs).isSubset(of: availableIDs) {
                return latest
            }

            try await Task.sleep(nanoseconds: 100_000_000)
            latest = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        let missingIDs = displayIDs.filter { displayID in
            !latest.displays.contains(where: { $0.displayID == displayID })
        }
        throw ScreenCaptureCoordinatorError.displaysUnavailable(missingIDs)
    }

    private func prepareStream(
        for displayID: CGDirectDisplayID,
        using shareableContent: SCShareableContent
    ) throws -> PreparedStream {
        guard let display = shareableContent.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureCoordinatorError.displaysUnavailable([displayID])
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
        configuration.queueDepth = 3
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA

        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        let output = DisplayStreamOutput(displayID: displayID, coordinator: self)
        try stream.addStreamOutput(
            output,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "com.xros.capture.\(displayID)")
        )
        return PreparedStream(displayID: displayID, stream: stream, output: output)
    }

    private func takeActiveStreams() -> [SCStream] {
        streamLock.lock()
        defer { streamLock.unlock() }

        let streams = Array(self.streams.values)
        self.streams.removeAll()
        outputs.removeAll()
        return streams
    }

    private func install(_ preparedStreams: [PreparedStream]) {
        streamLock.lock()
        defer { streamLock.unlock() }

        streams = Dictionary(uniqueKeysWithValues: preparedStreams.map { ($0.displayID, $0.stream) })
        outputs = Dictionary(uniqueKeysWithValues: preparedStreams.map { ($0.displayID, $0.output) })
    }

    private func clearFrames() {
        frameLock.lock()
        frames.removeAll()
        frameLock.unlock()
    }

    private func stop(streams: [SCStream]) async {
        guard !streams.isEmpty else {
            return
        }

        for stream in streams {
            await stop(stream: stream)
        }
    }

    private func stop(stream: SCStream) async {
        await withCheckedContinuation { continuation in
            stream.stopCapture { _ in
                continuation.resume()
            }
        }
    }
}

private final class DisplayStreamOutput: NSObject, SCStreamOutput {
    let displayID: CGDirectDisplayID
    weak var coordinator: ScreenCaptureCoordinator?

    init(displayID: CGDirectDisplayID, coordinator: ScreenCaptureCoordinator) {
        self.displayID = displayID
        self.coordinator = coordinator
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen else {
            return
        }
        coordinator?.pushFrame(displayID: displayID, sampleBuffer: sampleBuffer)
    }
}
