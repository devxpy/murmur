import Foundation

/// Sarvam Saaras v4 streaming speech-to-text, built for Indian languages and code-mixing.
/// Docs: https://docs.sarvam.ai/api-reference-docs/speech-to-text/transcribe/ws
///
/// The `mode` does the Hindi work natively, inside the speech model:
///   transcribe → Hindi in Devanagari          translit  → Hinglish in Roman script
///   codemix    → Devanagari + English words   translate → English
struct SarvamRealtimeProvider: TranscriptionProvider {
    enum Mode: String { case transcribe, codemix, translit, translate }

    let apiKey: String
    let languageCode: String
    var mode: Mode = .transcribe

    var displayName: String { "Sarvam Saaras v4" }
    var sampleRate: Double { 16_000 }

    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession {
        var c = URLComponents(string: "wss://api.sarvam.ai/speech-to-text/ws")!
        let lang = languageCode.trimmingCharacters(in: .whitespaces)
        c.queryItems = [
            URLQueryItem(name: "model", value: "saaras:v4"),
            URLQueryItem(name: "mode", value: mode.rawValue),
            // Sarvam wants a BCP-47 Indian locale ("hi-IN") or "unknown" to auto-detect.
            URLQueryItem(name: "language-code", value: lang.isEmpty ? "unknown" : lang.contains("-") ? lang : "\(lang)-IN"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "input_audio_codec", value: "pcm_s16le"),
            URLQueryItem(name: "vad_signals", value: "true"),
            URLQueryItem(name: "flush_signal", value: "true"),
        ]
        return SarvamRealtimeSession(url: c.url!, apiKey: apiKey, onEvent: onEvent)
    }
}

/// Protocol summary:
///   → {"audio":{"data":<base64 PCM16>,"sample_rate":"16000","encoding":"audio/wav"}}  (~100 ms each)
///   ← {"type":"events","data":{"signal_type":"START_SPEECH"|"END_SPEECH"}}
///   ← {"type":"data","data":{"transcript":…}}   one final per speech segment (no partials)
///   → {"type":"flush"} on release: finalizes the open segment, if any
/// A flush with nothing open returns nothing, so segments are counted to know when we're done.
final class SarvamRealtimeSession: NSObject, TranscriptionSession, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "murmur.sarvam.session")
    private let emit: (TranscriptionEvent) -> Void
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask!

    // State below is only touched on `queue`.
    private var open = false
    private var buffered: [Data] = []
    private var finishing = false
    private var done = false
    private var speaking = false        // START_SPEECH seen without its END_SPEECH
    private var awaitingFinals = 0      // segments ended (or flushed) whose transcript hasn't arrived

    private static let finishTimeout = 5.0

    init(url: URL, apiKey: String, onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.emit = { event in DispatchQueue.main.async { onEvent(event) } }
        super.init()
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "Api-Subscription-Key")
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
            guard open else { buffered.append(pcm16); return }
            sendChunk(pcm16)
        }
    }

    func finish() {
        queue.async { [self] in
            guard !done, !finishing else { return }
            finishing = true
            if open { flush() }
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

    // MARK: Connection

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !done else { return }
        open = true
        let queued = buffered
        buffered.removeAll()
        queued.forEach(sendChunk)
        if finishing { flush() }
    }

    private func sendChunk(_ data: Data) {
        guard !data.isEmpty else { return }
        send(#"{"audio":{"data":"\#(data.base64EncodedString())","sample_rate":"16000","encoding":"audio/wav"}}"#)
    }

    private func flush() {
        if speaking { speaking = false; awaitingFinals += 1 }
        send(#"{"type":"flush"}"#)
        completeIfSettled()
    }

    private func send(_ text: String) {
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
                if self.finishing { self.complete() } else { self.fail(error.localizedDescription) }
            }
        }
    }

    private func handle(_ text: String) {
        guard let raw = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = json["type"] as? String else { return }
        let data = json["data"] as? [String: Any] ?? [:]

        switch type {
        case "events":
            switch data["signal_type"] as? String {
            case "START_SPEECH":
                speaking = true
            case "END_SPEECH":
                // After a flush the segment is already counted.
                if speaking { speaking = false; awaitingFinals += 1 }
            default: break
            }

        case "data":
            awaitingFinals = max(0, awaitingFinals - 1)
            let segment = (data["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty { emit(.committed(segment, words: [])) }
            completeIfSettled()

        case "error":
            fail("Sarvam: \(data["error"] as? String ?? data["message"] as? String ?? "error")")

        default:
            break
        }
    }

    private func completeIfSettled() {
        if finishing, !speaking, awaitingFinals == 0 { complete() }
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
                    ? "Sarvam rejected the API key (HTTP \(http.statusCode))."
                    : "Sarvam connection failed (HTTP \(http.statusCode))."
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
            if finishing { complete() } else { fail(error.localizedDescription) }
        }
    }
}
