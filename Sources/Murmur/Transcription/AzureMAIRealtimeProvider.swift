import Foundation

/// Microsoft MAI-Transcribe-2-Streaming via an Azure Foundry deployment, straight
/// from the Mac over its OpenAI-Realtime-style WebSocket.
/// Docs: https://learn.microsoft.com/azure/ai-services/speech-service/mai-transcribe-2-streaming-realtime
struct AzureMAIRealtimeProvider: TranscriptionProvider {
    let endpoint: String     // https://<resource>.services.ai.azure.com
    let deployment: String
    let apiKey: String
    let languageCode: String

    var displayName: String { "Microsoft MAI-Transcribe-2 (Azure)" }
    var sampleRate: Double { 16_000 }

    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession {
        guard let url = Self.realtimeURL(endpoint) else {
            throw NSError(domain: "Murmur", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "The Azure endpoint should look like https://my-resource.services.ai.azure.com"])
        }
        return AzureMAIRealtimeSession(url: url, apiKey: apiKey, deployment: deployment,
                                       languageCode: languageCode, sampleRate: Int(sampleRate), onEvent: onEvent)
    }

    /// https://host[/] → wss://host/mai/v1/realtime?intent=transcription
    static func realtimeURL(_ endpoint: String) -> URL? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              let host = c.host, !host.isEmpty else { return nil }
        c.scheme = "wss"
        c.path = "/mai/v1/realtime"
        c.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
        return c.url
    }
}

/// Protocol summary:
///   ← session.created          → session.update (format, deployment, no turn detection)
///   ← session.updated          → input_audio_buffer.append … (buffered until here)
///   ← …transcription.delta        newly finalised text (append)
///   ← …transcription.intermediate provisional tail (replace)
///   → input_audio_buffer.commit on release (and at quiet points in long dictations)
///   ← …transcription.completed    final text for audio since the previous commit
final class AzureMAIRealtimeSession: NSObject, TranscriptionSession, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "murmur.azure-mai.session")
    private let sampleRate: Int
    private let deployment: String
    private let languageCode: String
    private let emit: (TranscriptionEvent) -> Void
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask!

    // State below is only touched on `queue`.
    private var configured = false
    private var buffered: [Data] = []
    private var finishing = false
    private var done = false
    private var commitsSent = 0
    private var commitsReceived = 0
    private var uncommittedSeconds = 0.0
    /// Finalised text (deltas) and provisional tail since the last `completed`.
    private var segmentFinal = ""
    private var segmentIntermediate = ""

    private static let softCommitAfter = 20.0
    private static let hardCommitAfter = 45.0
    private static let quietRMS = 400.0
    private static let finishTimeout = 4.0

    init(url: URL, apiKey: String, deployment: String, languageCode: String, sampleRate: Int,
         onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.sampleRate = sampleRate
        self.deployment = deployment
        self.languageCode = languageCode.trimmingCharacters(in: .whitespaces)
        self.emit = { event in DispatchQueue.main.async { onEvent(event) } }
        super.init()

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "api-key")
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
            guard configured else { buffered.append(pcm16); return }
            sendAudioNow(pcm16)
        }
    }

    func finish() {
        queue.async { [self] in
            guard !done, !finishing else { return }
            finishing = true
            if configured { sendFinalCommit() }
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

    private func configure() {
        var transcription: [String: Any] = ["model": deployment]
        // Omit for auto-detect: the service rejects `null` here despite the docs showing it.
        if !languageCode.isEmpty { transcription["language"] = languageCode }
        send([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": sampleRate],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                        "noise_reduction": NSNull(),
                    ],
                ],
            ],
        ])
    }

    private func sendAudioNow(_ data: Data) {
        guard !data.isEmpty else { return }
        send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
        uncommittedSeconds += Double(data.count) / 2 / Double(sampleRate)
        if uncommittedSeconds >= Self.hardCommitAfter
            || (uncommittedSeconds >= Self.softCommitAfter && Self.rms(data) < Self.quietRMS) {
            commit()
        }
    }

    private func commit() {
        commitsSent += 1
        uncommittedSeconds = 0
        send(["type": "input_audio_buffer.commit"])
    }

    private func sendFinalCommit() {
        if uncommittedSeconds == 0 && commitsReceived >= commitsSent {
            complete()
        } else if uncommittedSeconds > 0 {
            commit()
        }
    }

    private func send(_ message: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: json, encoding: .utf8) else { return }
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

    private static let prefix = "conversation.item.input_audio_transcription."

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "session.created":
            configure()

        case "session.updated":
            guard !configured else { return }
            configured = true
            let queued = buffered
            buffered.removeAll()
            queued.forEach(sendAudioNow)
            if finishing { sendFinalCommit() }

        case Self.prefix + "delta":
            // Newly finalised words usually lead the current provisional tail; keep the rest
            // of that tail on screen until the next `intermediate` replaces it (no flicker).
            let delta = json["delta"] as? String ?? ""
            segmentFinal += delta
            segmentIntermediate = segmentIntermediate.hasPrefix(delta)
                ? String(segmentIntermediate.dropFirst(delta.count)) : ""
            emit(.partial(segmentFinal + segmentIntermediate))

        case Self.prefix + "intermediate":
            segmentIntermediate = json["intermediate"] as? String ?? ""
            emit(.partial(segmentFinal + segmentIntermediate))

        case Self.prefix + "completed":
            commitsReceived += 1
            let transcript = json["transcript"] as? String ?? segmentFinal
            segmentFinal = ""
            segmentIntermediate = ""
            emit(.committed(transcript, words: []))
            if finishing && commitsReceived >= commitsSent { complete() }

        case "error", Self.prefix + "failed":
            let error = json["error"] as? [String: Any]
            let message = error?["message"] as? String ?? (json["error"] as? String) ?? type
            fail("Azure MAI: \(message)")

        default:
            break  // input_audio_buffer.committed, rate limits, etc.
        }
    }

    private func complete() {
        guard !done else { return }
        done = true
        // Anything finalised but never "completed" (e.g. on timeout) still counts.
        let leftover = (segmentFinal + segmentIntermediate).trimmingCharacters(in: .whitespaces)
        if !leftover.isEmpty { emit(.committed(leftover, words: [])) }
        emit(.finished)
        task.cancel(with: .normalClosure, reason: nil)
        urlSession.finishTasksAndInvalidate()
    }

    private func fail(_ message: String) {
        queue.async { [self] in
            guard !done else { return }
            var text = message
            if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
                switch http.statusCode {
                case 401, 403: text = "Azure rejected the API key (HTTP \(http.statusCode))."
                case 404: text = "Azure endpoint or deployment not found (HTTP 404). Check Settings."
                default: text = "Azure connection failed (HTTP \(http.statusCode))."
                }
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
