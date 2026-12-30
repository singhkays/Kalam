import AppKit
import HotKey

/// Maps NSEvent → KeyChord (settings redesign: real formatter — the stub's placeholder tables are gone).
/// Accepts the registered bare modifiers and key chords over the live
/// allowlist. Letters, digits, and Space require a modifier.
/// Escape (53) is handled by the caller (cancel). Unstable keys return nil → reject flash.
enum KeyChordFormatter {
    static let chordModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]

    private static let modifierMeta: [UInt16: (flag: NSEvent.ModifierFlags, side: KeySide, symbol: String, name: String)] = [
        54: (.command, .right, "⌘", "Command"), 55: (.command, .left, "⌘", "Command"),
        61: (.option,  .right, "⌥", "Option"),  58: (.option,  .left, "⌥", "Option"),
        62: (.control, .right, "⌃", "Control"), 59: (.control, .left, "⌃", "Control"),
        60: (.shift,   .right, "⇧", "Shift"),
    ]

    /// The bare-modifier allowlist matches HotkeyListener's registration.
    static func bareModifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        modifierMeta[keyCode]?.flag
    }

    static func accepts(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        bareModifierFlag(for: keyCode) != nil || registrableKey(for: keyCode, modifiers: modifiers) != nil
    }

    private static func registrableKey(for keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> PTTHotkeyKey? {
        // HotKey drops flags such as Fn and Caps Lock when it registers a Carbon chord.
        guard let key = PTTHotkeyKey.fromKeyCode(keyCode),
              key.isFunctionKey || modifiers.carbonFlags != 0 else { return nil }
        return key
    }

    static func chord(key: PTTHotkeyKey, modifiers: NSEvent.ModifierFlags) -> KeyChord? {
        let mods = modifiers.intersection(chordModifiers)
        guard registrableKey(for: key.keyCode, modifiers: mods) != nil else { return nil }
        let keyName = key.displayName
        let symbolPrefix = modifierParts(mods, symbols: true).joined(separator: " + ")
        let wordPrefix = modifierParts(mods, symbols: false).joined(separator: " + ")
        let compact = symbolPrefix.isEmpty ? keyName : "\(symbolPrefix) \(keyName)"
        let verbose = wordPrefix.isEmpty ? keyName : "\(wordPrefix) + \(keyName)"
        return KeyChord(
            keyCode: key.keyCode,
            modifiersRaw: mods.rawValue,
            side: .either,
            displayVerbose: verbose,
            displayCompact: compact
        )
    }

    static func chord(from event: NSEvent) -> KeyChord? {
        let code = event.keyCode
        guard code != 53 else { return nil } // Escape — caller cancels capture
        let mods = event.modifierFlags.intersection(chordModifiers)

        if let meta = modifierMeta[code] {
            let sideWord = meta.side == .right ? "Right" : "Left"
            return KeyChord(
                keyCode: code,
                modifiersRaw: mods.rawValue,
                side: meta.side,
                displayVerbose: "\(sideWord) \(meta.name)",
                displayCompact: "\(sideWord) \(meta.symbol)"
            )
        }

        guard let pttKey = registrableKey(for: code, modifiers: mods) else { return nil }

        let keyName: String
        if pttKey.isFunctionKey {
            keyName = pttKey.displayName
        } else if pttKey == .space {
            keyName = "Space"
        } else {
            keyName = event.charactersIgnoringModifiers?.uppercased() ?? pttKey.displayName
        }
        let symbolPrefix = modifierParts(mods, symbols: true).joined(separator: " + ")
        let wordPrefix = modifierParts(mods, symbols: false).joined(separator: " + ")
        let compact = symbolPrefix.isEmpty ? keyName : "\(symbolPrefix) \(keyName)"
        let verbose = wordPrefix.isEmpty ? keyName : "\(wordPrefix) + \(keyName)"
        return KeyChord(
            keyCode: code,
            modifiersRaw: mods.rawValue,
            side: .either,
            displayVerbose: verbose,
            displayCompact: compact
        )
    }

    /// Modifier parts in the mockup's catalogue order (⌃ ⌥ ⇧ ⌘).
    private static func modifierParts(_ mods: NSEvent.ModifierFlags, symbols: Bool) -> [String] {
        let order: [(NSEvent.ModifierFlags, String, String)] = [
            (.control, "⌃", "Control"),
            (.option, "⌥", "Option"),
            (.shift, "⇧", "Shift"),
            (.command, "⌘", "Command"),
        ]
        return order.compactMap { mods.contains($0.0) ? (symbols ? $0.1 : $0.2) : nil }
    }
}

/// Interprets the same event sequence for Settings and onboarding.
struct ShortcutCapture {
    enum Result: Equatable {
        case waiting
        case reject
        case cancel
        case commit(KeyChord)
    }

    static let eventMask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]

    private var finished = false
    private var heldModifiers: NSEvent.ModifierFlags = []
    private var pendingModifier: KeyChord?

    mutating func handle(_ event: NSEvent) -> Result {
        guard !finished else { return .waiting }
        if event.type == .flagsChanged { return handleModifierChange(event) }
        guard event.type == .keyDown else { return .waiting }
        pendingModifier = nil
        if event.keyCode == 53 {
            finished = true
            return .cancel
        }
        if let chord = KeyChordFormatter.chord(from: event) {
            finished = true
            return .commit(chord)
        }
        return .reject
    }

    private mutating func handleModifierChange(_ event: NSEvent) -> Result {
        let previous = heldModifiers
        heldModifiers = event.modifierFlags.intersection(KeyChordFormatter.chordModifiers)
        let candidate = pendingModifier
        pendingModifier = nil

        guard let flag = KeyChordFormatter.bareModifierFlag(for: event.keyCode) else {
            return .reject
        }
        if let candidate, candidate.keyCode == event.keyCode, heldModifiers.isEmpty {
            finished = true
            return .commit(candidate)
        }

        // Use the press event for the modifier mask and side. A keyDown or
        // another modifier change invalidates this lone-modifier candidate.
        if previous.isEmpty, heldModifiers == flag {
            pendingModifier = KeyChordFormatter.chord(from: event)
        }
        return .waiting
    }

}
