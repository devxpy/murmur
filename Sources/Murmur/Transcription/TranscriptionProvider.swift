import Foundation

/// A word with its position in the session's audio, in seconds from the first sample sent.
struct TimedWord: Codable, Equatable {
    let text: String
    let start: Double
    let end: Double
}

/// Events a live transcription session emits. Always delivered on the main queue.
enum TranscriptionEvent {
    /// Unstable text for the audio since the last commit; replaces the previous partial.
    case partial(String)
    /// Final text for a segment; append it to the transcript and clear the partial.
    /// `words` carries per-word timings when the provider supports them.
    case committed(String, words: [TimedWord])
    case error(String)
    /// The session has flushed everything it will ever send after `finish()`.
    case finished
}

/// One push-to-talk utterance streamed to a live speech-to-text backend.
protocol TranscriptionSession: AnyObject {
    /// Mono PCM16 little-endian audio at the provider's `sampleRate`. Safe to call from any thread.
    func sendAudio(_ pcm16: Data)
    /// No more audio is coming: flush, deliver final text, then emit `.finished`.
    func finish()
    /// Abandon the session immediately; no further events are delivered.
    func cancel()
}

/// A live speech-to-text backend. Add a new backend by implementing this and
/// registering it in `ProviderRegistry`.
protocol TranscriptionProvider {
    var displayName: String { get }
    var sampleRate: Double { get }
    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession
}

/// One credential/config value a provider needs, stored in the local secrets file.
struct ProviderField {
    let key: String          // secrets.env name, e.g. "ELEVENLABS_API_KEY"
    let label: String
    let placeholder: String
    let isSecret: Bool
}

struct ProviderDescriptor {
    let id: String
    let displayName: String
    /// Compact name for History, e.g. "ElevenLabs Scribe v2".
    let shortName: String
    /// List price in USD per hour of streamed audio (recorded with each dictation).
    let pricePerHour: Double
    /// Providers sharing credentials (e.g. one Vercel key) are grouped in Settings and the menu.
    var group: String? = nil
    let fields: [ProviderField]
    /// Whether word timings come back (drives the transcript highlight in History).
    let providesWordTimings: Bool
    let make: (_ config: [String: String], _ settings: AppSettings) -> TranscriptionProvider

    func config(from secrets: SecretsStore) -> [String: String] {
        var values: [String: String] = [:]
        for f in fields { if let v = secrets.value(for: f.key), !v.isEmpty { values[f.key] = v } }
        return values
    }

    func isConfigured(_ secrets: SecretsStore) -> Bool { config(from: secrets).count == fields.count }
}

enum ProviderError: LocalizedError {
    case unknownProvider(String)
    case notConfigured(String)

    var errorDescription: String? {
        switch self {
        case .unknownProvider(let id): return "Unknown transcription model \(id)."
        case .notConfigured(let name): return "\(name) isn't set up yet. Add its credentials in Murmur › Settings…"
        }
    }
}

enum ProviderRegistry {
    static let all: [ProviderDescriptor] = [
        ProviderDescriptor(
            id: "elevenlabs",
            displayName: "ElevenLabs Scribe v2 Realtime",
            shortName: "ElevenLabs Scribe v2",
            pricePerHour: 0.39,   // elevenlabs.io/pricing/api, Scribe v2 Realtime
            fields: [ProviderField(key: "ELEVENLABS_API_KEY", label: "API key", placeholder: "sk_…", isSecret: true)],
            providesWordTimings: true,
            make: { config, settings in
                ElevenLabsRealtimeProvider(apiKey: config["ELEVENLABS_API_KEY"] ?? "",
                                           languageCode: settings.languageCode,
                                           removeFillerWords: settings.removeFillerWords)
            }
        ),
        ProviderDescriptor(
            id: "grok",
            displayName: "xAI Grok Voice Transcribe 2.0",
            shortName: "Grok Voice Transcribe 2.0",
            pricePerHour: 0.20,   // x.ai, streaming STT
            fields: [ProviderField(key: "XAI_API_KEY", label: "API key", placeholder: "xai-…", isSecret: true)],
            providesWordTimings: true,
            make: { config, settings in
                GrokRealtimeProvider(apiKey: config["XAI_API_KEY"] ?? "",
                                     languageCode: settings.languageCode,
                                     removeFillerWords: settings.removeFillerWords)
            }
        ),
        ProviderDescriptor(
            id: sarvamID,
            displayName: "Sarvam Saaras v4",
            shortName: "Sarvam Saaras v4",
            pricePerHour: 0.34,   // sarvam.ai/api-pricing, ₹30/hr
            fields: [ProviderField(key: "SARVAM_API_KEY", label: "API key", placeholder: "sk_…", isSecret: true)],
            providesWordTimings: false,
            make: { config, settings in
                SarvamRealtimeProvider(apiKey: config["SARVAM_API_KEY"] ?? "",
                                       languageCode: settings.languageCode,
                                       mode: settings.outputMode.sarvamMode ?? .transcribe)
            }
        ),
        ProviderDescriptor(
            id: "azure-mai",
            displayName: "Microsoft MAI-Transcribe-2 (Azure)",
            shortName: "MAI-Transcribe-2",
            pricePerHour: 0.54,   // Azure Foundry, MAI-Transcribe-2-Streaming (preview)
            fields: [
                ProviderField(key: "AZURE_MAI_ENDPOINT", label: "Endpoint",
                              placeholder: "https://my-resource.services.ai.azure.com", isSecret: false),
                ProviderField(key: "AZURE_MAI_DEPLOYMENT", label: "Deployment name",
                              placeholder: "mai-transcribe-2-streaming", isSecret: false),
                ProviderField(key: "AZURE_MAI_API_KEY", label: "API key", placeholder: "Azure key", isSecret: true),
            ],
            providesWordTimings: false,
            make: { config, settings in
                AzureMAIRealtimeProvider(endpoint: config["AZURE_MAI_ENDPOINT"] ?? "",
                                         deployment: config["AZURE_MAI_DEPLOYMENT"] ?? "",
                                         apiKey: config["AZURE_MAI_API_KEY"] ?? "",
                                         languageCode: settings.languageCode)
            }
        ),
    ] + vercel

    /// Live models through Vercel AI Gateway (one AI_GATEWAY_API_KEY). Prices are Vercel's
    /// per-second listing × 3600, except where the provider's own rate applies.
    private static let vercel: [ProviderDescriptor] = [
        ("google/gemini-3.5-transcribe-live", "Gemini 3.5 Transcribe Live", 0.54, 16_000.0),
        ("spacexai/grok-stt", "Grok STT", 0.10, 24_000.0),
        ("openai/gpt-live-transcribe", "GPT Live Transcribe", 1.02, 24_000.0),
        ("openai/gpt-realtime-whisper", "GPT Realtime Whisper", 1.02, 24_000.0),
        ("microsoft/mai-transcribe-2-streaming", "MAI-Transcribe-2", 0.54, 16_000.0),
        ("elevenlabs/scribe-v2-realtime", "ElevenLabs Scribe v2", 0.39, 24_000.0),
    ].map { model, name, price, rate in
        ProviderDescriptor(
            id: "vercel:\(model)",
            displayName: "\(name) (Vercel)",
            shortName: "\(name) via Vercel",
            pricePerHour: price,
            group: "Vercel AI Gateway",
            fields: [ProviderField(key: "AI_GATEWAY_API_KEY", label: "API key", placeholder: "vck_…", isSecret: true)],
            providesWordTimings: false,
            make: { config, _ in
                VercelGatewayProvider(apiKey: config["AI_GATEWAY_API_KEY"] ?? "", modelID: model,
                                      displayName: "\(name) (Vercel)", sampleRate: rate)
            }
        )
    }

    static let sarvamID = "sarvam"

    static func descriptor(for id: String) -> ProviderDescriptor? { all.first { $0.id == id } }

    /// The model that will actually run: Hinglish and English output are done natively by
    /// Sarvam's speech model (translit / translate), whichever model is picked for plain dictation.
    static func effectiveID(settings: AppSettings) -> String {
        settings.outputMode.sarvamMode == nil ? settings.providerID : sarvamID
    }

    static func makeCurrent(settings: AppSettings) throws -> TranscriptionProvider {
        let id = effectiveID(settings: settings)
        guard let d = descriptor(for: id) else { throw ProviderError.unknownProvider(id) }
        guard d.isConfigured(settings.secrets) else { throw ProviderError.notConfigured(d.displayName) }
        return d.make(d.config(from: settings.secrets), settings)
    }
}
