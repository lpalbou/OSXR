import CoreGraphics
import Foundation

@MainActor
final class DisplayObserver {
    var onChange: (() -> Void)?

    init() {
        CGDisplayRegisterReconfigurationCallback(
            displayObserverCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(
            displayObserverCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }
}

private func displayObserverCallback(
    displayID _: CGDirectDisplayID,
    flags _: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else {
        return
    }

    let observer = Unmanaged<DisplayObserver>.fromOpaque(userInfo).takeUnretainedValue()
    Task { @MainActor in
        observer.onChange?()
    }
}
