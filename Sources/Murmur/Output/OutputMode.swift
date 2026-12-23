import Foundation

/// What Murmur outputs. Hinglish and English are produced natively by Sarvam's speech model
/// (Saaras v4 `translit` / `translate` modes), not by post-processing the transcript.
enum OutputMode: String, CaseIterable, Identifiable {
    case asSpoken
    case english
    case latin

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .asSpoken: return "As Spoken"
        case .english: return "Translate Hindi to English"
        case .latin: return "Hinglish (Roman Script)"
        }
    }

    /// Shown in History next to converted dictations.
    var historyNote: String? {
        switch self {
        case .asSpoken: return nil
        case .english: return "Translated from Hindi by Sarvam"
        case .latin: return "Hinglish by Sarvam"
        }
    }

    /// Sarvam mode for this output; nil means use the picked model as-is.
    var sarvamMode: SarvamRealtimeProvider.Mode? {
        switch self {
        case .asSpoken: return nil
        case .english: return .translate
        case .latin: return .translit
        }
    }
}
