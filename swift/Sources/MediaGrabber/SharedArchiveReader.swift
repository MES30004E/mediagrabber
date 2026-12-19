import Darwin
import Foundation
import MediaGrabberSQLite

/// Compatibility read of the indexed fallback archive. This never upgrades the
/// database, writes jobs, or derives identity from old titles.
struct SharedArchiveReader: Sendable {
    struct Location: Equatable, Sendable {
        var path: String
        var volume: UUID
        var file: TransferDestination.FileEvidence

        func check(volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferDestination.ArchiveEvidence {
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
            return TransferDestination.recheckArchive(directory: folder.path, volumeID: volume,
                files: [path], evidence: [file], volumeAt: volumeAt)
        }
    }

    struct Candidate: Equatable, Sendable {
        var original: Location?
        var relink: Location?
    }

    struct HistoryEntry: Equatable, Identifiable, Sendable {
        let id: UUID
        let completed: Date
        let path: String
        let title: String?
        let candidate: Candidate

        func check(volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.CheckedFiles {
            var unavailable = false
            var unknown = candidate.original == nil
            for location in [candidate.relink, candidate.original].compactMap({ $0 }) {
                if Task.isCancelled { break }
                switch location.check(volumeAt: volumeAt) {
                case .verified: return .init(status: .verified, verifiedURLs: [URL(fileURLWithPath: location.path)])
                case .missing: break
                case .unavailable: unavailable = true
                case .unverified: unknown = true
                }
            }
            let status: TransferDestination.ArchiveEvidence = unavailable ? .unavailable : (unknown ? .unverified : .missing)
            return .init(status: status, verifiedURLs: [])
        }
    }

    struct Snapshot: Equatable, Sendable {
        let candidates: [Candidate]
        let truncated: Bool

        func admission(force: Bool, volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.Admission {
            guard !candidates.isEmpty else { return .new }
            var unknown = truncated
            var offline = false
            for candidate in candidates {
                if Task.isCancelled { return .needsVerification }
                let original = candidate.original
                if original == nil { unknown = true }
                for location in [candidate.relink, original].compactMap({ $0 }) {
                    switch location.check(volumeAt: volumeAt) {
                    case .verified: return force ? .forced : .existing
                    case .missing: break
                    case .unavailable: offline = true
                    case .unverified: unknown = true
                    }
                }
            }
            return offline ? .storageUnavailable : (unknown ? .needsVerification : .missing)
        }
    }

    enum Failure: Error { case unavailable }
    let database: URL

    func snapshot(_ key: String) throws -> Snapshot {
        let empty = Snapshot(candidates: [], truncated: false)
        return try withSnapshot(default: empty) { connection, tables in
            guard tables.contains("archive_candidates_v1") else { return empty }
            let (columns, joins) = Self.locations(tables)
            let sql = """
                SELECT c.path,\(columns)
                FROM archive_candidates_v1 c \(joins)
                WHERE c.media_identity = ? ORDER BY c.rowid DESC LIMIT 5
                """
            let statement = try Self.prepare(connection, sql)
            defer { sqlite3_finalize(statement) }
            try Self.bind(statement, key)
            var candidates: [Candidate] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return Snapshot(candidates: candidates, truncated: false)
                case SQLITE_ROW:
                    if candidates.count == 4 { return Snapshot(candidates: candidates, truncated: true) }
                    candidates.append(Self.candidate(statement))
                default: throw Failure.unavailable
                }
            }
        }
    }

    struct RecentHistory: Sendable {
        var entries: [HistoryEntry] = []
        var limited = false
    }

    func recentHistory() throws -> RecentHistory { try history(id: nil) }

    func historyEntry(_ id: UUID) throws -> HistoryEntry? { try history(id: id).entries.first }

    private func history(id: UUID?) throws -> RecentHistory {
        try withSnapshot(default: RecentHistory()) { connection, tables in
            guard tables.contains("archive_candidates_v1") else { return RecentHistory() }
            let (columns, joins) = Self.locations(tables)
            let hasJobs = tables.contains("jobs")
            let title = hasJobs ? "j.title" : "NULL"
            let jobJoin = hasJobs ? "LEFT JOIN jobs j ON j.id = c.job_id" : ""
            let restriction = id == nil ? "ORDER BY c.rowid DESC LIMIT 501" : "WHERE c.attempt_id IN (?, ?) LIMIT 2"
            let statement = try Self.prepare(connection, """
                SELECT c.path,\(columns),c.attempt_id,c.completed_at,\(title)
                FROM archive_candidates_v1 c \(joins) \(jobJoin) \(restriction)
                """)
            defer { sqlite3_finalize(statement) }
            if let id {
                try Self.bind(statement, id.uuidString, at: 1)
                try Self.bind(statement, id.uuidString.lowercased(), at: 2)
            }
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let standard = ISO8601DateFormatter()
            var result = RecentHistory()
            var count = 0
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    count += 1
                    if count > 500 { result.limited = true; return result }
                    if let entry = Self.historyEntry(statement, precise: precise, standard: standard) {
                        result.entries.append(entry)
                    }
                    if id != nil, count > 1 { throw Failure.unavailable }
                default: throw Failure.unavailable
                }
            }
        }
    }

    private func withSnapshot<Value>(default empty: Value, _ read: (OpaquePointer, Set<String>) throws -> Value) throws -> Value {
        var info = stat()
        if lstat(database.path, &info) != 0 {
            if errno == ENOENT { return empty }
            throw Failure.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw Failure.unavailable }
        var connection: OpaquePointer?
        let opened = sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil)
        defer { if let connection { sqlite3_close(connection) } }
        guard opened == SQLITE_OK, let connection else { throw Failure.unavailable }
        sqlite3_busy_timeout(connection, 200)
        // Read schema and rows in one consistent WAL snapshot, including when
        // the fallback upgrades an older database concurrently.
        guard sqlite3_exec(connection, "PRAGMA trusted_schema=OFF; BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw Failure.unavailable
        }
        return try read(connection, tableNames(connection))
    }

    private static func locations(_ tables: Set<String>) -> (String, String) {
        let baselines = tables.contains("archive_file_baselines_v1")
        let relinks = baselines && tables.contains("archive_relinks_v1")
        let originals = baselines ? "b.volume_id,b.size,b.sha256" : "NULL,NULL,NULL"
        let replacements = relinks ? "r.path,r.volume_id,r.size,r.sha256" : "NULL,NULL,NULL,NULL"
        let baselineJoin = baselines ? "LEFT JOIN archive_file_baselines_v1 b USING(attempt_id)" : ""
        let relinkJoin = relinks ? "LEFT JOIN archive_relinks_v1 r USING(attempt_id)" : ""
        return ("\(originals),\(replacements)", "\(baselineJoin) \(relinkJoin)")
    }

    private static func bind(_ statement: OpaquePointer, _ value: String, at index: Int32 = 1) throws {
        let result = value.withCString {
            sqlite3_bind_text(statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard result == SQLITE_OK else { throw Failure.unavailable }
    }

    private static func candidate(_ row: OpaquePointer) -> Candidate {
        let original = location(row, at: 0)
        let link = location(row, at: 4)
        let relink = original?.file.size == link?.file.size && original?.file.sha256 == link?.file.sha256 ? link : nil
        return Candidate(original: original, relink: relink)
    }

    private static func historyEntry(_ row: OpaquePointer, precise: ISO8601DateFormatter,
                                     standard: ISO8601DateFormatter) -> HistoryEntry? {
        guard let path = text(row, 0, limit: 4096), path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              let rawID = text(row, 8, limit: 36), let id = UUID(uuidString: rawID),
              let time = text(row, 9, limit: 64) else { return nil }
        let date = precise.date(from: time) ?? standard.date(from: time)
        guard let date else { return nil }
        let title = TransferJournal.titleForHistory(text(row, 10, limit: 4096))
        return HistoryEntry(id: id, completed: date, path: path, title: title, candidate: candidate(row))
    }

    private func tableNames(_ db: OpaquePointer) throws -> Set<String> {
        let statement = try Self.prepare(db, """
            SELECT name FROM sqlite_master WHERE type='table' AND name IN
            ('archive_candidates_v1','archive_file_baselines_v1','archive_relinks_v1','jobs')
            """)
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                if let name = Self.text(statement, 0, limit: 64) { result.insert(name) }
            default: throw Failure.unavailable
            }
        }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Failure.unavailable
        }
        return statement
    }

    private static func text(_ row: OpaquePointer, _ index: Int32, limit: Int) -> String? {
        guard sqlite3_column_type(row, index) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(row, index) else { return nil }
        let count = Int(sqlite3_column_bytes(row, index))
        guard count > 0, count <= limit else { return nil }
        let raw = UnsafeBufferPointer(start: bytes, count: count)
        guard !raw.contains(0) else { return nil }
        return String(bytes: raw, encoding: .utf8)
    }

    private static func location(_ row: OpaquePointer, at index: Int32) -> Location? {
        guard let path = text(row, index, limit: 4096), path.hasPrefix("/"),
              !path.split(separator: "/").contains(".."),
              !["part", "ytdl", "aria2"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()),
              let id = text(row, index + 1, limit: 36), let volume = UUID(uuidString: id),
              sqlite3_column_type(row, index + 2) == SQLITE_INTEGER,
              let digest = text(row, index + 3, limit: 64), digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let size = sqlite3_column_int64(row, index + 2)
        guard size > 0 else { return nil }
        return Location(path: path, volume: volume, file: .init(path: path, size: size, sha256: digest))
    }
}
