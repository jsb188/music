import Foundation
import CSQLite

enum SQLValue {
    case text(String), integer(Int64), real(Double), null
}

final class Database {
    private var connection: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private let statementLimit = 64

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = LibraryError(connection.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open library database.")
            sqlite3_close(connection)
            connection = nil
            throw error
        }
        sqlite3_busy_timeout(connection, 5_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA synchronous=NORMAL")
        try execute("PRAGMA cache_size=-4096")
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(connection)
    }

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        let statement = try prepare(sql, values)
        defer { release(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw error() }
    }

    func rows<T>(_ sql: String, _ values: [SQLValue] = [], transform: (OpaquePointer) -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { release(statement) }
        var rows: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw error() }
            rows.append(transform(statement))
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func clearStatements() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
    }

    private func prepare(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let cached = statements[sql] { statement = cached }
        else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                sqlite3_finalize(prepared)
                throw error()
            }
            // The actor executes one statement at a time. Bound variable query shapes
            // while reusing the import/update statements across thousands of rows.
            if statements.count >= statementLimit, let key = statements.keys.first {
                sqlite3_finalize(statements.removeValue(forKey: key))
            }
            statements[sql] = prepared
            statement = prepared
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let position = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let string): result = sqlite3_bind_text(statement, position, string, -1, transient)
            case .integer(let integer): result = sqlite3_bind_int64(statement, position, integer)
            case .real(let real): result = sqlite3_bind_double(statement, position, real)
            case .null: result = sqlite3_bind_null(statement, position)
            }
            guard result == SQLITE_OK else { let failure = error(); release(statement); throw failure }
        }
        return statement
    }

    private func release(_ statement: OpaquePointer) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    private func error() -> LibraryError {
        LibraryError(String(cString: sqlite3_errmsg(connection)))
    }
}

func text(_ row: OpaquePointer, _ column: Int32) -> String {
    guard let pointer = sqlite3_column_text(row, column) else { return "" }
    return String(cString: pointer)
}

