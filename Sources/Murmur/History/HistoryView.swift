import AppKit
import AVFoundation
import SwiftUI

final class HistoryPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var loadedID: String?
    @Published private(set) var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ item: HistoryItem?) {
        stop()
        player = nil
        loadedID = item?.id
        currentTime = 0
        duration = item?.duration ?? 0
        guard let url = item?.audioURL, let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.delegate = self
        p.prepareToPlay()
        player = p
        duration = p.duration
    }

    func togglePlay() {
        guard let player else { return }
        if player.isPlaying { pause(); return }
        if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }
        player.play()
        isPlaying = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let p = self.player else { return }
            self.currentTime = p.currentTime
        }
    }

    /// Read straight from the player so animation is smooth between timer ticks.
    var liveTime: TimeInterval { player?.currentTime ?? currentTime }

    func seek(to time: TimeInterval) {
        player?.currentTime = time
        currentTime = time
    }

    func skip(_ seconds: TimeInterval) {
        guard let player else { return }
        seek(to: min(max(player.currentTime + seconds, 0), player.duration))
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    func stop() {
        pause()
        player?.currentTime = 0
        currentTime = 0
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            self.pause()
            self.currentTime = self.duration
        }
    }
}

/// Voice Memos–style history: vibrant sidebar list with its own search field,
/// tall unified toolbar, and a detail pane with player + transcript.
struct HistoryView: View {
    @ObservedObject var store: HistoryStore
    @StateObject private var player = HistoryPlayer()
    @State private var query = ""
    @State private var selection: String?
    @State private var copied = false
    @State private var waveform: WaveformData?
    @FocusState private var searchFocused: Bool

    private var filtered: [HistoryItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.items }
        return store.items.filter {
            $0.text.localizedCaseInsensitiveContains(q) || ($0.appName ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    private var selected: HistoryItem? { store.items.first { $0.id == selection } }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 460)
        } detail: {
            detail
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear { if selection == nil { selection = store.items.first?.id } }
        .onChange(of: selection) { player.load(selected) }
        .task(id: selection) {
            waveform = nil
            if let url = selected?.audioURL { waveform = await WaveformLoader.load(url) }
        }
        .onChange(of: store.items) { _, items in
            if let s = selection, !items.contains(where: { $0.id == s }) { selection = items.first?.id }
        }
        .onDisappear { player.stop() }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.leading, 10)
                // Right edge lines up with the rows' duration labels, clear of the scroll bar.
                .padding(.trailing, 31)
                .padding(.top, 6)
                .padding(.bottom, 10)
            sidebarList
        }
        .navigationTitle("All Dictations")
    }

    /// Custom field instead of `.searchable`: the system sidebar search field
    /// re-lays itself out (and jumps) when focused.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField("Titles, Transcripts", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onExitCommand { query = ""; searchFocused = false }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(searchFocused ? 0.9 : 0), lineWidth: 2.5)
        )
        .background(
            // ⌘F focuses search.
            Button("") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
        )
    }

    private var sidebarList: some View {
        List(selection: $selection) {
            ForEach(filtered) { item in
                SidebarRow(item: item).tag(item.id)
                    .contextMenu {
                        Button("Copy Transcript") { TextInserter.copyToClipboard(item.text) }
                        Button("Show in Finder") { reveal(item) }.disabled(item.audioURL == nil)
                        Divider()
                        Button("Delete", role: .destructive) { store.delete(item) }
                    }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand { if let item = selected { store.delete(item) } }
        .overlay {
            if filtered.isEmpty {
                Text(store.items.isEmpty ? "No dictations yet" : "No Results")
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if let item = selected {
            VStack(spacing: 0) {
                playerSection(item)

                Divider()

                ScrollView {
                    TimelineView(.animation(minimumInterval: nil, paused: !player.isPlaying)) { _ in
                        let t = player.liveTime
                        KaraokeTranscript(item: item, time: t, active: player.isPlaying || t > 0,
                                          onSeek: { player.seek(to: $0) })
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 18)
                }
                .frame(maxHeight: .infinity)

                // Info stays pinned to the bottom while the transcript scrolls.
                Divider()
                DictationDetails(item: item)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(Color.black.opacity(0.12))
            }
            .navigationTitle(item.title)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    ShareButton {
                        var items: [Any] = [item.text]
                        if let url = item.audioURL { items.insert(url, at: 0) }
                        return items
                    }
                    .help("Share recording and transcript")
                    Button {
                        TextInserter.copyToClipboard(item.text)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { copied = false }
                    } label: {
                        Label("Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .help("Copy transcript")
                    Button { reveal(item) } label: { Label("Show in Finder", systemImage: "folder") }
                        .disabled(item.audioURL == nil)
                        .help("Show audio file in Finder")
                    Button { store.delete(item) } label: { Label("Delete", systemImage: "trash") }
                        .help("Delete")
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 36)).foregroundColor(.secondary)
                Text(store.items.isEmpty
                     ? "Hold \(AppSettings.shared.hotkey.shortName) and speak — dictations show up here."
                     : "Select a dictation")
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Voice Memos–style player: scrolling waveform + ruler, overview strip, big timer, transport.
    private func playerSection(_ item: HistoryItem) -> some View {
        TimelineView(.animation(minimumInterval: nil, paused: !player.isPlaying)) { _ in
            let t = player.liveTime
            let duration = max(player.duration, waveform?.duration ?? 0, 0.01)
            VStack(spacing: 14) {
                LiveWaveformView(waveform: waveform, time: t, duration: duration,
                                 onScrub: { player.seek(to: $0) })
                    .frame(height: 210)

                OverviewWaveformView(waveform: waveform, progress: t / duration,
                                     onSeek: { player.seek(to: $0 * duration) })
                    .frame(height: 38)
                    .padding(.horizontal, 24)

                HStack {
                    Text(Self.time(t)).monospacedDigit()
                    Spacer()
                    Text(Self.time(duration)).monospacedDigit()
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 24)
                .padding(.top, -8)

                Text(Self.preciseTime(t))
                    .font(.system(size: 34, weight: .light).monospacedDigit())

                HStack(spacing: 36) {
                    Button { player.skip(-15) } label: { Image(systemName: "gobackward.15") }
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30))
                            .frame(width: 36, height: 36)
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    Button { player.skip(15) } label: { Image(systemName: "goforward.15") }
                }
                .font(.system(size: 19))
                .buttonStyle(.borderless)
                .foregroundColor(.primary)
                .disabled(item.audioURL == nil)
                .padding(.bottom, 14)
            }
        }
    }

    private static func preciseTime(_ t: TimeInterval) -> String {
        let cs = Int((t * 100).rounded(.down))
        return String(format: "%02d:%02d.%02d", cs / 6000, (cs / 100) % 60, cs % 100)
    }

    private func reveal(_ item: HistoryItem) {
        if let url = item.audioURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private static func time(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct SidebarRow: View {
    let item: HistoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(item.shortDate)
                if let app = item.appName {
                    Text("·")
                    Text(app).lineLimit(1)
                }
                Spacer()
                Text(String(format: "%d:%02d", Int(item.duration) / 60, Int(item.duration) % 60))
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 5)
    }
}

extension HistoryItem {
    /// Sidebar date: time for today, "Yesterday", otherwise the date — like Voice Memos.
    var shortDate: String {
        let cal = Calendar.current
        if cal.isDateInToday(createdAt) { return createdAt.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(createdAt) { return "Yesterday" }
        return createdAt.formatted(date: .abbreviated, time: .omitted)
    }
}


/// Date, app, model and mode, one per line with an icon, above the transcript.
private struct DictationDetails: View {
    let item: HistoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            row(Image(systemName: "calendar"), item.createdAt.formatted(date: .long, time: .shortened))
            if let app = item.appName {
                row(appIcon, app)
            }
            if let model = item.modelName {
                row(Image(systemName: "waveform"), model)
            }
            if let note = item.outputMode.flatMap(OutputMode.init(rawValue:))?.historyNote {
                row(Image(systemName: "character.bubble"), note)
            }
            if let original = item.originalText {
                row(Image(systemName: "text.quote"), original)
            }
            if let cost = item.cost {
                row(Image(systemName: "dollarsign.circle"),
                    Money.format(cost) + (item.pricePerHour.map { " · \(Money.format($0, minimumFractionDigits: 2))/hr" } ?? ""))
            }
            if item.handsFree {
                row(Image(systemName: "hand.raised.slash"), "Hands-free")
            }
        }
        .font(.system(size: 12))
        .foregroundColor(.secondary)
    }

    private func row(_ icon: Image, _ text: String) -> some View {
        HStack(spacing: 8) {
            icon.resizable().scaledToFit().frame(width: 14, height: 14)
            Text(text).textSelection(.enabled)
        }
    }

    /// The real app icon when we can find it, otherwise a generic app symbol.
    private var appIcon: Image {
        if let id = item.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        }
        return Image(systemName: "app")
    }
}

enum Money {
    /// Small amounts keep enough digits to be meaningful ($0.0012); larger ones use cents.
    static func format(_ usd: Double, minimumFractionDigits: Int? = nil) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        let digits = minimumFractionDigits ?? (usd == 0 ? 2 : usd < 0.01 ? 4 : usd < 1 ? 3 : 2)
        f.minimumFractionDigits = digits
        f.maximumFractionDigits = max(digits, 2)
        return f.string(from: NSNumber(value: usd)) ?? String(format: "$%.4f", usd)
    }
}
