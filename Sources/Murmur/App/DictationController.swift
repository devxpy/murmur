import AppKit

/// Push-to-talk state machine.
///
///   idle ─key down─▶ recording ─key up─▶ finalizing ──▶ (insert into origin) ──▶ idle
///                         │                                     │
///                   key+other / esc                       no text field at origin
///                         ▼                                     ▼
///                       idle                pending: overlay shows the text with Copy;
///                                           the next text field the user clicks/tabs
///                                           into receives it.
///
/// The insertion target is captured at key-down and never re-read, so switching
/// apps mid-dictation can't redirect the text.
final class DictationController {
    enum State: Equatable { case idle, recording, finalizing, pending }

    private(set) var state: State = .idle { didSet { onStateChange?(state) } }
    private(set) var lastTranscript: String?
    var onStateChange: ((State) -> Void)?
    var inputMonitorRunning: Bool { monitor.isRunning }

    private let settings: AppSettings
    private let monitor = GlobalInputMonitor()
    private let overlay = OverlayController()
    private var capture: AudioCapture?
    private var session: TranscriptionSession?
    private var origin: FocusTarget?
    private var recorder = AudioRecorder()
    private var sampleRate = 16_000
    private var committed: [String] = []
    private var words: [TimedWord] = []
    private var partial = ""
    private var pressedAt = Date()
    /// Hands-free: recording continues after the key is released; a later tap stops it.
    private var latched = false
    /// The release of the press that latched hands-free mode should be ignored.
    private var ignoreNextUp = false
    /// After a quick tap we keep streaming briefly in case a second tap follows.
    private var awaitingSecondTap: DispatchWorkItem?
    /// Shows the overlay for the current recording; nil once shown.
    private var pendingReveal: (() -> Void)?
    private var generation = 0
    private var finalizeDeadline: DispatchWorkItem?
    private var monitorRetry: Timer?
    /// Mic start/stop runs here, serially, so it never blocks the main thread.
    private let audioQueue = DispatchQueue(label: "murmur.audio", qos: .userInteractive)
    /// Keyed by sample rate; reused across dictations so the mic starts quickly.
    private var captures: [Double: AudioCapture] = [:]

    private func sharedCapture(sampleRate: Double) -> AudioCapture {
        if let c = captures[sampleRate] { return c }
        let c = AudioCapture(sampleRate: sampleRate)
        captures[sampleRate] = c
        audioQueue.async { c.warmUp() }
        return c
    }

    init(settings: AppSettings) {
        self.settings = settings
        monitor.hotkey = { [weak settings] in settings?.hotkey ?? .leftOption }
        monitor.onHotkeyDown = { [weak self] in self?.hotkeyDown() }
        monitor.onHotkeyUp = { [weak self] in self?.hotkeyUp() }
        monitor.onEscape = { [weak self] in self?.cancelOrDismiss() }
        monitor.onChord = { [weak self] in self?.hotkeyChorded() }
        monitor.onMouseDown = { [weak self] point in self?.userMayHaveFocusedField(clickAt: point) }
        monitor.onTab = { [weak self] in self?.userMayHaveFocusedField(clickAt: nil) }
        overlay.model.onCopy = { [weak self] in self?.copyPending() }
        overlay.model.onClose = { [weak self] in self?.dismissPending() }
    }

    /// Starts listening for the hotkey. Retries until Accessibility is granted.
    func start() {
        if settings.pauseMedia { MediaController.shared.warmUp() }
        if Permissions.microphoneStatus == .authorized,
           let provider = try? ProviderRegistry.makeCurrent(settings: settings) {
            _ = sharedCapture(sampleRate: provider.sampleRate)
        }
        if monitor.start() { Log.info("key listener started"); return }
        Log.info("key listener failed to start (accessibility=\(Permissions.accessibilityGranted) inputMonitoring=\(Permissions.inputMonitoringGranted)); retrying")
        if !Permissions.inputMonitoringGranted { Permissions.requestInputMonitoring() }
        monitorRetry?.invalidate()
        monitorRetry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            if self?.monitor.start() ?? true {
                Log.info("key listener started after retry")
                timer.invalidate()
            }
        }
    }

    // MARK: Recording

    private func hotkeyDown() {
        Log.info("hotkey down (state=\(state))")
        switch state {
        case .recording:
            if let wait = awaitingSecondTap {
                // Second tap of a double-tap: latch, keeping the audio already streamed.
                wait.cancel()
                awaitingSecondTap = nil
                latched = true
                ignoreNextUp = true
                revealOverlay()
                overlay.model.handsFree = true
                Log.info("hands-free on")
                pauseMedia()
            }
            return
        case .finalizing: return
        case .pending: dismissPending()
        case .idle: break
        }

        switch Permissions.microphoneStatus {
        case .authorized: break
        case .notDetermined: Permissions.requestMicrophone(); return
        default: overlay.showError("Murmur needs microphone access. Enable it in System Settings › Privacy › Microphone."); return
        }

        let provider: TranscriptionProvider
        do { provider = try ProviderRegistry.makeCurrent(settings: settings) } catch {
            overlay.showError(error.localizedDescription)
            return
        }

        generation += 1
        let gen = generation
        let t0 = Date()
        origin = FocusInspector.current()
        let tFocus = Date()
        committed = []
        words = []
        partial = ""
        pressedAt = Date()

        let session: TranscriptionSession
        do {
            session = try provider.makeSession { [weak self] event in self?.handle(event, generation: gen) }
        } catch {
            overlay.showError("Couldn't start transcription: \(error.localizedDescription)")
            return
        }
        let capture = sharedCapture(sampleRate: provider.sampleRate)
        let recorder = AudioRecorder()
        self.recorder = recorder
        self.sampleRate = Int(provider.sampleRate)
        self.session = session
        self.capture = capture

        // Starting the mic can take ~0.4–1.4 s, so it happens off the main thread.
        state = .recording
        Log.info(String(format: "recording; origin=%@ textInput=%@ focus=%.0fms",
                        origin?.app.bundleIdentifier ?? "none", String(origin?.isTextInput ?? false),
                        tFocus.timeIntervalSince(t0) * 1000))
        let target = origin?.isTextInput == true ? origin?.appName : nil
        overlay.model.hotkeyName = settings.hotkey.shortName
        overlay.model.reset()
        pendingReveal = { [weak self] in
            guard let self else { return }
            self.overlay.showListening(targetAppName: target, on: self.origin?.screen)
            self.overlay.update(committed: self.committed.joined(separator: " "), partial: self.partial)
        }

        // Audio is captured from the start, but show the overlay and pause music only once this
        // is clearly a dictation: shortcuts like ⌥← and stray taps end within 0.25 s and
        // shouldn't flash anything. A double-tap does both when it latches.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.generation == gen, self.state == .recording, self.awaitingSecondTap == nil else { return }
            self.revealOverlay()
            self.pauseMedia()
        }

        audioQueue.async { [weak self] in
            let tAudio = Date()
            // Set on the audio queue, after any previous session's stop has run.
            capture.onChunk = { [weak session] data in
                recorder.append(data)
                session?.sendAudio(data)
            }
            capture.onLevel = { [weak self] level in
                DispatchQueue.main.async { if self?.generation == gen { self?.overlay.model.level = level } }
            }
            do {
                try capture.start()
                Log.info(String(format: "mic started in %.0fms", Date().timeIntervalSince(tAudio) * 1000))
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.teardown()
                    self.state = .idle
                    self.overlay.showError("Couldn't start recording: \(error.localizedDescription)")
                }
            }
        }
    }

    private func hotkeyUp() {
        Log.info("hotkey up (state=\(state))")
        guard state == .recording else { return }
        if ignoreNextUp { ignoreNextUp = false; return }
        if latched { stopAndFinalize(); return }

        // A quick tap: either the first half of a double-tap, or nothing.
        if Date().timeIntervalSince(pressedAt) < 0.25 && transcript.isEmpty {
            let gen = generation
            let wait = DispatchWorkItem { [weak self] in
                guard let self, self.generation == gen, self.awaitingSecondTap != nil else { return }
                self.awaitingSecondTap = nil
                self.cancelRecording()
            }
            awaitingSecondTap = wait
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: wait)
            return
        }
        stopAndFinalize()
    }

    private func hotkeyChorded() {
        Log.info("shortcut, not dictation (state=\(state))")
        guard state == .recording else { return }
        // ⌥+key while hands-free is just typing; leave the recording alone.
        if latched && !ignoreNextUp { return }
        cancelRecording()
    }

    private func stopAndFinalize() {
        latched = false
        state = .finalizing
        revealOverlay()
        overlay.showFinalizing()
        // Stop the mic (flushing its last chunk into the session) before committing.
        let capture = self.capture, session = self.session
        self.capture = nil
        audioQueue.async {
            capture?.stop()
            session?.finish()
        }

        // Safety net in case the provider never reports `.finished`.
        let gen = generation
        let deadline = DispatchWorkItem { [weak self] in
            if self?.generation == gen { self?.complete() }
        }
        finalizeDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: deadline)
    }

    private func handle(_ event: TranscriptionEvent, generation gen: Int) {
        guard gen == generation, state == .recording || state == .finalizing else { return }
        switch event {
        case .partial(let text):
            partial = text
        case .committed(let text, let segmentWords):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { committed.append(t) }
            words += segmentWords
            partial = ""
        case .finished:
            complete()
            return
        case .error(let message):
            Log.info("transcription error: \(message)")
            if state == .finalizing && !transcript.isEmpty {
                complete()
            } else {
                teardown()
                state = .idle
                overlay.showError(message)
            }
            return
        }
        overlay.update(committed: committed.joined(separator: " "), partial: partial)
    }

    private var transcript: String {
        (committed + [partial])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func complete() {
        guard state == .finalizing else { return }
        let text = transcript
        let target = origin
        let wasHandsFree = overlay.model.handsFree
        // Word timings only describe committed text; drop them if a trailing partial was used.
        let timedWords = partial.trimmingCharacters(in: .whitespaces).isEmpty ? words : []
        teardown()

        guard !text.isEmpty else {
            state = .idle
            overlay.hide()
            return
        }

        let mode = settings.outputMode
        let providerID = ProviderRegistry.effectiveID(settings: settings)
        HistoryStore.shared.add(text: text, pcm16: recorder.pcm, sampleRate: sampleRate,
                                appName: target?.appName, bundleID: target?.app.bundleIdentifier,
                                handsFree: wasHandsFree, provider: providerID, words: timedWords,
                                pricePerHour: ProviderRegistry.descriptor(for: providerID)?.pricePerHour ?? 0,
                                outputMode: mode.sarvamMode == nil ? nil : mode.rawValue)
        deliver(text, to: target)
    }

    private func deliver(_ text: String, to target: FocusTarget?) {
        lastTranscript = text
        Log.info("transcript ready (\(text.count) chars)")
        guard let target, target.isTextInput else {
            showPending(text, note: "Click into any text field to insert it, or copy it.")
            return
        }

        overlay.hide()
        state = .idle
        Task { @MainActor [weak self] in
            let ok = await TextInserter.insert(text, into: target)
            Log.info("insert into \(target.app.bundleIdentifier ?? "?"): \(ok ? "ok" : "failed")")
            if !ok {
                self?.showPending(text, note: "Couldn't return to \(target.appName). Click a text field to insert, or copy.")
            }
        }
    }

    private func cancelRecording() {
        teardown()
        state = .idle
        overlay.hide()
    }

    private func teardown() {
        finalizeDeadline?.cancel()
        finalizeDeadline = nil
        awaitingSecondTap?.cancel()
        awaitingSecondTap = nil
        latched = false
        ignoreNextUp = false
        pendingReveal = nil
        let capture = self.capture
        self.capture = nil
        audioQueue.async { capture?.stop() }
        session?.cancel()
        session = nil
        generation += 1
        MediaController.shared.resumeIfWePaused()
    }

    private func revealOverlay() {
        pendingReveal?()
        pendingReveal = nil
    }

    private func pauseMedia() {
        if settings.pauseMedia { MediaController.shared.pauseIfPlaying() }
    }

    // MARK: Pending transcript (no text field at origin)

    private func showPending(_ text: String, note: String) {
        state = .pending
        overlay.showPending(text: text, note: note)
    }

    /// While a transcript is pending, the first text field the user clicks or tabs
    /// into gets it.
    private func userMayHaveFocusedField(clickAt point: NSPoint?) {
        guard state == .pending else { return }
        if let point, overlay.frame.contains(point) { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.state == .pending, !self.overlay.isKey,
                  let focus = FocusInspector.current(), focus.isTextInput else { return }
            let text = self.overlay.model.pendingText
            self.lastTranscript = text
            self.state = .idle
            self.overlay.hide()
            TextInserter.paste(text)
        }
    }

    private func copyPending() {
        let text = overlay.model.pendingText
        lastTranscript = text
        TextInserter.copyToClipboard(text)
        overlay.model.copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.state == .pending { self?.dismissPending() }
        }
    }

    private func dismissPending() {
        guard state == .pending else { return }
        lastTranscript = overlay.model.pendingText
        state = .idle
        overlay.hide()
    }

    private func cancelOrDismiss() {
        switch state {
        case .recording, .finalizing: cancelRecording()
        case .pending: dismissPending()
        case .idle: break
        }
    }
}
