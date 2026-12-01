import Carbon

/// Owns Carbon's event handler and gives each successful registration a lifetime token.
final class CarbonHotkeyRegistrar {
    struct Chord: Hashable {
        let keyCode: UInt16
        let modifiers: UInt32
    }

    struct Failure: Error {
        let status: OSStatus
    }

    typealias Register = (Chord, @escaping (Bool) -> Void) throws -> AnyObject

    private static let signature: OSType = 0x4B614C4D // KaLM
    private var eventHandler: EventHandlerRef?
    private var callbacks: [UInt32: (Bool) -> Void] = [:]
    private var nextID: UInt32 = 0

    func register(_ chord: Chord, onChange: @escaping (Bool) -> Void) throws -> AnyObject {
        let target = GetEventDispatcherTarget()
        try installEventHandler(on: target)
        nextID &+= 1
        let id = nextID

        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(chord.keyCode),
            chord.modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            target,
            UInt32(kEventHotKeyExclusive),
            &reference
        )
        guard status == noErr, let reference else {
            throw Failure(status: status == noErr ? OSStatus(internalComponentErr) : status)
        }

        callbacks[id] = onChange
        return Registration {
            _ = UnregisterEventHotKey(reference)
            self.callbacks.removeValue(forKey: id)
        }
    }

    private func installEventHandler(on target: EventTargetRef?) throws {
        guard eventHandler == nil else { return }
        let eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]

        let status = InstallEventHandler(
            target,
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                let registrar = Unmanaged<CarbonHotkeyRegistrar>.fromOpaque(context).takeUnretainedValue()
                return registrar.handle(event)
            },
            eventTypes.count,
            eventTypes,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
        guard status == noErr, eventHandler != nil else {
            throw Failure(status: status == noErr ? OSStatus(internalComponentErr) : status)
        }
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var hotkeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotkeyID
        )
        guard status == noErr, hotkeyID.signature == Self.signature,
              let callback = callbacks[hotkeyID.id]
        else { return OSStatus(eventNotHandledErr) }

        callback(GetEventKind(event) == UInt32(kEventHotKeyPressed))
        return noErr
    }

    deinit {
        if let eventHandler {
            _ = RemoveEventHandler(eventHandler)
        }
    }

    private final class Registration {
        private let cancel: () -> Void

        init(cancel: @escaping () -> Void) {
            self.cancel = cancel
        }

        deinit {
            cancel()
        }
    }
}
