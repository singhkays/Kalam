import Foundation
import AppKit
import HotKey

// MARK: - Global Hotkey (press-to-talk)

final class HotkeyListener {
    private let registerChord: CarbonHotkeyRegistrar.Register
    private var registration: AnyObject?
    private var registeredChord: CarbonHotkeyRegistrar.Chord?
    private var localFlagsMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var activeModifierFlags: NSEvent.ModifierFlags = []
    private var activePreset: KeyCombination?
    /// settings redesign: custom bare-modifier hotkey — active while THIS keyCode is down.
    private var activeCustomModifierKeyCode: UInt16?
    private var isDown = false
    private var lastRelevantFlags: NSEvent.ModifierFlags = []
    private var downSideKeyCodes: Set<UInt16> = []
    var onPTTChanged: ((Bool) -> Void)?
    
    init() {
        let registrar = CarbonHotkeyRegistrar()
        registerChord = registrar.register(_:onChange:)
    }

    init(registerChord: @escaping CarbonHotkeyRegistrar.Register) {
        self.registerChord = registerChord
    }

    func update(configuration: PTTHotkeyConfiguration) throws {
        let safe = configuration.normalized()
        if safe.isUnset {
            clearRegistration()
            return
        }
        if let custom = safe.customChord,
           let flag = KeyChordFormatter.bareModifierFlag(for: custom.keyCode) {
            guard activeCustomModifierKeyCode != custom.keyCode else { return }
            clearRegistration()
            startCustomModifierMonitoring(keyCode: custom.keyCode, flag: flag)
            return
        }
        if safe.customChord == nil, let flags = safe.keyCombination.modifierOnlyFlags {
            guard activePreset != safe.keyCombination else { return }
            clearRegistration()
            startModifierMonitoring(requiredFlags: flags, preset: safe.keyCombination)
            return
        }

        let resolved = safe.resolvedHotkey
        let chord = CarbonHotkeyRegistrar.Chord(
            keyCode: resolved.key.keyCode,
            modifiers: resolved.modifiers.carbonFlags
        )
        guard registeredChord != chord else { return }

        // A rejected chord must leave the previous registration and any held press intact.
        let replacement = try registerChord(chord) { [weak self] isDown in
            guard let self, self.registeredChord == chord else { return }
            self.handleHotkeyChange(isDown: isDown)
        }
        clearRegistration()
        registeredChord = chord
        registration = replacement
    }

    func relinquishRegisteredChord() -> Bool {
        guard registration != nil else { return false }
        clearRegistration()
        return true
    }

    private func clearRegistration() {
        stopModifierMonitoring()
        registeredChord = nil
        registration = nil
        handleHotkeyChange(isDown: false)
    }

    private func handleHotkeyChange(isDown: Bool) {
        guard self.isDown != isDown else { return }
        self.isDown = isDown
        onPTTChanged?(isDown)
    }

    private func startCustomModifierMonitoring(keyCode: UInt16, flag: NSEvent.ModifierFlags) {
        activeModifierFlags = flag
        activePreset = nil
        activeCustomModifierKeyCode = keyCode
        installFlagsMonitors()
    }

    private func startModifierMonitoring(requiredFlags: NSEvent.ModifierFlags, preset: KeyCombination) {
        activeModifierFlags = requiredFlags.intersection([.command, .option, .shift, .control, .function])
        activePreset = preset
        activeCustomModifierKeyCode = nil
        installFlagsMonitors()
    }

    private func installFlagsMonitors() {
        lastRelevantFlags = []
        downSideKeyCodes.removeAll()

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }
    }

    private func stopModifierMonitoring() {
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        activeModifierFlags = []
        activePreset = nil
        activeCustomModifierKeyCode = nil
        lastRelevantFlags = []
        downSideKeyCodes.removeAll()
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard !activeModifierFlags.isEmpty else { return }
        let relevant = event.modifierFlags.intersection([.command, .option, .shift, .control, .function])
        updateSideState(for: event.keyCode, flags: relevant)
        lastRelevantFlags = relevant
        handleHotkeyChange(isDown: isPresetCurrentlyActive(relevantFlags: relevant))
    }

    private static let sideKeyMeta: [UInt16: (flag: NSEvent.ModifierFlags, opposite: UInt16)] = [
        54: (.command, 55), 55: (.command, 54),
        61: (.option, 58),  58: (.option, 61),
        60: (.shift, 56),   56: (.shift, 60),
        62: (.control, 59), 59: (.control, 62)
    ]

    private func updateSideState(for keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        if let meta = Self.sideKeyMeta[keyCode] {
            let becameDown: Bool
            if lastRelevantFlags.contains(meta.flag) != flags.contains(meta.flag) {
                becameDown = flags.contains(meta.flag)
            } else {
                becameDown = !downSideKeyCodes.contains(keyCode)
            }
            if becameDown {
                downSideKeyCodes.insert(keyCode)
            } else {
                downSideKeyCodes.remove(keyCode)
            }
        }
        downSideKeyCodes = downSideKeyCodes.filter { code in
            guard let flag = Self.sideKeyMeta[code]?.flag else { return false }
            return flags.contains(flag)
        }
    }

    private func isPresetCurrentlyActive(relevantFlags: NSEvent.ModifierFlags) -> Bool {
        // settings redesign custom bare modifier: active only while the exact keyCode is down.
        if let customKeyCode = activeCustomModifierKeyCode {
            return downSideKeyCodes.contains(customKeyCode) && relevantFlags == activeModifierFlags
        }

        let rightSideCode: UInt16?
        let expectedFlag: NSEvent.ModifierFlags
        switch activePreset {
        case .rightCommand: (rightSideCode, expectedFlag) = (54, .command)
        case .rightOption:  (rightSideCode, expectedFlag) = (61, .option)
        case .rightShift:   (rightSideCode, expectedFlag) = (60, .shift)
        case .rightControl: (rightSideCode, expectedFlag) = (62, .control)
        case .optionCommand, .controlCommand, .controlOption, .shiftCommand, .optionShift, .controlShift, .notSpecified, nil:
            return relevantFlags == activeModifierFlags
        }
        guard let code = rightSideCode, let opposite = Self.sideKeyMeta[code]?.opposite else {
            return relevantFlags == activeModifierFlags
        }
        return downSideKeyCodes.contains(code)
            && !downSideKeyCodes.contains(opposite)
            && relevantFlags == [expectedFlag]
    }

    deinit {
        stopModifierMonitoring()
    }
}
