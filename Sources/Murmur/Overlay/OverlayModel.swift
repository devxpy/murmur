import Foundation

final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case hidden
        case listening
        case finalizing
        /// Transcript is ready but had nowhere to go. Shown with Copy/Edit; it is
        /// inserted into the next text field the user clicks into.
        case pending
        case error(String)
    }

    @Published var phase: Phase = .hidden
    @Published var committed = ""
    @Published var partial = ""
    @Published var level: Float = 0
    /// App the transcript is locked to (where fn was pressed), if it had a text field.
    @Published var targetAppName: String?
    @Published var pendingText = ""
    @Published var pendingNote = ""
    @Published var copied = false
    /// Latched by a double-tap; a single tap stops it.
    @Published var handsFree = false
    var hotkeyName = "⌥"

    var onCopy: (() -> Void)?
    var onClose: (() -> Void)?

    var hasText: Bool { !(committed + partial).trimmingCharacters(in: .whitespaces).isEmpty }

    /// Only the tail of a long transcript is shown while listening.
    var displayCommitted: String {
        let limit = 320
        let total = committed.count + partial.count
        guard total > limit else { return committed }
        let drop = min(committed.count, total - limit)
        return "…" + committed.dropFirst(drop)
    }

    func reset() {
        committed = ""
        partial = ""
        level = 0
        pendingText = ""
        pendingNote = ""
        copied = false
        handsFree = false
        targetAppName = nil
    }
}
