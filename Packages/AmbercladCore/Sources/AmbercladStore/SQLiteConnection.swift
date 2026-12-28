import Foundation
import SQLite3

/// Errors surfaced by the AmbercladStore layer. Every case is actionable in
/// the UI (e.g. `.futureSchema` refuses writes without crashing; `.corrupt`
/// tells the user the database cannot be read).
public enum StoreError: Error, LocalizedError, Equatable {
    case open(String)
    case migrate(String)
    case corrupt(String)
    /// The database was written by a newer schema version: reads/writes are
    /// refused and the condition is surfaced (never crash, never touch data).
    case futureSchema(Int)
    case sqlite(code: Int32, message: String)
    case decoding(String)
    case encoding(String)

    public var errorDescription: String? {
        switch self {
        case .open(let detail):
            return "Could not open the Amberclad database: \(detail)"
        case .migrate(let detail):
            return "Could not migrate the Amberclad database: \(detail)"
        case .corrupt(let detail):
            return "The Amberclad database is corrupt or unreadable: \(detail)"
        case .futureSchema(let version):
            return "The Amberclad database uses schema version \(version), which is newer than this app supports; it was left untouched."
        case .sqlite(let code, let message):
            return "SQLite error \(code): \(message)"
        case .decoding(let detail):
            return "Could not decode a stored value: \(detail)"
        case .encoding(let detail):
            return "Could not encode a value for storage: \(detail)"
        }
    }
}

/// Thin SQLite wrapper over one connection: open with WAL, `synchronous=NORMAL`,
/// foreign keys on, 2 s busy timeout, and finalized prepared statements.
/// Not `Sendable` by design — `SQLiteSyncStore` actor owns the single instance.
final class SQLiteConnection {
    private var handle: OpaquePointer?
    let path: String

    init(path: String) throws {
        self.path = path
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            if let db { sqlite3_close(db) }
            if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB { throw StoreError.corrupt(message) }
            throw StoreError.open(message)
        }
        self.handle = db
        sqlite3_busy_timeout(db, 2_000)
        do {
            // Connection-scoped settings only: these never read or write the
            // database file. `journal_mode=WAL` writes the file header, so it
            // is enabled by `SQLiteMigrations.migrate` strictly AFTER the
            // schema-version check (a future-version database must stay
            // byte-for-byte untouched).
            try execute("PRAGMA synchronous=NORMAL")
            try execute("PRAGMA foreign_keys=ON")
        } catch {
            sqlite3_close(db)
            self.handle = nil
            throw error
        }
    }

    /// Switches the database file to WAL journal mode. Only ever called after
    /// the schema version has been validated (see `SQLiteMigrations.migrate`).
    func enableWriteAheadLog() throws {
        try execute("PRAGMA journal_mode=WAL")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    var isClosed: Bool { handle == nil }

    private func makeError(_ code: Int32) -> StoreError {
        let message: String
        if let handle {
            message = String(cString: sqlite3_errmsg(handle))
        } else {
            message = "database is closed"
        }
        if code == SQLITE_CORRUPT || code == SQLITE_NOTADB {
            return .corrupt(message)
        }
        return .sqlite(code: code, message: message)
    }

    /// Runs one or more SQL statements without parameters.
    func execute(_ sql: String) throws {
        guard let handle else {
            throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed")
        }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            if let errorPointer { sqlite3_free(errorPointer) }
            if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB { throw StoreError.corrupt(message) }
            throw StoreError.sqlite(code: rc, message: message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let handle else {
            throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed")
        }
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw makeError(rc)
        }
        return SQLiteStatement(db: handle, statement: statement)
    }

    func userVersion() throws -> Int {
        let statement = try prepare("PRAGMA user_version")
        defer { statement.finalize() }
        if try statement.step() {
            return statement.columnInt(0)
        }
        return 0
    }

    func setUserVersion(_ version: Int) throws {
        try execute("PRAGMA user_version = \(version)")
    }

    var lastInsertRowID: Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    var changes: Int {
        guard let handle else { return 0 }
        return Int(sqlite3_changes(handle))
    }
}

/// One prepared statement. Always finalized (deinit), bound positionally,
/// stepped once per row; bindings use SQLite's transient destructor so Swift
/// string/blob lifetimes never outlive the bind.
final class SQLiteStatement {
    private let db: OpaquePointer
    private var statement: OpaquePointer?

    init(db: OpaquePointer, statement: OpaquePointer) {
        self.db = db
        self.statement = statement
    }

    deinit {
        finalize()
    }

    func finalize() {
        if let statement {
            sqlite3_finalize(statement)
            self.statement = nil
        }
    }

    private func makeError() -> StoreError {
        let code = sqlite3_errcode(db)
        let message = String(cString: sqlite3_errmsg(db))
        if code == SQLITE_CORRUPT || code == SQLITE_NOTADB {
            return .corrupt(message)
        }
        return .sqlite(code: code, message: message)
    }

    private var transient: sqlite3_destructor_type {
        unsafeBitCast(Int(-1), to: sqlite3_destructor_type.self)
    }

    func bind(_ index: Int32, _ value: Int?) {
        guard let statement else { return }
        if let value {
            sqlite3_bind_int64(statement, index, Int64(value))
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ index: Int32, _ value: Int64?) {
        guard let statement else { return }
        if let value {
            sqlite3_bind_int64(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ index: Int32, _ value: Bool) {
        bind(index, value ? 1 : 0)
    }

    func bind(_ index: Int32, _ value: Bool?) {
        guard let statement else { return }
        if let value {
            sqlite3_bind_int64(statement, index, value ? 1 : 0)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ index: Int32, _ value: String?) {
        guard let statement else { return }
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    func bind(_ index: Int32, _ value: Data?) {
        guard let statement else { return }
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        value.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), transient)
        }
    }

    /// Returns true when a row is available, false when the statement is done.
    func step() throws -> Bool {
        guard let statement else {
            throw StoreError.sqlite(code: SQLITE_MISUSE, message: "statement already finalized")
        }
        let rc = sqlite3_step(statement)
        switch rc {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw makeError()
        }
    }

    func reset() {
        guard let statement else { return }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    func isNull(_ index: Int32) -> Bool {
        guard let statement else { return true }
        return sqlite3_column_type(statement, index) == SQLITE_NULL
    }

    func columnInt(_ index: Int32) -> Int {
        guard let statement else { return 0 }
        return Int(sqlite3_column_int64(statement, index))
    }

    func columnInt64(_ index: Int32) -> Int64 {
        guard let statement else { return 0 }
        return sqlite3_column_int64(statement, index)
    }

    func columnIntOpt(_ index: Int32) -> Int? {
        isNull(index) ? nil : columnInt(index)
    }

    func columnBool(_ index: Int32) -> Bool {
        columnInt(index) != 0
    }

    func columnBoolOpt(_ index: Int32) -> Bool? {
        isNull(index) ? nil : columnInt(index) != 0
    }

    func columnText(_ index: Int32) -> String? {
        guard let statement, let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    func columnBlob(_ index: Int32) -> Data? {
        guard let statement, let pointer = sqlite3_column_blob(statement, index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        return Data(bytes: pointer, count: count)
    }
}
