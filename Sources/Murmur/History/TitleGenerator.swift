import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Short titles for dictations, generated on-device.
///
/// - macOS 26+ with Apple Intelligence (built with Xcode 26): Apple's Foundation
///   Models framework writes a real summary title. Nothing leaves the Mac.
/// - Otherwise: a local heuristic (first meaningful phrase, fillers stripped).
enum TitleGenerator {
    /// True when the on-device model can be used, so generated titles are worth storing.
    static var modelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// Model-written title, or nil when the model is unavailable or fails.
    static func generate(for transcript: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), modelAvailable {
            do {
                let session = LanguageModelSession(instructions: """
                    You write titles for voice notes. Reply with only the title: 3 to 6 words, \
                    no quotes, no trailing punctuation, in the language of the note.
                    """)
                let response = try await session.respond(to: String(transcript.prefix(4000)))
                let title = clean(response.content)
                return title.isEmpty ? nil : title
            } catch {
                Log.info("title generation failed: \(error.localizedDescription)")
            }
        }
        #endif
        return nil
    }

    private static let fillers: Set<String> = [
        "um", "uh", "uhm", "erm", "hmm", "so", "okay", "ok", "like", "yeah", "well", "and",
        "but", "hey", "hi", "hello", "alright", "right", "basically", "actually", "anyway",
    ]

    /// Local fallback: first sentence, leading fillers removed, at most 7 words.
    static func heuristic(for transcript: String) -> String {
        let text = transcript.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".…-")))
        let sentence = text.split(whereSeparator: { ".?!\n".contains($0) }).first.map(String.init) ?? text
        var words = sentence.split(separator: " ").map(String.init)
        while let first = words.first,
              fillers.contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)),
              words.count > 2 {
            words.removeFirst()
        }
        var title = words.prefix(7).joined(separator: " ")
        if words.count > 7 { title += "…" }
        title = clean(title)
        guard let f = title.first else { return "Untitled" }
        return f.uppercased() + title.dropFirst()
    }

    private static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”,;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
