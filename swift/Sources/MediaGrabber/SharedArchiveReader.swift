import Darwin
import Foundation
import MediaGrabberSQLite

/// Compatibility read of the indexed fallback archive. This never upgrades the
/// database, writes jobs, imports History, or derives identity from old titles.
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
        let tables = try tableNames(connection)
        guard tables.contains("archive_candidates_v1") else { return empty }
        let baselines = tables.contains("archive_file_baselines_v1")
        let relinks = baselines && tables.contains("archive_relinks_v1")
        let originals = baselines ? "b.volume_id,b.size,b.sha256" : "NULL,NULL,NULL"
        let replacements = relinks ? "r.path,r.volume_id,r.size,r.sha256" : "NULL,NULL,NULL,NULL"
        let baselineJoin = baselines ? "LEFT JOIN archive_file_baselines_v1 b USING(attempt_id)" : ""
        let relinkJoin = relinks ? "LEFT JOIN archive_relinks_v1 r USING(attempt_id)" : ""
        let sql = """
            SELECT c.path,\(originals),\(replacements)
            FROM archive_candidates_v1 c \(baselineJoin) \(relinkJoin)
            WHERE c.media_identity = ? ORDER BY c.rowid DESC LIMIT 5
            """
        let statement = try Self.prepare(connection, sql)
        defer { sqlite3_finalize(statement) }
        // SQLITE_TRANSIENT: SQLite copies the UTF-8 bytes before this call returns.
        return try key.withCString { value in
            guard sqlite3_bind_text(statement, 1, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                throw Failure.unavailable
            }
            var candidates: [Candidate] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return Snapshot(candidates: candidates, truncated: false)
                case SQLITE_ROW:
                    if candidates.count == 4 { return Snapshot(candidates: candidates, truncated: true) }
                    let original = Self.location(statement, at: 0)
                    var relink = Self.location(statement, at: 4)
                    if original?.file.size != relink?.file.size || original?.file.sha256 != relink?.file.sha256 {
                        relink = nil
                    }
                    candidates.append(Candidate(original: original, relink: relink))
                default: throw Failure.unavailable
                }
            }
        }
    }

    private func tableNames(_ db: OpaquePointer) throws -> Set<String> {
        let statement = try Self.prepare(db, """
            SELECT name FROM sqlite_master WHERE type='table' AND name IN
            ('archive_candidates_v1','archive_file_baselines_v1','archive_relinks_v1')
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
