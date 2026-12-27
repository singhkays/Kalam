import Foundation

public struct TextCleanupConfiguration: Equatable, Codable, Sendable {
    public static let defaults = TextCleanupConfiguration(
        enabled: true,
        removeFillers: true,
        backtrack: true,
        listFormatting: true,
        punctuation: true
    )

    public var enabled: Bool
    public var removeFillers: Bool
    public var backtrack: Bool
    public var listFormatting: Bool
    public var punctuation: Bool
    /// Preference only. The model must also pass verification before use.
    public var hexCleanupEnabled: Bool

    public init(
        enabled: Bool,
        removeFillers: Bool,
        backtrack: Bool,
        listFormatting: Bool,
        punctuation: Bool,
        hexCleanupEnabled: Bool = true
    ) {
        self.enabled = enabled
        self.removeFillers = removeFillers
        self.backtrack = backtrack
        self.listFormatting = listFormatting
        self.punctuation = punctuation
        self.hexCleanupEnabled = hexCleanupEnabled
    }

    private enum Keys {
        static let enabled = "textCleanup.enabled"
        static let removeFillers = "textCleanup.removeFillers"
        static let backtrack = "textCleanup.backtrack"
        static let listFormatting = "textCleanup.listFormatting"
        static let punctuation = "textCleanup.punctuation"
        static let hexCleanupEnabled = "textCleanup.hexCleanupEnabled"
    }

    public static func load(from defaults: UserDefaults = .standard) -> TextCleanupConfiguration {
        TextCleanupConfiguration(
            enabled: bool(forKey: Keys.enabled, defaults: defaults, fallback: Self.defaults.enabled),
            removeFillers: bool(forKey: Keys.removeFillers, defaults: defaults, fallback: Self.defaults.removeFillers),
            backtrack: bool(forKey: Keys.backtrack, defaults: defaults, fallback: Self.defaults.backtrack),
            listFormatting: bool(forKey: Keys.listFormatting, defaults: defaults, fallback: Self.defaults.listFormatting),
            punctuation: bool(forKey: Keys.punctuation, defaults: defaults, fallback: Self.defaults.punctuation),
            hexCleanupEnabled: bool(forKey: Keys.hexCleanupEnabled, defaults: defaults, fallback: Self.defaults.hexCleanupEnabled)
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Keys.enabled)
        defaults.set(removeFillers, forKey: Keys.removeFillers)
        defaults.set(backtrack, forKey: Keys.backtrack)
        defaults.set(listFormatting, forKey: Keys.listFormatting)
        defaults.set(punctuation, forKey: Keys.punctuation)
        defaults.set(hexCleanupEnabled, forKey: Keys.hexCleanupEnabled)
    }

    private static func bool(forKey key: String, defaults: UserDefaults, fallback: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.bool(forKey: key)
    }
}
