import Foundation
import Testing

@testable import Kikimi

/// `docs/design/55-summary-speaker-names.md`: the names diarization resolved must reach the summary
/// prompts, and must be written back over placeholders. Every name here is made up.
@Suite("Summary speaker names")
struct SummarySpeakerNamesTests {
    /// Records every request and answers from `responses` by `stubKey`.
    private actor RecordingLLM: LLMCompleting {
        private(set) var requests: [LLMRequest] = []
        private let responses: [String: String]

        init(responses: [String: String]) {
            self.responses = responses
        }

        func complete<T: Decodable & Sendable>(_ request: LLMRequest) async throws -> LLMResult<T> {
            let raw = try await completeRaw(request)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return LLMResult(value: try decoder.decode(T.self, from: raw.value), usage: .zero)
        }

        func completeRaw(_ request: LLMRequest) async throws -> LLMResult<Data> {
            requests.append(request)
            guard let json = responses[request.stubKey ?? ""] else {
                throw LLMClientError.missingStructuredOutput(raw: "no response")
            }
            return LLMResult(value: Data(json.utf8), usage: .zero)
        }
    }

    private static let emptyFinal = #"{"overview":"概要","decisions":[],"action_items":[]}"#

    /// mic 0-1s, then system segments at 1-2s (spk_1, "tanuki"), 2-3s (spk_2, unnamed), 3-4s (nobody).
    @MainActor
    private func makeSession() async throws -> (handle: SessionHandle, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SummarySpeakerNamesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let handle = SessionHandle(directoryURL: directory, meta: MeetingWorkspaceViewModel.placeholderMeta(sessionId: "test"))
        for (index, source) in [AudioSourceKind.mic, .system, .system, .system].enumerated() {
            _ = try await handle.appendTranscriptSegment(
                source: source, startMs: index * 1_000, endMs: (index + 1) * 1_000, text: "発言\(index)", confidence: 1
            )
        }
        try await handle.appendDiarizationTurn(DiarizationTurn(slot: "spk_1", startMs: 1_000, endMs: 2_000))
        try await handle.appendDiarizationTurn(DiarizationTurn(slot: "spk_2", startMs: 2_000, endMs: 3_000))
        try await handle.updateSpeakerAssignments { $0.applyRename(slot: "spk_1", displayName: "tanuki", globalSpeakerId: nil) }
        return (handle, directory)
    }

    private func makeUpdater(
        _ session: (handle: SessionHandle, directory: URL), llm: RecordingLLM, diarization: DiarizationConfig = .default
    ) -> SummaryUpdater {
        SummaryUpdater(
            sessionHandle: session.handle,
            llm: llm,
            voiceprintStore: VoiceprintStore(fileURL: session.directory.appendingPathComponent("voiceprints.json")),
            promptBodyProvider: { PromptSpec.spec(for: $0).defaultBody },
            diarization: diarization,
            glossaryBlock: { "GLOSSARY-BLOCK" }
        )
    }

    @Test("incremental, regeneration and final prompts all tag lines with the resolved speaker and carry the glossary")
    func promptsCarrySpeakerNamesAndGlossary() async throws {
        let session = try await makeSession()
        let llm = RecordingLLM(responses: ["summary_patch": "{}", "summary_final": Self.emptyFinal])
        let updater = makeUpdater(session, llm: llm)

        await updater.updateNow(reason: .manual)
        await updater.regenerateFromScratch()
        await updater.runFinalPass()

        let requests = await llm.requests
        #expect(requests.map(\.stubKey) == ["summary_patch", "summary_patch", "summary_final"])
        for request in requests {
            #expect(request.user.contains("(mic): 発言0"))
            #expect(request.user.contains("(tanuki): 発言1"))
            #expect(request.user.contains("(Speaker 2): 発言2"))
            #expect(request.user.contains("(system): 発言3"))
            #expect(request.system.contains("【人名の扱い】"))
            #expect(request.system.hasSuffix("GLOSSARY-BLOCK"))
        }
    }

    @Test("with diarization disabled every line keeps its channel label")
    func disabledDiarizationKeepsChannelLabels() async throws {
        let session = try await makeSession()
        let llm = RecordingLLM(responses: ["summary_patch": "{}"])
        var diarization = DiarizationConfig.default
        diarization.enabled = false

        await makeUpdater(session, llm: llm, diarization: diarization).updateNow(reason: .manual)

        let user = try #require(await llm.requests.first?.user)
        #expect(user.contains("(system): 発言1"))
        #expect(!user.contains("tanuki"))
    }

    @Test("a topic written before its speaker was named gets the name at the final pass")
    func finalPassResolvesEarlierPlaceholders() async throws {
        let session = try await makeSession()
        let patch = #"{"participants_add":["tanuki","Speaker 2"],"topics_add":[{"id":"tp_001","heading":"進捗","body":"- Speaker 2 の報告","source_seg_ids":[]}]}"#
        let llm = RecordingLLM(responses: ["summary_patch": patch, "summary_final": Self.emptyFinal])
        let updater = makeUpdater(session, llm: llm)

        await updater.updateNow(reason: .manual)
        let before = try #require(try await session.handle.readJSON(.summaryState, as: SummaryState.self))
        #expect(before.participants == ["tanuki"])
        #expect(before.topics.first?.body == "- Speaker 2 の報告")

        try await session.handle.updateSpeakerAssignments { $0.applyRename(slot: "spk_2", displayName: "kitsune", globalSpeakerId: nil) }
        await updater.runFinalPass()

        let after = try #require(try await session.handle.readJSON(.summaryState, as: SummaryState.self))
        #expect(after.topics.first?.body == "- kitsune の報告")
    }

    @Test("placeholder replacement covers every text field, matches whole numbers, and leaves unnamed slots alone")
    func placeholderReplacement() {
        var assignments = SpeakerAssignments()
        assignments.applyRename(slot: "spk_1", displayName: "tanuki", globalSpeakerId: nil)
        let labels = SessionSpeakerLabels(turns: [], assignments: assignments, speakerNames: [:], enabled: true)
        var state = SummaryState.empty
        state.title = "Speaker 1 の相談"
        state.overview = "Speaker 1 と Speaker 12"
        state.decisions = [.init(id: "dc_001", text: "Speaker 1 が決める", sourceSegIds: [])]
        state.actionItems = [.init(id: "ai_001", task: "Speaker 1 に渡す", assignee: "Speaker 1", due: nil, status: .open, sourceSegIds: [])]
        state.topics = [.init(id: "tp_001", heading: "Speaker 1", body: "Speaker 1", sourceSegIds: [])]

        resolveSpeakerPlaceholders(in: &state, labels: labels)

        #expect(state.title == "tanuki の相談")
        #expect(state.overview == "tanuki と Speaker 12")
        #expect(state.decisions[0].text == "tanuki が決める")
        #expect(state.actionItems[0].task == "tanuki に渡す")
        #expect(state.actionItems[0].assignee == "tanuki")
        #expect(state.topics[0].heading == "tanuki")
        #expect(state.topics[0].body == "tanuki")
    }

    @Test("the recorder is written as the configured self name")
    func selfNameReachesPrompt() {
        #expect(SummaryPromptBuilder.systemPrompt(policyBody: "", selfName: "usagi").contains("「usagi」"))
    }
}
