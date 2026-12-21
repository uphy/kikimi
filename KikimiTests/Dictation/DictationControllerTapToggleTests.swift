import Foundation
import Testing

@testable import Kikimi

// MARK: - FakeTapToggleHistoryStore

/// Nothing is recorded: these tests only look at state transitions, and the tail's discard path
/// just needs a store that does not touch disk.
private actor FakeTapToggleHistoryStore: DictationHistoryStoring {
    func beginEntry(startedAt: Date) throws -> DictationHistoryStore.EntryHandle {
        throw TapToggleTestStubError()
    }

    func deleteEntry(id: String) {}

    func finalize(handle: DictationHistoryStore.EntryHandle, entry: DictationHistoryEntry, maxEntries: Int) throws {}

    func listEntries() -> [DictationHistoryStore.ListItem] { [] }

    func readEntry(id: String) throws -> DictationHistoryEntry {
        throw TapToggleTestStubError()
    }

    func deleteAll() throws {}
}

private struct TapToggleTestStubError: Error {}

// MARK: - DictationControllerTapToggleTests

/// `docs/design/54-dictation-tap-to-toggle.md` §5. Capture is set up with `simulateCapturing`
/// (no real mic or hotkey) and `hotkeyDownAt` is placed to model a short or long press.
@Suite("DictationController tap-to-toggle")
@MainActor
struct DictationControllerTapToggleTests {
    private func makeController(tapToToggle: Bool = true) -> DictationController {
        let config = DictationConfig(
            enabled: true,
            insertMethod: .unicode,
            micDeviceUID: "",
            language: "",
            tapToToggle: tapToToggle,
            refine: false,
            model: "",
            refineTimeoutMs: 3_000
        )
        return DictationController(
            dictationConfigProvider: { config },
            sttConfigProvider: { SttConfig.default },
            watchersDefaultModelProvider: { "claude-haiku-4-5-20251001" },
            glossaryProvider: { [] },
            glossaryCategoriesProvider: { [] },
            dictationGlobalBodyProvider: { "" },
            dictationAppBundleIDsProvider: { [] },
            dictationAppBodyProvider: { _ in "" },
            dictationGlossaryHeaderProvider: { GlossaryRenderer.defaultHeader },
            transcriberFactory: { _ in throw TapToggleTestStubError() },
            batchTranscriberFactory: { _, _ in throw TapToggleTestStubError() },
            historyStore: FakeTapToggleHistoryStore(),
            liveHUDPanelFactory: { SpyDictationLiveHUD() },
            inserterFactory: { SpyDictationInserter() },
            trailingCaptureDelayMs: 0
        )
    }

    private func startCapture(_ controller: DictationController, heldFor held: Duration) {
        controller.simulateCapturing(transcriber: nil, capturedTarget: nil)
        controller.hotkeyDownAt = ContinuousClock.now - held
    }

    @Test("a short press keeps capturing, and the next press ends it on key-down")
    func shortPressLatchesThenNextPressEnds() {
        let controller = makeController()
        startCapture(controller, heldFor: .milliseconds(50))

        controller.handleHotkeyUp()
        #expect(controller.state == .capturing, "a tap must not end the capture")
        #expect(controller.isCaptureLatched)

        controller.handleHotkeyDown()
        #expect(controller.state != .capturing, "the second press ends the capture on key-down")
        #expect(!controller.isCaptureLatched)

        // That press's own key-up is dropped instead of being read as a new gesture.
        controller.handleHotkeyUp()
        #expect(!controller.swallowNextHotkeyUp)
    }

    @Test("a long press still ends the capture at key-up")
    func longPressEndsAtKeyUp() {
        let controller = makeController()
        startCapture(controller, heldFor: .seconds(1))

        controller.handleHotkeyUp()

        #expect(controller.state != .capturing)
        #expect(!controller.isCaptureLatched)
    }

    @Test("with tap_to_toggle off, a short press ends the capture at key-up as before")
    func toggleOffKeepsHoldToTalk() {
        let controller = makeController(tapToToggle: false)
        startCapture(controller, heldFor: .milliseconds(50))

        controller.handleHotkeyUp()

        #expect(controller.state != .capturing)
        #expect(!controller.isCaptureLatched)
    }

    @Test("a capture started without a recorded key-down keeps the hold-to-talk path")
    func missingKeyDownInstantEndsAtKeyUp() {
        let controller = makeController()
        controller.simulateCapturing(transcriber: nil, capturedTarget: nil)

        controller.handleHotkeyUp()

        #expect(controller.state != .capturing)
    }
}
