import Foundation
import OSLog

/// Registers a shortcut before committing it to the user's settings.
@MainActor
final class HotkeyRegistrationController {
    private let listener: HotkeyListener
    private let defaults: UserDefaults
    private var isRelaunching = false
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "Hotkey")

    private(set) var activeConfiguration: PTTHotkeyConfiguration?
    private(set) var registrationError: String?
    var onChange: ((_ configurationChanged: Bool) -> Void)?

    var configuration: PTTHotkeyConfiguration {
        PTTHotkeyConfiguration.load(from: defaults)
    }

    var onPTTChanged: ((Bool) -> Void)? {
        get { listener.onPTTChanged }
        set { listener.onPTTChanged = newValue }
    }

    init(defaults: UserDefaults = .standard, listener: HotkeyListener = HotkeyListener()) {
        self.defaults = defaults
        self.listener = listener
    }

    func start() {
        _ = apply(configuration, persist: false)
    }

    @discardableResult
    func update(configuration: PTTHotkeyConfiguration) -> Bool {
        guard !isRelaunching else { return false }
        return apply(configuration, persist: true)
    }

    /// The old process still runs when Launch Services starts the replacement.
    /// Give up our exclusive chord before the replacement tries to register it.
    func prepareForRelaunch() -> Bool {
        guard !isRelaunching else { return false }
        isRelaunching = true
        if listener.relinquishRegisteredChord() {
            activeConfiguration = nil
        }
        return true
    }

    func restoreAfterFailedRelaunch() {
        isRelaunching = false
        start()
    }

    private func apply(_ proposed: PTTHotkeyConfiguration, persist: Bool) -> Bool {
        let configuration = proposed.normalized()
        do {
            try listener.update(configuration: configuration)
        } catch {
            if let failure = error as? CarbonHotkeyRegistrar.Failure {
                logger.error("Global shortcut registration failed with status \(failure.status, privacy: .public)")
            }
            registrationError = "Kalam couldn’t register \(configuration.displayString). Choose a different shortcut."
            onChange?(false)
            NotificationCenter.default.post(name: .pttHotkeyConfigurationDidChange, object: self)
            return false
        }

        if persist {
            configuration.save(to: defaults)
        }
        let nextActive: PTTHotkeyConfiguration? = configuration.isUnset ? nil : configuration
        let changed = nextActive != activeConfiguration
        activeConfiguration = nextActive
        registrationError = nil
        onChange?(changed)
        NotificationCenter.default.post(name: .pttHotkeyConfigurationDidChange, object: self)
        return true
    }
}
