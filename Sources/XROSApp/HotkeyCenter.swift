import Carbon
import Foundation

@MainActor
final class HotkeyCenter {
    private enum HotkeyAction: UInt32 {
        case quit = 1
        case recalibrate = 2
        case recenter = 3
    }

    private let quit: () -> Void
    private let recalibrate: () -> Void
    private let recenter: () -> Void

    private var eventHandler: EventHandlerRef?
    private var registeredHotKeys: [EventHotKeyRef?] = []

    init(quit: @escaping () -> Void, recalibrate: @escaping () -> Void, recenter: @escaping () -> Void) {
        self.quit = quit
        self.recalibrate = recalibrate
        self.recenter = recenter
    }

    func start() {
        stop()

        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else {
                    return noErr
                }

                let center = Unmanaged<HotkeyCenter>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                center.handle(id: hotKeyID.id)
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandler
        )

        let modifiers = UInt32(cmdKey | shiftKey | optionKey)
        register(keyCode: UInt32(kVK_ANSI_Q), modifiers: modifiers, action: .quit)
        register(keyCode: UInt32(kVK_ANSI_R), modifiers: modifiers, action: .recalibrate)
        register(keyCode: UInt32(kVK_Space), modifiers: modifiers, action: .recenter)
    }

    func stop() {
        for hotKey in registeredHotKeys {
            if let hotKey {
                UnregisterEventHotKey(hotKey)
            }
        }
        registeredHotKeys.removeAll()

        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func register(keyCode: UInt32, modifiers: UInt32, action: HotkeyAction) {
        var reference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(fourCharCode(from: "XROS")), id: action.rawValue)
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &reference)
        registeredHotKeys.append(reference)
    }

    private func handle(id: UInt32) {
        guard let action = HotkeyAction(rawValue: id) else {
            return
        }

        switch action {
        case .quit:
            quit()
        case .recalibrate:
            recalibrate()
        case .recenter:
            recenter()
        }
    }

    private func fourCharCode(from string: String) -> FourCharCode {
        string.utf8.reduce(0) { partialResult, element in
            (partialResult << 8) + FourCharCode(element)
        }
    }
}
