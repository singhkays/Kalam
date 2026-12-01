import Carbon
@testable import Kalam_test

final class SyntheticHotkeyRegistrar {
    private(set) var attempts: [CarbonHotkeyRegistrar.Chord] = []
    private(set) var active: [CarbonHotkeyRegistrar.Chord: (Bool) -> Void] = [:]
    var blockedKeyCode: UInt16?

    func register(_ chord: CarbonHotkeyRegistrar.Chord, onChange: @escaping (Bool) -> Void) throws -> AnyObject {
        attempts.append(chord)
        guard chord.keyCode != blockedKeyCode, active[chord] == nil else {
            throw CarbonHotkeyRegistrar.Failure(status: OSStatus(eventHotKeyExistsErr))
        }
        active[chord] = onChange
        return Registration { [weak self] in
            self?.active.removeValue(forKey: chord)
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
