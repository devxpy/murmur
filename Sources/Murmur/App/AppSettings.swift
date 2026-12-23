import Foundation

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard
    let secrets = SecretsStore()

    @Published var providerID: String { didSet { defaults.set(providerID, forKey: "providerID") } }
    /// ISO-639 code such as "en"; empty lets the provider auto-detect.
    @Published var languageCode: String { didSet { defaults.set(languageCode, forKey: "languageCode") } }

    /// ElevenLabs `no_verbatim`: drop filler words and false starts.
    @Published var removeFillerWords: Bool { didSet { defaults.set(removeFillerWords, forKey: "removeFillerWords") } }
    @Published var pauseMedia: Bool { didSet { defaults.set(pauseMedia, forKey: "pauseMedia") } }
    @Published var outputMode: OutputMode { didSet { defaults.set(outputMode.rawValue, forKey: "outputMode") } }
    @Published var hotkey: Hotkey { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }

    private init() {
        outputMode = OutputMode(rawValue: defaults.string(forKey: "outputMode") ?? "") ?? .asSpoken
        removeFillerWords = defaults.object(forKey: "removeFillerWords") as? Bool ?? true
        pauseMedia = defaults.object(forKey: "pauseMedia") as? Bool ?? true
        hotkey = Hotkey(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .leftOption
        providerID = defaults.string(forKey: "providerID") ?? "elevenlabs"
        languageCode = defaults.string(forKey: "languageCode") ?? ""
    }
}

/// API keys live in a local 0600 file (`~/Library/Application Support/Murmur/secrets.env`),
/// with environment variables as a fallback. Nothing leaves the machine except the
/// key itself, sent to the provider it belongs to.
final class SecretsStore {
    let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Murmur/secrets.env")
    }()

    private static let aliases = ["ELEVENLABS_API_KEY": ["ELEVEN_LABS_API_KEY"]]

    func value(for name: String) -> String? {
        let file = read()
        let env = ProcessInfo.processInfo.environment
        for key in [name] + (Self.aliases[name] ?? []) {
            if let v = file[key], !v.isEmpty { return v }
            if let v = env[key], !v.isEmpty { return v }
        }
        return nil
    }

    func set(_ value: String, for name: String) {
        var all = read()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        all[name] = trimmed.isEmpty ? nil : trimmed
        let body = all.keys.sorted().map { "\($0)=\(all[$0]!)" }.joined(separator: "\n") + "\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: fileURL.path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600])
    }

    private func read() -> [String: String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export ") { line.removeFirst(7) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if val.count >= 2, let f = val.first, f == val.last, f == "\"" || f == "'" { val = String(val.dropFirst().dropLast()) }
            result[key] = val
        }
        return result
    }
}
