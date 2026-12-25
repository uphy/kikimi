import Foundation

// MARK: - DictationController gesture handling (§4)

/// The hotkey key-down/key-up gesture half of `DictationController`'s wiring, split out of
/// `DictationController.swift` once the dictation word-drop fixes (trailing capture grace period,
/// concurrent history-entry creation, mic-preparing HUD phase) pushed that file past SwiftLint's
/// 600-line file-length limit -- the same reason `DictationController+History.swift` and
/// `DictationController+Refine.swift` exist. Same `@MainActor` type, only the file boundary
/// changed (which is why the stored properties these methods consume are `internal` on the main
/// declaration).
extension DictationController {
    /// User-facing notifications (`UNUserNotificationCenter`) were dropped after D1 shipped: the
    /// cases they covered (warm-not-finished, misfire-guard stash) are hard to trigger on demand
    /// for hand verification, so their delivery was never actually confirmed. Every refusal/abort
    /// path below logs instead -- `docs/design/25-dictation-mode.md` §3.3/§8/R5 note this.
    func handleHotkeyDown() {
        // design 54 TT3: the press that ends a latched capture acts on key-down, so the end feels
        // immediate; its own key-up is then dropped.
        if state == .capturing, isCaptureLatched {
            isCaptureLatched = false
            swallowNextHotkeyUp = true
            finishCapture()
            return
        }

        let decision = DictationHotkeyDownDecision.decide(state: state, isTranscriberReady: transcriber != nil)

        switch decision {
        case .ignore:
            logger.debug("dictation hotkey pressed while state=\(String(describing: self.state), privacy: .public); ignoring")
            return
        case .refuseNotWarmedUp:
            logger.notice("dictation hotkey pressed before the STT backend finished warming; ignoring")
            return
        case .start:
            break
        }

        guard let transcriber else { return }

        // Hotkey key-down's real time (`docs/design/29-dictation-history.md` §3.2's `recorded_at`),
        // captured before anything else below so it stays accurate even though the history entry
        // itself is only begun a few lines later, inside the mic-start `Task`.
        let capturedAt = Date()
        capturedTarget = inserter.captureTarget()
        setState(.capturing)
        pendingRelease = false
        hotkeyDownAt = .now
        isCaptureLatched = false
        swallowNextHotkeyUp = false
        liveHUDPanelController().show()

        // Enqueued on the transcriber actor before any `feed(samples:)` call the mic callback
        // below could produce, so the encoder/decoder cache reset always happens first even
        // though this `Task` isn't awaited here (actor jobs run in submission order).
        Task { await transcriber.beginUtterance() }

        let config = dictationConfigProvider()
        let deviceUID = config.micDeviceUID
        let historyEnabled = config.history.enabled
        // Resolved now, not at finalize time (design 29 §3.2 addendum).
        capturedMicDeviceInfo = DictationMicDeviceResolver.resolve(configuredUID: deviceUID, enumerator: audioInputEnumerator)
        Task { [weak self] in
            guard let self else { return }

            // Word-drop fix 3a: run `beginHistoryEntryIfNeeded`'s directory-creation I/O
            // concurrently with the mic startup below (`async let`) instead of `await`ing it first
            // (the pre-fix ordering, `docs/design/29-dictation-history.md` §4.4) -- that used to
            // needlessly delay the mic by however long the I/O took. `recordingURL` is attached to
            // the already-running `DictationAudioInput` once this resolves; `history.enabled ==
            // false` resolves to `nil` immediately, so DH1's stateless path is unaffected.
            async let recordingURLTask = self.beginHistoryEntryIfNeeded(historyEnabled: historyEnabled, startedAt: capturedAt)

            // design 31 TP4/§3.2: the key-down config snapshot decides whether this utterance
            // keeps its samples in memory for the key-up batch re-decode.
            let input = DictationAudioInput(
                deviceUID: deviceUID,
                accumulateSamples: config.twoPassDecode
            )
            do {
                try await input.start { [weak self] samples in
                    // design 49 §3.1: the RMS is computed here, on the tap's own callback thread,
                    // so the main actor only ever receives a single `Float` -- walking the buffer
                    // there would put per-buffer work on the same actor the capture path already
                    // hops through (the delay word-drop fixes 3a/3b spent effort removing).
                    let level = DictationAudioLevelMeter.rms(samples)
                    Task { @MainActor [weak self] in
                        await self?.handleCapturedSamples(samples, level: level)
                    }
                }
            } catch {
                self.logger.error("dictation mic capture failed to start: \(String(describing: error), privacy: .public)")
                if self.state == .capturing {
                    self.setState(.idle)
                }
                self.liveHUDPanel?.hide()
                // `recordingURLTask` may already have begun (or even finished) a history entry --
                // await it first so `historyEntryHandle` is set before discarding, the same ordering
                // `discardActiveHistoryEntry()`'s doc comment already documents for the pre-existing
                // "beginEntry hasn't completed yet" race.
                _ = await recordingURLTask
                await self.discardActiveHistoryEntry()
                return
            }

            // Attach the WAV writer once history's `await` resolves, before the pendingRelease
            // check below can call `input.stop()` -- `stop()` only closes a writer that is already
            // open, so attaching has to happen first or a very-short-press race would leave the
            // just-opened file unclosed.
            if let recordingURL = await recordingURLTask {
                input.attachHistoryRecording(url: recordingURL)
            }

            // key-up may have already arrived while `input.start` was in flight (a very short
            // press): stop immediately rather than leaving the mic open with nothing consuming it.
            if self.pendingRelease {
                input.stop()
            } else {
                self.audioInput = input
            }
        }
    }

    /// One mic buffer, already reduced to its RMS by the caller. Extracted from the capture
    /// callback above so layer-1 tests can drive it without a real mic
    /// (`docs/design/49-dictation-hud-slim.md` §5).
    ///
    /// `feed(samples:)`'s return value is deliberately dropped: it is the first-pass cumulative
    /// text, which the key-up batch re-decode and the refine both rewrite before anything is
    /// inserted, so showing it mid-utterance would only pull the user's eyes to text that is about
    /// to change (HS1). The call itself still matters -- it is what advances the streaming decode
    /// that `DictationRawSelection.select` later falls back to.
    func handleCapturedSamples(_ samples: [Float], level: Float) async {
        guard state == .capturing, let transcriber else { return }
        // Word-drop fix 3b: switches the HUD from "マイク準備中…" to capturing on the mic's first
        // actually-delivered buffer (`DictationLiveHUDPresenting`).
        liveHUDPanel?.markCapturing()
        liveHUDPanel?.updateLevel(level)
        _ = try? await transcriber.feed(samples: samples)
    }

    /// Not `private` (unlike `handleHotkeyDown()`): `DictationControllerHistoryTests` calls this
    /// directly after `simulateCapturing(...)` to drive the post-capture path without a real
    /// hotkey/mic (`docs/design/29-dictation-history.md` §9's layer-1 test list).
    func handleHotkeyUp() {
        if swallowNextHotkeyUp {
            swallowNextHotkeyUp = false
            return
        }
        guard state == .capturing else { return }
        // design 54 TT2: a short press latches capture on instead of ending it. `hotkeyDownAt ==
        // nil` (tests driving `simulateCapturing`) keeps the hold-to-talk path.
        if !isCaptureLatched, dictationConfigProvider().tapToToggle,
           let downAt = hotkeyDownAt, ContinuousClock.now - downAt < tapToToggleThreshold {
            isCaptureLatched = true
            logger.debug("dictation hotkey tapped; capture stays on until the next press")
            return
        }
        finishCapture()
    }

    /// Ends the current capture and runs the transcribe -> refine -> insert tail. Called from
    /// key-up (hold-to-talk) or from the key-down that ends a latched capture (design 54 TT3).
    func finishCapture() {
        guard state == .capturing else { return }
        hotkeyDownAt = nil
        pendingRelease = true
        setState(.transcribing)
        // design 32 HR1: with refine enabled the release-to-insert tail is LLM-dominated (seconds),
        // so the HUD switches to its "整形中…" phase and stays up until the tail ends -- users who
        // see it are less likely to switch apps mid-tail and trip the `FrontmostGuard` abort.
        // Without refine the tail is sub-0.2s, so keep design 25 H1's immediate hide. The config
        // snapshot moves here (key-up instant) from the tail `Task`, consistent with design 31 TP9's
        // key-up re-read. Both stay synchronous with key-up (not moved behind the trailing-capture
        // wait below) so the HUD reacts to key-up instantly.
        let config = dictationConfigProvider()
        if config.refine {
            liveHUDPanel?.beginProcessing()
        } else {
            liveHUDPanel?.hide()
        }

        Task { [weak self] in
            guard let self else { return }

            // Word-drop fix 1: keep the mic capturing for a short trailing grace period after
            // key-up before `stop()`, so a word spoken right at release isn't cut off mid-syllable.
            // `state` is already `.transcribing` above, so `feed(samples:)` in `handleHotkeyDown()`
            // stops firing right at key-up -- but `DictationAudioInput` keeps tee'ing to `audio.wav`
            // and accumulating `recordedSamples` regardless of `state`, so both the history WAV and
            // the key-up batch re-decode (design 31 TP4) end up including this tail; only the
            // streaming raw text itself does not.
            try? await Task.sleep(for: .milliseconds(self.trailingCaptureDelayMs))

            // Read *after* `stop()`, per `docs/design/29-dictation-history.md` §4.2: `stop()`'s
            // `WavFileWriter.close()` does a `writerQueue.sync` that blocks until every tap-thread
            // buffer already delivered has been appended to `audio.wav`. Reading the counter first
            // would race that in-flight append and could undercount `duration_ms` relative to what's
            // actually on disk -- exactly the "尻切れ再生" failure §4.2 warns about.
            self.audioInput?.stop()
            let recordedSampleCount = self.audioInput?.recordedSampleCount ?? 0
            // The `simulatedRecordedSamples` arm only ever fires under `simulateCapturing(...)` (tests).
            let recordedSamples = self.audioInput?.recordedSamples ?? self.simulatedRecordedSamples
            self.audioInput = nil

            // `docs/design/29-dictation-history.md` §4.2: sample count -> milliseconds at 16kHz mono.
            let durationMs = recordedSampleCount * 1_000 / 16_000

            // `guard`s below (rather than a synchronous check before this `Task`, as D1/D2
            // originally had it) so every non-finalizing exit -- including this one -- can uniformly
            // `await discardActiveHistoryEntry()` (§4.4's single cleanup-function requirement, DH10).
            // Each exit hides the HUD (design 32 HR4) right before `state = .idle` -- once `.idle`
            // is visible the next key-down can `show()` again, so a hide placed after a suspension
            // point could erase the *next* utterance's HUD.
            guard let transcriber = self.transcriber, let capturedTarget = self.capturedTarget else {
                self.liveHUDPanel?.hide()
                self.setState(.idle)
                await self.discardActiveHistoryEntry()
                return
            }

            let streamingRaw: String
            do {
                streamingRaw = try await transcriber.finishUtterance()
            } catch {
                self.logger.error("dictation STT finish failed: \(String(describing: error), privacy: .public)")
                self.liveHUDPanel?.hide()
                self.setState(.idle)
                await self.discardActiveHistoryEntry()
                return
            }

            // design 31 TP2/TP6: re-decode the whole utterance with the batch model (when
            // available) and let it take precedence over the streaming text -- the streaming
            // decoder deterministically drops words after mid-utterance pauses (the design's 経緯).
            let batchText = await self.decodeBatchIfEnabled(
                samples: recordedSamples, twoPassDecode: config.twoPassDecode, skipSilence: config.skipSilence)

            guard let selection = DictationRawSelection.select(batchText: batchText, streamingText: streamingRaw) else {
                self.capturedTarget = nil
                self.liveHUDPanel?.hide()
                self.setState(.idle)
                // DH10 (unchanged by design 31): a begun-but-empty utterance (0-second press, or
                // the super-short-press race documented on `handleHotkeyDown()`) never becomes a
                // history entry -- both decoders producing only whitespace counts as empty.
                await self.discardActiveHistoryEntry()
                return
            }
            // design 49 FS1: drop unambiguous fillers before anything downstream sees the text --
            // the HUD, the LLM refinement and the insertion all work from the stripped text, while
            // `selection.rawText` (and so `entry.json`'s `raw_text`) stays as spoken.
            let withoutFillers = config.stripFillers ? DictationFillerStripper.strip(selection.rawText) : selection.rawText
            // design 56 HW2: then the words the STT is known to mishear, on the same terms.
            let trimmedRaw = DictationHeardWords.load(path: config.heardWordsFile)?.apply(to: withoutFillers) ?? withoutFillers
            // design 32 HR2: let the user read the confirmed (batch-preferred) raw while the
            // refinement runs. A display no-op when refine is off (the HUD is already hidden).
            self.liveHUDPanel?.updateText(trimmedRaw)

            // D2: `finalText` is the refined text on success, or `trimmedRaw` unchanged on
            // timeout/error/offline (R9's fallback -- `DictationRefiner.refine` never throws).
            // `refineFields` additionally carries this utterance's `entry.json` refinement
            // bookkeeping (`docs/design/29-dictation-history.md` §3.2/§4.4).
            let refineFields = await self.refineForHistory(rawText: trimmedRaw, config: config, capturedTarget: capturedTarget)
            // design 53 RL3: kept whether or not the insertion below lands, so the re-insert
            // hotkey can recover an utterance that the focus swallowed.
            self.lastConfirmedText = refineFields.finalText

            self.setState(.inserting)
            let outcome = self.inserter.insert(text: refineFields.finalText, capturedTarget: capturedTarget, method: config.insertMethod)
            // design 32 HR6: hide the HUD before the abort overlay can appear, so the two panels
            // never overlap on screen.
            self.liveHUDPanel?.hide()
            // R5/§3.6: the overlay panel is D2-only -- D1's release-to-insert window is short
            // enough (no refinement wait) that the design doc treats a plain clipboard stash as
            // sufficient. `config.refine` (not whether refinement actually changed the text) is
            // the right gate: even a timeout-to-raw fallback still spent the wait, raising the
            // misfire probability the panel exists to cover.
            if outcome == .abortedAndStashed, config.refine {
                self.overlayPanelController().show(text: refineFields.finalText, method: config.insertMethod)
            }
            self.capturedTarget = nil
            self.setState(.idle)

            // `docs/design/29-dictation-history.md` §4.4: finalize (or the aborted-and-stashed case,
            // DH11) after insertion has been decided, in a fire-and-forget child `Task` -- `state =
            // .idle` above does not wait for history I/O (DH6).
            self.finalizeHistoryEntryIfNeeded(
                durationMs: durationMs,
                capturedTarget: capturedTarget,
                rawSelection: selection,
                refineFields: refineFields,
                insertOutcome: outcome,
                maxEntries: config.history.maxEntries,
                micDeviceInfo: self.capturedMicDeviceInfo
            )
        }
    }

    /// The key-up batch decode with design 31 §3.3's three fall-back-to-streaming (`nil`) gates.
    /// `twoPassDecode` is the key-up config re-read (not "is `batchTranscriber` non-nil"), so an
    /// ON->OFF toggle racing this utterance still wins over a lingering warm instance (TP9).
    /// `skipSilence` (design 51 SS7) cuts long silences out of `samples` first.
    private func decodeBatchIfEnabled(samples: [Float], twoPassDecode: Bool, skipSilence: Bool) async -> String? {
        guard twoPassDecode, let batchTranscriber else { return nil }
        // Everyday short presses (and the accumulate-off-at-key-down races of §3.2) are expected,
        // not errors: FluidAudio hard-rejects < 0.3s of audio, so gate before calling it.
        guard samples.count >= DictationBatchTranscriber.minimumSampleCount else {
            logger.debug("dictation batch decode skipped: \(samples.count, privacy: .public) samples is below the model's minimum")
            return nil
        }
        var decodeSamples = skipSilence ? await compactSilences(samples) : samples
        if decodeSamples.count < DictationBatchTranscriber.minimumSampleCount {
            decodeSamples = samples
        }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let text = try await batchTranscriber.transcribe(samples: decodeSamples)
            // design 51 SS9: the wait this feature exists to shorten.
            logger.info("dictation batch decode took \(Self.milliseconds(clock.now - start), privacy: .public)ms for \(Self.seconds(decodeSamples.count), privacy: .public)s of audio")
            return text
        } catch {
            logger.error("dictation batch decode failed, confirming from the streaming text: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// design 51 SS1/SS6: `samples` with long silences cut out, or `samples` unchanged when there is
    /// no detector, the VAD fails, no speech is found, or the saving is too small to bother.
    private func compactSilences(_ samples: [Float]) async -> [Float] {
        let parameters = DictationSilenceCompactor.Parameters.default
        guard let speechDetector, samples.count >= parameters.minimumUsefulSampleCount else { return samples }
        let clock = ContinuousClock()
        let start = clock.now
        let probabilities: [Float]
        do {
            probabilities = try await speechDetector.speechProbabilities(samples: samples)
        } catch is DictationSpeechDetectorNotReady {
            logger.info("dictation VAD not loaded yet, decoding the whole utterance")
            return samples
        } catch {
            logger.warning("dictation VAD failed, decoding the whole utterance: \(String(describing: error), privacy: .public)")
            return samples
        }
        let vadMs = Self.milliseconds(clock.now - start)
        // Off the main actor: this copies the whole utterance.
        let frameSampleCount = speechDetector.frameSampleCount
        let compacted = await Task.detached(priority: .userInitiated) {
            DictationSilenceCompactor.compact(
                samples: samples,
                probabilities: probabilities,
                frameSampleCount: frameSampleCount,
                parameters: parameters
            )
        }.value
        guard let result = compacted else {
            logger.info("dictation silence skip: nothing to cut in \(Self.seconds(samples.count), privacy: .public)s (VAD \(vadMs, privacy: .public)ms)")
            return samples
        }
        let before = Self.seconds(samples.count)
        let after = Self.seconds(result.samples.count)
        let spans = result.keptRanges.count
        logger.info("dictation silence skip: \(before, privacy: .public)s -> \(after, privacy: .public)s in \(spans, privacy: .public) span(s) (VAD \(vadMs, privacy: .public)ms)")
        return result.samples
    }

    private static func seconds(_ sampleCount: Int) -> String {
        String(format: "%.1f", Double(sampleCount) / 16_000)
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
