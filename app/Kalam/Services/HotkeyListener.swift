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
    private var leftCommandDown = false
    private var rightCommandDown = false
    private var leftOptionDown = false
    private var rightOptionDown = false
    private var leftShiftDown = false
    private var rightShiftDown = false
    private var leftControlDown = false
    private var rightControlDown = false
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
        lastRelevantFlags = []
        leftCommandDown = false
        rightCommandDown = false
        leftOptionDown = false
        rightOptionDown = false
        leftShiftDown = false
        rightShiftDown = false
        leftControlDown = false
        rightControlDown = false

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }
    }

    private func startModifierMonitoring(requiredFlags: NSEvent.ModifierFlags, preset: KeyCombination) {
        activeModifierFlags = requiredFlags.intersection([.command, .option, .shift, .control, .function])
        activePreset = preset
        activeCustomModifierKeyCode = nil
        lastRelevantFlags = []
        leftCommandDown = false
        rightCommandDown = false
        leftOptionDown = false
        rightOptionDown = false
        leftShiftDown = false
        rightShiftDown = false
        leftControlDown = false
        rightControlDown = false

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
        leftCommandDown = false
        rightCommandDown = false
        leftOptionDown = false
        rightOptionDown = false
        leftShiftDown = false
        rightShiftDown = false
        leftControlDown = false
        rightControlDown = false
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard !activeModifierFlags.isEmpty else { return }
        let relevant = event.modifierFlags.intersection([.command, .option, .shift, .control, .function])
        updateSideState(for: event.keyCode, flags: relevant)
        lastRelevantFlags = relevant
        handleHotkeyChange(isDown: isPresetCurrentlyActive(relevantFlags: relevant))
    }

    private func updateSideState(for keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        switch keyCode {
        case 54:
            rightCommandDown = resolveSideKeyState(current: rightCommandDown, relevantFlag: .command, newFlags: flags)
        case 55:
            leftCommandDown = resolveSideKeyState(current: leftCommandDown, relevantFlag: .command, newFlags: flags)
        case 61:
            rightOptionDown = resolveSideKeyState(current: rightOptionDown, relevantFlag: .option, newFlags: flags)
        case 58:
            leftOptionDown = resolveSideKeyState(current: leftOptionDown, relevantFlag: .option, newFlags: flags)
        case 60:
            rightShiftDown = resolveSideKeyState(current: rightShiftDown, relevantFlag: .shift, newFlags: flags)
        case 56:
            leftShiftDown = resolveSideKeyState(current: leftShiftDown, relevantFlag: .shift, newFlags: flags)
        case 62:
            rightControlDown = resolveSideKeyState(current: rightControlDown, relevantFlag: .control, newFlags: flags)
        case 59:
            leftControlDown = resolveSideKeyState(current: leftControlDown, relevantFlag: .control, newFlags: flags)
        default:
            break
        }

        if !flags.contains(.command) {
            leftCommandDown = false
            rightCommandDown = false
        }
        if !flags.contains(.option) {
            leftOptionDown = false
            rightOptionDown = false
        }
        if !flags.contains(.shift) {
            leftShiftDown = false
            rightShiftDown = false
        }
        if !flags.contains(.control) {
            leftControlDown = false
            rightControlDown = false
        }
    }

    private func resolveSideKeyState(current: Bool, relevantFlag: NSEvent.ModifierFlags, newFlags: NSEvent.ModifierFlags) -> Bool {
        let oldContains = lastRelevantFlags.contains(relevantFlag)
        let newContains = newFlags.contains(relevantFlag)
        if oldContains != newContains {
            return newContains
        }
        return !current
    }

    private func isPresetCurrentlyActive(relevantFlags: NSEvent.ModifierFlags) -> Bool {
        // settings redesign custom bare modifier: active only while the exact keyCode is down.
        if let customKeyCode = activeCustomModifierKeyCode {
            return isSideKeyDown(customKeyCode) && relevantFlags == activeModifierFlags
        }

        guard let activePreset else {
            return relevantFlags == activeModifierFlags
        }

        func matchesExactly(_ expected: NSEvent.ModifierFlags) -> Bool {
            relevantFlags == expected
        }

        switch activePreset {
        case .rightCommand:
            return rightCommandDown && !leftCommandDown && matchesExactly([.command])
        case .rightOption:
            return rightOptionDown && !leftOptionDown && matchesExactly([.option])
        case .rightShift:
            return rightShiftDown && !leftShiftDown && matchesExactly([.shift])
        case .rightControl:
            return rightControlDown && !leftControlDown && matchesExactly([.control])
        case .optionCommand, .controlCommand, .controlOption, .shiftCommand, .optionShift, .controlShift:
            return matchesExactly(activeModifierFlags)
        case .notSpecified:
            return matchesExactly(activeModifierFlags)
        }
    }

    private func isSideKeyDown(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 54: return rightCommandDown
        case 55: return leftCommandDown
        case 61: return rightOptionDown
        case 58: return leftOptionDown
        case 60: return rightShiftDown
        case 56: return leftShiftDown
        case 62: return rightControlDown
        case 59: return leftControlDown
        default: return false
        }
    }

    deinit {
        stopModifierMonitoring()
    }
}
