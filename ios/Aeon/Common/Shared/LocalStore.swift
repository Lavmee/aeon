import AeonCore
import Foundation
import SQLite3

/// What the phone keeps of each Mac, so that the app opens at once and reads without a
/// connection: the session list, the transcript lines it has seen, the ends of the turns it ran,
/// and messages written while the Mac was away. SQLite in Application Support, left out of
/// backups; one connection, used from this actor only, off the main thread.
actor LocalStore {
    static let shared = LocalStore()

    /// A message written while the Mac was away, sent when it is back.
    struct Queued: Sendable, Hashable {
        let id: String
        let host: String
        let session: String
        let text: String
        let createdAt: Date
    }

    /// The lines of a transcript the phone has, without a gap: `first..<next`.
    struct Span: Sendable, Equatable {
        let first: UInt64
        let next: UInt64
    }

    /// Transcripts not opened for this long are dropped; the Mac still has them.
    private static let keep: TimeInterval = 30 * 24 * 3600
    /// What the Mac's lines carry: its records of them. Lines kept from before are in another form,
    /// lack something the chat now shows or show what it no longer does: they are fetched again
    /// once.
    private static let linesFormat: Int32 = 6

    private let db: OpaquePointer?

    init() {
        db = Self.open()
    }

    // MARK: Sessions

    /// The Mac's sessions as last seen, newest first.
    func sessions(host: String) -> [SessionInfo] {
        let decoder = JSONDecoder()
        var out: [SessionInfo] = []
        query("SELECT json FROM sessions WHERE host = ? ORDER BY updated_ms DESC LIMIT 500", [.text(host)]) { row in
            if let info = try? decoder.decode(SessionInfo.self, from: row.blob(0)) {
                out.append(info)
            }
        }
        return out
    }

    func save(_ sessions: [SessionInfo], host: String) {
        guard !sessions.isEmpty else { return }
        let encoder = JSONEncoder()
        transaction {
            for info in sessions {
                guard let json = try? encoder.encode(info) else { continue }
                execute("INSERT OR REPLACE INTO sessions(host, id, updated_ms, json) VALUES (?, ?, ?, ?)",
                        [.text(host), .text(info.id), .int(Int64(info.updatedAtMs)), .blob(json)])
            }
        }
    }

    /// The newest page as the Mac has it now: a kept session newer than its oldest that is not on
    /// it is gone from the Mac.
    func replaceNewest(_ page: [SessionInfo], host: String) {
        save(page, host: host)
        guard let oldest = page.map(\.updatedAtMs).min() else { return }
        let ids = Set(page.map(\.id))
        var gone: [String] = []
        query("SELECT id FROM sessions WHERE host = ? AND updated_ms >= ?", [.text(host), .int(Int64(oldest))]) { row in
            let id = row.text(0)
            if !ids.contains(id) { gone.append(id) }
        }
        remove(gone, host: host)
    }

    func remove(_ ids: [String], host: String) {
        transaction {
            for id in ids {
                execute("DELETE FROM sessions WHERE host = ? AND id = ?", [.text(host), .text(id)])
            }
        }
    }

    // MARK: Transcripts

    func span(host: String, session: String) -> Span? {
        var span: Span?
        query("SELECT first_line, next_line FROM transcripts WHERE host = ? AND session = ?", [.text(host), .text(session)]) { row in
            span = Span(first: UInt64(row.int(0)), next: UInt64(row.int(1)))
        }
        return span
    }

    /// Kept lines from `from` up to the end, parsed off the main thread.
    func lines(host: String, session: String, from: UInt64) -> [TranscriptLine] {
        let decoder = JSONDecoder()
        var out: [TranscriptLine] = []
        query("SELECT line, json FROM lines WHERE host = ? AND session = ? AND line >= ? ORDER BY line",
              [.text(host), .text(session), .int(Int64(from))]) { row in
            let raw = row.blob(1)
            if let record = try? decoder.decode(TimelineRecord.self, from: raw) {
                out.append(TranscriptLine(record: record, raw: raw))
            }
        }
        touch(host: host, session: session)
        return out
    }

    /// Keeps lines that continue the span at either end (newer lines followed live, or an
    /// older page); lines that would leave a gap start the span over.
    func keep(_ lines: [TranscriptLine], host: String, session: String) {
        guard let low = lines.map(\.line).min(), let high = lines.map(\.line).max() else { return }
        let old = span(host: host, session: session)
        let span: Span
        if let old, low <= old.next, high + 1 >= old.first {
            span = Span(first: min(old.first, low), next: max(old.next, high + 1))
        } else {
            execute("DELETE FROM lines WHERE host = ? AND session = ?", [.text(host), .text(session)])
            span = Span(first: low, next: high + 1)
        }
        transaction {
            for line in lines {
                execute("INSERT OR REPLACE INTO lines(host, session, line, json) VALUES (?, ?, ?, ?)",
                        [.text(host), .text(session), .int(Int64(line.line)), .blob(line.raw)])
            }
            execute("""
                INSERT OR REPLACE INTO transcripts(host, session, first_line, next_line, opened_ms) VALUES (?, ?, ?, ?, ?)
                """, [.text(host), .text(session), .int(Int64(span.first)), .int(Int64(span.next)), .int(Self.nowMs)])
        }
    }

    /// The transcript was rewritten on the Mac (it got shorter): what is kept no longer matches.
    func forget(host: String, session: String) {
        transaction {
            for table in ["lines", "transcripts", "turn_ends"] {
                execute("DELETE FROM \(table) WHERE host = ? AND session = ?", [.text(host), .text(session)])
            }
        }
    }

    // MARK: Turns' ends

    /// The ends of the turns the phone ran in the session, by their lines, in the order they came.
    /// They are numbered as the Mac numbers the transcript's lines, so they outlive the kept lines
    /// when those are fetched again.
    func turnEnds(host: String, session: String) -> [TurnEnd] {
        let decoder = JSONDecoder()
        var out: [TurnEnd] = []
        query("SELECT json FROM turn_ends WHERE host = ? AND session = ? ORDER BY line, created_ms",
              [.text(host), .text(session)]) { row in
            if let end = try? decoder.decode(TurnEnd.self, from: row.blob(0)) {
                out.append(end)
            }
        }
        return out
    }

    func keep(_ end: TurnEnd, host: String, session: String) {
        guard let json = try? JSONEncoder().encode(end) else { return }
        execute("INSERT OR REPLACE INTO turn_ends(host, session, id, line, created_ms, json) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(host), .text(session), .text(end.id), .int(Int64(end.line)), .int(Self.nowMs), .blob(json)])
    }

    private func touch(host: String, session: String) {
        execute("UPDATE transcripts SET opened_ms = ? WHERE host = ? AND session = ?", [.int(Self.nowMs), .text(host), .text(session)])
    }

    // MARK: Messages written offline

    func queued(host: String) -> [Queued] {
        var out: [Queued] = []
        query("SELECT id, session, text, created_ms FROM outbox WHERE host = ? ORDER BY created_ms", [.text(host)]) { row in
            out.append(Queued(id: row.text(0), host: host, session: row.text(1), text: row.text(2),
                              createdAt: Date(timeIntervalSince1970: TimeInterval(row.int(3)) / 1000)))
        }
        return out
    }

    func enqueue(_ item: Queued) {
        execute("INSERT OR REPLACE INTO outbox(id, host, session, text, created_ms) VALUES (?, ?, ?, ?, ?)",
                [.text(item.id), .text(item.host), .text(item.session), .text(item.text), .int(Int64(item.createdAt.timeIntervalSince1970 * 1000))])
    }

    func dequeue(_ id: String) {
        execute("DELETE FROM outbox WHERE id = ?", [.text(id)])
    }

    // MARK: Upkeep

    /// Everything of a Mac this phone no longer pairs with.
    func forget(host: String) {
        transaction {
            for table in ["sessions", "lines", "transcripts", "turn_ends", "outbox"] {
                execute("DELETE FROM \(table) WHERE host = ?", [.text(host)])
            }
        }
    }

    /// Drops transcripts not opened for a month with their turns' ends, and turns' ends a month old
    /// whose lines the phone no longer has.
    func prune() {
        let before = Self.nowMs - Int64(Self.keep * 1000)
        transaction {
            for table in ["lines", "turn_ends"] {
                execute("""
                    DELETE FROM \(table) WHERE (host, session) IN (SELECT host, session FROM transcripts WHERE opened_ms < ?)
                    """, [.int(before)])
            }
            execute("DELETE FROM transcripts WHERE opened_ms < ?", [.int(before)])
            execute("DELETE FROM turn_ends WHERE created_ms < ? AND (host, session) NOT IN (SELECT host, session FROM transcripts)",
                    [.int(before)])
        }
    }

    // MARK: SQLite

    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func open() -> OpaquePointer? {
        guard var url = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return nil }
        url.append(path: "cache.sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        // A cache: iCloud need not carry it.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        let schema = """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS sessions(host TEXT NOT NULL, id TEXT NOT NULL, updated_ms INTEGER NOT NULL, json BLOB NOT NULL,
                PRIMARY KEY(host, id)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS lines(host TEXT NOT NULL, session TEXT NOT NULL, line INTEGER NOT NULL, json BLOB NOT NULL,
                PRIMARY KEY(host, session, line)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS transcripts(host TEXT NOT NULL, session TEXT NOT NULL, first_line INTEGER NOT NULL,
                next_line INTEGER NOT NULL, opened_ms INTEGER NOT NULL, PRIMARY KEY(host, session)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS turn_ends(host TEXT NOT NULL, session TEXT NOT NULL, id TEXT NOT NULL, line INTEGER NOT NULL,
                created_ms INTEGER NOT NULL, json BLOB NOT NULL, PRIMARY KEY(host, session, id)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS outbox(id TEXT PRIMARY KEY, host TEXT NOT NULL, session TEXT NOT NULL, text TEXT NOT NULL,
                created_ms INTEGER NOT NULL);
            """
        sqlite3_exec(handle, schema, nil, nil, nil)
        var version: Int32 = 0
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
            version = sqlite3_column_int(statement, 0)
        }
        sqlite3_finalize(statement)
        if version < linesFormat {
            sqlite3_exec(handle, "DELETE FROM lines; DELETE FROM transcripts; PRAGMA user_version = \(linesFormat);", nil, nil, nil)
        }
        return handle
    }

    private enum Value {
        case text(String)
        case int(Int64)
        case blob(Data)
    }

    private struct Row {
        let statement: OpaquePointer

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private func query(_ sql: String, _ values: [Value], _ each: (Row) -> Void) {
        guard let statement = prepare(sql, values) else { return }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            each(Row(statement: statement))
        }
    }

    private func execute(_ sql: String, _ values: [Value]) {
        guard let statement = prepare(sql, values) else { return }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    private func transaction(_ body: () -> Void) {
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        body()
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    private func prepare(_ sql: String, _ values: [Value]) -> OpaquePointer? {
        guard let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        // SQLite copies what it is given.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text):
                sqlite3_bind_text(statement, index, text, -1, transient)
            case .int(let number):
                sqlite3_bind_int64(statement, index, number)
            case .blob(let data):
                _ = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
                }
            }
        }
        return statement
    }
}
