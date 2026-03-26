import Foundation
import Network

enum IMUConnectionStatus: Sendable {
    case connecting
    case connected
    case reconnecting(String)
    case disconnected(String)

    var message: String {
        switch self {
        case .connecting:
            return "Connecting to XREAL One Pro IMU..."
        case .connected:
            return "Connected to XREAL One Pro IMU."
        case .reconnecting(let text):
            return text
        case .disconnected(let text):
            return text
        }
    }

    var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }
}

private struct IMUConnectionTarget: Sendable {
    let host: String
    let port: UInt16
}

private enum IMUStreamFormat: Sendable {
    case autodetect
    case legacyFooterFramed
    case fixedFrame134
}

private enum IMUParseResult {
    case sample(IMUSample, IMUStreamFormat)
    case consumed(IMUStreamFormat?)
    case needMoreData
}

final class XREALIMUClient: @unchecked Sendable {
    private static let header = Data([0x28, 0x36, 0x00, 0x00, 0x00, 0x80])
    private static let footer = Data([
        0x00, 0x00, 0x00, 0xcf, 0xf7, 0x53, 0xe3, 0xa5, 0x9b, 0x00, 0x00,
        0xdb, 0x34, 0xb6, 0xd7, 0x82, 0xde, 0x1b, 0x43,
    ])
    private static let sensorMarker = Data([0x00, 0x40, 0x1f, 0x00, 0x00, 0x40])
    private static let connectionTargets = [
        IMUConnectionTarget(host: "169.254.2.1", port: 52998),
        IMUConnectionTarget(host: "169.254.1.1", port: 52998),
    ]
    private static let fixedFrameLength = 134
    private static let fixedMessageTypeOffset = 28
    private static let fixedPayloadOffset = 34
    private static let fixedPayloadLength = 24
    private static let imuMessageType = UInt32(11)
    private static let probeTimeout: TimeInterval = 1.5

    var onSample: ((IMUSample) -> Void)?
    var onStatus: ((IMUConnectionStatus) -> Void)?

    private let queue = DispatchQueue(label: "com.xros.imu-client")
    private var connection: NWConnection?
    private var buffer = Data()
    private var isRunning = false
    private var currentTargetIndex = 0
    private var streamFormat: IMUStreamFormat = .autodetect
    private var validSampleCount = 0
    private var probeWorkItem: DispatchWorkItem?

    func start() {
        queue.async {
            guard !self.isRunning else {
                return
            }
            self.isRunning = true
            self.currentTargetIndex = 0
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.isRunning = false
            self.probeWorkItem?.cancel()
            self.probeWorkItem = nil
            self.connection?.cancel()
            self.connection = nil
            self.buffer.removeAll(keepingCapacity: false)
            self.streamFormat = .autodetect
            self.validSampleCount = 0
            self.onStatus?(.disconnected("XREAL IMU stopped."))
        }
    }

    private func connect() {
        onStatus?(.connecting)

        let target = Self.connectionTargets[currentTargetIndex]
        let connection = NWConnection(
            host: NWEndpoint.Host(target.host),
            port: NWEndpoint.Port(integerLiteral: target.port),
            using: .tcp
        )

        streamFormat = .autodetect
        validSampleCount = 0
        buffer.removeAll(keepingCapacity: false)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                return
            }

            switch state {
            case .ready:
                self.onStatus?(.connected)
                self.scheduleProbeFallback()
                self.receiveLoop()
            case .failed(let error):
                self.rotateTarget()
                self.scheduleReconnect(message: self.userFacingMessage(prefix: "XREAL IMU failed", detail: error.localizedDescription))
            case .cancelled:
                if self.isRunning {
                    self.rotateTarget()
                    self.scheduleReconnect(message: "XREAL IMU cancelled. Reconnecting...")
                }
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func receiveLoop() {
        guard let connection else {
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }

            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.parseBufferedMessages()
            }

            if let error {
                self.scheduleReconnect(message: self.userFacingMessage(prefix: "XREAL IMU receive error", detail: error.localizedDescription))
                return
            }

            if isComplete {
                self.scheduleReconnect(message: "XREAL IMU link closed. Reconnecting...")
                return
            }

            self.receiveLoop()
        }
    }

    private func parseBufferedMessages() {
        while let headerRange = buffer.range(of: Self.header) {
            if headerRange.lowerBound > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex ..< headerRange.lowerBound)
            }

            let result: IMUParseResult
            switch streamFormat {
            case .autodetect:
                result = parseAutodetectedMessage()
            case .legacyFooterFramed:
                result = parseLegacyMessage()
            case .fixedFrame134:
                result = parseFixedFrame()
            }

            switch result {
            case .sample(let sample, let detectedFormat):
                if streamFormat == .autodetect {
                    streamFormat = detectedFormat
                }
                validSampleCount += 1
                probeWorkItem?.cancel()
                probeWorkItem = nil
                onSample?(sample)
            case .consumed(let detectedFormat):
                if streamFormat == .autodetect, let detectedFormat {
                    streamFormat = detectedFormat
                }
            case .needMoreData:
                trimBufferIfNeeded()
                return
            }
        }

        trimBufferIfNeeded()
    }

    private func trimBufferIfNeeded() {
        let maxBytes = 512 * 1024
        if buffer.count > maxBytes {
            buffer = Data(buffer.suffix(64 * 1024))
        }
    }

    private func parseAutodetectedMessage() -> IMUParseResult {
        if let footerRange = buffer.range(
            of: Self.footer,
            options: [],
            in: Self.header.count ..< buffer.endIndex
        ) {
            return consumeLegacyMessage(footerRange: footerRange)
        }

        return parseFixedFrame()
    }

    private func parseLegacyMessage() -> IMUParseResult {
        guard let footerRange = buffer.range(
            of: Self.footer,
            options: [],
            in: Self.header.count ..< buffer.endIndex
        ) else {
            return .needMoreData
        }

        return consumeLegacyMessage(footerRange: footerRange)
    }

    private func consumeLegacyMessage(footerRange: Range<Data.Index>) -> IMUParseResult {
        let message = buffer.subdata(in: buffer.startIndex ..< footerRange.upperBound)
        buffer.removeSubrange(buffer.startIndex ..< footerRange.upperBound)

        if let sample = decodeLegacy(message: message) {
            return .sample(sample, .legacyFooterFramed)
        }

        return .consumed(.legacyFooterFramed)
    }

    private func parseFixedFrame() -> IMUParseResult {
        guard buffer.count >= Self.fixedFrameLength else {
            return .needMoreData
        }

        let frame = buffer.subdata(in: buffer.startIndex ..< (buffer.startIndex + Self.fixedFrameLength))
        buffer.removeSubrange(buffer.startIndex ..< (buffer.startIndex + Self.fixedFrameLength))

        if let sample = decodeFixedFrame(frame: frame) {
            return .sample(sample, .fixedFrame134)
        }

        return .consumed(.fixedFrame134)
    }

    private func decodeLegacy(message: Data) -> IMUSample? {
        let frontTrim = Self.header.count + 8
        let backTrim = Self.footer.count + 31
        guard message.count > frontTrim + backTrim else {
            return nil
        }

        let body = message.subdata(in: frontTrim ..< (message.count - backTrim))
        guard Data(body.suffix(Self.sensorMarker.count)) == Self.sensorMarker else {
            return nil
        }

        guard body.count > 20 + 26 else {
            return nil
        }

        let payload = body.subdata(in: 20 ..< (body.count - 26))
        guard payload.count >= 24 else {
            return nil
        }

        let values = decodeSixFloats(from: payload, offset: 0)
        return sample(from: values)
    }

    private func decodeFixedFrame(frame: Data) -> IMUSample? {
        guard frame.count >= Self.fixedFrameLength else {
            return nil
        }

        let messageTypeRaw = littleEndianUInt32(from: frame, offset: Self.fixedMessageTypeOffset)
        let messageType = messageTypeRaw >> 16
        guard messageType == Self.imuMessageType else {
            return nil
        }

        let values = decodeSixFloats(from: frame, offset: Self.fixedPayloadOffset)
        return sample(from: values)
    }

    private func decodeSixFloats(from data: Data, offset: Int) -> [Float] {
        stride(from: 0, to: Self.fixedPayloadLength, by: 4).map { delta in
            littleEndianFloat(from: data, offset: offset + delta)
        }
    }

    private func sample(from values: [Float]) -> IMUSample? {
        guard values.count >= 6, values.allSatisfy(\.isFinite) else {
            return nil
        }

        let accelMagnitude = sqrt(values[3] * values[3] + values[4] * values[4] + values[5] * values[5])
        guard accelMagnitude > 1, accelMagnitude < 20 else {
            return nil
        }

        return IMUSample(
            timestamp: Date(),
            gx: Double(values[0]),
            gy: Double(values[1]),
            gz: Double(values[2]),
            ax: Double(values[5]),
            ay: Double(values[4]),
            az: Double(values[3])
        )
    }

    private func littleEndianFloat(from data: Data, offset: Int) -> Float {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { rawBuffer in
            data.copyBytes(to: rawBuffer, from: offset ..< (offset + 4))
        }
        return Float(bitPattern: UInt32(littleEndian: value))
    }

    private func littleEndianUInt32(from data: Data, offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { rawBuffer in
            data.copyBytes(to: rawBuffer, from: offset ..< (offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    private func scheduleProbeFallback() {
        probeWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, self.validSampleCount == 0 else {
                return
            }

            self.rotateTarget()
            self.scheduleReconnect(message: "XREAL IMU stream probe failed. Trying alternate firmware endpoint...")
        }

        probeWorkItem = workItem
        queue.asyncAfter(deadline: .now() + Self.probeTimeout, execute: workItem)
    }

    private func rotateTarget() {
        currentTargetIndex = (currentTargetIndex + 1) % Self.connectionTargets.count
    }

    private func scheduleReconnect(message: String) {
        probeWorkItem?.cancel()
        probeWorkItem = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll(keepingCapacity: false)
        streamFormat = .autodetect
        validSampleCount = 0
        onStatus?(.reconnecting(message))

        guard isRunning else {
            return
        }

        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isRunning else {
                return
            }
            self.connect()
        }
    }

    private func userFacingMessage(prefix: String, detail: String) -> String {
        if detail.localizedCaseInsensitiveContains("No route to host") {
            let endpoints = Self.connectionTargets.map { "\($0.host):\($0.port)" }.joined(separator: " or ")
            return "XREAL IMU is unreachable at \(endpoints). Enable the glasses network link or Ethernet developer option, then wait for auto-reconnect."
        }
        return "\(prefix): \(detail)"
    }
}
