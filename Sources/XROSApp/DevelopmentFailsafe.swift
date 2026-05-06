import AppKit
import Darwin
import Dispatch
import Foundation
import XRVirtualDisplayBridge

final class DevelopmentFailsafe: @unchecked Sendable {
    private static let defaultTimeout: TimeInterval = 60
    private static let hardExitGracePeriod: TimeInterval = 2

    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "osxr.development-failsafe")
    private var timer: DispatchSourceTimer?
    private var didExpire = false

    private init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    static func configuredFromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DevelopmentFailsafe? {
        let enabled = parseBoolean(environment["OSXR_DEV_FAILSAFE"]) ?? defaultEnabled
        guard enabled else {
            return nil
        }

        let timeout = parseTimeout(environment["OSXR_DEV_FAILSAFE_SECONDS"]) ?? defaultTimeout
        return DevelopmentFailsafe(timeout: timeout)
    }

    private static var defaultEnabled: Bool {
        #if DEBUG
            true
        #else
            Bundle.main.executablePath?.contains("/.build/") == true
        #endif
    }

    func start() {
        queue.async {
            guard self.timer == nil else {
                return
            }

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + .milliseconds(Self.milliseconds(for: self.timeout)),
                leeway: .milliseconds(100)
            )
            timer.setEventHandler { [weak self] in
                self?.expire()
            }
            self.timer = timer
            timer.resume()

            print("[OSXR][Failsafe] dev auto-quit armed for \(Self.format(seconds: self.timeout)).")
        }
    }

    func cancel() {
        queue.async {
            guard !self.didExpire else {
                return
            }

            self.timer?.cancel()
            self.timer = nil
        }
    }

    private func expire() {
        guard !didExpire else {
            return
        }

        didExpire = true
        timer?.cancel()
        timer = nil

        print("[OSXR][Failsafe] dev auto-quit expired after \(Self.format(seconds: timeout)); terminating OSXR.")

        DispatchQueue.main.async {
            XRVirtualDisplayBridgeDestroyAll()
            NSApplication.shared.terminate(nil)
        }

        queue.asyncAfter(deadline: .now() + .milliseconds(Self.milliseconds(for: Self.hardExitGracePeriod))) {
            print("[OSXR][Failsafe] forcing process exit after terminate grace period.")
            XRVirtualDisplayBridgeDestroyAll()
            Darwin._exit(0)
        }
    }

    private static func parseBoolean(_ value: String?) -> Bool? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else {
            return nil
        }

        switch normalized {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    private static func parseTimeout(_ value: String?) -> TimeInterval? {
        guard let value,
              let timeout = TimeInterval(value),
              timeout.isFinite,
              timeout > 0
        else {
            return nil
        }

        return timeout
    }

    private static func milliseconds(for seconds: TimeInterval) -> Int {
        max(Int((seconds * 1_000).rounded()), 1)
    }

    private static func format(seconds: TimeInterval) -> String {
        "\(Int(seconds.rounded()))s"
    }
}
