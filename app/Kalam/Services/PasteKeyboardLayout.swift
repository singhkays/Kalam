import Carbon.HIToolbox
import Foundation

@MainActor
final class PasteKeyboardLayout: NSObject {
    static let shared = PasteKeyboardLayout()

    private(set) var pasteKeyCode = CGKeyCode(kVK_ANSI_V)

    private override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(inputSourceChanged(_:)),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, suspensionBehavior: .deliverImmediately
        )
        refresh()
    }

    // Distributed notifications arrive on the main thread in AppKit applications.
    @objc private func inputSourceChanged(_ notification: Notification) {
        refresh()
    }

    private func refresh() {
        pasteKeyCode = Self.resolve(in: TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue())
    }

    static func resolve(in source: TISInputSource?) -> CGKeyCode {
        let fallback = CGKeyCode(kVK_ANSI_V)
        guard let source,
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return fallback }

        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let keyboardType = UInt32(LMGetKbdType())
        return data.withUnsafeBytes { bytes in
            guard bytes.count >= MemoryLayout<UCKeyboardLayout>.size,
                  let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress
            else { return fallback }

            func producesV(_ keyCode: CGKeyCode) -> Bool {
                var deadKeyState: UInt32 = 0
                var count = 0
                var character: UniChar = 0
                // Command can select a different mapping, as in Dvorak–QWERTY ⌘.
                let status = UCKeyTranslate(
                    layout, keyCode, UInt16(kUCKeyActionDisplay), UInt32(cmdKey >> 8), keyboardType,
                    UInt32(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, 1, &count, &character
                )
                return status == noErr && count == 1 && character == 0x0076
            }

            if producesV(fallback) { return fallback }
            return (0..<128).first(where: producesV) ?? fallback
        }
    }
}
