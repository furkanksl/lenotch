import Foundation
import OSLog
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

struct SQLiteRow: Sendable {
    private let values: [String: SQLiteValue]

    init(values: [String: SQLiteValue]) {
        self.values = values
    }

    func string(_ column: String) -> String? {
        if case .text(let value)? = values[column] { return value }
        return nil
    }

    func int64(_ column: String) -> Int64? {
        if case .integer(let value)? = values[column] { return value }
        return nil
    }

    func int(_ column: String) -> Int? {
        int64(column).map(Int.init)
    }

    func double(_ column: String) -> Double? {
        switch values[column] {
        case .double(let value)?: return value
        case .integer(let value)?: return Double(value)
        default: return nil
        }
    }

    func bool(_ column: String) -> Bool {
        (int64(column) ?? 0) != 0
    }

    func date(_ column: String) -> Date? {
        double(column).map { Date(timeIntervalSince1970: $0) }
    }

    func blob(_ column: String) -> Data? {
        if case .blob(let value)? = values[column] { return value }
        return nil
    }
}

enum AssistantDatabaseError: LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String, sql: String)
    case stepFailed(String)
    case executionFailed(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .openFailed(let message): "Couldn't open assistant database: \(message)"
        case .prepareFailed(let message, _): "SQLite prepare error: \(message)"
        case .stepFailed(let message): "SQLite step error: \(message)"
        case .executionFailed(let message): "SQLite error: \(message)"
        case .closed: "Assistant database is closed."
        }
    }
}

/// Actor-isolated SQLite3 database wrapper for LeNotch Personal Assistant.
/// Uses WAL mode, foreign keys, busy timeout, versioned migrations, and automatic corruption backup recovery.
actor AssistantDatabase {
    private static let log = Logger(subsystem: "com.lenotch.app", category: "assistant-db")
    static let currentSchemaVersion: Int64 = 1

    nonisolated(unsafe) private var db: OpaquePointer?
    private let path: String
    private let fileStore: AssistantFileStore?
    private(set) var recoveredBackupURL: URL?

    init(fileStore: AssistantFileStore) throws {
        self.fileStore = fileStore
        self.path = fileStore.databaseURL.path
        try fileStore.ensureDirectories()
        try Self.openAndMigrate(db: &db, path: path, fileStore: fileStore, recoveredBackupURL: &recoveredBackupURL)
    }

    /// Creates an isolated in-memory database (used by tests and ephemeral previews).
    init(inMemory: Bool = true) throws {
        self.fileStore = nil
        self.path = inMemory ? ":memory:" : NSTemporaryDirectory() + "assistant-\(UUID().uuidString).sqlite"
        try Self.openAndMigrate(db: &db, path: path, fileStore: nil, recoveredBackupURL: &recoveredBackupURL)
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    func close() {
        if let handle = db {
            sqlite3_close_v2(handle)
            db = nil
        }
    }

    func schemaVersion() throws -> Int64 {
        let rows = try query("SELECT COALESCE(MAX(version), 0) AS version FROM schema_migrations")
        return rows.first?.int64("version") ?? 0
    }

    func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        guard let db else { throw AssistantDatabaseError.closed }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AssistantDatabaseError.prepareFailed(Self.errorMessage(db), sql: sql)
        }
        try Self.bind(bindings, to: stmt, db: db)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw AssistantDatabaseError.stepFailed(Self.errorMessage(db))
        }
    }

    func query(_ sql: String, bindings: [SQLiteValue] = []) throws -> [SQLiteRow] {
        guard let db else { throw AssistantDatabaseError.closed }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AssistantDatabaseError.prepareFailed(Self.errorMessage(db), sql: sql)
        }
        try Self.bind(bindings, to: stmt, db: db)
        let columnCount = Int(sqlite3_column_count(stmt))
        var columnNames: [String] = []
        columnNames.reserveCapacity(columnCount)
        for index in 0..<columnCount {
            let name = sqlite3_column_name(stmt, Int32(index)).map { String(cString: $0) } ?? "col\(index)"
            columnNames.append(name)
        }

        var rows: [SQLiteRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var dict: [String: SQLiteValue] = [:]
                dict.reserveCapacity(columnCount)
                for index in 0..<columnCount {
                    let col = Int32(index)
                    let name = columnNames[index]
                    switch sqlite3_column_type(stmt, col) {
                    case SQLITE_NULL:
                        dict[name] = .null
                    case SQLITE_INTEGER:
                        dict[name] = .integer(sqlite3_column_int64(stmt, col))
                    case SQLITE_FLOAT:
                        dict[name] = .double(sqlite3_column_double(stmt, col))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, col) {
                            dict[name] = .text(String(cString: ptr))
                        } else {
                            dict[name] = .text("")
                        }
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(stmt, col))
                        if count > 0, let ptr = sqlite3_column_blob(stmt, col) {
                            dict[name] = .blob(Data(bytes: ptr, count: count))
                        } else {
                            dict[name] = .blob(Data())
                        }
                    default:
                        dict[name] = .null
                    }
                }
                rows.append(SQLiteRow(values: dict))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw AssistantDatabaseError.stepFailed(Self.errorMessage(db))
            }
        }
        return rows
    }

    /// Runs a synchronous sequence of statements inside a single `BEGIN IMMEDIATE ... COMMIT` transaction.
    func withTransaction<T: Sendable>(_ body: (AssistantDatabaseTransaction) throws -> T) throws -> T {
        guard let db else { throw AssistantDatabaseError.closed }
        try Self.execRaw(db, "BEGIN IMMEDIATE;")
        let tx = AssistantDatabaseTransaction(db: db)
        do {
            let value = try body(tx)
            try Self.execRaw(db, "COMMIT;")
            return value
        } catch {
            try? Self.execRaw(db, "ROLLBACK;")
            throw error
        }
    }

    // MARK: - Open, Recovery & Migrations

    private static func openAndMigrate(
        db: inout OpaquePointer?,
        path: String,
        fileStore: AssistantFileStore?,
        recoveredBackupURL: inout URL?
    ) throws {
        do {
            let handle = try openHandle(path: path)
            do {
                try configureAndCheck(handle, isMemory: path == ":memory:")
                try runMigrations(handle)
                db = handle
            } catch {
                sqlite3_close_v2(handle)
                throw error
            }
        } catch {
            // Backup corrupted on-disk database and recreate cleanly.
            guard let fileStore, path != ":memory:" else { throw error }
            log.error("assistant.sqlite unreadable; backing up and recreating: \(error.localizedDescription, privacy: .public)")
            recoveredBackupURL = fileStore.backupCorruptedDatabase()
            let fresh = try openHandle(path: path)
            do {
                try configureAndCheck(fresh, isMemory: false)
                try runMigrations(fresh)
                db = fresh
            } catch {
                sqlite3_close_v2(fresh)
                throw error
            }
        }
    }

    private static func openHandle(path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map(errorMessage) ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw AssistantDatabaseError.openFailed(message)
        }
        return handle
    }

    private static func configureAndCheck(_ db: OpaquePointer, isMemory: Bool) throws {
        try execRaw(db, "PRAGMA busy_timeout = 3000;")
        try execRaw(db, "PRAGMA foreign_keys = ON;")
        if !isMemory {
            try execRaw(db, "PRAGMA journal_mode = WAL;")
            try execRaw(db, "PRAGMA synchronous = NORMAL;")
        }
        // Quick integrity check catches truncated or non-SQLite files immediately on open.
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              let ptr = sqlite3_column_text(stmt, 0),
              String(cString: ptr).lowercased() == "ok" else {
            throw AssistantDatabaseError.executionFailed("Integrity check failed: \(errorMessage(db))")
        }
    }

    private static func runMigrations(_ db: OpaquePointer) throws {
        try execRaw(db, """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at REAL NOT NULL
            );
            """)

        var current: Int64 = 0
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;", -1, &stmt, nil) == SQLITE_OK,
               sqlite3_step(stmt) == SQLITE_ROW {
                current = sqlite3_column_int64(stmt, 0)
            }
        }

        if current < 1 {
            try execRaw(db, "BEGIN IMMEDIATE;")
            do {
                try execRaw(db, migration1SQL)
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(db, "INSERT INTO schema_migrations(version, applied_at) VALUES(?, ?);", -1, &stmt, nil) == SQLITE_OK,
                      let stmt else {
                    throw AssistantDatabaseError.executionFailed(errorMessage(db))
                }
                sqlite3_bind_int64(stmt, 1, 1)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw AssistantDatabaseError.stepFailed(errorMessage(db))
                }
                try execRaw(db, "PRAGMA user_version = 1;")
                try execRaw(db, "COMMIT;")
            } catch {
                try? execRaw(db, "ROLLBACK;")
                throw error
            }
        }
    }

    static func execRaw(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? errorMessage(db)
            sqlite3_free(errMsg)
            throw AssistantDatabaseError.executionFailed(message)
        }
    }

    static func bind(_ bindings: [SQLiteValue], to stmt: OpaquePointer, db: OpaquePointer) throws {
        for (idx, value) in bindings.enumerated() {
            let col = Int32(idx + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, col)
            case .integer(let v):
                rc = sqlite3_bind_int64(stmt, col, v)
            case .double(let v):
                rc = sqlite3_bind_double(stmt, col, v)
            case .text(let v):
                rc = sqlite3_bind_text(stmt, col, v, -1, sqliteTransient)
            case .blob(let data):
                rc = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, col, raw.baseAddress, Int32(data.count), sqliteTransient)
                }
            }
            guard rc == SQLITE_OK else {
                throw AssistantDatabaseError.executionFailed(errorMessage(db))
            }
        }
    }

    static func errorMessage(_ db: OpaquePointer) -> String {
        sqlite3_errmsg(db).map { String(cString: $0) } ?? "Unknown SQLite error"
    }

    private static let migration1SQL = """
        CREATE TABLE IF NOT EXISTS entities (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            name TEXT NOT NULL,
            normalized_name TEXT NOT NULL,
            aliases_json TEXT NOT NULL DEFAULT '[]',
            summary TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'active',
            color_hex TEXT,
            icon_name TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_entities_normalized_name ON entities(normalized_name);
        CREATE INDEX IF NOT EXISTS idx_entities_kind_status ON entities(kind, status);

        CREATE TABLE IF NOT EXISTS memories (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            content TEXT NOT NULL,
            source_turn_id TEXT,
            importance INTEGER NOT NULL DEFAULT 1,
            archived INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_memories_archived_updated ON memories(archived, updated_at DESC);

        CREATE TABLE IF NOT EXISTS reminders (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            notes TEXT NOT NULL DEFAULT '',
            due_at REAL NOT NULL,
            recurrence_json TEXT,
            status TEXT NOT NULL,
            snoozed_until REAL,
            last_fired_at REAL,
            completed_at REAL,
            job_payload_json TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_reminders_status_due ON reminders(status, due_at ASC);

        CREATE TABLE IF NOT EXISTS links (
            id TEXT PRIMARY KEY,
            from_type TEXT NOT NULL,
            from_id TEXT NOT NULL,
            to_type TEXT NOT NULL,
            to_id TEXT NOT NULL,
            relation TEXT NOT NULL,
            confidence REAL NOT NULL DEFAULT 1.0,
            created_at REAL NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS idx_links_unique ON links(from_type, from_id, to_type, to_id, relation);
        CREATE INDEX IF NOT EXISTS idx_links_from ON links(from_type, from_id);
        CREATE INDEX IF NOT EXISTS idx_links_to ON links(to_type, to_id);

        CREATE TABLE IF NOT EXISTS proposal_batches (
            id TEXT PRIMARY KEY,
            turn_id TEXT,
            raw_input TEXT NOT NULL,
            summary TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'pending',
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS proposals (
            id TEXT PRIMARY KEY,
            batch_id TEXT NOT NULL REFERENCES proposal_batches(id) ON DELETE CASCADE,
            action_type TEXT NOT NULL,
            title TEXT NOT NULL,
            preview_text TEXT NOT NULL DEFAULT '',
            payload_json TEXT NOT NULL,
            target_links_json TEXT NOT NULL DEFAULT '[]',
            status TEXT NOT NULL DEFAULT 'pending',
            error_text TEXT,
            created_at REAL NOT NULL,
            resolved_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_proposals_batch_status ON proposals(batch_id, status);

        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS turns (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            transcript TEXT NOT NULL DEFAULT '',
            response_text TEXT NOT NULL DEFAULT '',
            ui_blocks_json TEXT NOT NULL DEFAULT '[]',
            model_id TEXT NOT NULL DEFAULT '',
            provider TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_turns_conversation ON turns(conversation_id, created_at ASC);

        CREATE TABLE IF NOT EXISTS attachments (
            id TEXT PRIMARY KEY,
            turn_id TEXT NOT NULL REFERENCES turns(id) ON DELETE CASCADE,
            kind TEXT NOT NULL,
            label TEXT NOT NULL,
            text_excerpt TEXT NOT NULL DEFAULT '',
            blob_path TEXT,
            metadata_json TEXT NOT NULL DEFAULT '{}',
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS search_documents (
            doc_id TEXT PRIMARY KEY,
            source_type TEXT NOT NULL,
            source_id TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            entity_ids_json TEXT NOT NULL DEFAULT '[]',
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_search_docs_source ON search_documents(source_type, source_id);

        CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
            doc_id UNINDEXED,
            title,
            body,
            tokenize='porter unicode61 remove_diacritics 2'
        );

        CREATE TABLE IF NOT EXISTS embeddings (
            doc_id TEXT PRIMARY KEY,
            model_id TEXT NOT NULL,
            dimensions INTEGER NOT NULL,
            vector BLOB NOT NULL,
            norm REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        """
}

/// Scoped transaction helper executed synchronously on `AssistantDatabase`'s actor.
struct AssistantDatabaseTransaction {
    private let db: OpaquePointer

    init(db: OpaquePointer) {
        self.db = db
    }

    func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AssistantDatabaseError.prepareFailed(AssistantDatabase.errorMessage(db), sql: sql)
        }
        try AssistantDatabase.bind(bindings, to: stmt, db: db)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw AssistantDatabaseError.stepFailed(AssistantDatabase.errorMessage(db))
        }
    }
}
