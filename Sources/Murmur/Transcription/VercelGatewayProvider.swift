import Foundation

/// Vercel AI Gateway streaming transcription: one key, many live models
/// (Gemini Live, Grok STT, OpenAI live/realtime-whisper, MAI-Transcribe-2, Scribe Realtime).
///
/// The wire protocol isn't documented outside the JS SDK; this follows
/// `@ai-sdk/gateway` 4.x / `@ai-sdk/provider-utils` 5.x:
///   wss://ai-gateway.vercel.sh/v4/ai/transcription-model?ai-model-id=<model>
///   Sec-WebSocket-Protocol: ai-gateway-transcription.v1, ai-gateway-auth.<key>
///   → {"type":"transcription-stream.start","inputAudioFormat":{"type":"audio/pcm","rate":N}}
///   → binary PCM16 frames (≤ 64 KiB)
///   → {"type":"transcription-stream.audio-done"}
///   ← stream-start | transcript-delta{delta} | transcript-partial{text}
///     | transcript-final{text,startSecond,endSecond} | finish{text,segments} | error{error}
struct VercelGatewayProvider: TranscriptionProvider {
    let apiKey: String
    let modelID: String        // e.g. "google/gemini-3.5-transcribe-live"
    let displayName: String
    /// Input rate the gateway accepts for this model (Gemini Live needs 16 kHz; most take 24 kHz).
    var sampleRate: Double = 24_000
    /// Optional `providerOptions` JSON object passed through in the start frame.
    var providerOptionsJSON: String? = nil

    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession {
        var c = URLComponents(string: "wss://ai-gateway.vercel.sh/v4/ai/transcription-model")!
        c.queryItems = [URLQueryItem(name: "ai-model-id", value: modelID)]
        return VercelGatewaySession(url: c.url!, apiKey: apiKey, sampleRate: Int(sampleRate),
                                   providerOptionsJSON: providerOptionsJSON, onEvent: onEvent)
    }
}

final class VercelGatewaySession: NSObject, TranscriptionSession, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "murmur.vercel.session")
    private let sampleRate: Int
    private let providerOptionsJSON: String?
    private let emit: (TranscriptionEvent) -> Void
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask!

    // State below is only touched on `queue`.
    private var open = false
    private var buffered: [Data] = []
    private var finishing = false
    private var done = false
    private var finalsText = ""     // text of transcript-final parts so far
    private var deltaText = ""      // deltas since the last final (some models only stream deltas)

    private static let finishTimeout = 6.0
    private static let maxFrame = 65_536

    init(url: URL, apiKey: String, sampleRate: Int, providerOptionsJSON: String? = nil, onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.sampleRate = sampleRate
        self.providerOptionsJSON = providerOptionsJSON
        self.emit = { event in DispatchQueue.main.async { onEvent(event) } }
        super.init()
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        urlSession = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: delegateQueue)
        // Auth rides the WebSocket subprotocol, exactly like the SDK (browsers can't set headers).
        task = urlSession.webSocketTask(with: url, protocols: ["ai-gateway-transcription.v1", "ai-gateway-auth.\(apiKey)"])
        task.resume()
        receiveNext()
    }

    // MARK: TranscriptionSession

    func sendAudio(_ pcm16: Data) {
        queue.async { [self] in
            guard !done else { return }
            guard open else { buffered.append(pcm16); return }
            sendFrames(pcm16)
        }
    }

    func finish() {
        queue.async { [self] in
            guard !done, !finishing else { return }
            finishing = true
            if open { sendText(#"{"type":"transcription-stream.audio-done"}"#) }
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

    // MARK: Connection

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !done else { return }
        open = true
        let options = providerOptionsJSON.map { #","providerOptions":\#($0)"# } ?? ""
        sendText(#"{"type":"transcription-stream.start","inputAudioFormat":{"type":"audio/pcm","rate":\#(sampleRate)}\#(options)}"#)
        let queued = buffered
        buffered.removeAll()
        queued.forEach(sendFrames)
        if finishing { sendText(#"{"type":"transcription-stream.audio-done"}"#) }
    }

    private func sendFrames(_ data: Data) {
        var offset = 0
        while offset < data.count {
            let end = min(offset + Self.maxFrame, data.count)
            task.send(.data(data.subdata(in: offset..<end))) { [weak self] error in
                if let error { self?.fail(error.localizedDescription) }
            }
            offset = end
        }
    }

    private func sendText(_ text: String) {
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
                if self.finishing { self.complete(finalText: nil) } else { self.fail(error.localizedDescription) }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "transcript-delta":
            deltaText += json["delta"] as? String ?? ""
            emit(.partial(deltaText))

        case "transcript-partial":
            emit(.partial(json["text"] as? String ?? ""))

        case "transcript-final":
            let segment = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            deltaText = ""
            guard !segment.isEmpty else { return }
            finalsText += (finalsText.isEmpty ? "" : " ") + segment
            emit(.committed(segment, words: []))

        case "finish":
            complete(finalText: json["text"] as? String)

        case "error":
            let error = json["error"] as? [String: Any]
            fail("Vercel: \(error?["message"] as? String ?? (json["error"] as? String) ?? "error")")

        default:
            break  // stream-start, response-metadata, raw
        }
    }

    private func complete(finalText: String?) {
        guard !done else { return }
        done = true
        // `finish` carries the whole transcript; emit whatever the finals didn't already cover.
        let full = (finalText ?? (finalsText + " " + deltaText)).trimmingCharacters(in: .whitespacesAndNewlines)
        let locked = finalsText.trimmingCharacters(in: .whitespaces)
        if locked.isEmpty {
            if !full.isEmpty { emit(.committed(full, words: [])) }
        } else if full.count > locked.count, full.hasPrefix(locked) {
            let rest = String(full.dropFirst(locked.count)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { emit(.committed(rest, words: [])) }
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
                    ? "Vercel AI Gateway rejected the key (HTTP \(http.statusCode))."
                    : "Vercel AI Gateway connection failed (HTTP \(http.statusCode))."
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
}
