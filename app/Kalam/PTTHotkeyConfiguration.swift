import Foundation
import AppKit
import HotKey

// MARK: - Activation Mode

enum PTTActivationMode: String, CaseIterable, Identifiable {
    case holdOrToggle = "holdOrToggle"
    case toggle = "toggle"
    case hold = "hold"
    case doubleTap = "doubleTap"
    
    var id: String { rawValue }
    
    var displayName: String {
        switch self {
        case .holdOrToggle: return "Hold or Toggle"
        case .toggle: return "Toggle"
        case .hold: return "Hold"
        case .doubleTap: return "Double Tap"
        }
    }
}

// MARK: - Key Combination

enum KeyCombination: String {
    // Right modifiers (most common PTT keys)
    case rightCommand = "rightCommand"
    case rightOption = "rightOption"
    case rightShift = "rightShift"
    case rightControl = "rightControl"
    
    // Modifier combinations
    case optionCommand = "optionCommand"
    case controlCommand = "controlCommand"
    case controlOption = "controlOption"
    case shiftCommand = "shiftCommand"
    case optionShift = "optionShift"
    case controlShift = "controlShift"
    
    // Special
    case notSpecified = "notSpecified"

    var modifierOnlyFlags: NSEvent.ModifierFlags? {
        switch self {
        case .rightCommand:
            return [.command]
        case .rightOption:
            return [.option]
        case .rightShift:
            return [.shift]
        case .rightControl:
            return [.control]
        case .optionCommand:
            return [.option, .command]
        case .controlCommand:
            return [.control, .command]
        case .controlOption:
            return [.control, .option]
        case .shiftCommand:
            return [.shift, .command]
        case .optionShift:
            return [.option, .shift]
        case .controlShift:
            return [.control, .shift]
        case .notSpecified:
            return nil
        }
    }
    
    var displayName: String {
        switch self {
        case .rightCommand: return "Right ⌘"
        case .rightOption: return "Right ⌥"
        case .rightShift: return "Right ⇧"
        case .rightControl: return "Right ⌃"
        case .optionCommand: return "⌥ + ⌘"
        case .controlCommand: return "⌃ + ⌘"
        case .controlOption: return "⌃ + ⌥"
        case .shiftCommand: return "⇧ + ⌘"
        case .optionShift: return "⌥ + ⇧"
        case .controlShift: return "⌃ + ⇧"
        case .notSpecified: return "Not specified"
        }
    }
    
    /// Maps to the legacy PTTHotkeyKey and modifiers
    var keyMapping: (key: PTTHotkeyKey, command: Bool, shift: Bool, option: Bool, control: Bool) {
        switch self {
        case .rightCommand:
            return (.d, true, false, false, false)
        case .rightOption:
            return (.space, false, false, true, false)
        case .rightShift:
            return (.space, false, true, false, false)
        case .rightControl:
            return (.space, false, false, false, true)
        case .optionCommand:
            return (.d, true, false, true, false)
        case .controlCommand:
            return (.d, true, false, false, true)
        case .shiftCommand:
            return (.d, true, true, false, false)
        case .controlOption:
            return (.space, false, false, true, true)
        case .optionShift:
            return (.space, false, true, true, false)
        case .controlShift:
            return (.space, false, true, false, true)
        case .notSpecified:
            return (.space, false, false, true, false)
        }
    }
    
    /// Creates a KeyCombination from legacy configuration.
    /// Fn alias retired 2026-10-02 (unreliable trigger): legacy F12-with-no-modifiers
    /// (the residue `apply(.fn)` wrote) migrates to the app default.
    static func from(key: PTTHotkeyKey, command: Bool, shift: Bool, option: Bool, control: Bool) -> KeyCombination {
        if key == .f12 && !command && !shift && !option && !control {
            return .rightOption
        }

        // Check for specific combinations
        if key == .space && control && option && !command && !shift {
            return .controlOption
        }
        if key == .space && control && shift && !command && !option {
            return .controlShift
        }
        if key == .space && option && shift && !command && !control {
            return .optionShift
        }
        if key == .d && shift && command && !option && !control {
            return .shiftCommand
        }
        if key == .d && control && command && !option && !shift {
            return .controlCommand
        }
        if key == .d && option && command && !shift && !control {
            return .optionCommand
        }
        
        // Check for right-side modifiers (we can't detect left vs right, so use heuristics)
        if key == .d && command && !shift && !option && !control {
            return .rightCommand
        }
        if key == .space && option && !command && !shift && !control {
            return .rightOption
        }
        if key == .space && shift && !command && !option && !control {
            return .rightShift
        }
        if key == .space && control && !command && !option && !shift {
            return .rightControl
        }
        
        return .notSpecified
    }
}

// MARK: - Legacy Key Enum (kept for backward compatibility)

enum PTTHotkeyKey: String, CaseIterable {
    case a, b, c, d, e, f, g, h, i, j, k, l, m
    case n, o, p, q, r, s, t, u, v, w, x, y, z
    case zero = "0"
    case one = "1"
    case two = "2"
    case three = "3"
    case four = "4"
    case five = "5"
    case six = "6"
    case seven = "7"
    case eight = "8"
    case nine = "9"
    case space
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

    var displayName: String {
        switch self {
        case .space:
            return "Space"
        default:
            return rawValue.uppercased()
        }
    }

    var hotKeyValue: Key {
        Key(carbonKeyCode: UInt32(keyCode))!
    }

    var isFunctionKey: Bool {
        switch self {
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12:
            return true
        default:
            return false
        }
    }

    private static let byKeyCode: [UInt16: PTTHotkeyKey] = Dictionary(
        uniqueKeysWithValues: allCases.map { ($0.keyCode, $0) }
    )

    static func fromKeyCode(_ keyCode: UInt16) -> PTTHotkeyKey? {
        byKeyCode[keyCode]
    }

    /// Reverse of `fromKeyCode` — the ANSI virtual key code for this key (settings redesign custom capture).
    var keyCode: UInt16 {
        switch self {
        case .a: return 0
        case .b: return 11
        case .c: return 8
        case .d: return 2
        case .e: return 14
        case .f: return 3
        case .g: return 5
        case .h: return 4
        case .i: return 34
        case .j: return 38
        case .k: return 40
        case .l: return 37
        case .m: return 46
        case .n: return 45
        case .o: return 31
        case .p: return 35
        case .q: return 12
        case .r: return 15
        case .s: return 1
        case .t: return 17
        case .u: return 32
        case .v: return 9
        case .w: return 13
        case .x: return 7
        case .y: return 16
        case .z: return 6
        case .zero: return 29
        case .one: return 18
        case .two: return 19
        case .three: return 20
        case .four: return 21
        case .five: return 23
        case .six: return 22
        case .seven: return 26
        case .eight: return 28
        case .nine: return 25
        case .space: return 49
        case .f1: return 122
        case .f2: return 120
        case .f3: return 99
        case .f4: return 118
        case .f5: return 96
        case .f6: return 97
        case .f7: return 98
        case .f8: return 100
        case .f9: return 101
        case .f10: return 109
        case .f11: return 103
        case .f12: return 111
        }
    }
}

// MARK: - Configuration

struct PTTHotkeyConfiguration: Equatable {
    static let defaults = PTTHotkeyConfiguration(
        activationMode: .holdOrToggle,
        keyCombination: .rightOption,
        key: .space,
        command: false,
        shift: false,
        option: true,
        control: false
    )

    var activationMode: PTTActivationMode
    var keyCombination: KeyCombination
    
    // Legacy properties (kept for backward compatibility)
    var key: PTTHotkeyKey
    var command: Bool
    var shift: Bool
    var option: Bool
    var control: Bool

    /// Settings redesign: custom captured chord ("Record shortcut…"). When non-nil it wins over
    /// `keyCombination`; selecting a preset clears it. Persisted under pttHotkey.custom* — the
    /// same schema domain, additive keys (no settings-prefixed keys).
    var customChord: KeyChord? = nil

    private static let userDefaultsKeyKey = "pttHotkey.key"
    private static let userDefaultsModifiersKey = "pttHotkey.modifiers"
    private static let userDefaultsActivationModeKey = "pttHotkey.activationMode"
    private static let userDefaultsKeyCombinationKey = "pttHotkey.keyCombination"
    private static let userDefaultsCustomKeyCodeKey = "pttHotkey.customKeyCode"
    private static let userDefaultsCustomModifiersKey = "pttHotkey.customModifiersRaw"
    private static let userDefaultsCustomSideKey = "pttHotkey.customSide"
    private static let userDefaultsCustomDisplayVerboseKey = "pttHotkey.customDisplayVerbose"
    private static let userDefaultsCustomDisplayCompactKey = "pttHotkey.customDisplayCompact"

    var hasAnyModifier: Bool {
        command || shift || option || control
    }

    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if command { flags.insert(.command) }
        if shift { flags.insert(.shift) }
        if option { flags.insert(.option) }
        if control { flags.insert(.control) }
        return flags
    }

    var resolvedHotkey: (key: PTTHotkeyKey, modifiers: NSEvent.ModifierFlags) {
        let safe = normalized()
        if let custom = safe.customChord, let key = PTTHotkeyKey.fromKeyCode(custom.keyCode) {
            return (key, NSEvent.ModifierFlags(rawValue: custom.modifiersRaw))
        }
        return (safe.key, safe.modifierFlags)
    }

    func normalized() -> PTTHotkeyConfiguration {
        var resolved = self

        if let custom = resolved.customChord {
            let modifiers = NSEvent.ModifierFlags(rawValue: custom.modifiersRaw)
            if KeyChordFormatter.accepts(keyCode: custom.keyCode, modifiers: modifiers) {
                return resolved
            }
            resolved.customChord = nil
        }

        if resolved.keyCombination != .notSpecified {
            resolved.syncLegacyFields(from: resolved.keyCombination)
        }

        // HotKey supports plain function keys. For non-function keys require at least one modifier.
        let allowsNoModifier = resolved.key.isFunctionKey
        guard resolved.hasAnyModifier || allowsNoModifier else {
            var fallback = resolved
            fallback.command = true
            return fallback
        }
        return resolved
    }

    private mutating func syncLegacyFields(from combination: KeyCombination) {
        let mapping = combination.keyMapping
        key = mapping.key
        command = mapping.command
        shift = mapping.shift
        option = mapping.option
        control = mapping.control
    }

    mutating func apply(keyCombination: KeyCombination) {
        self.keyCombination = keyCombination
        if keyCombination != .notSpecified {
            syncLegacyFields(from: keyCombination)
        }
    }

    var isUnset: Bool {
        customChord == nil && keyCombination == .notSpecified
    }

    var resolvedChord: KeyChord? {
        if let custom = customChord { return custom }
        guard keyCombination != .notSpecified,
              let preset = HotkeyPreset.allCases.first(where: { $0.liveCombination == keyCombination })
        else { return nil }
        return preset.makeChord()
    }

    mutating func selectShortcut(_ chord: KeyChord?) {
        if let chord, let preset = HotkeyPreset.preset(matching: chord), let combination = preset.liveCombination {
            apply(keyCombination: combination)
            customChord = nil
        } else {
            keyCombination = .notSpecified
            customChord = chord
        }
    }

    var displayString: String {
        let c = normalized()
        if let custom = c.customChord {
            return custom.displayVerbose
        }
        if c.isUnset {
            return KeyCombination.notSpecified.displayName
        }
        if c.keyCombination != .notSpecified {
            return c.keyCombination.displayName
        }

        var parts: [String] = []
        if c.control { parts.append("^") }
        if c.option { parts.append("⌥") }
        if c.shift { parts.append("⇧") }
        if c.command { parts.append("⌘") }
        parts.append(c.key.displayName)
        return parts.joined(separator: " ")
    }

    private static func legacyModifiers(from value: Any?) -> NSEvent.ModifierFlags? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let raw = UInt(exactly: number) else { return nil }
        let flags = NSEvent.ModifierFlags(rawValue: raw)
        return flags.isSubset(of: [.command, .shift, .option, .control]) ? flags : nil
    }

    static func load(from defaults: UserDefaults = .standard) -> PTTHotkeyConfiguration {
        // Load activation mode
        let activationModeRaw = defaults.string(forKey: userDefaultsActivationModeKey)
        let activationMode = activationModeRaw.flatMap(PTTActivationMode.init(rawValue:)) ?? Self.defaults.activationMode
        
        let storedCombo = defaults.object(forKey: userDefaultsKeyCombinationKey)
        let storedKey = defaults.object(forKey: userDefaultsKeyKey)
        let storedModifiers = defaults.object(forKey: userDefaultsModifiersKey)
        let legacyKey = (storedKey as? String).flatMap(PTTHotkeyKey.init(rawValue:))
        let legacyFlags = legacyModifiers(from: storedModifiers)

        // settings redesign: custom captured chord (additive keys — absent = preset-only).
        var customChord: KeyChord?
        if let storedCode = defaults.object(forKey: Self.userDefaultsCustomKeyCodeKey) as? NSNumber,
           let keyCode = UInt16(exactly: storedCode) {
            let modifiersRaw = (defaults.object(forKey: Self.userDefaultsCustomModifiersKey) as? NSNumber)?.uintValue ?? 0
            let side = defaults.string(forKey: Self.userDefaultsCustomSideKey).flatMap(KeySide.init(rawValue:)) ?? .either
            let verbose = defaults.string(forKey: Self.userDefaultsCustomDisplayVerboseKey) ?? ""
            let compact = defaults.string(forKey: Self.userDefaultsCustomDisplayCompactKey) ?? ""
            customChord = KeyChord(
                keyCode: keyCode,
                modifiersRaw: modifiersRaw,
                side: side,
                displayVerbose: verbose,
                displayCompact: compact
            )
        }

        // Only infer a shortcut from a complete legacy pair. Missing fields must
        // never borrow Space or Option from the fresh-install default.
        let combination: KeyCombination
        if let storedCombo {
            combination = (storedCombo as? String).flatMap(KeyCombination.init(rawValue:)) ?? .notSpecified
        } else if let legacyKey, let legacyFlags {
            combination = KeyCombination.from(
                key: legacyKey,
                command: legacyFlags.contains(.command),
                shift: legacyFlags.contains(.shift),
                option: legacyFlags.contains(.option),
                control: legacyFlags.contains(.control)
            )
            if combination == .notSpecified, customChord == nil {
                customChord = KeyChordFormatter.chord(key: legacyKey, modifiers: legacyFlags)
            }
        } else {
            combination = storedKey == nil && storedModifiers == nil ? Self.defaults.keyCombination : .notSpecified
        }

        let flags = legacyFlags ?? Self.defaults.modifierFlags
        let loaded = PTTHotkeyConfiguration(
            activationMode: activationMode,
            keyCombination: combination,
            key: legacyKey ?? Self.defaults.key,
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control),
            customChord: customChord
        )
        return loaded.normalized()
    }

    func save(to defaults: UserDefaults = .standard) {
        let safe = normalized()
        defaults.set(safe.activationMode.rawValue, forKey: Self.userDefaultsActivationModeKey)
        defaults.set(safe.keyCombination.rawValue, forKey: Self.userDefaultsKeyCombinationKey)
        defaults.set(safe.key.rawValue, forKey: Self.userDefaultsKeyKey)
        defaults.set(safe.modifierFlags.rawValue, forKey: Self.userDefaultsModifiersKey)
        if let custom = safe.customChord {
            defaults.set(Int(custom.keyCode), forKey: Self.userDefaultsCustomKeyCodeKey)
            defaults.set(custom.modifiersRaw, forKey: Self.userDefaultsCustomModifiersKey)
            defaults.set(custom.side.rawValue, forKey: Self.userDefaultsCustomSideKey)
            defaults.set(custom.displayVerbose, forKey: Self.userDefaultsCustomDisplayVerboseKey)
            defaults.set(custom.displayCompact, forKey: Self.userDefaultsCustomDisplayCompactKey)
        } else {
            defaults.removeObject(forKey: Self.userDefaultsCustomKeyCodeKey)
            defaults.removeObject(forKey: Self.userDefaultsCustomModifiersKey)
            defaults.removeObject(forKey: Self.userDefaultsCustomSideKey)
            defaults.removeObject(forKey: Self.userDefaultsCustomDisplayVerboseKey)
            defaults.removeObject(forKey: Self.userDefaultsCustomDisplayCompactKey)
        }
    }
}

extension Notification.Name {
    static let pttHotkeyConfigurationDidChange = Notification.Name("pttHotkeyConfigurationDidChange")
}
