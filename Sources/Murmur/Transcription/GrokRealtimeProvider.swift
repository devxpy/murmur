import Foundation

/// xAI Grok Voice Transcribe 2.0, streamed straight from the Mac.
/// Docs: https://docs.x.ai/developers/model-capabilities/audio/speech-to-text
struct GrokRealtimeProvider: TranscriptionProvider {
    let apiKey: String
    let languageCode: String
    var removeFillerWords = true

    var displayName: String { "Grok Voice Transcribe 2.0" }
    var sampleRate: Double { 16_000 }

    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession {
        var c = URLComponents(string: "wss://api.x.ai/v1/stt")!
        var query = [
            URLQueryItem(name: "model", value: "grok-voice-transcribe-2.0"),
            URLQueryItem(name: "encoding", value: "pcm"),
            URLQueryItem(name: "sample_rate", value: String(Int(sampleRate))),
            URLQueryItem(name: "interim_results", value: "true"),
            // Grok drops fillers by default; keep them only when the user wants verbatim.
            URLQueryItem(name: "filler_words", value: removeFillerWords ? "false" : "true"),
        ]
        let lang = languageCode.trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty { query.append(URLQueryItem(name: "language", value: lang)) }
        c.queryItems = query
        return GrokRealtimeSession(url: c.url!, apiKey: apiKey, onEvent: onEvent)
    }
}

/// Protocol summary:
///   ← transcript.created                      ready; audio buffered until here
///   → binary PCM16 frames (~100 ms each)
///   ← transcript.partial is_final=false       interim text for the unlocked tail
///   ← transcript.partial is_final=true        locked chunk (~3 s) with word timings
///   → {"type":"audio.done"} on release
///   ← transcript.done                         full text; server closes
final class GrokRealtimeSession: NSObject, TranscriptionSession, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "murmur.grok.session")
    private let emit: (TranscriptionEvent) -> Void
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask!

    // State below is only touched on `queue`.
    private var ready = false
    private var buffered: [Data] = []
    private var finishing = false
    private var done = false
    /// Text of locked chunks so far, to reconcile with `transcript.done`.
    private var lockedText = ""

    private static let finishTimeout = 4.0

    init(url: URL, apiKey: String, onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.emit = { event in DispatchQueue.main.async { onEvent(event) } }
        super.init()
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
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
            guard ready else { buffered.append(pcm16); return }
            sendFrame(pcm16)
        }
    }

    func finish() {
        queue.async { [self] in
            guard !done, !finishing else { return }
            finishing = true
            if ready { sendDone() }
            queue.asyncAfter(deadline: .now() + Self.finishTimeout) { [weak self] in self?.complete(finalText: nil) }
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

    private func sendFrame(_ data: Data) {
        guard !data.isEmpty else { return }
        task.send(.data(data)) { [weak self] error in
            if let error { self?.fail(error.localizedDescription) }
        }
    }

    private func sendDone() {
        task.send(.string(#"{"type":"audio.done"}"#)) { [weak self] error in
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
                // The server closes right after transcript.done; that's not an error.
                if self.finishing { self.complete(finalText: nil) } else { self.fail(error.localizedDescription) }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "transcript.created":
            guard !ready else { return }
            ready = true
            let queued = buffered
            buffered.removeAll()
            queued.forEach(sendFrame)
            if finishing { sendDone() }

        case "transcript.partial":
            let text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if json["is_final"] as? Bool == true {
                if !text.isEmpty {
                    lockedText += (lockedText.isEmpty ? "" : " ") + text
                    emit(.committed(text, words: Self.words(json["words"])))
                }
            } else {
                emit(.partial(text))
            }

        case "transcript.done":
            complete(finalText: json["text"] as? String)

        case "error":
            fail("Grok: \(json["message"] as? String ?? "error")")

        default:
            break
        }
    }

    private func complete(finalText: String?) {
        guard !done else { return }
        done = true
        // transcript.done carries the whole transcript; emit only what chunk finals didn't cover.
        if let full = finalText?.trimmingCharacters(in: .whitespacesAndNewlines), !full.isEmpty {
            let locked = lockedText.trimmingCharacters(in: .whitespaces)
            if locked.isEmpty {
                emit(.committed(full, words: []))
            } else if full.count > locked.count, full.hasPrefix(locked) {
                let rest = String(full.dropFirst(locked.count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { emit(.committed(rest, words: [])) }
            }
        }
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
                    ? "xAI rejected the API key (HTTP \(http.statusCode))."
                    : "xAI connection failed (HTTP \(http.statusCode))."
            }
            done = true
            emit(.error(text))
            task.cancel(with: .abnormalClosure, reason: nil)
            urlSession.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        queue.async { [self] in
            if finishing { complete(finalText: nil) } else { fail(error.localizedDescription) }
        }
    }

    private static func words(_ raw: Any?) -> [TimedWord] {
        (raw as? [[String: Any]] ?? []).compactMap { w in
            guard let text = (w["text"] ?? w["word"]) as? String,
                  let start = (w["start"] as? NSNumber)?.doubleValue,
                  let end = (w["end"] as? NSNumber)?.doubleValue else { return nil }
            return TimedWord(text: text, start: start, end: end)
        }
    }
}
