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

final class XREALIMUClient: @unchecked Sendable {
    private static let header = Data([0x28, 0x36, 0x00, 0x00, 0x00, 0x80])
    private static let footer = Data([
        0x00, 0x00, 0x00, 0xcf, 0xf7, 0x53, 0xe3, 0xa5, 0x9b, 0x00, 0x00,
        0xdb, 0x34, 0xb6, 0xd7, 0x82, 0xde, 0x1b, 0x43,
    ])
    private static let sensorMarker = Data([0x00, 0x40, 0x1f, 0x00, 0x00, 0x40])

    var onSample: ((IMUSample) -> Void)?
    var onStatus: ((IMUConnectionStatus) -> Void)?

    private let queue = DispatchQueue(label: "com.xros.imu-client")
    private var connection: NWConnection?
    private var buffer = Data()
    private var isRunning = false

    func start() {
        queue.async {
            guard !self.isRunning else {
                return
            }
            self.isRunning = true
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.isRunning = false
            self.connection?.cancel()
            self.connection = nil
            self.buffer.removeAll(keepingCapacity: false)
            self.onStatus?(.disconnected("XREAL IMU stopped."))
        }
    }

    private func connect() {
        onStatus?(.connecting)

        let connection = NWConnection(
            host: NWEndpoint.Host("169.254.2.1"),
            port: NWEndpoint.Port(integerLiteral: 52998),
            using: .tcp
        )

        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                return
            }

            switch state {
            case .ready:
                self.onStatus?(.connected)
                self.receiveLoop()
            case .failed(let error):
                self.scheduleReconnect(message: self.userFacingMessage(prefix: "XREAL IMU failed", detail: error.localizedDescription))
            case .cancelled:
                if self.isRunning {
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

            guard let footerRange = buffer.range(of: Self.footer, options: [], in: headerRange.upperBound ..< buffer.endIndex) else {
                trimBufferIfNeeded()
                return
            }

            let message = buffer.subdata(in: buffer.startIndex ..< footerRange.upperBound)
            buffer.removeSubrange(buffer.startIndex ..< footerRange.upperBound)

            if let sample = decode(message: message) {
                onSample?(sample)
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

    private func decode(message: Data) -> IMUSample? {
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

        let values = stride(from: 0, to: 24, by: 4).map { offset in
            littleEndianFloat(from: payload, offset: offset)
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

    private func scheduleReconnect(message: String) {
        connection?.cancel()
        connection = nil
        buffer.removeAll(keepingCapacity: false)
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
            return "XREAL IMU is unreachable at 169.254.2.1. Enable the glasses network link or Ethernet developer option, then wait for auto-reconnect."
        }
        return "\(prefix): \(detail)"
    }
}
