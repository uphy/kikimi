import CoreGraphics
import Foundation
import Testing

@testable import Kikimi

// MARK: - FakeReinsertHistoryStore

/// Only `listEntries()` matters: it feeds RL3's fallback when no utterance was confirmed yet.
private actor FakeReinsertHistoryStore: DictationHistoryStoring {
    private let newestFirstTexts: [String]

    init(newestFirstTexts: [String] = []) {
        self.newestFirstTexts = newestFirstTexts
    }

    func beginEntry(startedAt: Date) throws -> DictationHistoryStore.EntryHandle {
        throw ReinsertTestStubError()
    }

    func deleteEntry(id: String) {}

    func finalize(handle: DictationHistoryStore.EntryHandle, entry: DictationHistoryEntry, maxEntries: Int) throws {}

    func listEntries() -> [DictationHistoryStore.ListItem] {
        newestFirstTexts.enumerated().map { index, text in
            DictationHistoryStore.ListItem(
                id: "entry-\(index)",
                recordedAt: Date(),
                finalText: text,
                durationMs: 1_000,
                refineOutcome: "disabled",
                insertOutcome: "inserted",
                llmUsage: nil
            )
        }
    }

    func readEntry(id: String) throws -> DictationHistoryEntry {
        throw ReinsertTestStubError()
    }

    func deleteAll() throws {}
}

private struct ReinsertTestStubError: Error {}

// MARK: - DictationControllerReinsertTests

/// `docs/design/53-dictation-reinsert-last.md` §5.
@Suite("DictationController re-insert last dictation")
@MainActor
struct DictationControllerReinsertTests {
    private func makeController(history: FakeReinsertHistoryStore = FakeReinsertHistoryStore()) -> DictationController {
        let config = DictationConfig(
            enabled: true,
            insertMethod: .unicode,
            micDeviceUID: "",
            language: "",
            refine: false,
            model: "",
            refineTimeoutMs: 3_000
        )
        let controller = DictationController(
            dictationConfigProvider: { config },
            sttConfigProvider: { SttConfig.default },
            watchersDefaultModelProvider: { "claude-haiku-4-5-20251001" },
            glossaryProvider: { [] },
            glossaryCategoriesProvider: { [] },
            dictationGlobalBodyProvider: { "" },
            dictationAppBundleIDsProvider: { [] },
            dictationAppBodyProvider: { _ in "" },
            dictationGlossaryHeaderProvider: { GlossaryRenderer.defaultHeader },
            transcriberFactory: { _ in throw ReinsertTestStubError() },
            batchTranscriberFactory: { _, _ in throw ReinsertTestStubError() },
            historyStore: history,
            liveHUDPanelFactory: { SpyDictationLiveHUD() },
            inserterFactory: { SpyDictationInserter() },
            trailingCaptureDelayMs: 0
        )
        controller.modifierFlagsProvider = { [] }
        controller.setState(.idle)
        return controller
    }

    private func spy(_ controller: DictationController) -> SpyDictationInserter {
        // swiftlint:disable:next force_cast
        controller.inserter as! SpyDictationInserter
    }

    @Test("the last confirmed text is inserted into the current focus with the configured method")
    func insertsLastConfirmedText() async {
        let controller = makeController(history: FakeReinsertHistoryStore(newestFirstTexts: ["older"]))
        controller.lastConfirmedText = "直前の入力"

        let inserted = await controller.reinsertLastText()

        #expect(inserted)
        #expect(spy(controller).performInsertedTexts == ["直前の入力"], "this process's text wins over history")
    }

    @Test("with nothing confirmed yet, the newest history entry is used")
    func fallsBackToNewestHistoryEntry() async {
        let controller = makeController(history: FakeReinsertHistoryStore(newestFirstTexts: ["newest", "older"]))

        let inserted = await controller.reinsertLastText()

        #expect(inserted)
        #expect(spy(controller).performInsertedTexts == ["newest"])
    }

    @Test("with no confirmed text and an empty history, nothing is inserted")
    func emptyHistoryInsertsNothing() async {
        let controller = makeController()

        let inserted = await controller.reinsertLastText()

        #expect(!inserted)
        #expect(spy(controller).performInsertedTexts.isEmpty)
    }

    @Test("a busy controller never re-inserts")
    func busyControllerDoesNothing() async {
        let controller = makeController()
        controller.lastConfirmedText = "text"
        controller.setState(.capturing)

        let inserted = await controller.reinsertLastText()

        #expect(!inserted)
        #expect(spy(controller).performInsertedTexts.isEmpty)
    }

    @Test("held modifiers delay the insert but never block it past the wait limit")
    func heldModifiersAreWaitedOutThenInserted() async {
        let controller = makeController()
        controller.lastConfirmedText = "text"
        controller.modifierFlagsProvider = { [.maskControl, .maskAlternate] }
        controller.reinsertModifierWaitLimit = .milliseconds(100)

        let start = ContinuousClock.now
        let inserted = await controller.reinsertLastText()

        #expect(inserted)
        #expect(ContinuousClock.now - start >= .milliseconds(100))
        #expect(spy(controller).performInsertedTexts == ["text"])
    }
}
