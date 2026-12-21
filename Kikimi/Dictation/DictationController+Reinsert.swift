import CoreGraphics
import Foundation

// MARK: - Re-insert the last dictation (design 53)

/// `docs/design/53-dictation-reinsert-last.md`: a second hotkey that puts the last confirmed
/// dictation into whatever holds focus now, for utterances the focus swallowed without
/// `FrontmostGuard` noticing.
extension DictationController {
    /// The modifier keys whose release RL4 waits for.
    static let reinsertBlockingModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// The `dictationReinsertLast` key-up handler (RL2/RL5).
    func handleReinsertLastHotkey() {
        guard state == .idle else {
            logger.debug("re-insert hotkey ignored: dictation is busy (\(String(describing: self.state), privacy: .public))")
            return
        }
        Task { [weak self] in
            _ = await self?.reinsertLastText()
        }
    }

    /// Picks the text (RL3), waits for the shortcut's modifiers to be released (RL4), then inserts
    /// into the current focus without a `FrontmostGuard` check (RL2). Returns whether it inserted.
    @discardableResult
    func reinsertLastText() async -> Bool {
        guard let text = await textToReinsert() else {
            logger.info("re-insert hotkey: nothing to insert yet")
            return false
        }
        await waitForModifierRelease()
        // A dictation may have started during the wait; never paste over a live capture.
        guard state == .idle else { return false }
        inserter.performInsert(text, method: dictationConfigProvider().insertMethod)
        logger.info("re-inserted the last dictation (\(text.count, privacy: .public) chars)")
        return true
    }

    /// RL3: this process's last confirmed text, else the newest history entry.
    private func textToReinsert() async -> String? {
        if let lastConfirmedText, !lastConfirmedText.isEmpty {
            return lastConfirmedText
        }
        let newest = await historyStore.listEntries().first?.finalText
        guard let newest, !newest.isEmpty else { return nil }
        return newest
    }

    /// RL4: a synthesized `⌘V` sent while the shortcut's `⌃⌥` are still held reaches the target as
    /// a different chord, so wait (bounded) until they are up.
    private func waitForModifierRelease() async {
        let deadline = ContinuousClock.now + reinsertModifierWaitLimit
        while ContinuousClock.now < deadline {
            if modifierFlagsProvider().isDisjoint(with: Self.reinsertBlockingModifiers) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        logger.debug("re-insert hotkey: modifiers still held after the wait limit, inserting anyway")
    }
}
