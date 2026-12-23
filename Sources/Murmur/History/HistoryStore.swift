import Foundation
import SQLite3

struct HistoryItem: Identifiable, Equatable {
    let id: String
    let createdAt: Date
    let duration: Double
    let text: String
    let appName: String?
    let bundleID: String?
    let handsFree: Bool
    let audioURL: URL?
    /// Title written by the on-device model; nil until generated (or if unavailable).
    let generatedTitle: String?
    /// Per-word timings from the provider; empty for older recordings.
    let words: [TimedWord]
    /// Provider id that transcribed it (e.g. "elevenlabs", "azure-mai").
    let provider: String?
    /// Rate charged (USD per audio hour) and resulting cost, recorded at dictation time.
    let pricePerHour: Double?
    let cost: Double?
    /// Transcript before translation/transliteration, and which conversion was applied.
    let originalText: String?
    let outputMode: String?

    var modelName: String? {
        guard let provider else { return nil }
        return ProviderRegistry.descriptor(for: provider)?.shortName ?? provider
    }

    var title: String { generatedTitle ?? TitleGenerator.heuristic(for: text) }
}

/// Local history of dictations: metadata + transcript in SQLite
/// (`~/Library/Application Support/Murmur/history.sqlite`), audio as 16-bit WAV
/// files in `…/Murmur/recordings/`. Nothing is uploaded anywhere.
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()

    @Published private(set) var items: [HistoryItem] = []

    let directory: URL
    let recordingsDirectory: URL
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("Murmur")
        recordingsDirectory = directory.appendingPathComponent("recordings")
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)

        if sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &db) != SQLITE_OK {
            Log.info("history: failed to open database")
            db = nil
        }
        exec("""
            CREATE TABLE IF NOT EXISTS dictations (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                duration REAL NOT NULL,
                text TEXT NOT NULL,
                app_name TEXT,
                bundle_id TEXT,
                hands_free INTEGER NOT NULL DEFAULT 0,
                audio_file TEXT,
                provider TEXT
            );
            CREATE INDEX IF NOT EXISTS dictations_created ON dictations(created_at DESC);
            """)
        // Migration: title column added after the first release.
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN title TEXT", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN words TEXT", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN price_per_hour REAL", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN cost_usd REAL", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN original_text TEXT", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN output_mode TEXT", nil, nil, nil)
        backfillCosts()
        reload()
        backfillTitles()
    }

    /// Saves one dictation. `pcm16` is mono little-endian PCM at `sampleRate`.
    func add(text: String, pcm16: Data, sampleRate: Int, appName: String?, bundleID: String?,
             handsFree: Bool, provider: String, words: [TimedWord] = [], pricePerHour: Double = 0,
             originalText: String? = nil, outputMode: String? = nil) {
        let id = UUID().uuidString
        var audioFile: String?
        if !pcm16.isEmpty {
            let name = "\(id).wav"
            do {
                try Self.wav(pcm16: pcm16, sampleRate: sampleRate)
                    .write(to: recordingsDirectory.appendingPathComponent(name))
                audioFile = name
            } catch {
                Log.info("history: failed to write audio: \(error.localizedDescription)")
            }
        }
        let duration = Double(pcm16.count) / 2 / Double(sampleRate)

        let sql = """
            INSERT INTO dictations (id, created_at, duration, text, app_name, bundle_id, hands_free, audio_file, provider, words, price_per_hour, cost_usd, original_text, output_mode)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, duration)
        bind(stmt, 4, text)
        bind(stmt, 5, appName)
        bind(stmt, 6, bundleID)
        sqlite3_bind_int(stmt, 7, handsFree ? 1 : 0)
        bind(stmt, 8, audioFile)
        bind(stmt, 9, provider)
        let wordsJSON = words.isEmpty ? nil : (try? JSONEncoder().encode(words)).flatMap { String(data: $0, encoding: .utf8) }
        bind(stmt, 10, wordsJSON)
        sqlite3_bind_double(stmt, 11, pricePerHour)
        sqlite3_bind_double(stmt, 12, pricePerHour * duration / 3600)
        bind(stmt, 13, originalText)
        bind(stmt, 14, outputMode)
        if sqlite3_step(stmt) != SQLITE_DONE { Log.info("history: insert failed") }
        reload()
        generateTitle(id: id, text: text)
    }

    /// Dictations saved before prices were recorded get today's list price for their model.
    private func backfillCosts() {
        for d in ProviderRegistry.all {
            var stmt: OpaquePointer?
            let sql = "UPDATE dictations SET price_per_hour = ?, cost_usd = ? * duration / 3600.0 WHERE cost_usd IS NULL AND provider = ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            sqlite3_bind_double(stmt, 1, d.pricePerHour)
            sqlite3_bind_double(stmt, 2, d.pricePerHour)
            bind(stmt, 3, d.id)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func setTitle(_ title: String, for id: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE dictations SET title = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, title)
        bind(stmt, 2, id)
        sqlite3_step(stmt)
        reload()
    }

    private func generateTitle(id: String, text: String) {
        guard TitleGenerator.modelAvailable else { return }
        Task { @MainActor in
            if let title = await TitleGenerator.generate(for: text) { self.setTitle(title, for: id) }
        }
    }

    /// Titles older dictations once the on-device model becomes available.
    private func backfillTitles() {
        guard TitleGenerator.modelAvailable else { return }
        let pending = items.filter { $0.generatedTitle == nil }.prefix(50)
        Task { @MainActor in
            for item in pending {
                if let title = await TitleGenerator.generate(for: item.text) { self.setTitle(title, for: item.id) }
            }
        }
    }

    func delete(_ item: HistoryItem) {
        if let url = item.audioURL { try? FileManager.default.removeItem(at: url) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM dictations WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, item.id)
        sqlite3_step(stmt)
        reload()
    }

    func reload() {
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, created_at, duration, text, app_name, bundle_id, hands_free, audio_file, title, words, provider, price_per_hour, cost_usd, original_text, output_mode
            FROM dictations ORDER BY created_at DESC LIMIT 5000
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        var result: [HistoryItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let file = column(stmt, 7)
            result.append(HistoryItem(
                id: column(stmt, 0) ?? "",
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                duration: sqlite3_column_double(stmt, 2),
                text: column(stmt, 3) ?? "",
                appName: column(stmt, 4),
                bundleID: column(stmt, 5),
                handsFree: sqlite3_column_int(stmt, 6) != 0,
                audioURL: file.map { recordingsDirectory.appendingPathComponent($0) },
                generatedTitle: column(stmt, 8),
                words: column(stmt, 9).flatMap { try? JSONDecoder().decode([TimedWord].self, from: Data($0.utf8)) } ?? [],
                provider: column(stmt, 10),
                pricePerHour: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 11),
                cost: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 12),
                originalText: column(stmt, 13),
                outputMode: column(stmt, 14)
            ))
        }
        let publish = { self.items = result }
        Thread.isMainThread ? publish() : DispatchQueue.main.async(execute: publish)
    }

    // MARK: SQLite helpers

    private func exec(_ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            Log.info("history: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, Self.transient) } else { sqlite3_bind_null(stmt, index) }
    }

    private func column(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }

    private static func wav(pcm16: Data, sampleRate: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm16.count))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm16.count))
        d.append(pcm16)
        return d
    }
}

/// Collects the PCM sent during one dictation (appended from the audio thread).
final class AudioRecorder {
    private var data = Data()
    private let lock = NSLock()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    var pcm: Data { lock.lock(); defer { lock.unlock() }; return data }
}
