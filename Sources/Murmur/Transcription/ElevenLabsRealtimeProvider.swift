import Foundation

/// ElevenLabs Scribe v2 Realtime over WebSocket, straight from the Mac (no server).
/// Docs: https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime
struct ElevenLabsRealtimeProvider: TranscriptionProvider {
    let apiKey: String
    let languageCode: String
    var removeFillerWords = false

    var displayName: String { "ElevenLabs Scribe v2 Realtime" }
    var sampleRate: Double { 16_000 }

    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession {
        ElevenLabsRealtimeSession(apiKey: apiKey, languageCode: languageCode, removeFillerWords: removeFillerWords,
                                  sampleRate: Int(sampleRate), onEvent: onEvent)
    }
}

/// Uses the `manual` commit strategy so the end of an utterance is deterministic:
/// we commit when fn is released and wait for exactly that commit to come back.
/// Long dictations are committed early at a quiet moment to keep partials short.
final class ElevenLabsRealtimeSession: NSObject, TranscriptionSession, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "murmur.elevenlabs.session")
    private let sampleRate: Int
    private let emit: (TranscriptionEvent) -> Void
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask!

    // State below is only touched on `queue`.
    private var started = false
    private var buffered: [Data] = []
    private var finishing = false
    private var done = false
    private var commitsSent = 0
    private var commitsReceived = 0
    private var uncommittedSeconds = 0.0

    private static let softCommitAfter = 20.0  // commit at the next quiet chunk after this much audio
    private static let hardCommitAfter = 45.0  // commit regardless after this much audio
    private static let quietRMS = 400.0
    private static let finishTimeout = 4.0

    init(apiKey: String, languageCode: String, removeFillerWords: Bool = false, sampleRate: Int, onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.sampleRate = sampleRate
        self.emit = { event in DispatchQueue.main.async { onEvent(event) } }
        super.init()

        var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        var query = [
            URLQueryItem(name: "model_id", value: "scribe_v2_realtime"),
            URLQueryItem(name: "audio_format", value: "pcm_\(sampleRate)"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
            // Word timings drive the transcript highlight in History. With this on, each commit
            // arrives twice (plain, then with timestamps); the timestamped one is the commit.
            URLQueryItem(name: "include_timestamps", value: "true"),
        ]
        let lang = languageCode.trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty { query.append(URLQueryItem(name: "language_code", value: lang)) }
        if removeFillerWords { query.append(URLQueryItem(name: "no_verbatim", value: "true")) }
        components.queryItems = query

        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")

        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        urlSession = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: delegateQueue)
        task = urlSession.webSocketTask(with: request)
        task.resume()
        receiveNext()
    }

    // MARK: TranscriptionSession

    func sendAudio(_ pcm16: Data) {
        queue.async { [self] in
            guard !done else { return }
            guard started else { buffered.append(pcm16); return }
            sendAudioNow(pcm16)
        }
    }

    func finish() {
        queue.async { [self] in
            guard !done, !finishing else { return }
            finishing = true
            if started { sendFinalCommit() }
            queue.asyncAfter(deadline: .now() + Self.finishTimeout) { [weak self] in self?.complete() }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !done else { return }
            done = true
            task.cancel(with: .normalClosure, reason: nil)
            urlSession.invalidateAndCancel()
        }
    }

    // MARK: Sending

    private func sendAudioNow(_ data: Data) {
        let seconds = Double(data.count) / 2 / Double(sampleRate)
        uncommittedSeconds += seconds
        let commit = uncommittedSeconds >= Self.hardCommitAfter
            || (uncommittedSeconds >= Self.softCommitAfter && Self.rms(data) < Self.quietRMS)
        send(data, commit: commit)
    }

    private func sendFinalCommit() {
        if uncommittedSeconds == 0 && commitsReceived >= commitsSent {
            complete()
            return
        }
        // 100 ms of silence carries the commit flag; the server needs an audio chunk to commit on.
        send(Data(count: sampleRate / 10 * 2), commit: true)
    }

    private func send(_ data: Data, commit: Bool) {
        let message: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": data.base64EncodedString(),
            "commit": commit,
            "sample_rate": sampleRate,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: json, encoding: .utf8) else { return }
        if commit {
            commitsSent += 1
            uncommittedSeconds = 0
        }
        task.send(.string(text)) { [weak self] error in
            if let error { self?.fail(error.localizedDescription) }
        }
    }

    // MARK: Receiving

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self, !self.done else { return }
            switch result {
            case .success(.string(let text)):
                self.handle(text)
                self.receiveNext()
            case .success(.data(let data)):
                self.handle(String(decoding: data, as: UTF8.self))
                self.receiveNext()
            case .success:
                self.receiveNext()
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["message_type"] as? String else { return }

        switch type {
        case "session_started":
            started = true
            let queued = buffered
            buffered.removeAll()
            queued.forEach(sendAudioNow)
            if finishing { sendFinalCommit() }

        case "partial_transcript":
            emit(.partial(json["text"] as? String ?? ""))

        case "committed_transcript_with_timestamps":
            commitsReceived += 1
            let words = (json["words"] as? [[String: Any]] ?? []).compactMap { w -> TimedWord? in
                guard (w["type"] as? String) == "word", let text = w["text"] as? String,
                      let start = (w["start"] as? NSNumber)?.doubleValue,
                      let end = (w["end"] as? NSNumber)?.doubleValue else { return nil }
                return TimedWord(text: text, start: start, end: end)
            }
            emit(.committed(json["text"] as? String ?? "", words: words))
            if finishing && commitsReceived >= commitsSent { complete() }

        case "committed_transcript", "warning":
            break

        case "commit_throttled", "insufficient_audio_activity":
            // Nothing (more) to commit: count it as answered.
            commitsReceived += 1
            if finishing && commitsReceived >= commitsSent { complete() }

        default:
            let message = json["error"] as? String ?? type
            fail("ElevenLabs: \(message)")
        }
    }

    private func complete() {
        guard !done else { return }
        done = true
        emit(.finished)
        task.cancel(with: .normalClosure, reason: nil)
        urlSession.finishTasksAndInvalidate()
    }

    private func fail(_ message: String) {
        queue.async { [self] in
            guard !done else { return }
            var text = message
            if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
                text = http.statusCode == 401 || http.statusCode == 403
                    ? "ElevenLabs rejected the API key (HTTP \(http.statusCode))."
                    : "ElevenLabs connection failed (HTTP \(http.statusCode))."
            }
            done = true
            emit(.error(text))
            task.cancel(with: .abnormalClosure, reason: nil)
            urlSession.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { fail(error.localizedDescription) }
    }

    private static func rms(_ data: Data) -> Double {
        data.withUnsafeBytes { raw -> Double in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return 0 }
            var sum = 0.0
            for s in samples { sum += Double(s) * Double(s) }
            return (sum / Double(samples.count)).squareRoot()
        }
    }
}
