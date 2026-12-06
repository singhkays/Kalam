import AppKit
import Foundation

/// Manages the menu-bar recovery items shown only while an undelivered held
/// transcript is resident in memory. Never embeds transcript text in menu titles.
@MainActor
final class HeldTranscriptMenuSection: NSObject {
    let pasteItem: NSMenuItem
    let discardItem: NSMenuItem
    let separatorItem: NSMenuItem

    private let onPaste: () -> Void
    private let onDiscard: () -> Void

    init(onPaste: @escaping () -> Void, onDiscard: @escaping () -> Void) {
        self.onPaste = onPaste
        self.onDiscard = onDiscard
        self.pasteItem = NSMenuItem(title: "Paste Held Transcript", action: nil, keyEquivalent: "")
        self.discardItem = NSMenuItem(title: "Discard Held Transcript", action: nil, keyEquivalent: "")
        self.separatorItem = .separator()
        super.init()

        pasteItem.target = self
        pasteItem.action = #selector(handlePaste)
        discardItem.target = self
        discardItem.action = #selector(handleDiscard)

        update(hasHeldTranscript: false, destinationName: nil)
    }

    func insert(into menu: NSMenu, at index: Int = 0) {
        menu.insertItem(separatorItem, at: index)
        menu.insertItem(discardItem, at: index)
        menu.insertItem(pasteItem, at: index)
    }

    func update(hasHeldTranscript: Bool, destinationName: String?) {
        if hasHeldTranscript {
            if let destinationName, !destinationName.isEmpty {
                pasteItem.title = "Paste Held Transcript to \(destinationName)"
            } else {
                pasteItem.title = "Paste Held Transcript"
            }
            pasteItem.isHidden = false
            pasteItem.isEnabled = true
            discardItem.title = "Discard Held Transcript"
            discardItem.isHidden = false
            discardItem.isEnabled = true
            separatorItem.isHidden = false
        } else {
            pasteItem.title = "Paste Held Transcript"
            pasteItem.isHidden = true
            pasteItem.isEnabled = false
            discardItem.isHidden = true
            discardItem.isEnabled = false
            separatorItem.isHidden = true
        }
    }

    @objc private func handlePaste() {
        onPaste()
    }

    @objc private func handleDiscard() {
        onDiscard()
    }
}
